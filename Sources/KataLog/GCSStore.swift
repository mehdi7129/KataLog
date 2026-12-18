import AppKit
import Combine
import Foundation
import KataLogCore

private struct GCSTransferSource: Hashable, Sendable {
    let uuid: String
    let path: String
    let size: Int64
    let destination: String
    init(_ item: GCSTransfer) { uuid = item.droneUUID; path = item.remotePath; size = item.size; destination = item.destination }
    init(uuid: String, file: GCSLogFile, destination: String) { self.uuid = uuid; path = file.path; size = file.size; self.destination = destination }
    var cacheIdentity: String { "\(uuid):\(path.utf8.count):\(path):\(size):\(destination)" }
}

/// While a log is open, successive sizes still refer to the same download.
/// Verified files and cache lookups always retain the exact-size identity.
private struct GCSLogLocation: Hashable {
    let uuid: String
    let path: String
    let destination: String
    init(_ item: GCSTransfer) {
        uuid = item.droneUUID; path = item.remotePath; destination = item.destination
    }
}

@MainActor
final class GCSStore: ObservableObject {
    @Published private(set) var collectionClientID: String?
    var collectionClientName: String { library?.clients.scopeLabel(for: collectionClientID ?? "") ?? "Sans client" }
    @Published var host: String {
        didSet {
            if terminationRequested { host = oldValue }
            else if host != oldValue {
                cancelPendingDiscoveryReconnect()
                if requireAuthenticatedPeer && !isApplyingRestoredState &&
                    transportTrust.cacheScope(for: oldValue) != transportTrust.cacheScope(for: host) {
                    clearTransportPreview()
                }
            }
        }
    }
    @Published private(set) var requireAuthenticatedPeer = false
    @Published private(set) var transportTrust = GCSTransportTrust()
    @Published private(set) var isConnected = false
    @Published private(set) var isConnecting = false
    @Published private(set) var isBusy = false { didSet { updateCollectionActivity() } }
    @Published var isQueuePaused = false { didSet { updateCollectionActivity() } }
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published private(set) var drones: [GCSDrone] = []
    @Published private(set) var allowedUUIDs: Set<String> { didSet { refreshQueueCounts() } }
    @Published private(set) var selectedUUID: String?
    @Published private(set) var files: [GCSLogFile] = []
    @Published var selectedFileIDs: Set<String> = []
    @Published private(set) var queue: [GCSTransfer] { didSet { queueRevision &+= 1; updateCollectionActivity() } }
    @Published private(set) var downloadDirectory: URL
    @Published var autoImport: Bool {
        didSet {
            guard !isApplyingRestoredState else { return }
            if isReadOnly || isMaintenanceBlocked || terminationRequested {
                isApplyingRestoredState = true; autoImport = oldValue; isApplyingRestoredState = false
                _ = permitMutation(); return
            }
            persist()
        }
    }
    private var isApplyingRestoredState = false
    private var configurationDirty = false
    private var knownAnalysisHashes: Set<String> = []
    lazy var usb = USBCollectionStore(stateDirectory: stateURL.deletingLastPathComponent())
    private var usbObservation: AnyCancellable?
    var isCollectionBusy: Bool { isBusy || usb.isBusy || usb.pendingWrites > 0 }
    var isInventoryBusy: Bool { inventoryTask != nil }
    private let stateURL: URL
    private let legacyStateURL: URL
    private let queueDatabaseURL: URL
    private var queueRepository: GCSQueueRepository?
    private var repositoryWritable = false
    private lazy var storageIO = GCSStorageIO(database: queueDatabaseURL, settings: stateURL)
    private var attachmentTask: Task<Void, Never>?
    private var persistenceTask: Task<Void, Never>?
    private var persistAgain = false
    private var persistenceError: Error?
    private var configurationRevision: UInt64 = 0
    private var countsTask: Task<Void, Never>?
    private var countsAgain = false
    private var storageGeneration: UInt64 = 0
    @Published private var isStorageTransitioning = false
    private var terminationRequested = false
    private var controlRevision: UInt64 = 0
    private var deferredFleetObservations: [String: GCSDrone] = [:]
    var hasPendingPersistence: Bool { persistenceTask != nil }
    private var hasCompleteInMemoryQueue = true
    private var queueRevision: UInt64 = 0
    private struct CountsSelection: Equatable, Sendable {
        let batchID: String
        let authorizedUUIDs: Set<String>
    }
    private struct CountsSnapshot {
        let selection: CountsSelection
        let queueRevision: UInt64
        let progress: GCSBatchProgress
        let retryable: Int
        let total: Int
    }
    @Published private var countsSnapshot: CountsSnapshot?
    @Published private(set) var countsError: String?
    private var countsSelection: CountsSelection { CountsSelection(batchID: currentBatchID, authorizedUUIDs: allowedUUIDs) }
    private var selectedCounts: CountsSnapshot? { countsSnapshot?.selection == countsSelection ? countsSnapshot : nil }
    var hasQueueCounts: Bool { selectedCounts != nil }
    var countsAreCurrent: Bool { selectedCounts?.queueRevision == queueRevision && countsError == nil }
    /// A background refresh does not erase a valid snapshot of the same batch.
    var hasDisplayableProgress: Bool { hasQueueCounts && countsError == nil }
    var countsReadMessage: String? {
        if countsError != nil {
            return hasQueueCounts ? "Totaux indisponibles · derniers comptes vérifiés affichés." : "Totaux indisponibles · la file complète ne peut pas être lue."
        }
        return hasQueueCounts ? nil : "Actualisation des totaux de collecte…"
    }

