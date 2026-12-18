#!/usr/bin/env python3
"""Qualify locally signed draft-release assets on their native CI host.

The execution harness takes locally staged assets and a verified provenance receipt.
"""
import argparse
from contextlib import closing
import hashlib
import json
import os
import plistlib
import posixpath
from pathlib import Path, PurePosixPath
import re
import signal
import stat
import sqlite3
import subprocess
import sys
import tempfile
import time
import zipfile

from bundle_provenance import verify_bundle_content
from dmg_mount import readonly_mount

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = 'mehdi7129/KataLog'
SIGNER_WORKFLOW = REPOSITORY + '/.github/workflows/ci.yml'
BUILD_CONTENT = 'KataLog-build-content.json'


def asset_hashes(archive, dmg, zip_hash, dmg_hash):
    calculated = {archive.name: sha256(archive), dmg.name: sha256(dmg)}
    if calculated != {archive.name: zip_hash, dmg.name: dmg_hash}:
        raise ValueError('Candidate hashes do not match the explicitly selected assets.')
    return calculated


def attestation_bundle(asset):
    return asset.with_name(asset.name + '.attestation.jsonl')


def fetch_attestations(assets, hashes):
    for asset in assets:
        run(['gh', 'attestation', 'download', asset, '--repo', REPOSITORY], cwd=asset.parent)
        downloaded = asset.parent / ('sha256:' + hashes[asset.name] + '.jsonl')
        downloaded.rename(attestation_bundle(asset))


def verify_provenance(manifest, hashes, commit):
    bundle = attestation_bundle(manifest)
    if (not manifest.is_file() or manifest.stat().st_size > 4 * 1024 * 1024
            or not bundle.is_file() or bundle.stat().st_size > 16 * 1024 * 1024):
        raise ValueError('Missing or oversized cryptographic build provenance.')
    run(['gh', 'attestation', 'verify', manifest, '--repo', REPOSITORY,
         '--signer-workflow', SIGNER_WORKFLOW, '--signer-digest', commit,
         '--source-digest', commit, '--source-ref', 'refs/heads/main',
         '--deny-self-hosted-runners', '--bundle', bundle])
    return {'commit': commit, 'workflow': SIGNER_WORKFLOW, 'sha256': hashes,
            'attestedBuildContentSHA256': sha256(manifest)}


def run(arguments, **kwargs):
    return subprocess.run([str(value) for value in arguments], check=True, **kwargs)


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def bundle_files(root):
    return {str(path.relative_to(root)): ('symlink:' + os.readlink(path) if path.is_symlink() else sha256(path))
            for path in root.rglob('*') if path.is_symlink() or path.is_file()}


def verify_extracted_bundles(archive_app, image_app, manifest):
    digest = sha256(manifest)
    verified = {}
    for origin, app in (('zip', archive_app), ('dmg', image_app)):
        try:
            verify_bundle_content(app, manifest)
        except ValueError as error:
            raise ValueError(f'{origin}: {error}') from error
        verified[origin] = digest
    if bundle_files(archive_app) != bundle_files(image_app):
        raise ValueError('ZIP and DMG contain different app bundle bytes or symlinks.')
    return verified


def checked_source_commit(source_root, expected):
    top = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], cwd=source_root, text=True).strip()
    if Path(top).resolve() != Path(source_root).resolve():
        raise ValueError('The candidate source must be a Git checkout root.')
    commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source_root, text=True).strip()
    if commit != expected:
        raise ValueError('The checked-out source differs from the candidate commit.')
    if subprocess.check_output(['git', 'status', '--porcelain'], cwd=source_root, text=True).strip():
        raise ValueError('The candidate source checkout has local modifications or untracked files.')
    return commit



