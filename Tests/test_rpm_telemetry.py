"""Invented motor channels. No aircraft, flight data or fixture paths required."""
from base64 import b64decode
import hashlib
import json
from pathlib import Path
import sqlite3
import struct
import sys
import tempfile
from types import SimpleNamespace as NS
import unittest
from unittest.mock import patch

import numpy as np

from fixture_ulog import MAGIC, record

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'Sources/KataLog/Resources'))
import analyzer
from motor_references import enrich_motors
from telemetry_extractor import catalogue, extract_recipe, extract_series, requested_fields

START = 8_000_000


def field(i):
    return f'esc[{i}].esc_rpm'


def recipe(*indices):
    return [['esc_status', field(i)] for i in indices]


def recording(columns, *, times=None, counts=None, instance=0, errors=(), messages=()):
    n = len(columns[0])
    stamps = np.arange(n) * 250_000 if times is None else np.array(times)
    data = {'timestamp': START + stamps, 'esc_count': np.full(n, len(columns)) if counts is None else counts}
    params = {}
    for index, values in enumerate(columns):
        prefix = f'esc[{index}].'
        data[field(index)] = np.asarray(values)
        data[prefix+'esc_address'] = np.full(n, 43+index)
        data[prefix+'esc_mot_id'] = np.full(n, 7410+index)
        data[prefix+'actuator_function'] = np.full(n, 101+index)
        params[f'UAVCAN{index}_M_ID'] = 7410+index
        params[f'UAVCAN_EC_FUNC{index+1}'] = 101+index
    datasets = [NS(name='esc_status', multi_id=instance, data=data)]
    if errors:
        datasets.append(NS(name='torqeedo_error', multi_id=6, data={
            'timestamp': [START+t for t, _, _ in errors],
            'motor_id': [i for _, i, _ in errors], 'uavcan_node_id': [43+i for _, i, _ in errors],
            'err_code': [code for _, _, code in errors]}))
    return NS(start_timestamp=START, data_list=datasets, initial_parameters=params, changed_parameters=[],
              logged_messages=[NS(timestamp=START+t, message=text) for t, text in messages])


def draw(log, *indices, **options):
    return extract_recipe(log, recipe(*indices), **options)['series']


