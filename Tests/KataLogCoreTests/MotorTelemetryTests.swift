import Foundation
import XCTest
@testable import KataLogCore

final class MotorTelemetryTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private func request(_ json: String) throws -> TelemetryRequest {
        try decoder.decode(TelemetryRequest.self, from: Data(json.utf8))
    }

    func testV1NamedAndSingleFieldRoundTripBesideCanonicalMotorArray() throws {
        for name in ["gnss", "battery", "ekf"] {
            let old = try request(#"{"recipe":"\#(name)","instance":2,"seriesVersion":1,"budget":2048}"#)
            XCTAssertTrue(old.isValid)
            XCTAssertEqual(old, TelemetryRequest(recipe: name, instance: 2))
            XCTAssertTrue(old.fingerprint.contains(#""recipe":"\#(name)""#))
        }
        let field = try request(#"{"topic":"esc_status","instance":3,"field":"esc[1].esc_rpm","seriesVersion":1,"budget":2048}"#)
        XCTAssertTrue(field.isValid)
        XCTAssertNil(field.motorIndices)
        XCTAssertEqual(try request(field.fingerprint), field)
        let pair = try request(#"{"recipe":[["esc_status","esc[3].esc_rpm"],["esc_status","esc[0].esc_rpm"]],"seriesVersion":1,"instance":2,"budget":2048}"#)
        XCTAssertTrue(pair.isValid)
        XCTAssertEqual(pair.motorIndices, [0, 3])
        XCTAssertEqual(pair, TelemetryRequest(motorIndices: [0, 3], instance: 2))
        XCTAssertEqual(pair.fingerprint, TelemetryRequest(motorIndices: [3, 0], instance: 2).fingerprint)
        XCTAssertTrue(pair.fingerprint.contains(#"[["esc_status","esc[0].esc_rpm"],["esc_status","esc[3].esc_rpm"]]"#))
        var zoom = pair
        zoom.timeFrom = 1.125; zoom.timeTo = 2.75; zoom.focusSeconds = 2.125001
        XCTAssertEqual(try request(zoom.fingerprint), zoom)
        XCTAssertNotEqual(zoom.fingerprint, pair.fingerprint)
        let keys = Set((1..<16).map { bits in
            TelemetryRequest(motorIndices: (0..<4).filter { bits & (1 << $0) != 0 }).fingerprint
        })
        XCTAssertEqual(keys.count, 15)
        XCTAssertFalse(keys.contains(pair.fingerprint))
    }

    func testMalformedPreferencesDoNotPoisonOtherViewsOrReachTheReader() throws {
        for raw in [#"[]"#, #"[["esc_status","esc[0].esc_rpm"],["esc_status","esc[0].esc_rpm"]]"#,
                    #"[["esc_status","esc[01].esc_rpm"]]"#, #"[["esc_status","esc[256].esc_rpm"]]"#,
                    #"[["esc_status","esc[1].esc_rpm", "extra"]]"#, #"[["other","esc[0].esc_rpm"]]"#,
                    #"[["esc_status","esc[0].esc_rpm"],["esc_status","timestamp"]]"#, #"{"future":true}"#, #""future""#] {
            let value = try request(#"{"recipe":\#(raw),"seriesVersion":1,"instance":0,"budget":2048}"#)
            XCTAssertFalse(value.isValid, raw)
            XCTAssertFalse(try request(value.fingerprint).isValid, raw)
        }
        for invalid in [[], [-1], [1, 1], [0, 1, 2, 3, 4], [256]] {
            XCTAssertFalse(TelemetryRequest(motorIndices: invalid).isValid)
        }
        var query = TelemetryRequest(motorIndices: [1, 2])
        query.budget = 3; XCTAssertFalse(query.isValid)
        query.budget = 4; XCTAssertTrue(query.isValid)
        query.topic = "esc_status"; XCTAssertFalse(query.isValid)
        query.topic = nil; query.instance = -1; XCTAssertFalse(query.isValid)
        query.instance = 0; query.focusSeconds = .nan; XCTAssertFalse(query.isValid)
        query.focusSeconds = 2; query.timeTo = 1; XCTAssertFalse(query.isValid)
    }

    private func synthetic(_ index: Int) -> TelemetrySeries {
        let field = "esc[\(index)].esc_rpm"
        let key = "esc_status[2]." + field
        let ref = "J\(10 + index)"
        let motor = MotorReference(reference: ref, index: index, node: 43 + index,
                                   function: 101 + index, parameterValue: 7410 + index, reason: nil)
        let points = [TelemetryPoint(timeSeconds: 1, value: -22, segment: 0),
                      TelemetryPoint(timeSeconds: 1.250001, value: 0, segment: 0),
                      TelemetryPoint(timeSeconds: 4, value: 410, segment: 1)]
        let event = MotorEvent(index: index, node: 43 + index, code: 8, kind: "error", timeSeconds: 1.247721,
                               source: "torqeedo_error", sourceInstance: 1, messageSeconds: 1.248,
                               messageSource: "ULog:logging", text: "</script><b>fixture</b>",
                               sampleSeconds: 1.250001, sampleOmitted: false)
        return TelemetrySeries(key: key, label: "Régime · " + ref, unit: "tr/min", source: key,
                               originalSampleCount: 3, points: points, topic: "esc_status", field: field,
                               instance: 2, rawUnit: "RPM", scale: 1, interpolation: "linear",
                               strategy: "bucket-minmax", validSampleCount: 3, displayedPointCount: 3,
                               segmentCount: 2, motor: motor, sampleToleranceSeconds: 0.17, motorEvents: [event])
    }

    private func result() -> TelemetryResponse {
        TelemetryResponse(seriesVersion: 1, logID: "fixture", series: [synthetic(0), synthetic(3)],
                          missingFields: [], pointBudget: 2048, displayedPointCount: 6)
    }

    func testRejectsWrongSourceMisalignedEventAndOutOfBudgetResponses() throws {
        let query = TelemetryRequest(motorIndices: [0, 3], instance: 2)
        let original = result()
        XCTAssertTrue(original.matches(logID: "fixture", request: query))
        XCTAssertFalse(original.matches(logID: "elsewhere", request: query))
        XCTAssertFalse(original.matches(logID: "fixture", request: TelemetryRequest(motorIndices: [0, 3])))
        for change: (inout TelemetryResponse) -> Void in [
            { $0.series[0].scale = 0.1 }, { $0.series[0].unit = "Hz" },
            { $0.series[1].points[0].value = 1.25 }, { $0.series[1].points[1].timeSeconds = 1.25 },
            { $0.series[1].windowFrom = 1.5 }, { $0.series[1].key = $0.series[0].key },
            { $0.series[1].source = "command" }, { $0.series[1].motorEvents = $0.series[0].motorEvents },
            { $0.displayedPointCount = 3 }, { $0.pointBudget = 3000 },
            { $0.missingFields.append("another") }
        ] {
            var modified = original; change(&modified)
            XCTAssertFalse(modified.matches(logID: "fixture", request: query))
        }
        var partial = original
        partial.missingFields = [partial.series.removeLast().key]
        partial.displayedPointCount = 3
        XCTAssertTrue(partial.matches(logID: "fixture", request: query))
    }

    func testProjectionUsesOnlySameCompleteWindowAndExportsActualProvenance() throws {
        let pair = TelemetryRequest(motorIndices: [0, 3], instance: 2)
        let one = TelemetryRequest(motorIndices: [3], instance: 2)
        var zoom = one; zoom.timeFrom = 1
        let original = result()
        XCTAssertNil(original.subset(for: zoom, extractedWith: pair))
        var reduced = original; reduced.series[1].validSampleCount = 30
        XCTAssertNil(reduced.subset(for: one, extractedWith: pair))
        var focused = pair; focused.focusSeconds = 4
        XCTAssertNotNil(reduced.subset(for: focused, extractedWith: pair))
        focused.focusSeconds = 2
        XCTAssertNil(reduced.subset(for: focused, extractedWith: pair))
        let subset = try XCTUnwrap(original.subset(for: one, extractedWith: pair))
        XCTAssertTrue(subset.matches(logID: "fixture", request: one))
        XCTAssertEqual(subset.sourceRequest, pair)
        let log = FlightLog(id: "fixture", droneID: "controller", droneName: "Essai", date: "2025-05-22",
                            dateSource: "path", sourcePaths: [], fileName: "sample.ulg", sizeBytes: 10, durationSeconds: 5,
                            status: "ok", issues: [], metadata: [:], topics: ["esc_status"], messages: [], metrics: [],
                            coverage: [], failsafeObserved: false)
        XCTAssertThrowsError(try TelemetryReport.snapshot(log: log, response: subset, request: pair))
        let report = try TelemetryReport.snapshot(log: log, response: subset, request: one)
        let manifest = ReportScopeManifest.describing(report, mode: .flight)
        let decoded = try AnalysisService.decode(ReportRenderer.json(report, manifest: manifest))
        let details = try XCTUnwrap(decoded.logs.first?.metadataDetails?["telemetryReport"])
        XCTAssertEqual(try decoder.decode(TelemetryRequest.self, from: encoder.encode(details["request"])), one)
        XCTAssertEqual(try decoder.decode(TelemetryRequest.self, from: encoder.encode(details["sourceRequest"])), pair)
        let html = ReportRenderer.html(report, manifest: manifest)
        XCTAssertTrue(html.contains("Régime des moteurs"))
        XCTAssertTrue(html.contains("esc_status.timestamp"))
        XCTAssertTrue(html.contains("1.247721 s · relevé ESC 1.250001 s"))
        XCTAssertFalse(html.contains("</script><b>fixture"))
        let begin = try XCTUnwrap(html.range(of: #"<script id="report-data" type="application/json">"#)).upperBound
        let end = try XCTUnwrap(html[begin...].range(of: "</script>")).lowerBound
        let embedded = try decoder.decode(JSONValue.self, from: Data(html[begin..<end].utf8))
        guard case .array(let logs) = embedded["logs"], let row = logs.first else { return XCTFail("Missing embedded log") }
        XCTAssertEqual(row["telemetryReport"], details)
        let reread = try decoder.decode([TelemetrySeries].self, from: encoder.encode(row["telemetry"]))
        XCTAssertEqual(reread.first?.points.map(\.timeSeconds), [1, 1.250001, 4])
        XCTAssertEqual(reread.first?.points.map(\.value), [-22, 0, 410])
        XCTAssertEqual(reread.first?.motorEvents, decoded.logs.first?.telemetry?.first?.motorEvents)
    }
}
