import CryptoKit
import Darwin
import Foundation

public struct USBSerialPort: Codable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let label: String
}

public struct USBLogDevice: Codable, Equatable, Sendable {
    public let identity: String
    public let systemID: Int
    public let componentID: Int
    public let label: String
}

public struct USBLogEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let timeUTC: Int64
    public let size: Int64
    public var filename: String { "log-\(id)-\(timeUTC).ulg" }
}

public struct USBLogTransfer: Codable, Identifiable, Sendable {
    public var id = UUID().uuidString
    public let device: USBLogDevice
    public let log: USBLogEntry
    public let destination: String
    /// Captured at enqueue; absent legacy attribution means unassigned, never the current UI client.
    public var clientID: String?
    public var state = "queued"
    public var bytes: Int64 = 0
    public var localPath: String?
    public var localFilename: String { localPath.map { ($0 as NSString).lastPathComponent } ?? log.filename }
    public var sha256: String?
    public var error: String?
    /// A verified copy still needs analysis, even after unplugging the device.
    public var analysisPending: Bool?
    public struct PendingRecovery: Codable, Sendable {
        public let token: UUID
        public let previousPath: String?
        public let previousBytes: Int64
        public init(_ job: USBLogTransfer) {
            token = UUID()
            previousPath = job.localPath
            previousBytes = job.bytes
        }
    }
    public var pendingRecovery: PendingRecovery?
    public init(device: USBLogDevice, log: USBLogEntry, destination: String, clientID: String? = nil) {
        self.device = device; self.log = log; self.destination = destination; self.clientID = clientID
    }
    public var isActive: Bool { state == "downloading" || state == "importing" }
    public var isSuccessful: Bool { state == "complete" || (state == "downloaded" && analysisPending != true) }
    public var progress: Double { log.size > 0 ? min(1, max(0, Double(bytes) / Double(log.size))) : 0 }
}

public struct USBCollectionState: Codable, Sendable {
    public var schemaVersion = 1
    public var queue: [USBLogTransfer] = []
    public init() {}
}

/// On-demand verification for one visible or selected job. The queue never
/// opens thousands of collection files during startup.
public enum USBLocalCopy: Sendable {
    case unavailable, changed, verified

    public static func inspect(_ job: USBLogTransfer) async -> Self {
        (try? verify(job, path: job.localPath)) ?? .unavailable
    }

    /// Keep a re-associated ULog in the library's existing managed recovery
    /// layout. Full backups can include this file before analysis is committed.
    public static func recoveryFile(for job: USBLogTransfer, in library: URL) throws -> URL {
        guard let recovery = job.pendingRecovery else { throw AnalysisError.engine("Transaction USB absente.") }
        guard let hash = job.sha256, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw AnalysisError.engine("Empreinte historique USB invalide.")
        }
        let token = recovery.token.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        // The storage helper anchors managed sources to Path(library).resolve().
        // Persist the same physical root when the caller used /var or an alias.
        guard let physicalRoot = realpath(library.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(physicalRoot) }
        let root = URL(fileURLWithPath: String(cString: physicalRoot), isDirectory: true)
        let directory = root.appendingPathComponent("restored-ulogs-" + token, isDirectory: true)
        return directory.appendingPathComponent(hash + ".ulg")
    }

    public static func recover(_ job: USBLogTransfer, from source: URL, in library: URL) async throws -> URL {
        let file = try recoveryFile(for: job, in: library)
        let directory = file.deletingLastPathComponent()
        guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temporary = directory.appendingPathComponent("receiving.part")
        do {
            let fd = Darwin.open(temporary.path, O_EXCL | O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? writer.close() }
            guard try verify(job, path: source.path, writingTo: writer) == .verified else {
                throw AnalysisError.engine("Copie USB indisponible ou différente du SHA historique.")
            }
            try Task.checkCancellation()
            try writer.synchronize()
            guard renamex_np(temporary.path, file.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return file
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            _ = rmdir(directory.path)
            throw error
        }
    }

    /// Only inspect the random directory reserved in this generation's durable
    /// job checkpoint. Published files from other transactions are never swept.
    public static func reconcile(_ job: USBLogTransfer, in library: URL) async throws -> URL? {
        let file = try recoveryFile(for: job, in: library)
        guard job.localPath == file.path else { throw AnalysisError.engine("Chemin de récupération USB incohérent.") }
        let directory = file.deletingLastPathComponent()
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw AnalysisError.engine("Dossier de récupération USB invalide.") }
        if lstat(file.path, &info) == 0 {
            guard try verify(job, path: file.path) == .verified else {
                throw AnalysisError.engine("Copie de récupération USB modifiée.")
            }
            return file
        }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let part = directory.appendingPathComponent("receiving.part")
        if lstat(part.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw AnalysisError.engine("Fichier de travail USB invalide.") }
            switch try verify(job, path: part.path) {
            case .unavailable:
                throw AnalysisError.engine("Le fichier de travail USB est indisponible. Rétablissez son accès puis reprenez la récupération.")
            case .verified:
                guard renamex_np(part.path, file.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return file
            case .changed:
                guard unlink(part.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        } else if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = rmdir(directory.path)
        return nil
    }

    private static func verify(_ job: USBLogTransfer, path: String?, writingTo writer: FileHandle? = nil) throws -> Self {
        guard let location = path, let expected = job.sha256 else { return .unavailable }
        var info = stat()
        guard lstat(location, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return .unavailable }
        let descriptor = Darwin.open(location, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return .unavailable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return .unavailable }
        guard info.st_size == job.log.size else { return .changed }
        var digest = SHA256(), size: Int64 = 0
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            size += Int64(chunk.count)
            guard size <= job.log.size else { return .changed }
            digest.update(data: chunk)
            try writer?.write(contentsOf: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        return size == job.log.size && actual == expected ? .verified : .changed
    }
}
