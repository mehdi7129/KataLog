"""Local recording names and times. Never used for remote requests or resume IDs."""
import contextlib
from datetime import datetime, timezone
import io
import json
import os
from pathlib import Path
import sqlite3
import struct
import unicodedata


CLOCK_TOPICS = ('sensor_gps', 'vehicle_gps_position', 'dance_status')
MAX_CLOCK_BYTES = 64 * 1024 * 1024


def large_log_metadata(stream, size):
    """Keep just the clock and identity records for downloads above the import budget.

    A pyulog topic filter alone still retains all text, parameters and multi-info
    messages. Bound the in-memory input and let pyulog decode the original fields.
    Never infer a clock from just a prefix, which could miss a later GPS jump.
    """
    header = stream.read(16)
    if len(header) != 16 or header[7] > 1:
        raise ValueError('Unsupported ULog header')
    output = io.BytesIO()
    output.write(header)
    selected = set()
    topics = {name.encode() for name in CLOCK_TOPICS}
    remaining = size - len(header)
    while remaining:
        frame = stream.read(3)
        length, kind = struct.unpack('<Hc', frame)
        remaining -= length + 3
        if remaining < 0:
            raise ValueError('Truncated ULog record')
        data = stream.read(length)
        if len(data) != length:
            raise ValueError('Incomplete ULog record')
        if kind == b'B':
            # Absolute append offsets cannot be used in a reduced stream.
            if len(data) < 40 or any(data[8:16]):
                raise ValueError('Unsupported flags or appended sections')
        elif kind == b'A':
            if data[3:] not in topics:
                selected.discard(data[1:3])
                continue
            selected.add(data[1:3])
        elif kind == b'D':
            if data[:2] not in selected:
                continue
        elif kind == b'R':
            selected.discard(data[:2])
            continue
        elif kind not in (b'F', b'I'):
            continue
        if output.tell() + length + 3 > MAX_CLOCK_BYTES:
            raise ValueError('Clock metadata exceeds budget')
        output.write(frame)
        output.write(data)
    output.seek(0)
    return output


def component(value):
    """One portable component with room for the clock, collision suffix and receipt."""
    if not isinstance(value, str):
        return ''
    text = unicodedata.normalize('NFC', value)
    result = []
    length = 0
    for ch in text:
        if not ch.isprintable() or ch in '<>:"/\\|?*':
            ch = '_'
        length += len(unicodedata.normalize('NFD', ch).encode())
        if length > 96:
            break
        result.append(ch)
    return ''.join(result).strip(' .')


def stock_numbers(library):
    file = library / 'annotations.json'
    if file.is_symlink() or not file.is_file():
        return {}
    try:
        data = json.loads(file.read_bytes())
        if isinstance(data, dict) and data.get('schemaVersion', 1) == 1 and isinstance(data.get('stockNumbers'), dict):
            return data['stockNumbers']
    except (OSError, ValueError, RecursionError):
        pass
    return {}


def linked_uuids(library, controller):
    """Use History's local controller evidence, also for an unplugged USB device."""
    path = library / 'library.sqlite'
    if not controller or not path.is_file() or path.is_symlink():
        return set()
    try:
        with contextlib.closing(sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=1)) as db:
            rows = db.execute("""SELECT DISTINCT gcs_uuid FROM kl_logs
                WHERE drone_id=? AND gcs_status<>'rejected' AND gcs_uuid IS NOT NULL LIMIT 2""", (controller,))
            return {row[0] for row in rows if isinstance(row[0], str)}
    except (OSError, sqlite3.Error):
        return set()


def alias_for(library, source, ulog):
    import analyzer
    from library_repository import matches_aqua_controller

    numbers = stock_numbers(library)
    if not numbers:
        return ''
    usb = source.get('transport') == 'usb-mavlink-log'
    requested = None if usb else source['uuid']
    info = ulog.msg_info_dict if ulog else {}
    controller = analyzer.clean_name(info.get('sys_uuid'))
    legacy = numbers.get('ulog:' + controller) if controller else None
    topics = ulog.data_list if ulog else []
    recorded = analyzer.gcs_uuid(topics, info, [])
    if recorded:
        # The directly recorded key takes precedence in the analysis, too.
        if legacy and linked_uuids(library, controller) - {recorded}:
            legacy = None
        return component(numbers.get('gcs:' + recorded, legacy))
    if any(d.name == 'dance_status' for d in topics):
        return component(legacy)  # Rejected identity, no propagation.
    linked = linked_uuids(library, controller)
    if requested:
        if analyzer.clean_name(info.get('ver_hw')) == 'SYSTORK_AQUADRONE' and not matches_aqua_controller(controller, requested):
            return component(legacy)
        linked.add(requested)
    if len(linked) == 1:
        return component(numbers.get('gcs:' + next(iter(linked)), legacy))
    return component(legacy)


def describe(stream, source, library, *, interrupt):
    """Compute exactly the UTC start used by History, not the first GPS fix."""
    import analyzer

    ulog = None
    stamp = None
    try:
        if source['size'] > analyzer.MAX_IMPORT_FILE_BYTES:
            stream = large_log_metadata(stream, source['size'])
        # pyulog can print diagnostics; the collector's stdout is JSONL.
        with open(os.devnull, 'w') as sink, contextlib.redirect_stdout(sink):
            ulog = analyzer.ULog(stream, message_name_filter_list=CLOCK_TOPICS)
        stamp = analyzer.gps_date(ulog.data_list, ulog.start_timestamp / 1e6, [])
    except (interrupt, OSError):
        raise
    except Exception:
        # pyulog also raises plain Exception for unsupported header flags.
        # Analysis will report the problem; keep the verified download.
        ulog = None
    alias = alias_for(Path(library), source, ulog)
    if stamp:
        return alias, stamp, 'gps'
    if source.get('transport') == 'usb-mavlink-log':
        epoch = source['timeUTC']
        if 946684800 <= epoch < 4102444800:
            return alias, datetime.fromtimestamp(epoch, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'), 'usb'
        return alias, '', 'unknown'
    stamp, origin = analyzer.path_date(source['path'])
    return alias, stamp, origin


def filename(original, alias, stamp):
    if not alias:
        return original
    # A calendar date from a card path is local wall time, not a UTC claim.
    label = datetime.fromisoformat(stamp.removesuffix('Z')).strftime('%Y-%m-%d__%H_%M_%S') if stamp else component(Path(original).stem)
    return f'{alias}__{label or "log"}.ulg'
