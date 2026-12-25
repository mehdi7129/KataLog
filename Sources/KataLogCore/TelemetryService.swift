import Foundation

/// Keep the v1 named-recipe string and topic/field contract. A comparison
/// serializes as an array of pairs with one shared esc_status instance.
public enum StudyRecipe: Codable, Equatable, Sendable {
    case named(String)
    case motorRPM([Int])
    case unsupported(JSONValue)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            self = .named(name)
        } else if let pairs = try? container.decode([[String]].self) {
            let indices = pairs.compactMap { pair in
                pair.count == 2 ? Self.rpmIndex(topic: pair[0], field: pair[1]) : nil
            }
            self = indices.count == pairs.count ? .motorRPM(indices.sorted()) : .unsupported(try container.decode(JSONValue.self))
        } else {
            self = .unsupported(try container.decode(JSONValue.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .named(let name): try container.encode(name)
        case .motorRPM(let indices):
            try container.encode(indices.sorted().map { ["esc_status", "esc[\($0)].esc_rpm"] })
        case .unsupported(let raw): try container.encode(raw)
        }
    }

    public static func rpmIndex(topic: String?, field: String?) -> Int? {
        guard topic == "esc_status", let field, field.hasPrefix("esc["),
              let end = field.firstIndex(of: "]"), let index = Int(field.dropFirst(4).prefix(upTo: end)),
              (0...255).contains(index), field == "esc[\(index)].esc_rpm" else { return nil }
        return index
    }
}

public struct MotorStudyPreference: Codable, Sendable {
    public var request: TelemetryRequest
    public var isCurrent: Bool
    public init(request: TelemetryRequest) { self.request = request; isCurrent = true }
}

public struct TelemetryRequest: Codable, Equatable, Sendable {
    public var seriesVersion = 1
    public var recipe: StudyRecipe? = nil
    public var topic: String? = nil
    public var field: String? = nil
    public var instance = 0
    public var timeFrom: Double? = nil
    public var timeTo: Double? = nil
    public var budget = 2048
    /// Preserve this real measurement in a new reduction. Moving the cursor
    /// does not change a request in flight or cause a new extraction.
    public var focusSeconds: Double? = nil
    // Transport only. Never set on saved preferences or export requests.
    fileprivate var includeMotorCursor: Bool? = nil

    public init(recipe: String = "battery", instance: Int = 0) {
        self.recipe = .named(recipe); self.instance = instance
    }
    public init(motorIndices: [Int], instance: Int = 0) {
        recipe = .motorRPM(motorIndices.sorted()); self.instance = instance
    }
    public var motorIndices: [Int]? {
        guard case let .motorRPM(indices) = recipe else { return nil }
        return indices
    }
    public var isValid: Bool {
        guard seriesVersion == 1, (2...2048).contains(budget), (0...255).contains(instance),
              timeFrom?.isFinite ?? true, timeTo?.isFinite ?? true, focusSeconds?.isFinite ?? true,
              (timeFrom ?? -.infinity) <= (timeTo ?? .infinity) else { return false }
        if recipe != nil && (topic != nil || field != nil) { return false }
        switch recipe {
        case .named(let name): return ["battery", "gnss", "ekf"].contains(name) && focusSeconds == nil
        case .motorRPM(let indices):
            return (1...4).contains(indices.count) && budget >= 2 * indices.count &&
                Set(indices).count == indices.count && indices.allSatisfy { (0...255).contains($0) } &&
                (focusSeconds.map { $0 >= (timeFrom ?? -.infinity) && $0 <= (timeTo ?? .infinity) } ?? true)
        case .unsupported: return false
        case nil: return topic?.isEmpty == false && field?.isEmpty == false && focusSeconds == nil
        }
    }
    public var fingerprint: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? String(data: encoder.encode(self), encoding: .utf8)) ?? "invalid"
    }
}

public struct TelemetryResponse: Codable, Sendable {
    public var seriesVersion: Int
    public var logID: String
    public var series: [TelemetrySeries]
    public var missingFields: [String]
    public var pointBudget: Int
    public var displayedPointCount: Int
    public var sourceRequest: TelemetryRequest? = nil
    public var motorCursor: MotorCursorIndex? = nil

