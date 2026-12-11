#!/usr/bin/env python3
"""Bind native smoke receipts to the exact ZIP and DMG before attestation."""
import argparse
import json
from pathlib import Path
import re
from uuid import UUID

from bundle_provenance import hash_file


def promotion(assets, smoke, tag, commit, zip_hash, dmg_hash, run_id, attempt):
    if not (re.fullmatch(r'v\d+\.\d+\.\d+', tag) and re.fullmatch(r'[0-9a-f]{40}', commit)
            and re.fullmatch(r'[1-9]\d*', run_id) and re.fullmatch(r'[1-9]\d*', attempt)):
        raise ValueError('Invalid promotion identity.')
    proof = json.loads((assets / 'provenance.json').read_text())
    manifest_hash = hash_file(assets / 'KataLog-build-content.json')
    containers = {}
    for suffix, expected in (('zip', zip_hash), ('dmg', dmg_hash)):
        path = assets / f'KataLog-{tag[1:]}-macOS-arm64.{suffix}'
        size = path.stat().st_size
        if not size or hash_file(path) != expected:
            raise ValueError(f'Different or empty {suffix} selected for promotion.')
        containers[suffix] = dict(name=path.name, bytes=size, sha256=expected)
    matching = {path.name for suffix in containers for path in assets.glob(f'KataLog-*-macOS-arm64.{suffix}')}
    if matching != {item['name'] for item in containers.values()}:
        raise ValueError('Unexpected promotion subjects.')
    expected_hashes = {item['name']: item['sha256'] for item in containers.values()}
    if (proof['commit'] != commit or proof['attestedBuildContentSHA256'] != manifest_hash
            or proof['sha256'] != expected_hashes):
        raise ValueError('Build provenance does not match selected assets.')
    receipts = []
    boots, instances = set(), set()
    for replica in ('a', 'b'):
        folder = smoke / f'smoke-arm64-macos-27-{replica}'
        receipt = json.loads((folder / 'summary.json').read_text())
        host = json.loads((folder / 'native-host.json').read_text())
        if (receipt['passed'] is not True or receipt['nativeExecution'] is not True
                or receipt['provenance'] != proof or receipt['commit'] != commit
                or receipt['releaseTag'] != tag or receipt['architecture'] != 'arm64'
                or receipt['harnessCommit'] != commit or receipt['runID'] != run_id
                or receipt['runAttempt'] != attempt or receipt['nativeHost'] != host
                or not re.fullmatch(r'27(?:\.\d+){1,2}', host['macOS']) or host['rosetta'] is not False
                or host['architecture'] != 'arm64' or host['pythonArchitecture'] != 'arm64'
                or host['instanceScope'] != run_id or not re.fullmatch(r'[0-9a-f]{64}', host['instanceSHA256'])
                or receipt['verifiedBundleManifests'] != dict(zip=manifest_hash, dmg=manifest_hash)):
            raise ValueError(f'Invalid qualification receipt for macOS 27 instance {replica}.')
        for suffix, item in containers.items():
            if receipt[suffix + 'Bytes'] != item['bytes'] or receipt[suffix + 'SHA256'] != item['sha256']:
                raise ValueError(f'Native receipt does not match final {suffix}.')
        boots.add(UUID(host['bootSessionUUID']))
        instances.add(host['instanceSHA256'])
        receipts.append(receipt)
    if len(instances) != 2:
        raise ValueError('Expected two distinct native runner instances.')
    if len(boots) != 2:
        raise ValueError('Expected two distinct native runner sessions.')
    return dict(build=proof, containers=containers, qualification=receipts)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('assets', 'smoke', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    for name in ('tag', 'commit', 'zip-sha256', 'dmg-sha256', 'run-id', 'attempt'):
        parser.add_argument('--' + name, required=True)
    args = parser.parse_args()
    result = promotion(args.assets, args.smoke, args.tag, args.commit, args.zip_sha256,
                       args.dmg_sha256, args.run_id, args.attempt)
    with args.output.open('x') as stream:
        json.dump(result, stream, indent=2)
        stream.write('\n')
