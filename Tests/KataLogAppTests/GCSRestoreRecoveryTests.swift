import Foundation
import SQLite3
import XCTest
@testable import KataLog
@testable import KataLogCore

@MainActor
final class GCSRestoreRecoveryTests: XCTestCase {
    private var engine: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/KataLog/Resources/analyzer.py")
    }

    func testNativeWriterWALImageRestoresRawStatesAndRemainsWritable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let queue = source.appendingPathComponent("gcs-queue.sqlite"), archive = root.appendingPathComponent("backup.zip")
        let uuid = "112233445566778899AABBCC"
        let unknown = ["pending", "waiting", "transferring", "verifying", "historique arbitraire"]
        let states = GCSTransferState.allCases.map(\.rawValue) + unknown
        let jobs = states.map { state in
            var job = GCSTransfer(droneUUID: uuid, remotePath: "/logs/" + state + ".ulg",
                                  size: 32, host: "localhost", destination: root.path)
            job.id = state; job.state = state
            return job
        }
        do {
            let repo = try GCSQueueRepository(url: queue)
            try repo.migrateLegacy(jobs)
        }
        _ = try await LibraryStorageService.backup(library: source, destination: archive, includeULog: false, engine: engine)
        // Historical archives contained the checkpointed main file with its WAL
        // header, without sidecars. Retain the real writer's entire file image.
        let historical = root.appendingPathComponent("historical.zip")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["KATALOG_TEST_PYTHON"]))
        build.arguments = ["-B", "-c", """
            import hashlib, json, sys, zipfile
            from pathlib import Path
            queue, archive, historical = map(Path, sys.argv[1:])
            image = queue.read_bytes()
            assert image[18:20] == bytes([2, 2])
            with zipfile.ZipFile(archive) as z:
                contents = {key: z.read(key) for key in z.namelist()}
            key = 'state/gcs-queue.sqlite'
            contents[key] = image
            manifest = json.loads(contents['manifest.json'])
            next(e for e in manifest['files'] if e['name'] == key).update(
                sizeBytes=len(image), sha256=hashlib.sha256(image).hexdigest())
            contents['manifest.json'] = json.dumps(manifest).encode()
            with zipfile.ZipFile(historical, 'w') as z:
                for key, value in contents.items():
                    z.writestr(key, value)
            """, queue.path, archive.path, historical.path]
        try build.run(); build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0)
        _ = try await LibraryStorageService.inspect(archive: historical, engine: engine)
        _ = try await LibraryStorageService.restore(archive: historical, library: target, engine: engine)
        let output = target.appendingPathComponent(queue.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: output)[18..<20], Data([1, 1]))
        var additional = jobs[0]
        additional.id = "new"; additional.state = "complete"
        do {
            let repo = try GCSQueueRepository(url: output)
            let restored = try repo.retainedTransfers()
            let interrupted = Set(["queued", "retrying", "downloading", "importing"])
            let expectedStates = states.map { interrupted.contains($0) ? "interrupted" : $0 }
            XCTAssertEqual(restored.map(\.state), expectedStates.filter { $0 != "dismissed" })
            // Cleared rows must survive archive restore as history without
            // returning to the displayed queue or consuming a retry slot.
            XCTAssertEqual(try states.map { try repo.transfer(id: $0)?.state }, expectedStates)
            XCTAssertEqual(Set(try repo.retryableTransfers(authorizedUUIDs: [uuid]).map(\.id)),
                           interrupted.union(["failed", "interrupted", "stopped"]))
            XCTAssertTrue(try repo.retryableTransfers(authorizedUUIDs: []).isEmpty)
            XCTAssertEqual(try repo.saveTransfers([additional]), 1)
            XCTAssertEqual(try repo.recordCachedFiles(batchID: "batch", identities: ["file"]), 1)
            XCTAssertEqual(try repo.recordCachedFiles(batchID: "batch", identities: ["file"]), 1)
        }
        do {
            let repo = try GCSQueueRepository(url: output)
            additional.state = "stopped"
            XCTAssertEqual(try repo.saveTransfers([additional]), 1)
        }
        let reopened = try GCSQueueRepository(url: output, readOnly: true)
        XCTAssertEqual(try reopened.transferCount(), states.count + 1)
        XCTAssertEqual(try reopened.retainedTransfers().last?.state, "stopped")
    }

    func testRestoreThroughAttachedStorePreservesUnflushedChangesAndReopensWritableQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        let sourceLibrary = LibraryStore(storageDirectory: source, engine: engine)
        let client = try await sourceLibrary.clients.create(name: "Atelier")
        let uuid = "112233445566778899AABBCC"
        var job = GCSTransfer(droneUUID: uuid, remotePath: "/logs/test.ulg", size: 1024,
                              host: "localhost", destination: root.path)
        job.clientID = client.id
        var state = GCSCollectionState(downloadDirectory: root.path)
        state.allowedUUIDs = [uuid]; state.queueStorageVersion = 1; state.queuePaused = true
        for folder in [source, target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: folder.appendingPathComponent("gcs-settings.json"))
            let repository = try GCSQueueRepository(url: folder.appendingPathComponent("gcs-queue.sqlite"))
            try repository.migrateLegacy([job])
        }
        let archive = root.appendingPathComponent("before.zip")
        _ = try await sourceLibrary.backup(to: archive, includeULog: false)
        let queue = target.appendingPathComponent("gcs-queue.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(queue.path, &db), SQLITE_OK)
        let drop = sqlite3_exec(db, "ALTER TABLE transfers DROP COLUMN updated_at", nil, nil, nil)
        sqlite3_close(db)
        XCTAssertEqual(drop, SQLITE_OK)

        let library = LibraryStore(storageDirectory: target, engine: engine)
        let store = GCSStore(storageDirectory: target)
        store.attach(library: library)
        do {
            try await store.flushPersistedStateForMaintenance()
            XCTFail("The incomplete generation must fail an ordinary collection flush.")
        } catch is GCSIncompatibleWriter {}
        store.host = "pending.local"
        let result = try await library.restore(from: archive)
        XCTAssertNotNil(result["recoveryDirectory"]?.stringValue)
        XCTAssertTrue(library.statusMessage?.contains("recovery-pending-gcs") == true)
        XCTAssertEqual(store.queue.map(\.id), [job.id])
        XCTAssertTrue(store.isQueuePaused)
        XCTAssertFalse(store.isConnected)
        let folders = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
        let pending = try XCTUnwrap(folders.first { $0.lastPathComponent.hasPrefix("recovery-pending-gcs-") })
        let snapshot = try JSONDecoder().decode(GCSCollectionState.self,
            from: Data(contentsOf: pending.appendingPathComponent("gcs-collection.json")))
        XCTAssertEqual(snapshot.host, "pending.local")
        XCTAssertEqual(snapshot.queue.map(\.id), [job.id])
        XCTAssertEqual(snapshot.queue.first?.state, "interrupted")
        await store.retryFailed()
        try await store.finishTermination()
        library.prepareForTermination()
        let reopened = try GCSQueueRepository(url: queue)
        let recovered = try XCTUnwrap(reopened.retainedTransfers().first)
        XCTAssertEqual(recovered.id, job.id)
        XCTAssertEqual(recovered.clientID, client.id)
        var newJob = recovered
        newJob.id = UUID().uuidString
        XCTAssertEqual(try reopened.saveTransfers([newJob]), 1)
        newJob.state = "stopped"
        XCTAssertEqual(try reopened.saveTransfers([newJob]), 1)
        let reader = try GCSQueueRepository(url: queue, readOnly: true)
        XCTAssertEqual(try reader.transferCount(), 2)
        XCTAssertEqual(try reader.retainedTransfers().last?.state, "stopped")
    }
}
