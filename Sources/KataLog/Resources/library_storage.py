"""Coherent local backups and staged restores. Caller owns the writer lease.

The library root and its lease inode are never renamed. Originals are read only;
restored jobs are interrupted, and verified ULogs have one new managed copy.
"""
from __future__ import annotations

import contextlib
from datetime import datetime, timezone
import errno
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sqlite3
import stat
import tempfile
import time
import uuid
import zipfile

from local_files import (digest_file as digest, require_local_source, stat_signature,
                         atomic_json as _atomic_json)
from backup_history import RECEIPT_NAME, record_verified_backup

BACKUP_VERSION = 1
CONFIG_NAMES = frozenset((RECEIPT_NAME, "annotations.json", "views.json", "fleet.json", "settings.json",
                          "gcs-collection.json", "gcs-settings.json", "usb-collection.json", 'import-options.json'))
DB_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,95}\.sqlite(?:3)?")
MAX_MANIFEST_BYTES = 16 * 1024 * 1024
MAX_CONFIG_BYTES = 64 * 1024 * 1024
MAX_BACKUP_BYTES = 128 * 1024 ** 3
MAX_ENTRIES = 200_000
DICTIONARY_NAME = re.compile(r'[a-f0-9]{64}\.json\.xz')
ACTIVE_JOB_STATES = frozenset(("queued", "retrying", "pending", "waiting", "transferring", "downloading", "verifying", "importing"))
GCS_ACTIVE_STATES = frozenset(("queued", "retrying", "downloading", "importing"))
SPACE_RESERVE = 16 * 1024 * 1024


class CorruptLibraryStateError(ValueError):
    """Unreadable stored content, distinct from I/O or unsupported versions."""


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def atomic_json(path, value):
    path = Path(path)
    return _atomic_json(path, value, separators=(", ", ": "), prefix="." + path.name)


def database_names(root):
    return sorted(path.name for path in root.iterdir() if DB_NAME.fullmatch(path.name) and path.is_file() and not path.is_symlink())


def copy_database(source, destination):
    require_local_source(source)
    reader = sqlite3.connect(Path(source).resolve().as_uri() + "?mode=ro", uri=True, timeout=30)
    writer = sqlite3.connect(destination)
    try:
        reader.backup(writer, pages=256)
        make_database_portable(writer)
        if writer.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise CorruptLibraryStateError("La sauvegarde SQLite n’a pas passé le contrôle d’intégrité.")
        version = writer.execute("PRAGMA user_version").fetchone()[0]
        writer.commit()
        return version
    finally:
        writer.close()
        reader.close()


def make_database_portable(db):
    if db.execute('PRAGMA journal_mode=DELETE').fetchone()[0] != 'delete':
        raise ValueError('Impossible de préparer une image SQLite autonome.')


GCS_QUEUE = 'gcs-queue.sqlite'
MAX_GCS_PAYLOAD_BYTES = 1024 * 1024  # GCSQueueRepository.decode(_:)
USB_QUEUE = 'usb-collection.json'
GCS_CONFIGS = ('gcs-collection.json', 'gcs-settings.json')
JOB_STATES = ACTIVE_JOB_STATES | {'complete', 'downloaded', 'failed', 'stopped', 'interrupted'}
SHA256 = re.compile(r'[a-f0-9]{64}')


def matches_fields(value, required, optional=None):
    if not isinstance(value, dict):
        return False

    def matches(item, kind):
        if kind == 'date':
            return type(item) in (float, int) and abs(item) < 1e15
        if kind is int:
            return type(item) is int and -(2 ** 63) <= item < 2 ** 63
        return type(item) is kind

    return (all(matches(value.get(key), kind) for key, kind in required.items())
            and all(value.get(key) is None or matches(value[key], kind) for key, kind in (optional or {}).items()))


def validate_job(job, usb):
    common = {'id': str, 'state': str, 'destination': str}
    optional = {'clientID': str, 'localPath': str, 'sha256': str, 'error': str}
    if usb:
        valid = (matches_fields(job, common | {'bytes': int}, optional | {'analysisPending': bool})
                 and matches_fields(job.get('device'), {'identity': str, 'label': str, 'systemID': int, 'componentID': int})
                 and matches_fields(job.get('log'), {'id': int, 'timeUTC': int, 'size': int}))
        size = job['log']['size'] if valid else 0
        completed = job['bytes'] if valid else 0
        pending = job.get('pendingRecovery') if valid else None
        if pending is not None:
            valid = (matches_fields(pending, {'token': str, 'previousBytes': int}, {'previousPath': str})
                     and re.fullmatch(r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}', pending['token'])
                     and 0 <= pending['previousBytes'] <= size
                     and (pending.get('previousPath') is None or Path(pending['previousPath']).is_absolute())
                     and bool(job.get('sha256')) and bool(job.get('localPath')))
    else:
        valid = matches_fields(job, common | {'host': str, 'droneUUID': str, 'remotePath': str,
                                            'size': int, 'completedBytes': int},
                               optional | {'batchID': str, 'originalHost': str, 'manualPriority': bool, 'attempts': int,
                                           'nextRetryAt': 'date', 'remoteBusyUntil': 'date', 'phase': str,
                                           'phaseBytes': int, 'phaseTotal': int})
        size = job['size'] if valid else 0
        completed = job['completedBytes'] if valid else 0
    if (not valid or not job['id'] or not job['destination'] or (usb and job['state'] not in JOB_STATES)
            or not 0 <= completed <= size
            or (job.get('localPath') is not None and not Path(job['localPath']).is_absolute())
            or (job.get('sha256') is not None and not SHA256.fullmatch(job['sha256']))):
        raise CorruptLibraryStateError('Job de collecte illisible dans la sauvegarde.')


