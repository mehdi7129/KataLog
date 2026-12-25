import Foundation

/// A study exports the displayed series and their provenance, never a replacement for the original ULog.
public enum TelemetryReport {
    public static func snapshot(log: FlightLog, response: TelemetryResponse, request: TelemetryRequest?) throws -> FleetSnapshot {
        guard response.seriesVersion == 1, response.logID == log.id, response.series.count <= 4,
              response.displayedPointCount == response.series.reduce(0, { $0 + $1.points.count }),
              (2...2048).contains(response.pointBudget), response.displayedPointCount <= response.pointBudget else {
            throw AnalysisError.engine("Le relevé ne correspond pas à ce log ou dépasse le budget de points.")
        }
        if let request, request.motorIndices != nil || response.series.contains(where: { $0.motor != nil }) {
            guard response.matches(logID: log.id, request: request) else {
                throw AnalysisError.engine("Les voies du relevé ne correspondent pas à la sélection affichée.")
            }
        }
        var result = FleetSnapshot.empty
        result.generatedAt = ISO8601DateFormatter().string(from: Date())
        result.sourceFolders = Array(Set(log.sourcePaths.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })).sorted()
        var detailed = log; detailed.telemetry = response.series
        detailed.metadata["telemetryPresentation"] = "Relevé des points affichés, potentiellement réduit ; les échantillons originaux restent dans le fichier ULog."
        detailed.metadata["telemetrySeriesVersion"] = String(response.seriesVersion)
        detailed.metadata["telemetryParserVersion"] = AnalysisService.parserVersion
        let requestValue = try request.map { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) } ?? .null
        let sourceRequest = try response.sourceRequest.map { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) }
        let provenance = JSONValue.object([
            "schemaVersion": 1, "parserVersion": .string(AnalysisService.parserVersion),
            "logID": .string(log.id), "sourceRequest": sourceRequest ?? requestValue,
            "seriesVersion": .integer(Int64(response.seriesVersion)), "request": requestValue,
            "pointBudget": .integer(Int64(response.pointBudget)),
            "displayedPointCount": .integer(Int64(response.displayedPointCount)),
            "missingFields": .array(response.missingFields.map(JSONValue.string)),
            "originalULogIncluded": .bool(false), "presentation": .string("displayed-series"),
            "series": .array(response.series.map { curve in
                .object(["key": .string(curve.key), "source": .string(curve.source),
                         "unit": .string(curve.unit), "unitSource": curve.unitSource.map(JSONValue.string) ?? .null,
                         "scale": curve.scale.map(JSONValue.number) ?? .null,
                         "strategy": curve.strategy.map(JSONValue.string) ?? .null,
                         "clock": curve.motor == nil ? .null : .string("esc_status.timestamp"),
                         "instance": curve.instance.map { .integer(Int64($0)) } ?? .null,
                         "displayedPointCount": .integer(Int64(curve.points.count)),
                         "originalSampleCount": .integer(Int64(curve.originalSampleCount)),
                         "completeWindow": curve.completeWindow.map(JSONValue.bool) ?? .null])
            })
        ])
        if let value = detailed.metadataDetails, case .object(var details) = value {
            details["telemetryReport"] = provenance; detailed.metadataDetails = .object(details)
        } else if let previous = detailed.metadataDetails {
            detailed.metadataDetails = .object(["sourceMetadata": previous, "telemetryReport": provenance])
        } else { detailed.metadataDetails = .object(["telemetryReport": provenance]) }
        result.logs = [detailed]
        return result
    }

    /// One time and RPM domain for the offline comparison. The individual
    /// graphs and tables below retain full provenance, including segment IDs.
    static func motorComparison(_ curves: [TelemetrySeries], escape h: (String) -> String) -> String {
        let traces = curves.filter { $0.motor != nil }
        let points = traces.flatMap(\.points)
        guard let first = points.map(\.timeSeconds).min(), let last = points.map(\.timeSeconds).max() else { return "" }
        let lower = traces.first?.windowFrom ?? first, upper = traces.first?.windowTo ?? last
        let peak = max(1, points.map { abs($0.value) }.max() ?? 1)
        guard (upper - lower).isFinite else { return "" }
        func x(_ t: Double) -> Double { upper == lower ? 360 : 60 + 610 * ((t-lower)/(upper-lower)) }
        func y(_ v: Double) -> Double { 112 - 90 * (v/peak) }
        func n(_ v: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), v) }
        func stamp(_ t: Double) -> String { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), t) }
        var body = "<h3>Régime des moteurs · tr/min (RPM)</h3><p>Temps relatif de \(stamp(lower)) à \(stamp(upper)) s · horloge esc_status.timestamp · \(points.count) relevés affichés</p>"
        var svg = "<svg viewBox=\"0 0 710 230\" role=\"img\" aria-label=\"Courbes de régime au même instant\" style=\"width:100%\"><path d=\"M60 22V202M60 112H670\" fill=\"none\" stroke=\"currentColor\" opacity=\".5\"/>"
        for value in [peak, 0, -peak] {
            svg += "<text x=\"52\" y=\"\(n(y(value)+4))\" fill=\"currentColor\" font-size=\"11\" text-anchor=\"end\">\(Int32(exactly: value).map(String.init) ?? n(value))</text>"
        }
        for step in 0..<(lower == upper ? 1 : 5) {
            let time = lower + (upper - lower) * (Double(step) / 4)
            let px = n(x(time))
            let label = upper - lower < 1 ? stamp(time) : n(time)
            svg += "<path d=\"M\(px) 22V202\" stroke=\"currentColor\" opacity=\".12\"/><text x=\"\(px)\" y=\"220\" fill=\"currentColor\" text-anchor=\"middle\" font-size=\"10\">\(label) s</text>"
        }
        for trace in traces {
            guard let motor = trace.motor, let index = motor.index, (0...255).contains(index) else { continue }
            let style = MotorCurveStyle(index: index)
            let light = String(format: "#%06X", style.light), dark = String(format: "#%06X", style.dark)
            let ink = "color:\(light);color:light-dark(\(light),\(dark))"
            let dash = style.dash.isEmpty ? "none" : style.dash.map(n).joined(separator: " ")
            body += "<p><strong style=\"\(ink)\">\(h(trace.label))</strong> · \(h(motor.details)) · \(trace.points.count) / \(trace.validSampleCount ?? 0) relevés dans la fenêtre</p>"
            svg += "<g style=\"\(ink)\">"
            for (_, samples) in Dictionary(grouping: trace.points, by: \.segment).sorted(by: { $0.key < $1.key }) {
                if samples.count == 1, let p = samples.first {
                    svg += "<circle cx=\"\(n(x(p.timeSeconds)))\" cy=\"\(n(y(p.value)))\" r=\"2\" fill=\"currentColor\"/>"
                } else {
                    let path = samples.map { n(x($0.timeSeconds)) + " " + n(y($0.value)) }.joined(separator: "L")
                    svg += "<path d=\"M\(path)\" stroke=\"currentColor\" stroke-dasharray=\"\(dash)\" fill=\"none\" stroke-width=\"1.8\"><title>\(h(trace.label))</title></path>"
                }
            }
            svg += "</g>"
            for event in trace.motorEvents ?? [] {
                let px = n(x(event.timeSeconds))
                let sample = event.sampleSeconds.map { stamp($0) + " s" } ?? "—"
                let label = "\(trace.label) · \(event.title) à \(stamp(event.timeSeconds)) s · relevé ESC \(sample) · \(event.source)"
                svg += "<path d=\"M\(px) 16V203\" stroke=\"currentColor\" opacity=\".55\" stroke-dasharray=\"2 4\"><title>\(h(label))</title></path>"
                body += "<p class=\"muted\">\(h(label))</p>"
            }
            for run in trace.motorFaultRuns ?? [] {
                let rpm = run.constantRPM.map { " à \($0) tr/min" } ?? ""
                body += "<p class=\"muted\">Code \(run.code) · \(run.count) relevé(s) ESC consécutif(s)\(rpm) · \(stamp(run.firstSeconds)) – \(stamp(run.lastSeconds)) s · \(h(run.source))</p>"
            }
            for warning in trace.motorWarnings ?? [] { body += "<p>\(h(warning))</p>" }
        }
        return body + svg + "</svg><p>Les signalements répétés, les états ESC et les demandes de redémarrage sont distincts. Aucune valeur intermédiaire n’est calculée.</p>"
    }

    /// Offline SVG: each recorded segment has its own path, and discrete values step at the sample time.
    static func svg(_ series: TelemetrySeries) -> String {
        let points = series.points.filter { $0.timeSeconds.isFinite && $0.value.isFinite }
        guard let t0 = points.map(\.timeSeconds).min(), let t1 = points.map(\.timeSeconds).max(),
              let v0 = points.map(\.value).min(), let v1 = points.map(\.value).max() else {
            return "<p class=\"muted\">Aucun point valide affichable dans ce relevé.</p>"
        }
        func h(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
        }
        func n(_ value: Double) -> String { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value) }
        let spanT = t1 - t0, spanV = v1 - v0
        guard spanT.isFinite, spanV.isFinite else { return "<p class=\"muted\">Amplitude hors plage du dessin ; les valeurs restent dans le tableau.</p>" }
        func x(_ value: Double) -> Double { spanT == 0 ? 360 : 60 + 610 * ((value - t0) / spanT) }
        func y(_ value: Double) -> Double { spanV == 0 ? 120 : 200 - 160 * ((value - v0) / spanV) }
        var body = "<svg viewBox=\"0 0 710 255\" role=\"img\" aria-label=\"\(h(series.label)) : points affichés, segments séparés\" style=\"width:100%;height:auto\"><title>\(h(series.label)) · \(h(series.unit))</title><path d=\"M60 35V200H680\" fill=\"none\" stroke=\"var(--line)\"/>"
        let segments = Dictionary(grouping: points, by: \.segment)
        for segment in segments.keys.sorted() {
            guard let samples = segments[segment], let first = samples.first else { continue }
            var path = "M\(n(x(first.timeSeconds))) \(n(y(first.value)))"
            for point in samples.dropFirst() {
                path += series.interpolation == "step" ? "H\(n(x(point.timeSeconds)))V\(n(y(point.value)))" : "L\(n(x(point.timeSeconds))) \(n(y(point.value)))"
            }
            if samples.count > 1 { body += "<path data-telemetry-segment=\"\(segment)\" d=\"\(path)\" fill=\"none\" stroke=\"var(--accent)\" stroke-width=\"1.7\"/>" }
            for point in samples {
                body += "<circle cx=\"\(n(x(point.timeSeconds)))\" cy=\"\(n(y(point.value)))\" r=\"2.2\" fill=\"var(--accent)\"><title>t = \(n(point.timeSeconds)) s · \(n(point.value)) \(h(series.unit)) · segment \(segment)</title></circle>"
            }
        }
        for (px, py, text, anchor) in [(60.0, 222.0, n(t0) + " s", "start"), (670.0, 222.0, n(t1) + " s", "end"), (52.0, 202.0, n(v0), "end"), (52.0, 42.0, n(v1), "end")] {
            body += "<text x=\"\(n(px))\" y=\"\(n(py))\" fill=\"var(--muted)\" font-size=\"10\" text-anchor=\"\(anchor)\">\(h(text))</text>"
        }
        return body + "</svg><p class=\"muted\">Échelle adaptée aux points affichés ; aucun seuil de panne. Survoler un point affiche sa valeur enregistrée. Le tableau ci-dessous contient les mêmes échantillons.</p>"
    }
}
