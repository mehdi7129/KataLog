"""The signed predicate identifies both native jobs and both final containers."""
from hashlib import sha256
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from uuid import uuid4

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
SPEC = importlib.util.spec_from_file_location('promotion', TOOLS / 'qualify-promotion.py')
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class PromotionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        commit, tag = 'f' * 40, 'v0.9.1'
        manifest = self.root / 'KataLog-build-content.json'
        manifest.write_text('{}')
        digest = module.hash_file(manifest)
        proof = dict(commit=commit, attestedBuildContentSHA256=digest, sha256={})
        receipt = dict(commit=commit, harnessCommit=commit, runID='20', runAttempt='2', releaseTag=tag,
                       passed=True, nativeExecution=True, architecture='arm64', provenance=proof,
                       verifiedBundleManifests=dict(zip=digest, dmg=digest))
        for suffix in ('zip', 'dmg'):
            path = self.root / f'KataLog-0.9.1-macOS-arm64.{suffix}'
            path.write_bytes(suffix.encode())
            receipt[suffix + 'SHA256'] = proof['sha256'][path.name] = module.hash_file(path)
            receipt[suffix + 'Bytes'] = path.stat().st_size
        self.args = (self.root, self.root, tag, commit, receipt['zipSHA256'], receipt['dmgSHA256'], '20', '2')
        (self.root / 'provenance.json').write_text(json.dumps(proof))
        for replica in ('a', 'b'):
            host = dict(architecture='arm64', pythonArchitecture='arm64', macOS='27.1',
                        rosetta=False, bootSessionUUID=str(uuid4()), instanceScope='20',
                        instanceSHA256=sha256(('machine-' + replica).encode()).hexdigest())
            folder = self.root / ('smoke-arm64-macos-27-' + replica)
            folder.mkdir()
            (folder / 'native-host.json').write_text(json.dumps(host))
            (folder / 'summary.json').write_text(json.dumps(dict(receipt, nativeHost=host)))

    def test_exact_receipts_generate_self_contained_predicate(self):
        predicate = module.promotion(*self.args)
        self.assertEqual([r['nativeHost']['macOS'] for r in predicate['qualification']], ['27.1', '27.1'])
        self.assertEqual(predicate['containers']['zip']['sha256'], self.args[4])
        self.assertEqual(predicate['containers']['dmg']['bytes'], 3)

    def test_incomplete_or_duplicated_host_receipts_are_rejected(self):
        first = self.root / 'smoke-arm64-macos-27-a'
        second = self.root / 'smoke-arm64-macos-27-b'
        (second / 'native-host.json').unlink()
        with self.assertRaises(FileNotFoundError):
            module.promotion(*self.args)
        for file in ('summary.json', 'native-host.json'):
            (second / file).write_bytes((first / file).read_bytes())
        with self.assertRaisesRegex(ValueError, 'distinct native runner instances'):
            module.promotion(*self.args)

    def test_old_and_future_macos_receipts_are_rejected(self):
        target = self.root / 'smoke-arm64-macos-27-a'
        receipt = json.loads((target / 'summary.json').read_text())
        host = receipt['nativeHost']
        for version in ('26.9.9', '28.0', '27.invalid'):
            host['macOS'] = version
            (target / 'native-host.json').write_text(json.dumps(host))
            (target / 'summary.json').write_text(json.dumps(receipt))
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, 'macOS 27'):
                module.promotion(*self.args)

    def test_two_boots_and_system_versions_on_the_same_instance_are_rejected(self):
        first, second = (self.root / ('smoke-arm64-macos-27-' + replica) for replica in ('a', 'b'))
        host = json.loads((second / 'native-host.json').read_text())
        other = json.loads((first / 'native-host.json').read_text())
        self.assertNotEqual(host['bootSessionUUID'], other['bootSessionUUID'])
        host['instanceSHA256'] = other['instanceSHA256']
        (second / 'native-host.json').write_text(json.dumps(host))
        receipt = json.loads((second / 'summary.json').read_text())
        receipt['nativeHost'] = host
        (second / 'summary.json').write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, 'distinct native runner instances'):
            module.promotion(*self.args)

    def test_substituted_product_or_container_or_ci_attempt_is_rejected(self):
        path = self.root / 'smoke-arm64-macos-27-a/summary.json'
        original = json.loads(path.read_text())
        for field, replacement in [('commit', 'a' * 40), ('runAttempt', '1'), ('dmgBytes', 4),
                                   ('zipSHA256', '0' * 64), ('verifiedBundleManifests', {})]:
            with self.subTest(field=field):
                path.write_text(json.dumps(dict(original, **{field: replacement})))
                with self.assertRaises(ValueError):
                    module.promotion(*self.args)
        path.write_text(json.dumps(original))
        dmg = self.root / 'KataLog-0.9.1-macOS-arm64.dmg'
        dmg.write_bytes(b'DMG')
        with self.assertRaisesRegex(ValueError, 'dmg selected'):
            module.promotion(*self.args)

    def hosted_jobs(self):
        def job(replica, number):
            step = dict(name=module.SMOKE_STEP, status='completed', conclusion='success',
                        started_at='2026-01-03T12:00:10Z', completed_at='2026-01-03T12:02:30Z')
            return dict(name=f'Signed candidate ARM64 / macOS 27 / {replica}', id=number,
                        run_id=20, run_attempt=2, runner_id=number + 40, head_sha=self.args[3],
                        head_branch='main', runner_group_id=0, runner_group_name='GitHub Actions',
                        labels=['xcode-27'], status='completed', conclusion='success', steps=[step],
                        started_at='2026-01-03T12:00:00Z', completed_at='2026-01-03T12:05:00Z')
        return dict(total_count=2, jobs=[job('a', 1), job('b', 2)])

    def share_platform(self, *, same_boot=False):
        a, b = (self.root / f'smoke-arm64-macos-27-{key}' for key in ('a', 'b'))
        original = json.loads((a / 'native-host.json').read_text())
        receipt = json.loads((b / 'summary.json').read_text())
        host = receipt['nativeHost']
        host['instanceSHA256'] = original['instanceSHA256']
        if same_boot:
            host['bootSessionUUID'] = original['bootSessionUUID']
        (b / 'native-host.json').write_text(json.dumps(host))
        (b / 'summary.json').write_text(json.dumps(receipt))

    def test_concurrent_distinct_hosted_runners_can_share_a_platform_uuid(self):
        self.share_platform()
        response = self.hosted_jobs()
        response['jobs'].reverse()
        predicate = module.promotion(*self.args, github_jobs=response)
        self.assertEqual(predicate['hostedAssignments']['a']['runnerID'], 41)
        self.assertEqual(predicate['hostedAssignments']['b']['jobID'], 2)
        self.assertEqual(predicate['hostedAssignments']['b']['smokeStart'], '2026-01-03T12:00:10Z')

    def test_never_accept_one_boot_even_with_two_job_ids(self):
        self.share_platform(same_boot=True)
        with self.assertRaisesRegex(ValueError, 'distinct native runner sessions'):
            module.promotion(*self.args, github_jobs=self.hosted_jobs())

    def test_unrelated_duplicate_or_unsuccessful_assignments_are_rejected(self):
        for field, value in [('id', 1), ('runner_id', 41), ('runner_id', 0), ('runner_id', None),
                             ('runner_group_id', 9), ('runner_group_name', 'Private'),
                             ('labels', ['self-hosted']), ('head_branch', 'feature'),
                             ('head_sha', 'a' * 40), ('run_id', 22), ('run_attempt', 1),
                             ('status', 'in_progress'), ('conclusion', 'failure'), ('name', 'unrelated')]:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                jobs = self.hosted_jobs()
                jobs['jobs'][1][field] = value
                module.promotion(*self.args, github_jobs=jobs)

    def test_two_overlapping_jobs_do_not_suffice_without_overlapping_checks(self):
        self.share_platform()
        for field, value in [('started_at', '2026-01-03T12:02:30Z'),
                             ('started_at', '2026-01-03T12:03:00Z'),
                             ('started_at', '2026-01-03T11:59:00Z'), ('started_at', None),
                             ('completed_at', '2026-01-03T12:06:00Z'),
                             ('status', 'skipped'), ('conclusion', 'cancelled'), ('name', 'Other step')]:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                jobs = self.hosted_jobs()
                jobs['jobs'][1]['steps'][0].update(completed_at='2026-01-03T12:04:00Z')
                jobs['jobs'][1]['steps'][0][field] = value
                module.promotion(*self.args, github_jobs=jobs)

    def test_partial_or_ambiguous_github_response_is_rejected(self):
        jobs = self.hosted_jobs()
        jobs['total_count'] = 3
        with self.assertRaisesRegex(ValueError, 'Incomplete'):
            module.promotion(*self.args, github_jobs=jobs)
        jobs['jobs'].append(jobs['jobs'][0])
        with self.assertRaisesRegex(ValueError, 'one GitHub job'):
            module.promotion(*self.args, github_jobs=jobs)
        jobs = self.hosted_jobs()
        steps = jobs['jobs'][0]['steps']
        steps.append(steps[0])
        with self.assertRaisesRegex(ValueError, 'one native smoke step'):
            module.promotion(*self.args, github_jobs=jobs)
