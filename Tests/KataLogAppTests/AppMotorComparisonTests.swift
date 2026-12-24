import XCTest
@testable import KataLog
@testable import KataLogCore

@MainActor
final class AppMotorComparisonTests: XCTestCase {
    private func series(_ index: Int, instance: Int = 0) -> TelemetrySeries {
        let field = "esc[\(index)].esc_rpm"
        let key = "esc_status[\(instance)]." + field
        let motor = MotorReference(reference: "J\(10 + index)", index: index, node: 43 + index,
                                   function: 101 + index, parameterValue: 7410 + index, reason: nil)
        let points = [TelemetryPoint(timeSeconds: 1, value: -11, segment: 0),
                      TelemetryPoint(timeSeconds: 1.245002, value: Double(index * 42), segment: 0),
                      TelemetryPoint(timeSeconds: 8, value: -99, segment: 1)]
        return TelemetrySeries(key: key, label: "Régime · J\(10 + index)", unit: "tr/min", source: key,
                               originalSampleCount: 3, points: points, topic: "esc_status", field: field, instance: instance,
                               scale: 1, interpolation: "linear", validSampleCount: 3, displayedPointCount: 3,
                               segmentCount: 2, motor: motor, sampleToleranceSeconds: 0.18)
    }

    private func syntheticResponse(_ id: String, _ request: TelemetryRequest) -> TelemetryResponse {
        let curves = (request.motorIndices ?? []).map { index in
            var result = series(index, instance: request.instance)
            result.windowFrom = request.timeFrom; result.windowTo = request.timeTo
            return result
        }
        return TelemetryResponse(seriesVersion: 1, logID: id, series: curves, missingFields: [],
                                 pointBudget: request.budget, displayedPointCount: 3 * curves.count)
    }

    private func settle(_ store: FlightStudyStore) async throws {
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(store.isLoading)
    }

    func testChannelsAndPrioritiesAreScopedToOneInstance() throws {
        func field(_ i: Int, _ instance: Int, extractable: Bool = true) -> TelemetryField {
            let trace = series(i, instance: instance)
            return TelemetryField(key: trace.key, topic: "esc_status", instance: instance, field: "esc[\(i)].esc_rpm",
                                  type: "int32", sampleCount: 3, numeric: true, extractable: extractable, rawUnit: "RPM",
                                  unit: "tr/min", scale: 1, unitSource: nil, unitStatus: "reference", sentinelPolicy: nil,
                                  interpolation: "linear", motor: trace.motor)
        }
        var fields = (0...4).map { field($0, 2) }
        fields += [field(5, 2, extractable: false), field(1, 2), field(1, 7)]
        let channels = RPMChannel.channels(in: fields.reversed())
        XCTAssertEqual(channels.map(\.index), [0, 1, 2, 3, 4, 1])
        XCTAssertEqual(channels.map(\.instance), [2, 2, 2, 2, 2, 7])
        let initial = MotorSelection(channels: channels, saved: nil)
        XCTAssertEqual(initial.indices, [0, 1, 2, 3])
        XCTAssertEqual(initial.toggling(4), initial.indices)
        XCTAssertEqual(initial.toggling(1), [0, 2, 3])
        let saved = TelemetryRequest(motorIndices: [0, 3], instance: 2)
        let restored = MotorSelection(channels: channels, saved: saved)
        XCTAssertEqual(restored.indices, [0, 3])
        XCTAssertEqual(restored.toggling(1), [0, 1, 3])
        let targeted = MotorSelection(channels: channels, saved: saved, target: channels.last)
        XCTAssertEqual(targeted.instance, 7)
        XCTAssertEqual(targeted.indices, [1])
        XCTAssertEqual(targeted.toggling(1), [1])
        XCTAssertEqual(MotorSelection(channels: channels, saved: TelemetryRequest(motorIndices: [2], instance: 9)), initial)
        XCTAssertNil(RPMChannel.matching(try XCTUnwrap(channels.last?.motor), in: channels))
        XCTAssertEqual(RPMChannel.matching(try XCTUnwrap(channels.first?.motor), in: channels)?.name, "J10")
        XCTAssertTrue(MotorSelection(channels: [], saved: saved).indices.isEmpty)
    }

