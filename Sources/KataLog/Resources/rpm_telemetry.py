"""Signed ESC measurements on one esc_status clock. No resampling or commands."""
from base64 import b64encode
from bisect import bisect_left
from collections import defaultdict, deque

import numpy as np

from motor_references import enrich_motors, populated, rpm_index

ESC_REPORT = 'https://github.com/PX4/PX4-Autopilot/blob/v1.16.0/msg/EscReport.msg'
# Match a text echo to at most one binary record of the same motor and code.
ECHO_MICROSECONDS = 50_000
# In-memory lookup only. Leave space for the plotted series, events and base64
# expansion within the engine's 16 MiB response limit.
CURSOR_BYTE_LIMIT = 8 * 1024 * 1024


def _evidence(ulog, history):
    messages = list(getattr(ulog, 'logged_messages', []))
    for tagged in getattr(ulog, 'logged_messages_tagged', {}).values():
        messages.extend(tagged)
    log = dict(topics=['esc_status'], coverage=[], messages=[
        dict(text=str(item.message), timeSeconds=(int(item.timestamp) - int(ulog.start_timestamp)) / 1e6,
             source='ULog:logging_tagged' if hasattr(item, 'tag') else 'ULog:logging')
        for item in messages])
    events = []
    links = enrich_motors(log, ulog, detailed=True, parameter_history=history, occurrences=events)
    binary = defaultdict(deque)
    for item in sorted(events, key=lambda e: e['timeSeconds']):
        binary[item['index'], item['node'], item['code']].append((round(item['timeSeconds'] * 1e6), item))
    seen = set()
    for message in sorted(log['messages'], key=lambda m: m['timeSeconds']):
        record = message.get('motor', {})
        index, node, kind = record.get('index'), record.get('node'), record.get('kind')
        stamp = message['timeSeconds']
        if index is None or node is None or kind not in ('error', 'restart') or stamp < 0:
            continue
        code = record.get('code')
        tick = round(stamp * 1e6)
        identity = (index, node, kind, code, tick, message['text'])
        if identity in seen:
            continue  # Same text present in logging and logging_tagged.
        seen.add(identity)
        if kind == 'error':
            candidates = binary[index, node, code]
            # Pair in chronological order. Taking the nearest binary event
            # greedily can leave a second echo unmatched in a short burst.
            while candidates and candidates[0][0] < tick - ECHO_MICROSECONDS:
                candidates.popleft()
            if candidates and candidates[0][0] <= tick + ECHO_MICROSECONDS:
                _, match = candidates.popleft()
                match.update(messageSeconds=stamp, messageSource=message['source'], text=message['text'])
                continue
        events.append(dict(index=index, node=node, code=code, timeSeconds=stamp,
                           source=message['source'], text=message['text'], kind=kind))
    return links, sorted(events, key=lambda e: e['timeSeconds']), log['coverage']


def _ranges(valid, cuts):
    """Half-open source ranges. A break in one ESC never joins two runs."""
    if not valid.any():
        return []
    starts = np.flatnonzero(valid & (cuts | ~np.r_[False, valid[:-1]]))
    ends = np.flatnonzero(valid & (np.r_[cuts[1:], True] | ~np.r_[valid[1:], False])) + 1
    return list(zip(starts.tolist(), ends.tolist()))


def _fault_runs(data, index, times, ranges, values):
    """Only adjacent nonzero master_error_code samples document a run."""
    codes = np.asarray(data.get(f'esc[{index}].master_error_code', []))
    if codes.shape != times.shape or codes.dtype.kind not in 'iu':
        return []
    result = []
    for start, end in ranges:
        if not np.any(codes[start:end]):
            continue
        changes = np.flatnonzero(codes[start+1:end] != codes[start:end-1]) + start + 1
        edges = [start, *changes.tolist(), end]
        for a, b in zip(edges, edges[1:]):
            if codes[a] <= 0:
                continue
            run = dict(code=int(codes[a]), firstSeconds=float(times[a]), lastSeconds=float(times[b-1]),
                       count=b-a, source=f'esc[{index}].master_error_code')
            if np.all(values[a:b] == values[a]):
                run['constantRPM'] = int(values[a])
            result.append(run)
    return result


