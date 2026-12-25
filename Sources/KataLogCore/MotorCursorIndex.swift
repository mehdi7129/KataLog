import Foundation

/// Optional, transient lookup for a reduced motor plot. Each row belongs to
/// one esc_status timestamp. A negative segment means the channel was absent.
/// Never attach these columns to TelemetrySeries (the export contract).
public struct MotorCursorIndex: Codable, Sendable {
    public struct Column: Sendable {
        public let rpm: [Int32]
        public let segments: [Int32]
    }

    public let times: [Double]
    public let columns: [String: Column]

    // The Python engine and the macOS app exchange little-endian Float64 and
    // Int32 buffers as base64, not one JSON object per source measurement.
    private struct Payload: Codable {
        struct Buffers: Codable { let rpm: Data; let segments: Data }
        let clock: Data
        let columns: [String: Buffers]
    }

    public init(from decoder: Decoder) throws {
        let payload = try Payload(from: decoder)
        let count = payload.clock.count / 8
        let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                       debugDescription: "Index des régimes incohérent."))
        guard (1...4).contains(payload.columns.count), count > 0,
              count * (1 + payload.columns.count) * 8 <= 8 * 1024 * 1024,
              payload.clock.count == count * 8 else { throw invalid }

        var clock = [Double](repeating: 0, count: count)
        _ = clock.withUnsafeMutableBytes { payload.clock.copyBytes(to: $0) }
        for i in clock.indices where !clock[i].isFinite || (i > 0 && clock[i] <= clock[i - 1]) {
            throw invalid
        }
        times = clock
        func integers(_ data: Data) throws -> [Int32] {
            guard data.count == count * 4 else { throw invalid }
            var values = [Int32](repeating: 0, count: count)
            _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            return values
        }
        columns = try payload.columns.mapValues {
            try Column(rpm: integers($0.rpm), segments: integers($0.segments))
        }
    }

    public func encode(to encoder: Encoder) throws {
        let buffers = columns.mapValues { column in
            Payload.Buffers(rpm: column.rpm.withUnsafeBytes { Data($0) },
                            segments: column.segments.withUnsafeBytes { Data($0) })
        }
        try Payload(clock: times.withUnsafeBytes { Data($0) }, columns: buffers).encode(to: encoder)
    }

    func matches(_ series: [TelemetrySeries], request: TelemetryRequest) -> Bool {
        guard request.motorIndices != nil, Set(columns.keys) == Set(series.map(\.key)),
              let first = times.first, let last = times.last,
              first >= (request.timeFrom ?? -.infinity), last <= (request.timeTo ?? .infinity) else { return false }
        var present = [Bool](repeating: false, count: times.count)
        for curve in series {
            guard let column = columns[curve.key], let gap = curve.gapSeconds, gap > 0, gap.isFinite else { return false }
            var count = 0, segment = -1, plotted = 0
            for i in times.indices {
                let current = Int(column.segments[i])
                if current == -1 {
                    guard column.rpm[i] == 0 else { return false }
                    continue
                }
                if i == 0 || column.segments[i-1] != column.segments[i] {
                    segment += 1
                } else if times[i] - times[i-1] > gap { return false }
                guard current == segment else { return false }
                present[i] = true
                count += 1
                if plotted < curve.points.count, curve.points[plotted].timeSeconds == times[i] {
                    let point = curve.points[plotted]
                    guard point.segment == segment, point.value == Double(column.rpm[i]) else { return false }
                    plotted += 1
                }
            }
            guard count == curve.validSampleCount, plotted == curve.points.count,
                  segment + 1 == curve.segmentCount else { return false }
        }
        return !present.contains(false)
    }
}
