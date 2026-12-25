import Combine
import Foundation
import KataLogCore

@MainActor
final class FlightStudyStore: ObservableObject {
    typealias Extractor = @MainActor (String, TelemetryRequest) async throws -> TelemetryResponse
    @Published private(set) var response: TelemetryResponse? {
        didSet { timeline = MotorTimeline(response?.series ?? [], cursor: response?.motorCursor) }
    }
    private(set) var timeline = MotorTimeline([])
    private(set) var displayedRequest: TelemetryRequest?
    private var motorRequests: [String: TelemetryRequest] = [:]
    var motorTarget: MotorTarget?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var preferenceWarning: String?
    @Published private(set) var isExporting = false
    @Published var selectedTime: Double?
    private var token = UUID()
    private var task: Task<Void, Never>?
    private var cache: [(key: String, request: TelemetryRequest, value: TelemetryResponse)] = []
    private weak var library: LibraryStore?
    private let extractor: Extractor?
    private var savedRequest: (@MainActor (String) -> TelemetryRequest?)?
    private var saveRequest: (@MainActor (String, TelemetryRequest) throws -> Void)?
    private var requests: [String: TelemetryRequest] = [:]
    private var currentLogID: String?
    private var pendingKey: String?
    private var exportTask: Task<Void, Error>?
    init(library: LibraryStore) { self.library = library; extractor = nil }
    /// The injected reader permits an anonymous preview and deterministic tests without opening a library.
    init(initialResponse: TelemetryResponse? = nil,
         savedRequest: (@MainActor (String) -> TelemetryRequest?)? = nil,
         saveRequest: (@MainActor (String, TelemetryRequest) throws -> Void)? = nil,
         extractor: @escaping Extractor) {
        self.extractor = extractor; response = initialResponse; currentLogID = initialResponse?.logID
        timeline = MotorTimeline(initialResponse?.series ?? [], cursor: initialResponse?.motorCursor)
        self.savedRequest = savedRequest; self.saveRequest = saveRequest
    }
    private func preferenceKey(_ logID: String) -> String { AnalysisService.parserVersion + ":" + logID }
    private func persisted(_ key: String) -> TelemetryRequest? {
        if let savedRequest { return savedRequest(key) }
        let state = library?.views.state
        if let motor = state?.motorStudies?[key], motor.isCurrent { return motor.request }
        return state?.studyPreferences?[key]
    }
    func lastMotors(logID: String) -> TelemetryRequest? {
        let key = preferenceKey(logID)
        let saved = motorRequests[key] ?? library?.views.state.motorStudies?[key]?.request ?? persisted(key)
        guard let saved, saved.isValid, saved.motorIndices != nil else { return nil }
        return saved
    }
    func lastRequest(logID: String) -> TelemetryRequest? {
        let key = preferenceKey(logID)
        let request = requests[key] ?? persisted(key)
        guard let request else { return nil }
        guard request.isValid else {
            preferenceWarning = "Préférence d’analyse incompatible : la vue utilise une sélection disponible."; return nil
        }
        return request
    }
    private func remember(_ request: TelemetryRequest, logID: String) {
        let key = preferenceKey(logID)
        let previous = persisted(key)
        requests[key] = request
        if request.motorIndices != nil { motorRequests[key] = request }
        preferenceWarning = nil
        guard previous != request else { return }
        do {
            if let saveRequest { try saveRequest(key, request) }
            else if let library { try library.views.setStudy(request, for: key) }
            preferenceWarning = nil
        } catch { preferenceWarning = "Mesures consultables ; préférence non enregistrée : \(error.localizedDescription)" }
    }
    func load(logID: String, request: TelemetryRequest, persist: Bool = true) {
        let key = AnalysisService.parserVersion + ":" + logID + ":" + request.fingerprint
        if isLoading && pendingKey == key { return }
        task?.cancel(); task = nil; token = UUID(); let expected = token
        if currentLogID != logID { selectedTime = nil; currentLogID = logID }
        isLoading = false; pendingKey = nil; errorMessage = nil; response = nil; displayedRequest = nil
        guard request.isValid else { errorMessage = "Fenêtre, recette, instance ou budget de courbes invalide."; return }
        if let selectedTime, (request.timeFrom.map { selectedTime < $0 } ?? false) || (request.timeTo.map { selectedTime > $0 } ?? false) {
            self.selectedTime = nil
        }
        displayedRequest = request
        if let index = cache.lastIndex(where: { $0.key == key }) {
            let cached = cache.remove(at: index); cache.append(cached)
            if persist { remember(request, logID: logID) }
            response = cached.value; return
        }
        if request.motorIndices != nil {
            for index in cache.indices.reversed() where cache[index].value.logID == logID {
                if let subset = cache[index].value.subset(for: request, extractedWith: cache[index].request) {
                    let cached = cache.remove(at: index); cache.append(cached)
                    if persist { remember(request, logID: logID) }
                    response = subset; return
                }
            }
        }
        let reader: Extractor
        if let extractor { reader = extractor }
        else if let library, let engine = library.engineURL {
            let database = library.databaseURL
            reader = { id, query in
                try await TelemetryService.extract(logID: id, request: query, database: database, engine: engine)
            }
        } else { errorMessage = "Moteur d’analyse absent."; return }
        if persist { remember(request, logID: logID) }
        isLoading = true; pendingKey = key; errorMessage = nil; response = nil
        task = Task { [weak self] in
            do {
                let result = try await reader(logID, request)
                guard !Task.isCancelled, let self, token == expected else { return }
                guard result.logID == logID else { throw AnalysisError.engine("Le relevé reçu appartient à un autre log.") }
                if request.motorIndices != nil, !result.matches(logID: logID, request: request) {
                    throw AnalysisError.engine("Les voies reçues ne correspondent pas à la sélection.")
                }
                cache.append((key, request, result)); if cache.count > 12 { cache.removeFirst(cache.count - 12) }
                response = result; isLoading = false; pendingKey = nil; task = nil
            } catch {
                guard !Task.isCancelled, let self, token == expected else { return }
                let reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                errorMessage = String(reason.trimmingPrefix("ValueError: "))
                isLoading = false; pendingKey = nil; task = nil
            }
        }
    }
    func cancel(showNotice: Bool = false) {
        if showNotice, isLoading { errorMessage = "Lecture annulée. Vous pouvez relancer cette sélection." }
        task?.cancel(); task = nil; token = UUID(); isLoading = false; pendingKey = nil
    }
    func prepare(logID: String) {
        guard logID != currentLogID else { return }
        reset()
        currentLogID = logID
    }
    func reset() { cancel(); response = nil; displayedRequest = nil; selectedTime = nil; errorMessage = nil; preferenceWarning = nil; currentLogID = nil }
    func export(log: FlightLog, to destination: URL, html: Bool) async throws {
        guard !isExporting, !isLoading, let response, response.logID == log.id else {
            throw AnalysisError.engine("Attendez la lecture du relevé avant de l’exporter.")
        }
        guard destination.isFileURL else { throw AnalysisError.engine("Choisissez un fichier local pour le relevé.") }
        let snapshot = try TelemetryReport.snapshot(log: log, response: response, request: displayedRequest)
        isExporting = true
        defer { isExporting = false; exportTask = nil }
        let export: Task<Void, Error>
        if let library {
            export = Task { try await library.export(to: destination, html: html, selection: snapshot) }
        } else {
            // The anonymous preview has no library. It keeps the same rendering and atomic publication contract.
            let manifest = ReportScopeManifest.describing(snapshot, mode: .flight, scopeDescription: "Relevé des séries affichées d’un log")
            export = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let data: Data
                if html {
                    let content = ReportRenderer.cancellableHTML(snapshot,
                        manifest: manifest,
                        isCancelled: { Task.isCancelled })
                    try Task.checkCancellation()
                    guard content.utf8.count <= 10 * 1024 * 1024 else {
                        throw AnalysisError.engine("Ce relevé HTML dépasse 10 Mio. Exportez le JSON intégral ; aucun point n’a été supprimé.")
                    }
                    data = Data(content.utf8)
                } else {
                    data = try ReportRenderer.json(snapshot, manifest: manifest)
                }
                try Task.checkCancellation()
                _ = try ReportExportService.publishDocument(data, to: destination, recordedAt: FlightExportMetadata(log).recordedAt)
            }
        }
        exportTask = export
        try await withTaskCancellationHandler { try await export.value } onCancel: { export.cancel() }
    }
    func cancelExport() { exportTask?.cancel() }
}
