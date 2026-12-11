import CryptoKit
import Foundation
import KataLogCore
import Security

/// Trust is enrolled on this Mac and is deliberately outside the archive's managed state.
struct GCSTransportTrust: Codable, Sendable {
    struct Endpoint: Codable, Sendable {
        var host: String
        var mqttPort: Int
        var httpsPort: Int
        var authorityDER: Data

        var scope: String {
            let fingerprint = SHA256.hash(data: authorityDER).map { String(format: "%02x", $0) }.joined()
            return "\(host)|\(mqttPort)|\(httpsPort)|\(fingerprint)"
        }

        func arguments(for host: String) throws -> [String] {
            guard self.host == GCSTransportTrust.normalized(host),
                  (1...65535).contains(mqttPort), (1...65535).contains(httpsPort),
                  !authorityDER.isEmpty, authorityDER.count <= 32_768 else {
                throw AnalysisError.unavailable("Authentification GCS requise. Choisissez une autorité pour cet hôte.")
            }
            return ["--port", String(mqttPort), "--http-port", String(httpsPort),
                    "--tls-ca-der", authorityDER.base64EncodedString()]
        }
    }

    var required = false
    var endpoint: Endpoint?

    static func normalized(_ host: String) -> String {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { return String(name.dropFirst().dropLast()) }
        return name
    }

    private static func readSmallFile(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 65_536 else {
            throw AnalysisError.unavailable("Le certificat ou la configuration TLS est illisible.")
        }
        let bytes = try handle.read(upToCount: 65_537) ?? Data()
        guard bytes.count == info.st_size else { throw AnalysisError.unavailable("Le fichier TLS a changé pendant la lecture.") }
        return bytes
    }

    init() {}

    static func load(in directory: URL) -> Self {
        do { return try JSONDecoder().decode(Self.self, from: readSmallFile(file(in: directory))) }
        catch let error as POSIXError where error.code == .ENOENT { return Self() }
        catch {
            var blocked = Self()
            blocked.required = true
            return blocked
        }
    }

    private static func file(in directory: URL) -> URL { directory.appendingPathComponent("gcs-local-trust.json") }

    func save(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(in: directory), options: .atomic)
    }

    static func endpoint(certificate: URL, host: String, mqttPort: Int, httpsPort: Int) throws -> Endpoint {
        var data = try readSmallFile(certificate)
        if let pem = String(data: data, encoding: .utf8) {
            let lines = pem.split(whereSeparator: \.isWhitespace).joined()
            let start = "-----BEGINCERTIFICATE-----", end = "-----ENDCERTIFICATE-----"
            guard lines.hasPrefix(start), lines.hasSuffix(end),
                  let der = Data(base64Encoded: String(lines.dropFirst(start.count).dropLast(end.count))) else {
                throw AnalysisError.unavailable("Choisissez un certificat d’autorité X.509 au format PEM ou DER.")
            }
            data = der
        }
        guard let cert = SecCertificateCreateWithData(nil, data as CFData), !normalized(host).isEmpty else {
            throw AnalysisError.unavailable("Saisissez l’hôte TLS et choisissez un certificat X.509 valide.")
        }
        let peer = Endpoint(host: normalized(host), mqttPort: mqttPort, httpsPort: httpsPort,
                            authorityDER: SecCertificateCopyData(cert) as Data)
        _ = try peer.arguments(for: host)
        return peer
    }

    func cacheScope(for host: String) -> String {
        guard let endpoint, endpoint.host == Self.normalized(host) else { return "unconfigured" }
        return endpoint.scope
    }

    func reconcile(_ state: inout GCSCollectionState) {
        state.requireAuthenticatedPeer = required || state.requireAuthenticatedPeer == true
        let scope = state.requireAuthenticatedPeer == true ? cacheScope(for: state.host) : nil
        guard state.authenticatedCacheScope != scope else { return }
        state.currentBatchID = UUID().uuidString
        state.cachedFileCount = 0
        state.destinationPreviewFileCount = nil
        state.expectedInventoryUUIDs = []; state.completedInventoryUUIDs = []; state.inventoryFailures = [:]
        state.authenticatedCacheScope = scope
    }
}
