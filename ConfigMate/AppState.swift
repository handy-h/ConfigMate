import AppKit
import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published var items: [ScannedItem] = []
    @Published var selectedIDs: Set<String> = []
    @Published var destinationURL: URL?
    @Published var isBusy = false
    @Published var hasScanned = false
    @Published var alertTitle: String?
    @Published var alertMessage: String?

    @Published var restoreSession: RestoreSession?
    @Published var restoreSelectedIDs: Set<String> = []

    @Published var language: LanguagePreference {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "languagePreference") }
    }

    let home: URL
    let store: StateStore
    private(set) var customItems: [CustomItem] = []

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         store: StateStore = StateStore()) {
        self.home = home
        self.store = store
        let raw = UserDefaults.standard.string(forKey: "languagePreference") ?? "auto"
        self.language = LanguagePreference(rawValue: raw) ?? .auto
        self.customItems = store.loadCustomItems()
        if let saved = UserDefaults.standard.string(forKey: "backupDestination") {
            self.destinationURL = URL(fileURLWithPath: saved)
        }
    }

    func t(_ key: String) -> String { L10n.t(key, language) }

    var selectedItems: [ScannedItem] {
        items.filter { selectedIDs.contains($0.id) && $0.isSelectable }
    }

    var selectedRimeStale: Bool {
        selectedItems.contains { $0.kind == .rime && $0.rimeSnapshotStale }
    }

    // MARK: Scanning

    func scan() {
        guard !isBusy else { return }
        isBusy = true
        let home = self.home
        let hashes = store.loadLastBackupHashes()
        let customs = customItems
        Task.detached(priority: .userInitiated) {
            let scanned = Scanner(home: home, lastBackupHashes: hashes)
                .scan(customItems: customs)
            await MainActor.run {
                self.items = scanned
                self.selectedIDs = Set(scanned.filter(\.isSelectable).map(\.id))
                self.hasScanned = true
                self.isBusy = false
            }
        }
    }

    // MARK: Backup

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            destinationURL = url
            UserDefaults.standard.set(url.path, forKey: "backupDestination")
        }
    }

    func performBackup() {
        guard let destinationURL, !selectedItems.isEmpty, !isBusy else { return }
        isBusy = true
        let toBackUp = selectedItems
        let store = self.store
        Task.detached(priority: .userInitiated) {
            do {
                let result = try BackupEngine(appVersion: BackupEngine.currentAppVersion)
                    .createBackup(items: toBackUp, destinationDirectory: destinationURL)
                var hashes = store.loadLastBackupHashes()
                for item in result.manifest.items {
                    hashes[item.id] = item.itemHash
                }
                try store.saveLastBackupHashes(hashes)
                await MainActor.run {
                    self.isBusy = false
                    self.alertTitle = self.t("backupSuccess")
                    self.alertMessage = result.zipURL.path
                    self.scan()
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.alertTitle = self.t("backupFailed")
                    self.alertMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: Restore

    func chooseRestoreZip() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isBusy = true
        let home = self.home
        let preRestore = store.preRestoreDirectory
        Task.detached(priority: .userInitiated) {
            do {
                let session = try RestoreEngine(home: home, preRestoreBaseDirectory: preRestore)
                    .inspect(zipURL: url)
                await MainActor.run {
                    self.restoreSession = session
                    self.restoreSelectedIDs = Set(session.manifest.items.map(\.id))
                    self.isBusy = false
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.alertTitle = self.t("restoreFailed")
                    self.alertMessage = error.localizedDescription
                }
            }
        }
    }

    func performRestore() {
        guard let session = restoreSession, !restoreSelectedIDs.isEmpty, !isBusy else { return }
        isBusy = true
        let home = self.home
        let preRestore = store.preRestoreDirectory
        let selected = restoreSelectedIDs
        Task.detached(priority: .userInitiated) {
            do {
                let report = try RestoreEngine(home: home, preRestoreBaseDirectory: preRestore)
                    .restore(session: session, selectedItemIDs: selected)
                await MainActor.run {
                    self.isBusy = false
                    var lines = ["\(self.t("restoredFiles")): \(report.restoredFileCount)"]
                    if !report.skippedFiles.isEmpty {
                        lines.append("\(self.t("skippedFiles")): \(report.skippedFiles.count)")
                    }
                    if let dir = report.preRestoreDirectory {
                        lines.append("\(self.t("preRestoreSaved")): \(dir.path)")
                    }
                    if report.rimeRestored {
                        lines.append(self.t("rimeRestorePrompt"))
                    }
                    if !report.redactedFilesRestored.isEmpty {
                        lines.append(self.t("redactedRestoreNote"))
                        lines.append(report.redactedFilesRestored
                            .map { "~/\($0)" }.joined(separator: "\n"))
                    }
                    self.alertTitle = self.t("restoreSuccess")
                    self.alertMessage = lines.joined(separator: "\n")
                    self.scan()
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.alertTitle = self.t("restoreFailed")
                    self.alertMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: Custom items

    func addCustomItem() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = home
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let relative = PathSafety.relativePath(of: url, to: home), !relative.isEmpty else {
            alertTitle = t("error")
            alertMessage = t("customOutsideHome")
            return
        }
        if !Scanner.sensitivePaths(under: url).isEmpty {
            alertTitle = t("error")
            alertMessage = t("customSensitive")
            return
        }
        if customItems.contains(where: { $0.relativePath == relative }) {
            alertTitle = t("error")
            alertMessage = t("customAlreadyAdded")
            return
        }
        customItems.append(CustomItem(
            id: "custom-\(UUID().uuidString)",
            name: url.lastPathComponent,
            relativePath: relative))
        try? store.saveCustomItems(customItems)
        scan()
    }

    func removeCustomItem(id: String) {
        customItems.removeAll { $0.id == id }
        try? store.saveCustomItems(customItems)
        scan()
    }
}
