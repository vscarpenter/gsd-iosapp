import SwiftUI
import UniformTypeIdentifiers
import GSDModel
import GSDStore

/// Data & Storage settings: export (ShareLink), import (.fileImporter → Replace/Merge),
/// and Erase All (type-RESET + export-first prompt). Rendered as `Form` sections so it can
/// be embedded in `SettingsView` or shown standalone. All actions go through the store.
struct DataStorageView: View {
    @Environment(TaskStore.self) private var store
    @Environment(SyncCoordinator.self) private var sync

    @State private var exportURL: URL?
    @State private var showImporter = false
    @State private var pendingImportData: Data?
    @State private var showModePicker = false
    @State private var showEraseAlert = false
    @State private var resetConfirmText = ""
    @State private var statusMessage: String?

    var body: some View {
        Group {
            Section(String(localized: "Export")) {
                if let exportURL {
                    ShareLink(item: exportURL, preview: SharePreview(String(localized: "GSD Tasks"))) {
                        Label(String(localized: "Share Export File"), systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    _Concurrency.Task { exportURL = await makeExportURL() }
                } label: {
                    Label(String(localized: "Prepare Export"), systemImage: "doc.badge.arrow.up")
                }
            }

            Section(String(localized: "Import")) {
                Button {
                    showImporter = true
                } label: {
                    Label(String(localized: "Import Tasks…"), systemImage: "square.and.arrow.down")
                }
                if let statusMessage {
                    Text(statusMessage).font(.footnote).foregroundStyle(Surface.ink3)
                }
            }

            Section {
                Button(role: .destructive) {
                    resetConfirmText = ""
                    showEraseAlert = true
                } label: {
                    Label(String(localized: "Erase All Data"), systemImage: "trash")
                }
            } footer: {
                Text(String(localized: "Erasing removes all tasks, Saved items, archived items, the Trash, custom views, pins, and your feedback draft, and resets archive settings. If you're signed in, it also deletes your synced tasks, so they're gone from your other devices too. Your appearance, notification, and sharing settings are kept. Export first if you want a backup."))
            }
        }
        .onAppear { cleanupExportFile() }      // clear any stale export from a previous session
        .onDisappear { cleanupExportFile() }   // don't leave a plaintext task dump in tmp/
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            handleImportPick(result)
        }
        .confirmationDialog(String(localized: "Import Mode"), isPresented: $showModePicker, titleVisibility: .visible) {
            Button(String(localized: "Merge (keep existing)")) { runImport(mode: .merge) }
            Button(String(localized: "Replace (erase existing)"), role: .destructive) { runImport(mode: .replace) }
            Button(String(localized: "Cancel"), role: .cancel) { pendingImportData = nil }
        } message: {
            Text(String(localized: "Merge keeps your current tasks and Saved items and adds the imported ones. Replace deletes your current tasks and Saved items first — and, if you're signed in, deletes them on all your devices."))
        }
        .alert(String(localized: "Erase All Data"), isPresented: $showEraseAlert) {
            TextField(String(localized: "Type RESET to confirm"), text: $resetConfirmText)
            Button(String(localized: "Erase"), role: .destructive) {
                guard resetConfirmText == "RESET" else { return }
                _Concurrency.Task {
                    let ok = await sync.eraseEverywhere(store: store)
                    statusMessage = ok ? String(localized: "All data erased.")
                                       : String(localized: "Couldn't erase right now — check your connection and try again. Nothing was removed from this device.")
                }
            }
            .disabled(resetConfirmText != "RESET")
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This cannot be undone and, if you're signed in, erases your tasks on all your devices. Type RESET to confirm. Consider exporting first."))
        }
    }

    /// Write the export JSON to a temp `.json` file so `ShareLink(item: URL)` (URL is
    /// `Transferable`, FileDocument is not) can share it with a real filename. The file is a
    /// full plaintext dump of the user's tasks, so it gets `.completeFileProtection` and is
    /// deleted when the view goes away (`cleanupExportFile`) — never left in tmp/ indefinitely.
    /// Async because the export now reads the archive, trash and smart-view stores as well
    /// as the live tasks — a backup that carries only `tasks` is the bug this fixed.
    private func makeExportURL() async -> URL? {
        let data: Data
        do {
            data = try await store.exportJSON()
        } catch {
            statusMessage = String(localized: "Couldn’t prepare the export file: \(error.localizedDescription)")
            return nil
        }
        let url = exportFileURL
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            statusMessage = String(localized: "Couldn’t prepare the export file.")
            return nil
        }
    }

    private var exportFileURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("GSD-Tasks.json")
    }

    private func cleanupExportFile() {
        exportURL = nil
        try? FileManager.default.removeItem(at: exportFileURL)
    }

    private func handleImportPick(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else { return }
        // Security-scoped resource: a file picked outside the sandbox must be opened
        // within a start/stop access pair.
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            statusMessage = String(localized: "Couldn’t read that file."); return
        }
        pendingImportData = data
        showModePicker = true
    }

    private func runImport(mode: TaskStore.ImportMode) {
        guard let data = pendingImportData else { return }
        pendingImportData = nil
        if mode == .replace && sync.isE2EEPaused {
            statusMessage = String(localized: "Unlock your encryption vault in Settings before replacing all tasks.")
            return
        }
        _Concurrency.Task {
            do {
                let result = try await store.importTasks(data, mode: mode)
                if mode == .replace { await sync.flushAfterReplace() }   // §3.4 drain cleared-task deletes under the gate
                statusMessage = result.skipped == 0
                    ? String(localized: "Imported \(result.tasks.count) tasks.")
                    : String(localized: "Imported \(result.tasks.count) tasks (\(result.skipped) skipped).")
            } catch ImportError.malformed {
                // Not a GSD backup, or one with no row this app can import. Nothing was changed.
                statusMessage = String(localized: "Couldn’t read that file.")
            } catch {
                statusMessage = String(localized: "Import failed: \(error.localizedDescription)")
            }
        }
    }
}
