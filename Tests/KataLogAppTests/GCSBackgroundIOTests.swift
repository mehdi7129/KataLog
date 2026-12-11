import Foundation
import SQLite3
import Combine
import XCTest
import KataLogCore
@testable import KataLog

@MainActor
final class GCSBackgroundIOTests: XCTestCase {
    func testDestinationGetterUsesSnapshotWhileNewChoiceChecksOffMainActor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-destination-io-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let candidate = root.appendingPathComponent("slow-volume")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        let entered = expectation(description: "Destination metadata read has started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = GCSStore(storageDirectory: root, directoryIssue: { url in
            if url.standardizedFileURL.path == candidate.standardizedFileURL.path {
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return nil
        })
        try await store.flushPersistedStateForMaintenance()
        let original = store.downloadDirectory
        let change = Task { try await store.setDownloadDirectory(candidate) }
        await fulfillment(of: [entered], timeout: 2)
        for _ in 0..<100 { XCTAssertNil(store.downloadDirectoryIssue) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.downloadDirectory, original, "An unverified destination must not be published.")
        release.signal()
        try await change.value
        XCTAssertEqual(store.downloadDirectory.standardizedFileURL.path, candidate.standardizedFileURL.path)
        XCTAssertNil(store.downloadDirectoryIssue)
        try await store.finishTermination()
    }

    func testFirstInteractionWithFiftyThousandPersistedGCSAndUSBJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-first-interaction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 50_000, uuid = "0102030405060708090A0B0C", batch = "synthetic-open"
        let clock = ProcessInfo.processInfo
        for pending in [0, 250, count] {
            let directory = root.appendingPathComponent("gcs-\(pending)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                let repository = try GCSQueueRepository(url: directory.appendingPathComponent("gcs-queue.sqlite"))
                let transfers = (0..<count).map { index in
                    var job = GCSTransfer(droneUUID: uuid, remotePath: "/fs/microsd/log/\(index).ulg",
                        size: 64, host: "127.0.0.1", destination: directory.path)
                    job.batchID = batch
                    if index >= pending {
                        job.state = "complete"
                        job.completedBytes = job.size
                    }
                    return job
                }
                try repository.migrateLegacy(transfers)
            }
            var state = GCSCollectionState(downloadDirectory: directory.path)
            state.allowedUUIDs = [uuid]; state.currentBatchID = batch; state.queueStorageVersion = 1
            state.queuePaused = true; state.reconnect = false
            try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("gcs-settings.json"))
            let start = clock.systemUptime
            var previous = start, firstPulse: TimeInterval?, maximumGap: TimeInterval = 0
            let heartbeat = Task { @MainActor in
                while !Task.isCancelled {
                    let now = clock.systemUptime
                    if firstPulse == nil { firstPulse = now - start }
                    maximumGap = max(maximumGap, now - previous)
                    previous = now
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                }
            }
            let store = await GCSStore.open(in: directory)
            let retryable = store.retryableCount
            let ready = clock.systemUptime
            maximumGap = max(maximumGap, ready - previous)
            heartbeat.cancel(); await heartbeat.value
            let elapsed = (ready - start) * 1000
            XCTAssertLessThan(maximumGap, 0.5, "Opening an existing collection must keep the UI actor responsive.")
            XCTAssertLessThan(firstPulse ?? (ready - start), 0.5)
            XCTAssertTrue(store.countsAreCurrent)
            XCTAssertEqual(retryable, pending)
            XCTAssertTrue(store.isQueuePaused)
            XCTAssertFalse(store.isConnected)
            XCTAssertEqual(store.queue.count, pending + min(count - pending, 200))
            XCTAssertEqual(store.batchProgress.totalCount, count)
            if pending > 0 { XCTAssertEqual(store.queue.first?.remotePath, "/fs/microsd/log/0.ulg") }
            print("GCS_FIRST_INTERACTION jobs=\(count) pending=\(pending) retained=\(store.queue.count) readyMs=\(elapsed) firstPulseMs=\((firstPulse ?? (ready - start)) * 1000) heartbeatMaxMs=\(maximumGap * 1000)")
        }
        let device = try JSONDecoder().decode(USBLogDevice.self, from: Data("""
            {"identity":"uid:0000000000000001","systemID":1,"componentID":1,"label":"Synthetic"}
            """.utf8))
        let logs = try JSONDecoder().decode([USBLogEntry].self, from: JSONSerialization.data(withJSONObject:
            (0..<count).map { ["id": $0, "timeUTC": 1_700_000_000, "size": 64] }))
        var usb = USBCollectionState()
        usb.queue = logs.map { USBLogTransfer(device: device, log: $0, destination: root.path, clientID: "synthetic") }
        usb.queue[count - 1].clientID = "retained"
        let usbURL = root.appendingPathComponent("usb-collection.json")
        try JSONEncoder().encode(usb).write(to: usbURL)
        let usbStart = clock.systemUptime
        var lastPulse = usbStart, largestGap = 0.0, pulses = 0
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                let now = clock.systemUptime
                largestGap = max(largestGap, now - lastPulse)
                lastPulse = now; pulses += 1
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }
        let usbStore = await GCSStore.open(in: root).usb
        XCTAssertEqual(usbStore.pendingCount, count)
        XCTAssertTrue(usbStore.isPaused)
        let usbMilliseconds = (clock.systemUptime - usbStart) * 1000
        let writeStart = clock.systemUptime
        try await usbStore.reconcileClientAttributions(validIDs: ["retained"])
        let end = clock.systemUptime
        let writeMilliseconds = (end - writeStart) * 1000
        largestGap = max(largestGap, end - lastPulse)
        heartbeat.cancel(); await heartbeat.value
        XCTAssertGreaterThan(pulses, 1)
        XCTAssertLessThan(largestGap, 0.5, "USB decoding and publication must leave the UI responsive.")
        let reread = try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: usbURL))
        XCTAssertEqual(reread.queue.count, count)
        XCTAssertTrue(reread.queue.dropLast().allSatisfy { $0.clientID == "" })
        XCTAssertEqual(reread.queue.last?.clientID, "retained")
        let reopened = USBCollectionStore(stateDirectory: root)
        XCTAssertEqual(reopened.queue.map(\.id), usb.queue.map(\.id))
        XCTAssertEqual(reopened.queue.map(\.clientID), reread.queue.map(\.clientID))
        print("COLLECTION_FIRST_INTERACTION jobs=\(count) usbReadMs=\(usbMilliseconds) usbWriteMs=\(writeMilliseconds) heartbeatMaxMs=\(largestGap * 1000)")
    }

    func testLargeQueueStopPersistsWithoutBlockingMainActorAndReopensStopped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-gcs-io-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = "0102030405060708090A0B0C"
        var state = GCSCollectionState(downloadDirectory: root.path)
        state.host = "synthetic-gcs.local"; state.allowedUUIDs = [uuid]
        state.autoImport = false; state.reconnect = false; state.currentBatchID = "large-io"
        state.queue = (0..<50_000).map { index in
            var item = GCSTransfer(droneUUID: uuid, remotePath: "/fixture/\(index).ulg", size: 1024,
                                   host: state.host, destination: root.path)
            item.batchID = "large-io"
            return item
        }
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("gcs-collection.json"))
        let store = GCSStore(storageDirectory: root)
        await store.retryFailed() // Requeue jobs recovered as interrupted; no collector is connected.
        var gaps: [Double] = []
        let heartbeat = Task { @MainActor in
            var previous = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                gaps.append(now - previous); previous = now
            }
        }
        defer { heartbeat.cancel() }
        try await Task.sleep(for: .milliseconds(10))
        let started = ProcessInfo.processInfo.systemUptime
        store.stopCollection()
        try await store.flushPersistedStateForMaintenance()
        try await Task.sleep(for: .milliseconds(10))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        heartbeat.cancel(); await heartbeat.value
        let maximumGap = gaps.max() ?? 0
        print("GCS_REAL_PERSISTENCE jobs=50000 seconds=\(elapsed) heartbeatMaxMs=\(maximumGap * 1000)")
        XCTAssertLessThan(maximumGap, 0.5, "Real queue persistence must leave the UI actor responsive.")
        let repository = try GCSQueueRepository(url: root.appendingPathComponent("gcs-queue.sqlite"), readOnly: true)
        XCTAssertEqual(try repository.transferCount(), 50_000)
        XCTAssertEqual(try repository.retryableCount(authorizedUUIDs: [uuid]), 50_000)
        XCTAssertTrue(try repository.retainedTransfers().allSatisfy { $0.state == "stopped" })
        let reopened = GCSStore(storageDirectory: root)
        XCTAssertTrue(reopened.isQueuePaused)
        XCTAssertEqual(reopened.batchProgress.stoppedCount, 50_000)
    }
    func testQueuedWritesKeepLatestSettingsWhileSQLiteIsLocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-io-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GCSStore(storageDirectory: root)
        try await store.flushPersistedStateForMaintenance()
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("gcs-queue.sqlite").path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        store.autoImport = false
        let started = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(100))
        store.host = "latest.synthetic.local"; store.autoImport = true; store.pauseQueue()
        try await Task.sleep(for: .milliseconds(150))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(sqlite3_exec(connection, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertLessThan(elapsed, 2, "A SQLite writer lock must not delay UI input until the 5 s busy timeout.")
        try await store.waitForPersistence()
        let saved = try JSONDecoder().decode(GCSCollectionState.self, from: Data(contentsOf: root.appendingPathComponent("gcs-settings.json")))
        XCTAssertEqual(saved.host, "latest.synthetic.local")
        XCTAssertTrue(saved.autoImport); XCTAssertEqual(saved.queuePaused, true)
        try await store.finishTermination()
    }

    func testShutdownRefusesFailedSaveAndCanRetryAfterStorageRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-io-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GCSStore(storageDirectory: root)
        try await store.flushPersistedStateForMaintenance()
        let settings = root.appendingPathComponent("gcs-settings.json")
        try FileManager.default.removeItem(at: settings)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
        store.host = "durable.synthetic.local"; store.pauseQueue()
        do { try await store.finishTermination(); XCTFail("Shutdown must not confirm an unpersisted state.") } catch { }
        XCTAssertTrue(store.isQueuePaused)
        store.cancelTermination()
        let uuid = "0102030405060708090A0B0C"
        store.setAllowed(uuid: uuid, allowed: true)
        XCTAssertTrue(store.allowedUUIDs.contains(uuid), "Cancelling quit must restore normal commands while preserving the save error.")
        try FileManager.default.removeItem(at: settings)
        try await store.finishTermination()
        let saved = try JSONDecoder().decode(GCSCollectionState.self, from: Data(contentsOf: settings))
        XCTAssertEqual(saved.host, "durable.synthetic.local"); XCTAssertEqual(saved.queuePaused, true)
    }

}


