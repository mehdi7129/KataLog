#!/usr/bin/env python3
"""Compare build content across Developer ID signing and stapling."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import sys

THIN = {b'\xcf\xfa\xed\xfe': '<', b'\xfe\xed\xfa\xcf': '>'}
FAT = {b'\xca\xfe\xba\xbe': ('>', False), b'\xbe\xba\xfe\xca': ('<', False),
       b'\xca\xfe\xba\xbf': ('>', True), b'\xbf\xba\xfe\xca': ('<', True)}
ABBREVIATED_TICKETS = {
    'Contents/CodeResources',
    'Contents/Helpers/KataLogEngine.app/Contents/CodeResources',
}


def hash_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def thin_digest(data, architecture=None):
    data = bytearray(data)
    order = THIN.get(bytes(data[:4]))
    if order is None or len(data) < 32:
        raise ValueError('Expected a 64-bit Mach-O slice.')
    cpu, subtype = struct.unpack_from(order + 'II', data, 4)
    if architecture is not None and (cpu, subtype) != architecture:
        raise ValueError('Universal binary architecture table differs from its slice.')
    count, size = struct.unpack_from(order + 'II', data, 16)
    end, offset = 32 + size, 32
    if end > len(data) or count > size // 8:
        raise ValueError('Invalid Mach-O load commands.')
    linkedit = signature = None
    content_end = end
    for _ in range(count):
        if offset + 8 > end:
            raise ValueError('Truncated Mach-O load command.')
        command, length = struct.unpack_from(order + 'II', data, offset)
        if length < 8 or length % 8 or offset + length > end:
            raise ValueError('Invalid Mach-O load command.')
        if command == 0x19:
            if length < 72:
                raise ValueError('Truncated Mach-O segment command.')
            virtual, file_offset, extent, maximum, initial, sections = struct.unpack_from(order + 'QQQIII', data, offset + 32)
            if data[offset + 8:offset + 24].rstrip(b'\0') == b'__LINKEDIT':
                if (linkedit or not extent or file_offset < end or file_offset + extent != len(data) or extent > virtual
                        or virtual - extent > 16 * 1024 ** 2 or maximum != 1 or initial != 1 or sections):
                    raise ValueError('Unexpected __LINKEDIT layout.')
                linkedit = offset, file_offset
            elif extent:
                content_end = max(content_end, file_offset + extent)
        if command == 0x1d:
            if signature or length != 16:
                raise ValueError('Unexpected Mach-O signature command.')
            start, size_on_disk = struct.unpack_from(order + 'II', data, offset + 8)
            signature = offset, start, size_on_disk
        offset += length
    if offset != end or not linkedit or not signature:
        raise ValueError('Incomplete Mach-O layout.')
    signature_command, start, size_on_disk = signature
    linkedit_command, file_offset = linkedit
    if start <= file_offset or start < content_end or start % 16 or size_on_disk < 12 or start + size_on_disk != len(data):
        raise ValueError('Signature must end the read-only __LINKEDIT segment.')
    magic, size = struct.unpack_from('>II', data, start)
    if magic != 0xfade0cc0 or not 12 <= size <= size_on_disk:
        raise ValueError('Unexpected embedded code signature envelope.')
    # Do not let the installed version of codesign choose how much alignment
    # padding to keep. Preserve every byte before the embedded signature.
    data[signature_command + 8:signature_command + 16] = b'\0' * 8
    extent = start - file_offset
    struct.pack_into(order + 'Q', data, linkedit_command + 32, extent)
    struct.pack_into(order + 'Q', data, linkedit_command + 48, extent)
    del data[start:]
    return hashlib.sha256(data).hexdigest()


def native_digest(data):
    layout = FAT.get(data[:4])
    if not layout:
        return ['thin', thin_digest(data)]
    order, wide = layout
    if len(data) < 8:
        raise ValueError('Invalid universal Mach-O header.')
    count = struct.unpack_from(order + 'I', data, 4)[0]
    entry_size = 32 if wide else 20
    start = 8 + count * entry_size
    if not 1 <= count <= 16 or start > len(data):
        raise ValueError('Invalid universal Mach-O architecture count.')
    slices, ranges = [], []
    for index in range(count):
        fields = struct.unpack_from(order + ('IIQQII' if wide else 'IIIII'), data, 8 + index * entry_size)
        cpu, subtype, offset, length, alignment, *reserved = fields
        if offset < start or offset + length > len(data) or alignment > 30 or offset % (1 << alignment):
            raise ValueError('Invalid universal Mach-O slice boundary.')
        ranges.append((offset, offset + length))
        slices.append([cpu, subtype, alignment, *reserved, thin_digest(data[offset:offset + length], (cpu, subtype))])
    for begin, end in sorted(ranges):
        if begin < start or any(data[start:begin]):
            raise ValueError('Unexpected content between Mach-O slices.')
        start = end
    if any(data[start:]):
        raise ValueError('Unexpected content after Mach-O slices.')
    return ['fat', order, wide, slices]


def bundle_content(app):
    """Hash all files, links and modes outside Apple's signing envelopes."""
    if not (app / 'Contents/Info.plist').is_file():
        raise ValueError('Expected a macOS app bundle.')
    payload = {}
    for path in sorted(app.rglob('*')):
        relative = path.relative_to(app).as_posix()
        attributes = path.lstat()
        if stat.S_ISLNK(attributes.st_mode):
            payload[relative] = ['symlink', os.readlink(path)]
            continue
        if stat.S_ISDIR(attributes.st_mode):
            continue
        if not stat.S_ISREG(attributes.st_mode):
            raise ValueError('Unexpected special file in app bundle.')
        if relative in ABBREVIATED_TICKETS or path.parent.name == '_CodeSignature' and path.name == 'CodeResources':
            continue
        with path.open('rb') as stream:
            magic = stream.read(4)
        content = native_digest(path.read_bytes()) if magic in THIN or magic in FAT else ['file', hash_file(path)]
        payload[relative] = [attributes.st_mode & 0o111, content]
    return {'version': 2, 'payload': payload}


def verify_bundle_content(app, manifest):
    expected = json.loads(manifest.read_text())
    actual = bundle_content(app)
    if actual != expected:
        reference = expected.get('payload', {})
        differences = sorted(name for name in actual['payload'].keys() | reference.keys()
                             if actual['payload'].get(name) != reference.get(name))
        raise ValueError('Signed app differs from the attested build: ' + ', '.join(differences[:12]))


if __name__ == '__main__':
    app, output = map(Path, sys.argv[1:])
    output.write_text(json.dumps(bundle_content(app), ensure_ascii=False, sort_keys=True) + '\n')
