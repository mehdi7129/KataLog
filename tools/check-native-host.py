#!/usr/bin/env python3
"""Assert the actual host/process architecture before a native qualification."""
import argparse
import hashlib
import json
import os
import platform
import plistlib
from pathlib import Path
import subprocess
from uuid import UUID


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--architecture', choices=('arm64',), required=True)
    parser.add_argument('--major', choices=('27',), default='27')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    translated = subprocess.run(['/usr/sbin/sysctl', '-in', 'sysctl.proc_translated'], capture_output=True, text=True)
    architecture = subprocess.check_output(['/usr/bin/uname', '-m'], text=True).strip()
    version = subprocess.check_output(['/usr/bin/sw_vers', '-productVersion'], text=True).strip()
    if (platform.system() != 'Darwin' or architecture != args.architecture or platform.machine() != args.architecture
            or translated.stdout.strip() == '1' or version.split('.')[0] != args.major):
        raise SystemExit('Runner natif / architecture / version macOS incorrects ; Rosetta ne qualifie pas cette recette.')
    result = dict(architecture=architecture, macOS=version, pythonArchitecture=platform.machine(), rosetta=False)
    boot = subprocess.check_output(['/usr/sbin/sysctl', '-n', 'kern.bootsessionuuid'], text=True).strip()
    result['bootSessionUUID'] = str(UUID(boot))
    # Use the native machine/VM identity. A second boot of the same instance
    # must not qualify as a second host. Keep its system UUID out of receipts.
    raw = subprocess.check_output(['/usr/sbin/ioreg', '-a', '-r', '-d', '1', '-c', 'IOPlatformExpertDevice'])
    platform_id = UUID(plistlib.loads(raw)[0]['IOPlatformUUID'])
    scope = os.environ.get('GITHUB_RUN_ID') or result['bootSessionUUID']
    result['instanceScope'] = scope
    result['instanceSHA256'] = hashlib.sha256(b'KataLog native host v1\x00' + scope.encode() + platform_id.bytes).hexdigest()
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))


if __name__ == '__main__':
    main()
