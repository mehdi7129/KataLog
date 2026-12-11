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
