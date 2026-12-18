import XCTest
@testable import KataLogCore

final class GCSProcessTests: XCTestCase {
    func testNamingUsesTheActiveLibraryOnlyForDownloads() async throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent("Bibliothèque \(UUID())")
        let lease = try LibraryWriterLease(directory: library)
        defer { withExtendedLifetime(lease) {}; try? FileManager.default.removeItem(at: library) }
        let file = library.appendingPathComponent("collector.py")
        try """
        import json, sys
        print(json.dumps({"event": "args", "message": "|".join(sys.argv[1:])}))
        """.write(to: file, atomically: true, encoding: .utf8)
        for command in ["download", "inventory", "discover", "ports"] {
            var messages = [String]()
            for try await event in GCSProcessService.events(script: file, arguments: [command], writerLibrary: library) {
                if let message = event.message { messages.append(message) }
            }
            XCTAssertEqual(messages, [command == "download" ? "download|--naming-library|" + library.path : command])
        }
    }

    func testLocalFilenameSurvivesPersistenceWithoutChangingTheSource() throws {
        let source = "/log/sess100/log101.ulg"
        var gcs = GCSTransfer(droneUUID: "0123456789AB0123456789AB", remotePath: source,
                              size: 100, host: "gcs.invalid", destination: "/collection")
        let device = USBLogDevice(identity: "uid:0123456789ABCDEF", systemID: 1, componentID: 1, label: "USB")
        var usb = USBLogTransfer(device: device, log: USBLogEntry(id: 1, timeUTC: 12, size: 100), destination: "/collection")
        XCTAssertEqual(gcs.localFilename, "log101.ulg")
        XCTAssertEqual(usb.localFilename, usb.log.filename)
        let local = "AQUA_3__2024-02-29__23_59_59.ulg"
        gcs.localPath = "/collection/uuid/sess100/" + local
        usb.localPath = "/collection/usb/" + local
        let persisted = try JSONDecoder().decode(GCSTransfer.self, from: JSONEncoder().encode(gcs))
        XCTAssertEqual(persisted.localFilename, local)
        XCTAssertEqual(persisted.filename, "log101.ulg")
        XCTAssertEqual(persisted.remotePath, source)
        XCTAssertEqual(usb.localFilename, local)
    }

    func testEventsArriveBeforeLongLivedCollectorExits() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gcs-stream-\(UUID().uuidString).py")
        try "import time\nprint('{\"event\":\"connection\",\"connected\":true}', flush=True)\ntime.sleep(5)\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let start = Date()
        let consumer = Task {
            for try await event in GCSProcessService.events(script: file, arguments: []) {
                if event.event == "connection" { return event.connected }
            }
            return false
        }
        let connected = try await consumer.value
        consumer.cancel()
        XCTAssertEqual(connected, true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "A live event must not wait for EOF or a full pipe buffer.")
    }

    func testStructuredCollectorFailureSurvivesProcessExit() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gcs-error-\(UUID().uuidString).py")
        try "import sys\nprint('{\"event\":\"error\",\"message\":\"Taille du log modifiee\"}', flush=True)\nsys.exit(1)\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            for try await _ in GCSProcessService.events(script: file, arguments: []) {}
            XCTFail("Expected collector failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Taille du log modifiee")) }
    }
}
