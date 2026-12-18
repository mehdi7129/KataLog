"""Local GCS names for collected Aqua logs, with no original files available."""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/KataLog/Resources'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from fixture_ulog import CONTROLLER_UUID, info, synthetic_ulog
import analyzer
import library_repository as repository
import library_proximity
import library_reports
import library_storage


FIRST = '112233445566778899AABBCC'
SECOND = '102030405060708090A0B0C0'
UNKNOWN = 'Drone non identifié'


def serial(uuid):
    return '000600000000' + bytes.fromhex(uuid)[::-1].hex()


class CollectionIdentityTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory(prefix='katalog-identity-')
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.database = self.root / 'library.sqlite'
        self.db = analyzer.open_database(self.database)
        self.addCleanup(self.db.close)
        repository.initialize(self.db)
        self.queue = self.root / library_storage.GCS_QUEUE
        self.client = '11111111-1111-4111-8111-111111111111'
        self.db.execute('INSERT INTO clients VALUES(?,?)', (self.client, 'Synthetic'))
        self.db.commit()
        self.annotations = {'stockNumbers': {'gcs:' + FIRST: 'Essai 01', 'gcs:' + SECOND: 'Essai 02'}}
        self.counter = 0

    def add(self, name, uuid=FIRST, **metadata):
        identity = hashlib.sha256(name.encode()).hexdigest()
        # Identical file names and paths are intentional. Neither is an identity.
        log = analyzer.base_log(self.root / 'same.ulg', self.root, identity, 123)
        point = dict(latitude=45.76, longitude=4.84, timeSeconds=0, segment=0)
        log.update(droneID=serial(uuid), droneName=UNKNOWN, status='ok', date='2026-01-02',
                   durationSeconds=10, track={'source': 'synthetic', 'points': [point]})
        log['metadata'].update(ver_hw='SYSTORK_AQUADRONE', sys_uuid=serial(uuid), gcsIdentityStatus='unavailable')
        log['metadata'].update(metadata)
        analyzer.remember_log(self.db, log)
        self.db.execute('INSERT INTO log_clients VALUES(?,?)', (identity, self.client))
        library_proximity.cache_track(self.db, identity, {'points': [point]})
        self.db.commit()
        return identity

    def receipt(self, identity, uuid=FIRST, state='complete', size=123, completed=None):
        self.counter += 1
        with closing(sqlite3.connect(self.queue)) as db:
            db.executescript("""PRAGMA user_version=1;
                CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value TEXT);
                CREATE TABLE IF NOT EXISTS batch_cache(batch_id TEXT,identity TEXT,PRIMARY KEY(batch_id,identity));
                CREATE TABLE IF NOT EXISTS transfers(position INTEGER PRIMARY KEY,id TEXT UNIQUE,state TEXT,batch_id TEXT,
                    uuid TEXT,remote_path TEXT,destination TEXT,size INTEGER,completed_bytes INTEGER,
                    remote_busy_until REAL,updated_at REAL NOT NULL,payload BLOB);""")
            job = dict(id=str(self.counter), state=state, droneUUID=uuid, remotePath='/logs/same.ulg',
                       destination='/old/collection', size=size, completedBytes=size if completed is None else completed,
                       sha256=identity, localPath='/old/collection/same.ulg', host='synthetic.invalid')
            db.execute('INSERT INTO transfers VALUES(NULL,?,?,NULL,?,?,?,?,?,NULL,1,?)',
                       (job['id'], state, uuid, job['remotePath'], job['destination'], size,
                        job['completedBytes'], json.dumps(job).encode()))
            db.commit()

    def query(self, kind='map-overview', **options):
        return repository.query(self.db, dict(kind=kind, annotations=self.annotations, **options))

    def test_existing_index_resolves_receipts_across_map_history_and_registry(self):
        first = self.add('first')
        second = self.add('second', SECOND)
        before = self.query()
        self.assertEqual([m['droneName'] for m in before['markers']], [UNKNOWN, UNKNOWN])
        original = list(map(tuple, self.db.execute('SELECT id,summary FROM logs ORDER BY id')))
        self.receipt(first)
        self.receipt(first, FIRST.lower())
        self.receipt(second, SECOND, state='importing')
        repository.initialize(self.db)
        # Opening a map reads only the compact index, including on subsequent pages.
        with closing(analyzer.open_database(self.database, read_only=True)) as reader:
            def forbid_summaries(action, table, column, *_):
                if action == sqlite3.SQLITE_READ and (table, column) in (('logs', 'summary'), ('kl_logs', 'summary_projection')):
                    return sqlite3.SQLITE_DENY
                return sqlite3.SQLITE_OK
            reader.set_authorizer(forbid_summaries)
            with patch.object(library_storage, 'gcs_rows', side_effect=AssertionError('No queue scan in overview')):
                request = dict(kind='map-overview', annotations=self.annotations, scope={'clientID': self.client}, limit=1)
                page = repository.query(reader, request, read_only=True)
                last = repository.query(reader, dict(request, cursor=page['nextCursor']), read_only=True)
        self.assertEqual({m['id']: m['droneName'] for m in page['markers'] + last['markers']},
                         {first: 'Drone Essai 01', second: 'Drone Essai 02'})
        self.assertGreater(page['revision'], before['revision'])
        self.assertEqual(self.query()['revision'], page['revision'])
        scope = {'clientID': self.client, 'droneKeys': ['gcs:' + FIRST]}
        self.assertEqual([m['id'] for m in self.query(scope=scope)['markers']], [first])
        self.assertEqual(self.query(scope=dict(scope, clientID=''))['totalLogs'], 0)
        area = {'latitude': 45.76, 'longitude': 4.84, 'radiusMeters': 50}
        self.assertEqual(self.query(scope=scope, proximity=area)['markers'][0]['droneName'], 'Drone Essai 01')
        for options in ({}, {'scope': scope}):
            log = next(log for log in self.query('logs', **options)['snapshot']['logs'] if log['id'] == first)
            self.assertEqual(log['stockNumber'], 'Essai 01')
            self.assertEqual(log['annotationGCSUUID'], FIRST)
            self.assertNotIn('gcsUUID', log['metadata'])
            self.assertEqual(log['metadata']['gcsIdentityStatus'], 'unavailable')
            self.assertEqual(log['droneName'], UNKNOWN)
        for options in ({}, {'scope': {'clientID': self.client}}):
            drones = self.query('drones', **options)['drones']
            self.assertEqual({d['id']: d['logCount'] for d in drones}, {'gcs:' + FIRST: 1, 'gcs:' + SECOND: 1})
        self.annotations['stockNumbers']['gcs:' + FIRST] = 'Essai 02'
        self.assertEqual(self.query(scope=scope)['markers'][0]['droneName'], 'Drone Essai 02')
        self.assertEqual(self.query(scope={'logSearch': 'Essai 02'})['totalLogs'], 2)
        del self.annotations['stockNumbers']['gcs:' + FIRST]
        self.assertEqual(self.query(scope=scope)['markers'][0]['droneName'], UNKNOWN)
        self.assertEqual(original, list(map(tuple, self.db.execute('SELECT id,summary FROM logs ORDER BY id'))))

    def test_incomplete_or_unrelated_transfer_is_never_enough(self):
        log = self.add('target')
        self.receipt(hashlib.sha256(b'different-content').hexdigest())
        self.receipt(log, state='failed')
        self.receipt(log, state='downloading')
        self.receipt(log, completed=100)
        self.receipt(log, size=124)
        self.receipt(log, uuid=SECOND)
        self.assertEqual(self.query()['markers'][0]['droneName'], UNKNOWN)

    def test_verified_import_is_linked_before_the_first_read_and_survives_offline(self):
        data = (synthetic_ulog(samples=32, events=False)
                .replace(b'dance_status', b'other_status')
                .replace(info('sys_uuid', CONTROLLER_UUID), info('sys_uuid', serial(FIRST)))
                .replace(info('ver_hw', 'DROTEK_IO_STAR_TROIS'), info('ver_hw', 'SYSTORK_AQUADRONE')))
        digest = hashlib.sha256(data).hexdigest()
        source = self.root / 'synthetic.ulg'
        source.write_bytes(data)
        self.receipt(digest, state='importing', size=len(data))
        analyzer.scan(source, self.database, skip_snapshot=True, expected_log_id=digest, client_id=self.client)
        detail = analyzer.detail(digest, self.database)
        self.assertNotIn('gcsUUID', detail['metadata'])
        self.assertEqual(detail['annotationGCSUUID'], FIRST)
        self.assertEqual(source.read_bytes(), data)
        source.unlink()
        with closing(analyzer.open_database(self.database, read_only=True)) as reader:
            page = repository.query(reader, dict(kind='map-overview', annotations=self.annotations), read_only=True)
        self.assertEqual(page['markers'][0]['droneName'], 'Drone Essai 01')
        offline = analyzer.detail(digest, self.database, read_only=True)
        self.assertEqual(offline['annotationGCSUUID'], FIRST)
        self.assertEqual(offline['metadata']['detailCacheStatus'], 'current')

    def test_only_supported_hardware_and_consistent_identities_qualify(self):
        for name, options in [('hardware', dict(ver_hw='OTHER')), ('serial', dict(sys_uuid=serial(SECOND))),
                              ('rejected', dict(gcsIdentityStatus='rejected'))]:
            self.receipt(self.add(name, **options))
        self.assertEqual({m['droneName'] for m in self.query()['markers']}, {UNKNOWN})

    def test_same_controller_propagates_only_unambiguous_links(self):
        first = self.add('receipt')
        earlier = self.add('earlier')
        rejected = self.add('rejected', gcsIdentityStatus='rejected')
        self.receipt(first)
        names = {m['id']: m['droneName'] for m in self.query()['markers']}
        self.assertEqual(names, {first: 'Drone Essai 01', earlier: 'Drone Essai 01', rejected: UNKNOWN})
        self.assertEqual(self.query(scope={'logIDs': [earlier]})['markers'][0]['droneName'], 'Drone Essai 01')
        explicit = self.add('verified', gcsUUID=SECOND, gcsIdentityStatus='verified')
        names = {m['id']: m['droneName'] for m in self.query()['markers']}
        self.assertEqual(names, {first: UNKNOWN, earlier: UNKNOWN, rejected: UNKNOWN, explicit: 'Drone Essai 02'})

    def test_conflicting_receipt_cancels_the_inference(self):
        first = self.add('target')
        self.receipt(first)
        self.assertEqual(self.query()['markers'][0]['droneName'], 'Drone Essai 01')
        self.receipt(first, uuid=SECOND)
        self.assertEqual(self.query()['markers'][0]['droneName'], UNKNOWN)
        sibling = self.add('sibling')
        self.receipt(sibling)
        names = {m['id']: m['droneName'] for m in self.query()['markers']}
        self.assertEqual(names, {first: UNKNOWN, sibling: 'Drone Essai 01'})
        log = self.query('logs', scope={'logIDs': [first]})['snapshot']['logs'][0]
        self.assertEqual(log['annotationGCSSource'], 'conflict')
        self.assertNotIn('annotationGCSUUID', log)
        self.assertIn('contradictoire', log['annotationWarning'])

    def test_single_import_skips_unrelated_jobs_and_preserves_other_links(self):
        first = self.add('prior')
        self.receipt(first)
        repository.initialize(self.db)
        second = self.add('incoming', SECOND)
        self.receipt(second, SECOND)
        for size in range(1000, 1005):
            self.receipt(hashlib.sha256(str(size).encode()).hexdigest(), size=size)
        with patch.object(library_storage, 'validate_job', wraps=library_storage.validate_job) as validate:
            repository.initialize(self.db, collected_log_id=second)
            self.assertEqual(validate.call_count, 2)
        markers = repository.query(self.db, dict(kind='map-overview', annotations=self.annotations), read_only=True)['markers']
        self.assertEqual({m['id']: m['droneName'] for m in markers}, {first: 'Drone Essai 01', second: 'Drone Essai 02'})

    def test_detail_snapshot_and_export_reuse_local_evidence_without_altering_caches(self):
        first = self.add('target')
        earlier = self.add('earlier')
        self.receipt(first)
        self.db.execute('INSERT INTO flight_details SELECT id,?,summary FROM logs', (analyzer.PARSER_VERSION,))
        self.db.commit()
        repository.initialize(self.db)
        for digest, source in [(first, 'collection'), (earlier, 'controller')]:
            detail = analyzer.detail(digest, self.database, read_only=True)
            self.assertEqual(detail['annotationGCSUUID'], FIRST)
            self.assertEqual(detail['annotationGCSSource'], source)
            self.assertNotIn('gcsUUID', detail['metadata'])
        for log in analyzer.snapshot(self.db)['logs']:
            self.assertEqual(log['annotationGCSUUID'], FIRST)
        for table in ['logs', 'flight_details']:
            self.assertTrue(all('annotationGCSUUID' not in json.loads(item[0])
                                for item in self.db.execute('SELECT summary FROM ' + table)))
        for shared in [False, True]:
            capture = self.root / ('capture-' + str(shared))
            report = self.root / ('report-' + str(shared))
            library_reports.capture_report(self.database, capture, {
                'options': {'format': 'json', 'excludeIdentity': shared}, 'query': {'annotations': self.annotations}})
            library_reports.prepare_report(capture, report)
            raw = (report / 'rapport.json').read_text()
            if shared:
                self.assertNotIn('Essai 01', raw)
                self.assertNotIn(FIRST, raw)
                self.assertNotIn('annotationGCS', raw)
            else:
                logs = json.loads(raw)['logs']
                self.assertEqual({log['stockNumber'] for log in logs}, {'Essai 01'})
                self.assertEqual({log['annotationGCSSource'] for log in logs}, {'collection', 'controller'})

    def test_damaged_queue_does_not_prevent_opening_the_map(self):
        self.add('log')
        self.queue.write_bytes(b'unreadable')
        self.assertEqual(self.query()['markers'][0]['droneName'], UNKNOWN)
        self.assertEqual(self.queue.read_bytes(), b'unreadable')