    func testLegacySlotsRequirePresenceEvidenceButMissingReferencesRemainSelectable() throws {
        let slots = (0..<8).map { i in
            TelemetryField(key: "esc_status[0].esc[\(i)].esc_rpm", topic: "esc_status", instance: 0,
                           field: "esc[\(i)].esc_rpm", type: "int32", sampleCount: 25, numeric: true,
                           extractable: true, rawUnit: "", unit: "", scale: 1, unitSource: nil,
                           unitStatus: "unknown", sentinelPolicy: nil, interpolation: "step")
        }
        XCTAssertTrue(slots.allSatisfy(RPMChannel.unverified))
        XCTAssertTrue(RPMChannel.channels(in: slots).isEmpty)
        var refreshed = slots
        for i in refreshed.indices {
            refreshed[i].extractable = i < 4
            refreshed[i].motor = MotorReference(reference: nil, index: i, node: nil,
                                                function: nil, parameterValue: nil, reason: "missingID")
        }
        XCTAssertFalse(refreshed.contains(where: RPMChannel.unverified))
        let channels = RPMChannel.channels(in: refreshed)
        XCTAssertEqual(channels.map(\.index), [0, 1, 2, 3])
        XCTAssertTrue(channels.allSatisfy { $0.reference == nil && $0.label.contains("indéterminée") })
        refreshed[0].motor = refreshed[1].motor
        XCTAssertTrue(RPMChannel.unverified(refreshed[0]))
        XCTAssertEqual(RPMChannel.channels(in: refreshed).map(\.index), [1, 2, 3])
    }

    func testClockNeverExtrapolatesOrBridgesSegmentsAndHandlesDuplicateTimes() throws {
        let first = series(0)
        var second = series(3)
        second.points.append(.init(timeSeconds: 1, value: 345, segment: 2))
        let timeline = MotorTimeline([first, second])
        XCTAssertEqual(timeline.times, [1, 1.245002, 8])
        XCTAssertEqual(timeline.snapped(1.2), 1.245002)
        for gap in [0.999, 1.246, 5, 7.999, 8.001] { XCTAssertEqual(timeline.snapped(gap), gap) }
        XCTAssertNil(timeline.trace(3)?.samples[1])
        XCTAssertNil(FlightStudyPresentation.sample(at: 1, in: second))
        XCTAssertEqual(timeline.trace(0)?.samples[1.245002], 0)
        XCTAssertEqual(timeline.trace(3)?.samples[1.245002], 126)
        XCTAssertEqual(timeline.trace(0)?.isolated.count, 1)
        XCTAssertNotEqual(timeline.traces[0].plot[0].segmentKey, timeline.traces[1].plot[0].segmentKey)
        XCTAssertNotEqual(timeline.traces[0].plot[1].segmentKey, timeline.traces[0].plot[2].segmentKey)
        XCTAssertGreaterThanOrEqual(timeline.scale, 345)
        XCTAssertEqual(timeline.step(from: nil, forward: true), 1)
        XCTAssertEqual(timeline.step(from: 1.245002, forward: false), 1)
        XCTAssertEqual(timeline.step(from: 1, forward: true), 1.245002)
        XCTAssertEqual(timeline.step(from: 5, forward: true), 8)
        XCTAssertEqual(timeline.step(from: 5, forward: false), 1.245002)
        XCTAssertNil(MotorTimeline([]).step(from: nil, forward: false))
        XCTAssertEqual(RPMFormat.seconds(1.245002), "1,245002 s")
        XCTAssertEqual(RPMFormat.clock(3611.9996), "01:00:12,000")
        XCTAssertEqual(RPMFormat.value(-11), "−11")
        XCTAssertEqual(RPMFormat.value(0), "0")
        XCTAssertEqual(RPMFormat.value(1.5), "—")
    }

