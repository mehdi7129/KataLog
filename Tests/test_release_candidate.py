"""Reject final release assets that do not belong to the selected source commit."""
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
SPEC = importlib.util.spec_from_file_location('katalog_release_candidate', ROOT / 'tools/verify-release-candidate.py')
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class SeparateSourceCheckoutTests(unittest.TestCase):
    def test_source_identity_and_cleanliness_are_checked_in_product_checkout(self):
        with tempfile.TemporaryDirectory(prefix='katalog-source-identity-') as temporary:
            root = Path(temporary)
            def git(*args):
                return subprocess.check_output(['git', *args], cwd=root, text=True).strip()
            git('init', '-q')
            (root / 'product.txt').write_text('frozen')
            git('add', 'product.txt')
            git('-c', 'user.name=KataLog test', '-c', 'user.email=test@example.invalid',
                'commit', '-qm', 'synthetic product')
            commit = git('rev-parse', 'HEAD')
            self.assertEqual(release.checked_source_commit(root, commit), commit)
            subdirectory = root / 'nested'; subdirectory.mkdir()
            with self.assertRaisesRegex(ValueError, 'checkout root'):
                release.checked_source_commit(subdirectory, commit)
            with self.assertRaisesRegex(ValueError, 'differs'):
                release.checked_source_commit(root, '0' * 40)
            (root / 'product.txt').write_text('changed after checkout')
            with self.assertRaisesRegex(ValueError, 'local modifications'):
                release.checked_source_commit(root, commit)
            git('checkout', '--', 'product.txt')
            (root / 'untracked-input.py').write_text('unreviewed')
            with self.assertRaisesRegex(ValueError, 'untracked files'):
                release.checked_source_commit(root, commit)


class ReleaseCandidateTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='katalog-release-contract-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.app = self.root / 'KataLog.app'
        self.resource = self.app / 'Contents/Resources'
        self.resource.mkdir(parents=True)
        self.manifest_path = self.app / 'Contents/Helpers/KataLogEngine.app/Contents/Resources/runtime-manifest.json'
        self.manifest_path.parent.mkdir(parents=True)
        for path, value in {
            'project.yml': '        MARKETING_VERSION: 0.9.0\n        CURRENT_PROJECT_VERSION: 28\n',
            'updates/stable/public-key.txt': 'public-test-key\n',
            'Sources/KataLog/Resources/usb_collect.py': 'VERSION = "current"\n',
            'requirements-runtime.txt': 'runtime-input',
            'requirements-runtime-build.txt': 'build-input',
            'tools/engine-entry.py': 'entry-input',
            'tools/KataLogEngine.spec': 'spec-input',
        }.items():
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(value)
        self.source = self.root / 'Sources/KataLog/Resources/usb_collect.py'
        (self.resource / self.source.name).write_bytes(self.source.read_bytes())
        self.manifest = dict(architecture='arm64', minimumMacOS='27.0', sourceHashes={self.source.name: release.sha256(self.source)},
            requirementsHashes={name: release.sha256(self.root / name) for name in ('requirements-runtime.txt', 'requirements-runtime-build.txt')},
            buildInputHashes={name: release.sha256(self.root / 'tools' / name) for name in ('engine-entry.py', 'KataLogEngine.spec')})
        self.info = dict(CFBundleIdentifier='com.mehdiguiard.katalog', CFBundleShortVersionString='0.9.0',
            CFBundleVersion='28', LSMinimumSystemVersion='27.0', KatalogArchitecture='arm64', KatalogUpdateChannel='stable', KatalogUpdatesEnabled=True,
            SUFeedURL='https://raw.githubusercontent.com/mehdi7129/KataLog/main/updates/stable/appcast.xml', SUPublicEDKey='public-test-key')
        self.write()

    def write(self):
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(self.info))
        self.manifest_path.write_text(json.dumps(self.manifest))

    def validate(self, arch='arm64', tag='v0.9.0'):
        return release.validate_candidate_bundle(self.app, arch, tag, self.root)

    def test_provenance_requires_exact_assets_and_reviewed_build_attestation(self):
        archive = self.root / 'candidate.zip'
        dmg = self.root / 'candidate.dmg'
        manifest = self.root / release.BUILD_CONTENT
        archive.write_bytes(b'zip fixture')
        dmg.write_bytes(b'dmg fixture')
        manifest.write_text('{}')
        hashes = release.asset_hashes(archive, dmg, release.sha256(archive), release.sha256(dmg))
        commit = 'a' * 40
        with self.assertRaisesRegex(ValueError, 'Missing'):
            release.verify_provenance(manifest, hashes, commit)
        release.attestation_bundle(manifest).write_bytes(b'synthetic verifier input')
        with patch.object(release, 'run') as command:
            receipt = release.verify_provenance(manifest, hashes, commit)
        self.assertEqual(receipt, {'commit': commit, 'workflow': release.SIGNER_WORKFLOW, 'sha256': hashes,
                                   'attestedBuildContentSHA256': release.sha256(manifest)})
        command.assert_called_once_with(['gh', 'attestation', 'verify', manifest, '--repo', release.REPOSITORY,
            '--signer-workflow', release.SIGNER_WORKFLOW, '--signer-digest', commit,
            '--source-digest', commit, '--source-ref', 'refs/heads/main',
            '--deny-self-hosted-runners', '--bundle', release.attestation_bundle(manifest)])
        with patch.object(release, 'run', side_effect=subprocess.CalledProcessError(1, 'fixture')):
            with self.assertRaises(subprocess.CalledProcessError):
                release.verify_provenance(manifest, hashes, commit)
        dmg.write_bytes(b'wrong asset')
        with self.assertRaisesRegex(ValueError, 'hashes'):
            release.asset_hashes(archive, dmg, hashes[archive.name], hashes[dmg.name])

    def test_build_content_accepts_apple_receipts_but_rejects_replaced_native_code(self):
        from bundle_provenance import bundle_content
        source = self.root / 'fixture.c'
        executable = self.app / 'Contents/MacOS/KataLog'
        executable.parent.mkdir()

        def build(value):
            source.write_text(f'int main(void) {{ return {value}; }}')
            subprocess.run(['/usr/bin/clang', source, '-o', executable], check=True)

        build(0)
        manifest = self.root / 'manifest.json'
        manifest.write_text(json.dumps(bundle_content(self.app)))
        resigned = self.root / 'resigned-fixture'
        shutil.copy2(executable, resigned)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--identifier', 'example.fixture.resigned', resigned],
                       check=True, capture_output=True)
        resigned.replace(executable)
        (self.app / 'Contents/CodeResources').write_bytes(b'ticket fixture')
        signatures = self.app / 'Contents/_CodeSignature'
        signatures.mkdir()
        (signatures / 'CodeResources').write_bytes(b'seal fixture')
        # macOS versions disagree on which __LINKEDIT alignment bytes their
        # codesign removes. Manifest comparison cannot invoke that transform.
        with patch('subprocess.run', side_effect=AssertionError('External signature stripping')):
            release.verify_bundle_content(self.app, manifest)
        build(7)
        with self.assertRaisesRegex(ValueError, 'Contents/MacOS/KataLog'):
            release.verify_bundle_content(self.app, manifest)
        with executable.open('ab') as stream:
            stream.write(b'unexpected bytes after embedded signature')
        with self.assertRaisesRegex(ValueError, '__LINKEDIT'):
            bundle_content(self.app)

    def test_versioned_policy_requires_only_apple_silicon_checks(self):
        configuration = json.loads((ROOT / '.github/main-branch-protection.json').read_text())
        checks = configuration['required_status_checks']['checks']
        required = {'Tests ARM64 / macOS 27', 'Package ARM64 / macOS 27', 'Capacité ARM64 / macOS 27'}
        self.assertEqual(required, {check['context'] for check in checks if check['app_id'] == 15368})
        workflows = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertNotIn('intel', workflows.lower())
        self.assertNotIn('x86_64', workflows)
        capacity = (ROOT / '.github/workflows/capacity.yml').read_text()
        for name in required:
            self.assertIn('    name: ' + name + '\n', workflows + capacity)
        self.assertNotIn('paths:', capacity.split('  pull_request:', 1)[1].split('permissions:', 1)[0])
        self.assertIn('runs-on: xcode-27', capacity)
        self.assertIn('replica: [a, b]', workflows)
        smoke = workflows.split('  verify-signed:\n', 1)[1].split('  signed-qualification-receipts:\n', 1)[0]
        self.assertIn('permissions: {}', smoke)
        self.assertNotIn('GH_TOKEN', smoke)
        self.assertNotIn('secrets.', smoke)
        self.assertIn('needs: verify-signed-provenance', smoke)

    def test_only_apple_silicon_candidate_binds_exact_source_and_architecture(self):
        self.assertTrue(self.validate()['runtimeInputsMatchCheckout'])
        self.info['KatalogArchitecture'] = self.manifest['architecture'] = 'x86_64'
        self.info['SUFeedURL'] = self.info['SUFeedURL'].replace('/stable/', '/stable-intel/')
        self.write()
        with self.assertRaisesRegex(ValueError, 'Apple Silicon'):
            self.validate('x86_64')

    def test_relabelled_old_build_wrong_feed_key_or_preview_cannot_pass(self):
        changes = dict(CFBundleIdentifier='com.mehdiguiard.katalog.preview06', CFBundleShortVersionString='0.8.8',
            CFBundleVersion='27', KatalogArchitecture='x86_64', KatalogUpdateChannel='disabled',
            KatalogUpdatesEnabled=1, SUFeedURL=self.info['SUFeedURL'].replace('/stable/', '/stable-intel/'),
            SUPublicEDKey='different-key', KataLogUIReviewPreview=True)
        original = dict(self.info)
        for key, value in changes.items():
            with self.subTest(key=key):
                self.info = dict(original, **{key: value}); self.write()
                with self.assertRaises(ValueError): self.validate()
        self.info = original; self.write()
        with self.assertRaisesRegex(ValueError, 'project version'): self.validate(tag='v0.9.1')

    def test_old_self_consistent_packaged_python_is_rejected_against_checkout(self):
        copied = self.resource / self.source.name
        copied.write_text('VERSION = "old"\n')
        self.manifest['sourceHashes'][self.source.name] = release.sha256(copied)
        self.write()
        with self.assertRaisesRegex(ValueError, 'Python sources'): self.validate()

    def test_changed_runtime_inputs_and_helper_architecture_are_rejected(self):
        self.manifest['requirementsHashes']['requirements-runtime.txt'] = 'old'
        self.write()
        with self.assertRaisesRegex(ValueError, 'runtime inputs'): self.validate()
        self.manifest['architecture'] = 'x86_64'; self.write()
        with self.assertRaisesRegex(ValueError, 'helper architecture'): self.validate()

    def fake_app(self, body):
        executable = self.app / 'Contents/MacOS/KataLog'
        executable.parent.mkdir(parents=True, exist_ok=True)
        executable.write_text('#!' + sys.executable + ' -E\n' + body)
        executable.chmod(0o755)

    def test_launch_smoke_waits_for_sqlite_and_reaps_its_process_without_automation(self):
        marker = self.root / 'app.pid'
        self.fake_app('import os, pathlib, sqlite3, time\n'
            'assert not {"GH_TOKEN", "GITHUB_TOKEN", "KATALOG_SIGNING_TEST"}.intersection(os.environ)\n'
            'pathlib.Path(' + repr(str(marker)) + ').write_text(str(os.getpid()))\n'
            'library = pathlib.Path(os.environ["KATALOG_LIBRARY_DIR"]); library.mkdir(parents=True)\n'
            'db = sqlite3.connect(library / "library.sqlite"); db.execute("CREATE TABLE initialized (id INTEGER)"); db.commit(); db.close()\n'
            'while True: time.sleep(.1)\n')
        # This checks the harness lifecycle; the real Swift GUI is run on CI.
        with patch.dict(os.environ, {'GH_TOKEN': 'example', 'GITHUB_TOKEN': 'example',
                                     'KATALOG_SIGNING_TEST': 'example'}), \
             patch.object(release.subprocess, 'run', side_effect=OSError('No Automation permission')):
            proof = release.app_launch_smoke(self.app, self.root / 'proof', timeout=3, ready_observation=.1)
        self.assertTrue(proof['appLaunch'])
        self.assertEqual(proof['shutdown'], 'SIGTERM-launch-smoke-only')
        self.assertFalse(proof['visualInteractionTested'])
        with self.assertRaises(ProcessLookupError): os.kill(int(marker.read_text()), 0)

    def test_early_app_exit_never_produces_success_proof(self):
        self.fake_app('raise SystemExit(7)\n')
        output = self.root / 'failed-proof'
        with self.assertRaisesRegex(ValueError, 'before launch qualification: 7'):
            release.app_launch_smoke(self.app, output, timeout=3, ready_observation=.1)
        self.assertFalse((output / 'app-launch.json').exists())

    def test_extracted_zip_rejects_execute_bit_loss_on_either_binary(self):
        from bundle_provenance import bundle_content
        executables = ('Contents/MacOS/KataLog',
                       'Contents/Helpers/KataLogEngine.app/Contents/MacOS/KataLogEngine')
        for relative in executables:
            path = self.app / relative
            path.parent.mkdir(parents=True)
            path.write_bytes(b'executable fixture')
            path.chmod(0o755)
        (self.resource / 'link').symlink_to('usb_collect.py')
        manifest = self.root / release.BUILD_CONTENT
        manifest.write_text(json.dumps(bundle_content(self.app)))
        archive = self.root / 'fixture.zip'
        extracted = self.root / 'extracted'
        subprocess.run(['/usr/bin/ditto', '-c', '-k', '--norsrc', '--keepParent', self.app, archive], check=True)
        subprocess.run(['/usr/bin/ditto', '-x', '-k', archive, extracted], check=True)
        zip_app = extracted / self.app.name
        self.assertEqual(release.verify_extracted_bundles(zip_app, self.app, manifest),
                         dict(zip=release.sha256(manifest), dmg=release.sha256(manifest)))
        for relative in executables:
            with self.subTest(executable=relative):
                path = zip_app / relative
                path.chmod(0o655)
                self.assertEqual(release.bundle_files(zip_app), release.bundle_files(self.app))
                with self.assertRaisesRegex(ValueError, 'zip:.*' + relative):
                    release.verify_extracted_bundles(zip_app, self.app, manifest)
                path.chmod(0o755)

    def test_zip_dmg_comparison_keeps_symlink_target_and_content_identity(self):
        second = self.root / 'second'; second.mkdir()
        (second / 'same').write_text('bytes')
        (second / 'link').symlink_to('same')
        first = self.root / 'first'; first.mkdir()
        (first / 'same').write_text('bytes')
        (first / 'link').symlink_to('same')
        self.assertEqual(release.bundle_files(first), release.bundle_files(second))
        (second / 'link').unlink(); (second / 'link').symlink_to('../outside')
        self.assertNotEqual(release.bundle_files(first), release.bundle_files(second))


if __name__ == '__main__':
    unittest.main()
