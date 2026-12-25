"""Per-recording Aqua motor evidence. Never use a drone alias or a CAN address range."""
from collections import defaultdict
import re

import numpy as np


SLOTS = range(4)
NODE = re.compile(r'\[uavcan:([0-9]{1,3}):\]\s+Torqeedo:\s+(.+)', re.I)
RESTART = re.compile(r'\[ActuatorEffectiveness\]\s+Rebooting motor ([0-9]{1,3}) \(address ([0-9]{1,3})\)', re.I)
GENERIC = '[health_and_arming_checks] Preflight Fail: Motor failure detected'
MOTOR_PARAMETER = re.compile(rb'\w+ (UAVCAN(?:[0-3]_M_ID|_EC_FUNC[1-4]))')
RPM_FIELD = re.compile(r'esc\[(0|[1-9][0-9]{0,2})\]\.esc_rpm')


def rpm_index(topic, field):
    match = RPM_FIELD.fullmatch(field) if topic == 'esc_status' and isinstance(field, str) else None
    return int(match[1]) if match and int(match[1]) < 256 else None


def observe_parameter(history, payload):
    """pyulog keeps only the last definition of a repeated initial parameter.

    Compare the wire values during the existing framing pass. Retain at most
    one small record per key and a sentinel when definitions disagree.
    """
    if not payload:
        return
    key = MOTOR_PARAMETER.fullmatch(payload[1:1 + payload[0]])
    if key:
        name = key[1].decode('ascii')
        if history.setdefault(name, payload) != payload:
            history[name] = None


def message_evidence(text):
    """Only explicit firmware records, not numbers in arbitrary text or nearby timestamps."""
    if not isinstance(text, str):
        return None
    text = text.strip()
    if not text.startswith('[') or '\r' in text or '\n' in text:
        return None
    if match := NODE.fullmatch(text):
        node, body = match.groups()
        if error := re.fullmatch(r'err:([0-9]{1,3})(?:\s+.*)?', body, re.I):
            return dict(node=int(node), kind='error', code=int(error[1]))
        return dict(node=int(node), kind='throttle' if body.lower() == 'zero throttle required' else 'notice')
    if match := RESTART.fullmatch(text):
        return dict(index=int(match[1]), node=int(match[2]), kind='restart')
    if text == GENERIC:
        return dict(kind='failure')
    return None


def needs_enrichment(log, *, detailed=False):
    """Only invalidate old caches for which replaying this ULog adds motor evidence."""
    if detailed and 'esc_status' in log.get('topics', []) and any(
            rpm_index(field.get('topic'), field.get('field')) is not None and 'motor' not in field
            for field in log.get('telemetryCatalogue', []) if isinstance(field, dict)):
        return True
    if detailed and 'motorDiagnostics' not in log and (
            'torqeedo_error' in log.get('topics', []) or
            any(f'UAVCAN{i}_M_ID' in (log.get('parameters') or {}) for i in SLOTS)):
        return True
    return any(isinstance(m, dict) and 'motor' not in m and message_evidence(m.get('text'))
               for m in log.get('messages', []))


def mark_unavailable(message):
    """An older projection or offline revision may have no verified motor data."""
    if isinstance(message, dict) and 'motor' not in message and (record := message_evidence(message.get('text'))):
        message['motor'] = dict(record, reason='noLink' if record['kind'] == 'failure' else 'unavailable')


def _integer(value):
    return isinstance(value, (int, np.integer)) and not isinstance(value, bool)


def _reference(value):
    # AquaHub's decimal convention: ASCII capital followed by two serial digits.
    if not _integer(value):
        return None
    letter, number = divmod(int(value), 100)
    if 65 <= letter <= 90 and number:
        return f'{chr(letter)}{number:02d}'
    return None


def matches_record(motor, text):
    """Ignore malformed or mismatched optional cache data during projection."""
    record = message_evidence(text)
    if not record or not isinstance(motor, dict) or not record.items() <= motor.items():
        return False
    for key, value in motor.items():
        if key in ('node', 'index', 'function', 'parameterValue', 'code'):
            if type(value) is not int or not -(2**31) <= value < 2**31:
                return False
        elif key not in ('kind', 'reference', 'reason') or not isinstance(value, str):
            return False
    if 'reason' in motor:
        return 'reference' not in motor
    return (motor.get('index') in SLOTS and 1 <= motor.get('node', 0) <= 127 and 'node' in record
            and 'reference' in motor and motor['reference'] == _reference(motor.get('parameterValue')))


def _column(data, key):
    column = np.asarray(data.get(key, []))
    if column.ndim != 1 or column.dtype.kind not in 'ui':
        return None
    if key != 'timestamp' and column.size and (column.min() < 0 or column.max() > 65535):
        return None
    return column


