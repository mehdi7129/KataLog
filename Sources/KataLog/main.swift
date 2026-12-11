import AppKit
import SwiftUI
import KataLogCore

@main
enum KataLogLauncher {
    @MainActor static func main() {
        SupportedPlatform.requireForLaunch()
        KataLogApp.main()
    }
}

struct KataLogApp: App {
    @NSApplicationDelegateAdaptor(KataLogApplicationDelegate.self) private var applicationDelegate
    @StateObject private var library = LibraryStore(pagedNavigation: AppPreviewConfiguration().showReviewUI)
    @State private var gcs: GCSStore?
    @State private var opening: Task<GCSStore, Never>?
    @StateObject private var updates = UpdateStore()

    var body: some Scene {
        WindowGroup("KataLog") {
            Group {
                if let gcs {
                    if AppPreviewConfiguration().showReviewUI {
                        Workspace06View(library: library, gcs: gcs, updates: updates)
                    } else {
                        LegacyWorkspaceView(store: library, gcs: gcs)
                    }
                } else {
                    ProgressView("Ouverture des files de collecte…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task {
                applicationDelegate.library = library
                guard gcs == nil else { return }
                if opening == nil {
                    opening = Task {
                        await library.waitForStartupRecovery()
                        return await GCSStore.open(in: library.storageDirectory, afterStartupRecovery: library.recoveredAtStartup)
                    }
                }
                guard let loaded = await opening?.value, !Task.isCancelled, !applicationDelegate.terminating else { return }
                loaded.attach(library: library)
                applicationDelegate.gcs = loaded
                gcs = loaded
                opening = nil
            }
        }
            .defaultSize(width: 1440, height: 980)
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("Rechercher une mise à jour…") { updates.checkForUpdates() }
                        .disabled(!updates.canCheck)
                }
            }
    }
}