extension GCSStoreTests {
    func testCollectRevalidatesVanishedDestinationBeforeLaunchingWork() async throws {
        let (store, root) = try fixture(mode: "normal")
        defer { store.stopForTermination(); try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("removable-volume")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await store.setDownloadDirectory(destination)
        try await waitUntil { store.canCollectAll }
        try FileManager.default.removeItem(at: destination)
        XCTAssertNil(store.downloadDirectoryIssue, "Rendering uses the latest completed check, without touching the filesystem.")
        await store.collectAll()
        XCTAssertNotNil(store.downloadDirectoryIssue)
        XCTAssertTrue(store.errorMessage?.contains(destination.path) == true)
        XCTAssertTrue(store.queue.isEmpty)
        XCTAssertFalse(store.isBusy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("trace.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try await store.finishTermination()
    }

    func testRetryWaitsForAdmittedSaveInsteadOfDiscardingTheCommand() async throws {
        try await exerciseRetryDuringAdmittedSave(stopDuringRetry: false)
    }
    func testStopDuringAdmittedSaveWinsOverWaitingRetry() async throws {
        try await exerciseRetryDuringAdmittedSave(stopDuringRetry: true)
    }
    private func exerciseRetryDuringAdmittedSave(stopDuringRetry: Bool) async throws {
        var state = GCSCollectionState(downloadDirectory: "/private/tmp")
        state.allowedUUIDs = [first]; state.autoImport = false
        var job = GCSTransfer(droneUUID: first, remotePath: "/fixture/retry.ulg", size: 64,
                              host: "localhost", destination: "/private/tmp")
        job.state = "interrupted"; state.queue = [job]
        let (store, root) = try fixture(mode: "offline", initialState: state, configure: false)
        defer { store.stopForTermination(); try? FileManager.default.removeItem(at: root) }
        try await store.flushPersistedStateForMaintenance()
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("gcs-queue.sqlite").path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        store.autoImport = true
        let retry = Task { await store.retryFailed() }
        try await Task.sleep(for: .milliseconds(80))
        if stopDuringRetry { store.stopCollection() }
        XCTAssertEqual(sqlite3_exec(connection, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        await retry.value
        if stopDuringRetry {
            XCTAssertFalse(store.queue.first?.isPending == true)
            XCTAssertTrue(store.isQueuePaused, "A later stop must supersede the retry waiting for storage.")
        } else {
            XCTAssertTrue(store.queue.first?.isPending == true,
                          "An admitted settings save may replace the retained array without changing the requested job.")
        }
        try await store.finishTermination()
    }

    func testStopDuringBlockedAdmissionDoesNotStartCollectorAfterWriteCompletes() async throws {
        try await exerciseBlockedAdmission(disconnect: false, selecting: false)
    }
    func testDisconnectDuringBlockedAdmissionDoesNotRestartCollection() async throws {
        try await exerciseBlockedAdmission(disconnect: true, selecting: false)
    }
    func testDisconnectDuringBlockedAdmissionDoesNotRepublishSelection() async throws {
        try await exerciseBlockedAdmission(disconnect: true, selecting: true)
    }
    private func exerciseBlockedAdmission(disconnect: Bool, selecting: Bool) async throws {
        let (store, root) = try fixture(mode: "normal", configure: false)
        defer { store.stopForTermination(); try? FileManager.default.removeItem(at: root) }
        store.host = "localhost"; store.autoImport = false; store.connect()
        try await waitUntil { store.canCollectAll }
        try await store.flushPersistedStateForMaintenance()
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("gcs-queue.sqlite").path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let admission = Task {
            if selecting { await store.selectDrone(first) }
            else { await store.collectAll() }
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(store.isMaintenanceBlocked, "Admission must be waiting on the SQLite writer lock.")
        if disconnect { store.disconnect() } else { store.stopCollection() }
        XCTAssertEqual(sqlite3_exec(connection, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        await admission.value
        try await store.waitForPersistence()
        XCTAssertTrue(store.queue.isEmpty); XCTAssertTrue(store.isQueuePaused)
        if disconnect {
            XCTAssertFalse(store.isConnected)
            XCTAssertNil(store.selectedUUID, "A completed admission cannot undo a later disconnect.")
        }
        XCTAssertFalse(store.isBusy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("trace.jsonl").path))
        let fleet = try JSONDecoder().decode(GCSFleetObservationState.self, from: Data(contentsOf: root.appendingPathComponent("fleet.json")))
        XCTAssertEqual(Set(fleet.drones.filter(\.authorized).map(\.uuid)), store.allowedUUIDs)
        XCTAssertTrue(fleet.drones.allSatisfy { $0.lastSeenAtUTC != nil })
        store.disconnect()
        try await store.finishTermination()
    }

    func testRealProgressAndPersistenceAcrossLargeHistoryKeepMainActorResponsive() async throws {
        try await measureProgressAcrossLargeQueue(queued: false)
    }
    func testRealProgressAndPersistenceWithFiftyThousandPendingJobsKeepMainActorResponsive() async throws {
        try await measureProgressAcrossLargeQueue(queued: true)
    }
    private func measureProgressAcrossLargeQueue(queued: Bool) async throws {
        let offlineUUID = "2122232425262728292A2B2C"
        let (store, root) = try fixture(mode: "phases", configure: false, stateBuilder: { root in
            var state = GCSCollectionState(downloadDirectory: root.path)
            state.host = "localhost"; state.allowedUUIDs = [self.first, self.second, offlineUUID]
            state.autoImport = false; state.reconnect = false; state.currentBatchID = "history"
            state.queue = (0..<50_000).map { index in
                var item = GCSTransfer(droneUUID: queued ? offlineUUID : self.first, remotePath: "/history/\(index).ulg", size: 64,
                    host: "localhost", destination: root.path)
                item.batchID = "history"; item.state = queued ? "interrupted" : "downloaded"; item.completedBytes = queued ? 0 : 64
                return item
            }
            return state
        })
        defer { store.stopForTermination(); try? FileManager.default.removeItem(at: root) }
        try await store.flushPersistedStateForMaintenance()
        if queued {
            await store.retryFailed()
            try await store.waitForPersistence()
            XCTAssertEqual(store.queue.filter(\.isPending).count, 50_000)
        }
        let script = root.appendingPathComponent("collector.py")
        var source = try String(contentsOf: script, encoding: .utf8)
        source = source.replacingOccurrences(of: "    emit('transfer_started',uuid=u,path=p,timeoutSeconds=300)", with: """
            import sqlite3
            lock=sqlite3.connect(root/'gcs-queue.sqlite',timeout=10)
            lock.execute('BEGIN IMMEDIATE')
            emit('transfer_started',uuid=u,path=p,timeoutSeconds=300)
            time.sleep(1.2)
            lock.rollback();lock.close()
        """)
        try source.write(to: script, atomically: true, encoding: .utf8)
        var gaps: [Double] = [], sawDronePhase = false, sawHTTPPhase = false, publications = 0
        let observation = store.$queue.sink { items in
            publications += 1
            sawDronePhase = sawDronePhase || items.suffix(4).contains { $0.phase == "drone" }
            sawHTTPPhase = sawHTTPPhase || items.suffix(4).contains { $0.phase == "http" }
        }
        let heartbeat = Task { @MainActor in
            var previous = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                gaps.append(now - previous); previous = now
            }
        }
        defer { heartbeat.cancel(); observation.cancel() }
        let started = ProcessInfo.processInfo.systemUptime
        store.connect()
        try await waitUntil { store.canCollectAll }
        await store.collectAll()
        try await waitUntil(timeout: 30) { store.batchProgress.completedCount == 4 && !store.isBusy }
        store.disconnect()
        try await store.flushPersistedStateForMaintenance()
        try await Task.sleep(for: .milliseconds(10))
        heartbeat.cancel(); await heartbeat.value
        let elapsed = ProcessInfo.processInfo.systemUptime - started, gap = gaps.max() ?? 0
        print("GCS_REAL_PROGRESS stored=50000 pending=\(queued ? 50000 : 0) jobs=4 sqliteLockSeconds=1.2 seconds=\(elapsed) heartbeatMaxMs=\(gap * 1000) queuePublications=\(publications)")
        XCTAssertTrue(sawDronePhase); XCTAssertTrue(sawHTTPPhase)
        XCTAssertLessThan(gap, 0.5, "Real transfer progress and durable saves must not run SQLite on MainActor.")
        let repository = try GCSQueueRepository(url: root.appendingPathComponent("gcs-queue.sqlite"), readOnly: true)
        XCTAssertEqual(try repository.transferCount(), 50_004)
        let saved = GCSStore(storageDirectory: root)
        XCTAssertEqual(saved.batchProgress.completedCount, 4)
    }
}