    func testZoomAndMarkerGroupsKeepExactTimesAndRestartSeparate() {
        let domain = MotorTimeline.domain(request: nil, duration: 30)
        XCTAssertEqual(MotorTimeline.zoom(around: 3, domain: domain, duration: 30, span: 10), 0...10)
        XCTAssertEqual(MotorTimeline.zoom(around: 28, domain: domain, duration: 30, span: 10), 20...30)
        XCTAssertEqual(MotorTimeline.zoom(around: nil, domain: domain, duration: 30, span: 10), 10...20)
        XCTAssertEqual(MotorTimeline.zoom(around: 19, domain: domain, duration: 30, span: 60), domain)
        let events = [1.242789, 1.25, 4].map { t in
            MotorEvent(index: 0, node: 43, code: nil, kind: t == 1.25 ? "restart" : "error",
                       timeSeconds: t, source: "ULog:logging", sourceInstance: nil, messageSeconds: nil,
                       messageSource: nil, text: nil, sampleSeconds: nil, sampleOmitted: false)
        }
        let groups = MotorMarkerGroup.groups(events) { $0 * 16 }
        XCTAssertEqual(groups.map(\.events.count), [2, 1])
        XCTAssertEqual(groups.flatMap(\.events), events)
        XCTAssertTrue(groups[0].events[1].isRestart)
        XCTAssertEqual(MotorMarkerGroup.groups(events) { $0 * 4000 }.count, 3)
    }