def validate_config(name, value):
    if not isinstance(value, dict) or type(value.get('schemaVersion', 1)) is not int or value.get('schemaVersion', 1) != 1:
        raise ValueError('Version de configuration non prise en charge : ' + name)
    if name not in (*GCS_CONFIGS, USB_QUEUE):
        return
    if value.get('schemaVersion') != 1 or not isinstance(value.get('queue'), list):
        raise CorruptLibraryStateError('File de collecte illisible : ' + name)
    usb = name == USB_QUEUE
    if not usb:
        lists = ('allowedUUIDs', 'expectedInventoryUUIDs', 'completedInventoryUUIDs', 'cachedFileIdentities')
        if (not matches_fields(value, {'host': str, 'downloadDirectory': str, 'autoImport': bool, 'reconnect': bool,
                                       'allowedUUIDs': list},
                               {'collectionClientID': str, 'currentBatchID': str, 'concurrentDownloads': int,
                                'retryLimit': int, 'cachedFileCount': int, 'destinationPreviewFileCount': int,
                                'inventoryBusyUntil': dict, 'inventoryFailures': dict, 'queuePaused': bool, 'requireAuthenticatedPeer': bool,
                                'authenticatedCacheScope': str,
                                **{key: list for key in lists}, 'queueStorageVersion': int})
                or value.get('queueStorageVersion') not in (None, 1)
                or any(not all(isinstance(item, str) for item in (value.get(key) or [])) for key in lists)
                or any(not matches_fields({'date': item}, {'date': 'date'}) for item in (value.get('inventoryBusyUntil') or {}).values())
                or any(not isinstance(item, str) for item in (value.get('inventoryFailures') or {}).values())):
            raise CorruptLibraryStateError('Réglages GCS illisibles dans la sauvegarde.')
    ids = set()
    for job in value['queue']:
        validate_job(job, usb)
        if job['id'] in ids:
            raise CorruptLibraryStateError('Identifiant de job de collecte en double.')
        ids.add(job['id'])


def check_gcs_payload_size(raw):
    size = len(raw.encode('utf-8') if isinstance(raw, str) else raw or b'')
    if not 0 < size <= MAX_GCS_PAYLOAD_BYTES:
        raise CorruptLibraryStateError('File GCS incompatible : le payload dépasse la capacité du lecteur natif.')


def gcs_rows(db, *, file_size=None):
    try:
        if db.execute('PRAGMA user_version').fetchone()[0] != 1:
            raise CorruptLibraryStateError('Version de file SQLite GCS non prise en charge.')
        db.execute('SELECT key,value FROM metadata LIMIT 0')
        db.execute('SELECT batch_id,identity FROM batch_cache LIMIT 0')
        query = ('SELECT position,id,state,batch_id,uuid,remote_path,destination,size,completed_bytes,'
                 'remote_busy_until, CASE WHEN length(CAST(payload AS BLOB)) <= ? THEN payload END '
                 'FROM transfers')
        params = (MAX_GCS_PAYLOAD_BYTES,)
        if file_size is not None:
            # During a single-file import, avoid decoding every historical job.
            # Backup and restore always validate the complete queue.
            query += ' WHERE size=?'
            params += (file_size,)
        seen = set()
        for position, *fields, raw in db.execute(query + ' ORDER BY position', params):
            check_gcs_payload_size(raw)
            job = json.loads(raw)
            validate_job(job, usb=False)
            if job['id'] in seen:
                raise CorruptLibraryStateError('Identifiant SQLite GCS en double.')
            seen.add(job['id'])
            keys = ('id', 'state', 'batchID', 'droneUUID', 'remotePath', 'destination', 'size', 'completedBytes')
            due = job.get('remoteBusyUntil')
            due = due + 978307200 if due is not None else None  # Swift Date epoch to Unix.
            if fields[1] == 'interrupted' and job['state'] in ACTIVE_JOB_STATES:
                # Earlier restores updated SQL alone. They can still be backed up.
                if job['state'] in GCS_ACTIVE_STATES:
                    job['state'] = 'interrupted'
                else:
                    # SQL alone was rewritten by an old restore. Swift decodes
                    # the payload, including unknown strings, as its source.
                    fields[1] = job['state']
            if [job.get(key) for key in keys] != fields[:-1] or due != fields[-1]:
                raise CorruptLibraryStateError('Colonnes et payload incompatibles dans la file SQLite GCS.')
            yield position, job
    except (TypeError, sqlite3.DatabaseError) as error:
        raise CorruptLibraryStateError('Schéma de file SQLite GCS incompatible.') from error


def validate_gcs_writer(image):
    """Exercise the v1 native writer on a disposable, standalone database image."""
    with tempfile.TemporaryDirectory(prefix='.gcs-writer-', dir=image.parent) as folder:
        probe = Path(folder) / GCS_QUEUE
        shutil.copyfile(image, probe)
        with contextlib.closing(sqlite3.connect(probe)) as db:
            db.execute('PRAGMA trusted_schema=OFF')
            identifier = uuid.uuid4().hex
            try:
                columns = db.execute('PRAGMA table_info(transfers)').fetchall()
                if [(c[1], c[2].upper()) for c in columns if c[5]] != [('position', 'INTEGER')]:
                    raise CorruptLibraryStateError('File GCS incompatible : position doit être une clé primaire entière.')
                keys = ('id', 'state', 'batch_id', 'uuid', 'remote_path', 'destination', 'size',
                        'completed_bytes', 'remote_busy_until', 'updated_at', 'payload')
                upsert = ('INSERT INTO transfers(' + ','.join(keys) + ') VALUES(' + ','.join('?' for _ in keys)
                          + ') ON CONFLICT(id) DO UPDATE SET ' + ','.join(k + '=excluded.' + k for k in keys[1:]))
                position = None
                for state in ('queued', 'complete'):
                    batch = None if state == 'queued' else identifier
                    deadline = None if state == 'complete' else 1_800_000_000
                    payload = json.dumps(dict(id=identifier, state=state, batchID=batch, host='localhost',
                                              droneUUID='112233445566778899AABBCC', remotePath='/probe.ulg',
                                              destination=folder, size=1, completedBytes=int(state == 'complete'),
                                              remoteBusyUntil=None if deadline is None else deadline - 978307200)).encode()
                    db.execute(upsert, (identifier, state, batch, '112233445566778899AABBCC', '/probe.ulg',
                                       folder, 1, int(state == 'complete'), deadline, time.time(), payload))
                    row = db.execute('SELECT position,state,payload FROM transfers WHERE id=?', (identifier,)).fetchone()
                    if not row or type(row[0]) is not int or row[1:] != (state, payload) or position not in (None, row[0]):
                        raise CorruptLibraryStateError('File GCS incompatible : insertion ou mise à jour du transfert.')
                    position = row[0]
                # Explicit conflict targets also check the unique keys, even in an empty queue.
                for sql in ('INSERT INTO metadata(key,value) VALUES(?,?) ON CONFLICT(key) DO NOTHING',
                            'INSERT INTO batch_cache(batch_id,identity) VALUES(?,?) ON CONFLICT(batch_id,identity) DO NOTHING'):
                    db.execute(sql, (identifier, identifier))
                db.commit()
            except sqlite3.DatabaseError as error:
                code = getattr(error, 'sqlite_errorcode', -1) & 0xff
                if code not in (sqlite3.SQLITE_ERROR, sqlite3.SQLITE_CONSTRAINT, sqlite3.SQLITE_MISMATCH, sqlite3.SQLITE_SCHEMA):
                    raise
                raise CorruptLibraryStateError('File GCS incompatible avec l’écriture native : ' + str(error)) from error


