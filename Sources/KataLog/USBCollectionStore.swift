import Combine
import Foundation
import KataLogCore

private actor USBProcessExit {
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?
    func finish() { finished = true; waiter?.resume(); waiter = nil }
    func wait() async {
        if finished { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

/// A physical USB connection has one owner. Jobs retain the hardware identity,
/// never the reusable serial port. The helper revalidates identity per job.
@MainActor
final class USBCollectionStore: ObservableObject {
    @Published private(set) var ports: [USBSerialPort] = []
    @Published var port = ""
    @Published var baud = 115200
    @Published private(set) var device: USBLogDevice?
    @Published private(set) var logs: [USBLogEntry] = []
    @Published var selection: Set<Int> = []
    @Published private(set) var queue: [USBLogTransfer] = []
    @Published private(set) var isBusy = false
    @Published private(set) var pendingWrites = 0
    @Published private(set) var isReadingInventory = false
    @Published private(set) var isPaused = false
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?
    private var task: Task<Void, Never>?
    private let stateURL: URL
    private let collectorOverride: URL?
    private weak var library: LibraryStore?
    private var destination: (() -> URL?)?
    private var autoImport: (() -> Bool)?
    private var clientID: (() -> String)?
    private var admissionBlocked: () -> Bool = { false }
    private var storageError: String?
    private var inventoryPort: String?
    private var inventoryBaud: Int?
    private var isRecovering = false
    private var generation = 0
    private var selectedRepairID: String?
    private let fileIO = DispatchQueue(label: "KataLog.USBStorage", qos: .utility)

    var mutationsBlocked: Bool { library?.isReadOnly == true || library?.isMaintainingLibrary == true || library?.isStartupBlocked == true || admissionBlocked() || storageError != nil }
    var hasCurrentInventory: Bool { device != nil && inventoryPort == port && inventoryBaud == baud }
    var canAdd: Bool { !mutationsBlocked && hasCurrentInventory && !selection.isEmpty && !isReadingInventory && !isRecovering }
    var canResume: Bool {
        !isBusy && !mutationsBlocked && (hasCurrentInventory || queue.contains { $0.analysisPending == true })
    }
    var pendingCount: Int { queue.filter { $0.state == "queued" }.count }

    convenience init(stateDirectory: URL, collector: URL? = nil) {
        self.init(stateDirectory: stateDirectory, collector: collector,
                  initialState: Result { try Self.readSnapshot(stateDirectory: stateDirectory) })
    }

    init(stateDirectory: URL, collector: URL? = nil, initialState: Result<USBCollectionState?, Error>) {
        stateURL = stateDirectory.appendingPathComponent("usb-collection.json")
        collectorOverride = collector
        do {
            let state = try initialState.get()
            queue = state?.queue ?? []
            isPaused = state != nil
        } catch { storageError = error.localizedDescription; errorMessage = storageError }
    }

    func attach(library: LibraryStore, destination: @escaping () -> URL?, autoImport: @escaping () -> Bool,
                clientID: @escaping () -> String = { "" }, admissionBlocked: @escaping () -> Bool = { false }) {
        self.library = library; self.destination = destination; self.autoImport = autoImport
        self.clientID = clientID; self.admissionBlocked = admissionBlocked
        if !isBusy, !mutationsBlocked, queue.contains(where: { $0.pendingRecovery != nil }) {
            isBusy = true; isRecovering = true
            task = Task {
                defer { task = nil; isBusy = false; isRecovering = false }
                do { try await reconcilePendingCopies() }
                catch { errorMessage = error.localizedDescription }
            }
        }
    }

    private var script: URL? {
        if let collectorOverride { return collectorOverride }
        if let url = Bundle.main.url(forResource: "usb_collect", withExtension: "py") { return url }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: "usb_collect", withExtension: "py", subdirectory: "Resources")
        #else
        return nil
        #endif
    }

    private func consume(_ arguments: [String], receive: (GCSCollectorEvent) throws -> Void) async throws {
        guard let script else { throw AnalysisError.unavailable("Le collecteur USB est absent du moteur.") }
        let exit = USBProcessExit()
        do {
            for try await event in GCSProcessService.events(script: script, arguments: arguments,
                writerLibrary: library?.storageDirectory, onProcessExit: { Task { await exit.finish() } }) {
                try Task.checkCancellation()
                if event.event == "error" { throw AnalysisError.engine(event.message ?? "Échec de la collecte USB.") }
                try receive(event)
            }
            await exit.wait()
            try Task.checkCancellation()
        } catch {
            // Cancellation of AsyncStream can return before SIGTERM has closed
            // the descriptor. Keep the UI/maintenance gate until actual exit.
            await exit.wait()
            throw error
        }
    }

    func refreshPorts() {
        guard !isBusy, !mutationsBlocked else { return }
        isBusy = true; isReadingInventory = true; errorMessage = nil
        task = Task {
            defer { task = nil; isBusy = false; isReadingInventory = false }
            do {
                var found: [USBSerialPort]?
                try await consume(["ports"]) { event in if event.event == "ports" { found = event.ports } }
                guard let found else { throw AnalysisError.engine("Liste des ports USB absente.") }
                ports = found
                if !ports.contains(where: { $0.path == port }) { port = ports.first?.path ?? ""; invalidateInventory() }
                message = ports.isEmpty ? "Aucun port serial détecté. Branchez le drone puis actualisez." : "Sélectionnez le port du drone, puis lisez ses logs."
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func invalidateInventory() { device = nil; logs = []; selection = []; inventoryPort = nil; inventoryBaud = nil }

    func readInventory() {
        guard !isBusy, !mutationsBlocked, !port.isEmpty else { return }
        let selectedPort = port, selectedBaud = baud
        invalidateInventory(); isBusy = true; isReadingInventory = true; errorMessage = nil; message = "Identification du drone USB et lecture des logs…"
        task = Task {
            defer { task = nil; isBusy = false; isReadingInventory = false }
            do {
                var foundDevice: USBLogDevice?, foundLogs: [USBLogEntry]?
                try await consume(["inventory", "--device", selectedPort, "--baud", String(selectedBaud)]) { event in
                    if event.event == "usb_inventory" { foundDevice = event.device; foundLogs = event.logs }
                }
                guard let foundDevice, let foundLogs,
                      !foundDevice.identity.isEmpty, foundLogs.count <= 100_000,
                      Set(foundLogs.map(\.id)).count == foundLogs.count,
                      foundLogs.allSatisfy({ (0...65535).contains($0.id) && $0.size >= 0 && $0.timeUTC >= 0 }) else {
                    throw AnalysisError.engine("Inventaire USB incomplet ou invalide.")
                }
                device = foundDevice; logs = foundLogs; inventoryPort = selectedPort; inventoryBaud = selectedBaud
                message = "\(foundLogs.count) logs · appareil identifié. Ajoutez les fichiers souhaités à la file."
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func enqueueSelected() async {
        guard canAdd, let device, let folder = destination?() else { return }
        let selectedLogs = Set(logs.filter { selection.contains($0.id) })
        let sameDestination = queue.indices.filter {
            queue[$0].device.identity == device.identity && queue[$0].destination == folder.path
        }
        let known = Set(sameDestination.map { queue[$0].log })
        let repairs = sameDestination.filter {
            queue[$0].analysisPending == true && !queue[$0].isActive && selectedLogs.contains(queue[$0].log)
        }
        for index in repairs {
            queue[index].state = "queued"
            queue[index].error = nil
        }
        if let first = repairs.first { selectedRepairID = queue[first].id }
        let client = clientID?() ?? ""
        let additions = logs.filter { selection.contains($0.id) && !known.contains($0) }
            .map { USBLogTransfer(device: device, log: $0, destination: folder.path, clientID: client) }
        queue.append(contentsOf: additions)
        selection = []
        guard await persist() else { return }
        message = repairs.isEmpty ? "\(additions.count) logs ajoutés à la file USB."
            : "\(repairs.count) demandes existantes à reprendre · \(additions.count) nouveaux logs."
        runQueue()
    }

    func pause() { isPaused = true; message = "Pause après le fichier en cours. Vous pouvez préparer les sélections suivantes." }

    func resume() async {
        guard canResume else { return }
        if queue.contains(where: { $0.pendingRecovery != nil }) {
            isBusy = true; isRecovering = true
            do { try await reconcilePendingCopies() }
            catch { isBusy = false; isRecovering = false; errorMessage = error.localizedDescription; return }
            isBusy = false; isRecovering = false
            guard canResume else { return }
        }
        let identity = hasCurrentInventory ? device?.identity : nil
        var updated = queue
        for index in updated.indices where updated[index].analysisPending == true ||
            (updated[index].device.identity == identity && ["failed", "interrupted"].contains(updated[index].state)) {
            updated[index].state = "queued"; updated[index].error = nil
        }
        queue = updated
        isPaused = false
        guard await persist() else { return }
        runQueue()
    }

    func stop() {
        isPaused = true
        task?.cancel()
        message = "Arrêt demandé. Les demandes restent dans la file ; la reprise sera explicite."
    }

    func waitUntilIdle() async {
        while let current = task { await current.value }
        if pendingWrites > 0 {
            await withCheckedContinuation { continuation in fileIO.async { continuation.resume() } }
        }
    }

    func removeClientAttribution(_ id: String) async throws {
        guard !isBusy else { throw AnalysisError.engine("Arrêtez la collecte USB avant de supprimer ce client.") }
        var updated = queue
        for index in updated.indices where updated[index].clientID == id { updated[index].clientID = "" }
        queue = updated
        if !queue.isEmpty { try await save() }
    }

    func reconcileClientAttributions(validIDs: Set<String>) async throws {
        guard !isBusy else { throw AnalysisError.engine("Attendez la fin de la collecte USB avant de recharger les clients.") }
        var updated = queue
        for index in updated.indices {
            if let id = updated[index].clientID, !id.isEmpty, !validIDs.contains(id) { updated[index].clientID = "" }
        }
        queue = updated
        if !queue.isEmpty { try await save() }
    }

    private func reconcilePendingCopies(duringMaintenance: Bool = false) async throws {
        let directory = stateURL.deletingLastPathComponent()
        for index in queue.indices {
            let job = queue[index]
            guard let pending = job.pendingRecovery else { continue }
            guard let library, !library.isReadOnly, !library.isStartupBlocked else {
                throw AnalysisError.engine("La file USB est en lecture seule.")
            }
            let copy = try await USBLocalCopy.reconcile(job, in: directory)
            var resolved = job
            if let copy {
                resolved.localPath = copy.path; resolved.bytes = job.log.size
                resolved.analysisPending = true; resolved.state = "interrupted"; resolved.error = nil
            } else {
                resolved.localPath = pending.previousPath; resolved.bytes = pending.previousBytes
            }
            resolved.pendingRecovery = nil
            queue[index] = resolved
            do { try await save(duringMaintenance: duringMaintenance) }
            catch { queue[index] = job; throw error }
        }
    }

    /// Explicitly analyse a copy-only job, or reconnect a pending job to a
    /// selected ULog. Recheck the bytes before changing its persisted path.
    func analyzeCopy(id: String, at url: URL? = nil) async {
        guard library != nil, !isBusy, !mutationsBlocked, let job = queue.first(where: { $0.id == id }),
              job.state == "downloaded" || job.analysisPending == true else { return }
        guard job.pendingRecovery == nil else {
            errorMessage = "Reprenez la récupération USB en attente avant de choisir une autre copie."
            return
        }
        let originalGeneration = generation
        let directory = stateURL.deletingLastPathComponent()
        isBusy = true; isRecovering = true
        task = Task {
            var queued = false
            defer {
                task = nil; isBusy = false; isRecovering = false
                if queued { runQueue(selectedID: id) }
            }
            guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
            let prior = queue[index]
            var reserved = false
            do {
                if let url {
                    // Publish the private directory and historical proof before
                    // creating any files. A killed writer always has an owner.
                    var intent = job
                    intent.pendingRecovery = USBLogTransfer.PendingRecovery(job)
                    intent.localPath = try USBLocalCopy.recoveryFile(for: intent, in: directory).path
                    intent.bytes = job.log.size
                    queue[index] = intent
                    try await save()
                    reserved = true
                    _ = try await USBLocalCopy.recover(intent, from: url, in: directory)
                } else if await USBLocalCopy.inspect(job) != .verified {
                    throw AnalysisError.engine("Copie USB indisponible ou différente du SHA historique.")
                }
                try Task.checkCancellation()
                guard !mutationsBlocked, generation == originalGeneration else { throw CancellationError() }
                let intent = queue[index]
                queue[index].pendingRecovery = nil
                queue[index].bytes = job.log.size
                queue[index].analysisPending = true
                queue[index].state = "queued"
                queue[index].error = nil
                do { try await save() }
                catch { queue[index] = intent; throw error }
                queued = true
            } catch {
                errorMessage = error.localizedDescription
                if reserved {
                    // Keep the reservation in memory/on disk if the writer still
                    // cannot checkpoint. Reconciliation can be retried at reopen.
                    do { try await reconcilePendingCopies() }
                    catch { errorMessage = error.localizedDescription }
                } else { queue[index] = prior }
            }
        }
        await task?.value
    }

    private func runQueue(selectedID: String? = nil) {
        guard !isBusy, (!isPaused || selectedID != nil), !mutationsBlocked else { return }
        let identity = hasCurrentInventory ? device?.identity : nil
        let preferred = selectedID ?? selectedRepairID
        let preferredIndex = preferred.flatMap { id in queue.firstIndex { $0.id == id && $0.state == "queued" } }
        guard let index = preferredIndex ?? queue.firstIndex(where: {
            $0.state == "queued" && (selectedID == nil || $0.id == selectedID)
                && ($0.analysisPending == true || $0.device.identity == identity)
        }) else {
            if queue.contains(where: { $0.state == "queued" && $0.device.identity != identity }) {
                isPaused = true
                message = "Cet appareil est terminé. Branchez le suivant, lisez ses logs puis reprenez sa file."
            }
            return
        }
        let job = queue[index], selectedPort = port, selectedBaud = baud
        if selectedRepairID == job.id { selectedRepairID = nil }
        let inventoryMatches = identity == job.device.identity && logs.contains(job.log)
        queue[index].state = job.analysisPending == true ? "importing" : "downloading"
        if job.analysisPending != true { queue[index].bytes = 0 }
        queue[index].error = nil
        errorMessage = nil
        isBusy = true
        task = Task {
            do {
                try await save()
                try Task.checkCancellation()
                var needsDownload = true
                if job.analysisPending == true {
                    let availability = await USBLocalCopy.inspect(job)
                    try Task.checkCancellation()
                    needsDownload = availability != .verified
                    if needsDownload {
                        guard inventoryMatches, job.sha256 != nil else {
                            throw AnalysisError.engine("Copie USB indisponible ou modifiée. Retrouvez la copie ou reconnectez le même appareil et lisez ses logs.")
                        }
                        queue[index].state = "downloading"
                        queue[index].bytes = 0
                        try await save()
                    } else {
                        queue[index].bytes = job.log.size
                    }
                }
                if needsDownload {
                    var receipt: (path: String, hash: String)?
                    var args = ["download", "--device", selectedPort, "--baud", String(selectedBaud),
                                "--identity", job.device.identity, "--log-id", String(job.log.id),
                                "--time-utc", String(job.log.timeUTC), "--size", String(job.log.size), "--destination", job.destination]
                    if let expected = job.sha256 {
                        args += ["--expected-sha256", expected]
                    }
                    try await consume(args) { event in
                        if event.event == "progress" { queue[index].bytes = min(job.log.size, max(queue[index].bytes, event.bytes ?? 0)) }
                        if event.event == "downloaded" {
                            guard event.bytes == job.log.size, let path = event.localPath, let hash = event.sha256,
                                  hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                                  URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: job.destination).standardizedFileURL.path + "/") else {
                                throw AnalysisError.engine("Confirmation USB incomplète.")
                            }
                            guard job.sha256 == nil || job.sha256 == hash else {
                                throw AnalysisError.engine("Le contenu reçu diffère du SHA historique du log USB.")
                            }
                            receipt = (path, hash)
                        }
                    }
                    guard let receipt else { throw AnalysisError.engine("Aucun fichier USB complet reçu.") }
                    queue[index].localPath = receipt.path
                    queue[index].sha256 = receipt.hash
                    queue[index].bytes = job.log.size
                    queue[index].analysisPending = job.analysisPending ?? (autoImport?() == true)
                    queue[index].state = "downloaded"
                    try await save()
                }
                if queue[index].analysisPending == true {
                    guard let path = queue[index].localPath, let hash = queue[index].sha256 else {
                        throw AnalysisError.engine("La preuve de la copie USB est introuvable.")
                    }
                    guard let library else { throw AnalysisError.unavailable("Ouvrez la bibliothèque pour analyser ce log.") }
                    queue[index].state = "importing"
                    let result = try await library.importCollectedFolder(URL(fileURLWithPath: path), expectedLogID: hash, clientID: job.clientID ?? "")
                    try Task.checkCancellation()
                    guard let log = result.logs.first(where: { $0.id == hash }), log.status != "error",
                          log.metadata["parserVersion"] == AnalysisService.parserVersion else {
                        throw AnalysisError.engine("Copie USB conservée, mais analyse ULog en échec.")
                    }
                    queue[index].state = "complete"
                    queue[index].analysisPending = false
                }
                message = "\(queue[index].localFilename) récupéré et vérifié."
            } catch {
                queue[index].state = Task.isCancelled ? "interrupted" : "failed"
                queue[index].error = error.localizedDescription; errorMessage = error.localizedDescription
                // Explicit retry after unplug/identity errors. Do not spend other
                // queued requests on a port which may now belong to another boat.
                isPaused = true
            }
            let saved = await persist()
            task = nil; isBusy = false
            if saved { runQueue() }
        }
    }

    nonisolated static func readSnapshot(stateDirectory: URL) throws -> USBCollectionState? {
        let url = stateDirectory.appendingPathComponent("usb-collection.json")
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        var saved = try JSONDecoder().decode(USBCollectionState.self, from: data)
        guard saved.schemaVersion == 1, Set(saved.queue.map(\.id)).count == saved.queue.count else { throw AnalysisError.engine("File USB incompatible ou endommagée.") }
        var recovered = saved.queue
        for index in recovered.indices where recovered[index].isActive {
            if recovered[index].state == "importing", recovered[index].localPath != nil, recovered[index].sha256 != nil {
                recovered[index].analysisPending = true
            }
            recovered[index].state = "interrupted"
        }
        saved.queue = recovered
        return saved
    }

    private func save(duringMaintenance: Bool = false) async throws {
        if let storageError { throw AnalysisError.engine(storageError) }
        // Admission closes before the owning library asks us to drain. Saving
        // an already admitted, now idle queue must remain possible under that
        // gate; read-only, startup and damaged storage never permit a write.
        guard library?.isReadOnly != true, library?.isStartupBlocked != true,
              duringMaintenance || !mutationsBlocked else {
            throw AnalysisError.engine("Bibliothèque occupée ou en lecture seule.")
        }
        var saved = USBCollectionState(); saved.queue = queue
        // The library owns this directory. Never recreate a disconnected root.
        let snapshot = saved, url = stateURL
        pendingWrites += 1
        defer { pendingWrites -= 1 }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            fileIO.async {
                continuation.resume(with: Result { try JSONEncoder().encode(snapshot).write(to: url, options: .atomic) })
            }
        }
    }

    @discardableResult private func persist() async -> Bool {
        do { try await save(); return true }
        catch { errorMessage = "File USB non enregistrée : \(error.localizedDescription)"; isPaused = true; return false }
    }

    func flushForMaintenance() async throws {
        guard !isBusy else { throw AnalysisError.engine("Arrêtez la collecte USB avant cette opération.") }
        if queue.contains(where: { $0.pendingRecovery != nil }) { try await reconcilePendingCopies(duringMaintenance: true) }
        if !queue.isEmpty || FileManager.default.fileExists(atPath: stateURL.path) { try await save(duringMaintenance: true) }
    }

    func reloadAfterRestore() async throws {
        guard !isBusy else { throw AnalysisError.engine("La collecte USB est encore active.") }
        generation += 1
        selectedRepairID = nil
        invalidateInventory(); storageError = nil; isPaused = true
        let directory = stateURL.deletingLastPathComponent()
        do {
            let state = try await withCheckedThrowingContinuation { continuation in
                fileIO.async { continuation.resume(with: Result { try Self.readSnapshot(stateDirectory: directory) }) }
            }
            queue = state?.queue ?? []
            if !queue.isEmpty { try await reconcilePendingCopies(duringMaintenance: true) }
        } catch { storageError = error.localizedDescription; errorMessage = storageError; throw error }
    }
}