def _nearest(times, ranges, stamp, tolerance, monotonic):
    # Search each monotonic segment separately, including after a clock reset.
    # Reject an ambiguous overlapping time instead of choosing a different run.
    if monotonic:
        first = bisect_left(ranges, stamp, key=lambda span: times[span[1]-1])
        ranges = ranges[first:first+1]
    found = None
    for start, end in ranges:
        if not times[start] <= stamp <= times[end-1]:
            continue
        pos = start + int(np.searchsorted(times[start:end], stamp))
        nearest = min((pos, max(pos-1, start)), key=lambda i: (abs(times[i]-stamp), i))
        if abs(times[nearest]-stamp) <= tolerance:
            if found is not None:
                return None
            found = nearest
    return found


def _peaks(values, a, b):
    for column in values:
        yield a + int(np.argmin(column[a:b]))
        yield a + int(np.argmax(column[a:b]))


def _select(ranges, values, budget, anchors):
    """Share each retained row across ESCs with the same validity mask.

    Reserve boundaries, global extrema, then extrema by segment. Use the
    remaining capacity for min/max buckets proportional to segment length.
    Always return original row indices, never a synthetic bucket average.
    """
    count = sum(b-a for a, b in ranges)
    if count <= budget:
        return [i for a, b in ranges for i in range(a, b)]
    chosen = set()
    for a, b in ranges:
        if len(chosen) + min(b-a, 2) <= budget:
            chosen.update((a, b-1))
    if len(chosen) == budget:
        return sorted(chosen)

    # If even the ends of all runs don't fit, never draw partial omitted runs.
    kept = [(a, b) for a, b in ranges if a in chosen]
    peaks = {i for a, b in kept for i in _peaks(values, a, b)}
    for column in values:
        if peaks:
            for fn in (min, max):
                if len(chosen) < budget:
                    chosen.add(fn(sorted(peaks), key=column.__getitem__))
    for i in [*sorted(peaks), *sorted(anchors)]:
        if len(chosen) == budget:
            return sorted(chosen)
        if any(a <= i < b for a, b in kept):
            chosen.add(i)
    slots = (budget - len(chosen)) // (2 * len(values))
    for a, b in kept:
        buckets = min(b-a, slots * (b-a) // count)
        if buckets:
            edges = np.linspace(a, b, buckets + 1, dtype=int).tolist()
            for left, right in zip(edges, edges[1:]):
                chosen.update(_peaks(values, left, right))
    # Flat regions and coincident peaks free slots. Fill with real samples
    # spaced through the window so the shared cursor remains useful there.
    remaining = budget - len(chosen)
    if remaining and kept:
        # Avoid allocating a second array the size of the entire recording.
        edges = np.cumsum([b-a for a, b in kept])
        picks = np.linspace(0, edges[-1]-1, min(budget, edges[-1]), dtype=int)
        for pick in picks:
            run = int(np.searchsorted(edges, pick, side='right'))
            chosen.add(kept[run][0] + int(pick) - (int(edges[run-1]) if run else 0))
            if len(chosen) == budget:
                break
    return sorted(chosen)


def _capacities(groups, budget):
    """Reserve segment boundaries, then peaks and event/cursor samples across
    different validity masks. A continuous trace must not consume drawing
    slots needed to show shorter runs on an intermittent ESC."""
    groups = list(groups)
    if len(groups) == 1:
        group = groups[0]
        yield group, min(group[0][0]['validSampleCount'], budget // len(group))
        return
    priorities = []
    for group in groups:
        item, _, ranges, _, _ = group[0]
        count = item['validSampleCount']
        ends = sum(min(2, b-a) for a, b in ranges)
        peaks = anchors = ends
        if ends * len(group) <= budget:
            required = {i for a, b in ranges for i in (a, b-1)}
            columns = [entry[1] for entry in group]
            required.update(i for a, b in ranges for i in _peaks(columns, a, b))
            peaks = len(required)
            for entry in group:
                required.update(entry[4])
            anchors = len(required)
        priorities.append((ends, peaks, anchors, count))
    # At most 2048 rows across four groups, each row costs one point per ESC.
    sizes = [0] * len(groups)
    for targets in zip(*priorities):
        while budget:
            candidates = [(sizes[i], i) for i, group in enumerate(groups)
                          if sizes[i] < targets[i] and len(group) <= budget]
            if not candidates:
                break
            _, index = min(candidates)
            sizes[index] += 1
            budget -= len(groups[index])
    yield from zip(groups, sizes)


def _cursor_index(times, groups, window):
    """One clock, signed RPM and segment columns, all little endian.

    Omit empty ticks. Segment -1 denotes an absent channel and its payload
    is cleared. Never expose padding as a recorded zero. The index never
    enters the plotted series, library, preferences or exported report.
    """
    width = 8 + 8 * sum(len(group) for group in groups)
    if int(window.sum()) * width > CURSOR_BYTE_LIMIT:
        return {}
    used = np.zeros(times.size, dtype=bool)
    for group in groups:
        for a, b in group[0][2]:
            used[a:b] = True
    rows = np.flatnonzero(used)
    clock = times[rows]
    if not len(rows) or not np.all(np.diff(clock) > 0):
        return {}  # A repeated or reversed clock would make a lookup ambiguous.
    columns = {}
    for group in groups:
        segments = np.full(len(rows), -1, dtype='<i4')
        for segment, (a, b) in enumerate(group[0][2]):
            first = int(np.searchsorted(rows, a))
            segments[first:first + b-a] = segment
        encoded = b64encode(segments).decode('ascii')
        for item, values, _, _, _ in group:
            rpm = np.where(segments >= 0, values[rows], 0).astype('<i4')
            columns[item['key']] = dict(rpm=b64encode(rpm).decode('ascii'), segments=encoded)
    return dict(clock=b64encode(clock.astype('<f8', copy=False)).decode('ascii'), columns=columns)


def extract_rpm(ulog, fields, instance, start, lower, upper, budget, history, focus, gap_limit=10.0, *, cursor=None):
    datasets = [d for d in ulog.data_list if d.name == 'esc_status' and d.multi_id == instance]
    if not datasets:
        return []
    if len(datasets) != 1:
        raise ValueError('Plusieurs flux ESC portent le même numéro d’instance.')
    data = datasets[0].data
    stamps = np.asarray(data.get('timestamp', []))
    if stamps.ndim != 1 or stamps.dtype.kind not in 'iuf' or not stamps.size:
        return []
    # Subtract the origin in microseconds, before converting the difference to seconds.
    origin = int(ulog.start_timestamp) if start is None else round(start * 1e6)
    if stamps.dtype.kind in 'iu' and 0 <= origin <= np.iinfo(np.int64).max and int(stamps.max()) <= np.iinfo(np.int64).max:
        times = (stamps.astype(np.int64) - origin) / 1e6
    else:
        times = (stamps.astype(float) - origin) / 1e6
    clock = np.isfinite(times) & (stamps >= 0)
    window = clock.copy()
    if lower is not None:
        window &= times >= lower
    if upper is not None:
        window &= times <= upper
    delta = np.diff(times, prepend=times[0])
    steps = delta[np.isfinite(delta) & (delta > 0)]
    period = float(np.median(steps)) if steps.size else .25
    gap = min(gap_limit, 1.75 * period)
    tolerance = min(2., .75 * period)
    adjacent = window & np.r_[False, window[:-1]]
    reversals, gaps = int(np.sum(adjacent & (delta <= 0))), int(np.sum(adjacent & (delta > gap)))
    cuts = (delta <= 0) | (delta > gap)
    monotonic = bool(np.all(delta[1:] > 0))
    links, events, warnings = _evidence(ulog, history)
    groups, result = {}, []
    for field in fields:
        index = rpm_index('esc_status', field)
        values = np.asarray(data.get(field, []))
        if values.shape != times.shape or values.dtype.kind not in 'iuf':
            continue
        present = populated(data, index, len(values))
        if not present.any():
            continue
        # esc_rpm is signed int32. Reject invalid floats and precision loss
        # instead of truncating or wrapping a value into the display range.
        finite = np.isfinite(values)
        numeric = finite & (values >= -2**31) & (values < 2**31) & (values == np.trunc(values))
        valid = window & present & numeric
        ranges = _ranges(valid, cuts)
        motor = links.channel(index)
        markers, anchors = [], set()
        if focus is not None:
            row = _nearest(times, ranges, focus, tolerance, monotonic)
            if row is not None:
                anchors.add(row)
        # An unresolved reference may still have a unique index/node pair.
        # Never project an event onto two instances or a conflicting address.
        node = motor.get('node')
        unambiguous = (len(links.channels[index]) == 1 and node is not None and 1 <= node <= 127
                       and links.nodes[index] == {node} and links.indices[node] == {index})
        unmapped = 0
        for event in events:
            stamp = event['timeSeconds']
            if (event['index'] != index or (lower is not None and stamp < lower)
                    or (upper is not None and stamp > upper)):
                continue
            if not unambiguous or event['node'] != node:
                unmapped += 1
                continue
            nearest = _nearest(times, ranges, stamp, tolerance, monotonic)
            if nearest is not None:
                anchors.add(nearest)
            markers.append((event, nearest))
        key = f'esc_status[{instance}].{field}'
        label = motor.get('reference') or f'ESC {index + 1} · référence indéterminée'
        item = dict(key=key, topic='esc_status', instance=instance, field=field, source=key,
                    label=f'Régime · {label}', motor=motor, type=str(values.dtype),
                    unit='tr/min', rawUnit='RPM', unitSource=ESC_REPORT, unitStatus='reference', scale=1,
                    sourceConversion='esc_rpm × 1 · tr/min signés · horloge esc_status.timestamp',
                    interpolation='linear', strategy='bucket-minmax', gapSeconds=gap,
                    sampleToleranceSeconds=tolerance, windowFrom=lower, windowTo=upper,
                    originalSampleCount=len(values), windowSampleCount=int(window.sum()),
                    validSampleCount=int(valid.sum()), rejectedSampleCount=int((window & ~valid).sum() + (~clock).sum()),
                    outsideWindowSampleCount=int((clock & ~window).sum()), invalidTimestampCount=int((~clock).sum()),
                    inactiveSampleCount=int((window & ~present).sum()), nonfiniteValueCount=int((window & ~finite).sum()),
                    precisionRejectedCount=int((window & finite & ~numeric).sum()), sentinelRejectedCount=0,
                    segmentCount=len(ranges), longGapCount=gaps, timeReversalCount=reversals, omittedTransitionCount=0,
                    motorFaultRuns=_fault_runs(data, index, times, ranges, values),
                    motorWarnings=warnings + ([f'{unmapped} signalement(s) sans liaison ESC univoque.'] if unmapped else []))
        result.append(item)
        mask = np.packbits(valid).tobytes()
        groups.setdefault(mask, []).append((item, values, ranges, markers, anchors))
    if not result:
        return []
    if budget < 2 * len(result):
        raise ValueError('Budget insuffisant pour les limites de chaque voie ESC.')
    for group, capacity in _capacities(groups.values(), budget):
        ranges = group[0][2]
        rows = _select(ranges, [entry[1] for entry in group], capacity, set.union(*(entry[4] for entry in group)))
        kept = set(rows)
        for item, values, _, markers, _ in group:
            points, omitted, extrema, omitted_samples = [], 0, 0, 0
            for segment, (a, b) in enumerate(ranges):
                if a not in kept:
                    omitted += 1
                    omitted_samples += b-a
                    continue
                selected = rows[bisect_left(rows, a):bisect_left(rows, b)]
                required = {int(values[a:b].min()), int(values[a:b].max())}
                extrema += len(required - {int(values[i]) for i in selected})
                points.extend(dict(timeSeconds=float(times[i]), value=int(values[i]), segment=segment)
                              for i in selected)
            item.update(points=points, pointBudget=capacity, displayedPointCount=len(points),
                        displayedSegmentCount=len(ranges)-omitted, omittedSegmentCount=omitted,
                        omittedSegmentSampleCount=omitted_samples, omittedExtremaCount=extrema,
                        motorEvents=[dict(event, sampleSeconds=float(times[i]) if i in kept else None,
                                          sampleOmitted=i is not None and i not in kept) for event, i in markers])
            complete = not (omitted or extrema or gaps or reversals or item['rejectedSampleCount'])
            detail = {k: v for k, v in item.items() if k.endswith('Count') and k != 'originalSampleCount'}
            item.update(completeWindow=complete,
                        coverage=dict(status='absent' if not points else ('available' if complete else 'partial'),
                                      detail=detail))
    if cursor is not None and any(s['displayedPointCount'] < s['validSampleCount'] for s in result):
        cursor.update(_cursor_index(times, groups.values(), window))
    return result