def collection_sources(root, sources, *, capture=None):
    capture = capture or root
    indexed = {source['logID']: source for source in sources}

    def add(job, size):
        identity, path = job.get('sha256'), job.get('localPath')
        if not (identity and path and SHA256.fullmatch(identity) and size > 0):
            return
        if job.get('completedBytes', job.get('bytes')) != size:
            return
        local = Path(path)
        # Restored archives can be re-backed-up even after the collection root
        # is offline. Other references must belong to this job's destination.
        managed = local.parent.parent == root and re.fullmatch(r'restored-ulogs-[a-f0-9]{32}', local.parent.name)
        if not (managed or local.is_relative_to(Path(job['destination']))) or local.suffix.lower() != '.ulg':
            return
        source = indexed.setdefault(identity, {'logID': identity, 'paths': [], 'archivePath': None,
                                               'state': 'referenced', 'collectionOnly': True})
        if path not in source['paths']:
            source['paths'].append(path)
        source.setdefault('_collectionSizes', {})[path] = size

    for name in (*GCS_CONFIGS, USB_QUEUE):
        path = capture / name
        if path.is_file() and not path.is_symlink():
            require_local_source(path)
            value = json.loads(path.read_bytes())
            validate_config(name, value)
            for job in value['queue']:
                add(job, job['log']['size'] if name == USB_QUEUE else job['size'])
    queue = capture / GCS_QUEUE
    if queue.is_file() and not queue.is_symlink():
        require_local_source(queue)
        with contextlib.closing(sqlite3.connect(queue.as_uri() + '?mode=ro', uri=True)) as db:
            for _, job in gcs_rows(db):
                add(job, job['size'])
    return sorted(indexed.values(), key=lambda source: source['logID'])


def source_manifest(database):
    if not database.exists():
        return []
    require_local_source(database)
    db = sqlite3.connect(database)
    try:
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not {"logs", "sources"}.issubset(tables):
            return []
        result = []
        for identity, summary in db.execute("SELECT id,summary FROM logs ORDER BY id"):
            if not re.fullmatch(r"[a-f0-9]{64}", identity):
                continue
            value = json.loads(summary)
            paths = {row[0] for row in db.execute("SELECT path FROM sources WHERE log_id=?", (identity,))}
            paths.update(value.get("sourcePaths", []))
            result.append({"logID": identity, "paths": sorted(paths), "archivePath": None, "state": "referenced"})
        return result
    finally:
        db.close()


def backup_destination(path):
    path = Path(path).expanduser().absolute()
    if path.is_symlink() or path.suffix.casefold() == '.ulg':
        raise ValueError('Le chemin de sortie remplacerait une donnée protégée.')
    # Resolve the parent only. Replacing a directory entry must never follow
    # a link in the final component.
    return path.parent.resolve() / path.name


def require_replaceable_backup(path):
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
        raise ValueError('La sauvegarde peut uniquement remplacer un ZIP ordinaire.')
    require_local_source(path, metadata)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        current = os.fstat(stream.fileno())
        if ((current.st_dev, stat_signature(current)) != (metadata.st_dev, stat_signature(metadata))
                or stream.read(4) not in (b'PK\x03\x04', b'PK\x05\x06') or not zipfile.is_zipfile(stream)):
            raise ValueError('La sauvegarde peut uniquement remplacer un ZIP ordinaire.')


