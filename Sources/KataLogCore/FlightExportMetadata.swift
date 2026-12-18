import Foundation

/// The name offered by the flight window is independent of the original ULog
/// filename kept in the report. Only an absolute clock can date a Finder file.
public struct FlightExportMetadata: Sendable {
    public let recordedAt: Date?
    private let stem: String

    public init(_ log: FlightLog) {
        let alias = Self.component(log.stockNumber ?? "")
        let source = Self.component((log.fileName as NSString).deletingPathExtension)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd__HH_mm_ss"

        var label: String?
        if log.dateSource == "gps", let start = Self.absoluteDate(log.date) {
            recordedAt = start
            label = formatter.string(from: start)
        } else {
            recordedAt = nil
            // A card path has a calendar time but no timezone. Keep it as a
            // label without inventing a UTC instant for the file attributes.
            if log.dateSource == "path" {
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
                if let wall = formatter.date(from: log.date), formatter.string(from: wall) == log.date {
                    formatter.dateFormat = "yyyy-MM-dd__HH_mm_ss"
                    label = formatter.string(from: wall)
                }
            }
        }
        let fallback = source.isEmpty ? "log" : source
        if alias.isEmpty {
            stem = "KataLog-" + (label ?? fallback)
        } else if let label {
            // Preserve the disambiguator of two recordings from the same second.
            let suffix = source.range(of: #"__[a-f0-9]{12}$"#, options: .regularExpression)
            stem = alias + "__" + label + (suffix.map { String(source[$0]) } ?? "")
        } else {
            stem = fallback.hasPrefix(alias + "__") ? fallback : alias + "__" + fallback
        }
    }

    public func filename(html: Bool, telemetry: Bool = false) -> String {
        stem + (telemetry ? "__releve" : "") + (html ? ".html" : ".json")
    }

    private static func absoluteDate(_ value: String) -> Date? {
        let parser = ISO8601DateFormatter()
        if let date = parser.date(from: value) { return date }
        parser.formatOptions.insert(.withFractionalSeconds)
        return parser.date(from: value)
    }

    private static func component(_ raw: String) -> String {
        // Keep the same portable alias and decomposed byte budget as collection_naming.py.
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
            .union(.illegalCharacters).union(.newlines)
        var result = ""
        var bytes = 0
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            let part = forbidden.contains(scalar) ? "_" : String(scalar)
            bytes += part.decomposedStringWithCanonicalMapping.utf8.count
            guard bytes <= 96 else { break }
            result += part
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }
}
