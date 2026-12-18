"""Downloaded files must match History, even for session IDs and off-by-one filenames."""
import contextlib
import hashlib
import io
import json
from pathlib import Path
import sqlite3
import struct
import sys
import tempfile
from types import SimpleNamespace
import unicodedata
import unittest
from unittest.mock import patch

from fixture_ulog import GCS_UUID, MAGIC, info, record, synthetic_ulog

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources' / 'KataLog' / 'Resources'))
import analyzer
import collection_naming
import gcs_collect as gcs
import usb_collect as usb

ONE = '0102030405060708090A0B0C'
TWO = '112233445566778899AABBCC'
REMOTE = gcs.LOG_ROOT + '/2024-02-29/23_59_58.ulg'
SESSION = gcs.LOG_ROOT + '/sess080/log002.ulg'
START = 1709251199  # 2024-02-29 23:59:59 UTC


def controller(uuid):
    return '000600000000' + bytes.fromhex(uuid)[::-1].hex()


def recording(uuid=ONE, start=START, jitter=0):
    """Invented Aqua log. No dance_status. First fix is after the UTC day boundary."""
    raw = MAGIC + b'\x01' + struct.pack('<Q', 10_000_000)
    raw += info('sys_uuid', controller(uuid)) + info('ver_hw', 'SYSTORK_AQUADRONE')
    raw += record('F', b'sensor_gps:uint64_t timestamp;uint64_t time_utc_usec;uint8_t fix_type;')
    raw += record('A', struct.pack('<BH', 0, 0) + b'sensor_gps')
    for i in range(2, 6):
        raw += record('D', struct.pack('<HQQB', 0, (10+i)*1_000_000, (start+i+(jitter if i == 5 else 0))*1_000_000, 6))
    return raw


class DownloadNamingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.library = self.root / 'local'
        self.folder = self.root / 'copies'
        self.library.mkdir()
        self.folder.mkdir()
        self.labels({'gcs:'+ONE: 'AQUA_2', 'gcs:'+TWO: 'AQUA_3'})

    def labels(self, values):
        (self.library / 'annotations.json').write_text(json.dumps({'schemaVersion': 1, 'stockNumbers': values}))

    def collect(self, uuid=ONE, remote=REMOTE, payload=None, *, cached=False, legacy=False):
        payload = payload if payload is not None else recording(uuid)
        def receive(_host, _port, _staging, part, size, report, **kwargs):
            self.assertFalse(cached, 'Unexpected second network transfer')
            part.write_bytes(payload)
            return hashlib.sha256(payload).hexdigest()
        output = io.StringIO()
        with (contextlib.redirect_stdout(output),
              patch.object(gcs, 'verify_remote_size') as verify,
              patch.object(gcs, 'request_staging', return_value='staging') as stage,
              patch.object(gcs, 'copy_http', side_effect=receive)):
            options = {} if legacy else {'naming_library': self.library}
            gcs.download('ground.invalid', 1999, 8080, uuid, remote, len(payload), self.folder, **options)
        self.assertEqual(verify.call_count, 0 if cached else 2)
        self.assertEqual(stage.call_count, 0 if cached else 1)
        event = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual((event['event'], event['path'], event['cached']), ('downloaded', remote, cached))
        path = Path(event['localPath'])
        self.assertEqual(path.read_bytes(), payload)
        proof = json.loads(Path(str(path)+'.katalog.json').read_text())
        self.assertEqual(proof['source']['path'], remote)
        self.assertEqual(proof['source']['uuid'], uuid)
        self.assertEqual(proof['sha256'], hashlib.sha256(payload).hexdigest())
        return path

    def test_history_gps_start_and_alias_on_both_drones(self):
        for uuid, remote, alias in ((ONE, REMOTE, 'AQUA_2'), (TWO, SESSION, 'AQUA_3')):
            with self.subTest(alias=alias):
                path = self.collect(uuid, remote)
                self.assertEqual(path.name, alias+'__2024-02-29__23_59_59.ulg')
                self.assertEqual(path.stat().st_mtime, START)
                if sys.platform == 'darwin':
                    self.assertEqual(path.stat().st_birthtime, START)
                parsed = analyzer.analyze_file(path, path.parent)
                self.assertEqual((parsed['date'], parsed['dateSource']), ('2024-02-29T23:59:59Z', 'gps'))
                self.assertEqual(parsed['fileName'], path.name)
                proof = json.loads(Path(str(path)+'.katalog.json').read_text())
                self.assertEqual(proof['recordedAt'], parsed['date'])
                self.assertNotEqual(proof['collectedAt'], proof['recordedAt'])

    def test_cache_and_inventory_survive_alias_change(self):
        path = self.collect()
        self.labels({'gcs:'+ONE:'Changed'})
        self.assertEqual(self.collect(cached=True), path)
        with patch.object(gcs, 'list_directory', return_value=([], [{'path':REMOTE, 'size':len(recording())}])):
            item, = gcs.inventory('ground.invalid', 1999, ONE, self.folder)
        self.assertTrue(item['isDownloaded'])
        self.assertEqual(item['localPath'], str(path))
        self.assertEqual(item['path'], REMOTE)
        self.assertEqual(list(self.folder.rglob('*.ulg')), [path])

    def test_old_receipt_stays_usable_without_renaming(self):
        old = self.collect(legacy=True)
        self.assertEqual(old.name, '23_59_58.ulg')
        self.assertEqual(self.collect(cached=True), old)

    def test_remote_path_clock_is_preserved_if_gps_unreliable(self):
        path = self.collect(payload=recording(jitter=60))
        self.assertEqual(path.name, 'AQUA_2__2024-02-29__23_59_58.ulg')
        parsed = analyzer.analyze_file(path, path.parent)
        self.assertEqual((parsed['dateSource'], parsed['date']), ('path', '2024-02-29T23:59:58'))

    def test_distinct_logs_in_the_same_second_never_overwrite_each_other(self):
        first = self.collect()
        second_remote = REMOTE.replace('58.ulg', '59.ulg')
        second = self.collect(remote=second_remote)
        self.assertNotEqual(first, second)
        self.assertTrue(second.name.startswith('AQUA_2__2024-02-29__23_59_59'))
        self.assertEqual(self.collect(remote=second_remote, cached=True), second)
        self.assertEqual(self.collect(cached=True), first)
        self.assertEqual(len(list(self.folder.rglob('*.ulg'))), 2)

    def test_interruption_after_publishing_the_data_keeps_initial_alias(self):
        with patch.object(gcs, 'publish_manifest', side_effect=OSError('interrupted')), self.assertRaises(OSError):
            self.collect()
        self.labels({})
        path = self.collect(cached=True)
        self.assertEqual(path.name, 'AQUA_2__2024-02-29__23_59_59.ulg')
        self.assertFalse(list(self.folder.rglob('*.pending.json')))
        self.assertFalse(list(self.folder.rglob('*.part')))

    def test_cancel_during_metadata_parsing_does_not_publish(self):
        with patch.object(analyzer, 'ULog', side_effect=gcs.Cancelled('stop')), self.assertRaises(gcs.Cancelled):
            self.collect()
        self.assertFalse([p for p in self.folder.rglob('*') if p.is_file()])

    def test_alias_is_a_single_portable_component(self):
        self.labels({'gcs:'+ONE: '../Été: A\\B /🚤\n' + 'é' * 200})
        path = self.collect()
        self.assertTrue(path.name.startswith('_Été_ A_B _🚤_'))
        self.assertEqual(path.parent, self.folder / ONE / '2024-02-29')
        self.assertLessEqual(len(unicodedata.normalize('NFD', path.name+'.katalog.json').encode()), 255)
        self.assertEqual(self.collect(cached=True), path)

    def test_unknown_drone_gets_the_right_time_without_inventing_an_alias(self):
        self.labels({})
        path = self.collect()
        self.assertEqual(path.name, Path(REMOTE).name)
        self.assertEqual(path.stat().st_mtime, START)

    def test_legacy_controller_name_and_conflicting_aqua_identity(self):
        self.labels({'ulog:'+controller(ONE): '007', 'gcs:'+TWO: 'Wrong'})
        self.assertTrue(self.collect().name.startswith('007__'))
        self.labels({'gcs:'+TWO: 'Wrong'})
        # A valid timestamp is independent of a rejected drone attribution.
        path = self.collect(TWO, payload=recording(ONE))
        self.assertEqual(path.name, Path(REMOTE).name)
        self.assertEqual(path.stat().st_mtime, START)

    def test_recorded_identity_wins_over_transport_name(self):
        self.labels({'gcs:'+GCS_UUID.hex().upper(): 'Recorded', 'gcs:'+ONE: 'Transport'})
        path = self.collect(payload=synthetic_ulog(samples=10))
        self.assertTrue(path.name.startswith('Recorded__'))

    def test_parser_failure_preserves_verified_bytes_and_no_false_date(self):
        with patch.object(analyzer, 'ULog', side_effect=Exception('unsupported flags')):
            path = self.collect(remote=SESSION)
        self.assertEqual(path.name, 'AQUA_2__log002.ulg')
        self.assertNotIn('recordedAt', json.loads(Path(str(path)+'.katalog.json').read_text()))

    def test_large_logs_use_only_clock_metadata_and_check_the_last_sample(self):
        padding = record('L', b'0' * 65535) * 8
        with patch.object(analyzer, 'MAX_IMPORT_FILE_BYTES', 16):
            payload = recording() + padding
            view = collection_naming.large_log_metadata(io.BytesIO(payload), len(payload))
            self.assertEqual(view.read(), recording())
            path = self.collect(payload=payload)
            self.assertEqual(path.name, 'AQUA_2__2024-02-29__23_59_59.ulg')
            self.assertEqual(path.stat().st_mtime, START)
            late_jump = record('D', struct.pack('<HQQB', 0, 16_000_000, (START+60)*1_000_000, 6))
            other = self.collect(TWO, payload=recording(TWO)+padding+late_jump)
            self.assertEqual(other.name, 'AQUA_3__2024-02-29__23_59_58.ulg')

    def test_clock_budget_never_blocks_a_complete_download(self):
        with patch.object(analyzer, 'MAX_IMPORT_FILE_BYTES', 16), patch.object(collection_naming, 'MAX_CLOCK_BYTES', 48):
            self.assertEqual(self.collect().name, 'AQUA_2__2024-02-29__23_59_58.ulg')

    def test_named_copy_and_proof_cannot_be_overwritten(self):
        original = self.collect()
        original.write_bytes(b'x' * original.stat().st_size)
        with self.assertRaises(gcs.CollectionError):
            self.collect()
        self.assertEqual(set(original.read_bytes()), {ord('x')})
        self.assertEqual(len(list(self.folder.rglob('*.ulg'))), 1)

    def test_cloud_only_named_copy_or_manifest_is_never_downloaded_again(self):
        from test_gcs_collect import LocalCloudCacheTests
        path = self.collect()
        for cloud in (path, Path(str(path)+'.katalog.json')):
            with LocalCloudCacheTests.dataless({cloud}), self.assertRaises(gcs.CloudFileUnavailable):
                self.collect(cached=True)
        self.assertEqual(self.collect(cached=True), path)

    def test_never_stamp_a_different_file_or_a_second_link(self):
        saved = self.root / 'saved.ulg'
        saved.write_bytes(recording())
        original_time = saved.stat().st_mtime_ns
        describe = collection_naming.describe
        def replace(*args, **kwargs):
            value = describe(*args, **kwargs)
            part, = self.folder.rglob('*.part')
            part.unlink()
            part.hardlink_to(saved)
            return value
        with patch.object(collection_naming, 'describe', replace), self.assertRaises(gcs.LocalResumeConflict):
            self.collect()
        self.assertEqual(saved.stat().st_mtime_ns, original_time)
        self.assertFalse(list(self.folder.rglob('*.ulg')))

    def test_pending_name_cannot_escape_its_directory(self):
        with patch.object(gcs, 'publish_manifest', side_effect=OSError('interrupted')), self.assertRaises(OSError):
            self.collect()
        pending, = self.folder.rglob('*.pending.json')
        receipt = json.loads(pending.read_text())
        receipt['localFilename'] = '../attack__log.ulg'
        pending.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(gcs.CollectionError, 'Nom de finalisation'):
            self.collect()
        self.assertFalse(list(self.root.rglob('attack__log.ulg')))
        self.assertTrue(pending.exists())

    def test_concurrent_receipt_is_not_replaced(self):
        publish = gcs.publish_manifest
        def concurrent(pending, receipt):
            receipt.write_bytes(b'not ours')
            publish(pending, receipt)
        with patch.object(gcs, 'publish_manifest', concurrent), self.assertRaises(FileExistsError):
            self.collect()
        manifest, = self.folder.rglob('*.katalog.json')
        self.assertEqual(manifest.read_bytes(), b'not ours')
        with self.assertRaises(gcs.CollectionError):
            self.collect()
        self.assertEqual(manifest.read_bytes(), b'not ours')

    def test_growing_named_log_keeps_both_revisions_and_their_cache_keys(self):
        first = self.collect()
        extra = recording() + record('D', struct.pack('<HQQB', 0, 16_000_000, (START+6)*1_000_000, 6))
        second = self.collect(payload=extra)
        self.assertNotEqual(first, second)
        self.assertEqual(self.collect(cached=True), first)
        self.assertEqual(self.collect(payload=extra, cached=True), second)

    def test_tls_receipts_remain_isolated(self):
        plain = self.collect()
        peer = SimpleNamespace(directory='GCS-TLS-test', proof={'caSHA256': 'a' * 64})
        token = gcs.TLS_PEER.set(peer)
        try:
            secure = self.collect()
            self.assertEqual(secure.name, plain.name)
            self.assertNotEqual(secure, plain)
            self.assertEqual(secure, self.collect(cached=True))
        finally:
            gcs.TLS_PEER.reset(token)
        self.assertEqual(plain, self.collect(cached=True))

    def test_direct_mavftp_resumes_using_remote_name_then_publishes_local_name(self):
        import test_gcs_direct as direct
        payload = recording() + record('D', struct.pack('<H', 7) + bytes(3000))
        def direct_read(vehicle):
            output = io.StringIO()
            with patch.object(direct.socket, 'create_connection', return_value=vehicle), contextlib.redirect_stdout(output):
                gcs.download('ground.invalid', 1999, 8080, ONE, direct.REMOTE, len(payload), self.folder,
                             direct_ip=direct.IP, naming_library=self.library)
            return json.loads(output.getvalue().splitlines()[-1])
        with self.assertRaises(ConnectionError):
            direct_read(direct.Vehicle(payload, mode='interrupt'))
        journal, = self.folder.rglob('*.direct.resume.json')
        self.assertEqual(journal.name, Path(direct.REMOTE).name+'.katalog.direct.resume.json')
        self.labels({'gcs:'+ONE: 'New name'})
        path = Path(direct_read(direct.Vehicle(payload))['localPath'])
        self.assertEqual(path.name, 'New name__2024-02-29__23_59_59.ulg')
        self.assertEqual(path.read_bytes(), payload)
        self.assertEqual(path.stat().st_mtime, START)
        self.assertFalse(journal.exists())
        self.assertTrue(direct_read(direct.Vehicle(payload))['cached'])

    def test_usb_uses_known_controller_and_repairs_a_missing_named_copy(self):
        from test_usb_collect import WireVehicle, UID
        with contextlib.closing(sqlite3.connect(self.library / 'library.sqlite')) as db:
            db.execute('CREATE TABLE kl_logs(drone_id, gcs_status, gcs_uuid)')
            db.execute('INSERT INTO kl_logs VALUES(?,?,?)', (controller(TWO), 'collected', TWO))
            db.commit()
        payload = recording(TWO)
        entry = {'id': 1, 'timeUTC': 1700000000, 'size': len(payload)}
        def copy(expected=None):
            output = io.StringIO()
            with contextlib.redirect_stdout(output), usb.USBSession(WireVehicle(payload)) as session:
                usb.download(session, UID, entry, self.folder, expected, naming_library=self.library)
            return json.loads(output.getvalue().splitlines()[-1])
        event = copy()
        path = Path(event['localPath'])
        self.assertEqual(path.name, 'AQUA_3__2024-02-29__23_59_59.ulg')
        self.assertEqual(path.stat().st_mtime, START)
        self.assertTrue(copy()['cached'])
        self.labels({})
        path.unlink()
        with self.assertRaises(usb.CollectionError):
            copy()
        self.assertEqual(copy(event['sha256'])['localPath'], str(path))
        self.assertEqual(path.read_bytes(), payload)
        self.assertEqual(path.stat().st_mtime, START)