def backup(library, destination, include_ulog=False):
    """Capture under caller's quiescence; publish only a fully validated ZIP."""
    root, destination = Path(library).resolve(), backup_destination(destination)
    from output_paths import validate_outputs
    validate_outputs((destination,), library=root, copy_sources=True)
    require_replaceable_backup(destination)
    if not root.is_dir():
        raise ValueError("Le dossier de bibliothèque est introuvable.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    preflight = backup_preflight(root, destination, include_ulog)
    with tempfile.TemporaryDirectory(prefix="katalog-backup-", dir=destination.parent) as temporary:
        staging = Path(temporary)
        (staging / "state").mkdir()
        versions = {}
        for name in database_names(root):
            versions[name] = copy_database(root / name, staging / "state" / name)
        for name in sorted(CONFIG_NAMES):
            # A local verification receipt is replaced after restore; embedding
            # the previous receipt would misidentify the archive just restored.
            if name == RECEIPT_NAME:
                continue
            source = root / name
            if source.is_symlink():
                raise ValueError("Un fichier de configuration est un lien symbolique ; sauvegarde refusée.")
            if source.exists():
                if require_local_source(source).st_size > MAX_CONFIG_BYTES:
                    raise ValueError("Configuration trop volumineuse pour une sauvegarde sûre : " + name)
                raw = source.read_bytes()
                value = json.loads(raw)
                validate_config(name, value)
                (staging / "state" / name).write_bytes(raw)
        dictionaries = root / 'event-dictionaries'
        if dictionaries.is_symlink():
            raise ValueError('Le dossier des dictionnaires ne doit pas être un lien symbolique.')
        if dictionaries.exists():
            from px4_events import _definitions, MAX_ARTIFACT_BYTES
            (staging / 'event-dictionaries').mkdir()
            for source in sorted(dictionaries.iterdir()):
                if source.name.startswith('.dictionary-') and source.name.endswith('.partial'):
                    continue
                if not source.is_file() or source.is_symlink() or not DICTIONARY_NAME.fullmatch(source.name) or require_local_source(source).st_size > MAX_ARTIFACT_BYTES:
                    raise ValueError('Artefact de dictionnaire non sûr ; sauvegarde refusée.')
                with source.open('rb') as handle:
                    payload = handle.read(MAX_ARTIFACT_BYTES + 1)
                if hashlib.sha256(payload).hexdigest() != source.name[:64]:
                    raise ValueError('Empreinte du dictionnaire incorrecte.')
                _definitions(payload)
                (staging / 'event-dictionaries' / source.name).write_bytes(payload)
        sources = source_manifest(staging / "state" / "library.sqlite")
        if include_ulog:
            sources = collection_sources(root, sources, capture=staging / "state")
            (staging / "ulogs").mkdir()
            for source in sources:
                copied = False
                sizes = source.pop("_collectionSizes", {})
                for path_string in source["paths"]:
                    path = Path(path_string)
                    target = staging / "ulogs" / (source["logID"] + ".ulg")
                    try:
                        before = require_local_source(path)
                        if (not stat.S_ISREG(before.st_mode) or path.is_symlink()
                                or (path_string in sizes and before.st_size != sizes[path_string])):
                            continue
                        shutil.copyfile(path, target)
                        after = path.stat()
                        if stat_signature(before) != stat_signature(after):
                            target.unlink(missing_ok=True)
                            continue
                        if digest(target) != source["logID"]:
                            target.unlink(missing_ok=True)
                            continue
                    except OSError as error:
                        target.unlink(missing_ok=True)
                        if error.errno in (errno.ENOSPC, errno.EDQUOT):
                            raise
                        continue
                    source.update(archivePath=target.relative_to(staging).as_posix(), state="archived")
                    copied = True
                    break
                if not copied:
                    source["state"] = "unavailable"
        entries = []
        for path in sorted(staging.rglob("*")):
            name = path.relative_to(staging).as_posix()
            # macOS can materialize AppleDouble sidecars on FAT/exFAT.
            # Only managed data belongs in the manifest and in the ZIP.
            if safe_entry(name) and path.is_file():
                entries.append({"name": name, "sizeBytes": path.stat().st_size, "sha256": digest(path)})
        manifest = {"backupVersion": BACKUP_VERSION, "createdAt": now(), "includeUlog": bool(include_ulog),
                    "databaseVersions": versions, "files": entries, "sources": sources,
                    "missingSourceCount": sum(source["state"] == "unavailable" for source in sources)}
        atomic_json(staging / "manifest.json", manifest)
        archive_path = staging / "backup.zip"
        archive_path.touch(mode=0o600, exist_ok=False)
        with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            archive.write(staging / "manifest.json", "manifest.json")
            for entry in entries:
                archive.write(staging / entry["name"], entry["name"])
        # The captured SQLite files already exist in our private staging area.
        # Reuse their hash-matched bytes for the archive integrity check instead
        # of allocating a second full database copy beside every large backup.
        inspection = inspect_backup(archive_path, _database_files={name: staging / 'state' / name for name in versions})
        with archive_path.open("rb") as stream:
            try:
                os.fchmod(stream.fileno(), 0o600)
            except OSError as error:
                if error.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP):
                    raise
            private_stage = stat.S_IMODE(os.fstat(stream.fileno()).st_mode) == 0o600
            os.fsync(stream.fileno())
        require_replaceable_backup(destination)
        os.replace(archive_path, destination)
        private_result = stat.S_IMODE(destination.lstat().st_mode) == 0o600
        warnings = [record_verified_backup(root, destination, manifest)]
        if not (private_stage and private_result):
            warnings.append("Le volume ne garantit pas les permissions privées (0600) de la sauvegarde.")
        history_warning = ' '.join(filter(None, warnings)) or None
        return {"backupVersion": BACKUP_VERSION, "path": str(destination), "sha256": digest(destination),
                "sizeBytes": destination.stat().st_size, "logCount": sum(not source.get("collectionOnly") for source in sources),
                "archivedLogCount": sum(source["state"] == "archived" for source in sources),
                "missingSourceCount": manifest["missingSourceCount"], "inspection": inspection, 'preflight': preflight,
                'historyWarning': history_warning}


def backup_preflight(library, destination, include_ulog=False):
    """Conservative peak estimate on the actual staging/publication volume.

    Stat checks estimate availability and size; the subsequent capture/copy
    still verifies SQLite integrity, source stability and exact content SHA.
    A later ENOSPC cannot publish an incomplete backup.
    """
    began = time.perf_counter()
    root, destination = Path(library).resolve(), Path(destination).resolve()
    state_bytes, entries = 0, 0
    for name in database_names(root):
        state_bytes += (root / name).stat().st_size
        wal = root / (name + '-wal')
        if wal.is_file() and not wal.is_symlink():
            state_bytes += wal.stat().st_size
        entries += 1
    for name in CONFIG_NAMES:
        path = root / name
        if path.is_symlink():
            raise ValueError('Configuration liée : préflight de sauvegarde refusé.')
        if path.is_file():
            state_bytes += path.stat().st_size
            entries += 1
    dictionaries = root / 'event-dictionaries'
    if dictionaries.is_symlink():
        raise ValueError('Dossier de dictionnaires lié : préflight refusé.')
    if dictionaries.is_dir():
        for path in dictionaries.iterdir():
            if path.is_file() and not path.is_symlink() and DICTIONARY_NAME.fullmatch(path.name):
                state_bytes += path.stat().st_size
                entries += 1
    sources = collection_sources(root, source_manifest(root / 'library.sqlite')) if include_ulog else []
    source_bytes, missing = 0, 0
    for source in sources:
        sizes = []
        for path in source['paths']:
            try:
                attributes = require_local_source(path)
                if stat.S_ISREG(attributes.st_mode):
                    sizes.append(attributes.st_size)
            except OSError:
                pass
        if sizes:
            # A smaller stale alias must not underestimate a later valid copy.
            source_bytes += max(sizes)
            entries += 1
        else:
            missing += 1
    uncompressed = state_bytes + source_bytes
    required = 2 * uncompressed + (uncompressed + 49) // 50 + 2 * MAX_MANIFEST_BYTES + entries * 1024 + SPACE_RESERVE
    available = shutil.disk_usage(destination.parent).free
    result = {'estimate': 'conservative-peak', 'checkedAt': now(), 'estimatedRequiredBytes': required,
              'availableBytes': available, 'stateBytes': state_bytes, 'sourceBytes': source_bytes,
              'sourceCount': len(sources), 'missingSourceCount': missing, 'sourceValidation': 'stat-only; SHA verified during copy',
              'temporaryVolume': str(destination.parent), 'elapsedSeconds': time.perf_counter() - began}
    if available < required:
        raise ValueError(f'Espace insuffisant pour la sauvegarde : environ {required} octets nécessaires, {available} disponibles. Aucun backup incomplet publié.')
    return result


