#!/usr/bin/env python3
"""Bind native smoke receipts to the exact ZIP and DMG before attestation."""
import argparse
from datetime import datetime
import json
from pathlib import Path
import re
from uuid import UUID

from bundle_provenance import hash_file


SMOKE_STEP = 'Check signatures and notarization before the native smoke'


def _success(record):
    return record['status'] == 'completed' and record['conclusion'] == 'success'


def _utc(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z', value):
        raise ValueError('Expected a UTC timestamp from GitHub.')
    return datetime.strptime(value, '%Y-%m-%dT%H:%M:%SZ')


def hosted_assignments(response, commit, run_id, attempt, *, require_overlap):
    """Use the Actions control plane, never a runner-supplied name or job number."""
    jobs = response['jobs']
    if response['total_count'] != len(jobs):
        raise ValueError('Incomplete GitHub job list.')
    result = {}
    for replica in ('a', 'b'):
        name = 'Signed candidate ARM64 / macOS 27 / ' + replica
        matches = [item for item in jobs if item['name'] == name]
        if len(matches) != 1:
            raise ValueError(f'Expected one GitHub job for {replica}.')
        job = matches[0]
        if (not _success(job) or job['head_sha'] != commit or job['head_branch'] != 'main'
                or job['run_id'] != int(run_id) or job['run_attempt'] != int(attempt)
                or job['labels'] != ['xcode-27'] or job['runner_group_name'] != 'GitHub Actions'
                or job['runner_group_id'] != 0
                or any(type(job[k]) is not int or job[k] <= 0 for k in ('id', 'runner_id'))):
            raise ValueError(f'Invalid hosted runner assignment for {replica}.')
        steps = [item for item in job['steps'] if item['name'] == SMOKE_STEP]
        if len(steps) != 1:
            raise ValueError(f'Expected one native smoke step for {replica}.')
        step = steps[0]
        if (not _success(step) or not (_utc(job['started_at']) <= _utc(step['started_at'])
                < _utc(step['completed_at']) <= _utc(job['completed_at']))):
            raise ValueError(f'Invalid native smoke interval for {replica}.')
        result[replica] = dict(jobID=job['id'], runnerID=job['runner_id'],
                               smokeStart=step['started_at'], smokeEnd=step['completed_at'])
    if any(result['a'][key] == result['b'][key] for key in ('jobID', 'runnerID')):
        raise ValueError('Expected two distinct GitHub-hosted runners.')
    # Cloned macOS VMs may report the same IOPlatformUUID. A reboot cannot
    # account for two distinct boot sessions executing these steps concurrently.
    if require_overlap and max(j['smokeStart'] for j in result.values()) >= min(
            j['smokeEnd'] for j in result.values()):
        raise ValueError('Shared platform identity requires concurrent native smoke steps.')
    return result


def promotion(assets, smoke, tag, commit, zip_hash, dmg_hash, run_id, attempt, *, github_jobs=None):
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
    predicate = dict(build=proof, containers=containers, qualification=receipts)
    if github_jobs is not None:
        predicate['hostedAssignments'] = hosted_assignments(
            github_jobs, commit, run_id, attempt, require_overlap=len(instances) != 2)
    elif len(instances) != 2:
        raise ValueError('Expected two distinct native runner instances.')
    if len(boots) != 2:
        raise ValueError('Expected two distinct native runner sessions.')
    return predicate


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('assets', 'smoke', 'output', 'github-jobs'):
        parser.add_argument('--' + name, type=Path, required=True)
    for name in ('tag', 'commit', 'zip-sha256', 'dmg-sha256', 'run-id', 'attempt'):
        parser.add_argument('--' + name, required=True)
    args = parser.parse_args()
    jobs = json.loads(args.github_jobs.read_text())
    if not isinstance(jobs, dict):
        raise SystemExit('Expected a GitHub Actions jobs response.')
    result = promotion(args.assets, args.smoke, args.tag, args.commit, args.zip_sha256,
                       args.dmg_sha256, args.run_id, args.attempt,
                       github_jobs=jobs)
    with args.output.open('x') as stream:
        json.dump(result, stream, indent=2)
        stream.write('\n')