    private var queueStorageIssue: String?
    private var dirtyTransferIDs: Set<String> = []
    private var queueSourceIndex: [GCSTransferSource: Int] = [:]
    private var queueIDIndex: [String: Int] = [:]
    private var legacyTransfers: [GCSTransfer] = []
    private let initialDestination: URL?
    private let collectorOverride: URL?
    private let discoveryEvents: (URL, [String]) -> AsyncThrowingStream<GCSCollectorEvent, Error>
    private let snapshotOverride: (() -> FleetSnapshot)?
    private let importOverride: ((URL, String?) async throws -> FleetSnapshot)?
    private let directoryIssueOverride: (@Sendable (URL) -> String?)?
    private weak var library: LibraryStore?
    private var discoveryTask: Task<Void, Never>?
    private var pendingDiscoveryReconnect: (host: String, controlRevision: UInt64)?
    private var inventoryTask: Task<Void, Never>?
    private var transferTasks: [String: Task<Void, Never>] = [:]
    private var analysisTask: Task<Void, Never>?
    private var activeAnalysisID: String?
    // Reserve capacity for both verified files and downloads already in flight.
    // This bounds the analysis backlog without keeping a network slot during parsing.
    let maxBufferedImports = 4
    var activeAnalysisCount: Int { analysisTask == nil ? 0 : 1 }
    var bufferedAnalysisCount: Int { queue.lazy.filter { $0.state == "importing" }.count }
    @Published private(set) var isScanningFleet = false
    @Published private(set) var inventoryErrors: [String] = []
    @Published private(set) var expectedInventoryUUIDs: Set<String> = []
    @Published private(set) var completedInventoryUUIDs: Set<String> = []
    private var inventoryFailures: [String: String] = [:]
    private struct InventoryRetryRequest: Sendable {
        let uuid: String
        let host: String
        let destination: String
        var clientID: String
        let batchID: String
        let controlRevision: UInt64
        var attempts = 0
        var nextRetryAt: Date = .distantPast
    }
    private struct InventoryReadFailure: LocalizedError {
        let underlying: Error
        let retryable: Bool
        var errorDescription: String? { underlying.localizedDescription }
    }
    @Published private var inventoryRetries: [String: InventoryRetryRequest] = [:] {
        didSet { updateCollectionActivity() }
    }
    @Published private var activeInventoryRetryUUID: String?
    private let inventoryRetryClock: () -> Date
    var pendingInventoryRetryCount: Int { inventoryRetries.count }
    var isRetryingInventory: Bool { activeInventoryRetryUUID != nil }
    var inventoryRetryMessage: String? {
        guard !inventoryRetries.isEmpty else { return nil }
        let count = inventoryRetries.count
        let scope = "\(count) inventaire\(count == 1 ? "" : "s")"
        if isQueuePaused { return "Inventaires en pause · \(scope) à reprendre." }
        if isRetryingInventory { return "Nouvelle lecture d’inventaire · \(scope) restant\(count == 1 ? "" : "s")." }
        let available = Set(collectableDrones.map(\.uuid))
        if !isConnected || !inventoryRetries.keys.contains(where: { available.contains($0) }) {
            return "Attente du réseau ou d’un drone disponible · reprise automatique de \(scope)."
        }
        return "Nouvel essai d’inventaire programmé · \(scope) à récupérer."
    }
    @Published private(set) var cachedFileCount = 0
    @Published private(set) var destinationPreviewFileCount: Int?
    private var currentBatchID: String
    private var inventoryBusyUntil: [String: Date] = [:]
    private lazy var fleetObservations = makeFleetObservationStore()
    @Published private(set) var fleetObservationRevision = 0
    private var activeInventoryUUID: String?
    @Published private(set) var maxConcurrentDownloads = GCSQueuePolicy.maxConcurrentDownloads
    @Published private(set) var retryLimit = 0
    private var transferRates = GCSTransferRates()
    private let collectionActivity = GCSCollectionActivity()
    var preventsIdleSystemSleep: Bool { collectionActivity.isActive }
    private func updateCollectionActivity() {
        collectionActivity.update(needed: !terminationRequested && !isReadOnly
            && (isCollectionBusy || (!isQueuePaused && (!inventoryRetries.isEmpty || queue.contains(where: \.isPending)))))
    }
    var transferRateText: String? {
        let now = ProcessInfo.processInfo.systemUptime
        let phases = [("drone", "Drone → GCS"), ("http", "GCS → Mac"), ("direct", "Drone → Mac"),
                      ("verification", "Relecture")]
        let parts: [String] = phases.compactMap { phase, label in
            guard let rate = transferRates.bytesPerSecond(phase: phase, now: now) else { return nil }
            let amount = ByteCountFormatter.string(fromByteCount: Int64(min(Double(Int64.max / 2), rate)), countStyle: .file)
            return "\(label) · \(amount)/s"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    func setConcurrentDownloads(_ value: Int) {
        guard permitMutation() else { return }
        let bounded = min(4, max(1, value))
        guard maxConcurrentDownloads != bounded else { return }
        maxConcurrentDownloads = bounded; persist(); runQueue()
    }
    func setRetryLimit(_ value: Int) {
        guard permitMutation() else { return }
        guard retryLimit != max(0, value) else { return }
        retryLimit = max(0, value)
        if retryLimit > 0 {
            var updated = queue, changed = false
            for index in updated.indices where updated[index].state == "retrying" && updated[index].attemptCount >= retryLimit {
                updated[index].state = "failed"; updated[index].nextRetryAt = nil
                updated[index].error = "Limite de \(retryLimit) tentatives atteinte. Relancez ce fichier pour réessayer."
                dirtyTransferIDs.insert(updated[index].id); changed = true
            }
            if changed { queue = updated; refreshQueueCounts() }
            for request in inventoryRetries.values where request.attempts >= retryLimit && request.uuid != activeInventoryRetryUUID {
                inventoryRetries[request.uuid] = nil
                recordInventory(uuid: request.uuid, error: "Limite de \(retryLimit) tentatives d’inventaire atteinte. Relancez Tout collecter pour réessayer.")
            }
        }
        persist()
    }
    var activeTransferCount: Int { transferTasks.count }
    var retryableCount: Int { selectedCounts?.retryable ?? 0 }
    var isStopping: Bool { queue.contains { (transferTasks[$0.id] != nil || activeAnalysisID == $0.id) && $0.state == "stopped" } }
    var diagnosticJobCount: Int? { countsAreCurrent ? selectedCounts?.total : nil }
    var batchProgress: GCSBatchProgress { selectedCounts?.progress ?? GCSBatchProgress(transfers: []) }

    // Called by model updates, never by SwiftUI getters. A failed read preserves
    // only the last explicit snapshot for this batch and authorized fleet.
    func refreshQueueCounts() {
        guard !isMaintenanceBlocked else { return }
        countsAgain = true
        guard countsTask == nil else { return }
        countsTask = Task { [weak self] in
            guard let self else { return }
            defer { countsTask = nil }
            while countsAgain && !isMaintenanceBlocked {
                countsAgain = false
                let selection = countsSelection, revision = queueRevision, generation = storageGeneration
                let repository = queueRepository, overlay = dirtyTransfers
                let all = repository == nil ? queue : []
                let complete = hasCompleteInMemoryQueue, issue = queueStorageIssue
                do {
                    let result = try await storageIO.perform {
                        if let issue { throw AnalysisError.unavailable(issue) }
                        if let repository { return try repository.counts(batchID: selection.batchID, authorizedUUIDs: selection.authorizedUUIDs, overlay: overlay) }
                        guard complete else { throw AnalysisError.unavailable("La file complète ne peut pas être lue.") }
                        return GCSQueueCounts(progress: GCSBatchProgress(transfers: all.filter { $0.batchID == selection.batchID }),
                            retryable: all.filter { $0.isRetryable && selection.authorizedUUIDs.contains($0.droneUUID) }.count,
                            total: all.count)
                    }
                    guard generation == storageGeneration, !isMaintenanceBlocked else { continue }
                    if selection == countsSelection && revision == queueRevision {
                        countsSnapshot = CountsSnapshot(selection: selection, queueRevision: revision,
                            progress: result.progress, retryable: result.retryable, total: result.total)
                        countsError = nil
                    } else { countsAgain = true }
                } catch {
                    guard generation == storageGeneration, selection == countsSelection else { continue }
                    countsError = error.localizedDescription
                }
            }
        }
    }
    func waitForQueueCounts() async {
        refreshQueueCounts()
        await countsTask?.value
    }
    var collectionFraction: Double { overallFraction(for: batchProgress) }
    func overallFraction(for progress: GCSBatchProgress) -> Double {
        guard hasDisplayableProgress else { return 0 }
        // A new job can invalidate a completed snapshot before SQLite catches up.
        let ceiling = countsAreCurrent && !hasIncompleteInventory ? 1.0 : 0.99
        if progress.totalCount > 0 { return min(ceiling, progress.fraction) }
        let allPreviewFilesPresent = destinationPreviewFileCount.map { $0 > 0 && cachedFileCount == $0 } ?? true
        return cachedFileCount > 0 && allPreviewFilesPresent && !isScanningFleet && !hasIncompleteInventory ? ceiling : 0
    }
    var isReadOnly: Bool { library?.isReadOnly == true }
    var isMaintenanceBlocked: Bool { isReconcilingClients || isStorageTransitioning || startupStorageDeferred || library?.isStartupBlocked == true || library?.isMaintainingLibrary == true }
    /// Discovery is limited to the connected GCS. Explicit bulk collection also
    /// registers its new UUIDs; assigning a stock number is a separate operation.
    var collectableDrones: [GCSDrone] { drones.filter { GCSIdentity.isValid($0.uuid) && $0.isOnline && $0.armed != true } }
    var newCollectableDroneCount: Int { collectableDrones.filter { !allowedUUIDs.contains($0.uuid) }.count }
    var canCollectAll: Bool { !isReadOnly && !isMaintenanceBlocked && queueStorageIssue == nil && downloadDirectoryIssue == nil && isConnected && !isBusy && inventoryRetries.isEmpty && !collectableDrones.isEmpty }
    var hasIncompleteInventory: Bool { !inventoryRetries.isEmpty || !expectedInventoryUUIDs.isSubset(of: completedInventoryUUIDs) || !inventoryFailures.isEmpty }
    var inventoryCoverageLabel: String { "\(completedInventoryUUIDs.intersection(expectedInventoryUUIDs).count) / \(expectedInventoryUUIDs.count) drones recensés" }
    var batchStatusMessage: String {
        if let countsReadMessage { return countsReadMessage }
        let progress = batchProgress
        if !countsAreCurrent && ((progress.totalCount > 0 && progress.completedCount == progress.totalCount)
            || (progress.totalCount == 0 && cachedFileCount > 0)) {
            return "Actualisation des totaux de collecte…"
        }
        if isScanningFleet { return "Lecture des inventaires de la flotte · \(inventoryCoverageLabel)" }
        if let inventoryRetryMessage { return inventoryRetryMessage }
        if isBusy && progress.totalCount == 0 && selectedUUID != nil && files.isEmpty {
            return "Lecture de l’inventaire du drone sélectionné…"
        }
        if hasIncompleteInventory {
            if isQueuePaused && progress.activeCount == 0 { return "Collecte arrêtée · inventaire incomplet · \(inventoryCoverageLabel)" }
            if progress.activeCount > 0 || progress.pendingCount > 0 { return "Collecte en cours · inventaire incomplet · \(inventoryCoverageLabel)" }
            return "Collecte partielle · inventaire incomplet · \(inventoryCoverageLabel)"
        }
        if progress.totalCount == 0, let available = destinationPreviewFileCount, available > 0 {
            let missing = max(0, available - cachedFileCount)
            let scope = completedInventoryUUIDs.sorted().first.map {
                library?.annotations.displayName(forGCSUUID: $0) ?? "Drone \($0.prefix(8))…"
            } ?? "Inventaire vérifié"
            return missing > 0
                ? "\(scope) · \(missing) log\(missing == 1 ? "" : "s") à collecter dans ce dossier · \(cachedFileCount) déjà présent\(cachedFileCount == 1 ? "" : "s")."
                : "\(scope) à jour · \(cachedFileCount) log\(cachedFileCount == 1 ? "" : "s") déjà présent\(cachedFileCount == 1 ? "" : "s") et vérifié\(cachedFileCount == 1 ? "" : "s")."
        }
        if progress.totalCount == 0 && cachedFileCount > 0 { return "À jour · \(cachedFileCount) logs déjà présents et vérifiés." }
        if progress.totalCount == 0 && !expectedInventoryUUIDs.isEmpty { return "Aucun log disponible · inventaire terminé sur \(expectedInventoryUUIDs.count) drone\(expectedInventoryUUIDs.count == 1 ? "" : "s")." }
        if progress.totalCount == 0 { return "Collectez toute la flotte connectée ou sélectionnez les logs d’un drone." }
        if progress.stoppedCount > 0 && progress.activeCount == 0 && progress.pendingCount == 0 { return "Collecte arrêtée · les fichiers déjà vérifiés sont conservés." }
        if progress.completedCount == progress.totalCount {
            return countsAreCurrent ? "Collecte terminée · tous les fichiers ont été vérifiés." : "Actualisation des totaux de collecte…"
        }
        if isQueuePaused { return progress.activeCount == 0 ? "Collecte en pause" : "Pause demandée · les fichiers en cours se terminent" }
        if activeTransferCount == 0 && bufferedAnalysisCount > 0 {
            return "Analyse des fichiers collectés · \(bufferedAnalysisCount) restant\(bufferedAnalysisCount == 1 ? "" : "s")"
        }
        if activeTransferCount == 1, let id = transferTasks.keys.first, let index = queueIDIndex[id],
           queue[index].directRequested == true, queue[index].phase == "verification" {
            let item = queue[index]
            if let fraction = item.phaseProgress, fraction < 1 {
                return "Vérification de \(item.filename) · \(Int(fraction * 100)) % relus sur le drone"
            }
            return "Vérification de \(item.filename) avec le drone…"
        }
        if progress.activeCount > 0 { return "Collecte en cours · jusqu’à \(maxConcurrentDownloads) drones simultanément" }
        if queue.contains(where: { $0.isPending && $0.waitingForSize == true }) {
            return "Enregistrement en cours sur le drone. La taille du log sera vérifiée automatiquement."
        }
        if queue.contains(where: { $0.state == "retrying" }) { return "Nouvel essai automatique programmé pour les transferts interrompus." }
        if progress.pendingCount > 0 { return "En attente d’un drone disponible ou de la fin du transfert GCS précédent." }
        if progress.stoppedCount > 0 { return "Collecte arrêtée · les fichiers déjà vérifiés sont conservés." }
        if progress.failedCount > 0 { return "Collecte terminée avec des erreurs · relancez les fichiers concernés." }
        return "Les fichiers téléchargés sont conservés sur ce Mac."
    }
    private struct DestinationSnapshot {
        let url: URL
        let issue: String?
    }
    @Published private var destinationSnapshot: DestinationSnapshot?
    private var destinationCheckTask: Task<Void, Never>?
    var downloadDirectoryIssue: String? {
        guard let snapshot = destinationSnapshot, snapshot.url == downloadDirectory else {
            return "Vérification du dossier de collecte…"
        }
        return snapshot.issue
    }
    var canStopCollection: Bool { isBusy || !inventoryRetries.isEmpty || queue.contains(where: \.isPending) }
    var hasClearableWork: Bool {
        !inventoryRetries.isEmpty || retryableCount > 0 || queue.contains { $0.isPending || $0.isRetryable }
    }
    var canClearQueue: Bool {
        !isReadOnly && !isMaintenanceBlocked && !terminationRequested && !isBusy && !isScanningFleet &&
            queueStorageIssue == nil && hasClearableWork
    }
    private func updateBusy() { isBusy = inventoryTask != nil || !transferTasks.isEmpty || analysisTask != nil || bufferedAnalysisCount > 0 }
    private func isRemoteBusy(_ uuid: String) -> Bool {
        (inventoryBusyUntil[uuid] ?? .distantPast) > Date() || queue.contains { $0.droneUUID == uuid && ($0.remoteBusyUntil ?? .distantPast) > Date() }
    }
    private var refreshTask: Task<Void, Never>?
    private var termination: AnyCancellable?
    private var reconnect: Bool
    private var pendingAttachmentReconnect = false
    private var connectedHost: String?
    private var lastSave = Date.distantPast
    private let openedAfterRecovery: Bool
    private var startupStorageDeferred = false
    private var isReconcilingClients = false
    private var reconciledClientIDs: Set<String>?

    convenience init(storageDirectory: URL? = nil, collector: URL? = nil,
         snapshot: (() -> FleetSnapshot)? = nil,
         importer: ((URL, String?) async throws -> FleetSnapshot)? = nil,
         directoryIssue: (@Sendable (URL) -> String?)? = nil,
         previewConfiguration: AppPreviewConfiguration = AppPreviewConfiguration(),
         applicationSupportDirectory: URL? = nil,
         inventoryRetryClock: @escaping () -> Date = Date.init,
         discoveryEvents: @escaping (URL, [String]) -> AsyncThrowingStream<GCSCollectorEvent, Error> = { script, arguments in
             GCSProcessService.events(script: script, arguments: arguments)
         }) {
        let base = previewConfiguration.libraryDirectory(storageDirectory: storageDirectory,
                                                        applicationSupportDirectory: applicationSupportDirectory)
        self.init(opening: Self.readOpening(in: base, directoryIssue: directoryIssue, includeUSB: false), collector: collector,
                  snapshot: snapshot, importer: importer, directoryIssue: directoryIssue,
                  inventoryRetryClock: inventoryRetryClock, discoveryEvents: discoveryEvents)
    }

    /// Used by both production workspaces. No actions are exposed until the
    /// immutable startup generation, including its counts, is ready.
    static func open(in directory: URL, afterStartupRecovery: Bool = false) async -> GCSStore {
        let opening = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readOpening(in: directory, directoryIssue: nil, includeUSB: true))
            }
        }
        return GCSStore(opening: opening, openedAfterRecovery: afterStartupRecovery)
    }

    private struct Opening: Sendable {
        let directory: URL
        let initialDestination: URL?
        let deferred: Bool
        var state: GCSCollectionState
        var repository: GCSQueueRepository?
        var migrated = false
        var issue: String?
        var dirtyIDs: Set<String> = []
        var indexes: (sources: [GCSTransferSource: Int], ids: [String: Int]) = ([:], [:])
        var trust = GCSTransportTrust()
        var counts: Result<GCSQueueCounts, Error>?
        var fleet: Result<GCSFleetObservationState, Error>?
        var usb: Result<USBCollectionState?, Error>?
        var destinationIssue: String?
    }

    private nonisolated static func readOpening(in directory: URL, directoryIssue: (@Sendable (URL) -> String?)?,
                                                includeUSB: Bool) -> Opening {
        let files = FileManager.default
        let settings = directory.appendingPathComponent("gcs-settings.json")
        let legacy = directory.appendingPathComponent("gcs-collection.json")
        let database = directory.appendingPathComponent("gcs-queue.sqlite")
        let input = files.fileExists(atPath: settings.path) ? settings : legacy
        let hasSettings = files.fileExists(atPath: input.path)
        let defaultFolder = directory.appendingPathComponent("Collected Logs")
        var result = Opening(directory: directory, initialDestination: hasSettings ? nil : defaultFolder,
            deferred: LibraryStorageService.hasPendingRestore(in: directory),
            state: GCSCollectionState(downloadDirectory: defaultFolder.path))
        guard !result.deferred else {
            // Never interpret a partially installed generation during startup recovery.
            if includeUSB { result.usb = .success(nil) }
            return result
        }
        if hasSettings {
            do {
                let saved = try JSONDecoder().decode(GCSCollectionState.self, from: Data(contentsOf: input))
                guard saved.schemaVersion == 1 else { throw AnalysisError.schema(saved.schemaVersion) }
                if let version = saved.queueStorageVersion, version != 1 { throw AnalysisError.schema(version) }
                result.state = saved
            } catch {
                result.issue = "La file enregistrée n’a pas pu être ouverte. Le fichier original est conservé ; restaurez une sauvegarde avant de collecter."
            }
        }
        result.trust = GCSTransportTrust.load(in: directory)
        result.trust.reconcile(&result.state)
        let batch = result.state.currentBatchID ?? UUID().uuidString
        result.state.currentBatchID = batch
        let allowed = Set(result.state.allowedUUIDs.filter(GCSIdentity.isValid).map { $0.uppercased() })
        result.state.allowedUUIDs = allowed
        if files.fileExists(atPath: database.path) {
            do {
                let repository = try GCSQueueRepository(url: database, readOnly: true)
                result.migrated = try repository.hasMigratedLegacy
                if result.migrated {
                    let recovered = try repository.recoveredQueue(batchID: batch, authorizedUUIDs: allowed)
                    result.state.queue = recovered.transfers
                    result.counts = recovered.counts
                }
                result.repository = repository
            } catch { result.issue = error.localizedDescription }
        } else if result.state.queueStorageVersion != nil {
            result.issue = "La file SQLite enregistrée est absente. Restaurez une sauvegarde avant de relancer la collecte."
        }
        if !result.migrated {
            for index in result.state.queue.indices {
                result.state.queue[index].recoverAfterRelaunch()
                if result.state.queue[index].batchID == nil { result.state.queue[index].batchID = batch }
            }
        }
        let queue = result.state.queue
        let dirty = queue.filter { !$0.isSuccessful }
        result.dirtyIDs = Set(dirty.map(\.id))
        result.indexes = makeQueueIndexes(queue)
        if result.counts == nil {
            result.counts = Result {
                if let repository = result.repository {
                    return try repository.counts(batchID: batch, authorizedUUIDs: allowed, overlay: dirty)
                }
                return GCSQueueCounts(progress: GCSBatchProgress(transfers: queue.filter { $0.batchID == batch }),
                    retryable: queue.filter { $0.isRetryable && allowed.contains($0.droneUUID) }.count, total: queue.count)
            }
        }
        result.fleet = Result { try GCSFleetObservationStore.read(file: directory.appendingPathComponent("fleet.json")) }
        let destination = URL(fileURLWithPath: result.state.downloadDirectory, isDirectory: true)
        result.destinationIssue = directoryIssue.map { $0(destination) } ?? Self.directoryIssue(destination)
        if includeUSB { result.usb = Result { try USBCollectionStore.readSnapshot(stateDirectory: directory) } }
        return result
    }

    private init(opening: Opening, openedAfterRecovery: Bool = false, collector: URL? = nil, snapshot: (() -> FleetSnapshot)? = nil,
                 importer: ((URL, String?) async throws -> FleetSnapshot)? = nil,
                 directoryIssue: (@Sendable (URL) -> String?)? = nil,
                 inventoryRetryClock: @escaping () -> Date = Date.init,
                 discoveryEvents: @escaping (URL, [String]) -> AsyncThrowingStream<GCSCollectorEvent, Error> = { script, arguments in
                     GCSProcessService.events(script: script, arguments: arguments)
                 }) {
        self.inventoryRetryClock = inventoryRetryClock
        self.discoveryEvents = discoveryEvents
        collectorOverride = collector
        snapshotOverride = snapshot
        importOverride = importer
        directoryIssueOverride = directoryIssue
        self.openedAfterRecovery = openedAfterRecovery
        let base = opening.directory, state = opening.state
        startupStorageDeferred = opening.deferred
        stateURL = base.appendingPathComponent("gcs-settings.json")
        legacyStateURL = base.appendingPathComponent("gcs-collection.json")
        queueDatabaseURL = base.appendingPathComponent("gcs-queue.sqlite")
        initialDestination = opening.initialDestination
        queueStorageIssue = opening.issue
        transportTrust = opening.trust
        host = state.host
        collectionClientID = state.collectionClientID
        requireAuthenticatedPeer = state.requireAuthenticatedPeer ?? false
        maxConcurrentDownloads = min(4, max(1, state.concurrentDownloads ?? GCSQueuePolicy.maxConcurrentDownloads))
        retryLimit = max(0, state.retryLimit ?? 0)
        allowedUUIDs = state.allowedUUIDs
        currentBatchID = state.currentBatchID ?? UUID().uuidString
        queueRepository = opening.repository
        hasCompleteInMemoryQueue = opening.repository == nil
        legacyTransfers = opening.migrated ? [] : state.queue
        queue = state.queue
        dirtyTransferIDs = opening.dirtyIDs
        queueIDIndex = opening.indexes.ids
        queueSourceIndex = opening.indexes.sources
        cachedFileCount = state.cachedFileCount ?? 0
        destinationPreviewFileCount = state.destinationPreviewFileCount
        expectedInventoryUUIDs = state.expectedInventoryUUIDs ?? []
        completedInventoryUUIDs = state.completedInventoryUUIDs ?? []
        inventoryFailures = state.inventoryFailures ?? [:]
        inventoryErrors = inventoryFailures.sorted { $0.key < $1.key }.map { "\($0.key.prefix(8))… : \($0.value)" }
        isQueuePaused = openedAfterRecovery || (state.queuePaused ?? false)
        inventoryBusyUntil = state.inventoryBusyUntil ?? [:]
        downloadDirectory = URL(fileURLWithPath: state.downloadDirectory, isDirectory: true)
        autoImport = state.autoImport; reconnect = !openedAfterRecovery && state.reconnect
        errorMessage = opening.issue
        if let initial = opening.usb { usb = USBCollectionStore(stateDirectory: base, initialState: initial) }
        if let fleet = opening.fleet { fleetObservations = makeFleetObservationStore(loaded: fleet) }
        if !startupStorageDeferred {
            destinationSnapshot = DestinationSnapshot(url: downloadDirectory, issue: opening.destinationIssue)
            switch opening.counts {
            case .success(let counts) where opening.issue == nil:
                countsSnapshot = CountsSnapshot(selection: countsSelection, queueRevision: queueRevision,
                    progress: counts.progress, retryable: counts.retryable, total: counts.total)
            case .failure(let error): countsError = opening.issue ?? error.localizedDescription
            default: countsError = opening.issue
            }
        }
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            guard let self, self.library != nil else { return }
            self.stopForTermination()
        }
    }

    func chooseCollectionClient(_ id: String) {
        let isValid = id.isEmpty || library?.clients.profiles.contains(where: { $0.id == id }) == true
        // View synchronization is not a mutation when the destination is unchanged.
        if isValid, (collectionClientID ?? "") == id { return }
        guard permitMutation() else { return }
        guard isValid else {
            errorMessage = "Ce client n’existe plus. Choisissez un destinataire."; return
        }
        collectionClientID = id; persist()
    }

    /// Called while the library owns its maintenance gate. No original is touched.
    func resetForApplication() async throws {
        guard !isCollectionBusy else { throw AnalysisError.engine("Arrêtez la collecte avant la réinitialisation.") }
        await stopDiscoveryForStorageTransition()
        inventoryTask?.cancel(); inventoryTask = nil
        inventoryRetries.removeAll()
        pendingAttachmentReconnect = false; reconnect = false; isQueuePaused = true; configurationDirty = true
        isConnected = false; isConnecting = false; connectedHost = nil
        try await validateResetForApplication()
        await persistenceTask?.value
        storageGeneration &+= 1
        await countsTask?.value
        try await storageIO.close()
        queueRepository = nil; repositoryWritable = false
        let directory = stateURL.deletingLastPathComponent(), names = Self.resetConfigurationNames
        try await storageIO.perform {
            try LibraryStore.removeConfigurationFiles(in: directory, names: names)
        }
        try await loadRestoredCollectionState()
        try await usb.reloadAfterRestore()
        collectionClientID = nil; isQueuePaused = false
        errorMessage = nil; statusMessage = nil; configurationDirty = true
    }

    private static let resetConfigurationNames = ["gcs-settings.json", "gcs-collection.json",
        "gcs-queue.sqlite", "gcs-queue.sqlite-wal", "gcs-queue.sqlite-shm", "fleet.json", "usb-collection.json"]

    private func validateResetForApplication() async throws {
        guard !isCollectionBusy else { throw AnalysisError.engine("Arrêtez la collecte avant la réinitialisation.") }
        let directory = stateURL.deletingLastPathComponent(), names = Self.resetConfigurationNames
        try await storageIO.perform { try LibraryStore.validateConfigurationFiles(in: directory, names: names) }
    }

    func attach(library: LibraryStore) {
        guard self.library == nil else { return }
        self.library = library
        usb.attach(library: library, destination: { [weak self] in self?.downloadDirectory },
                   autoImport: { [weak self] in self?.autoImport ?? true },
                   clientID: { [weak self] in self?.collectionClientID ?? "" },
                   admissionBlocked: { [weak self] in self?.terminationRequested == true || self?.isStorageTransitioning == true })
        usbObservation = usb.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
            Task { @MainActor [weak self] in self?.updateCollectionActivity() }
        }
        updateCollectionActivity()
        library.hasExternalActivity = { [weak self] in self?.isCollectionBusy == true || (self?.pendingInventoryRetryCount ?? 0) > 0 || self?.isReconcilingClients == true || self?.isStorageTransitioning == true }
        library.willMaintainLibrary = { [weak self] in try await self?.flushPersistedStateForMaintenance() }
        library.flushForRestore = { [weak self] in try await self?.flushPersistedStateForMaintenance(preservingIncompatibleQueue: true) }
        library.willRestoreLibrary = { [weak self] in try await self?.preparePersistedStorageForRestore() }
        library.didRestoreLibrary = { [weak self] in try await self?.reloadPersistedStateAfterRestore() }
        library.resetCollectionState = { [weak self] in try await self?.resetForApplication() }
        library.validateCollectionReset = { [weak self] in try await self?.validateResetForApplication() }
        library.clientDidDelete = { [weak self] id in try await self?.removeClientAttribution(id) }
        library.clientProfilesDidLoad = { [weak self] ids in try await self?.reconcileClientAttributions(validIDs: ids) }
        if !library.isStartupBlocked && (startupStorageDeferred || (library.recoveredAtStartup && !openedAfterRecovery)) {
            startupStorageDeferred = true
            attachmentTask = Task { [weak self] in
                guard let self else { return }
                defer { attachmentTask = nil }
                do { try await reloadPersistedStateAfterRestore() }
                catch { errorMessage = error.localizedDescription }
            }
        }
        recordFleetObservations([])
        // A first launch can attach while the index is being prepared. Preserve
        // this pending initialization so the app-owned destination and queue are
        // created after maintenance instead of waiting for a manual connection.
        configurationDirty = true
        if !isReadOnly && !isMaintenanceBlocked { persist() }
        startRefreshLoop()
        pendingAttachmentReconnect = reconnect && !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        reconnectAfterAttachmentIfReady()
        library.clients.reloadIfNeeded(refresh: true)
    }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.refreshQueueCounts()
                self.refreshDestination()
                self.objectWillChange.send() // Availability and retry countdown expire without new packets.
                if (!self.dirtyTransferIDs.isEmpty || self.configurationDirty || self.fleetObservations.pendingState != nil) && !self.isReadOnly && !self.isMaintenanceBlocked { self.persist() }
                self.fleetObservations.flush()
                self.reconnectAfterAttachmentIfReady()
                self.runQueue()
            }
        }
    }
    func cancelTermination() {
        terminationRequested = false
        if library != nil { startRefreshLoop() }
        refreshQueueCounts()
    }
    func waitForStorageLoad() async { await attachmentTask?.value }

    private func reconnectAfterAttachmentIfReady() {
        // Startup index preparation temporarily owns the maintenance gate.
        // Resume discovery once it releases; never resume a stopped transfer.
        guard pendingAttachmentReconnect, !isMaintenanceBlocked else { return }
        pendingAttachmentReconnect = false
        if reconnect { connect() }
    }

    private func removeClientAttribution(_ id: String) async throws {
        guard !isCollectionBusy else { throw AnalysisError.engine("Arrêtez la collecte avant de supprimer ce client.") }
        isReconcilingClients = true
        defer { isReconcilingClients = false }
        try await usb.removeClientAttribution(id)
        await persistenceTask?.value
        if let repository = queueRepository {
            try await storageIO.perform { try repository.removeClientAttribution(id) }
        }
        for index in queue.indices where queue[index].clientID == id {
            queue[index].clientID = nil; dirtyTransferIDs.insert(queue[index].id)
        }
        for uuid in inventoryRetries.keys where inventoryRetries[uuid]?.clientID == id {
            inventoryRetries[uuid]?.clientID = ""
        }
        if collectionClientID == id { collectionClientID = ""; configurationDirty = true }
        try await saveState(duringMaintenance: true)
    }

    private func reconcileClientAttributions(validIDs: Set<String>) async throws {
        guard reconciledClientIDs != validIDs else { return }
        guard !isReadOnly, !isCollectionBusy, !isMaintenanceBlocked else {
            throw AnalysisError.engine("Arrêtez la collecte et attendez la fin de la maintenance avant de recharger les clients.")
        }
        if let queueStorageIssue { throw AnalysisError.engine(queueStorageIssue) }
        isReconcilingClients = true
        defer { isReconcilingClients = false }
        try await usb.reconcileClientAttributions(validIDs: validIDs)
        await persistenceTask?.value
        if !repositoryWritable { try await writeState(duringMaintenance: true) }
        if let repository = queueRepository {
            try await storageIO.perform { try repository.reconcileClientAttributions(validIDs: validIDs) }
        }
        for index in queue.indices {
            if let id = queue[index].clientID, !validIDs.contains(id) {
                queue[index].clientID = nil; dirtyTransferIDs.insert(queue[index].id)
            }
        }
        for uuid in inventoryRetries.keys {
            if let id = inventoryRetries[uuid]?.clientID, !id.isEmpty, !validIDs.contains(id) {
                inventoryRetries[uuid]?.clientID = ""
            }
        }
        if let id = collectionClientID, !id.isEmpty, !validIDs.contains(id) {
            collectionClientID = ""; configurationDirty = true
        }
        // Keep the gate until cleanup is durably saved after all admitted writes.
        try await saveState(duringMaintenance: true)
        reconciledClientIDs = validIDs
    }

    /// The library raises its maintenance gate before awaiting this durable drain.
    @discardableResult
    func flushPersistedStateForMaintenance(preservingIncompatibleQueue: Bool = false) async throws -> URL? {
        guard !isCollectionBusy else { throw AnalysisError.unavailable("Arrêtez la collecte avant l’opération de stockage.") }
        try await usb.flushForMaintenance()
        let previousTransition = isStorageTransitioning
        isStorageTransitioning = true
        defer { if !previousTransition { finishStorageTransition() } }
        var pendingCopy: URL?
        do { try await saveState(duringMaintenance: true) }
        catch is GCSIncompatibleWriter where preservingIncompatibleQueue {
            // The helper preserves the original database, including rows outside
            // the UI window. Preserve also the settings and outstanding in-memory
            // jobs before releasing the old generation for explicit replacement.
            var state = configurationSnapshot()
            state.queue = queue; state.queueStorageVersion = nil
            state.queuePaused = true; state.reconnect = false
            let directory = stateURL.deletingLastPathComponent()
                .appendingPathComponent("recovery-pending-gcs-" + UUID().uuidString)
            let snapshot = state
            pendingCopy = try await storageIO.perform {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                let file = directory.appendingPathComponent("gcs-collection.json")
                try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
                return file
            }
        }
        fleetObservations.flush()
        if let error = fleetObservations.errorMessage { throw AnalysisError.engine(error) }
        return pendingCopy
    }

    /// Restore changes files beneath this store. Reopen handles without reconnecting or starting work.
    func preparePersistedStorageForRestore() async throws {
        guard !isCollectionBusy else { throw AnalysisError.unavailable("Arrêtez la collecte avant de restaurer la bibliothèque.") }
        usb.stop()
        try await disconnectForRestore()
    }

    private func disconnectForRestore() async throws {
        await stopDiscoveryForStorageTransition()
        isConnected = false; isConnecting = false; connectedHost = nil; reconnect = false
        await persistenceTask?.value
        storageGeneration &+= 1
        await countsTask?.value
        try await storageIO.close()
        queueRepository = nil; repositoryWritable = false
        countsSnapshot = nil; hasCompleteInMemoryQueue = false
        invalidateManualInventories()
        refreshQueueCounts()
    }

    /// Restore changes files beneath this store. Reopen handles without reconnecting or starting work.
    func reloadPersistedStateAfterRestore() async throws {
        guard !isReadOnly, !isCollectionBusy else { throw AnalysisError.unavailable("Arrêtez la collecte avant de restaurer la bibliothèque.") }
        try await disconnectForRestore()
        queueStorageIssue = "La file de collecte restaurée n’a pas encore été vérifiée."
        inventoryRetries.removeAll()
        queue = []; rebuildQueueIndexes(); legacyTransfers = []; dirtyTransferIDs = []; configurationDirty = false
        isQueuePaused = true
        defer { refreshQueueCounts() }
        do { try await loadRestoredCollectionState(); startupStorageDeferred = false }
        catch {
            queueRepository = nil; repositoryWritable = false
            queue = []; rebuildQueueIndexes(); legacyTransfers = []; dirtyTransferIDs = []; configurationDirty = false
            queueStorageIssue = "La file de collecte restaurée ne peut pas être lue : \(error.localizedDescription) Reconnectez après avoir restauré une sauvegarde valide ou corrigé les fichiers."
            errorMessage = queueStorageIssue
            try? await usb.reloadAfterRestore()
            throw error
        }
        try await usb.reloadAfterRestore()
    }

    private func loadRestoredCollectionState() async throws {
        directRoutes.removeAll()
        reconciledClientIDs = nil
        drones = []; selectedUUID = nil; files = []; selectedFileIDs = []; knownAnalysisHashes = []
        invalidateManualInventories()
        queueRepository = nil; repositoryWritable = false
        countsSnapshot = nil; hasCompleteInMemoryQueue = true
        let stateURL = stateURL, legacyStateURL = legacyStateURL, queueDatabaseURL = queueDatabaseURL
        let loaded = try await storageIO.perform { () -> (GCSCollectionState, GCSQueueRepository?, Result<GCSFleetObservationState, Error>) in
            let input = FileManager.default.fileExists(atPath: stateURL.path) ? stateURL : legacyStateURL
            var state = GCSCollectionState(downloadDirectory: stateURL.deletingLastPathComponent().appendingPathComponent("Collected Logs").path)
            if FileManager.default.fileExists(atPath: input.path) {
                state = try JSONDecoder().decode(GCSCollectionState.self, from: Data(contentsOf: input))
                guard state.schemaVersion == 1 else { throw AnalysisError.schema(state.schemaVersion) }
                if let version = state.queueStorageVersion, version != 1 { throw AnalysisError.schema(version) }
            }
            var repository: GCSQueueRepository?
            if FileManager.default.fileExists(atPath: queueDatabaseURL.path) {
                repository = try GCSQueueRepository(url: queueDatabaseURL, readOnly: true)
                if try repository?.hasMigratedLegacy == true { state.queue = try repository!.retainedTransfers() }
            } else if state.queueStorageVersion != nil {
                throw AnalysisError.unavailable("La sauvegarde restaurée ne contient pas la file SQLite attendue.")
            }
            let fleet = Result { try GCSFleetObservationStore.read(file: stateURL.deletingLastPathComponent().appendingPathComponent("fleet.json")) }
            return (state, repository, fleet)
        }
        try Task.checkCancellation()
        var state = loaded.0
        transportTrust = GCSTransportTrust.load(in: stateURL.deletingLastPathComponent())
        transportTrust.reconcile(&state)
        queueRepository = loaded.1; hasCompleteInMemoryQueue = loaded.1 == nil
        for index in state.queue.indices { state.queue[index].recoverAfterRelaunch() }
        currentBatchID = state.currentBatchID ?? UUID().uuidString
        for index in state.queue.indices where state.queue[index].batchID == nil { state.queue[index].batchID = currentBatchID }
        legacyTransfers = state.queue
        queue = state.queue; dirtyTransferIDs = Set(queue.map(\.id))
        rebuildQueueIndexes()
        isApplyingRestoredState = true; host = state.host; isApplyingRestoredState = false
        collectionClientID = state.collectionClientID
        requireAuthenticatedPeer = state.requireAuthenticatedPeer ?? false
        maxConcurrentDownloads = min(4, max(1, state.concurrentDownloads ?? GCSQueuePolicy.maxConcurrentDownloads))
        retryLimit = max(0, state.retryLimit ?? 0)
        transferRates = GCSTransferRates()
        allowedUUIDs = Set(state.allowedUUIDs.filter(GCSIdentity.isValid).map { $0.uppercased() })
        fleetObservations = makeFleetObservationStore(loaded: loaded.2)
        fleetObservationRevision = fleetObservations.state.revision
        downloadDirectory = URL(fileURLWithPath: state.downloadDirectory, isDirectory: true)
        destinationSnapshot = nil
        _ = try await destinationIssue(downloadDirectory)
        isApplyingRestoredState = true; autoImport = state.autoImport; isApplyingRestoredState = false
        cachedFileCount = state.cachedFileCount ?? 0
        destinationPreviewFileCount = state.destinationPreviewFileCount
        expectedInventoryUUIDs = state.expectedInventoryUUIDs ?? []; completedInventoryUUIDs = state.completedInventoryUUIDs ?? []
        inventoryFailures = state.inventoryFailures ?? [:]
        inventoryErrors = inventoryFailures.sorted { $0.key < $1.key }.map { "\($0.key.prefix(8))… : \($0.value)" }
        inventoryBusyUntil = state.inventoryBusyUntil ?? [:]
        queueStorageIssue = nil; persistenceError = nil; isQueuePaused = true; configurationDirty = true; errorMessage = nil
        statusMessage = "Collecte restaurée et mise en pause. Reconnectez la GCS pour reprendre explicitement."
        if !isMaintenanceBlocked { try await saveState() }
    }

    private var script: URL? {
        if let collectorOverride { return collectorOverride }
        if let url = Bundle.main.url(forResource: "gcs_collect", withExtension: "py") { return url }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.url(forResource: "gcs_collect", withExtension: "py", subdirectory: "Resources") { return url }
        #endif
        return nil
    }

    private var canEditTrust: Bool {
        permitMutation() && discoveryTask == nil && !isConnected && !isConnecting && !isBusy && !isInventoryBusy
    }

    private func saveTrust(_ policy: GCSTransportTrust) throws {
        try policy.save(in: stateURL.deletingLastPathComponent())
        transportTrust = policy
        requireAuthenticatedPeer = policy.required
        reconnect = false
        controlRevision &+= 1
        pendingAttachmentReconnect = false
        clearTransportPreview()
        errorMessage = nil
        persist()
    }

    private func clearTransportPreview() {
        directRoutes.removeAll()
        inventoryRetries.removeAll()
        invalidateManualInventories()
        selectedFileIDs = []; files = []
        currentBatchID = UUID().uuidString
        cachedFileCount = 0; destinationPreviewFileCount = nil
        expectedInventoryUUIDs = []; completedInventoryUUIDs = []; inventoryFailures = [:]; inventoryErrors = []
        refreshQueueCounts()
    }

    func chooseAuthenticatedGCS(_ required: Bool) {
        guard canEditTrust else { return }
        var policy = transportTrust
        policy.required = required
        do { try saveTrust(policy) } catch { errorMessage = error.localizedDescription }
    }

    func configureTLS(certificate: URL, mqttPort: Int = 1999, httpsPort: Int = 8080) throws {
        guard canEditTrust else { throw AnalysisError.unavailable("Déconnectez la GCS avant de modifier son autorité.") }
        var policy = transportTrust
        policy.required = true
        policy.endpoint = try GCSTransportTrust.endpoint(certificate: certificate, host: host, mqttPort: mqttPort, httpsPort: httpsPort)
        try saveTrust(policy)
    }

    private func transportArguments(for host: String, downloading: Bool = false) throws -> [String] {
        guard requireAuthenticatedPeer else {
            return downloading ? ["--port", "1999", "--http-port", "8080"] : ["--port", "1999"]
        }
        guard let peer = transportTrust.endpoint else {
            throw AnalysisError.unavailable("Authentification GCS requise. Choisissez l’autorité TLS pour cet hôte.")
        }
        return try peer.arguments(for: host)
    }

    func connect() {
        guard permitMutation() else { return }
        let transport: [String]
        do { transport = try transportArguments(for: host) } catch { errorMessage = error.localizedDescription; return }
        pendingAttachmentReconnect = false
        guard discoveryTask == nil || discoveryTask?.isCancelled == true else { return }
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 253,
              value.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]%_").contains($0) }) else {
            errorMessage = "Saisissez l’adresse de la GCS, par exemple gcs.local, sans http:// ni chemin."; return
        }
        guard let script else { errorMessage = "Le collecteur GCS est absent de l’app."; return }
        host = value
        if discoveryTask != nil {
            // Keep the cancelled task as the sole owner until its reader has stopped.
            // Its defer consumes this intent; repeated clicks only replace the same intent.
            pendingDiscoveryReconnect = (value, controlRevision)
            isConnecting = true; errorMessage = nil
            return
        }
        connectedHost = value; isConnecting = true; errorMessage = nil
        reconnect = true; persist()
        library?.diagnostics.record(.gcsConnecting)
        discoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isConnecting = false; self.isConnected = false; self.discoveryTask = nil
                let pending = self.pendingDiscoveryReconnect
                self.pendingDiscoveryReconnect = nil
                if let pending, pending.host == self.host, pending.controlRevision == self.controlRevision,
                   !self.terminationRequested { self.connect() }
            }
            while !Task.isCancelled {
                do {
                    for try await event in self.discoveryEvents(script, ["discover", "--host", value] + transport) {
                        try Task.checkCancellation()
                        switch event.event {
                        case "connection":
                            let previouslyConnected = self.isConnected
                            self.isConnected = event.connected == true; self.isConnecting = !self.isConnected
                            if self.isConnected != previouslyConnected { self.library?.diagnostics.record(self.isConnected ? .gcsConnected : .gcsDisconnected, code: self.isConnected ? .none : .disconnected) }
                            if self.isConnected { self.statusMessage = "GCS connectée · surveillance des drones active"; self.errorMessage = nil }
                        case "drones":
                            let fresh = event.drones ?? []
                            var indexed = Dictionary(self.drones.map { ($0.uuid, $0) }, uniquingKeysWith: { _, b in b })
                            var observed: [GCSDrone] = []
                            for var drone in fresh {
                                if let old = indexed[drone.uuid], let stamp = drone.timeUsec, old.timeUsec == stamp {
                                    drone.lastSeen = old.lastSeen
                                }
                                indexed[drone.uuid] = drone
                                observed.append(drone)
                            }
                            self.drones = indexed.values.filter { self.allowedUUIDs.contains($0.uuid) || Date().timeIntervalSince($0.lastSeen) < 60 }
                                .sorted { $0.uuid < $1.uuid }
                            self.recordFleetObservations(observed)
                            self.runQueue()
                        case "transfer_end":
                            if let uuid = event.uuid, let path = event.path {
                                for i in self.queue.indices where self.queue[i].droneUUID == uuid && self.queue[i].remoteBusyUntil != nil && !self.queue[i].isActive {
                                    let job = self.queue[i]
                                    if path == job.remotePath || (path as NSString).lastPathComponent == "\(uuid)_\(job.filename)" {
                                        self.queue[i].remoteBusyUntil = nil
                                        self.dirtyTransferIDs.insert(self.queue[i].id)
                                        if self.queue[i].state == "retrying" {
                                            self.queue[i].nextRetryAt = min(self.queue[i].nextRetryAt ?? Date(), Date().addingTimeInterval(5))
                                        }
                                    }
                                }
                                self.persist(); self.runQueue()
                            }
                        case "error":
                            self.errorMessage = event.message
                            if self.requireAuthenticatedPeer && event.retryable == false {
                                self.reconnect = false; self.persist()
                                self.statusMessage = "Connexion TLS refusée."
                                return
                            }
                        default: break
                        }
                    }
                } catch is CancellationError { return }
                catch { if !Task.isCancelled { self.library?.diagnostics.record(.gcsDisconnected, code: .connectionUnavailable); self.errorMessage = "Connexion GCS perdue : \(error.localizedDescription)" } }
                if Task.isCancelled { return }
                self.isConnected = false; self.isConnecting = true
                for i in self.drones.indices { self.drones[i].lastSeen = .distantPast }
                self.statusMessage = "GCS indisponible · nouvelle tentative dans 5 secondes"
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func cancelPendingDiscoveryReconnect() {
        guard pendingDiscoveryReconnect != nil else { return }
        pendingDiscoveryReconnect = nil
        isConnecting = false
    }

    /// Join the current owner without changing a later connection intent.
    func waitForDiscoveryTermination() async { await discoveryTask?.value }

    private func stopDiscoveryForStorageTransition() async {
        // Direct restore/reset callers also need the admission gate while the actor yields.
        let previousTransition = isStorageTransitioning
        isStorageTransitioning = true
        defer { if !previousTransition { finishStorageTransition() } }
        pendingAttachmentReconnect = false; reconnect = false
        cancelPendingDiscoveryReconnect()
        discoveryTask?.cancel()
        await waitForDiscoveryTermination()
    }

    func disconnect() {
        guard !isBusy else { pauseQueue(); return }
        controlRevision &+= 1
        cancelPendingDiscoveryReconnect()
        pendingAttachmentReconnect = false
        reconnect = false; isQueuePaused = true
        inventoryRetries.removeAll()
        if let uuid = activeInventoryUUID { inventoryBusyUntil[uuid] = Date().addingTimeInterval(21) }
        discoveryTask?.cancel(); inventoryTask?.cancel()
        isConnected = false; isConnecting = false; connectedHost = nil
        for i in drones.indices { drones[i].lastSeen = .distantPast }
        selectedUUID = nil; files = []; selectedFileIDs = []
        invalidateManualInventories()
        library?.diagnostics.record(.gcsDisconnected)
        statusMessage = "GCS déconnectée"; persist()
    }

    func setAllowed(uuid: String, allowed: Bool) {
        guard permitMutation() else { return }
        guard GCSIdentity.isValid(uuid) else { return }
        if allowed { allowedUUIDs.insert(uuid) }
        else {
            guard !queue.contains(where: { $0.droneUUID == uuid && $0.isActive }) else { return }
            allowedUUIDs.remove(uuid)
            inventoryRetries[uuid] = nil
            for i in queue.indices where queue[i].droneUUID == uuid && queue[i].isPending {
                queue[i].state = "interrupted"; queue[i].error = "Drone retiré de la flotte."
                dirtyTransferIDs.insert(queue[i].id)
            }
            if selectedUUID == uuid {
                if activeInventoryUUID == uuid || readingInventoryUUID == uuid { inventoryTask?.cancel() }
                selectedUUID = nil; files = []; selectedFileIDs = []
            }
        }
        recordFleetObservations(drones)
        persist()
    }

    private func makeFleetObservationStore(loaded: Result<GCSFleetObservationState, Error>? = nil) -> GCSFleetObservationStore {
        GCSFleetObservationStore(file: stateURL.deletingLastPathComponent().appendingPathComponent("fleet.json"), automaticFlush: false, loaded: loaded, canMutate: { [weak self] in
            guard let self else { return false }
            return !self.isReadOnly && !self.isMaintenanceBlocked
        })
    }
    private func recordFleetObservations(_ observed: [GCSDrone]) {
        if isStorageTransitioning {
            for drone in observed { deferredFleetObservations[drone.uuid] = drone }
            return
        }
        fleetObservations.record(observed, authorized: allowedUUIDs)
        fleetObservationRevision = fleetObservations.state.revision
        if let error = fleetObservations.errorMessage { errorMessage = error }
    }

    private func finishStorageTransition() {
        guard isStorageTransitioning else { return }
        isStorageTransitioning = false
        let observed = Array(deferredFleetObservations.values)
        deferredFleetObservations.removeAll()
        if !observed.isEmpty { recordFleetObservations(observed) }
    }

    private func registerFleet(_ drones: [GCSDrone], authorized: Set<String>) async throws {
        let next = try fleetObservations.registrationState(drones, authorized: authorized)
        isStorageTransitioning = true
        defer { finishStorageTransition(); refreshQueueCounts() }
        try await saveState(authorizing: authorized, fleet: next, duringMaintenance: true)
        allowedUUIDs = authorized
    }

    private struct InventoryContext: Hashable {
        let uuid: String
        let host: String
        let destination: String
    }
    private var inventorySnapshots: [InventoryContext: [GCSLogFile]] = [:]
    // Only an explicit manual action in this process can authorize a direct
    // connection. A different gateway or a restored queue cannot supply an IP.
    private var directRoutes: [String: (context: InventoryContext, ip: String)] = [:]

    nonisolated static func validDirectIP(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == value else { return false }
        let hostMask: UInt32
        switch (octets[0], octets[1]) {
        case (10, _): hostMask = 0x00ff_ffff
        case (172, 16...31): hostMask = 0x000f_ffff
        case (192, 168): hostMask = 0x0000_ffff
        default: return false
        }
        let host = octets.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & hostMask
        return host != 0 && host != hostMask
    }

    private func directArguments(for job: GCSTransfer) throws -> [String] {
        guard job.directRequested == true else { return [] }
        guard !requireAuthenticatedPeer, let route = directRoutes[job.id],
              route.context == InventoryContext(uuid: job.droneUUID, host: job.host, destination: job.destination) else {
            throw AnalysisError.unavailable("Pour reprendre en direct, ouvrez « Voir les logs » et indiquez à nouveau l’adresse du drone.")
        }
        return ["--direct-ip", route.ip]
    }
    @Published private var readingInventoryUUID: String?
    var isReadingInventory: Bool { readingInventoryUUID != nil && readingInventoryUUID == selectedUUID }

    private func inventoryContext(for uuid: String) -> InventoryContext {
        InventoryContext(uuid: uuid, host: connectedHost ?? host, destination: downloadDirectory.path)
    }

    func invalidateManualInventories() { inventorySnapshots.removeAll() }

    private func rememberInventory(_ items: [GCSLogFile], uuid: String, host: String, destination: String) {
        let context = InventoryContext(uuid: uuid, host: host, destination: destination)
        guard context == inventoryContext(for: uuid) else { return }
        inventorySnapshots[context] = items
        if selectedUUID == uuid {
            files = items
            selectedFileIDs.formIntersection(Set(items.filter { !$0.isDownloaded }.map(\.id)))
        }
    }

    func canSelectDrone(uuid: String) -> Bool {
        guard !isReadOnly, !isMaintenanceBlocked, !terminationRequested, !isStopping, isConnected,
              collectableDrones.contains(where: { $0.uuid == uuid }) else { return false }
        // Browsing an existing inventory never competes with a drone's FTP worker.
        return inventorySnapshots[inventoryContext(for: uuid)] != nil || (inventoryTask == nil)
    }

    var canRefreshInventory: Bool {
        guard let uuid = selectedUUID else { return false }
        return canSelectDrone(uuid: uuid) && inventoryTask == nil
            && !queue.contains(where: { $0.droneUUID == uuid && transferTasks[$0.id] != nil })
    }

    func transfer(for file: GCSLogFile) -> GCSTransfer? {
        guard let uuid = selectedUUID,
              let index = queueSourceIndex[GCSTransferSource(uuid: uuid, file: file, destination: downloadDirectory.path)] else { return nil }
        return queue[index].isDismissed ? nil : queue[index]
    }

    private var canPrepareManualDownload: Bool {
        guard let uuid = selectedUUID, canSelectDrone(uuid: uuid), queueStorageIssue == nil,
              downloadDirectoryIssue == nil, inventoryTask == nil, !isScanningFleet else { return false }
        return true
    }

    private func needsManualDownload(_ file: GCSLogFile, direct: Bool = false) -> Bool {
        guard !file.isDownloaded else { return false }
        if let job = transfer(for: file) {
            let changeRoute = direct && (job.directRequested != true || directRoutes[job.id] == nil)
            return !job.isActive && (changeRoute || !(job.isPending && job.manualPriority == true))
        }
        return true
    }

    func canDownloadFile(_ file: GCSLogFile, direct: Bool = false) -> Bool {
        guard canPrepareManualDownload,
              !direct || (!requireAuthenticatedPeer && file.size <= UInt32.max),
              let current = files.first(where: { $0.id == file.id && $0.size == file.size }) else { return false }
        return needsManualDownload(current, direct: direct)
    }

    var canEnqueueSelected: Bool {
        canPrepareManualDownload && files.contains { selectedFileIDs.contains($0.id) && needsManualDownload($0) }
    }
    var canEnqueueDirectSelection: Bool {
        guard canPrepareManualDownload, !requireAuthenticatedPeer else { return false }
        let selected = files.filter { selectedFileIDs.contains($0.id) && needsManualDownload($0, direct: true) }
        return !selected.isEmpty && selected.allSatisfy { $0.size <= UInt32.max }
    }

    func selectDrone(_ uuid: String) async {
        guard permitMutation(), canSelectDrone(uuid: uuid) else { return }
        let control = controlRevision
        if !allowedUUIDs.contains(uuid) {
            guard let drone = collectableDrones.first(where: { $0.uuid == uuid }) else { return }
            let admitted = allowedUUIDs.union([uuid])
            do {
                try await registerFleet([drone], authorized: admitted)
                allowedUUIDs = admitted; fleetObservationRevision = fleetObservations.state.revision
            } catch { errorMessage = error.localizedDescription; return }
        }
        guard control == controlRevision, !terminationRequested else { persist(); return }
        selectedUUID = uuid; selectedFileIDs = []
        if let cached = inventorySnapshots[inventoryContext(for: uuid)] {
            files = cached
        } else {
            files = []
            refreshInventory()
        }
    }

    func refreshInventory(updateDestinationProgress: Bool = false) {
        guard permitMutation() else { return }
        guard let uuid = selectedUUID, canRead(uuid), canRefreshInventory else { return }
        isBusy = true; readingInventoryUUID = uuid; errorMessage = nil; statusMessage = "Lecture de la carte SD…"
        let currentHost = connectedHost ?? host, destination = downloadDirectory.path
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.inventoryTask = nil; self.readingInventoryUUID = nil; self.updateBusy(); self.runQueue() }
            do {
                let items = try await self.readInventory(uuid: uuid, host: currentHost, destination: destination)
                if updateDestinationProgress {
                    let cached = Set(items.filter(\.isDownloaded).map {
                        GCSTransferSource(uuid: uuid, file: $0, destination: destination).cacheIdentity
                    })
                    try await self.prepareQueueStorage()
                    let repository = self.queueRepository, batch = self.currentBatchID
                    let cachedCount = try await self.storageIO.perform { try repository?.recordCachedFiles(batchID: batch, identities: cached) ?? 0 }
                    try Task.checkCancellation()
                    guard batch == self.currentBatchID, destination == self.downloadDirectory.path else { return }
                    self.cachedFileCount = cachedCount
                    self.destinationPreviewFileCount = items.count
                    self.recordInventory(uuid: uuid)
                    self.persist()
                }
                if self.selectedUUID == uuid {
                    self.statusMessage = "\(items.count) logs · \(items.filter(\.isDownloaded).count) déjà récupérés"
                }
            } catch is CancellationError { self.statusMessage = "Lecture de la carte arrêtée" }
            catch {
                if updateDestinationProgress { self.recordInventory(uuid: uuid, error: error.localizedDescription); self.persist() }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func readInventory(uuid: String, host: String, destination: String,
                               attemptLimit: Int = GCSQueuePolicy.maxAttempts) async throws -> [GCSLogFile] {
        library?.diagnostics.record(.inventoryStarted, correlation: currentBatchID + uuid)
        var inventorySucceeded = false
        defer { if !inventorySucceeded { library?.diagnostics.record(.inventoryCompleted, code: Task.isCancelled ? .cancelled : .connectionUnavailable, correlation: currentBatchID + uuid) } }
        guard let script else { throw AnalysisError.unavailable("Le collecteur GCS est absent de l’app.") }
        for attempt in 1...max(1, attemptLimit) {
            try Task.checkCancellation()
            // A cancelled download may still be finishing on the GCS. Never overlap FTP for that drone.
            while isRemoteBusy(uuid) || queue.contains(where: { $0.droneUUID == uuid && transferTasks[$0.id] != nil }) {
                statusMessage = "Attente de la fin du transfert déjà lancé sur la GCS…"
                try await Task.sleep(for: .seconds(1))
            }
            try await requireDestination(URL(fileURLWithPath: destination, isDirectory: true))
            try Task.checkCancellation()
            // Only an explicit transport error (or an empty legacy response)
            // may schedule another read. Runtime/JSON/storage failures stop.
            var retryable = false
            activeInventoryUUID = uuid
            defer { activeInventoryUUID = nil }
            do {
                var result: [GCSLogFile]?
                var inventoryID: String?
                var expectedTotal: Int?
                var nextPage = 0
                var pages: [GCSLogFile] = []
                for try await event in GCSProcessService.events(script: script, arguments: ["inventory", "--host", host, "--uuid", uuid, "--destination", destination] + (try transportArguments(for: host)), writerLibrary: library?.storageDirectory) {
                    try Task.checkCancellation()
                    if event.event == "error" { retryable = event.retryable ?? true; throw AnalysisError.engine(event.message ?? "Impossible de lister les logs.") }
                    guard event.uuid == uuid else { continue }
                    switch event.event {
                    case "inventory":
                        guard inventoryID == nil, result == nil, let items = event.files,
                              items.count <= 100_000, Set(items.map(\.id)).count == items.count else {
                            retryable = false; throw AnalysisError.engine("Inventaire legacy invalide.")
                        }
                        result = items
                    case "inventory_progress":
                        if event.phase == "cache" {
                            statusMessage = "Vérification du cache · \(event.completedFiles ?? 0) / \(event.totalFiles ?? 0) logs"
                        }
                    case "inventory_started":
                        guard inventoryID == nil, result == nil, let token = event.inventoryID, let total = event.totalFiles,
                              !token.isEmpty, token.count <= 64, (0...100_000).contains(total) else {
                            retryable = false; throw AnalysisError.engine("Début d’inventaire invalide.")
                        }
                        inventoryID = token; expectedTotal = total
                    case "inventory_page":
                        guard result == nil, let token = inventoryID, event.inventoryID == token, event.pageIndex == nextPage,
                              let items = event.files, !items.isEmpty, items.count <= 256,
                              pages.count + items.count <= (expectedTotal ?? 0) else {
                            retryable = false; throw AnalysisError.engine("Page d’inventaire manquante ou invalide.")
                        }
                        pages.append(contentsOf: items); nextPage += 1
                    case "inventory_finished":
                        guard result == nil, inventoryID != nil, event.inventoryID == inventoryID,
                              event.pageCount == nextPage, event.totalFiles == expectedTotal,
                              pages.count == expectedTotal, Set(pages.map(\.id)).count == pages.count else {
                            retryable = false; throw AnalysisError.engine("L’inventaire paginé est incomplet.")
                        }
                        result = pages
                    default: break
                    }
                }
                guard let result else { retryable = inventoryID == nil; throw AnalysisError.engine("La GCS n’a renvoyé aucun inventaire complet.") }
                if autoImport, snapshotOverride == nil, let library, library.usesPagedNavigation {
                    let cachedIDs = result.filter(\.isDownloaded).compactMap(\.sha256)
                    knownAnalysisHashes.subtract(cachedIDs)
                    let valid = try await library.validIndexedLogIDs(cachedIDs)
                    try Task.checkCancellation()
                    knownAnalysisHashes.formUnion(valid)
                }
                inventorySucceeded = true
                library?.diagnostics.record(.inventoryCompleted, correlation: currentBatchID + uuid, metrics: [.items: Int64(result.count)])
                let cached = result.filter(\.isDownloaded).count
                if cached > 0 { library?.diagnostics.record(.cacheHit, correlation: currentBatchID + uuid, metrics: [.items: Int64(cached)]) }
                let items = result.sorted { $0.path > $1.path }
                rememberInventory(items, uuid: uuid, host: host, destination: destination)
                return items
            } catch {
                if Task.isCancelled { throw CancellationError() }
                guard retryable, let retry = GCSQueuePolicy.retryDate(attempt: attempt, limit: attemptLimit) else {
                    throw InventoryReadFailure(underlying: error, retryable: retryable)
                }
                statusMessage = "Inventaire : nouvelle tentative \(attempt + 1)/\(attemptLimit)…"
                try await Task.sleep(for: .seconds(max(0, retry.timeIntervalSinceNow)))
            }
        }
        throw AnalysisError.engine("Inventaire indisponible.")
    }

    func toggleFile(_ file: GCSLogFile) {
        guard !file.isDownloaded else { return }
        if selectedFileIDs.contains(file.id) { selectedFileIDs.remove(file.id) } else { selectedFileIDs.insert(file.id) }
    }
    func selectAllFiles(visibleIDs: Set<String>? = nil) {
        let pending = Set(files.filter { !$0.isDownloaded && (visibleIDs?.contains($0.id) ?? true) }.map(\.id))
        guard !pending.isEmpty else { return }
        if pending.isSubset(of: selectedFileIDs) { selectedFileIDs.subtract(pending) }
        else { selectedFileIDs.formUnion(pending) }
    }
    private func beginBatchIfNeeded(preserveInventories: Bool = false) {
        destinationPreviewFileCount = nil
        if inventoryRetries.isEmpty && !queue.contains(where: { $0.isPending || $0.isActive }) {
            currentBatchID = UUID().uuidString; cachedFileCount = 0
            if !preserveInventories {
                expectedInventoryUUIDs = []; completedInventoryUUIDs = []; inventoryFailures = [:]; inventoryErrors = []
            }
        }
    }
    private func recordInventory(uuid: String, error: String? = nil) {
        expectedInventoryUUIDs.insert(uuid)
        if let error {
            completedInventoryUUIDs.remove(uuid); inventoryFailures[uuid] = error
        } else {
            completedInventoryUUIDs.insert(uuid); inventoryFailures[uuid] = nil
        }
        inventoryErrors = inventoryFailures.sorted { $0.key < $1.key }.map { "\($0.key.prefix(8))… : \($0.value)" }
    }

    private func inventoryRequestIsCurrent(_ request: InventoryRetryRequest) -> Bool {
        request.controlRevision == controlRevision && request.batchID == currentBatchID
            && request.host == connectedHost && request.destination == downloadDirectory.path
            && allowedUUIDs.contains(request.uuid) && !terminationRequested && !isReadOnly
    }

    private func postponeInventory(_ request: InventoryRetryRequest, message: String) {
        guard inventoryRequestIsCurrent(request) else { return }
        inventoryRetries[request.uuid] = request
        recordInventory(uuid: request.uuid, error: message)
    }

    private func inventoryAttemptFailed(_ request: InventoryRetryRequest, error: Error) {
        guard inventoryRequestIsCurrent(request) else { return }
        // Attribution cleanup updates the pending request. Never restore an old
        // captured client when this task publishes its result after an await.
        let clientID = inventoryRetries[request.uuid]?.clientID ?? request.clientID
        inventoryRetries[request.uuid] = nil
        var message = error.localizedDescription
        if (error as? InventoryReadFailure)?.retryable == true {
            if let next = GCSQueuePolicy.retryDate(attempt: request.attempts, limit: retryLimit, now: inventoryRetryClock()) {
                var retry = request; retry.clientID = clientID; retry.nextRetryAt = next
                inventoryRetries[request.uuid] = retry
            } else {
                message += " · limite de \(retryLimit) tentatives atteinte. Relancez Tout collecter pour réessayer."
            }
        }
        recordInventory(uuid: request.uuid, error: message)
    }

    private func collectInventory(_ request: InventoryRetryRequest) async throws {
        let items = try await readInventory(uuid: request.uuid, host: request.host,
                                            destination: request.destination, attemptLimit: 1)
        try Task.checkCancellation()
        guard inventoryRequestIsCurrent(request) else { return }
        let cached = Set(items.filter(\.isDownloaded).map {
            GCSTransferSource(uuid: request.uuid, file: $0, destination: request.destination).cacheIdentity
        })
        try await prepareQueueStorage()
        let repository = queueRepository
        let cachedCount = try await storageIO.perform {
            try repository?.recordCachedFiles(batchID: request.batchID, identities: cached) ?? 0
        }
        try Task.checkCancellation()
        guard inventoryRequestIsCurrent(request) else { return }
        let clientID = inventoryRetries[request.uuid]?.clientID ?? request.clientID
        try await enqueue(items, uuid: request.uuid, host: request.host, destination: request.destination, clientID: clientID)
        try Task.checkCancellation()
        guard inventoryRequestIsCurrent(request) else { return }
        cachedFileCount = cachedCount
        recordInventory(uuid: request.uuid)
        inventoryRetries[request.uuid] = nil
        if selectedUUID == request.uuid { files = items; selectedFileIDs = [] }
    }

    private func runInventoryRetryIfNeeded() {
        guard !isReadOnly, !isMaintenanceBlocked, !terminationRequested, !isQueuePaused,
              persistenceTask == nil, persistenceError == nil, queueStorageIssue == nil,
              inventoryTask == nil, isConnected else { return }
        if retryLimit > 0 {
            let exhausted = inventoryRetries.values.filter { $0.attempts >= retryLimit }
            if !exhausted.isEmpty {
                for request in exhausted {
                    inventoryRetries[request.uuid] = nil
                    recordInventory(uuid: request.uuid, error: "Limite de \(retryLimit) tentatives d’inventaire atteinte. Relancez Tout collecter pour réessayer.")
                }
                persist()
                return
            }
        }
        let available = Set(collectableDrones.map(\.uuid))
        let occupied = Set(transferTasks.keys.compactMap { queueIDIndex[$0].map { queue[$0].droneUUID } })
        let now = inventoryRetryClock()
        guard var request = inventoryRetries.values.filter({
            inventoryRequestIsCurrent($0) && $0.nextRetryAt <= now && available.contains($0.uuid)
                && !occupied.contains($0.uuid) && !isRemoteBusy($0.uuid)
        }).min(by: { ($0.nextRetryAt, $0.uuid) < ($1.nextRetryAt, $1.uuid) }) else { return }
        request.attempts += 1
        inventoryRetries[request.uuid] = request
        activeInventoryRetryUUID = request.uuid
        // Reserve before yielding. Existing workers on other drones continue;
        // runQueue cannot admit a competing FTP command until this read ends.
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                inventoryTask = nil; activeInventoryRetryUUID = nil
                updateBusy(); persist(); runQueue()
            }
            do { try await collectInventory(request) }
            catch { if !Task.isCancelled { inventoryAttemptFailed(request, error: error) } }
        }
        updateBusy()
    }
    @discardableResult
    func enqueue(_ candidates: [GCSLogFile], uuid: String, host: String, destination: String, clientID: String? = nil,
                 manualPriority: Bool = false, directIP: String? = nil) async throws -> Int {
        if let directIP {
            guard manualPriority, !requireAuthenticatedPeer, Self.validDirectIP(directIP),
                  candidates.allSatisfy({ $0.size <= UInt32.max }) else {
                throw AnalysisError.unavailable("Lecture directe indisponible. Vérifiez l’IPv4 privée du drone et la taille du log (moins de 4 Gio).")
            }
        }
        let batchID = currentBatchID, shouldImport = autoImport
        let snapshot = snapshotOverride?() ?? library?.snapshot ?? .empty
        var previousJobs: [GCSTransferSource: GCSTransfer] = [:]
        for (offset, file) in candidates.enumerated() {
            if offset % 256 == 0 { try Task.checkCancellation(); await Task.yield() }
            let key = GCSTransferSource(uuid: uuid, file: file, destination: destination)
            if let index = queueSourceIndex[key] { previousJobs[key] = queue[index] }
        }
        // Only immutable values cross the actor boundary. File hashing remains in
        // the collector helper; job creation and historical SQLite lookups do not
        // occupy the UI actor or rebuild an index for every drone inventory.
        let planner = Task.detached(priority: .utility) { [existing = previousJobs, repository = queueRepository, known = knownAnalysisHashes] in
            var jobs: [GCSTransfer] = []
            let analyzed = shouldImport ? known.union(snapshot.logs.lazy.filter {
                $0.status != "error" && $0.metadata["parserVersion"] == AnalysisService.parserVersion
            }.map(\.id)) : []
            for file in candidates where !file.isDownloaded || (shouldImport && file.size <= GCSQueuePolicy.maxImportFileBytes
                && !analyzed.contains(file.sha256 ?? "")) {
                try Task.checkCancellation()
                let key = GCSTransferSource(uuid: uuid, file: file, destination: destination)
                let previous: GCSTransfer?
                if let item = existing[key] {
                    if item.isPending || item.isActive { continue }
                    previous = item
                } else { previous = try repository?.matchingTransfer(uuid: uuid, path: file.path, size: file.size, destination: destination) }
                var job = GCSTransfer(droneUUID: uuid, remotePath: file.path, size: file.size, host: host, destination: destination)
                job.batchID = batchID; job.clientID = clientID
                job.manualPriority = manualPriority ? true : nil
                job.directRequested = directIP == nil ? nil : true
                if file.isDownloaded { job.localPath = file.localPath; job.sha256 = file.sha256 }
                if let previous { job.id = previous.id; job.remoteBusyUntil = previous.remoteBusyUntil }
                jobs.append(job)
            }
            return jobs
        }
        let jobs = try await withTaskCancellationHandler { try await planner.value } onCancel: { planner.cancel() }
        try Task.checkCancellation()
        guard currentBatchID == batchID, autoImport == shouldImport, allowedUUIDs.contains(uuid),
              downloadDirectory.path == destination, (connectedHost ?? self.host) == host else {
            throw AnalysisError.unavailable("La collecte a changé pendant la préparation. Relancez l’inventaire pour utiliser les réglages actuels.")
        }
        var updated = queue
        var added = 0
        let context = InventoryContext(uuid: uuid, host: host, destination: destination)
        if manualPriority {
            for file in candidates {
                let source = GCSTransferSource(uuid: uuid, file: file, destination: destination)
                guard let index = queueSourceIndex[source], updated[index].isPending,
                      updated[index].manualPriority != true || directIP != nil else { continue }
                // Promote in place: active workers retain their array indexes and
                // an existing job keeps its original client and retry context.
                updated[index].manualPriority = true
                if let directIP {
                    updated[index].directRequested = true
                    directRoutes[updated[index].id] = (context, directIP)
                    if updated[index].waitingForSize != true {
                        updated[index].nextRetryAt = nil; updated[index].attemptCount = 0
                        updated[index].state = "queued"; updated[index].error = nil
                    }
                }
                dirtyTransferIDs.insert(updated[index].id); added += 1
            }
        }
        for var job in jobs {
            let key = GCSTransferSource(job)
            if let index = queueSourceIndex[key] {
                // A cancellation, authorization change or another worker may have
                // changed the live job while the immutable plan was being built.
                if updated[index].isPending || updated[index].isActive || transferTasks[updated[index].id] != nil { continue }
                job.id = updated[index].id; job.remoteBusyUntil = updated[index].remoteBusyUntil
                updated[index] = job
            } else {
                queueSourceIndex[key] = updated.count; queueIDIndex[job.id] = updated.count
                updated.append(job)
            }
            directRoutes[job.id] = directIP.map { (context, $0) }
            dirtyTransferIDs.insert(job.id); added += 1
        }
        if added > 0 {
            // Old versions of a growing file used to leave one failed job per
            // size. Retire only unverified requests, preserving completed copies.
            let selectedSizes = Dictionary(candidates.map { ($0.path, $0.size) }, uniquingKeysWith: max)
            for i in updated.indices where updated[i].droneUUID == uuid && updated[i].destination == destination &&
                (updated[i].isPending || updated[i].isRetryable) && updated[i].localPath == nil && updated[i].sha256 == nil {
                guard let latest = selectedSizes[updated[i].remotePath], updated[i].size < latest else { continue }
                updated[i].dismiss()
                directRoutes[updated[i].id] = nil
                dirtyTransferIDs.insert(updated[i].id)
            }
            queue = updated
            library?.diagnostics.record(.collectionStarted, correlation: currentBatchID, metrics: [.items: Int64(added)])
        }
        return added
    }
    func enqueueSelected(directIP: String? = nil) {
        guard permitMutation(), directIP == nil ? canEnqueueSelected : canEnqueueDirectSelection,
              let uuid = selectedUUID, canRead(uuid) else { return }
        let candidates = files.filter { selectedFileIDs.contains($0.id) && needsManualDownload($0, direct: directIP != nil) }
        enqueueManually(candidates, uuid: uuid, directIP: directIP)
    }

    func downloadFile(_ file: GCSLogFile, directIP: String? = nil) {
        guard permitMutation(), canDownloadFile(file, direct: directIP != nil), let uuid = selectedUUID, canRead(uuid),
              let candidate = files.first(where: { $0.id == file.id && $0.size == file.size }) else { return }
        enqueueManually([candidate], uuid: uuid, directIP: directIP)
    }

    private func enqueueManually(_ candidates: [GCSLogFile], uuid: String, directIP: String?) {
        guard !candidates.isEmpty else { return }
        beginBatchIfNeeded()
        // Selecting a known file does not complete a newer, interrupted fleet
        // inventory. Its missing files still belong to the automatic retry.
        if inventoryRetries[uuid] == nil { recordInventory(uuid: uuid) }
        let currentHost = connectedHost ?? host, destination = downloadDirectory.path
        let clientID = collectionClientID ?? ""
        let selection = Set(candidates.map(\.id))
        isBusy = true; errorMessage = nil; statusMessage = "Préparation de la collecte…"
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            defer { inventoryTask = nil; updateBusy(); persist(); runQueue() }
            do {
                try await requireDestination(URL(fileURLWithPath: destination, isDirectory: true))
                try Task.checkCancellation()
                let added = try await enqueue(candidates, uuid: uuid, host: currentHost, destination: destination,
                                              clientID: clientID, manualPriority: true, directIP: directIP)
                if selectedUUID == uuid { selectedFileIDs.subtract(selection) }
                // Adding a selection preserves an explicit queue pause.
                statusMessage = added == 1 ? "Log prioritaire · démarrage dès qu’un créneau est disponible."
                    : added > 1 ? "\(added) logs prioritaires · les transferts en cours se terminent d’abord."
                    : "Les logs sélectionnés sont déjà en cours de collecte."
            } catch is CancellationError { statusMessage = "Préparation de la collecte arrêtée." }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func collectAll() async {
        guard permitMutation() else { return }
        let control = controlRevision
        guard await validateDestination(downloadDirectory), control == controlRevision, permitMutation(),
              canCollectAll, let currentHost = connectedHost else { return }
        let candidates = collectableDrones
        let fleet = Set(candidates.map(\.uuid)).sorted()
        let registered = allowedUUIDs.union(fleet)
        do {
            // Do not publish membership or schedule work until both settings and
            // registry have been saved. A failed admission leaves no queued jobs.
            try await registerFleet(candidates, authorized: registered)
            allowedUUIDs = registered
            fleetObservationRevision = fleetObservations.state.revision
        } catch {
            errorMessage = "Collecte non démarrée. \(error.localizedDescription)"
            return
        }
        guard control == controlRevision, !terminationRequested else { persist(); return }
        let destination = downloadDirectory.path
        let clientID = collectionClientID ?? ""
        beginBatchIfNeeded(); isQueuePaused = false; isBusy = true; isScanningFleet = true; errorMessage = nil
        expectedInventoryUUIDs.formUnion(fleet)
        // A new read invalidates the previous coverage for those devices until it succeeds.
        completedInventoryUUIDs.subtract(fleet)
        persist()
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.inventoryTask = nil; self.isScanningFleet = false; self.updateBusy(); self.persist(); self.runQueue() }
            for (offset, uuid) in fleet.enumerated() {
                if Task.isCancelled { return }
                self.statusMessage = "Inventaire de la flotte · drone \(offset + 1)/\(fleet.count)"
                var request = InventoryRetryRequest(uuid: uuid, host: currentHost, destination: destination,
                    clientID: clientID, batchID: self.currentBatchID, controlRevision: control)
                // Pause lets the already-started inventory pass drain, as it
                // does for active files. Deferred retries wait for Resume.
                guard self.isConnected, self.collectableDrones.contains(where: { $0.uuid == uuid }) else {
                    self.postponeInventory(request, message: "Inventaire en attente d’un drone disponible.")
                    continue
                }
                request.attempts = 1
                do {
                    try await self.collectInventory(request)
                    self.persist()
                } catch {
                    if Task.isCancelled { return }
                    self.inventoryAttemptFailed(request, error: error)
                    self.persist()
                }
            }
            self.statusMessage = "\(self.batchProgress.totalCount) logs à récupérer · \(self.cachedFileCount) déjà présents"
        }
    }

    func pauseQueue() {
        guard permitMutation() else { return }
        isQueuePaused = true
        library?.diagnostics.record(.collectionPaused, correlation: currentBatchID)
        statusMessage = activeTransferCount > 0 || bufferedAnalysisCount > 0 ? "Pause après les fichiers en cours." : "File en pause"
        persist()
    }
    func resumeQueue() { guard permitMutation() else { return }; isQueuePaused = false; library?.diagnostics.record(.collectionStarted, correlation: currentBatchID); persist(); runQueue() }
    func stopCollection() {
        controlRevision &+= 1
        cancelPendingDiscoveryReconnect()
        library?.diagnostics.record(.collectionStopped, code: .cancelled, correlation: currentBatchID)
        isQueuePaused = true
        inventoryRetries.removeAll()
        if let uuid = activeInventoryUUID { inventoryBusyUntil[uuid] = Date().addingTimeInterval(21) }
        inventoryTask?.cancel()
        for task in transferTasks.values { task.cancel() }
        analysisTask?.cancel()
        var updated = queue
        for i in updated.indices where updated[i].isPending || updated[i].isActive {
            updated[i].state = "stopped"; updated[i].nextRetryAt = nil
            updated[i].error = "Arrêt demandé. Le fichier pourra être relancé ; les fichiers déjà vérifiés sont conservés."
            dirtyTransferIDs.insert(updated[i].id)
        }
        queue = updated
        statusMessage = "Collecte arrêtée · les transferts déjà envoyés à la GCS peuvent finir côté drone."
        persist()
    }
    func clearQueue() async {
        guard permitMutation(), canClearQueue else { return }
        isStorageTransitioning = true
        controlRevision &+= 1
        defer { finishStorageTransition(); refreshQueueCounts() }
        await persistenceTask?.value
        guard !terminationRequested, !isBusy else { return }
        do {
            // Include retryable entries outside the displayed SQLite page.
            let repository = queueRepository, current = queue, revision = queueRevision
            let (updated, ids) = try await storageIO.perform {
                let known = Set(current.map(\.id))
                var jobs = current
                if let repository {
                    jobs.append(contentsOf: try repository.retryableTransfers().filter { !known.contains($0.id) })
                }
                var ids = Set<String>()
                for i in jobs.indices where jobs[i].isPending || jobs[i].isRetryable {
                    jobs[i].dismiss()
                    ids.insert(jobs[i].id)
                }
                return (jobs, ids)
            }
            guard !terminationRequested, !isBusy, revision == queueRevision else {
                throw AnalysisError.unavailable("La file a changé. Vérifiez les transferts avant de la vider.")
            }
            directRoutes.removeAll()
            inventoryRetries.removeAll()
            expectedInventoryUUIDs = []; completedInventoryUUIDs = []; inventoryFailures = [:]; inventoryErrors = []
            selectedFileIDs = []
            currentBatchID = UUID().uuidString; cachedFileCount = 0; destinationPreviewFileCount = nil
            queue = updated
            rebuildQueueIndexes()
            dirtyTransferIDs.formUnion(ids)
            isQueuePaused = false
            configurationDirty = true; configurationRevision &+= 1
            try await saveState(duringMaintenance: true)
            errorMessage = nil
            statusMessage = "File vidée. Les fichiers vérifiés et les copies partielles sont conservés."
        } catch {
            isQueuePaused = true
            errorMessage = error.localizedDescription
        }
    }

    func retryFailed() async {
        defer { refreshQueueCounts() }
        guard permitMutation() else { return }
        guard !isBusy, !isScanningFleet else { return }
        let control = controlRevision
        // A save admitted before this command may replace the retained array.
        // Drain it before capturing the revision, so this harmless replacement
        // does not silently discard an explicit retry.
        await persistenceTask?.value
        guard control == controlRevision, permitMutation(), !isBusy, !isScanningFleet else { return }
        do {
            let existing = Set(queue.map(\.id)), revision = queueRevision, selection = countsSelection
            let repository = queueRepository, authorized = allowedUUIDs
            let stored = try await storageIO.perform { try repository?.retryableTransfers(authorizedUUIDs: authorized) ?? [] }
            guard control == controlRevision, permitMutation(), !isBusy, revision == queueRevision, selection == countsSelection else { return }
            queue.append(contentsOf: stored.filter { !existing.contains($0.id) && allowedUUIDs.contains($0.droneUUID) })
            rebuildQueueIndexes()
        } catch { errorMessage = error.localizedDescription; return }
        let candidates = queue.indices.filter { queue[$0].isRetryable && allowedUUIDs.contains(queue[$0].droneUUID) }
        guard !candidates.isEmpty else { return }
        beginBatchIfNeeded(preserveInventories: true)
        let occupied = Set(queue.filter { $0.isPending || $0.isActive }.map(GCSLogLocation.init))
        var newest: [GCSLogLocation: Int] = [:]
        for i in candidates where queue[i].localPath == nil && queue[i].sha256 == nil {
            let key = GCSLogLocation(queue[i])
            if let previous = newest[key], queue[previous].size > queue[i].size { continue }
            newest[key] = i
        }
        var identities = Set(queue.filter { $0.isPending || $0.isActive }.map { GCSTransferSource($0) })
        var updated = queue
        for i in candidates {
            let location = GCSLogLocation(updated[i])
            if updated[i].localPath == nil && updated[i].sha256 == nil && (occupied.contains(location) || newest[location] != i) {
                updated[i].dismiss()
                dirtyTransferIDs.insert(updated[i].id)
                continue
            }
            let key = GCSTransferSource(updated[i])
            guard identities.insert(key).inserted else { continue }
            let interrupted = updated[i].state == "interrupted"
            updated[i].state = interrupted && (updated[i].nextRetryAt ?? .distantPast) > Date() ? "retrying" : "queued"
            updated[i].error = nil; updated[i].completedBytes = 0
            if !interrupted { updated[i].attemptCount = 0; updated[i].nextRetryAt = nil }
            updated[i].batchID = currentBatchID
            updated[i].phase = nil; updated[i].phaseBytes = nil; updated[i].phaseTotal = nil; updated[i].readback = nil
            dirtyTransferIDs.insert(updated[i].id)
        }
        queue = updated
        rebuildQueueIndexes()
        isQueuePaused = false; statusMessage = "Reprise de la collecte demandée"; persist(); runQueue()
    }

    private func canRead(_ uuid: String) -> Bool {
        guard isConnected, allowedUUIDs.contains(uuid), let drone = drones.first(where: { $0.uuid == uuid }), drone.isOnline else {
            errorMessage = "Connectez la GCS et sélectionnez un drone de votre flotte actuellement visible."; return false
        }
        guard drone.armed != true else { errorMessage = "Le drone est armé. La collecte attend qu’il soit désarmé."; return false }
        return true
    }
    private func runQueue() {
        runAnalysisQueue()
        defer { runInventoryRetryIfNeeded() }
        guard !isReadOnly, !isMaintenanceBlocked, !terminationRequested, persistenceTask == nil, queueStorageIssue == nil, persistenceError == nil, inventoryTask == nil, !isQueuePaused, isConnected, let currentHost = connectedHost, let script else { return }
        // Retarget pending jobs when a slot opens; no transfer can start while full.
        guard transferTasks.count < maxConcurrentDownloads else { return }
        let available = Set(drones.filter { allowedUUIDs.contains($0.uuid) && $0.isOnline && $0.armed != true && (inventoryBusyUntil[$0.uuid] ?? .distantPast) <= Date() }.map(\.uuid))
        // One publication per scheduling pass avoids repeated array updates and
        // keeps intermediate changes to a job out of subscribers.
        var updated = queue, retargeted = false
        for index in updated.indices where available.contains(updated[index].droneUUID) && updated[index].isPending {
            if updated[index].host != currentHost {
                dirtyTransferIDs.insert(updated[index].id)
                updated[index].retargetPending(to: currentHost)
                retargeted = true
            }
        }
        let bufferedCount = bufferedAnalysisCount
        let importCapacity = max(0, maxBufferedImports - bufferedCount - transferTasks.count)
        let jobs = GCSQueuePolicy.nextJobs(queue: updated, activeIDs: Set(transferTasks.keys), availableUUIDs: available, host: currentHost, limit: maxConcurrentDownloads).prefix(importCapacity)
        for id in jobs {
            guard let index = queueIDIndex[id] else { continue }
            if !updated[index].isResumingDirect {
                updated[index].completedBytes = 0; updated[index].readback = nil
                updated[index].phase = nil; updated[index].phaseBytes = nil; updated[index].phaseTotal = nil
            }
            updated[index].state = "downloading"; updated[index].error = nil
            updated[index].waitingForSize = nil; updated[index].nextRetryAt = nil
            transferRates.remove(id: id)
            dirtyTransferIDs.insert(id)
            // Reserve synchronously before a task can yield or discovery schedules more work.
            transferTasks[id] = Task { [weak self] in await self?.download(id: id, script: script) }
        }
        if retargeted || !jobs.isEmpty { queue = updated }
        updateBusy()
        if retargeted || !jobs.isEmpty { persist() }
    }
    /// Conservative snapshot for the collector's destination-volume preflight.
    /// Only HTTP or direct bytes actually received on the Mac free local capacity.
    /// Include old jobs targeting another directory: it may share the volume.
    /// This can overestimate if active jobs actually target different volumes.
    /// External writers can still consume space after this admission check.
    nonisolated static func reservedDownloadBytes(for job: GCSTransfer, active: [GCSTransfer]) -> Int64 {
        active.filter { $0.id != job.id }.reduce(0) { total, other in
            let size = max(0, other.size)
            let remaining = size - min(size, max(0, other.completedBytes))
            let (sum, overflow) = total.addingReportingOverflow(remaining)
            return overflow ? Int64.max : sum
        }
    }

    private func deferGrowingLog(_ event: GCSCollectorEvent, index: Int) -> Bool {
        var item = queue[index]
        guard item.deferGrowingLog(event) else { return false }
        let context = InventoryContext(uuid: item.droneUUID, host: item.host, destination: item.destination)
        if var items = inventorySnapshots[context],
           let i = items.firstIndex(where: { $0.path == item.remotePath && !$0.isDownloaded && $0.size < item.size }) {
            items[i] = GCSLogFile(path: item.remotePath, size: item.size)
            rememberInventory(items, uuid: item.droneUUID, host: item.host, destination: item.destination)
        }
        queue[index] = item
        rebuildQueueIndexes()
        dirtyTransferIDs.insert(item.id)
        return true
    }

    private func download(id: String, script: URL) async {
        guard let index = queueIDIndex[id] else { return }
        let job = queue[index]
        let diagnosticCorrelation = (job.batchID ?? currentBatchID) + id
        var lastDiagnosticProgress = Date.distantPast
        defer { transferRates.remove(id: id); dirtyTransferIDs.insert(id); transferTasks[id] = nil; updateBusy(); persist(); runQueue() }
        var retryable = false
        var diagnosticFailure: DiagnosticEvent.Code = .storageUnavailable
        do {
            try Task.checkCancellation()
            try await requireDestination(URL(fileURLWithPath: job.destination, isDirectory: true))
            try Task.checkCancellation()
            queue[index].attemptCount += 1
            // A reserved job must be durable before its collector can start.
            try await saveState()
            try Task.checkCancellation()
            library?.diagnostics.record(.transferStarted, correlation: diagnosticCorrelation, metrics: [.totalBytes: job.size, .retryAttempt: Int64(queue[index].attemptCount)])
            // Only a transport failure explicitly reported by the collector can
            // retry. Launch, decoding and incomplete-result errors are permanent.
            diagnosticFailure = .transferFailed
            var downloaded = false
            let reservedBytes = Self.reservedDownloadBytes(for: job, active: transferTasks.keys.compactMap { activeID in
                queueIDIndex[activeID].map { queue[$0] }
            })
            let args = ["download", "--host", job.host, "--uuid", job.droneUUID,
                        "--remote", job.remotePath, "--size", String(job.size), "--destination", job.destination,
                        "--reserved-bytes", String(reservedBytes)] + (try transportArguments(for: job.host, downloading: true))
                        + (try directArguments(for: job))
            for try await event in GCSProcessService.events(script: script, arguments: args, writerLibrary: library?.storageDirectory) {
                try Task.checkCancellation()
                if event.event == "error" {
                    if deferGrowingLog(event, index: index) { return }
                    retryable = event.retryable == true
                    throw AnalysisError.engine(event.message ?? "Échec de la collecte.")
                }
                guard event.uuid == job.droneUUID, event.path == job.remotePath else { continue }
                dirtyTransferIDs.insert(id)
                var updated = queue[index]
                var changed = true, save = false
                switch event.event {
                case "transfer_started":
                    updated.completedBytes = 0; transferRates.remove(id: id)
                    updated.readback = nil
                    updated.phase = "drone"; updated.phaseBytes = 0; updated.phaseTotal = job.size
                    library?.diagnostics.record(.transferProgress, phase: .drone, correlation: diagnosticCorrelation, metrics: [.bytes: 0, .totalBytes: job.size])
                    updated.remoteBusyUntil = Date().addingTimeInterval(min(3600, max(300, event.timeoutSeconds ?? 300)) + 5)
                    save = true
                case "transfer_finished": updated.remoteBusyUntil = nil; save = true
                case "phase":
                    if let phase = event.phase, ["drone", "http", "direct", "verification"].contains(phase) {
                        updated.readback = job.directRequested == true ? event.readback : nil
                        updated.phase = phase; updated.phaseBytes = event.bytes; updated.phaseTotal = event.total
                        if phase == "http" || phase == "direct" { updated.completedBytes = min(job.size, max(0, event.bytes ?? 0)) }
                        if phase == "verification", updated.readback == true { updated.completedBytes = job.size }
                        library?.diagnostics.record(.transferProgress, phase: DiagnosticEvent.Phase(rawValue: phase), correlation: diagnosticCorrelation, metrics: [.bytes: event.bytes ?? 0, .totalBytes: event.total ?? job.size])
                    } else { changed = false }
                case "progress":
                    updated.receiveProgress(phase: event.phase, bytes: event.bytes ?? 0, total: event.total)
                    if event.phase == "drone", updated.phase == "drone", let busy = updated.remoteBusyUntil,
                       let remaining = event.timeoutSeconds {
                        updated.remoteBusyUntil = max(busy, Date().addingTimeInterval(min(3600, max(0, remaining)) + 5))
                    }
                    if Date().timeIntervalSince(lastDiagnosticProgress) >= 5 {
                        lastDiagnosticProgress = Date()
                        library?.diagnostics.record(.transferProgress, phase: DiagnosticEvent.Phase(rawValue: updated.phase ?? ""), correlation: diagnosticCorrelation, metrics: [.bytes: event.bytes ?? 0, .totalBytes: event.total ?? job.size])
                    }
                    if Date().timeIntervalSince(lastSave) > 1 { save = true }
                case "downloaded":
                    guard let local = event.localPath, let hash = event.sha256, event.bytes == job.size else { throw AnalysisError.engine("Réponse de téléchargement incomplète.") }
                    updated.localPath = local; updated.sha256 = hash
                    updated.completedBytes = job.size; downloaded = true
                    updated.phase = "verified"; updated.phaseBytes = job.size; updated.phaseTotal = job.size
                default: changed = false
                }
                if changed { queue[index] = updated }
                if changed, event.event == "progress" || event.event == "phase" {
                    transferRates.record(id: id, phase: updated.phase, bytes: updated.phaseBytes ?? updated.completedBytes,
                                         now: ProcessInfo.processInfo.systemUptime)
                }
                if save { persist() }
                refreshQueueCounts()
            }
            try Task.checkCancellation()
            guard downloaded else { throw AnalysisError.engine("Aucun fichier complet reçu.") }
            // The collector has exited after verified publication. Persist the analysis
            // obligation before this worker releases its network/per-drone slot.
            retryable = false; diagnosticFailure = .storageUnavailable
            var finished = queue[index]
            let shouldAnalyze = autoImport && finished.size <= GCSQueuePolicy.maxImportFileBytes
            finished.state = shouldAnalyze ? "importing" : "downloaded"
            if shouldAnalyze { finished.phase = "import" }
            else if autoImport { finished.error = "Copie vérifiée sur ce Mac. L’analyse est limitée à 1 Gio par fichier." }
            queue[index] = finished
            directRoutes[id] = nil
            dirtyTransferIDs.insert(id)
            try await saveState()
            if !shouldAnalyze { await finishTransfer(job: finished, analyzed: false) }
        } catch {
            if Task.isCancelled {
                library?.diagnostics.record(.transferCompleted, code: .cancelled, correlation: diagnosticCorrelation)
                if queue[index].state != "stopped" { queue[index].state = "interrupted"; queue[index].error = "Collecte interrompue. Relancez le fichier pour reprendre." }
            } else if retryable, let date = GCSQueuePolicy.retryDate(attempt: queue[index].attemptCount, limit: retryLimit) {
                library?.diagnostics.record(.transferRetrying, code: .transferFailed, correlation: diagnosticCorrelation, metrics: [.retryAttempt: Int64(queue[index].attemptCount + 1)])
                queue[index].state = "retrying"
                queue[index].nextRetryAt = max(date, queue[index].remoteBusyUntil ?? .distantPast)
                let limit = retryLimit == 0 ? " · sans limite" : "/\(retryLimit)"
                queue[index].error = "\(error.localizedDescription) · nouvelle tentative \(queue[index].attemptCount + 1)\(limit)"
            } else {
                library?.diagnostics.record(.transferCompleted, code: diagnosticFailure, correlation: diagnosticCorrelation)
                queue[index].state = "failed"; queue[index].error = error.localizedDescription
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runAnalysisQueue() {
        // Pause drains files whose transfer already finished; stop marks them stopped
        // and cancels the one analyzer. Importing remains a durable unfinished state.
        guard !isReadOnly, !isMaintenanceBlocked, !terminationRequested, persistenceTask == nil, queueStorageIssue == nil, persistenceError == nil, analysisTask == nil,
              let job = queue.first(where: { $0.state == "importing" && transferTasks[$0.id] == nil }) else { return }
        activeAnalysisID = job.id
        analysisTask = Task { [weak self] in await self?.analyze(job: job) }
        updateBusy()
    }

    private func analyze(job: GCSTransfer) async {
        let id = job.id
        guard let index = queueIDIndex[id] else { analysisTask = nil; activeAnalysisID = nil; updateBusy(); return }
        let correlation = (job.batchID ?? currentBatchID) + id
        defer {
            dirtyTransferIDs.insert(id); analysisTask = nil; activeAnalysisID = nil
            updateBusy(); persist(); runQueue()
        }
        do {
            try Task.checkCancellation()
            guard let local = job.localPath, let hash = job.sha256 else { throw AnalysisError.engine("La preuve de la copie collectée est introuvable.") }
            let collectedFile = URL(fileURLWithPath: local)
            let result: FleetSnapshot
            if let importOverride { result = try await importOverride(collectedFile, job.clientID) }
            else if let library { result = try await library.importCollectedFolder(collectedFile, expectedLogID: hash, clientID: job.clientID) }
            else { throw AnalysisError.unavailable("La bibliothèque doit être ouverte pour analyser le fichier collecté.") }
            try Task.checkCancellation()
            guard let log = result.logs.first(where: { $0.id == job.sha256 }), log.status != "error",
                  log.metadata["parserVersion"] == AnalysisService.parserVersion else {
                throw AnalysisError.engine("Le fichier a été téléchargé, mais sa lecture ULog a échoué. Voir la bibliothèque.")
            }
            queue[index].state = "complete"
            dirtyTransferIDs.insert(id)
            knownAnalysisHashes.insert(log.id)
            if log.status == "partial" { queue[index].error = "Analyse partielle : consultez la couverture du log." }
            await finishTransfer(job: job, analyzed: true)
        } catch {
            if Task.isCancelled {
                library?.diagnostics.record(.transferCompleted, code: .cancelled, correlation: correlation)
                if queue[index].state != "stopped" {
                    queue[index].state = "interrupted"; queue[index].error = "Collecte interrompue. Relancez le fichier pour reprendre."
                }
            } else {
                // Analysis failures retain the verified local file and never trigger
                // automatic FTP retries. Explicit retry rechecks the existing cache.
                queue[index].state = "failed"; queue[index].error = error.localizedDescription
                errorMessage = error.localizedDescription
                library?.diagnostics.record(.transferCompleted, code: .analysisFailed, correlation: correlation)
            }
        }
    }

    private func finishTransfer(job: GCSTransfer, analyzed: Bool) async {
        await waitForQueueCounts()
        library?.diagnostics.record(.transferCompleted, correlation: (job.batchID ?? currentBatchID) + job.id,
                                    metrics: [.bytes: job.size, .totalBytes: job.size])
        let completed = batchProgress
        if countsAreCurrent && !hasIncompleteInventory && completed.totalCount > 0 && completed.completedCount == completed.totalCount {
            library?.diagnostics.record(.collectionCompleted, correlation: currentBatchID, metrics: [.items: Int64(completed.totalCount)])
        }
        if let index = queueIDIndex[job.id] {
            let verified = queue[index]
            let context = InventoryContext(uuid: verified.droneUUID, host: verified.host, destination: verified.destination)
            if var items = inventorySnapshots[context],
               let fileIndex = items.firstIndex(where: { $0.path == verified.remotePath && $0.size == verified.size }) {
                items[fileIndex].isDownloaded = true
                items[fileIndex].localPath = verified.localPath; items[fileIndex].sha256 = verified.sha256
                rememberInventory(items, uuid: verified.droneUUID, host: verified.host, destination: verified.destination)
            }
        }
        statusMessage = analyzed ? "\(job.localFilename) récupéré et analysé" : "\(job.localFilename) récupéré"
        if !analyzed, let note = job.error { statusMessage = "\(job.localFilename) · \(note)" }
    }

    func chooseDownloadDirectory() {
        guard permitMutation() else { return }
        guard !isCollectionBusy else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.prompt = "Choisir"; panel.title = "Dossier de collecte"
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do { try await setDownloadDirectory(url) }
                catch { errorMessage = error.localizedDescription }
            }
        }
    }
    func setDownloadDirectory(_ url: URL) async throws {
        guard permitMutation() else { throw AnalysisError.unavailable(errorMessage ?? "La bibliothèque est en lecture seule.") }
        guard !isCollectionBusy, inventoryRetries.isEmpty, !queue.contains(where: \.isPending) else {
            throw AnalysisError.unavailable("Arrêtez la collecte et les transferts en attente avant de changer de dossier.")
        }
        let destination = url.standardizedFileURL
        try await requireDestination(destination)
        guard permitMutation(), !isCollectionBusy, inventoryRetries.isEmpty, !queue.contains(where: \.isPending) else {
            throw AnalysisError.unavailable("La collecte ne permet plus de changer de dossier.")
        }
        guard destination.path != downloadDirectory.standardizedFileURL.path else { return }
        isStorageTransitioning = true
        defer { finishStorageTransition() }
        let previous = downloadDirectory, previousDestination = destinationSnapshot
        let previousBatch = currentBatchID, previousCachedCount = cachedFileCount
        let previousPreviewCount = destinationPreviewFileCount
        let previousExpected = expectedInventoryUUIDs, previousCompleted = completedInventoryUUIDs
        let previousFailures = inventoryFailures, previousErrors = inventoryErrors
        downloadDirectory = destination
        destinationSnapshot = DestinationSnapshot(url: destination, issue: nil)
        currentBatchID = UUID().uuidString; cachedFileCount = 0
        destinationPreviewFileCount = nil
        expectedInventoryUUIDs = []; completedInventoryUUIDs = []; inventoryFailures = [:]; inventoryErrors = []
        do { try await saveState(duringMaintenance: true) }
        catch {
            downloadDirectory = previous; destinationSnapshot = previousDestination; currentBatchID = previousBatch; cachedFileCount = previousCachedCount
            destinationPreviewFileCount = previousPreviewCount
            expectedInventoryUUIDs = previousExpected; completedInventoryUUIDs = previousCompleted
            inventoryFailures = previousFailures; inventoryErrors = previousErrors
            refreshQueueCounts()
            throw error
        }
        finishStorageTransition()
        library?.diagnostics.record(.destinationChanged)
        files = []; selectedFileIDs = []
        errorMessage = nil
        statusMessage = "Dossier de collecte enregistré. La progression est recalculée pour ce dossier ; les anciennes copies sont conservées."
        invalidateManualInventories()
        if let uuid = selectedUUID, isConnected,
           drones.contains(where: { $0.uuid == uuid && $0.isOnline && $0.armed != true }) {
            refreshInventory(updateDestinationProgress: true)
        }
    }
    func revealDownloads() {
        let destination = downloadDirectory
        Task { if await validateDestination(destination) { NSWorkspace.shared.open(destination) } }
    }
    private nonisolated static func directoryIssue(_ url: URL) -> String? {
        guard url.isFileURL, url.path.hasPrefix("/") else { return "Le dossier de collecte doit être un dossier local : \(url.path)." }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            return "Dossier de collecte indisponible : \(url.path). Reconnectez le volume ou choisissez un dossier existant. Aucun autre dossier ne sera utilisé."
        }
        guard FileManager.default.isReadableFile(atPath: url.path), FileManager.default.isWritableFile(atPath: url.path),
              FileManager.default.isExecutableFile(atPath: url.path) else {
            return "Accès au dossier de collecte refusé : \(url.path). Vérifiez les autorisations de lecture et d’écriture."
        }
        return nil
    }
    private func destinationIssue(_ url: URL) async throws -> String? {
        let checker = directoryIssueOverride, generation = storageGeneration
        let issue = try await storageIO.perform {
            if let checker { return checker(url) }
            return Self.directoryIssue(url)
        }
        if generation == storageGeneration, url == downloadDirectory {
            destinationSnapshot = DestinationSnapshot(url: url, issue: issue)
        }
        return issue
    }
    private func refreshDestination() {
        guard !isMaintenanceBlocked, !terminationRequested, destinationCheckTask == nil else { return }
        let destination = downloadDirectory
        destinationCheckTask = Task { [weak self] in
            guard let self else { return }
            defer { destinationCheckTask = nil }
            _ = try? await destinationIssue(destination)
        }
    }
    func waitForDestinationCheck() async { await destinationCheckTask?.value }
    private func requireDestination(_ url: URL) async throws {
        if let issue = try await destinationIssue(url) { throw AnalysisError.unavailable(issue) }
    }
    private func validateDestination(_ url: URL) async -> Bool {
        do { try await requireDestination(url); return true }
        catch { errorMessage = error.localizedDescription; return false }
    }
    private func saveState(authorizing proposed: Set<String>? = nil,
                           fleet registration: GCSFleetObservationState? = nil,
                           duringMaintenance: Bool = false) async throws {
        await persistenceTask?.value
        try await writeState(authorizing: proposed, fleet: registration, duringMaintenance: duringMaintenance)
    }
    private func configurationSnapshot() -> GCSCollectionState {
        var state = GCSCollectionState(downloadDirectory: downloadDirectory.path)
        state.collectionClientID = collectionClientID
        state.authenticatedCacheScope = requireAuthenticatedPeer ? transportTrust.cacheScope(for: host) : nil
        state.requireAuthenticatedPeer = requireAuthenticatedPeer
        state.concurrentDownloads = maxConcurrentDownloads; state.retryLimit = retryLimit
        state.host = host; state.allowedUUIDs = allowedUUIDs; state.autoImport = autoImport
        state.reconnect = reconnect; state.queue = []; state.queueStorageVersion = 1
        state.currentBatchID = currentBatchID; state.cachedFileCount = cachedFileCount; state.queuePaused = isQueuePaused; state.inventoryBusyUntil = inventoryBusyUntil
        state.destinationPreviewFileCount = destinationPreviewFileCount
        state.expectedInventoryUUIDs = expectedInventoryUUIDs; state.completedInventoryUUIDs = completedInventoryUUIDs; state.inventoryFailures = inventoryFailures
        return state
    }
    private func writeState(authorizing proposed: Set<String>? = nil,
                            fleet registration: GCSFleetObservationState? = nil,
                            duringMaintenance: Bool = false) async throws {
        guard !isReadOnly, (duringMaintenance || !isMaintenanceBlocked), queueStorageIssue == nil else {
            throw AnalysisError.unavailable(queueStorageIssue ?? "La bibliothèque ne permet pas l’enregistrement de la collecte.")
        }
        let dirty = dirtyTransfers, revision = queueRevision, configuration = configurationRevision
        let generation = storageGeneration
        var state = configurationSnapshot()
        if let proposed { state.allowedUUIDs = proposed }
        if proposed == nil { fleetObservations.record([], authorized: allowedUUIDs) }
        let fleet = registration ?? fleetObservations.pendingState
        let request = GCSStorageIO.Write(state: state, transfers: dirty, legacy: legacyTransfers,
            initialDestination: initialDestination, retain: proposed == nil && !isBusy,
            fleet: fleet, registering: registration != nil)
        do {
            let result = try await storageIO.save(request)
            // Retained pending queues can be large. Build their immutable indexes
            // off the UI actor, then revalidate before publishing the snapshot.
            let retainedIndexes: (sources: [GCSTransferSource: Int], ids: [String: Int])?
            if generation == storageGeneration, revision == queueRevision, !isBusy, let retained = result.retained {
                retainedIndexes = try await storageIO.perform { Self.makeQueueIndexes(retained) }
            } else { retainedIndexes = nil }
            guard generation == storageGeneration else { return }
            queueRepository = result.repository; repositoryWritable = true; hasCompleteInMemoryQueue = false
            legacyTransfers = []
            lastSave = Date(); persistenceError = nil
            if configuration == configurationRevision { configurationDirty = false }
            if revision == queueRevision {
                dirtyTransferIDs.subtract(dirty.map(\.id))
                if let retained = result.retained, let indexes = retainedIndexes, !isBusy {
                    queue = retained; queueSourceIndex = indexes.sources; queueIDIndex = indexes.ids
                }
                let selection = CountsSelection(batchID: state.currentBatchID ?? "", authorizedUUIDs: state.allowedUUIDs)
                if selection == countsSelection {
                    switch result.counts {
                    case .success(let counts):
                        countsSnapshot = CountsSnapshot(selection: selection, queueRevision: queueRevision,
                            progress: counts.progress, retryable: counts.retryable, total: counts.total)
                        countsError = nil
                    case .failure(let error): countsError = error.localizedDescription
                    }
                }
            }
            if let fleet { fleetObservations.didPersist(fleet) }
            fleetObservationRevision = fleetObservations.state.revision
            if downloadDirectoryIssue != nil { refreshDestination() }
        } catch {
            persistenceError = error; isQueuePaused = true
            throw error
        }
    }
    func waitForPersistence() async throws {
        await persistenceTask?.value
        if let persistenceError { throw persistenceError }
    }
    private var dirtyTransfers: [GCSTransfer] {
        let snapshot = queue, dirty = dirtyTransferIDs, indexes = queueIDIndex
        // Dense changes preserve queue order without sorting every row. A legacy
        // duplicate ID must keep the indexed path's last-occurrence semantics.
        if dirty.count > snapshot.count / 4, indexes.count == snapshot.count {
            return snapshot.filter { dirty.contains($0.id) }
        }
        return dirty.compactMap { indexes[$0] }.sorted().map { snapshot[$0] }
    }
    private func rebuildQueueIndexes() {
        let indexes = Self.makeQueueIndexes(queue)
        queueSourceIndex = indexes.sources; queueIDIndex = indexes.ids
    }
    private nonisolated static func makeQueueIndexes(_ queue: [GCSTransfer]) -> (sources: [GCSTransferSource: Int], ids: [String: Int]) {
        var sources: [GCSTransferSource: Int] = [:], ids: [String: Int] = [:]
        sources.reserveCapacity(queue.count); ids.reserveCapacity(queue.count)
        for (index, item) in queue.enumerated() {
            ids[item.id] = index
            let source = GCSTransferSource(item)
            if let previous = sources[source] {
                if item.isDismissed && !queue[previous].isDismissed { continue }
                if queue[previous].isPending || queue[previous].isActive,
                   !item.isPending && !item.isActive { continue }
            }
            sources[source] = index
        }
        return (sources, ids)
    }
    private func prepareQueueStorage() async throws {
        if !repositoryWritable { try await saveState() }
    }
    private func permitMutation() -> Bool {
        if terminationRequested { errorMessage = "La collecte est arrêtée pour la fermeture de l’app."; return false }
        if isReadOnly { errorMessage = "Cette bibliothèque est ouverte par une autre instance. La collecte est en lecture seule."; return false }
        if isMaintenanceBlocked { errorMessage = "Attendez la fin de l’opération de stockage avant de relancer la collecte."; return false }
        if let queueStorageIssue { errorMessage = queueStorageIssue; return false }
        return true
    }
    private func persist() {
        configurationDirty = true; configurationRevision &+= 1
        guard !isReadOnly, !isMaintenanceBlocked, queueStorageIssue == nil else { return }
        persistAgain = true
        guard persistenceTask == nil else { return }
        persistenceTask = Task { [weak self] in
            guard let self else { return }
            defer { persistenceTask = nil; runQueue() }
            while persistAgain && !isMaintenanceBlocked {
                persistAgain = false
                do { try await writeState() }
                catch { errorMessage = "Impossible d’enregistrer la file de collecte : \(error.localizedDescription)"; break }
            }
            refreshQueueCounts()
        }
    }
    func finishTermination() async throws {
        stopForTermination()
        await usb.waitUntilIdle()
        await waitForDiscoveryTermination()
        await attachmentTask?.value
        while isStorageTransitioning { try await Task.sleep(for: .milliseconds(10)) }
        // An unavailable/read-only library owns no writable collection state.
        guard !isReadOnly, !startupStorageDeferred, library?.isStartupBlocked != true else { return }
        // stopForTermination closes admission before the USB process exits.
        // Persist its final interrupted/completed state after it releases serial.
        try await usb.flushForMaintenance()
        guard queueStorageIssue == nil else { return }
        let transfers = Array(transferTasks.values), inventory = inventoryTask, analysis = analysisTask
        await inventory?.value
        for task in transfers { await task.value }
        await analysis?.value
        try await saveState()
        try await waitForPersistence()
    }
    func stopForTermination() {
        guard !terminationRequested else { return }
        terminationRequested = true; controlRevision &+= 1
        usb.stop()
        cancelPendingDiscoveryReconnect()
        inventoryRetries.removeAll()
        pendingAttachmentReconnect = false
        isQueuePaused = true
        if let uuid = activeInventoryUUID { inventoryBusyUntil[uuid] = Date().addingTimeInterval(21) }
        discoveryTask?.cancel(); inventoryTask?.cancel(); refreshTask?.cancel(); attachmentTask?.cancel()
        for task in transferTasks.values { task.cancel() }
        analysisTask?.cancel()
        var updated = queue
        for i in updated.indices where updated[i].isPending || updated[i].isActive { updated[i].recoverAfterRelaunch(); dirtyTransferIDs.insert(updated[i].id) }
        queue = updated
        persist()
    }
}