def validate_candidate_bundle(app, architecture, release_tag, root=ROOT):
    """Bind the final bundle to the reviewed source, release and update route."""
    settings = dict(re.findall(r'^        (MARKETING_VERSION|CURRENT_PROJECT_VERSION): (.+)$',
                               (root / 'project.yml').read_text(), re.MULTILINE))
    version, build = settings['MARKETING_VERSION'], settings['CURRENT_PROJECT_VERSION']
    if release_tag != 'v' + version:
        raise ValueError('Release tag differs from the checked-out project version.')
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if architecture != 'arm64':
        raise ValueError('Signed qualification requires Apple Silicon (arm64).')
    expected = dict(CFBundleIdentifier='com.mehdiguiard.katalog', CFBundleShortVersionString=version,
                    CFBundleVersion=build, KatalogArchitecture=architecture, LSMinimumSystemVersion='27.0', KatalogUpdateChannel='stable',
                    KatalogUpdatesEnabled=True,
                    SUFeedURL='https://raw.githubusercontent.com/mehdi7129/KataLog/main/updates/' + 'stable/appcast.xml',
                    SUPublicEDKey=(root / 'updates/stable/public-key.txt').read_text().strip())
    for name, value in expected.items():
        if type(info.get(name)) is not type(value) or info.get(name) != value:
            raise ValueError('Final bundle release metadata differs: ' + name)
    if info.get('KataLogUIReviewPreview'):
        raise ValueError('A preview cannot qualify as a stable release.')
    manifest = json.loads((app / 'Contents/Helpers/KataLogEngine.app/Contents/Resources/runtime-manifest.json').read_text())
    if manifest.get('architecture') != architecture:
        raise ValueError('Final helper architecture differs from the selected asset.')
    if manifest.get('minimumMacOS') != '27.0':
        raise ValueError('Final helper macOS minimum differs from the selected target.')
    sources = {path.name: sha256(path) for path in (root / 'Sources/KataLog/Resources').glob('*.py')}
    bundled_sources = {path.name: sha256(path) for path in (app / 'Contents/Resources').glob('*.py')}
    requirements = {name: sha256(root / name) for name in ('requirements-runtime.txt', 'requirements-runtime-build.txt')}
    build_inputs = {name: sha256(root / 'tools' / name) for name in ('engine-entry.py', 'KataLogEngine.spec')}
    if not sources or manifest.get('sourceHashes') != sources or bundled_sources != sources:
        raise ValueError('Final Python sources do not match the exact checked-out commit.')
    if manifest.get('requirementsHashes') != requirements or manifest.get('buildInputHashes') != build_inputs:
        raise ValueError('Final runtime inputs do not match the exact checked-out commit.')
    return dict(version=version, build=build, architecture=architecture, sourceModules=len(sources),
                runtimeInputsMatchCheckout=True, updateFeed=expected['SUFeedURL'])