def safe_entry(name):
    parts = PurePosixPath(name).parts
    if not name or "\\" in name or "\x00" in name or name.startswith("/") or any(part in (".", "..") for part in name.split("/")):
        return False
    if len(parts) != 2 or parts[0] not in ("state", "ulogs", 'event-dictionaries'):
        return False
    if parts[0] == "state":
        return parts[1] in CONFIG_NAMES or DB_NAME.fullmatch(parts[1]) is not None
    if parts[0] == 'event-dictionaries':
        return DICTIONARY_NAME.fullmatch(parts[1]) is not None
    return re.fullmatch(r"[a-f0-9]{64}\.ulg", parts[1]) is not None


def validated_manifest(archive, *, extraction_root=None):
    infos = archive.infolist()
    names = [info.filename for info in infos]
    if len(infos) > MAX_ENTRIES or len(names) != len(set(names)) or names.count("manifest.json") != 1:
        raise ValueError("Archive de sauvegarde invalide : doublons, manifeste absent ou trop de fichiers.")
    if sum(info.file_size for info in infos) > MAX_BACKUP_BYTES:
        raise ValueError("La taille décompressée de la sauvegarde dépasse la limite.")
    if extraction_root is not None:
        required = sum(info.file_size + 4096 for info in infos)
        if shutil.disk_usage(extraction_root).free < required:
            raise ValueError(f'Espace insuffisant pour préparer la restauration : {required} octets nécessaires.')
    for info in infos:
        mode = info.external_attr >> 16
        if info.flag_bits & 1 or stat.S_ISLNK(mode) or info.is_dir() or (info.filename != "manifest.json" and not safe_entry(info.filename)):
            raise ValueError("Archive non sûre : chemin, chiffrement ou lien non pris en charge.")
    if archive.getinfo("manifest.json").file_size > MAX_MANIFEST_BYTES:
        raise ValueError("Manifeste de sauvegarde trop volumineux.")
    manifest = json.loads(archive.read("manifest.json"))
    if not isinstance(manifest, dict) or manifest.get("backupVersion") != BACKUP_VERSION:
        raise ValueError("Version de sauvegarde non prise en charge.")
    entries = manifest.get("files")
    if not isinstance(entries, list) or len(entries) != len(infos) - 1:
        raise ValueError("Le manifeste ne correspond pas aux fichiers de l’archive.")
    indexed = {}
    for entry in entries:
        if not isinstance(entry, dict) or not safe_entry(entry.get("name", "")) or entry["name"] in indexed:
            raise ValueError("Entrée de manifeste invalide.")
        size = entry.get("sizeBytes")
        if not isinstance(size, int) or isinstance(size, bool) or size < 0 or not re.fullmatch(r"[a-f0-9]{64}", str(entry.get("sha256", ""))):
            raise ValueError("Taille ou empreinte invalide dans le manifeste.")
        if entry['name'].startswith('state/') and PurePosixPath(entry['name']).name in CONFIG_NAMES and size > MAX_CONFIG_BYTES:
            raise ValueError('Configuration de sauvegarde trop volumineuse.')
        if entry['name'].startswith('event-dictionaries/') and (size > 4 * 1024 * 1024 or entry['sha256'] != PurePosixPath(entry['name']).name[:64]):
            raise ValueError('Dictionnaire sauvegardé hors budget ou incohérent.')
        indexed[entry["name"]] = entry
    if set(indexed) != set(names) - {"manifest.json"}:
        raise ValueError("L’archive contient des fichiers non déclarés.")
    for name, entry in indexed.items():
        if archive.getinfo(name).file_size != entry["sizeBytes"]:
            raise ValueError("Taille de fichier différente du manifeste.")
        checksum, count = hashlib.sha256(), 0
        with archive.open(name) as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                count += len(block)
                if count > entry["sizeBytes"]:
                    raise ValueError("Taille décompressée supérieure au manifeste.")
                checksum.update(block)
        if count != entry["sizeBytes"] or checksum.hexdigest() != entry["sha256"]:
            raise ValueError("Sauvegarde corrompue : empreinte de fichier incorrecte.")
        if name.startswith('event-dictionaries/'):
            from px4_events import _definitions
            payload = archive.read(name)
            if not payload.startswith(b'\xfd7zXZ\x00'):
                raise ValueError('Dictionnaire sauvegardé non compressé XZ.')
            _definitions(payload)
    sources = manifest.get("sources", [])
    if not isinstance(sources, list):
        raise ValueError("Liste des provenances de sauvegarde invalide.")
    for source in sources:
        if not isinstance(source, dict) or not re.fullmatch(r"[a-f0-9]{64}", str(source.get("logID", ""))):
            raise ValueError("Provenance ULog invalide dans le manifeste.")
        archived = source.get("archivePath")
        if archived is not None and (archived != "ulogs/" + source["logID"] + ".ulg" or archived not in indexed or indexed[archived]["sha256"] != source["logID"]):
            raise ValueError("Archive ULog incohérente avec son identifiant de contenu.")
        if not isinstance(source.get("paths"), list) or not all(isinstance(path, str) for path in source["paths"]):
            raise ValueError("Chemins de provenance invalides dans le manifeste.")
    return manifest