    public func matches(logID: String, request: TelemetryRequest) -> Bool {
        guard request.isValid, seriesVersion == 1, self.logID == logID, series.count <= 4,
              pointBudget == request.budget, Set(series.map(\.key)).count == series.count,
              displayedPointCount == series.reduce(0, { $0 + $1.points.count }),
              (0...pointBudget).contains(displayedPointCount),
              series.allSatisfy({ $0.points.allSatisfy { $0.timeSeconds.isFinite && $0.value.isFinite } }) else {
            return false
        }
        if let motorCursor, !motorCursor.matches(series, request: request) { return false }
        let indices = request.motorIndices ?? StudyRecipe.rpmIndex(topic: request.topic, field: request.field).map { [$0] }
        guard let indices else { return true }
        let keys = Set(indices.map { "esc_status[\(request.instance)].esc[\($0)].esc_rpm" })
        guard missingFields.count + series.count == keys.count, Set(series.map(\.key) + missingFields) == keys else { return false }
        return series.allSatisfy { curve in
            guard let index = StudyRecipe.rpmIndex(topic: curve.topic, field: curve.field),
                  index == curve.motor?.index, curve.instance == request.instance,
                  curve.key == "esc_status[\(request.instance)].esc[\(index)].esc_rpm", curve.source == curve.key,
                  curve.windowFrom == request.timeFrom, curve.windowTo == request.timeTo,
                  curve.unit == "tr/min", curve.scale == 1, curve.interpolation == "linear",
                  curve.displayedPointCount == curve.points.count,
                  curve.points.allSatisfy({ point in
                      Int32(exactly: point.value) != nil && point.segment >= 0 &&
                      point.timeSeconds >= (request.timeFrom ?? -.infinity) &&
                      point.timeSeconds <= (request.timeTo ?? .infinity)
                  }) else { return false }
            let times = Set(curve.points.map(\.timeSeconds))
            return (curve.motorEvents ?? []).allSatisfy { event in
                event.index == index && event.node == curve.motor?.node && event.timeSeconds.isFinite &&
                event.timeSeconds >= (request.timeFrom ?? -.infinity) &&
                event.timeSeconds <= (request.timeTo ?? .infinity) &&
                (event.sampleSeconds.map { times.contains($0) && abs($0 - event.timeSeconds) <= (curve.sampleToleranceSeconds ?? 0) } ?? true)
            }
        }
    }

    /// Reuse a narrower selection only when the same window is fully retained.
    /// A reduced selection can be reused unchanged when it already contains
    /// the new focus. A zoom always requires its own extraction.
    public func subset(for request: TelemetryRequest, extractedWith original: TelemetryRequest) -> Self? {
        guard let indices = request.motorIndices, let available = original.motorIndices,
              request.isValid, Set(indices).isSubset(of: available), request.instance == original.instance,
              request.budget == original.budget, request.timeFrom == original.timeFrom, request.timeTo == original.timeTo else {
            return nil
        }
        let curves = series.filter { curve in curve.motor?.index.map(indices.contains) == true }
        guard curves.count == indices.count else { return nil }
        if !curves.allSatisfy({ $0.validSampleCount == $0.points.count }) {
            guard indices == available, let focus = request.focusSeconds,
                  motorCursor != nil || curves.allSatisfy({ $0.points.contains(where: { $0.timeSeconds == focus }) }) else { return nil }
        }
        var projection = self
        projection.series = curves
        if indices != available { projection.motorCursor = nil } // All requested samples are already plotted.
        projection.missingFields = []
        projection.displayedPointCount = curves.reduce(0) { $0 + $1.points.count }
        projection.sourceRequest = sourceRequest ?? original
        return projection
    }
}

public enum TelemetryService {
    public static func extract(logID: String, request: TelemetryRequest, database: URL, engine: URL) async throws -> TelemetryResponse {
        guard request.isValid else { throw AnalysisError.engine("Fenêtre, recette, instance ou budget de courbes invalide.") }
        var query = request
        if query.motorIndices != nil { query.includeMotorCursor = true }
        let data = try await AnalysisService.run(["series", "--log-id", logID, "--database", database.path], engine: engine,
                                                 request: JSONEncoder().encode(query))
        let result = try JSONDecoder().decode(TelemetryResponse.self, from: data)
        guard result.matches(logID: logID, request: request) else {
            throw AnalysisError.engine("Réponse de courbes incompatible ou hors budget.")
        }
        return result
    }
}