def populated(data, index, count):
    """Per-row presence. A reported zero RPM is a measurement, padding is not."""
    if 'esc_count' in data:
        counts = _column(data, 'esc_count')
        if counts is None or counts.size != count:
            return np.zeros(count, dtype=bool)
        return counts > index
    # Older layouts can lack esc_count. Prefer explicit per-slot evidence to
    # a guessed array length. A permanently empty slot is not a motor at rest.
    mask = np.zeros(count, dtype=bool)
    for suffix in ('timestamp', 'esc_address', 'actuator_function', 'esc_mot_id'):
        key = f'esc[{index}].{suffix}'
        if key in data:
            values = np.asarray(data[key])
            if values.shape == (count,) and values.dtype.kind in 'ui':
                mask |= values > 0
    if not mask.any():
        values = np.asarray(data.get(f'esc[{index}].esc_rpm', []))
        if values.shape == (count,) and values.dtype.kind in 'iuf' and np.any(np.isfinite(values) & (values != 0)):
            mask[:] = True
    return mask


class _Evidence:
    """Require the index ↔ node relationship to be unique in both directions."""
    def __init__(self, ulog, parameter_history):
        self.nodes = defaultdict(set)
        self.indices = defaultdict(set)
        self.functions = defaultdict(set)
        self.reports = defaultdict(set)
        self.channels = defaultdict(set)
        self.ids = {}
        self.issues = {}
        params = getattr(ulog, 'initial_parameters', {})
        owners = defaultdict(set)
        for i in SLOTS:
            value = params.get(f'UAVCAN{i}_M_ID')
            if _integer(value):
                self.ids[i] = int(value)
            if _reference(value):
                owners[int(value)].add(i)
            else:
                self.issues[i] = 'missingID' if value is None or value == 0 else 'invalidID'
            function = params.get(f'UAVCAN_EC_FUNC{i+1}')
            if _integer(function) and function > 0:
                self.functions[i].add(int(function))
            if any(name in parameter_history and parameter_history[name] is None
                   for name in (f'UAVCAN{i}_M_ID', f'UAVCAN_EC_FUNC{i+1}')):
                self.issues[i] = 'changed'
        # A parameter change has no reliable own timestamp in ULog. Do not assign
        # one of two IDs to either side of a guessed flight-time boundary.
        for _, name, value in getattr(ulog, 'changed_parameters', []):
            for i in SLOTS:
                if name not in (f'UAVCAN{i}_M_ID', f'UAVCAN_EC_FUNC{i+1}'):
                    continue
                if not _integer(value) or value != params.get(name):
                    self.issues[i] = 'changed'
                if name.endswith('_M_ID') and _reference(value):
                    owners[int(value)].add(i)
                if name.startswith('UAVCAN_EC_FUNC') and _integer(value) and value > 0:
                    self.functions[i].add(int(value))
        for slots in owners.values():
            if len(slots) > 1:
                for i in slots:
                    self.issues[i] = 'duplicateID'

    def link(self, i, node):
        self.nodes[i].add(node)
        self.indices[node].add(i)

    def esc(self, data, instance=0):
        # Only populated reports count. Never average a varying address or pick
        # the first instance. Also detect a node reused by an out-of-range ESC.
        for key in data:
            match = re.fullmatch(r'esc\[([0-9]{1,3})\]\.(esc_address|actuator_function|esc_mot_id|esc_rpm)', key)
            if not match:
                continue
            i = int(match[1])
            column = np.asarray(data[key])
            if column.ndim != 1:
                self.issues[i] = 'conflict'
                continue
            if 'timestamp' in data and column.size != len(data['timestamp']):
                self.issues[i] = 'conflict'
                continue
            valid = populated(data, i, column.size)
            if not valid.any():
                continue
            if match[2] == 'esc_rpm':
                self.channels[i].add(instance)
                continue
            active = column[valid]
            if active.dtype.kind not in 'ui' or active.min() < 0 or active.max() > 65535:
                self.issues[i] = 'conflict'
                continue
            values = {int(v) for v in np.unique(active) if v}
            if match[2] == 'esc_address':
                for node in values:
                    self.link(i, node)
            elif match[2] == 'actuator_function':
                self.functions[i].update(values)
            else:
                self.reports[i].update(values)

    def channel(self, index):
        """The slot must belong to one ESC stream, even with the same CAN address."""
        motor = self.resolve(index=index)
        if len(self.channels[index]) > 1:
            motor.pop('reference', None)
            motor['reason'] = 'multipleInstances'
        elif 'node' not in motor and 'reason' not in motor:
            motor.pop('reference', None)
            motor['reason'] = 'noLink'
        return motor

    def resolve(self, *, index=None, node=None, **detail):
        if node is not None:
            detail['node'] = node
        if index is None and node is not None and len(self.indices[node]) == 1:
            index = next(iter(self.indices[node]))
        if index is None:
            return dict(detail, reason='conflict' if self.indices.get(node) else 'noLink')
        detail['index'] = index
        if index not in SLOTS:
            return dict(detail, reason='noLink')
        if node is None and len(self.nodes[index]) == 1:
            node = detail['node'] = next(iter(self.nodes[index]))
        if (len(self.nodes[index]) > 1 or (node is not None and
                (not 1 <= node <= 127 or self.indices[node] != {index} or self.nodes[index] != {node}))):
            return dict(detail, reason='conflict')
        functions = self.functions[index]
        if len(functions) > 1 or any(functions & self.functions[j] for j in SLOTS if j != index):
            return dict(detail, reason='conflict')
        if functions:
            detail['function'] = next(iter(functions))
        if index in self.ids:
            detail['parameterValue'] = self.ids[index]
        if index in self.issues:
            return dict(detail, reason=self.issues[index])
        # A reported ID is a consistency check, never a substitute for the
        # recording's parameter. Zero means that this optional field is unset.
        if self.reports[index] - {self.ids[index]} or any(
                self.ids[index] in values for i, values in self.reports.items() if i != index):
            return dict(detail, reason='reportedID')
        if len(self.channels[index]) > 1:
            return dict(detail, reason='multipleInstances')
        return dict(detail, reference=_reference(self.ids[index]))


