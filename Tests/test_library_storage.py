"""Public fixtures for coherent SQLite backup and reversible restore."""
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/KataLog/Resources'))
import analyzer
import library_storage as storage


class StorageTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='katalog-storage-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.library = self.root / 'library'
        self.library.mkdir()
        self.database = self.library / 'library.sqlite'
        db = analyzer.open_database(self.database)
        self.source = self.root / 'original.ulg'
        self.source.write_bytes(b'synthetic-source-read-only')
        self.identity = hashlib.sha256(self.source.read_bytes()).hexdigest()
        log = analyzer.base_log(self.source, self.root, self.identity, self.source.stat().st_size)
        analyzer.remember_log(db, log)
        db.execute('INSERT INTO sources(log_id,path) VALUES(?,?)', (self.identity, str(self.source)))
        db.commit()
        db.close()
        (self.library / 'annotations.json').write_text(json.dumps({'schemaVersion': 1, 'stockNumbers': {'ulog:' + log['droneID']: 'TEST-001'}}))
        (self.library / 'views.json').write_text(json.dumps({'schemaVersion': 1, 'revision': 2, 'views': [], 'maskedMessageKeys': ['text-v1:7:WARNINGfixture']}))
        (self.library / 'gcs-collection.json').write_text(json.dumps({'schemaVersion': 1, 'host': '', 'downloadDirectory': str(self.root / 'collection'), 'reconnect': True, 'allowedUUIDs': [], 'autoImport': True, 'queue': [{'id': 'job-test', 'state': 'downloading', 'host': '127.0.0.1', 'droneUUID': '1234567890ABCDEF', 'remotePath': '/fs/microsd/log/test.ulg', 'destination': str(self.root / 'collection'), 'size': 100, 'completedBytes': 0}]}))
        (self.library / 'import-options.json').write_text(json.dumps({'schemaVersion': 1, 'archiveDirectory': str(self.root / 'chosen-archive')}))
        self.destination = self.root / 'backup.zip'

    def test_tls_trust_is_local_to_this_library_and_cannot_be_enrolled_by_restore(self):
        profile = 'gcs-local-trust.json'
        (self.library / profile).write_text('{"required":true,"endpoint":{"host":"source.local"}}')
        config = self.library / 'gcs-collection.json'
        settings = dict(json.loads(config.read_text()), requireAuthenticatedPeer=True, authenticatedCacheScope='source-scope')
        config.write_text(json.dumps(settings))
        storage.backup(self.library, self.destination)
        with zipfile.ZipFile(self.destination) as archive:
            self.assertFalse(any(profile in name for name in archive.namelist()))
        target = self.root / 'fresh'
        storage.restore(self.destination, target)
        self.assertTrue(json.loads((target / config.name).read_text())['requireAuthenticatedPeer'])
        self.assertFalse((target / profile).exists())
        prior = b'{"required":true,"endpoint":{"host":"local.local"}}'
        (target / profile).write_bytes(prior)
        storage.restore(self.destination, target)
        self.assertEqual((target / profile).read_bytes(), prior)
        settings['authenticatedCacheScope'] = 27
        config.write_text(json.dumps(settings))
        with self.assertRaises(ValueError):
            storage.backup(self.library, self.destination)

    def test_backup_cannot_replace_unindexed_ulog_but_replaces_zip_privately(self):
        path = self.root / 'unindexed.ulg'
        path.write_bytes(b'ULog fixture outside the catalogue')
        link = self.root / 'alias.zip'
        link.symlink_to(path)
        hardlink = self.root / 'linked.zip'
        hardlink.hardlink_to(path)
        original = storage.digest(path)
        for complete in (False, True):
            for destination in (path, link, hardlink):
                with self.subTest(complete=complete, destination=destination):
                    with self.assertRaises(ValueError):
                        storage.backup(self.library, destination, include_ulog=complete)
                    self.assertEqual(storage.digest(path), original)
        permissions = os.umask(0o022)
        try:
            storage.backup(self.library, self.destination)
            result = storage.backup(self.library, self.destination, include_ulog=True)
        finally:
            os.umask(permissions)
        self.assertTrue(result['inspection']['includeUlog'])
        self.assertEqual(self.destination.stat().st_mode & 0o777, 0o600)

    def test_full_backup_relinks_unindexed_usb_and_gcs_without_fabricating_analysis(self):
        destination = self.root / 'collected'
        destination.mkdir()
        usb_path, gcs_path = (destination / f'{kind}.ulg' for kind in ('usb', 'gcs'))
        usb_path.write_bytes(b'ULog synthetic USB')
        gcs_path.write_bytes(b'ULog synthetic GCS')
        usb_sha, gcs_sha = map(storage.digest, (usb_path, gcs_path))
        usb = dict(id='usb', state='downloaded', bytes=usb_path.stat().st_size, clientID='Beta',
                   device=dict(identity='uid:0123456789ABCDEF', systemID=1, componentID=1, label='B'),
                   log=dict(id=7, timeUTC=1700000000, size=usb_path.stat().st_size),
                   destination=str(destination), localPath=str(usb_path), sha256=usb_sha, analysisPending=True)
        (self.library / 'usb-collection.json').write_text(json.dumps(dict(schemaVersion=1, queue=[usb])))
        config_path = self.library / 'gcs-collection.json'
        config = json.loads(config_path.read_text())
        config['queue'][0].update(state='importing', size=gcs_path.stat().st_size, completedBytes=gcs_path.stat().st_size,
                                  destination=str(destination), localPath=str(gcs_path), sha256=gcs_sha, clientID='Alpha')
        config_path.write_text(json.dumps(config))
        result = storage.backup(self.library, self.destination, include_ulog=True)
        self.assertEqual(result['archivedLogCount'], 3)
        self.assertEqual(result['missingSourceCount'], 0)
        for path in (usb_path, gcs_path, self.source):
            path.unlink()
        target = self.root / 'reopened'
        storage.restore(self.destination, target)
        for name, identity in (('usb-collection.json', usb_sha), ('gcs-collection.json', gcs_sha)):
            state = json.loads((target / name).read_text())
            job = state['queue'][0]
            self.assertTrue(state['queuePaused'])
            self.assertEqual(job['destination'], str(destination))
            self.assertEqual(storage.digest(Path(job['localPath'])), identity)
            self.assertEqual(job['clientID'], 'Beta' if name.startswith('usb') else 'Alpha')
        with closing(sqlite3.connect(target / 'library.sqlite')) as db:
            self.assertEqual(db.execute('SELECT id FROM logs').fetchall(), [(self.identity,)])
            self.assertEqual(set(db.execute('SELECT log_id FROM sources')), {(self.identity,)})

    def test_filesystem_sidecars_stay_out_of_backup_and_restore_manifest(self):
        def simulate_sidecars(original, destination):
            version = native_copy(original, destination)
            destination.with_name('._' + destination.name).write_bytes(b'AppleDouble metadata')
            (destination.parent.parent / '._state').write_bytes(b'AppleDouble directory metadata')
            return version

        native_copy = storage.copy_database
        with patch.object(storage, 'copy_database', side_effect=simulate_sidecars):
            storage.backup(self.library, self.destination)
        with zipfile.ZipFile(self.destination) as archive:
            self.assertTrue(all('._' not in name for name in archive.namelist()))

        target = self.root / 'restore-with-sidecars'
        native_extract = storage.shutil.copyfileobj
        def extract(source, destination, *args, **kwargs):
            native_extract(source, destination, *args, **kwargs)
            member = Path(destination.name)
            if member.is_absolute() and member.name == 'annotations.json':
                member.with_name('._' + member.name).write_bytes(b'AppleDouble metadata')

        with patch.object(storage.shutil, 'copyfileobj', side_effect=extract):
            storage.restore(self.destination, target)
        self.assertTrue((target / 'annotations.json').is_file())
        self.assertFalse((target / '._annotations.json').exists())

    def test_restore_checks_destination_volume_before_inflating_any_entry(self):
        storage.backup(self.library, self.destination)
        target = self.root / 'no-space'
        target.mkdir()
        with patch.object(storage.shutil, 'disk_usage', return_value=type('Disk', (), {'free': 0})()), \
             patch.object(zipfile.ZipFile, 'open', side_effect=AssertionError('Inflated before the space check')):
            with self.assertRaisesRegex(ValueError, 'Espace insuffisant pour préparer la restauration'):
                storage.restore(self.destination, target)
        self.assertEqual(list(target.iterdir()), [])

    def test_invalid_usb_business_schema_rejected_before_replacement(self):
        storage.backup(self.library, self.destination)
        def alter(contents):
            name = 'state/usb-collection.json'
            contents[name] = b'{"schemaVersion":1,"queue":[{"id":"invalid","state":"downloaded","bytes":0}]}'
            manifest = json.loads(contents['manifest.json'])
            manifest['files'].append(dict(name=name, sizeBytes=len(contents[name]), sha256=hashlib.sha256(contents[name]).hexdigest()))
            contents['manifest.json'] = json.dumps(manifest)
        self.rewrite_archive(alter)
        target = self.root / 'preserved'
        target.mkdir()
        original = target / 'annotations.json'
        original.write_text('{"schemaVersion":1,"stockNumbers":{"synthetic":"A"}}')
        with self.assertRaisesRegex(ValueError, 'collecte illisible'):
            storage.inspect_backup(self.destination)
        with patch.object(storage, 'capture_state_files', side_effect=AssertionError('invalid queue admitted')):
            with self.assertRaisesRegex(ValueError, 'collecte illisible'):
                storage.restore(self.destination, target)
        self.assertIn('synthetic', original.read_text())
        self.assertFalse((target / 'usb-collection.json').exists())

    def test_gcs_incompatible_writer_refused_before_capture_or_swap(self):
        queue = self.library / storage.GCS_QUEUE
        for missing in ('updated_at', 'unique id', 'position', 'metadata key', 'cache pair', 'optional batch', 'optional deadline'):
            with self.subTest(missing=missing):
                queue.unlink(missing_ok=True)
                self.destination.unlink(missing_ok=True)
                with closing(sqlite3.connect(queue)) as db:
                    ddl = """PRAGMA user_version=1;
                        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
                        CREATE TABLE batch_cache(batch_id TEXT,identity TEXT, UNIQUE(batch_id,identity));
                        CREATE TABLE transfers(position INTEGER PRIMARY KEY,id TEXT UNIQUE,state TEXT,batch_id TEXT,
                            uuid TEXT,remote_path TEXT,destination TEXT,size INTEGER,completed_bytes INTEGER,
                            remote_busy_until REAL,updated_at REAL NOT NULL,payload BLOB);"""
                    field, replacement = {'updated_at': ('updated_at REAL NOT NULL,', ''),
                                          'unique id': ('id TEXT UNIQUE', 'id TEXT'),
                                          'position': ('position INTEGER PRIMARY KEY', 'position INTEGER'),
                                          'metadata key': ('key TEXT PRIMARY KEY', 'key TEXT'),
                                          'optional batch': ('state TEXT,batch_id TEXT,', 'state TEXT,batch_id TEXT NOT NULL,'),
                                          'optional deadline': ('remote_busy_until REAL,', 'remote_busy_until REAL NOT NULL,'),
                                          'cache pair': (', UNIQUE(batch_id,identity)', '')}[missing]
                    db.executescript(ddl.replace(field, replacement))
                with self.assertRaisesRegex(storage.CorruptLibraryStateError, 'GCS incompatible'):
                    storage.backup(self.library, self.destination)
                self.assertFalse(self.destination.exists())
                # Encode an archive exactly as a previous release could have done.
                with patch.object(storage, 'validate_gcs_writer'):
                    storage.backup(self.library, self.destination)
                with self.assertRaisesRegex(storage.CorruptLibraryStateError, 'GCS incompatible'):
                    storage.inspect_backup(self.destination)
                with patch.object(storage, 'capture_state_files', side_effect=AssertionError('swap admitted')):
                    with self.assertRaisesRegex(storage.CorruptLibraryStateError, 'GCS incompatible'):
                        storage.restore(self.destination, self.library)
                self.assertFalse(list(self.library.glob('recovery-*')))

    def test_gcs_payload_limit_includes_the_final_staged_encoding(self):
        queue = self.library / storage.GCS_QUEUE
        job = json.loads((self.library / 'gcs-collection.json').read_bytes())['queue'][0]
        job['state'] = 'queued'
        with closing(sqlite3.connect(queue)) as db:
            db.executescript("""PRAGMA user_version=1;
                CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
                CREATE TABLE batch_cache(batch_id TEXT,identity TEXT, UNIQUE(batch_id,identity));
                CREATE TABLE transfers(position INTEGER PRIMARY KEY,id TEXT UNIQUE,state TEXT,batch_id TEXT,
                    uuid TEXT,remote_path TEXT,destination TEXT,size INTEGER,completed_bytes INTEGER,
                    remote_busy_until REAL,updated_at REAL NOT NULL,payload BLOB);""")
            job['clientID'] = ''
            base = json.dumps(job, separators=(',', ':')).encode()
            job['clientID'] = 'a' * (storage.MAX_GCS_PAYLOAD_BYTES - len(base))
            payload = json.dumps(job, separators=(',', ':')).encode()
            self.assertEqual(len(payload), storage.MAX_GCS_PAYLOAD_BYTES)
            db.execute('INSERT INTO transfers VALUES(1,?,?,?,?,?,?,?,?,?,?,?)',
                       (job['id'], job['state'], None, job['droneUUID'], job['remotePath'],
                        job['destination'], job['size'], 0, None, 1, payload))
            db.commit()
        storage.backup(self.library, self.destination)
        # Converting queued to interrupted and adding its message grows the row.
        with self.assertRaisesRegex(storage.CorruptLibraryStateError, 'capacité du lecteur'):
            storage.restore(self.destination, self.library)
        self.assertFalse(list(self.library.glob('recovery-*')))
        with closing(sqlite3.connect(queue)) as db:
            db.execute('UPDATE transfers SET payload=?', (payload + b' ',))
            db.commit()
        with self.assertRaisesRegex(storage.CorruptLibraryStateError, 'capacité du lecteur'):
            storage.backup(self.library, self.root / 'oversize.zip')

    def test_legacy_json_preserves_unknown_gcs_states_and_authorizations(self):
        config = self.library / 'gcs-collection.json'
        original = json.loads(config.read_bytes())
        states = ('queued', 'retrying', 'downloading', 'importing', 'downloaded', 'complete', 'failed',
                  'stopped', 'interrupted', 'pending', 'waiting', 'transferring', 'verifying', 'historique libre')
        original.update(queue=[dict(original['queue'][0], id=str(i), state=state) for i, state in enumerate(states)],
                        allowedUUIDs=['1234567890ABCDEF'])
        config.write_text(json.dumps(original))
        storage.backup(self.library, self.destination)
        target = self.root / 'target'
        storage.restore(self.destination, target)
        result = json.loads((target / config.name).read_bytes())
        self.assertEqual([job['state'] for job in result['queue']], ['interrupted'] * 4 + list(states[4:]))
        self.assertEqual(result['allowedUUIDs'], original['allowedUUIDs'])
        self.assertTrue(result['queuePaused'])
        self.assertFalse(result['reconnect'])

    def test_legacy_wal_archive_restores_more_than_200_coherent_jobs_without_sidecars(self):
        queue = self.library / 'gcs-queue.sqlite'
        with sqlite3.connect(queue) as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                PRAGMA user_version=1;
                CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                CREATE TABLE batch_cache(batch_id TEXT,identity TEXT, PRIMARY KEY(batch_id,identity));
                CREATE TABLE transfers(position INTEGER PRIMARY KEY,id TEXT UNIQUE,state TEXT,batch_id TEXT,
                    uuid TEXT,remote_path TEXT,destination TEXT,size INTEGER,completed_bytes INTEGER,
                    remote_busy_until REAL,updated_at REAL NOT NULL,payload BLOB);
            """)
            config = json.loads((self.library / 'gcs-collection.json').read_text())
            for index in range(253):
                job = dict(config['queue'][0], id=f'job-{index}', remotePath=f'/fs/microsd/log/{index}.ulg',
                           state='retrying' if index % 2 else 'queued', clientID='synthetic', nextRetryAt=800000000)
                if index == 252:
                    job['state'] = 'pending'
                # Earlier restores changed only the SQL column.
                sql_state = 'interrupted' if index >= 251 else job['state']
                db.execute('INSERT INTO transfers VALUES(?,?,?,?,?,?,?,?,?,?,?,?)',
                           (index, job['id'], sql_state, None, job['droneUUID'], job['remotePath'], job['destination'],
                            job['size'], job['completedBytes'], None, 0, json.dumps(job).encode()))
        db.close()
        storage.backup(self.library, self.destination)
        with zipfile.ZipFile(self.destination) as archive:
            image = archive.read('state/gcs-queue.sqlite')
        self.assertEqual(image[18:20], b'\x01\x01')
        def use_legacy_wal_image(contents):
            name = 'state/gcs-queue.sqlite'
            contents[name] = image[:18] + b'\x02\x02' + image[20:]
            manifest = json.loads(contents['manifest.json'])
            next(entry for entry in manifest['files'] if entry['name'] == name)['sha256'] = hashlib.sha256(contents[name]).hexdigest()
            contents['manifest.json'] = json.dumps(manifest)
        self.rewrite_archive(use_legacy_wal_image)
        storage.inspect_backup(self.destination)
        target = self.root / 'legacy-restored'
        storage.restore(self.destination, target)
        restored = target / queue.name
        self.assertEqual(restored.read_bytes()[18:20], b'\x01\x01')
        self.assertEqual(list(target.glob('gcs-queue.sqlite-*')), [])
        with closing(sqlite3.connect(restored.as_uri() + '?mode=ro', uri=True)) as db:
            jobs = list(storage.gcs_rows(db))
            self.assertEqual(len(jobs), 253)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM transfers WHERE state='interrupted'").fetchone(), (252,))
            self.assertEqual(db.execute("SELECT state FROM transfers WHERE id='job-252'").fetchone(), ('pending',))
        for index, (_, job) in enumerate(jobs):
            self.assertEqual((job['id'], job['state'], job['clientID'], job['nextRetryAt']),
                             (f'job-{index}', 'pending' if index == 252 else 'interrupted', 'synthetic', 800000000))

    def test_sqlite_backup_includes_committed_wal_and_configs(self):
        db = sqlite3.connect(self.database)
        self.addCleanup(db.close)
        db.execute('PRAGMA journal_mode=WAL')
        db.execute('INSERT INTO settings(key,value) VALUES(?,?)', ('fixture', 'committed-WAL'))
        db.commit()
        result = storage.backup(self.library, self.destination)
        self.assertEqual(result['logCount'], 1)
        self.assertEqual(result['archivedLogCount'], 0)
        target = self.root / 'restored'
        storage.restore(self.destination, target)
        restored = sqlite3.connect(target / 'library.sqlite')
        try:
            self.assertEqual(restored.execute("SELECT value FROM settings WHERE key='fixture'").fetchone()[0], 'committed-WAL')
        finally:
            restored.close()
        self.assertEqual(json.loads((target / 'views.json').read_text())['revision'], 2)
        self.assertEqual(json.loads((target / 'import-options.json').read_text())['archiveDirectory'], str(self.root / 'chosen-archive'))

    def test_backup_restores_dated_notes_and_preserves_original_ulog(self):
        annotation_file = self.library / 'annotations.json'
        annotations = json.loads(annotation_file.read_text())
        note = {'text': 'Synthetic test\nAntenna replaced', 'createdAt': '2026-10-14T10:00:00Z',
                'updatedAt': '2026-10-14T11:00:00Z'}
        annotations.update(logNotes={self.identity: note}, droneNotes={'ulog:synthetic-controller': note})
        annotation_file.write_text(json.dumps(annotations))
        source_bytes = self.source.read_bytes()
        storage.backup(self.library, self.destination, include_ulog=True)
        restored = self.root / 'restored-notes'
        storage.restore(self.destination, restored)
        self.assertEqual(json.loads((restored / 'annotations.json').read_text()), annotations)
        self.assertEqual(self.source.read_bytes(), source_bytes)

    def test_usb_queue_backup_preserves_hardware_identity_and_restores_interrupted(self):
        job = {'id': 'usb-test', 'state': 'downloading',
               'device': {'identity': 'uid:0123456789ABCDEF', 'systemID': 1, 'componentID': 1, 'label': 'Synthetic'},
               'log': {'id': 7, 'timeUTC': 1700000000, 'size': 1024},
               'destination': str(self.root / 'usb-logs'), 'bytes': 90}
        (self.library / 'usb-collection.json').write_text(json.dumps({'schemaVersion': 1, 'queue': [job]}))
        storage.backup(self.library, self.destination)
        target = self.root / 'usb-restored'
        storage.restore(self.destination, target)
        restored = json.loads((target / 'usb-collection.json').read_text())['queue'][0]
        self.assertEqual(restored['state'], 'interrupted')
        self.assertEqual(restored['device'], job['device'])
        self.assertEqual(restored['log'], job['log'])
        self.assertEqual(restored['destination'], job['destination'])

    def test_usb_recovery_token_remains_owned_by_original_generation(self):
        token = '00000000-1111-2222-3333-444444444444'
        directory = self.library / ('restored-ulogs-' + token.replace('-', ''))
        directory.mkdir()
        blob = b'ULog synthetic recovered'
        import hashlib
        digest = hashlib.sha256(blob).hexdigest()
        copy = directory / (digest + '.ulg')
        copy.write_bytes(blob)
        old_path = str(self.root / 'missing.ulg')
        job = dict(id='test', state='interrupted', bytes=len(blob), destination=str(self.root / 'usb'),
                   clientID='Beta', localPath=str(copy), sha256=digest, analysisPending=True,
                   pendingRecovery=dict(token=token, previousPath=old_path, previousBytes=3),
                   device=dict(identity='uid:0123456789ABCDEF', systemID=1, componentID=1, label='B'),
                   log=dict(id=7, timeUTC=1700000000, size=len(blob)))
        (self.library / 'usb-collection.json').write_text(json.dumps({'schemaVersion': 1, 'queue': [job]}))
        for included in (True, False):
            target = self.root / ('fresh-' + str(included))
            storage.backup(self.library, self.destination, include_ulog=included)
            storage.restore(self.destination, target)
            row = json.loads((target / 'usb-collection.json').read_bytes())['queue'][0]
            self.assertNotIn('pendingRecovery', row)
            if included:
                self.assertTrue(Path(row['localPath']).is_relative_to(target))
                self.assertEqual(Path(row['localPath']).read_bytes(), blob)
            else:
                self.assertEqual((row['localPath'], row['bytes']), (old_path, 3))
            self.assertEqual(copy.read_bytes(), blob)

    def test_backup_inspects_same_verified_capture_without_second_database_copy(self):
        original = storage.shutil.copyfileobj
        def refuse_archive_database_extraction(source, destination, *args, **kwargs):
            if isinstance(source, zipfile.ZipExtFile) and str(getattr(destination, 'name', '')).endswith('.sqlite'):
                raise AssertionError('redundant database extraction')
            return original(source, destination, *args, **kwargs)
        with patch.object(storage.shutil, 'copyfileobj', side_effect=refuse_archive_database_extraction):
            result = storage.backup(self.library, self.destination)
        self.assertEqual(result['logCount'], 1)
        # Independent inspection of an externally supplied archive still uses
        # its own staging bytes and cannot trust any original library file.
        with patch.object(storage.shutil, 'copyfileobj', wraps=storage.shutil.copyfileobj) as copier:
            self.assertEqual(storage.inspect_backup(self.destination)['logCount'], 1)
            self.assertGreaterEqual(copier.call_count, 1)

    def test_backup_preflight_counts_state_and_sources_on_destination_volume(self):
        called = []
        original = storage.shutil.disk_usage
        def destination_volume(path):
            called.append(Path(path)); return original(path)
        with patch.object(storage.shutil, 'disk_usage', side_effect=destination_volume):
            result = storage.backup(self.library, self.destination, include_ulog=True)
        preflight = result['preflight']
        self.assertEqual(called, [self.destination.parent.resolve()])
        self.assertEqual(preflight['sourceCount'], 1)
        self.assertEqual(preflight['sourceBytes'], self.source.stat().st_size)
        self.assertEqual(preflight['missingSourceCount'], 0)
        self.assertGreater(preflight['estimatedRequiredBytes'], 2 * (preflight['stateBytes'] + preflight['sourceBytes']))
        self.assertEqual(preflight['estimate'], 'conservative-peak')
        self.assertGreaterEqual(preflight['elapsedSeconds'], 0)

    def test_backup_preflight_insufficient_space_precedes_any_capture(self):
        with patch.object(storage.shutil, 'disk_usage', return_value=type('Disk', (), {'free': 1})()), patch.object(storage, 'copy_database', side_effect=AssertionError('No copy before admission')):
            with self.assertRaisesRegex(ValueError, 'Espace insuffisant'):
                storage.backup(self.library, self.destination, include_ulog=True)
        self.assertFalse(self.destination.exists())
        self.assertEqual(list(self.root.glob('katalog-backup-*')), [])
        self.assertTrue(self.source.exists())

    def test_backup_missing_source_is_counted_in_stat_preflight_and_verified_manifest(self):
        self.source.unlink()
        result = storage.backup(self.library, self.destination, include_ulog=True)
        self.assertEqual(result['preflight']['sourceBytes'], 0)
        self.assertEqual(result['preflight']['missingSourceCount'], 1)
        self.assertEqual(result['missingSourceCount'], 1)

    def test_backup_late_full_disk_keeps_preexisting_archive_and_cleans_staging(self):
        import errno
        storage.backup(self.library, self.destination)
        previous = self.destination.read_bytes()
        with patch.object(storage, 'copy_database', side_effect=OSError(errno.ENOSPC, 'simulated late full disk')):
            with self.assertRaises(OSError):
                storage.backup(self.library, self.destination, include_ulog=True)
        self.assertEqual(self.destination.read_bytes(), previous)
        self.assertEqual(list(self.root.glob('katalog-backup-*')), [])
        self.assertTrue(self.source.exists())

    def test_complete_restore_relinks_sha_without_touching_original_or_lease(self):
        before = (self.source.read_bytes(), self.source.stat().st_mtime_ns)
        storage.backup(self.library, self.destination, include_ulog=True)
        target = self.root / 'restored'
        target.mkdir()
        lease = target / '.library-writer.lock'
        lease.write_bytes(b'held')
        inode = lease.stat().st_ino
        (target / 'annotations.json').write_text('{"schemaVersion":1,"stockNumbers":{"old":"preserved"}}')
        result = storage.restore(self.destination, target)
        self.assertEqual(lease.stat().st_ino, inode)
        self.assertEqual(lease.read_bytes(), b'held')
        self.assertEqual(result['archivedLogCount'], 1)
        restored = sqlite3.connect(target / 'library.sqlite')
        try:
            paths = [Path(row[0]) for row in restored.execute('SELECT path FROM sources WHERE log_id=?', (self.identity,))]
        finally:
            restored.close()
        new_source = next(path for path in paths if path != self.source)
        self.assertEqual(storage.digest(new_source), self.identity)
        self.assertEqual((self.source.read_bytes(), self.source.stat().st_mtime_ns), before)
        self.assertTrue((Path(result['recoveryDirectory']) / 'before.zip').exists())
        job = json.loads((target / 'gcs-collection.json').read_text())
        self.assertFalse(job['reconnect'])
        self.assertTrue(job['queuePaused'])
        self.assertEqual(job['queue'][0]['state'], 'interrupted')

    def test_missing_original_is_reported_not_claimed_archived(self):
        self.source.unlink()
        result = storage.backup(self.library, self.destination, include_ulog=True)
        self.assertEqual(result['missingSourceCount'], 1)
        self.assertEqual(result['archivedLogCount'], 0)
        self.assertEqual(storage.inspect_backup(self.destination)['missingSourceCount'], 1)

    def rewrite_archive(self, change):
        with zipfile.ZipFile(self.destination) as archive:
            values = {info.filename: archive.read(info.filename) for info in archive.infolist()}
        change(values)
        with zipfile.ZipFile(self.destination, 'w') as archive:
            for name, value in values.items():
                archive.writestr(name, value)

    def test_corruption_rejected_before_active_files_change(self):
        storage.backup(self.library, self.destination)
        self.rewrite_archive(lambda values: values.update({'state/annotations.json': b'broken'}))
        original = (self.library / 'annotations.json').read_bytes()
        with self.assertRaises(ValueError):
            storage.restore(self.destination, self.library)
        self.assertEqual((self.library / 'annotations.json').read_bytes(), original)
        self.assertFalse((self.library / '.restore-journal.json').exists())

    def test_zip_escape_and_symlink_entries_are_rejected(self):
        storage.backup(self.library, self.destination)
        self.rewrite_archive(lambda values: values.update({'../escaped.json': b'bad'}))
        with self.assertRaisesRegex(ValueError, 'non sûre'):
            storage.inspect_backup(self.destination)
        storage.backup(self.library, self.destination)
        with zipfile.ZipFile(self.destination, 'a') as archive:
            info = zipfile.ZipInfo('state/settings.json')
            info.create_system = 3
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, 'outside')
        with self.assertRaisesRegex(ValueError, 'non sûre'):
            storage.inspect_backup(self.destination)

    def test_unknown_future_backup_version_is_refused(self):
        storage.backup(self.library, self.destination)
        def future(values):
            manifest = json.loads(values['manifest.json'])
            manifest['backupVersion'] = 99
            values['manifest.json'] = json.dumps(manifest).encode()
        self.rewrite_archive(future)
        with self.assertRaisesRegex(ValueError, 'Version de sauvegarde'):
            storage.inspect_backup(self.destination)

    def test_swap_failure_rolls_back_and_keeps_root_lease(self):
        storage.backup(self.library, self.destination)
        target = self.root / 'target'
        target.mkdir()
        lease = target / '.library-writer.lock'
        lease.write_text('held')
        old = b'{"schemaVersion":1,"stockNumbers":{"old":"TEST-OLD"}}'
        (target / 'annotations.json').write_bytes(old)
        inode = lease.stat().st_ino
        replace = storage.os.replace
        def injected(source, destination):
            if Path(destination) == target / 'library.sqlite' and '.restore-staging-' in str(source):
                raise OSError('synthetic swap failure')
            return replace(source, destination)
        with patch.object(storage.os, 'replace', injected), self.assertRaises(OSError):
            storage.restore(self.destination, target)
        self.assertEqual((target / 'annotations.json').read_bytes(), old)
        self.assertEqual(lease.stat().st_ino, inode)
        self.assertFalse((target / '.restore-journal.json').exists())

    def test_interrupted_swap_recovery_retains_replaced_files(self):
        token = 'a' * 32
        recovery = self.library / ('recovery-' + token)
        original = recovery / 'original-files'
        original.mkdir(parents=True)
        (original / 'annotations.json').write_text('{"schemaVersion":1,"marker":"before"}')
        (self.library / 'annotations.json').write_text('{"schemaVersion":1,"marker":"partially-restored"}')
        storage.atomic_json(self.library / '.restore-journal.json', {'restoreVersion': 1, 'phase': 'prepared', 'recoveryDirectory': recovery.name, 'archiveDirectory': 'restored-ulogs-' + token, 'moved': ['annotations.json'], 'installed': ['annotations.json']})
        result = storage.recover_restore(self.library)
        self.assertTrue(result['recovered'])
        self.assertEqual(json.loads((self.library / 'annotations.json').read_text())['marker'], 'before')
        self.assertEqual(json.loads((recovery / 'interrupted-restored-files' / 'annotations.json').read_text())['marker'], 'partially-restored')


if __name__ == '__main__':
    unittest.main()
