import Darwin
import CryptoKit
import XCTest
@testable import KataLogCore
@testable import KataLog

@MainActor
final class USBCollectionStoreTests: XCTestCase {
    private let first = "uid:0000000000000001"
    private let second = "uid:0000000000000002"

    private struct Fixture {
        let root: URL
        let store: USBCollectionStore
        // Keep the writer lease alive for every helper spawned by the store.
        let library: LibraryStore
    }

    private func fixture(mode: String = "normal", autoImport: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-usb-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try mode.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let collector = root.appendingPathComponent("usb_fixture.py")
        try #"""
import hashlib,json,os,pathlib,signal,sys,time
root=pathlib.Path(__file__).parent
mode=(root/'mode').read_text()
def arg(name): return sys.argv[sys.argv.index(name)+1]
def emit(event,**fields): print(json.dumps(dict(event=event,**fields)),flush=True)
if sys.argv[1]=='ports':
    emit('ports',ports=[dict(path='/dev/cu.synthetic-A',label='Synthetic A'),dict(path='/dev/cu.synthetic-B',label='Synthetic B')])
elif sys.argv[1]=='inventory':
    identity='uid:0000000000000001' if arg('--device').endswith('-A') else 'uid:0000000000000002'
    emit('usb_inventory',device=dict(identity=identity,systemID=1,componentID=1,label='Synthetic autopilot'),
         logs=[dict(id=7,timeUTC=1700000000,size=64),dict(id=8,timeUTC=1700000001,size=64)])
elif sys.argv[1]=='download':
    with (root/'downloads.jsonl').open('a') as trace: trace.write(json.dumps(sys.argv[1:])+'\n')
    if mode=='slow':
        def end(signum,frame):
            time.sleep(.25)
            (root/'closed').write_text('closed')
            raise SystemExit(0)
        signal.signal(signal.SIGTERM,end)
        (root/'active-pid').write_text(str(os.getpid()))
        emit('progress',bytes=1,total=64)
        time.sleep(30)
    emit('progress',bytes=64,total=64)
    if mode=='missing': raise SystemExit(0)
    target=pathlib.Path(arg('--destination'))/(arg('--identity').replace(':','-')+'-'+arg('--log-id')+'.ulg')
    target.write_bytes(b'ULog\x01\x12\x35'+bytes(57))
    emit('downloaded',bytes=63 if mode=='incomplete' else 64,localPath=str(target),sha256=hashlib.sha256(target.read_bytes()).hexdigest())
"""#.write(to: collector, atomically: true, encoding: .utf8)
        let engine = root.appendingPathComponent("failing_engine.py")
        try #"""
import pathlib,sys
(pathlib.Path(__file__).parent/'import-started').write_text('started')
print('Synthetic ULog parser failure',file=sys.stderr)
raise SystemExit(1)
"""#.write(to: engine, atomically: true, encoding: .utf8)
        let library = LibraryStore(storageDirectory: root, engine: engine)
        let store = USBCollectionStore(stateDirectory: root, collector: collector)
        store.attach(library: library, destination: { root }, autoImport: { autoImport })
        XCTAssertFalse(library.isReadOnly)
        return Fixture(root: root, store: store, library: library)
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw NSError(domain: "USBCollectionStoreTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "USB fixture timed out"]) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func inventory(_ store: USBCollectionStore, port: String = "/dev/cu.synthetic-A") async throws {
        try await waitUntil { !store.mutationsBlocked }
        store.port = port
        store.readInventory()
        try await waitUntil { !store.isBusy }
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.hasCurrentInventory)
        XCTAssertEqual(store.logs.count, 2)
    }

    func testClientAttributionIsCapturedPerJobAndReconciledWithoutCurrentSelection() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        var client = "CLIENT-A"
        f.store.attach(library: f.library, destination: { f.root }, autoImport: { false }, clientID: { client })
        f.store.pause()
        try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        client = "CLIENT-B"
        f.store.selection = [8]; await f.store.enqueueSelected()
        XCTAssertEqual(f.store.queue.map(\.clientID), ["CLIENT-A", "CLIENT-B"])
        let saved = USBCollectionStore(stateDirectory: f.root)
        XCTAssertEqual(saved.queue.map(\.clientID), ["CLIENT-A", "CLIENT-B"])
        try await f.store.removeClientAttribution("CLIENT-A")
        XCTAssertEqual(f.store.queue.map(\.clientID), ["", "CLIENT-B"])
        try await f.store.reconcileClientAttributions(validIDs: [])
        XCTAssertEqual(f.store.queue.map(\.clientID), ["", ""])
    }

    func testGCSIntegrationBlocksMaintenanceAndDestinationUntilUSBCloses() async throws {
        let f = try fixture(mode: "slow")
        let gcs = GCSStore(storageDirectory: f.root)
        gcs.usb = f.store
        gcs.autoImport = false
        gcs.attach(library: f.library)
        addTeardownBlock { @MainActor in
            try await gcs.finishTermination()
            try? FileManager.default.removeItem(at: f.root)
        }
        try await waitUntil { !f.store.mutationsBlocked && gcs.downloadDirectoryIssue == nil }
        try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        try await waitUntil { f.store.isBusy && FileManager.default.fileExists(atPath: f.root.appendingPathComponent("active-pid").path) }
        XCTAssertTrue(gcs.isCollectionBusy)
        XCTAssertFalse(gcs.isBusy, "USB activity must not lock independent GCS browsing.")
        XCTAssertTrue(f.library.hasExternalActivity())
        try await waitUntil { gcs.preventsIdleSystemSleep }
        do { try await gcs.setDownloadDirectory(f.root); XCTFail("USB active destination must stay fixed.") }
        catch {}
        do { try await gcs.flushPersistedStateForMaintenance(); XCTFail("Maintenance must wait for USB closure.") }
        catch {}
        try await gcs.finishTermination()
        XCTAssertFalse(f.store.isBusy)
        XCTAssertFalse(gcs.preventsIdleSystemSleep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("closed").path))
        let persisted = USBCollectionStore(stateDirectory: f.root)
        let state = try JSONDecoder().decode(USBCollectionState.self,
            from: Data(contentsOf: f.root.appendingPathComponent("usb-collection.json")))
        XCTAssertEqual(state.queue.first?.state, "interrupted", "Termination must durably drain the final state after closing admission.")
        XCTAssertEqual(persisted.queue.first?.device.identity, first)
    }

    func testIdleQueueFlushesUnderMaintenanceAndClosedAdmissionWithoutAdmittingWork() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause(); try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        var blocked = false
        f.store.attach(library: f.library, destination: { f.root }, autoImport: { false }, admissionBlocked: { blocked })
        f.library.isMaintainingLibrary = true
        defer { f.library.isMaintainingLibrary = false }
        XCTAssertTrue(f.store.mutationsBlocked)
        try await f.store.flushForMaintenance()
        f.library.isMaintainingLibrary = false
        blocked = true
        XCTAssertTrue(f.store.mutationsBlocked)
        f.store.selection = [8]; await f.store.enqueueSelected(); await f.store.resume()
        XCTAssertEqual(f.store.queue.count, 1)
        XCTAssertFalse(f.store.isBusy)
        try await f.store.flushForMaintenance()
        let persisted = USBCollectionStore(stateDirectory: f.root)
        XCTAssertEqual(persisted.queue.map(\.id), f.store.queue.map(\.id))
    }

    func testMaintenanceDrainCannotWriteThroughAReadOnlyLibraryLease() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause(); try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        let path = f.root.appendingPathComponent("usb-collection.json")
        let original = try Data(contentsOf: path)
        let reader = LibraryStore(storageDirectory: f.root, engine: f.root.appendingPathComponent("failing_engine.py"))
        XCTAssertTrue(reader.isReadOnly)
        let readOnlyStore = USBCollectionStore(stateDirectory: f.root)
        readOnlyStore.attach(library: reader, destination: { f.root }, autoImport: { false }, admissionBlocked: { true })
        do { try await readOnlyStore.flushForMaintenance(); XCTFail("Unexpected USB flush") } catch {}
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testLegacyQueueWithoutClientAttributionRemainsExplicitlyUnassigned() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause(); try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        let path = f.root.appendingPathComponent("usb-collection.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var rows = try XCTUnwrap(object["queue"] as? [[String: Any]])
        rows[0].removeValue(forKey: "clientID"); object["queue"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: path, options: .atomic)
        let restored = USBCollectionStore(stateDirectory: f.root)
        XCTAssertNil(restored.queue.first?.clientID)
        XCTAssertTrue(restored.isPaused)
    }

    func testPausedSelectionsKeepDistinctHardwareIdentityAndResumeOnlyCurrentDevice() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause()
        try await inventory(f.store)
        f.store.selection = [7]
        await f.store.enqueueSelected()
        try await inventory(f.store, port: "/dev/cu.synthetic-B")
        f.store.selection = [7]
        await f.store.enqueueSelected()
        // A duplicate selection cannot overwrite or duplicate the queued job.
        f.store.selection = [7]
        await f.store.enqueueSelected()
        XCTAssertEqual(f.store.queue.count, 2)
        XCTAssertTrue(f.store.isPaused)
        XCTAssertEqual(f.store.queue.map(\.device.identity), [first, second])
        XCTAssertEqual(Set(f.store.queue.map(\.id)).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("downloads.jsonl").path))

        let restored = USBCollectionStore(stateDirectory: f.root)
        XCTAssertEqual(restored.queue.map(\.device.identity), [first, second])
        XCTAssertEqual(restored.queue.map(\.destination), [f.root.path, f.root.path])
        XCTAssertTrue(restored.isPaused)
        XCTAssertFalse(restored.hasCurrentInventory)

        await f.store.resume()
        try await waitUntil { !f.store.isBusy && f.store.queue.last?.state == "downloaded" }
        XCTAssertEqual(f.store.queue.first?.state, "queued", "An unattached device must remain queued.")
        let lines = try String(contentsOf: f.root.appendingPathComponent("downloads.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let arguments = try JSONDecoder().decode([String].self, from: Data(try XCTUnwrap(lines.first).utf8))
        let identityIndex = try XCTUnwrap(arguments.firstIndex(of: "--identity"))
        XCTAssertEqual(arguments[identityIndex + 1], second)
        let portIndex = try XCTUnwrap(arguments.firstIndex(of: "--device"))
        XCTAssertEqual(arguments[portIndex + 1], "/dev/cu.synthetic-B")
    }

    func testFinishingFirstDeviceOffersResumeForTheNextDevice() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause()
        try await inventory(f.store)
        f.store.selection = [7]; await f.store.enqueueSelected()
        try await inventory(f.store, port: "/dev/cu.synthetic-B")
        f.store.selection = [7]; await f.store.enqueueSelected()

        try await inventory(f.store)
        await f.store.resume()
        try await waitUntil { !f.store.isBusy && f.store.queue.first?.state == "downloaded" }
        XCTAssertEqual(f.store.queue.last?.state, "queued")
        XCTAssertTrue(f.store.isPaused, "Finishing A must offer Reprendre cet appareil for the next controller.")
        XCTAssertEqual(f.store.pendingCount, 1)

        try await inventory(f.store, port: "/dev/cu.synthetic-B")
        XCTAssertTrue(f.store.isPaused)
        XCTAssertFalse(f.store.isBusy, "Reading B must preserve the explicit resume step.")
        await f.store.resume()
        try await waitUntil { !f.store.isBusy && f.store.queue.allSatisfy { $0.state == "downloaded" } }
        XCTAssertEqual(f.store.pendingCount, 0)
        let lines = try String(contentsOf: f.root.appendingPathComponent("downloads.jsonl"), encoding: .utf8).split(separator: "\n")
        let calls = try lines.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
        XCTAssertEqual(calls.count, 2)
        let identities = try calls.map { arguments in
            arguments[try XCTUnwrap(arguments.firstIndex(of: "--identity")) + 1]
        }
        let ports = try calls.map { arguments in
            arguments[try XCTUnwrap(arguments.firstIndex(of: "--device")) + 1]
        }
        XCTAssertEqual(identities, [first, second])
        XCTAssertEqual(ports, ["/dev/cu.synthetic-A", "/dev/cu.synthetic-B"])
    }

    func testChangingPortOrBaudInvalidatesPermissionToEnqueueOldInventory() async throws {
        let f = try fixture()
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        f.store.pause()
        try await inventory(f.store)
        f.store.selection = [7]
        f.store.port = "/dev/cu.synthetic-B"
        XCTAssertFalse(f.store.canAdd)
        await f.store.enqueueSelected()
        XCTAssertTrue(f.store.queue.isEmpty)
        f.store.port = "/dev/cu.synthetic-A"
        f.store.baud = 921600
        XCTAssertFalse(f.store.canAdd)
        await f.store.enqueueSelected()
        XCTAssertTrue(f.store.queue.isEmpty)
    }

    func testStopKeepsBusyUntilCollectorHasClosedAndPreservesInterruptedJob() async throws {
        let f = try fixture(mode: "slow")
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        f.store.selection = [7]
        await f.store.enqueueSelected()
        let pidFile = f.root.appendingPathComponent("active-pid")
        try await waitUntil { FileManager.default.fileExists(atPath: pidFile.path) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        f.store.selection = [8]
        XCTAssertTrue(f.store.canAdd, "The current inventory can add another log while its first log downloads.")
        await f.store.enqueueSelected()
        XCTAssertEqual(f.store.queue.map(\.log.id), [7, 8])
        XCTAssertEqual(f.store.queue.first?.state, "downloading")
        XCTAssertEqual(f.store.queue.last?.state, "queued")
        f.store.stop()
        XCTAssertTrue(f.store.isBusy, "The serial owner is still shutting down.")
        do { try await f.store.flushForMaintenance(); XCTFail("Unexpected USB flush") } catch {}
        try await waitUntil(timeout: 3) { !f.store.isBusy }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("closed").path))
        XCTAssertEqual(kill(pid, 0), -1, "A new inventory must never overlap the previous helper process.")
        XCTAssertEqual(errno, ESRCH)
        XCTAssertEqual(f.store.queue.first?.state, "interrupted")
        XCTAssertTrue(f.store.isPaused)
        let restored = USBCollectionStore(stateDirectory: f.root)
        XCTAssertEqual(restored.queue.first?.state, "interrupted")
        XCTAssertEqual(restored.queue.last?.state, "queued")
        XCTAssertEqual(restored.queue.first?.device.identity, first)
    }

    func testCorruptQueueIsReportedAndNeverOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("katalog-usb-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("usb-collection.json"), original = Data("{truncated".utf8)
        try original.write(to: state)
        let store = USBCollectionStore(stateDirectory: root)
        XCTAssertTrue(store.mutationsBlocked)
        XCTAssertNotNil(store.errorMessage)
        await store.resume(); store.refreshPorts(); await store.enqueueSelected()
        do { try await store.flushForMaintenance(); XCTFail("Unexpected USB flush") } catch {}
        XCTAssertEqual(try Data(contentsOf: state), original)
    }

    func testProgressWithoutVerifiedCompletionIsNeverImported() async throws {
        for mode in ["missing", "incomplete"] {
            let f = try fixture(mode: mode, autoImport: true)
            defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
            try await inventory(f.store)
            f.store.selection = [7]
            await f.store.enqueueSelected()
            try await waitUntil { !f.store.isBusy && f.store.queue.first?.state == "failed" }
            XCTAssertTrue(f.store.isPaused)
            XCTAssertNil(f.store.queue.first?.sha256)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("import-started").path))
        }
    }

    private func verifiedCheckpoint(_ f: Fixture) async throws -> (USBLogTransfer, LibraryStore, URL, URL, Data) {
        let device = try XCTUnwrap(f.store.device)
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = f.root.appendingPathComponent("real-analysis")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("verified.ulg")
        let fixtureProcess = Process()
        fixtureProcess.executableURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["KATALOG_TEST_PYTHON"]))
        fixtureProcess.arguments = ["-B", "-c", """
            import sys
            from pathlib import Path
            sys.path.insert(0,sys.argv[1])
            from fixture_ulog import synthetic_ulog
            Path(sys.argv[2]).write_bytes(synthetic_ulog(samples=3))
            """, sourceRoot.appendingPathComponent("Tests").path, source.path]
        try fixtureProcess.run()
        ProcessLifetime.wait(for: fixtureProcess)
        XCTAssertEqual(fixtureProcess.terminationStatus, 0)
        let bytes = try Data(contentsOf: source)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let engine = sourceRoot.appendingPathComponent("Sources/KataLog/Resources/analyzer.py")
        let library = LibraryStore(storageDirectory: root, engine: engine, pagedNavigation: true)
        try await waitUntil { library.commandCapabilities.canMaintain() }
        let beta = try await library.clients.create(name: "Bêta")
        let log = try JSONDecoder().decode(USBLogEntry.self, from: Data("""
            {"id":7,"timeUTC":1700000000,"size":\(bytes.count)}
            """.utf8))
        var transfer = USBLogTransfer(device: device, log: log, destination: root.path, clientID: beta.id)
        transfer.state = "downloaded"; transfer.bytes = Int64(bytes.count); transfer.analysisPending = true
        transfer.localPath = source.path; transfer.sha256 = hash
        return (transfer, library, engine, source, bytes)
    }

    func testLegacyExplicitAnalysisAndMissingAnalyzedCopy() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        let (job, library, engine, source, bytes) = try await verifiedCheckpoint(f)
        var legacy = job
        legacy.analysisPending = nil
        legacy.clientID = nil
        let root = library.storageDirectory, checkpoint = root.appendingPathComponent("usb-collection.json")
        var state = USBCollectionState(); state.queue = [legacy]
        try JSONEncoder().encode(state).write(to: checkpoint)
        let store = USBCollectionStore(stateDirectory: root)
        store.attach(library: library, destination: { root }, autoImport: { true }, clientID: { job.clientID ?? "" })
        XCTAssertFalse(store.canResume, "Historical copy-only decisions must remain idle.")
        var availability = await USBLocalCopy.inspect(legacy)
        XCTAssertEqual(availability, .verified)
        try FileManager.default.removeItem(at: source)
        availability = await USBLocalCopy.inspect(legacy)
        XCTAssertEqual(availability, .unavailable)
        await store.analyzeCopy(id: job.id)
        XCTAssertNil(store.queue[0].analysisPending)
        try bytes.write(to: source)
        await store.analyzeCopy(id: job.id)
        await store.waitUntilIdle()
        let saved = try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: checkpoint))
        XCTAssertEqual(saved.queue[0].state, "complete", store.errorMessage ?? "")
        XCTAssertNil(saved.queue[0].clientID)
        let hash = try XCTUnwrap(job.sha256)
        // Indexing saves a summary. Opening the detail once saves that
        // analysis too; the library can later serve both without the ULog.
        let detail = try await FlightDetailLoader.read(logID: hash, library: library)
        try FileManager.default.removeItem(at: source)
        availability = await USBLocalCopy.inspect(saved.queue[0])
        XCTAssertEqual(availability, .unavailable)
        let summary = try await AnalysisService.snapshot(database: library.databaseURL, engine: engine, readOnly: true)
        XCTAssertEqual(summary.logs.map(\.id), [hash])
        let flight = try await FlightDetailLoader.read(logID: hash, library: library)
        XCTAssertEqual(flight.id, detail.id)
        XCTAssertTrue((flight.clientID ?? "").isEmpty)
    }

    func testInterruptedUSBRecoveryReconcilesOnlyReservedDirectoriesUnderWriterLease() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        let device = try XCTUnwrap(f.store.device), log = try XCTUnwrap(f.store.logs.first)
        let bytes = Data(repeating: 97, count: Int(log.size))
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let previous = f.root.appendingPathComponent("disconnected.ulg").path
        let modes = ["reserved", "partial", "fully-staged", "published"]
        var input = USBCollectionState()
        var paths: [URL] = []
        for mode in modes {
            var job = USBLogTransfer(device: device, log: log, destination: f.root.path, clientID: mode)
            job.sha256 = hash; job.bytes = 3; job.state = "interrupted"; job.analysisPending = true
            job.localPath = previous; job.pendingRecovery = .init(job)
            let file = try USBLocalCopy.recoveryFile(for: job, in: f.root)
            job.localPath = file.path; job.bytes = log.size
            paths.append(file); input.queue.append(job)
            if mode != "reserved" {
                let dir = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                if mode == "published" { try bytes.write(to: file) }
                else {
                    let part = dir.appendingPathComponent("receiving.part")
                    try (mode == "partial" ? bytes.prefix(6) : bytes).write(to: part)
                }
            }
        }
        let foreign = f.root.appendingPathComponent("restored-ulogs-00000000000000000000000000000000")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        try bytes.write(to: foreign.appendingPathComponent(hash + ".ulg"))
        try bytes.write(to: foreign.appendingPathComponent("receiving.part"))
        let checkpoint = f.root.appendingPathComponent("usb-collection.json")
        let original = try JSONEncoder().encode(input)
        try original.write(to: checkpoint)
        let reader = LibraryStore(storageDirectory: f.root, engine: f.root.appendingPathComponent("failing_engine.py"))
        XCTAssertTrue(reader.isReadOnly)
        let readOnlyStore = USBCollectionStore(stateDirectory: f.root)
        readOnlyStore.attach(library: reader, destination: { f.root }, autoImport: { false })
        await readOnlyStore.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: checkpoint), original)
        // A complete private prefix may be temporarily unreadable after a crash.
        // Keep its durable ownership until its digest can actually be checked.
        let staged = paths[2].deletingLastPathComponent().appendingPathComponent("receiving.part")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: staged.path)
        let blocked = USBCollectionStore(stateDirectory: f.root)
        blocked.attach(library: f.library, destination: { f.root }, autoImport: { false })
        await blocked.waitUntilIdle()
        XCTAssertNotNil(blocked.errorMessage)
        let pending = try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: checkpoint)).queue[2]
        XCTAssertEqual(pending.id, input.queue[2].id)
        XCTAssertEqual(pending.pendingRecovery?.token, input.queue[2].pendingRecovery?.token)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        let store = USBCollectionStore(stateDirectory: f.root)
        store.attach(library: f.library, destination: { f.root }, autoImport: { false })
        await store.waitUntilIdle()
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.isPaused); XCTAssertFalse(store.isBusy)
        let restored = try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: checkpoint))
        XCTAssertEqual(restored.queue.map(\.id), input.queue.map(\.id))
        XCTAssertEqual(restored.queue.map(\.clientID), modes)
        for (index, job) in restored.queue.enumerated() {
            XCTAssertNil(job.pendingRecovery)
            XCTAssertEqual(job.analysisPending, true); XCTAssertEqual(job.state, "interrupted")
            if index < 2 {
                XCTAssertEqual(job.bytes, 3); XCTAssertEqual(job.localPath, previous)
                XCTAssertFalse(FileManager.default.fileExists(atPath: paths[index].deletingLastPathComponent().path))
            } else {
                XCTAssertEqual(job.bytes, log.size); XCTAssertEqual(job.localPath, paths[index].path)
                XCTAssertEqual(try Data(contentsOf: paths[index]), bytes)
            }
        }
        XCTAssertEqual(try Data(contentsOf: foreign.appendingPathComponent(hash + ".ulg")), bytes)
        XCTAssertEqual(try Data(contentsOf: foreign.appendingPathComponent("receiving.part")), bytes)
    }

    func testReassociatedExternalCopySurvivesFullBackupBeforeCanonicalImport() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        let (original, _, engine, source, bytes) = try await verifiedCheckpoint(f)
        let destination = f.root.appendingPathComponent("original-destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var job = USBLogTransfer(device: original.device, log: original.log, destination: destination.path, clientID: original.clientID)
        job.state = "interrupted"; job.sha256 = original.sha256; job.analysisPending = true; job.bytes = 3
        job.localPath = destination.appendingPathComponent("missing.ulg").path
        var state = USBCollectionState(); state.queue = [job]
        try JSONEncoder().encode(state).write(to: f.root.appendingPathComponent("usb-collection.json"))
        let store = USBCollectionStore(stateDirectory: f.root)
        // This analyzer refuses every scan before creating a canonical row.
        store.attach(library: f.library, destination: { destination }, autoImport: { false })
        await store.analyzeCopy(id: job.id, at: source)
        await store.waitUntilIdle()
        XCTAssertEqual(store.queue[0].state, "failed")
        XCTAssertEqual(store.queue[0].analysisPending, true)
        try FileManager.default.removeItem(at: source)
        let archive = f.root.appendingPathComponent("recovered.zip")
        _ = try await LibraryStorageService.backup(library: f.root, destination: archive, includeULog: true, engine: engine)
        let target = f.root.appendingPathComponent("fresh", isDirectory: true)
        _ = try await LibraryStorageService.restore(archive: archive, library: target, engine: engine)
        let reopened = USBCollectionStore(stateDirectory: target)
        let restored = try XCTUnwrap(reopened.queue.first)
        XCTAssertEqual(reopened.queue.count, 1); XCTAssertEqual(restored.id, job.id)
        XCTAssertEqual(restored.clientID, job.clientID); XCTAssertEqual(restored.destination, destination.path)
        XCTAssertEqual(restored.device.identity, job.device.identity)
        XCTAssertEqual(restored.analysisPending, true); XCTAssertEqual(restored.sha256, job.sha256)
        let copied = URL(fileURLWithPath: try XCTUnwrap(restored.localPath))
        XCTAssertEqual(copied.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path,
                       target.resolvingSymlinksInPath().path)
        XCTAssertTrue(copied.deletingLastPathComponent().lastPathComponent.hasPrefix("restored-ulogs-"))
        XCTAssertEqual(try Data(contentsOf: copied), bytes)
    }

    func testReselectingPendingLogPrioritizesItsExistingJobAndKeepsPause() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store, port: "/dev/cu.synthetic-B")
        let otherDevice = try XCTUnwrap(f.store.device)
        try await inventory(f.store)
        let log = try XCTUnwrap(f.store.logs.first)
        let device = try XCTUnwrap(f.store.device)
        let data = Data([85, 76, 111, 103, 1, 18, 53] + Array(repeating: 0, count: 57))
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var state = USBCollectionState()
        for source in [otherDevice, device] {
            var job = USBLogTransfer(device: source, log: log, destination: f.root.path, clientID: source.identity)
            job.state = "failed"; job.sha256 = expected; job.analysisPending = true
            job.localPath = f.root.appendingPathComponent("missing").path
            state.queue.append(job)
        }
        let checkpoint = f.root.appendingPathComponent("usb-collection.json")
        try JSONEncoder().encode(state).write(to: checkpoint)
        let store = USBCollectionStore(stateDirectory: f.root, collector: f.root.appendingPathComponent("usb_fixture.py"))
        store.attach(library: f.library, destination: { f.root }, autoImport: { false })
        try await inventory(store)
        store.selection = [log.id]; await store.enqueueSelected()
        XCTAssertEqual(store.queue.map(\.id), state.queue.map(\.id))
        XCTAssertTrue(store.isPaused)
        XCTAssertFalse(store.isBusy)
        await store.resume(); await store.waitUntilIdle()
        XCTAssertEqual(store.queue[0].state, "queued")
        // The fake analyzer deliberately fails, after the reselected controller's download.
        XCTAssertEqual(store.queue[1].state, "failed")
        XCTAssertEqual(store.queue[1].analysisPending, true)
        XCTAssertEqual(store.queue[1].sha256, expected)
        let calls = try String(contentsOf: f.root.appendingPathComponent("downloads.jsonl"), encoding: .utf8)
        XCTAssertTrue(calls.contains(device.identity))
        XCTAssertFalse(calls.contains(otherDevice.identity))
    }

    func testMissingPendingCopyRepairsSameJobAfterWrongDeviceChangedBytesAndRestart() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        let (job, library, engine, source, bytes) = try await verifiedCheckpoint(f)
        let root = library.storageDirectory, checkpoint = root.appendingPathComponent("usb-collection.json")
        var state = USBCollectionState(); state.queue = [job]
        try JSONEncoder().encode(state).write(to: checkpoint)
        let original = root.appendingPathComponent("simulated-sd")
        try FileManager.default.moveItem(at: source, to: original)
        let script = root.appendingPathComponent("collector.py")
        try #"""
import hashlib,json,pathlib,sys,time
base=pathlib.Path(__file__).parent
job=json.loads((base/'usb-collection.json').read_text())['queue'][0]
def arg(name): return sys.argv[sys.argv.index(name)+1]
if sys.argv[1]=='inventory':
    dev=job['device'].copy()
    if arg('--device')=='wrong': dev['identity']='uid:0000000000000002'
    print(json.dumps(dict(event='usb_inventory',device=dev,logs=[job['log']])),flush=True)
else:
    assert arg('--identity') == job['device']['identity']
    assert arg('--expected-sha256') == job['sha256']
    with (base/'calls').open('a') as calls: calls.write('download\n')
    if (base/'stall').exists():
        (base/'started').touch()
        time.sleep(30)
    data=(base/'simulated-sd').read_bytes()
    if not (base/'changed').exists(): pathlib.Path(job['localPath']).write_bytes(data)
    else: data=data[:-1]+bytes([data[-1]^1])
    print(json.dumps(dict(event='downloaded',bytes=len(data),localPath=job['localPath'],sha256=hashlib.sha256(data).hexdigest())),flush=True)
"""#.write(to: script, atomically: true, encoding: .utf8)
        func reopen() -> USBCollectionStore {
            let store = USBCollectionStore(stateDirectory: root, collector: script)
            store.attach(library: library, destination: { root }, autoImport: { false }, clientID: { "CHANGED" })
            return store
        }
        func connect(_ store: USBCollectionStore, _ port: String) async {
            store.port = port; store.readInventory(); await store.waitUntilIdle()
            XCTAssertTrue(store.hasCurrentInventory)
        }
        func verifyIdentity(_ state: USBCollectionState) {
            XCTAssertEqual(state.queue.count, 1)
            let row = state.queue[0]
            XCTAssertEqual(row.id, job.id); XCTAssertEqual(row.device, job.device)
            XCTAssertEqual(row.log, job.log); XCTAssertEqual(row.destination, job.destination)
            XCTAssertEqual(row.sha256, job.sha256); XCTAssertEqual(row.clientID, job.clientID)
        }
        func read() throws -> USBCollectionState {
            try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: checkpoint))
        }
        let store = reopen()
        await connect(store, "wrong")
        await store.resume(); await store.waitUntilIdle()
        XCTAssertEqual(store.queue[0].state, "failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("calls").path))
        await connect(store, "correct")
        store.selection = [job.log.id]; await store.enqueueSelected()
        let changed = root.appendingPathComponent("changed")
        try Data().write(to: changed)
        await store.resume(); await store.waitUntilIdle()
        verifyIdentity(try read())
        XCTAssertEqual(store.queue[0].state, "failed"); XCTAssertEqual(store.queue[0].analysisPending, true)
        XCTAssertTrue(store.queue[0].error?.contains("SHA historique") == true)
        try FileManager.default.removeItem(at: changed)
        let stall = root.appendingPathComponent("stall")
        try Data().write(to: stall)
        await store.resume()
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("started").path) }
        verifyIdentity(try read()); XCTAssertEqual(try read().queue[0].analysisPending, true)
        store.stop(); await store.waitUntilIdle()
        XCTAssertEqual(try read().queue[0].state, "interrupted")
        try FileManager.default.removeItem(at: stall)
        let restarted = reopen()
        XCTAssertTrue(restarted.isPaused)
        await connect(restarted, "correct")
        await restarted.resume(); await restarted.waitUntilIdle()
        let saved = try read()
        verifyIdentity(saved); XCTAssertEqual(saved.queue[0].state, "complete", restarted.errorMessage ?? "")
        XCTAssertEqual(saved.queue[0].analysisPending, false)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        let flight = try await AnalysisService.detail(logID: try XCTUnwrap(job.sha256), database: library.databaseURL, engine: engine)
        XCTAssertEqual(flight.clientID, job.clientID)
    }

    func testRestartAnalyzesVerifiedUSBCheckpointWithoutOpeningDevice() async throws {
        let f = try fixture(autoImport: false)
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        let (transfer, library, engine, source, bytes) = try await verifiedCheckpoint(f)
        let root = library.storageDirectory
        let hash = try XCTUnwrap(transfer.sha256)
        var state = USBCollectionState(); state.queue = [transfer]
        let checkpoint = root.appendingPathComponent("usb-collection.json")
        try JSONEncoder().encode(state).write(to: checkpoint)
        let reopened = USBCollectionStore(stateDirectory: root, collector: root.appendingPathComponent("absent-collector.py"))
        reopened.attach(library: library, destination: { root }, autoImport: { false })
        XCTAssertFalse(reopened.hasCurrentInventory)
        XCTAssertTrue(reopened.isPaused)
        XCTAssertTrue(reopened.canResume)
        await reopened.resume()
        try await waitUntil { !reopened.isBusy }
        let persisted = try JSONDecoder().decode(USBCollectionState.self, from: Data(contentsOf: checkpoint))
        XCTAssertEqual(persisted.queue.first?.state, "complete", reopened.errorMessage ?? "")
        XCTAssertEqual(persisted.queue.first?.analysisPending, false)
        XCTAssertEqual(persisted.queue.first?.sha256, hash)
        let flight = try await AnalysisService.detail(logID: hash, database: library.databaseURL, engine: engine)
        XCTAssertEqual(flight.clientID, transfer.clientID)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testImportFailurePreservesVerifiedLocalCopyWithoutReportingSuccess() async throws {
        let f = try fixture(autoImport: true)
        defer { f.store.stop(); try? FileManager.default.removeItem(at: f.root) }
        try await inventory(f.store)
        f.store.selection = [7]
        await f.store.enqueueSelected()
        try await waitUntil { !f.store.isBusy && f.store.queue.first?.state == "failed" }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("import-started").path))
        let transfer = try XCTUnwrap(f.store.queue.first)
        XCTAssertNotNil(transfer.sha256)
        XCTAssertEqual(transfer.bytes, 64)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(transfer.localPath)))
        XCTAssertFalse(transfer.isSuccessful)
        XCTAssertTrue(f.store.isPaused)
    }
}
