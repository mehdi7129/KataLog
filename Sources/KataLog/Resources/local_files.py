"""Local file helpers shared by analysis and storage. No cloud hydration."""
import contextlib
from contextvars import ContextVar
import hashlib
import json
import os
from pathlib import Path
import stat as stat_module
import sys
import tempfile
import time

CLOUD_SOURCE_DETAIL = ("Fichier présent dans le cloud, mais non téléchargé sur ce Mac. "
                       "Dans le Finder, utilisez « Télécharger » sur le fichier ou son dossier. "
                       "Le résumé et les analyses en cache restent disponibles.")


class CloudSourceUnavailableError(OSError):
    """Reading a File Provider placeholder could block while macOS hydrates it."""


def atomic_json(path, value, *, separators, prefix):
    """Publish complete JSON with the caller's existing format and staging name."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=prefix, dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=False, allow_nan=False, separators=separators)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def require_local_source(path, metadata=None):
    metadata = metadata if metadata is not None else Path(path).stat()
    # Some bundled Python versions omit the Darwin constant even though stat
    # still exposes st_flags. Do not interpret this bit on other platforms.
    dataless = getattr(stat_module, 'UF_DATALESS', 0x40000000 if sys.platform == 'darwin' else 0)
    if getattr(metadata, 'st_flags', 0) & dataless:
        raise CloudSourceUnavailableError(CLOUD_SOURCE_DETAIL)
    return metadata


def _open_under(root, path):
    parts = path.relative_to(root).parts
    flags = os.O_RDONLY | os.O_NOFOLLOW
    # Open canonical ancestors as well. A parent replaced with a symlink
    # during the scan must never redirect an admitted descriptor.
    directory = os.open(root.anchor, flags | os.O_DIRECTORY)
    try:
        for component in (*root.parts[1:], *parts[:-1]):
            child = os.open(component, flags | os.O_DIRECTORY, dir_fd=directory)
            os.close(directory)
            directory = child
        return os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)


class ImportLimitError(ValueError):
    """Stop this import at its latest complete file transaction."""


_current_import = ContextVar("katalog_import", default=None)


class ImportBudget:
    def __init__(self, max_bytes, max_entries, seconds):
        self.remaining_bytes = max_bytes
        self.remaining_entries = max_entries
        self.deadline = time.monotonic() + seconds

    def check_time(self):
        if time.monotonic() >= self.deadline:
            raise ImportLimitError("La durée maximale de l’import est atteinte. Choisissez un dossier plus petit.")

    def visit_entry(self):
        self.check_time()
        if self.remaining_entries == 0:
            raise ImportLimitError("Trop d’entrées dans le dossier sélectionné. Importez ses sous-dossiers séparément.")
        self.remaining_entries -= 1

    @contextlib.contextmanager
    def activate(self):
        token = _current_import.set(self)
        try:
            self.check_time()
            yield self
        finally:
            _current_import.reset(token)


def import_directories(root, onerror):
    """Walk in stable order and limit even a single directory during enumeration."""
    budget = _current_import.get()
    pending = [root]
    while pending:
        current = pending.pop()
        files, directories = [], []
        try:
            with os.scandir(current) as entries:
                for entry in entries:
                    budget.visit_entry()
                    if entry.is_dir(follow_symlinks=False):
                        directories.append(Path(entry.path))
                    elif entry.name.lower().endswith(".ulg"):
                        files.append(entry.name)
        except OSError as error:
            onerror(error)
            continue
        yield current, sorted(files)
        pending.extend(sorted(directories, reverse=True))


class BoundedULog:
    """Expose the admitted descriptor to pyulog, which calls close itself."""
    def __init__(self, stream, size):
        self.stream, self.size = stream, size
        self.budget = _current_import.get()

    def read(self, length=-1):
        remaining = max(0, self.size - self.tell())
        count = remaining if length < 0 else min(remaining, length)
        if self.budget is None:
            return self.stream.read(count)
        self.budget.check_time()
        if count > self.budget.remaining_bytes:
            raise ImportLimitError("Le budget de lectures cumulées de l’import est atteint. Choisissez un dossier plus petit.")
        data = self.stream.read(count)
        self.budget.remaining_bytes -= len(data)
        return data

    def tell(self):
        return self.stream.tell()

    def seek(self, offset, whence=os.SEEK_SET):
        if whence == os.SEEK_END:
            return self.stream.seek(self.size + offset)
        return self.stream.seek(offset, whence)

    def close(self):
        pass  # The admission context owns the descriptor.


@contextlib.contextmanager
def open_ulog(root, path, budget):
    before = path.lstat()
    if not stat_module.S_ISREG(before.st_mode):
        raise OSError('Seuls les ULogs réguliers sont admis, sans lien symbolique.')
    require_local_source(path, before)
    if before.st_size > budget:
        raise OSError('Budget de lecture ULog dépassé.')
    fd = _open_under(root, path)
    with os.fdopen(fd, 'rb') as stream:
        admitted = require_local_source(path, os.fstat(fd))
        verify_ulog(root, path, stream, before, reopen=False)
        yield BoundedULog(stream, admitted.st_size), admitted


def verify_ulog(root, path, stream, before, *, reopen=True):
    expected = before.st_dev, stat_signature(before)
    current = os.fstat(stream.fileno())
    if not stat_module.S_ISREG(current.st_mode) or (current.st_dev, stat_signature(current)) != expected:
        raise OSError("Le fichier a changé pendant l’analyse ; réimporter une fois la copie terminée.")
    if reopen:
        fd = _open_under(root, path)
        try:
            current = os.fstat(fd)
            if (current.st_dev, stat_signature(current)) != expected:
                raise OSError("Le fichier a changé pendant l’analyse ; réimporter une fois la copie terminée.")
        finally:
            os.close(fd)


def digest_file(path, *, admitted=None):
    if admitted is None:
        require_local_source(path)
    digest = hashlib.sha256()
    with (Path(path).open("rb") if admitted is None else contextlib.nullcontext(admitted)) as stream:
        if admitted is not None:
            stream.seek(0)
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stat_signature(stat):
    return (stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns, stat.st_ino)