def app_launch_smoke(app, output, timeout=30, ready_observation=2):
    """Launch the actual Swift app with an empty isolated library after eject."""
    output.mkdir(parents=True, exist_ok=True)
    crashes = Path.home() / 'Library/Logs/DiagnosticReports'
    before = set(crashes.glob('KataLog*'))
    with tempfile.TemporaryDirectory(prefix='katalog-native-ui-', dir='/private/tmp') as temporary:
        library = Path(temporary) / 'library'
        home = Path(temporary) / 'home'; home.mkdir()
        environment = {'HOME': str(home), 'CFFIXED_USER_HOME': str(home),
                       'TMPDIR': temporary, 'PATH': '/usr/bin:/bin', 'LANG': 'en_US.UTF-8'}
        environment.update(KATALOG_LIBRARY_DIR=str(library), PYTHONHOME='/invalid-katalog-python', PYTHONPATH='/invalid-katalog-modules')
        with (output / 'app-stdout.log').open('wb') as stdout, (output / 'app-stderr.log').open('wb') as stderr:
            process = subprocess.Popen([str(app / 'Contents/MacOS/KataLog')], env=environment,
                                       stdout=stdout, stderr=stderr, start_new_session=True)
            shutdown = None
            try:
                deadline, ready_at = time.monotonic() + timeout, None
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        raise ValueError('Native Swift app exited before launch qualification: ' + str(process.returncode))
                    database = library / 'library.sqlite'
                    if database.is_file():
                        try:
                            with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=.1)) as connection:
                                healthy = connection.execute('PRAGMA quick_check').fetchone() == ('ok',)
                                initialized = connection.execute('SELECT count(*) FROM sqlite_master WHERE type = "table"').fetchone()[0] > 0
                            if healthy and initialized:
                                ready_at = ready_at or time.monotonic()
                        except sqlite3.Error:
                            pass
                    if ready_at is not None and time.monotonic() - ready_at >= ready_observation:
                        break
                    time.sleep(.1)
                else:
                    raise ValueError('Native Swift app did not initialize its isolated SQLite library within the launch deadline.')
                # Target this exact PID; never quit another installed KataLog app.
                script = 'ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationWithProcessIdentifier(' + str(process.pid) + ').terminate;'
                try:
                    subprocess.run(['/usr/bin/osascript', '-l', 'JavaScript', '-e', script],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                    process.wait(timeout=5)
                    if process.returncode != 0:
                        raise ValueError('Native Swift app crashed while closing: ' + str(process.returncode))
                    shutdown = 'NSRunningApplication.terminate'
                except (subprocess.TimeoutExpired, OSError):
                    process.send_signal(signal.SIGTERM)
                    process.wait(timeout=5)
                    if process.returncode not in (0, -signal.SIGTERM):
                        raise ValueError('Native Swift app exited abnormally during fallback shutdown.')
                    shutdown = 'SIGTERM-launch-smoke-only'
            finally:
                # Include any helper children in this invocation's private group.
                try: os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError: pass
                try: process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL); process.wait(timeout=5)
        new_crashes = sorted(path.name for path in set(crashes.glob('KataLog*')) - before if path.is_file())
        if new_crashes:
            raise ValueError('New KataLog crash diagnostics appeared during launch: ' + ', '.join(new_crashes))
        result = dict(appLaunch=True, nativeSwiftApp=True, isolatedLibraryInitialized=True,
                      databaseQuickCheck=True, shutdown=shutdown, exitCode=process.returncode,
                      newCrashReports=new_crashes, visualInteractionTested=False)
        (output / 'app-launch.json').write_text(json.dumps(result, indent=2) + '\n')
        return result