class RPMTelemetryTests(unittest.TestCase):
    def test_cursor_keeps_every_source_tick_without_increasing_plot_budget(self):
        n = 3089
        columns = [((np.arange(n) * k) % 400) - 200 for k in (1, 3, 7, 17)]
        columns[2][500:503] = [-(2**31), 0, 2**31-1]
        stamps = np.arange(n) * 250000 + np.arange(n) % 71
        stamps[800:] += 5000000
        log = recording(columns, times=stamps, instance=3)
        args = dict(timeFrom=3, timeTo=735, instance=3)
        plotted = extract_recipe(log, recipe(0, 1, 2, 3), **args)
        self.assertNotIn('motorCursor', plotted)
        result = extract_recipe(log, recipe(0, 1, 2, 3), include_motor_cursor=True, **args)
        cursor = result.pop('motorCursor')
        self.assertEqual(plotted, result)
        self.assertLessEqual(result['displayedPointCount'], 2048)
        window = (stamps >= 3000000) & (stamps <= 735000000)
        np.testing.assert_array_equal(np.frombuffer(b64decode(cursor['clock']), '<f8'), stamps[window] / 1e6)
        for i, values in enumerate(columns):
            data = cursor['columns'][f'esc_status[3].{field(i)}']
            np.testing.assert_array_equal(np.frombuffer(b64decode(data['rpm']), '<i4'), values[window])
            np.testing.assert_array_equal(np.frombuffer(b64decode(data['segments']), '<i4'),
                                          (np.arange(n) >= 800)[window])

    def test_cursor_distinguishes_absent_channels_and_clock_gaps_from_zero(self):
        counts = np.full(30, 2)
        counts[4:6] = 1
        counts[20] = 0
        log = recording([[0]*30, [-17]*30], counts=counts)
        c = extract_recipe(log, recipe(0, 1), budget=18, include_motor_cursor=True)['motorCursor']
        clock = np.frombuffer(b64decode(c['clock']), '<f8')
        self.assertEqual(len(clock), 29)
        self.assertNotIn(5, clock)
        for i in (0, 1):
            data = c['columns'][f'esc_status[0].{field(i)}']
            rpm, segments = (np.frombuffer(b64decode(data[k]), '<i4') for k in ('rpm', 'segments'))
            self.assertEqual(rpm[4], 0)
            self.assertEqual(segments[4], -1 if i == 1 else 0)
            self.assertEqual(segments[6], i)
            self.assertEqual(segments[20], i+1)

    def test_no_extra_index_for_full_resolution_ambiguous_clock_or_oversize(self):
        log = recording([np.arange(90)])
        self.assertNotIn('motorCursor', extract_recipe(log, recipe(0), include_motor_cursor=True))
        with patch('rpm_telemetry.CURSOR_BYTE_LIMIT', 16):
            limited = extract_recipe(log, recipe(0), budget=16, include_motor_cursor=True)
            self.assertNotIn('motorCursor', limited)
            self.assertEqual(limited['displayedPointCount'], 16)
        log.data_list[0].data['timestamp'][7] = START
        self.assertNotIn('motorCursor', extract_recipe(log, recipe(0), budget=16, include_motor_cursor=True))

    def test_signed_shared_clock_all_subsets_exact_no_interpolation(self):
        columns = [[-9, 0, 400, -100], [80, 20, 10, 0], [100, 90, 80, 70], [-1, 0, 2, 5]]
        log = recording(columns, times=[50000, 290001, 545223, 786001])
        log.data_list[0].data['esc[0].timestamp'] = [33, 43, 53, 63]
        for bits in range(1, 16):
            selection = [i for i in range(4) if (1 << i) & bits]
            result = extract_recipe(log, recipe(*selection), timeFrom=.290001, timeTo=.545223)
            self.assertEqual(result['displayedPointCount'], 2 * len(selection))
            for i, series in zip(selection, result['series']):
                self.assertEqual(series['motor']['reference'], f'J{10+i}')
                self.assertEqual([p['value'] for p in series['points']], columns[i][1:3])
                self.assertEqual([p['timeSeconds'] for p in series['points']], [.290001, .545223])
                self.assertEqual((series['scale'], series['rawUnit'], series['unit']), (1, 'RPM', 'tr/min'))
                self.assertIn('EscReport.msg', series['unitSource'])
                self.assertEqual((series['strategy'], series['interpolation']), ('bucket-minmax', 'linear'))
                self.assertTrue(series['completeWindow'])
        single = extract_series(log, 'esc_status', field(1))
        self.assertEqual(single, draw(log, 1)[0])

    def test_padded_slots_disabled_true_zero_retained_and_partial_count_splits(self):
        log = recording([[0]*5, [0, 0, 99, 0, -4], [0]*5], counts=[2, 2, 1, 2, 2])
        links = enrich_motors(dict(messages=[], topics=['esc_status'], coverage=[]), log, detailed=True)
        fields = {item['field']: item for item in catalogue(log, links)}
        self.assertFalse(fields[field(2)]['extractable'])
        self.assertTrue(fields[field(0)]['extractable'])
        self.assertEqual(fields[field(0)]['motor']['reference'], 'J10')
        self.assertEqual(fields[field(1)]['unit'], 'tr/min')
        result = extract_recipe(log, recipe(0, 1, 2))
        self.assertEqual(result['missingFields'], ['esc_status[0].esc[2].esc_rpm'])
        first, second = result['series']
        self.assertEqual([p['value'] for p in first['points']], [0]*5)
        self.assertEqual(second['inactiveSampleCount'], 1)
        self.assertEqual([p['segment'] for p in second['points']], [0, 0, 1, 1])
        self.assertEqual([p['value'] for p in second['points']], [0, 0, 0, -4])
        with self.assertRaisesRegex(ValueError, 'renseignée'):
            extract_series(log, 'esc_status', field(2))
        log.data_list[0].data['esc_count'] = [1]
        self.assertEqual(draw(log, 0), [])

    def test_no_count_uses_populated_slots_only_and_no_phantom_padding(self):
        log = recording([[0, 0, 0], [0, 0, 0]])
        data = log.data_list[0].data
        del data['esc_count']
        for suffix in ['actuator_function', 'esc_mot_id', 'esc_address']:
            data['esc[1].'+suffix] = [0, 0, 0]
        self.assertEqual([s['field'] for s in draw(log, 0, 1)], [field(0)])

    def test_inactive_report_sentinels_cannot_contradict_an_active_motor(self):
        log = recording([[4, 3, 2], [8, 0, 5]], counts=[2, 1, 2])
        data = log.data_list[0].data
        data['esc[1].esc_mot_id'] = np.array([7411, 0xffffffff, 7411], dtype='uint32')
        data['esc[1].esc_address'] = [44, 43, 44]
        self.assertEqual([s['motor']['reference'] for s in draw(log, 0, 1)], ['J10', 'J11'])
        del data['esc[0].esc_address']
        detail = dict(messages=[], topics=['esc_status'], coverage=[])
        enrich_motors(detail, log, detailed=True)
        self.assertEqual(detail['motorDiagnostics']['motors'][0]['reason'], 'noLink')

    def test_microseconds_survive_an_integer_clock_above_double_precision(self):
        log = recording([[1, 2, 3]], times=[1, 250002, 500003])
        log.start_timestamp = 2**54 + 1
        log.data_list[0].data['timestamp'] += log.start_timestamp - START
        expected = [.000001, .250002, .500003]
        self.assertEqual([p['timeSeconds'] for p in draw(log, 0)[0]['points']], expected)
        self.assertEqual([p['timeSeconds'] for p in extract_series(log, 'esc_status', field(0))['points']], expected)

    def test_multiple_instances_same_slot_remain_independent_even_for_matching_ids(self):
        log = recording([[30, 40, 50]], errors=[(250000, 0, 7)])
        log.data_list += recording([[-4, -5, -6]], instance=2).data_list
        for instance, expected in [(0, [30, 40, 50]), (2, [-4, -5, -6])]:
            s, = draw(log, 0, instance=instance)
            self.assertEqual(s['instance'], instance)
            self.assertEqual([p['value'] for p in s['points']], expected)
            self.assertEqual(s['motor']['reason'], 'multipleInstances')
            self.assertEqual(s['motorEvents'], [])
            self.assertTrue(s['motorWarnings'])
        self.assertEqual(draw(log, 0, instance=1), [])
        log.data_list.append(log.data_list[0])
        with self.assertRaisesRegex(ValueError, 'même numéro'):
            draw(log, 0)

    def test_changed_missing_duplicated_contradictory_ids_keep_measurements(self):
        for case in ('absent', 'zero', 'duplicate', 'changed', 'wrongReport', 'varyingReport',
                     'wrongFunction', 'wrongNode', 'noLink'):
            with self.subTest(case=case):
                log = recording([[13, -9], [1, 9]])
                data, params = log.data_list[0].data, log.initial_parameters
                if case == 'absent':
                    del params['UAVCAN0_M_ID']
                if case == 'zero':
                    params['UAVCAN0_M_ID'] = 0
                if case == 'duplicate':
                    params['UAVCAN1_M_ID'] = params['UAVCAN0_M_ID']
                if case == 'changed':
                    log.changed_parameters = [(START, 'UAVCAN0_M_ID', 8012)]
                if case == 'wrongReport':
                    data['esc[0].esc_mot_id'] = [8012, 8012]
                if case == 'varyingReport':
                    data['esc[0].esc_mot_id'] = [7410, 7411]
                if case == 'wrongFunction':
                    data['esc[0].actuator_function'] = [101, 107]
                if case == 'wrongNode':
                    data['esc[0].esc_address'] = [43, 99]
                if case == 'noLink':
                    del data['esc[0].esc_address']
                s, other = draw(log, 0, 1)
                self.assertNotIn('reference', s['motor'])
                self.assertTrue(s['motor']['reason'])
                self.assertIn('ESC 1 · référence indéterminée', s['label'])
                self.assertEqual([p['value'] for p in s['points']], [13, -9])
                self.assertNotEqual(s['key'], other['key'])
                if case in ('duplicate', 'varyingReport'):
                    self.assertNotIn('reference', other['motor'])

    def test_missing_values_equal_time_time_reversal_long_gap_inside_window(self):
        log = recording([[1, np.nan, 2, 4, 5, 6, 7, 8, 9, 0.5]],
                        times=[0, 230000, 480000, 730000, 730000, 710000, 960000, 5000000, 5250000, 5500000],
                        errors=[(3000000, 0, 7)])
        s, = draw(log, 0)
        self.assertEqual([p['segment'] for p in s['points']], [0, 1, 1, 2, 3, 3, 4, 4])
        self.assertEqual((s['rejectedSampleCount'], s['timeReversalCount'], s['longGapCount']), (2, 2, 1))
        self.assertIsNone(s['motorEvents'][0]['sampleSeconds'])
        self.assertFalse(s['completeWindow'])
        window, = draw(log, 0, timeFrom=5, timeTo=5.25)
        self.assertTrue(window['completeWindow'])
        self.assertEqual(window['motorEvents'], [])
        self.assertEqual(window['validSampleCount'], 2)
        self.assertEqual(draw(log, 0, timeFrom=9)[0]['points'], [])

    def test_all_eight_extrema_common_rows_event_anchor_and_zoom_from_raw(self):
        columns = [np.zeros(4000, dtype=np.int32) for _ in range(4)]
        for i, values in enumerate(columns):
            values[31+i*10] = 900+i
            values[135+i*8] = -800-i
            values[70:90] = 25
        log = recording(columns, errors=[(80123456, 2, 7)])
        result = extract_recipe(log, recipe(0, 1, 2, 3), budget=128, focusSeconds=66.5)
        self.assertLessEqual(result['displayedPointCount'], 128)
        shared = [p['timeSeconds'] for p in result['series'][0]['points']]
        for i, s in enumerate(result['series']):
            self.assertEqual(shared, [p['timeSeconds'] for p in s['points']])
            values = [p['value'] for p in s['points']]
            self.assertEqual((min(values), max(values)), (-800-i, 900+i))
            self.assertTrue({0, 66.5, 80, 999.75}.issubset(shared))
            self.assertEqual(s['omittedExtremaCount'], 0)
        self.assertEqual(result['series'][2]['motorEvents'][0]['sampleSeconds'], 80)
        close = extract_recipe(log, recipe(0, 2), budget=128, timeFrom=17.5, timeTo=22.25)
        self.assertEqual(close['displayedPointCount'], 40)
        self.assertEqual({p['value'] for s in close['series'] for p in s['points']}, {25})

    def test_small_budget_reports_loss_and_spares_are_redistributed(self):
        log = recording([[0, 900, -800, 0, 0, 0], [2]*6], counts=[2, 2, 1, 1, 1, 1])
        result = extract_recipe(log, recipe(0, 1), budget=8)
        self.assertEqual(result['displayedPointCount'], 8)
        limited = extract_recipe(log, recipe(0, 1), budget=4)
        self.assertEqual(limited['series'][0]['omittedExtremaCount'], 2)
        self.assertFalse(limited['series'][0]['completeWindow'])
        log.data_list[0].data['esc_count'] = [1, 0, 1, 0, 1, 0]
        self.assertEqual(draw(log, 0, budget=2)[0]['omittedSegmentCount'], 1)

    def test_intermittent_channel_reserves_boundaries_and_extrema_before_filling_flat_sections(self):
        log = recording([[0]*100, [100]*100], counts=([2, 2] + [1]*8)*10)
        flat, intermittent = draw(log, 0, 1, budget=30)
        self.assertEqual((len(flat['points']), len(intermittent['points'])), (10, 20))
        self.assertEqual(intermittent['omittedSegmentCount'], 0)
        log = recording([[0]*100, [1, -98, 301, 4, 0]*20], counts=[2, 2, 2, 2, 1]*20)
        flat, intermittent = draw(log, 0, 1, budget=82)
        self.assertEqual((len(flat['points']), len(intermittent['points'])), (2, 80))
        self.assertEqual((intermittent['omittedSegmentCount'], intermittent['omittedExtremaCount']), (0, 0))
        self.assertEqual([p['value'] for p in intermittent['points']], [1, -98, 301, 4]*20)

    def test_binary_only_exact_times_echo_matching_text_only_reboot_and_runs(self):
        error = '[uavcan:43:] Torqeedo: err:7 motor high current'
        log = recording([[20]*11, [0]*11], errors=[(121000, 0, 7), (144000, 0, 7), (787000, 0, 7), (790000, 1, 8)],
                        messages=[(121300, error), (1600000, error),
                                  (1600500, '[ActuatorEffectiveness] Rebooting motor 0 (address 43)'),
                                  (1700000, '[uavcan:43:] Torqeedo: zero throttle required')])
        log.data_list[0].data['esc[0].master_error_code'] = [0, 7, 7, 7, 7, 0, 7, 7, 0, 0, 0]
        s, other = draw(log, 0, 1)
        self.assertEqual([e['timeSeconds'] for e in s['motorEvents']], [.121, .144, .787, 1.6, 1.6005])
        self.assertEqual([e['kind'] for e in s['motorEvents']], ['error']*4 + ['restart'])
        self.assertEqual(s['motorEvents'][0]['messageSeconds'], .1213)
        self.assertEqual(s['motorEvents'][2]['sampleSeconds'], .75)
        self.assertEqual([r['count'] for r in s['motorFaultRuns']], [4, 2])
        self.assertEqual(s['motorFaultRuns'][0]['constantRPM'], 20)
        self.assertEqual(other['motorEvents'][0]['sourceInstance'], 6)
        self.assertNotIn('text', other['motorEvents'][0])
        self.assertEqual(draw(log, 0, timeFrom=.4, timeTo=1)[0]['motorEvents'][0]['timeSeconds'], .787)

    def test_array_request_validation(self):
        for request in [dict(recipe=[]), dict(recipe=recipe(0, 0)), dict(recipe=recipe(0, 1, 2, 3, 4)),
                        dict(recipe=recipe(0), field='x'), dict(recipe=recipe(1), instance=True),
                        dict(recipe=recipe(0), seriesVersion=2), dict(recipe='ekf', focusSeconds=3),
                        dict(recipe=recipe(0), focusSeconds=2.4, timeFrom=3),
                        dict(recipe='invalid'), dict(recipe=recipe(1), timeTo=float('inf')),
                        dict(recipe=recipe(2), budget=2049), dict(recipe=[['esc_status', 3]]),
                        dict(recipe=recipe(1), instance=-1), dict(recipe=recipe(1), timeFrom=2, timeTo=1)]:
            with self.subTest(request=request), self.assertRaises(ValueError):
                requested_fields(request)
        with self.assertRaises(ValueError):
            draw(recording([[0], [1]]), 0, 1, budget=3)

    def test_echo_bursts_preserve_repeated_binary_occurrences_and_exact_50_ms_boundary(self):
        text = '[uavcan:43:] Torqeedo: err:7'
        log = recording([[0]*8], errors=[(100000, 0, 7), (140000, 0, 7), (880000, 0, 7)],
                        messages=[(130000, text), (180000, text), (930000, text), (1200000, text)])
        log.logged_messages_tagged = {33: [NS(tag=33, timestamp=START+1200000, message=text)]}
        events = draw(log, 0)[0]['motorEvents']
        self.assertEqual([e['timeSeconds'] for e in events], [.1, .14, .88, 1.2])
        self.assertEqual([e.get('messageSeconds') for e in events], [.13, .18, .93, None])
        self.assertEqual(events[-1]['source'], 'ULog:logging')

    def test_reversal_never_selects_one_of_two_possible_nearest_rows(self):
        log = recording([[1, 2, 3, 4]], times=[0, 250000, 120000, 370000], errors=[(150000, 0, 7)])
        curve, = draw(log, 0)
        self.assertEqual([p['segment'] for p in curve['points']], [0, 0, 1, 1])
        self.assertIsNone(curve['motorEvents'][0]['sampleSeconds'])

    def test_binary_ulog_upgrade_one_parse_per_selection_digest_and_conflicting_header(self):
        def parameter(value):
            name = b'int32_t UAVCAN0_M_ID'
            return record('P', bytes([len(name)]) + name + struct.pack('<i', value))

        def ulog(changed):
            data = MAGIC + bytes([1]) + struct.pack('<Q', START)
            data += record('F', b'esc_report:uint8_t esc_address;uint8_t actuator_function;uint16_t esc_mot_id;int32_t esc_rpm;')
            data += record('F', b'esc_status:uint64_t timestamp;uint8_t esc_count;esc_report[2] esc;')
            data += parameter(7610 if changed else 7410) + parameter(7410)
            data += record('A', struct.pack('<BH', 2, 1) + b'esc_status')
            for j in range(6):
                data += record('D', struct.pack('<HQBBBHiBBHi', 1, START + 250000*j, 2,
                                               43, 101, 7410, 5-j, 44, 102, 0, -j))
            return data

        request = dict(seriesVersion=1, recipe=recipe(0, 1), instance=2, budget=2048)
        with tempfile.TemporaryDirectory() as directory:
            db, folder = Path(directory)/'library.sqlite', Path(directory)/'input'
            folder.mkdir()
            path = folder/'sample.ulg'
            for changed in (False, True):
                raw = ulog(changed)
                path.write_bytes(raw)
                key = hashlib.sha256(raw).hexdigest()
                analyzer.scan(folder, db)
                detail = analyzer.detail(key, db)
                # Simulate a v1 detail with generic integer RPM fields and no mapping.
                for item in detail['telemetryCatalogue']:
                    item.pop('motor', None)
                with sqlite3.connect(db) as connection:
                    summary = connection.execute('SELECT summary FROM logs WHERE id=?', (key,)).fetchone()[0]
                    connection.execute('UPDATE flight_details SET summary=? WHERE log_id=?', (json.dumps(detail), key))
                connection.close()
                refreshed = analyzer.detail(key, db)
                fields = {f['field']: f for f in refreshed['telemetryCatalogue']}
                with patch.object(analyzer.ULog, '__init__', autospec=True, side_effect=analyzer.ULog.__init__) as parse:
                    response = analyzer.telemetry_series(key, db, request)
                    self.assertEqual(parse.call_count, 1)
                self.assertEqual(response['logID'], key)
                self.assertEqual(response['displayedPointCount'], 12)
                reduced = dict(request, budget=6, includeMotorCursor=True)
                with patch.object(analyzer.ULog, '__init__', autospec=True, side_effect=analyzer.ULog.__init__) as parse:
                    indexed = analyzer.telemetry_series(key, db, reduced)
                    self.assertEqual(parse.call_count, 1)
                self.assertLessEqual(indexed['displayedPointCount'], 6)
                self.assertEqual(len(b64decode(indexed['motorCursor']['clock'])), 6 * 8)
                first, second = response['series']
                self.assertEqual(first['motor'], fields[field(0)]['motor'])
                if changed:
                    self.assertEqual(first['motor']['reason'], 'changed')
                    self.assertNotIn('reference', first['motor'])
                else:
                    self.assertEqual(first['motor']['reference'], 'J10')
                self.assertEqual(second['motor']['reason'], 'missingID')
                self.assertEqual([p['value'] for p in second['points']], list(range(0, -6, -1)))
                with sqlite3.connect(db) as connection:
                    self.assertEqual(summary, connection.execute('SELECT summary FROM logs WHERE id=?', (key,)).fetchone()[0])
                connection.close()
                path.write_bytes(ulog(not changed))
                with self.assertRaisesRegex(ValueError, 'absente ou modifiée'):
                    analyzer.telemetry_series(key, db, reduced)
                with self.assertRaisesRegex(ValueError, 'absente ou modifiée'):
                    analyzer.telemetry_series(key, db, request)
                path.unlink()
                with self.assertRaisesRegex(ValueError, 'absente ou modifiée'):
                    analyzer.telemetry_series(key, db, request)