def inspect_backup(path, *, _database_files=None):
    require_local_source(path)
    with zipfile.ZipFile(path) as archive:
        manifest = validated_manifest(archive)
        versions = manifest.get("databaseVersions", {})
        if not isinstance(versions, dict):
            raise ValueError("Versions SQLite invalides dans le manifeste.")
        with tempfile.TemporaryDirectory(prefix="katalog-inspect-backup-") as temporary:
            for entry in manifest["files"]:
                name = entry["name"]
                filename = PurePosixPath(name).name
                if name.startswith("state/") and DB_NAME.fullmatch(filename):
                    captured = (_database_files or {}).get(filename)
                    if captured is not None and Path(captured).is_file() and not Path(captured).is_symlink() and digest(captured) == entry['sha256']:
                        target = Path(captured)
                    else:
                        target = Path(temporary) / filename
                        with archive.open(name) as source, target.open("xb") as destination:
                            shutil.copyfileobj(source, destination, length=1024 * 1024)
                    db = sqlite3.connect(target.as_uri() + "?mode=ro&immutable=1", uri=True)
                    try:
                        version = db.execute("PRAGMA user_version").fetchone()[0]
                        if version not in (0, 1) or versions.get(filename) != version:
                            raise ValueError("Version SQLite de sauvegarde non prise en charge ou incohérente.")
                        if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                            raise ValueError("Sauvegarde SQLite corrompue.")
                        if filename == 'library.sqlite':
                            import analyzer
                            analyzer.validate_analysis_revisions(db)
                        if filename == GCS_QUEUE:
                            for _ in gcs_rows(db):
                                pass
                    finally:
                        db.close()
                    if filename == GCS_QUEUE:
                        validate_gcs_writer(target)
                elif name.startswith("state/") and filename in CONFIG_NAMES:
                    if entry["sizeBytes"] > MAX_CONFIG_BYTES:
                        raise ValueError("Configuration de sauvegarde trop volumineuse.")
                    value = json.loads(archive.read(name))
                    validate_config(filename, value)
                    if filename in GCS_CONFIGS and value.get("queueStorageVersion") and GCS_QUEUE not in versions:
                        raise CorruptLibraryStateError("La file SQLite GCS déclarée est absente.")
                elif name.startswith('event-dictionaries/'):
                    from px4_events import _definitions, MAX_ARTIFACT_BYTES
                    if entry['sizeBytes'] > MAX_ARTIFACT_BYTES or entry['sha256'] != filename[:64]:
                        raise ValueError('Dictionnaire sauvegardé hors budget ou incohérent.')
                    payload = archive.read(name)
                    if not payload.startswith(b'\xfd7zXZ\x00'):
                        raise ValueError('Dictionnaire sauvegardé non compressé XZ.')
                    _definitions(payload)
    return {"backupVersion": manifest["backupVersion"], "createdAt": manifest.get("createdAt", ""),
            "databaseVersions": manifest.get("databaseVersions", {}), "fileCount": len(manifest["files"]),
            "logCount": sum(not source.get("collectionOnly") for source in manifest.get("sources", [])), "includeUlog": bool(manifest.get("includeUlog")),
            "missingSourceCount": manifest.get("missingSourceCount", 0),
            "uncompressedBytes": sum(entry["sizeBytes"] for entry in manifest["files"])}


def prepare_restored_state(staging, manifest, root, archive_directory):
    archived_sizes = {entry['name']: entry['sizeBytes'] for entry in manifest['files']}
    archived = {source['logID']: source['archivePath'] for source in manifest.get('sources', []) if source.get('archivePath')}

    def restore_job(job, size, usb=False):
        if usb:
            # A restore creates a new generation. The backup may contain the
            # verified new ULog; only the original writer owns its work file.
            pending = job.pop('pendingRecovery', None)
            if pending and not archived.get(job.get('sha256')) and isinstance(pending, dict):
                job['localPath'] = pending.get('previousPath')
                job['bytes'] = pending.get('previousBytes', 0)
                validate_job(job, usb=True)
        if usb and job['state'] == 'importing' and job.get('localPath') and job.get('sha256'):
            job.setdefault('analysisPending', True)
        if job['state'] in (ACTIVE_JOB_STATES if usb else GCS_ACTIVE_STATES):
            job.update(state="interrupted", error="Restauration : attendre une reprise explicite.")
        member = archived.get(job.get('sha256'))
        if job.get('localPath') and member and archived_sizes[member] == size:
            job['localPath'] = str(root / archive_directory / PurePosixPath(member).name)

    for name in sorted(CONFIG_NAMES):
        config = staging / "state" / name
        if not config.is_file():
            continue
        value = json.loads(config.read_bytes())
        validate_config(config.name, value)
        if config.name in (*GCS_CONFIGS, USB_QUEUE):
            if config.name in GCS_CONFIGS and value.get('queueStorageVersion') and not (staging / 'state' / GCS_QUEUE).is_file():
                raise CorruptLibraryStateError('La file SQLite GCS déclarée est absente.')
            value["reconnect"] = False
            value["queuePaused"] = True
            for job in value.get("queue", []):
                restore_job(job, job["log"]["size"] if config.name == USB_QUEUE else job["size"], usb=config.name == USB_QUEUE)
            atomic_json(config, value)
    for database in (staging / "state").iterdir():
        if not DB_NAME.fullmatch(database.name):
            continue
        db = sqlite3.connect(database)
        try:
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version not in (0, 1) or manifest.get("databaseVersions", {}).get(database.name) != version:
                raise ValueError("Version SQLite restaurée non prise en charge ou incohérente.")
            if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise ValueError("La base restaurée est corrompue.")
            if database.name == 'library.sqlite':
                import analyzer
                analyzer.validate_analysis_revisions(db)
            tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if database.name == "library.sqlite" and {"logs", "sources", "files"}.issubset(tables):
                for source in manifest.get("sources", []):
                    if source.get("archivePath") and db.execute("SELECT 1 FROM logs WHERE id=?", (source["logID"],)).fetchone():
                        staged = staging / source["archivePath"]
                        final = root / archive_directory / staged.name
                        attributes = staged.stat()
                        db.execute("INSERT OR IGNORE INTO sources(log_id,path) VALUES(?,?)", (source["logID"], str(final)))
                        db.execute("INSERT OR REPLACE INTO files(path,size,mtime_ns,ctime_ns,inode,log_id) VALUES(?,?,?,?,?,?)",
                                   (str(final), attributes.st_size, attributes.st_mtime_ns, attributes.st_ctime_ns, attributes.st_ino, source["logID"]))
            if database.name == GCS_QUEUE:
                for position, job in gcs_rows(db):
                    restore_job(job, job['size'])
                    payload = json.dumps(job, ensure_ascii=False, separators=(',', ':')).encode()
                    check_gcs_payload_size(payload)
                    db.execute('UPDATE transfers SET state=?,payload=? WHERE position=?', (job['state'], payload, position))
            for table in (() if database.name == GCS_QUEUE else ("jobs", "gcs_jobs", "collection_jobs", "transfers")):
                if table in tables and "state" in {row[1] for row in db.execute('PRAGMA table_info("' + table + '")')}:
                    states = sorted(ACTIVE_JOB_STATES)
                    db.execute('UPDATE "' + table + '" SET state=? WHERE state IN (' + ','.join('?' for _ in states) + ')', ("interrupted", *states))
            db.commit()
            if database.name == 'library.sqlite' and {'logs', 'sources', 'flight_details'}.issubset(tables):
                import library_repository
                library_repository.initialize(db)
            make_database_portable(db)
        finally:
            db.close()
        if database.name == GCS_QUEUE:
            validate_gcs_writer(database)


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def write_restore_journal(journal, record):
    atomic_json(journal, record)
    sync_directory(journal.parent)


