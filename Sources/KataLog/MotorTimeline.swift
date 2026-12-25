import Foundation
import KataLogCore

struct MotorTarget {
    let logID: String
    let channel: RPMChannel
    let time: Double?
}

struct RPMChannel: Identifiable, Sendable {
    let index: Int
    let instance: Int
    let motor: MotorReference?
    var id: String { "esc_status[\(instance)].esc[\(index)].esc_rpm" }
    var name: String { reference ?? "ESC \(index + 1)" }
    var reference: String? { motor?.reason == nil ? motor?.reference : nil }
    var label: String { reference ?? "\(name) · référence indéterminée" }
    var details: String { [id, motor?.details].compactMap { $0 }.joined(separator: " · ") }

    // Older catalogues marked the entire fixed ESC array extractable, even its
    // unused padding. A refreshed catalogue describes every populated slot,
    // including those with an indeterminate reference.
    static func unverified(_ field: TelemetryField) -> Bool {
        guard field.extractable, field.sampleCount > 0,
              let index = StudyRecipe.rpmIndex(topic: field.topic, field: field.field) else { return false }
        return field.motor?.index != index
    }

    static func channels(in fields: [TelemetryField]) -> [Self] {
        var channels: [Self] = []
        var seen = Set<String>()
        for field in fields where field.extractable && field.sampleCount > 0 {
            guard let index = StudyRecipe.rpmIndex(topic: field.topic, field: field.field),
                  field.motor?.index == index else { continue }
            let channel = Self(index: index, instance: field.instance, motor: field.motor)
            if seen.insert(channel.id).inserted { channels.append(channel) }
        }
        return channels.sorted { ($0.instance, $0.index) < ($1.instance, $1.index) }
    }

    static func matching(_ motor: MotorReference, in channels: [Self]) -> Self? {
        guard let index = motor.index else { return nil }
        let matches = channels.filter { $0.index == index && (motor.node == nil || $0.motor?.node == motor.node) }
        return matches.count == 1 ? matches.first : nil
    }
}

/// A selection is always a set of ESC indices for exactly one instance.
/// Opening a specific motor overrides the saved selection for this log.
struct MotorSelection: Equatable {
    var instance: Int
    var indices: Set<Int>

    init(channels: [RPMChannel], saved: TelemetryRequest?, target: RPMChannel? = nil) {
        let instance = target?.instance ?? saved.flatMap { request in
            channels.contains { $0.instance == request.instance } ? request.instance : nil
        } ?? channels.first?.instance ?? 0
        self.instance = instance
        let available = channels.filter { $0.instance == instance }.map(\.index)
        let restored = saved?.instance == instance ? Set(saved?.motorIndices ?? []).intersection(available) : []
        if let target, available.contains(target.index) { indices = [target.index] }
        else { indices = restored.isEmpty ? Set(available.prefix(4)) : restored }
    }

    func toggling(_ index: Int) -> Set<Int> {
        let proposed = indices.symmetricDifference([index])
        return (1...4).contains(proposed.count) ? proposed : indices
    }
}

struct MotorTrace: Identifiable {
    struct Point {
        let time: Double
        let value: Double
        let segmentKey: String
    }
    let index: Int
    let series: TelemetrySeries
    let samples: [Double: Double]
    private let clock: [Double]
    private let column: MotorCursorIndex.Column?
    let observed: ClosedRange<Double>?
    private let coverage: [Double: ClosedRange<Double>]
    let plot: [Point]
    let isolated: [Point]
    var id: String { series.key }
    var name: String {
        if let motor = series.motor, motor.reason == nil, let reference = motor.reference { return reference }
        return "ESC \(index + 1)"
    }

    init?(_ series: TelemetrySeries, cursor: MotorCursorIndex? = nil) {
        guard let index = StudyRecipe.rpmIndex(topic: series.topic, field: series.field) else { return nil }
        self.index = index
        self.series = series
        clock = cursor?.times ?? []
        column = cursor?.columns[series.key]
        var lookup = [Double: Double]()
        var ambiguous = Set<Double>()
        var segments = [Int: ClosedRange<Double>]()
        var points = [Point]()
        for point in series.points {
            if lookup.updateValue(point.value, forKey: point.timeSeconds) != nil {
                ambiguous.insert(point.timeSeconds)
            }
            let t = point.timeSeconds
            let previous = segments[point.segment]
            segments[point.segment] = min(previous?.lowerBound ?? t, t)...max(previous?.upperBound ?? t, t)
            points.append(Point(time: point.timeSeconds, value: point.value, segmentKey: "\(series.key):\(point.segment)"))
        }
        for time in ambiguous { lookup.removeValue(forKey: time) }
        samples = lookup
        plot = points
        var ranges = [Double: ClosedRange<Double>]()
        var singles = [Point]()
        for (plotted, point) in zip(points, series.points) {
            guard let range = segments[point.segment] else { continue }
            if range.lowerBound == range.upperBound { singles.append(plotted) }
            if lookup[point.timeSeconds] != nil { ranges[point.timeSeconds] = range }
        }
        coverage = ranges
        isolated = singles
        if let column {
            var low = Int32.max, high = Int32.min
            for i in column.rpm.indices where column.segments[i] >= 0 {
                low = min(low, column.rpm[i])
                high = max(high, column.rpm[i])
            }
            observed = low <= high ? Double(low)...Double(high) : nil
        } else if (series.omittedSegmentCount ?? 0) == 0, (series.omittedExtremaCount ?? 0) == 0,
                  let low = points.map(\.value).min(), let high = points.map(\.value).max() {
            observed = low...high
        } else {
            observed = nil
        }
    }

