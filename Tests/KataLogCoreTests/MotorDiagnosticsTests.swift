import XCTest
@testable import KataLogCore

final class MotorDiagnosticsTests: XCTestCase {
    func testGroupedAlertsDistinguishKnownMotorsAndUnresolvedOccurrences() {
        XCTAssertEqual(MotorGroupSummary(references: ["E02"], unresolved: 0, node: 111).label, "Moteur E02 · CAN 111")
        XCTAssertEqual(MotorGroupSummary(references: ["E02", "F02"], unresolved: 3, node: 111).label,
                       "Moteurs E02, F02 · CAN 111 · 3 messages sans référence")
        XCTAssertEqual(MotorGroupSummary(references: [], unresolved: 2, node: nil).label, "Référence moteur indéterminée")
    }

    private func motor(_ ref: String? = "E02", value: Int? = 6902, reason: String? = nil) -> MotorReference {
        MotorReference(reference: ref, index: 1, node: 111, function: 102, parameterValue: value, reason: reason)
    }

    private func message(_ motor: MotorReference?, kind: String = "error",
                         text: String = "[uavcan:111:] Torqeedo: err:7 motor high current") -> LogMessage {
        var result = LogMessage(id: "test", timestampSeconds: 1, level: "ERROR", text: text, family: "Famille manuelle",
                                sourceFamily: "Autres", groupKey: "same", title: "Signal reçu", alertFlag: true, motor: motor)
        result.motor?.kind = kind
        if kind == "error" { result.motor?.code = 7 }
        return result
    }

    private func log(_ id: String, messages: [LogMessage], motor: MotorReference? = nil, count: Int = 1) -> FlightLog {
        var result = FlightLog(id: id, droneID: "same", droneName: "alias commun", date: "2024-02-29",
                               dateSource: "path", sourcePaths: [], fileName: "same.ulg", sizeBytes: 42, durationSeconds: 20,
                               status: "ok", issues: [], metadata: [:], topics: [], messages: messages, metrics: [],
                               coverage: [], failsafeObserved: false)
        if let motor {
            result.motorDiagnostics = MotorDiagnostics(motors: [motor], faults: [
                .init(motor: motor, code: 7, count: count, firstSeconds: 1, lastSeconds: 6)
            ])
        }
        return result
    }

    func testSummaryDoesNotCountTheSameErrorTwiceOrTreatRestartsAsFaults() throws {
        let observations = [message(motor()), message(motor(), kind: "restart", text: "Rebooting"),
                            message(motor(), kind: "throttle", text: "zero throttle required")]
        let flight = log("one", messages: Array(repeating: observations, count: 5).flatMap { $0 }, motor: motor(), count: 5)
        let groups = flight.motorSummaries
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.motor.label, "Moteur E02")
        XCTAssertEqual(group.motor.details, "CAN 111 · index 1 · fonction 102 · UAVCAN1_M_ID = 6902")
        XCTAssertEqual(group.summary, "5 surintensités (code 7) · 5 demandes de redémarrage")
        XCTAssertEqual(group.messages.count, 15)
        XCTAssertEqual(log("two", messages: [], motor: motor()).motorSummaries.first?.summary, "Code 7 × 1")
        XCTAssertEqual(log("three", messages: [message(motor())]).motorSummaries.first?.summary, "1 surintensité (code 7)")
        let mismatch = log("four", messages: [message(motor())], motor: motor(), count: 2)
        XCTAssertTrue(try XCTUnwrap(mismatch.motorSummaries.first).summary.contains("2 relevés et 1 message"))
    }

    func testButtonFilterUsesExactMotorAndSearchPreservesSourceAndFamily() {
        let other = MotorReference(reference: "F04", index: 3, node: 113, function: 104, parameterValue: 7004, reason: nil)
        let flight = log("a", messages: [message(motor()), message(other, text: "err:7"),
                                         message(nil, text: "E02 in unrelated raw text")])
        XCTAssertEqual(flight.motorSummaries.map(\.motor.label), ["Moteur E02", "Moteur F04"])
        XCTAssertEqual(flight.messages.filter { $0.matchesFlightSearch("", motor: motor()) }.count, 1)
        for term in ["e02", "UAVCAN1_M_ID", "111", "high current", "manuelle"] {
            XCTAssertTrue(flight.messages[0].matchesFlightSearch(term, motor: motor()))
        }
        XCTAssertFalse(flight.messages[0].matchesFlightSearch("F04"))
        XCTAssertFalse(flight.messages[0].matchesFlightSearch("", motor: other))
        XCTAssertEqual(flight.messages[0].classificationKey, message(nil).classificationKey)
        XCTAssertTrue(flight.messages[0].identifiedText.hasSuffix("\n" + flight.messages[0].text))
    }

    func testAbsentOrContradictoryReferencesRetainOnlyKnownFacts() {
        for reason in ["missingID", "invalidID", "duplicateID", "changed", "conflict", "noLink", "unavailable"] {
            let missing = motor(nil, value: nil, reason: reason)
            XCTAssertEqual(missing.label, "Référence moteur indéterminée")
            XCTAssertNotNil(missing.explanation)
            XCTAssertTrue(missing.details.contains("CAN 111 · index 1"))
            XCTAssertEqual(missing.details.contains("UAVCAN1_M_ID absent"), reason == "missingID")
            XCTAssertFalse(missing.description.contains("E02"))
        }
        let zero = motor(nil, value: 0, reason: "missingID")
        XCTAssertTrue(zero.details.contains("UAVCAN1_M_ID = 0"))
        XCTAssertEqual(log("old", messages: [message(zero)], motor: zero).motorSummaries.count, 1)
    }

    func testSameNodeAndAliasHaveSeparateMotorReferencesInReports() throws {
        let motors = [motor(), motor("F02", value: 7002), motor("G02", value: 7102)]
        let logs = motors.enumerated().map { index, item in
            log("flight-\(index)", messages: [message(item, text: "<signal>")], motor: item)
        }
        let snapshot = FleetSnapshot(schemaVersion: 1, generatedAt: "today", sourceFolders: [], importStats: .empty, logs: logs)
        let html = ReportRenderer.html(snapshot)
        XCTAssertTrue(html.contains("Relevés moteur · torqeedo_error"))
        for item in motors {
            XCTAssertTrue(html.contains("<strong>\(item.description)</strong><br>&lt;signal&gt;"))
            XCTAssertTrue(html.contains("<small>\(item.description)</small>"))
        }
        let result = try AnalysisService.decode(ReportRenderer.json(snapshot))
        XCTAssertEqual(result.logs.map { $0.messages.first?.motor?.reference }, ["E02", "F02", "G02"])
        XCTAssertEqual(result.logs.map { $0.motorDiagnostics?.faults.first?.motor }, motors)
        XCTAssertEqual(result.logs.first?.messages.first?.text, "<signal>")
        XCTAssertEqual(result.logs.first?.messages.first?.sourceFamily, "Autres")
    }

    func testLegacyFlightWithoutMotorFieldsStillDecodes() throws {
        let previous = log("legacy", messages: [message(nil)])
        let data = try JSONEncoder().encode(previous)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"motor"))
        let result = try JSONDecoder().decode(FlightLog.self, from: data)
        XCTAssertTrue(result.motorSummaries.isEmpty)
        XCTAssertNil(result.motorDiagnostics)
        XCTAssertEqual(result.messages[0].identifiedText, previous.messages[0].text)
    }
}