def move_restore_entry(source, destination):
    """Order the file move durably before publishing the next journal phase."""
    os.replace(source, destination)
    sync_directory(source.parent)
    if destination.parent != source.parent:
        sync_directory(destination.parent)


def is_stored_content_corruption(error):
    if isinstance(error, (CorruptLibraryStateError, json.JSONDecodeError, UnicodeDecodeError)):
        return True
    return isinstance(error, sqlite3.DatabaseError) and (
        getattr(error, 'sqlite_errorcode', -1) & 0xff) in (sqlite3.SQLITE_CORRUPT, sqlite3.SQLITE_NOTADB)


def capture_state_files(root, destination_root, managed, *, reserve_for_backup=False):
    """Copy and verify managed bytes without opening any active SQLite file."""
    files = []
    for name in sorted(managed):
        if name == 'event-dictionaries':
            directory = root / name
            if directory.is_symlink() or not directory.is_dir():
                raise ValueError('Dossier de dictionnaires non sûr ; conservation refusée.')
            candidates = sorted(directory.iterdir())
        else:
            candidates = [root / (name + suffix) for suffix in
                          (('', '-wal', '-shm', '-journal') if DB_NAME.fullmatch(name) else ('',))]
        for path in candidates:
            if path.is_symlink():
                raise ValueError('Fichier lié symboliquement ; conservation brute refusée.')
            if not path.exists():
                continue
            attributes = path.stat()
            if not stat.S_ISREG(attributes.st_mode):
                raise ValueError('Fichier non régulier ; conservation brute refusée.')
            files.append((path, attributes))
    total = sum(value.st_size for _, value in files)
    required = total + SPACE_RESERVE
    if reserve_for_backup:
        # One raw working copy plus backup's database capture and ZIP, including
        # a conservative compression overhead, manifest and entry metadata.
        required += 2 * total + (total + 49) // 50 + 2 * MAX_MANIFEST_BYTES + len(files) * 1024
    if len(files) > MAX_ENTRIES or total > MAX_BACKUP_BYTES or shutil.disk_usage(destination_root.parent).free < required:
        raise ValueError('Espace ou budget insuffisant pour conserver les fichiers bruts.')
    destination_root.mkdir(exist_ok=True)
    entries = []

    def signature(attributes):
        return attributes.st_dev, attributes.st_ino, attributes.st_size, attributes.st_mtime_ns, attributes.st_ctime_ns

    for source, before in files:
        name = source.relative_to(root).as_posix()
        destination = destination_root / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        with source.open('rb') as reader, destination.open('xb') as writer:
            if signature(os.fstat(reader.fileno())) != signature(before):
                raise ValueError('Un fichier actif a changé avant sa conservation : ' + name)
            shutil.copyfileobj(reader, writer, length=1024 * 1024)
            writer.flush()
            os.fsync(writer.fileno())
        checksum = digest(destination)
        if checksum != digest(source) or signature(source.stat()) != signature(before):
            raise ValueError('La conservation brute ne correspond pas aux fichiers actifs : ' + name)
        entries.append({'name': name, 'sizeBytes': before.st_size, 'sha256': checksum,
                        'mtimeNs': before.st_mtime_ns, 'mode': stat.S_IMODE(before.st_mode)})
        sync_directory(destination.parent)
    sync_directory(destination_root)
    return entries


def preserve_raw_state(root, recovery, managed, validation_error):
    """Preserve unreadable bytes, without claiming a coherent SQLite backup."""
    entries = capture_state_files(root, recovery / 'raw-files', managed)
    manifest = {'preservationVersion': 1, 'kind': 'raw-unvalidated-state', 'createdAt': now(),
                'validationError': {'type': type(validation_error).__name__, 'message': str(validation_error),
                                    'sqliteCode': getattr(validation_error, 'sqlite_errorcode', None)},
                'files': entries}
    atomic_json(recovery / 'raw-manifest.json', manifest)
    sync_directory(recovery)


def restore(archive_path, library):
    """Validate, stage and swap managed files; preserve the root lease inode."""
    root = Path(library).resolve()
    if root.is_symlink():
        raise ValueError("Le dossier de bibliothèque ne doit pas être un lien symbolique.")
    journal = root / ".restore-journal.json"
    if journal.is_symlink():
        raise ValueError('Journal de restauration lié symboliquement ; opération refusée.')
    if journal.exists():
        raise ValueError("Une restauration interrompue nécessite une récupération avant de continuer.")
    require_local_source(archive_path)
    root.mkdir(parents=True, exist_ok=True)
    token = uuid.uuid4().hex
    recovery = root / ("recovery-" + token)
    archive_directory = "restored-ulogs-" + token
    with tempfile.TemporaryDirectory(prefix=".restore-staging-", dir=root) as temporary:
        staging = Path(temporary)
        with zipfile.ZipFile(archive_path) as archive:
            manifest = validated_manifest(archive, extraction_root=root)
            for entry in manifest["files"]:
                target = staging / entry["name"]
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(entry["name"]) as source, target.open("xb") as destination:
                    shutil.copyfileobj(source, destination, length=1024 * 1024)
        (staging / "state").mkdir(exist_ok=True)
        prepare_restored_state(staging, manifest, root, archive_directory)
        managed = set(database_names(root)) | {name for name in CONFIG_NAMES if (root / name).exists()}
        if (root / 'event-dictionaries').exists():
            managed.add('event-dictionaries')
        incoming = {PurePosixPath(entry["name"]).name for entry in manifest["files"]
                    if entry["name"].startswith("state/")}
        for name in set(managed) | incoming:
            if (root / name).is_symlink():
                raise ValueError("Fichier de bibliothèque lié symboliquement ; restauration refusée.")
        recovery.mkdir()
        # Even a read-only SQLite connection can rewrite a corrupt SHM file.
        # Validate the pre-restore backup on an owned copy, never active bytes.
        with tempfile.TemporaryDirectory(prefix='.before-capture-', dir=recovery) as temporary_before:
            captured = Path(temporary_before)
            capture_state_files(root, captured, managed, reserve_for_backup=True)
            try:
                # A crashed DELETE-mode writer needs rollback before a coherent
                # read. Only our disposable copy may be opened for that write.
                for name in database_names(captured):
                    if (captured / (name + '-journal')).exists():
                        connection = sqlite3.connect(captured / name)
                        try:
                            connection.execute('SELECT name FROM sqlite_master LIMIT 1').fetchall()
                        finally:
                            connection.close()
                backup(captured, recovery / "before.zip", include_ulog=False)
            except (ValueError, sqlite3.DatabaseError) as error:
                if not is_stored_content_corruption(error):
                    raise
                preserve_raw_state(root, recovery, managed, error)
        original = recovery / "original-files"
        original.mkdir()
        sync_directory(recovery)
        moved, installed = [], []
        record = {"restoreVersion": 1, "phase": "prepared", "recoveryDirectory": recovery.name,
                  "archiveDirectory": archive_directory, "moved": moved, "installed": installed}
        write_restore_journal(journal, record)
        try:
            for name in sorted(managed):
                for suffix in ("", "-wal", "-shm", "-journal") if DB_NAME.fullmatch(name) else ("",):
                    filename = name + suffix
                    if (root / filename).exists():
                        moved.append(filename)
                        write_restore_journal(journal, record)
                        move_restore_entry(root / filename, original / filename)
            for name in sorted(incoming):
                installed.append(name)
                write_restore_journal(journal, record)
                move_restore_entry(staging / "state" / name, root / name)
            if (staging / 'event-dictionaries').exists():
                installed.append('event-dictionaries')
                write_restore_journal(journal, record)
                move_restore_entry(staging / 'event-dictionaries', root / 'event-dictionaries')
            if (staging / "ulogs").exists():
                installed.append(archive_directory)
                write_restore_journal(journal, record)
                move_restore_entry(staging / "ulogs", root / archive_directory)
            record["phase"] = "complete"
            write_restore_journal(journal, record)
            recover_restore(root)
        except BaseException:
            # Read the durable phase, including a possibly published commit.
            # The same recovery is safe if this rollback is itself interrupted.
            recover_restore(root)
            raise
        history_warning = record_verified_backup(root, archive_path, manifest)
        return {"restoreVersion": 1, "recoveryDirectory": str(recovery), 'historyWarning': history_warning,
                "fileCount": len(incoming), "logCount": sum(not source.get("collectionOnly") for source in manifest.get("sources", [])),
                "archivedLogCount": sum(bool(source.get("archivePath")) for source in manifest.get("sources", [])),
                "missingSourceCount": manifest.get("missingSourceCount", 0), "jobsRestoredActive": False}