def enrich_motors(log, ulog, *, detailed, parameter_history=None, occurrences=None):
    """Keep the source messages and their classification/counts intact.

    The binary records describe observations, not additional text alerts.
    Aggregate them separately so a recorded error with no text is still visible.
    """
    records = [(m, evidence) for m in log['messages'] if (evidence := message_evidence(m.get('text')))]
    params = getattr(ulog, 'initial_parameters', {})
    if not records and not (detailed and ('torqeedo_error' in log.get('topics', []) or
                                          'esc_status' in log.get('topics', []) or
                                          any(f'UAVCAN{i}_M_ID' in params for i in SLOTS))):
        return
    links = _Evidence(ulog, parameter_history or {})
    faults = {}
    for dataset in ulog.data_list:
        if dataset.name == 'esc_status':
            links.esc(dataset.data, getattr(dataset, 'multi_id', 0))
        elif dataset.name == 'torqeedo_error':
            indices, nodes, codes, stamps = (_column(dataset.data, k)
                                             for k in ('motor_id', 'uavcan_node_id', 'err_code', 'timestamp'))
            if indices is None or nodes is None or indices.size != nodes.size:
                log['coverage'].append('Champs torqeedo_error incomplets ou incompatibles.')
                continue
            # A recorded index/address pair still constrains attribution even
            # if that firmware did not record the code or time of the fault.
            complete = codes is not None and stamps is not None and codes.size == stamps.size == indices.size
            if not complete:
                log['coverage'].append('Code ou horodatage torqeedo_error indisponible.')
            for position, (i, node) in enumerate(zip(indices, nodes)):
                i, node = int(i), int(node)
                links.link(i, node)
                if detailed and complete and codes[position]:
                    code = int(codes[position])
                    seconds = (int(stamps[position]) - int(ulog.start_timestamp)) / 1e6
                    if occurrences is not None and seconds >= 0:
                        occurrences.append(dict(index=i, node=node, code=code, timeSeconds=seconds,
                                                kind='error', source='torqeedo_error',
                                                sourceInstance=int(getattr(dataset, 'multi_id', 0))))
                    group = faults.setdefault((i, node, code), dict(count=0, firstSeconds=seconds, lastSeconds=seconds))
                    group['count'] += 1
                    group['firstSeconds'] = min(seconds, group['firstSeconds'])
                    group['lastSeconds'] = max(seconds, group['lastSeconds'])
    for _, record in records:
        if record['kind'] == 'restart':
            links.link(record['index'], record['node'])
    for message, record in records:
        message['motor'] = links.resolve(**record)
    if detailed:
        log['motorDiagnostics'] = {
            'motors': [links.channel(i) if i in links.channels else links.resolve(index=i)
                       for i in SLOTS if f'UAVCAN{i}_M_ID' in params or i in links.nodes],
            'faults': [dict(motor=links.resolve(index=i, node=node), code=code, **times)
                       for (i, node, code), times in faults.items()]}
    return links