    func value(at time: Double) -> Double? {
        guard let column else { return samples[time] }
        let i = lowerBound(time, in: clock)
        guard i < clock.count, clock[i] == time, column.segments[i] >= 0 else { return nil }
        return Double(column.rpm[i])
    }

    func covers(_ time: Double, near tick: Double) -> Bool {
        guard let column else { return coverage[tick]?.contains(time) == true }
        let i = lowerBound(tick, in: clock)
        guard i < clock.count, clock[i] == tick, column.segments[i] >= 0 else { return false }
        if time == tick { return true }
        // The nearest tick must have a neighbour in the direction of the
        // pointer on this same run. Never snap into a gap or beyond an end.
        let neighbour = time < tick ? i - 1 : i + 1
        return clock.indices.contains(neighbour) && column.segments[i] == column.segments[neighbour]
    }
}

private func lowerBound(_ time: Double, in times: [Double]) -> Int {
    var a = 0, b = times.count
    while a < b {
        let middle = (a + b) / 2
        if times[middle] < time { a = middle + 1 } else { b = middle }
    }
    return a
}

/// Built once per response. The plot uses the peak-preserving reduction.
/// The pointer and keyboard share the source clock whenever available.
struct MotorTimeline {
    let traces: [MotorTrace]
    let times: [Double]
    let events: [MotorEvent]
    let tolerance: Double
    let scale: Double
    let limitedCursor: Bool

    init(_ series: [TelemetrySeries], cursor: MotorCursorIndex? = nil) {
        traces = series.compactMap { MotorTrace($0, cursor: cursor) }
        times = cursor?.times ?? Set(traces.flatMap { $0.samples.keys }).sorted()
        limitedCursor = cursor == nil && traces.contains { ($0.series.validSampleCount ?? 0) > $0.plot.count }
        events = traces.flatMap { $0.series.motorEvents ?? [] }.sorted { $0.timeSeconds < $1.timeSeconds }
        tolerance = traces.compactMap { $0.series.sampleToleranceSeconds }.min() ?? 0
        let maximum = traces.map { trace in
            if let range = trace.observed { return max(abs(range.lowerBound), abs(range.upperBound)) }
            return trace.plot.map { abs($0.value) }.max() ?? 0
        }.max() ?? 0
        let unit = max(2, pow(10.0, floor(log10(max(1, maximum)))) / 10)
        scale = max(2, ceil(maximum / unit) * unit)
    }

    func trace(_ index: Int) -> MotorTrace? { traces.first { $0.index == index } }

    func snapped(_ time: Double) -> Double {
        guard time.isFinite, !times.isEmpty else { return time }
        let offset = lowerBound(time, in: times)
        let before = times[max(0, offset - 1)]
        let after = times[min(offset, times.count - 1)]
        let closest = abs(time - before) <= abs(time - after) ? before : after
        guard abs(time - closest) <= tolerance, traces.contains(where: { $0.covers(time, near: closest) }) else { return time }
        return closest
    }

    func step(from time: Double?, forward: Bool) -> Double? {
        guard let time, !times.isEmpty else { return forward ? times.first : times.last }
        let index = lowerBound(time, in: times)
        if forward {
            let next = index < times.count && times[index] == time ? index + 1 : index
            return times[min(next, times.count - 1)]
        }
        return times[max(0, index - 1)]
    }

    static func domain(request: TelemetryRequest?, duration: Double) -> ClosedRange<Double> {
        let start = request?.timeFrom ?? 0
        let end = request?.timeTo ?? duration
        if start < end, (end - start).isFinite { return start...end }
        let center = request?.timeFrom ?? end
        if center - 0.5 < center + 0.5 { return (center - 0.5)...(center + 0.5) }
        return 0...max(duration, 1)
    }

    static func zoom(around time: Double?, domain: ClosedRange<Double>, duration: Double, span: Double) -> ClosedRange<Double> {
        let center = time ?? (domain.lowerBound + (domain.upperBound - domain.lowerBound) / 2)
        let width = max(0, min(duration, span))
        let start = min(max(0, center - width / 2), max(0, duration - width))
        return start...(start + width)
    }
}

/// Dense markers can occupy the same pixels on the entire log. Keep every
/// original occurrence selectable and separate from a nearby restart request.
struct MotorMarkerGroup: Identifiable {
    let id: Int
    let x: CGFloat
    var events: [MotorEvent]

    static func groups(_ events: [MotorEvent], x: (Double) -> CGFloat?) -> [Self] {
        var result: [Self] = []
        for (index, event) in events.enumerated() {
            guard let position = x(event.timeSeconds) else { continue }
            if let last = result.last, position - last.x < 24 {
                result[result.count - 1].events.append(event)
            } else {
                result.append(Self(id: index, x: position, events: [event]))
            }
        }
        return result
    }
}