def recover_restore(library):
    """Recover an interrupted file swap under the caller's writer lease."""
    root = Path(library).resolve()
    journal = root / ".restore-journal.json"
    if journal.is_symlink():
        raise ValueError('Journal de restauration lié symboliquement ; opération refusée.')
    if not journal.exists():
        return {"restoreVersion": 1, "recovered": False}
    require_local_source(journal)
    record = json.loads(journal.read_bytes())
    if record.get("restoreVersion") != 1 or not re.fullmatch(r"recovery-[a-f0-9]{32}", record.get("recoveryDirectory", "")):
        raise ValueError("Journal de restauration invalide ; récupération automatique refusée.")
    recovery = root / record["recoveryDirectory"]
    if recovery.is_symlink() or not recovery.is_dir():
        raise ValueError("Dossier de récupération invalide.")
    archive_directory = record.get("archiveDirectory", "")
    if not re.fullmatch(r"restored-ulogs-[a-f0-9]{32}", archive_directory):
        raise ValueError("Dossier d’archives du journal invalide.")
    if record.get('phase') not in ('prepared', 'recovering-entrants', 'recovering-originals', 'complete'):
        raise ValueError('Phase du journal de restauration inconnue.')
    for names in (record.get("moved", []), record.get("installed", [])):
        if not isinstance(names, list):
            raise ValueError("Liste de fichiers du journal invalide.")
        for name in names:
            database = re.sub(r"-(?:wal|shm|journal)$", "", name) if isinstance(name, str) else ""
            if not isinstance(name, str) or (name not in (archive_directory, 'event-dictionaries') and name not in CONFIG_NAMES and not DB_NAME.fullmatch(database)):
                raise ValueError("Chemin de récupération non autorisé.")
        if len(names) != len(set(names)):
            raise ValueError('Fichier dupliqué dans le journal de restauration.')
    original = recovery / 'original-files'
    leftovers = recovery / 'interrupted-restored-files'
    for directory in (original, leftovers):
        if directory.is_symlink() or (directory.exists() and not directory.is_dir()):
            raise ValueError('Dossier de récupération invalide.')
    if not original.is_dir():
        raise ValueError('Les fichiers originaux de la restauration sont introuvables.')
    moved, installed = record.get('moved', []), record.get('installed', [])
    for name in set(moved + installed):
        if any((directory / name).is_symlink() for directory in (root, original, leftovers)):
            raise ValueError('Fichier de récupération lié symboliquement ; récupération refusée.')
    if record['phase'] != 'complete':
        for name in moved:
            if not (original / name).exists() and not (root / name).exists():
                raise ValueError('Fichier original manquant ; journal conservé : ' + name)
        if record['phase'] == 'prepared':
            record['phase'] = 'recovering-entrants'
            write_restore_journal(journal, record)
        if record['phase'] == 'recovering-entrants':
            leftovers.mkdir(exist_ok=True)
            sync_directory(recovery)
            for name in reversed(installed):
                target = root / name
                # A legacy v1 recovery may already have returned an original,
                # or the original move was only an intent when interrupted.
                if name in moved and not (original / name).exists():
                    continue
                if target.exists():
                    if (leftovers / name).exists():
                        raise ValueError('Deux fichiers à préserver ; journal conservé : ' + name)
                    move_restore_entry(target, leftovers / name)
            record['phase'] = 'recovering-originals'
            write_restore_journal(journal, record)
        for name in reversed(moved):
            source = original / name
            target = root / name
            if source.exists():
                if target.exists():
                    raise ValueError('Un fichier empêche la remise de l’original : ' + name)
                move_restore_entry(source, target)
        if any(not (root / name).exists() or (original / name).exists() for name in moved):
            raise ValueError('Récupération incomplète ; journal conservé.')
        if any((root / name).exists() for name in set(installed) - set(moved)):
            raise ValueError('Fichiers entrants encore actifs ; journal conservé.')
    elif any(not (root / name).exists() for name in installed) or any(not (original / name).exists() for name in moved):
        raise ValueError('Restauration complète non vérifiable ; journal conservé.')
    journal.unlink()
    sync_directory(root)
    return {"restoreVersion": 1, "recovered": True, "recoveryDirectory": str(recovery),
            "completedRestore": record.get("phase") == "complete"}
