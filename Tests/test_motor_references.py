"""Invented public ULogs. The same addresses can serve different motors."""
import hashlib
import json
from pathlib import Path
from contextlib import closing
import struct
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from fixture_ulog import MAGIC, info, record

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/KataLog/Resources'))
import analyzer
import library_reports as reports
import library_repository as repository
from motor_references import enrich_motors


def motor_log(ids=(6901, 6902, 6903, 6904), addresses=(110, 111, 112, 113),
              messages=(), faults=(), next_addresses=None, changes=(), functions=(101, 102, 103, 104),
              extra_initial=()):
    def parameter(name, value):
        key = (('float ' if isinstance(value, float) else 'int32_t ') + name).encode()
        return record('P', bytes([len(key)]) + key + struct.pack('<f' if isinstance(value, float) else '<i', value))

    def esc(stamp, nodes):
        fields = [v for pair in zip(nodes, functions) for v in pair]
        return record('D', struct.pack('<HQB8B', 1, stamp, 4, *fields))

    data = MAGIC + bytes([1]) + struct.pack('<Q', 1_000_000)
    data += info('sys_uuid', 'SYNTHETIC-MOTOR-CONTROLLER')
    data += info('drone_name', 'Arbitrary name')
    data += record('F', b'esc_report:uint8_t esc_address;uint8_t actuator_function;')
    data += record('F', b'esc_status:uint64_t timestamp;uint8_t esc_count;esc_report[4] esc;')
    data += record('F', b'torqeedo_error:uint64_t timestamp;uint8_t err_code;uint8_t uavcan_node_id;uint8_t motor_id;')
    for i, value in enumerate(ids):
        if value is not None:
            data += parameter(f'UAVCAN{i}_M_ID', value)
        data += parameter(f'UAVCAN_EC_FUNC{i+1}', 101+i)
    for name, value in extra_initial:
        data += parameter(name, value)
    if addresses is not None:
        data += record('A', struct.pack('<BH', 0, 1) + b'esc_status')
    if faults:
        data += record('A', struct.pack('<BH', 0, 2) + b'torqeedo_error')
    if addresses is not None:
        data += esc(1_000_000, addresses)
    for i, (slot, node, code) in enumerate(faults):
        data += record('D', struct.pack('<HQBBB', 2, 1_010_000+i*1000, code, node, slot))
    for i, text in enumerate(messages):
        data += record('L', struct.pack('<BQ', 51, 1_010_300+i*1000) + text.encode())
    for name, value in changes:
        data += parameter(name, value)
    if addresses is not None:
        data += esc(2_000_000, next_addresses or addresses)
    return data


ERROR = '[uavcan:111:] Torqeedo: err:7 motor high current'
REBOOT = '[ActuatorEffectiveness] Rebooting motor 1 (address 111)'
RESET = '[uavcan:111:] Torqeedo: zero throttle required'


class MotorReferenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / 'card'
        self.source.mkdir()
        self.file = self.source / 'log.ulg'
        self.database = self.root / 'library.sqlite'

    def analyze(self, messages=(ERROR,), **options):
        raw = motor_log(messages=messages, **options)
        self.file.write_bytes(raw)
        log = analyzer.analyze_file(self.file, self.source, detailed=True)
        self.assertEqual(log['status'], 'ok', log['issues'])
        self.assertEqual(log['id'], hashlib.sha256(raw).hexdigest())
        self.assertEqual([m['text'] for m in log['messages']], list(messages))
        return log

    def test_same_node_and_controller_distinct_ids_and_unchanged_message_keys(self):
        keys = set()
        for prefix, ref in [(69, 'E02'), (70, 'F02'), (71, 'G02')]:
            with self.subTest(prefix=prefix):
                ids = tuple(prefix*100 + i for i in range(1, 5))
                log = self.analyze((ERROR, REBOOT, RESET), ids=ids, faults=[(1, 111, 7)])
                for m in log['messages']:
                    motor = m['motor']
                    self.assertEqual((motor['reference'], motor['index'], motor['node'],
                                      motor['function'], motor['parameterValue']), (ref, 1, 111, 102, ids[1]))
                self.assertEqual([m['motor']['kind'] for m in log['messages']], ['error', 'restart', 'throttle'])
                self.assertEqual(log['messages'][0]['motor']['code'], 7)
                keys.add(log['messages'][0]['groupKey'])
        self.assertEqual(keys, {'Autres|ERROR|' + ERROR})

    def test_multiple_motors_without_reboot_and_an_unrelated_message(self):
        messages = [ERROR.replace('111', '110'), ERROR, REBOOT, RESET,
                    '[commander] forcing lockdown (motors off)', '[uavcan:111:] unrelated',
                    '[logger] user text ' + ERROR, '[uavcan] [Prev. State] ARMED [New State] THROTTLE_RESET']
        log = self.analyze(messages, faults=[(0, 110, 7), (1, 111, 7), (1, 111, 7)])
        self.assertEqual([m.get('motor', {}).get('reference') for m in log['messages']],
                         ['E01', 'E02', 'E02', 'E02', None, None, None, None])
        self.assertTrue(all('motor' not in m for m in log['messages'][4:]))
        self.assertEqual([(f['motor']['reference'], f['code'], f['count'])
                          for f in log['motorDiagnostics']['faults']], [('E01', 7, 1), ('E02', 7, 2)])

    def test_custom_address_parameter_permutation_and_no_fixed_numbering(self):
        log = self.analyze((ERROR, ), ids=(7104, 6901, 7002, 6903), addresses=(111, 80, 45, 19))
        motor = log['messages'][0]['motor']
        self.assertEqual((motor['reference'], motor['index'], motor['node']), ('G04', 0, 111))

    def test_structured_fault_without_text(self):
        log = self.analyze((), faults=[(3, 113, 50), (3, 113, 7), (3, 113, 0)])
        self.assertEqual(len(log['messages']), 0)
        faults = log['motorDiagnostics']['faults']
        self.assertEqual({(r['motor']['reference'], r['code']) for r in faults}, {('E04', 50), ('E04', 7)})

    def test_repeated_parameter_definitions_must_agree_even_in_the_header(self):
        for field, original, changed in [('UAVCAN1_M_ID', 6902, 7002), ('UAVCAN_EC_FUNC2', 102, 115)]:
            with self.subTest(field=field):
                same = self.analyze(extra_initial=[(field, original)])
                self.assertEqual(same['messages'][0]['motor']['reference'], 'E02')
                conflict = self.analyze(extra_initial=[(field, changed), (field, original)])
                self.assertEqual(conflict['messages'][0]['motor']['reason'], 'changed')
                self.assertNotIn('reference', conflict['messages'][0]['motor'])

    def test_incomplete_fault_still_exposes_conflicting_link_and_inactive_esc_is_ignored(self):
        log = dict(topics=['torqeedo_error'], coverage=[], messages=[dict(text=ERROR)])
        esc = SimpleNamespace(name='esc_status', data={'esc_count': [2, 2], 'esc[1].esc_address': [111, 111],
                                                       'esc[2].esc_address': [111, 111]})
        ulog = SimpleNamespace(initial_parameters={'UAVCAN1_M_ID': 6902}, data_list=[esc])
        enrich_motors(log, ulog, detailed=True)
        self.assertEqual(log['messages'][0]['motor']['reference'], 'E02')
        ulog.data_list.append(SimpleNamespace(name='torqeedo_error', data={'motor_id': [2], 'uavcan_node_id': [111]}))
        enrich_motors(log, ulog, detailed=True)
        self.assertEqual(log['messages'][0]['motor']['reason'], 'conflict')
        self.assertFalse(log['motorDiagnostics']['faults'])
        self.assertTrue(log['coverage'])

    def test_absent_zero_invalid_or_duplicated_identifiers_do_not_guess(self):
        for bad in [None, 0, -1, 6900, 3499, 9152, 6902.0, 6901]:
            with self.subTest(bad=bad):
                log = self.analyze(ids=(6901, bad, 6903, 6904))
                m = log['messages'][0]['motor']
                self.assertFalse(m.get('reference'))
                self.assertTrue(m['reason'])
                self.assertEqual((m['index'], m['node']), (1, 111))

    def test_contradictory_evidence_disables_only_affected_motors(self):
        for options in [
            dict(addresses=(111, 111, 112, 113)),
            dict(next_addresses=(110, 90, 112, 113)),
            dict(functions=(101, 104, 103, 104)),
            dict(faults=[(0, 111, 7)]),
            dict(changes=[('UAVCAN1_M_ID', 7002)]),
            dict(changes=[('UAVCAN_EC_FUNC2', 104)]),
            dict(changes=[('UAVCAN0_M_ID', 6902)]),
        ]:
            with self.subTest(options=options):
                messages = self.analyze([ERROR, ERROR.replace('111', '112')], **options)['messages']
                self.assertFalse(messages[0]['motor'].get('reference'))
                self.assertTrue(messages[0]['motor']['reason'])
                self.assertEqual(messages[1]['motor']['reference'], 'E03')
        log = self.analyze((ERROR, REBOOT.replace('motor 1', 'motor 0')))
        self.assertTrue(all(not m['motor'].get('reference') for m in log['messages']))

    def test_no_esc_or_no_index_requires_real_link(self):
        self.assertFalse(self.analyze(addresses=None)['messages'][0]['motor'].get('reference'))
        log = self.analyze(addresses=None, faults=[(1, 111, 7)])
        self.assertEqual(log['messages'][0]['motor']['reference'], 'E02')
        log = self.analyze((REBOOT,), addresses=None)
        self.assertEqual(log['messages'][0]['motor']['reference'], 'E02')
        log = self.analyze(('[health_and_arming_checks] Preflight Fail: Motor failure detected',))
        self.assertFalse(log['messages'][0]['motor'].get('reference'))

    def test_fleet_occurrences_stay_per_log_despite_same_group_and_renaming(self):
        for prefix in (69, 70, 71):
            ids = tuple(prefix*100 + i for i in range(1, 5))
            (self.source / f'{prefix}.ulg').write_bytes(motor_log(ids=ids, messages=[ERROR]))
        snapshot = analyzer.scan(self.source, self.database)
        expected = {v['id']: v['messages'][0]['motor']['reference'] for v in snapshot['logs']}
        self.assertEqual(set(expected.values()), {'E02', 'F02', 'G02'})
        self.assertEqual(len(snapshot['logs']), 3)
        request = {'kind':'messages', 'annotations':{'stockNumbers':{'ulog:SYNTHETIC-MOTOR-CONTROLLER':'G99'}}}
        with closing(analyzer.open_database(self.database)) as db:
            page = repository.query(db, request)['occurrences']
            groups = repository.query(db, {'kind':'groups'})
            self.assertEqual(groups['total'], 1)
            self.assertEqual(groups['groups'][0]['motorSummary'],
                             {'references': ['E02', 'F02', 'G02'], 'node': 111, 'unresolved': 0})
        self.assertEqual({m['logID']: m['message']['motor']['reference'] for m in page}, expected)
        self.assertEqual({m['droneName'] for m in page}, {'Drone G99'})

    def test_group_only_lists_motors_in_selected_logs_and_counts_unknowns(self):
        for number in (6902, 7002, 0):
            (self.source / f'{number}.ulg').write_bytes(motor_log(
                ids=(6901, number, 6903, 6904), messages=[ERROR, ERROR]))
        logs = analyzer.scan(self.source, self.database)['logs']
        with closing(analyzer.open_database(self.database)) as db:
            repository.initialize(db)
        with closing(analyzer.open_database(self.database, read_only=True)) as db:
            def query(**scope):
                result = repository.query(db, {'kind': 'groups', 'scope': scope}, read_only=True)
                return result['groups'][0]['motorSummary']
            for scope in ({}, {'alertOnly': True}, {'search': 'Torqeedo'}):
                self.assertEqual(query(**scope), {'references': ['E02', 'F02'], 'node': 111, 'unresolved': 2})
            for log in logs:
                ref = log['messages'][0]['motor'].get('reference')
                self.assertEqual(query(logIDs=[log['id']]), {
                    'references': [ref] if ref else [], 'node': 111, 'unresolved': 0 if ref else 2})

    def legacy_cache(self):
        self.file.write_bytes(motor_log(messages=[ERROR, REBOOT], faults=[(1, 111, 7)]))
        with patch('flight_data.enrich_motors'):
            identity = analyzer.scan(self.source, self.database)['logs'][0]['id']
            previous = analyzer.detail(identity, self.database)
        self.assertNotIn('motorDiagnostics', previous)
        return identity

    def test_previous_detail_refreshes_by_sha_without_rewriting_the_summary(self):
        identity = self.legacy_cache()
        with closing(analyzer.open_database(self.database)) as db:
            before = db.execute('SELECT summary FROM logs').fetchone()[0]
            revision = db.execute("SELECT id FROM analysis_revisions WHERE kind='detail'").fetchone()[0]
            page = repository.query(db, {'kind':'messages'})
            self.assertEqual(page['occurrences'][0]['message']['motor']['reason'], 'unavailable')
        for read_only in [True, False]:
            log = analyzer.detail(identity, self.database, read_only=read_only)
            self.assertEqual(log['messages'][0]['motor']['reference'], 'E02')
            self.assertEqual('analysisRevision' in log, not read_only)
            with closing(analyzer.open_database(self.database, read_only=True)) as db:
                self.assertEqual(db.execute('SELECT summary FROM logs').fetchone()[0], before)
                page = repository.query(db, {'kind':'messages'}, read_only=True)
                self.assertEqual([o['message']['motor'].get('reference') for o in page['occurrences']],
                                 [None, None] if read_only else ['E02', 'E02'])
                self.assertEqual(page['occurrences'][0]['message']['rawTimestamp'], 1_010_300)
        historical = analyzer.detail(identity, self.database, revision=revision)
        self.assertEqual(historical['messages'][0]['motor']['reason'], 'unavailable')
        self.assertNotIn('motorDiagnostics', historical)
        with patch('analyzer.analyze_file', side_effect=AssertionError('Unexpected reread')):
            cached = analyzer.detail(identity, self.database)
        self.assertEqual(cached['messages'][1]['motor']['reference'], 'E02')
        self.assertEqual(analyzer.scan(self.source, self.database)['logs'][0]['messages'][1]['motor']['reference'], 'E02')
        self.assertEqual(analyzer.scan(self.source, self.database)['importStats']['unchanged'], 1)

    def test_disconnected_or_replaced_log_keeps_old_cache_without_borrowing_a_reference(self):
        identity = self.legacy_cache()
        self.file.unlink()
        for replace in [False, True]:
            if replace:
                self.file.write_bytes(motor_log(ids=(7101, 7102, 7103, 7104), messages=[ERROR]))
            previous = analyzer.detail(identity, self.database)
            self.assertEqual(previous['metadata']['detailCacheStatus'], 'previous')
            self.assertEqual(previous['messages'][0]['motor']['reason'], 'unavailable')
            self.assertEqual(previous['id'], identity)
            self.assertEqual(previous['parameters']['UAVCAN1_M_ID'], '6902')
        with closing(analyzer.open_database(self.database, read_only=True)) as db:
            self.assertNotIn('motorDiagnostics', json.loads(db.execute('SELECT summary FROM flight_details').fetchone()[0]))

    def test_projection_must_match_original_occurrence_and_keep_other_metadata(self):
        identity = self.legacy_cache()
        detail = self.analyze((ERROR, REBOOT), faults=[(1, 111, 7)])
        self.assertEqual(detail['id'], identity)
        with closing(analyzer.open_database(self.database)) as db:
            first = detail['messages'][0]['motor']
            for key, value in [('id', 'other'), ('text', 'different'), ('level', 'DEBUG'), ('timestampSeconds', 999),
                               ('level', []), ('timestampSeconds', {}), ('motor', dict(first, node=110)),
                               ('motor', dict(first, reference='F02')), ('motor', dict(first, index=[]))]:
                repository.project_motor_references(db, identity, [dict(detail['messages'][0], **{key: value})])
                self.assertNotIn('motor', json.loads(db.execute('SELECT metadata_json FROM kl_messages WHERE sequence=0').fetchone()[0]))
            repository.project_motor_references(db, 'wrong-id', detail['messages'])
            self.assertNotIn('motor', json.loads(db.execute('SELECT metadata_json FROM kl_messages WHERE sequence=0').fetchone()[0]))

    def test_filtered_or_masked_report_omits_counts_from_excluded_signals(self):
        self.file.write_bytes(motor_log(messages=[ERROR, REBOOT], faults=[(1, 111, 7)]))
        log = analyzer.scan(self.source, self.database)['logs'][0]
        analyzer.detail(log['id'], self.database)
        key = repository.classification_key(log['messages'][0])
        for index, query in enumerate([{'maskedMessageKeys': [key]}, {'scope': {'families': ['Propulsion']}}]):
            capture, output = self.root / f'capture-{index}', self.root / f'report-{index}'
            reports.capture_report(self.database, capture, {'query': query, 'options': {
                'format': 'json', 'includeCachedDetails': True}})
            reports.prepare_report(capture, output)
            value = json.loads((output / 'rapport.json').read_bytes())['logs'][0]
            self.assertNotIn('motorDiagnostics', value)
            self.assertEqual([m['text'] for m in value['messages']], [REBOOT])
            self.assertEqual(value['messages'][0]['motor']['reference'], 'E02')

    def test_reports_preserve_per_log_evidence_but_anonymized_reports_strip_it(self):
        self.file.write_bytes(motor_log(messages=[ERROR, REBOOT], faults=[(1, 111, 7)]))
        identity = analyzer.scan(self.source, self.database)['logs'][0]['id']
        analyzer.detail(identity, self.database)
        for shared in [False, True]:
            capture, output = self.root / f'capture-{shared}', self.root / f'report-{shared}'
            reports.capture_report(self.database, capture, {'query':{}, 'options':{
                'format':'json', 'includeCachedDetails':True, 'excludeIdentity':shared}})
            reports.prepare_report(capture, output)
            data = json.loads((output / 'rapport.json').read_bytes())
            log = data['logs'][0]
            if shared:
                self.assertNotIn('motorDiagnostics', log)
                self.assertNotIn('motor', log['messages'][0])
                self.assertNotIn('E02', json.dumps(log))
            else:
                self.assertEqual(log['messages'][0]['motor']['reference'], 'E02')
                self.assertEqual(log['messages'][0]['text'], ERROR)
                self.assertEqual(log['motorDiagnostics']['faults'][0]['motor']['reference'], 'E02')