    func testPerLogPreferencesSurviveReopeningAndSwitchesWithoutOverwritingOldViews() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("views.json")
        let key = AnalysisService.parserVersion + ":first"
        let old = TelemetryRequest(recipe: "ekf", instance: 1)
        var pair = TelemetryRequest(motorIndices: [3, 0], instance: 2)
        pair.timeFrom = 1; pair.timeTo = 9; pair.focusSeconds = 1.245002
        let views = LibraryViewStore(url: url)
        try views.setStudy(old, for: key)
        XCTAssertThrowsError(try views.setStudy(TelemetryRequest(motorIndices: [0, 0]), for: key))
        XCTAssertEqual(views.state.studyPreferences?[key], old)
        try views.setTheme("dark")
        try views.setStudy(pair, for: key)
        let library = LibraryStore(storageDirectory: dir)
        let reader = FlightStudyStore(library: library)
        XCTAssertEqual(reader.lastRequest(logID: "first"), pair)
        XCTAssertEqual(reader.lastMotors(logID: "first"), pair)
        XCTAssertNil(reader.lastMotors(logID: "next"))
        XCTAssertEqual(library.views.state.studyPreferences?[key], old)
        try library.views.setStudy(TelemetryRequest(), for: key)
        try library.views.setStudy(TelemetryRequest(motorIndices: [1]), for: AnalysisService.parserVersion + ":next")
        let reopened = LibraryViewStore(url: url)
        XCTAssertNil(reopened.errorMessage)
        XCTAssertEqual(reopened.state.theme, "dark")
        XCTAssertEqual(reopened.state.studyPreferences?[key], TelemetryRequest())
        XCTAssertEqual(reopened.state.motorStudies?[key]?.isCurrent, false)
        XCTAssertEqual(reopened.state.motorStudies?[key]?.request, pair)
        XCTAssertEqual(reader.lastRequest(logID: "first"), TelemetryRequest())
        XCTAssertEqual(reader.lastMotors(logID: "first"), pair)
        XCTAssertEqual(reader.lastMotors(logID: "next")?.motorIndices, [1])
    }

    func testCachedTogglesPreserveTimeButZoomAndLogChangeRequireReads() async throws {
        var calls = 0
        var invalid = TelemetryRequest(); invalid.budget = -1
        let store = FlightStudyStore(savedRequest: { _ in invalid }) { id, request in
            calls += 1
            return self.syntheticResponse(id, request)
        }
        XCTAssertNil(store.lastRequest(logID: "first"))
        XCTAssertNotNil(store.preferenceWarning)
        let all = TelemetryRequest(motorIndices: [0, 1, 2, 3])
        store.load(logID: "first", request: all); try await settle(store)
        XCTAssertNil(store.preferenceWarning)
        store.selectedTime = 1.245002
        for bits in 1..<16 {
            let indices = (0..<4).filter { bits & (1 << $0) != 0 }
            var request = TelemetryRequest(motorIndices: indices)
            request.focusSeconds = store.selectedTime
            store.load(logID: "first", request: request)
            XCTAssertFalse(store.isLoading)
            XCTAssertEqual(store.displayedRequest, request)
            XCTAssertEqual(store.selectedTime, 1.245002)
            XCTAssertEqual(store.timeline.traces.map(\.index), indices)
            XCTAssertEqual(store.response?.sourceRequest, all)
        }
        XCTAssertEqual(calls, 1)
        var zoom = TelemetryRequest(motorIndices: [0, 3])
        zoom.timeFrom = 1; zoom.timeTo = 9
        store.load(logID: "first", request: zoom); try await settle(store)
        XCTAssertEqual(calls, 2)
        store.load(logID: "first", request: TelemetryRequest()); try await settle(store)
        XCTAssertEqual(store.lastMotors(logID: "first"), zoom)
        store.prepare(logID: "second")
        XCTAssertNil(store.selectedTime); XCTAssertTrue(store.timeline.times.isEmpty)
        store.load(logID: "second", request: zoom); try await settle(store)
        XCTAssertEqual(calls, 4)
        store.load(logID: "first", request: zoom)
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(store.response?.logID, "first")
    }

    func testRapidSelectionCancellationAndOfflineRetryNeverMixResults() async throws {
        var delayed: CheckedContinuation<TelemetryResponse, Error>?
        var attempts = 0
        let all = TelemetryRequest(motorIndices: [0, 1, 2, 3])
        let pair = TelemetryRequest(motorIndices: [0, 3])
        let store = FlightStudyStore { id, request in
            if request == all { return try await withCheckedThrowingContinuation { delayed = $0 } }
            attempts += 1
            if attempts == 1 { throw AnalysisError.engine("ValueError: Source absente\n") }
            return self.syntheticResponse(id, request)
        }
        store.load(logID: "first", request: all)
        for _ in 0..<100 where delayed == nil { await Task.yield() }
        store.load(logID: "first", request: pair); try await settle(store)
        XCTAssertEqual(store.errorMessage, "Source absente"); XCTAssertNil(store.response)
        store.load(logID: "first", request: pair); try await settle(store)
        try XCTUnwrap(delayed).resume(returning: syntheticResponse("first", all))
        await Task.yield()
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.timeline.traces.map(\.index), [0, 3])
        delayed = nil
        store.load(logID: "first", request: all)
        for _ in 0..<100 where delayed == nil { await Task.yield() }
        store.cancel(showNotice: true)
        try XCTUnwrap(delayed).resume(returning: syntheticResponse("first", all))
        await Task.yield()
        XCTAssertTrue(store.errorMessage?.contains("annulée") == true)
        XCTAssertTrue(store.timeline.times.isEmpty)
        store.load(logID: "first", request: pair)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.timeline.traces.map(\.index), [0, 3])
    }

    func testUnrelatedChannelsFromTheSameLogCannotEnterTheCache() async throws {
        var reads = 0
        let request = TelemetryRequest(motorIndices: [0, 3])
        let store = FlightStudyStore { id, query in
            reads += 1
            return self.syntheticResponse(id, reads == 1 ? TelemetryRequest(motorIndices: [1, 2]) : query)
        }
        store.load(logID: "fixture", request: request); try await settle(store)
        XCTAssertNil(store.response)
        XCTAssertNotNil(store.errorMessage)
        store.load(logID: "fixture", request: request); try await settle(store)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(store.timeline.traces.map(\.index), [0, 3])
    }
}