def validate_zip_layout(source):
    entries = source.infolist()
    paths = set()
    links = set()
    for entry in entries:
        path = PurePosixPath(entry.filename)
        if (path.is_absolute() or '..' in path.parts or not path.parts or path.parts[0] != 'KataLog.app'
                or path in paths or entry.flag_bits & 1):
            raise ValueError('Unexpected archive path.')
        paths.add(path)
        mode = stat.S_IFMT(entry.external_attr >> 16)
        if mode not in (0, stat.S_IFREG, stat.S_IFDIR, stat.S_IFLNK):
            raise ValueError('Unexpected archive entry type.')
        if mode == stat.S_IFLNK:
            if entry.file_size > 4096:
                raise ValueError('Oversized bundle symlink.')
            target = source.read(entry).decode('utf-8')
            normalized = posixpath.normpath(posixpath.join(str(path.parent), target))
            if not normalized.startswith('KataLog.app/') or not target or target.startswith('/'):
                raise ValueError('Bundle symlink escapes the archive root.')
            links.add(path)
    if any(links.intersection(path.parents) for path in paths):
        raise ValueError('Archive cannot extract children through bundle symlinks.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--architecture', choices=('arm64',), required=True)
    parser.add_argument('--release-tag', required=True)
    parser.add_argument('--commit', required=True)
    parser.add_argument('--source-root', type=Path, default=ROOT,
                        help='Clean checkout of the exact product commit; the qualification harness may be newer.')
    parser.add_argument('--zip-sha256', required=True)
    parser.add_argument('--dmg-sha256', required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--assets', type=Path, required=True)
    parser.add_argument('--phase', choices=('fetch', 'provenance', 'smoke'), required=True)
    args = parser.parse_args()
    if not re.fullmatch(r'[0-9a-f]{40}', args.commit) or not all(re.fullmatch(r'[0-9a-f]{64}', value) for value in (args.zip_sha256, args.dmg_sha256)):
        parser.error('An exact source commit and both SHA-256 values are required.')
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', args.release_tag):
        parser.error('A versioned draft release tag is required.')
    prefix = f'KataLog-{args.release_tag[1:]}-macOS-{args.architecture}'
    assets = args.assets.resolve()
    archive, dmg = assets / (prefix + '.zip'), assets / (prefix + '.dmg')
    proof_path = assets / 'provenance.json'
    manifest = assets / BUILD_CONTENT
    if args.phase == 'fetch':
        metadata = json.loads(subprocess.check_output([
            'gh', 'release', 'view', args.release_tag, '--repo', REPOSITORY,
            '--json', 'isDraft,targetCommitish,tagName'], text=True))
        if not metadata['isDraft'] or metadata['targetCommitish'] != args.commit:
            raise SystemExit('Expected an unpublished draft release targeting the exact candidate commit.')
        assets.mkdir(parents=True, exist_ok=True)
        run(['gh', 'release', 'download', args.release_tag, '--repo', REPOSITORY, '--dir', assets,
             '--pattern', archive.name, '--pattern', dmg.name, '--pattern', BUILD_CONTENT])
        asset_hashes(archive, dmg, args.zip_sha256, args.dmg_sha256)
        return
    hashes = asset_hashes(archive, dmg, args.zip_sha256, args.dmg_sha256)
    if args.phase == 'provenance':
        fetch_attestations((manifest,), {manifest.name: sha256(manifest)})
        proof = verify_provenance(manifest, hashes, args.commit)
        with proof_path.open('x') as stream:
            json.dump(proof, stream)
        return
    proof = verify_provenance(manifest, hashes, args.commit)
    if proof != json.loads(proof_path.read_text()):
        raise SystemExit('Verified provenance receipt is missing or does not bind these assets.')
    source_root = args.source_root.resolve()
    commit = checked_source_commit(source_root, args.commit)
    harness_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    native_host = json.loads(subprocess.check_output([
        sys.executable, ROOT / 'tools/check-native-host.py', '--architecture', args.architecture]))
    output = args.output.resolve(); output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='katalog-signed-qualification-', dir='/private/tmp') as temporary:
        work = Path(temporary)
        with zipfile.ZipFile(archive) as source:
            validate_zip_layout(source)
        extracted = work / 'zip'; extracted.mkdir()
        run(['/usr/bin/ditto', '-x', '-k', archive, extracted])
        installed = work / 'installed'; installed.mkdir()
        with readonly_mount(dmg, prefix='katalog-signed-dmg-') as mount:
            run(['/usr/bin/ditto', '--norsrc', mount / 'KataLog.app', installed / 'KataLog.app'])
        # Execute the installed copy only after the DMG has been ejected.
        app = installed / 'KataLog.app'
        verified_bundles = verify_extracted_bundles(extracted / 'KataLog.app', app, manifest)
        source_proof = validate_candidate_bundle(app, args.architecture, args.release_tag, source_root)
        run([sys.executable, ROOT / 'tools/verify-distribution.py', '--app', app, '--dmg', dmg,
             '--require-notarized', '--report', output / 'distribution.json'])
        run([sys.executable, ROOT / 'tools/verify-usb-runtime.py', '--app', app, '--report', output / 'usb-runtime.json',
             '--bench-python', sys.executable])
        app_proof = app_launch_smoke(app, output)
        receipt = dict(passed=True, nativeHost=native_host, verifiedBundleManifests=verified_bundles,
                       runID=os.environ.get('GITHUB_RUN_ID'), runAttempt=os.environ.get('GITHUB_RUN_ATTEMPT'),
                       zipBytes=archive.stat().st_size, dmgBytes=dmg.stat().st_size, commit=commit, harnessCommit=harness_commit,
                       architecture=args.architecture, releaseTag=args.release_tag,
                       zipSHA256=args.zip_sha256, dmgSHA256=args.dmg_sha256, nativeExecution=True,
                       copiedFromDMGAndEjected=True, bundleSource=source_proof, appLaunch=app_proof,
                       provenance=proof, published=False)
        (output / 'summary.json').write_text(json.dumps(receipt, indent=2) + '\n')
        print(json.dumps(receipt))


if __name__ == '__main__':
    main()
