import AppKit
import Foundation

private final class OperationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private struct OperationContext: Sendable {
    let id: UUID
    let cancellation: OperationCancellation
}

private enum RestoreTemporaryCleaner {
    static func remove(_ url: URL?) throws {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    static func cleanupError(_ url: URL?) -> Error? {
        do {
            try remove(url)
            return nil
        } catch {
            return error
        }
    }
}

private enum CustomItemValidationError: Error {
    case root
    case outsideHome
    case sensitive
    case alreadyAdded
    case overlap
    case missing
    case unreadable
}

private enum CustomItemValidator: Sendable {
    private static let blockedRoots: Set<String> = [
        "library", "library/keychains", "library/cookies", "library/mail",
        "library/messages", "library/safari", "library/accounts",
        "library/identityservices", ".trash",
    ]

    static func validate(
        url: URL,
        home: URL,
        existing: [CustomItem],
        shouldCancel: @Sendable () -> Bool
    ) throws -> CustomItem {
        if shouldCancel() { throw ConfigMateError.cancelled }
        let standardized = url.standardizedFileURL
        let standardizedHome = home.standardizedFileURL
        if standardized.path == "/" || standardized.path == standardizedHome.path {
            throw CustomItemValidationError.root
        }
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            throw CustomItemValidationError.missing
        }
        guard let relative = PathSafety.relativePath(of: standardized, to: standardizedHome),
              !relative.isEmpty else {
            throw CustomItemValidationError.outsideHome
        }

        let resolved = standardized.resolvingSymlinksInPath().standardizedFileURL
        let resolvedHome = standardizedHome.resolvingSymlinksInPath().standardizedFileURL
        guard let resolvedRelative = PathSafety.relativePath(of: resolved, to: resolvedHome),
              !resolvedRelative.isEmpty else {
            throw CustomItemValidationError.outsideHome
        }
        guard let values = try? standardized.resourceValues(
            forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) else {
            throw CustomItemValidationError.unreadable
        }
        if values.isSymbolicLink == true { throw CustomItemValidationError.sensitive }

        for candidate in Set([relative, resolvedRelative]) {
            let normalized = candidate.lowercased()
            if blockedRoots.contains(normalized) { throw CustomItemValidationError.root }
        }

        var builtInPaths = Catalog.definitions(home: standardizedHome).flatMap(\.relativePaths)
        if let installation = RimeSupport.installation(home: standardizedHome) {
            let snapshot = RimeSupport.snapshotURL(home: standardizedHome, installation: installation)
            if let snapshotRelative = PathSafety.relativePath(of: snapshot, to: standardizedHome) {
                builtInPaths.append(snapshotRelative)
            }
        }
        for builtIn in builtInPaths where pathsOverlap(relative, builtIn)
            || pathsOverlap(resolvedRelative, builtIn) {
            throw CustomItemValidationError.overlap
        }
        for item in existing {
            var existingPaths = [item.relativePath]
            let existingResolved = standardizedHome.appendingPathComponent(item.relativePath)
                .resolvingSymlinksInPath().standardizedFileURL
            if let resolvedExisting = PathSafety.relativePath(of: existingResolved, to: resolvedHome) {
                existingPaths.append(resolvedExisting)
            }
            if existingPaths.contains(where: { equivalent(relative, $0) || equivalent(resolvedRelative, $0) }) {
                throw CustomItemValidationError.alreadyAdded
            }
            if existingPaths.contains(where: {
                pathsOverlap(relative, $0) || pathsOverlap(resolvedRelative, $0)
            }) {
                throw CustomItemValidationError.overlap
            }
        }

        if try containsSensitivePath(
            at: standardized, home: standardizedHome, shouldCancel: shouldCancel) {
            throw CustomItemValidationError.sensitive
        }
        if shouldCancel() { throw ConfigMateError.cancelled }
        return CustomItem(
            id: "custom-\(UUID().uuidString)",
            name: standardized.lastPathComponent,
            relativePath: relative)
    }

    private static func equivalent(_ first: String, _ second: String) -> Bool {
        collisionKey(first) == collisionKey(second)
    }

    private static func pathsOverlap(_ first: String, _ second: String) -> Bool {
        let a = collisionKey(first)
        let b = collisionKey(second)
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    private static func collisionKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// The scanner's validator is fail-closed and stops at the first unsafe
    /// child. It runs here on the operation's detached task, never on the UI.
    private static func containsSensitivePath(
        at url: URL,
        home: URL,
        shouldCancel: @Sendable () -> Bool
    ) throws -> Bool {
        let found = Scanner.sensitivePaths(
            under: url, home: home, shouldCancel: shouldCancel)
        if shouldCancel() { throw ConfigMateError.cancelled }
        return !found.isEmpty
    }
}

@MainActor
final class AppState: ObservableObject {
    static let largeItemThreshold: Int64 = 100 * 1024 * 1024

    @Published var items: [ScannedItem] = []
    @Published var selectedIDs: Set<String> = []
    @Published var destinationURL: URL?
    @Published private(set) var isBusy = false
    @Published private(set) var isCancelling = false
    @Published private(set) var operationPhaseKey: String?
    @Published private(set) var hasScanned = false
    @Published private(set) var snapshotIsValid = false
    @Published var alertTitle: String?
    @Published var alertMessage: String?

    @Published private(set) var restoreSession: RestoreSession?
    @Published private(set) var restoreSessionID: UUID?
    @Published var restoreSelectedIDs: Set<String> = []

    @Published var language: LanguagePreference {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "languagePreference")
            updateFormatterLocale()
        }
    }

    let home: URL
    let store: StateStore
    private(set) var customItems: [CustomItem] = []
    private var lastBackupHashes: [String: String] = [:]
    private var knownItemIDs: Set<String> = []
    private var currentOperation: OperationContext?

    private let dateFormatter = DateFormatter()
    private let isoFormatter = ISO8601DateFormatter()
    private let fractionalISOFormatter = ISO8601DateFormatter()
    private let sizeNumberFormatter = NumberFormatter()

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         store: StateStore = StateStore()) {
        self.home = home
        self.store = store
        let raw = UserDefaults.standard.string(forKey: "languagePreference") ?? "auto"
        self.language = LanguagePreference(rawValue: raw) ?? .auto

        var warnings: [String] = []
        do {
            self.customItems = try store.loadCustomItemsWithDiagnostics()
        } catch {
            self.customItems = []
            warnings.append(L10n.errorDescription(error, language))
        }
        do {
            self.lastBackupHashes = try store.loadLastBackupHashesWithDiagnostics()
        } catch {
            self.lastBackupHashes = [:]
            warnings.append(L10n.errorDescription(error, language))
        }

        if let saved = UserDefaults.standard.string(forKey: "backupDestination") {
            let savedURL = URL(fileURLWithPath: saved)
            if Self.isValidDirectory(savedURL) {
                self.destinationURL = savedURL
            } else {
                self.destinationURL = nil
                UserDefaults.standard.removeObject(forKey: "backupDestination")
            }
        }

        isoFormatter.formatOptions = [.withInternetDateTime]
        fractionalISOFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short
        sizeNumberFormatter.minimumFractionDigits = 0
        sizeNumberFormatter.maximumFractionDigits = 1
        updateFormatterLocale()

        if !warnings.isEmpty {
            alertTitle = t("stateWarning")
            alertMessage = warnings.joined(separator: "\n\n")
        }
    }

    func t(_ key: String) -> String { L10n.t(key, language) }

    func localizedIssue(_ issue: String) -> String {
        L10n.localizedTextOrKey(issue, language)
    }

    func itemName(id: String, fallback: String, kind: ItemKind) -> String {
        guard kind != .custom else { return fallback }
        let key = "item.\(id)"
        return L10n.hasKey(key) ? t(key) : fallback
    }

    func itemName(_ item: ScannedItem) -> String {
        itemName(id: item.id, fallback: item.name, kind: item.kind)
    }

    func itemName(_ item: ManifestItem) -> String {
        itemName(id: item.id, fallback: item.name, kind: item.kind)
    }

    var selectedItems: [ScannedItem] {
        guard snapshotIsValid else { return [] }
        return items.filter { selectedIDs.contains($0.id) && $0.isSelectable }
    }

    var selectedRimeStale: Bool {
        selectedItems.contains { $0.kind == .rime && $0.rimeSnapshotStale }
    }

    var selectedTotalSize: Int64 {
        SizeMath.sum(selectedItems.map(\.totalSize))
    }

    func isLarge(_ item: ScannedItem) -> Bool {
        item.totalSize >= Self.largeItemThreshold
    }

    // MARK: Formatting (cached and tied to the UI language)

    private func updateFormatterLocale() {
        let locale = L10n.locale(language)
        dateFormatter.locale = locale
        sizeNumberFormatter.locale = locale
    }

    func formatDate(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }

    func formatTimestamp(_ timestamp: String) -> String {
        if let date = isoFormatter.date(from: timestamp)
            ?? fractionalISOFormatter.date(from: timestamp) {
            return formatDate(date)
        }
        return timestamp
    }

    func formatSize(_ bytes: Int64) -> String {
        let units = ["size.bytes", "size.kb", "size.mb", "size.gb", "size.tb"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        sizeNumberFormatter.maximumFractionDigits = unit == 0 ? 0 : 1
        let number = sizeNumberFormatter.string(from: NSNumber(value: value))
            ?? String(format: "%.1f", value)
        return "\(number) \(t(units[unit]))"
    }

    // MARK: Operation lifetime and cancellation

    private func beginOperation(phase: String) -> OperationContext? {
        guard !isBusy else { return nil }
        let context = OperationContext(id: UUID(), cancellation: OperationCancellation())
        currentOperation = context
        isBusy = true
        isCancelling = false
        operationPhaseKey = phase
        return context
    }

    private func isCurrent(_ context: OperationContext) -> Bool {
        currentOperation?.id == context.id
    }

    private func updatePhase(_ key: String, for context: OperationContext) {
        guard isCurrent(context), !isCancelling else { return }
        operationPhaseKey = key
    }

    private func finishOperation(_ context: OperationContext) {
        guard isCurrent(context) else { return }
        currentOperation = nil
        isBusy = false
        isCancelling = false
        operationPhaseKey = nil
    }

    func cancelCurrentOperation() {
        guard let operation = currentOperation, !operation.cancellation.isCancelled else { return }
        operation.cancellation.cancel()
        isCancelling = true
        operationPhaseKey = "cancelling"
    }

    func showBusyExitWarning() {
        alertTitle = t("operationInProgress")
        alertMessage = t("busyExitMessage")
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let configError = error as? ConfigMateError, case .cancelled = configError {
            return true
        }
        return false
    }

    // MARK: Scanning

    func scan() {
        guard let context = beginOperation(phase: "stage.scan") else { return }
        let home = self.home
        let hashes = lastBackupHashes
        let customs = customItems
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            let scanned = Scanner(home: home, lastBackupHashes: hashes)
                .scan(customItems: customs, shouldCancel: { cancellation.isCancelled })
            await MainActor.run {
                self.completeScan(scanned, context: context)
            }
        }
    }

    private func completeScan(_ scanned: [ScannedItem], context: OperationContext) {
        guard isCurrent(context) else { return }
        guard !context.cancellation.isCancelled else {
            finishOperation(context)
            return
        }
        let newIDs = Set(scanned.map(\.id))
        var selections = selectedIDs.intersection(newIDs)
        for item in scanned where !knownItemIDs.contains(item.id) {
            if item.isSelectable && !isLarge(item) {
                selections.insert(item.id)
            }
        }
        knownItemIDs.formUnion(newIDs)
        items = scanned
        selectedIDs = selections
        hasScanned = true
        snapshotIsValid = true
        finishOperation(context)
    }

    // MARK: Backup

    private static func isValidDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    func chooseDestination() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, Self.isValidDirectory(url) {
            destinationURL = url
            UserDefaults.standard.set(url.path, forKey: "backupDestination")
        }
    }

    func performBackup() {
        guard !isBusy, snapshotIsValid, hasScanned,
              let destinationURL, !selectedItems.isEmpty else { return }
        guard Self.isValidDirectory(destinationURL) else {
            self.destinationURL = nil
            UserDefaults.standard.removeObject(forKey: "backupDestination")
            alertTitle = t("backupFailed")
            alertMessage = t("destinationMissing")
            return
        }
        guard let context = beginOperation(phase: "stage.backup") else { return }
        let toBackUp = selectedItems
        let store = self.store
        let baseHashes = lastBackupHashes
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            let result: BackupResult
            do {
                result = try BackupEngine(appVersion: BackupEngine.currentAppVersion)
                    .createBackup(
                        items: toBackUp,
                        destinationDirectory: destinationURL,
                        shouldCancel: { cancellation.isCancelled })
            } catch {
                await MainActor.run {
                    self.completeBackupFailure(error, context: context)
                }
                return
            }

            await MainActor.run {
                self.updatePhase("stage.backupHashes", for: context)
            }
            var updatedHashes = baseHashes
            for item in result.manifest.items {
                updatedHashes[item.id] = item.itemHash
            }
            do {
                try store.saveLastBackupHashes(updatedHashes)
                await MainActor.run {
                    self.completeBackup(
                        result, hashes: updatedHashes, hashError: nil, context: context)
                }
            } catch {
                await MainActor.run {
                    self.completeBackup(
                        result, hashes: updatedHashes, hashError: error, context: context)
                }
            }
        }
    }

    private func completeBackupFailure(_ error: Error, context: OperationContext) {
        guard isCurrent(context) else { return }
        finishOperation(context)
        alertTitle = isCancellation(error) ? t("operationCancelled") : t("backupFailed")
        alertMessage = L10n.errorDescription(error, language)
    }

    private func completeBackup(
        _ result: BackupResult,
        hashes: [String: String],
        hashError: Error?,
        context: OperationContext
    ) {
        guard isCurrent(context) else { return }
        if hashError == nil { lastBackupHashes = hashes }
        finishOperation(context)
        if let hashError {
            alertTitle = t("backupSuccessHashesFailed")
            alertMessage = "\(result.zipURL.path)\n\(L10n.errorDescription(hashError, language))"
        } else {
            alertTitle = t("backupSuccess")
            alertMessage = result.zipURL.path
        }
        scan()
    }

    // MARK: Restore

    func chooseRestoreZip() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let context = beginOperation(phase: "stage.restoreInspect") else { return }

        // Selecting a new zip invalidates A before B is inspected. Even a
        // malformed B can therefore never leave A executable.
        let oldExtracted = restoreSession?.extractedDirectory
        invalidateRestoreSelection()
        let home = self.home
        let preRestore = store.preRestoreDirectory
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            do {
                do {
                    try RestoreTemporaryCleaner.remove(oldExtracted)
                } catch {
                    throw ConfigMateError.message(
                        "Unable to remove previous restore temporary directory: \(error.localizedDescription)")
                }
                if cancellation.isCancelled { throw ConfigMateError.cancelled }
                let session = try RestoreEngine(home: home, preRestoreBaseDirectory: preRestore)
                    .inspect(zipURL: url, shouldCancel: { cancellation.isCancelled })
                if cancellation.isCancelled {
                    try? RestoreTemporaryCleaner.remove(session.extractedDirectory)
                    throw ConfigMateError.cancelled
                }
                await MainActor.run {
                    self.completeRestoreInspection(session, context: context)
                }
            } catch {
                await MainActor.run {
                    self.completeRestoreInspectionFailure(error, context: context)
                }
            }
        }
    }

    private func completeRestoreInspection(_ session: RestoreSession, context: OperationContext) {
        guard isCurrent(context) else {
            try? RestoreTemporaryCleaner.remove(session.extractedDirectory)
            return
        }
        guard !context.cancellation.isCancelled else {
            try? RestoreTemporaryCleaner.remove(session.extractedDirectory)
            finishOperation(context)
            return
        }
        restoreSession = session
        restoreSessionID = UUID()
        restoreSelectedIDs = []
        finishOperation(context)
    }

    private func completeRestoreInspectionFailure(_ error: Error, context: OperationContext) {
        guard isCurrent(context) else { return }
        invalidateRestoreSelection()
        finishOperation(context)
        if !isCancellation(error) {
            alertTitle = t("restoreFailed")
            alertMessage = L10n.errorDescription(error, language)
        }
    }

    func restoreConfirmationMessage(sessionID: UUID) -> String {
        guard sessionID == restoreSessionID, let session = restoreSession else {
            return t("restoreSessionChanged")
        }
        let selected = session.manifest.items.filter { restoreSelectedIDs.contains($0.id) }
        let fileCount = selected.reduce(0) { $0 + $1.files.count }
        let directoryCount = selected.reduce(0) { $0 + $1.directories.count }
        let totalSize = SizeMath.sum(selected.map(\.totalSize))
        var lines = [
            "\(t("restoreZip")): \(session.zipURL.path)",
            "\(t("restoreScope")): \(selected.count) \(t("itemsCount")) · \(fileCount) \(t("filesCount")) · \(directoryCount) \(t("directoriesCount")) · \(formatSize(totalSize))",
            t("confirmRestoreMessage"),
            t("restoreMergeSemantics"),
            t("restoreDestructiveWarning"),
        ]
        if selected.contains(where: { $0.kind == .rime }),
           RimeSupport.installation(home: home) == nil {
            lines.append(t("rimeRestoreTargetMissing"))
        }
        return lines.joined(separator: "\n\n")
    }

    func performRestore(sessionID: UUID) {
        guard sessionID == restoreSessionID,
              let session = restoreSession,
              !restoreSelectedIDs.isEmpty,
              !isBusy,
              let context = beginOperation(phase: "stage.restore") else { return }

        // No outcome may leave pre-restore ScannedItem snapshots eligible for
        // backup. A successful fresh scan is required to make backup available.
        snapshotIsValid = false
        let home = self.home
        let preRestore = store.preRestoreDirectory
        let selected = restoreSelectedIDs
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            do {
                let report = try RestoreEngine(home: home, preRestoreBaseDirectory: preRestore)
                    .restore(
                        session: session,
                        selectedItemIDs: selected,
                        shouldCancel: { cancellation.isCancelled })
                let cleanupError = RestoreTemporaryCleaner.cleanupError(session.extractedDirectory)
                await MainActor.run {
                    self.completeRestore(
                        report,
                        sessionID: sessionID,
                        cleanupDescription: cleanupError?.localizedDescription,
                        context: context)
                }
            } catch {
                let cleanupError = RestoreTemporaryCleaner.cleanupError(session.extractedDirectory)
                await MainActor.run {
                    self.completeRestoreFailure(
                        error,
                        sessionID: sessionID,
                        cleanupDescription: cleanupError?.localizedDescription,
                        context: context)
                }
            }
        }
    }

    private func completeRestore(
        _ report: RestoreReport,
        sessionID: UUID,
        cleanupDescription: String?,
        context: OperationContext
    ) {
        guard isCurrent(context) else { return }
        if restoreSessionID == sessionID { invalidateRestoreSelection() }

        var lines = [
            "\(t("restoredFiles")): \(report.restoredFileCount)",
            "\(t("restoredDirectories")): \(report.restoredDirectoryCount)",
        ]
        let didNothing = report.restoredFileCount == 0 && report.restoredDirectoryCount == 0
        if didNothing {
            alertTitle = t("restoreNothing")
        } else if !report.skippedFiles.isEmpty || !report.skippedReasons.isEmpty {
            alertTitle = t("restorePartial")
        } else {
            alertTitle = t("restoreSuccess")
        }
        if !report.skippedFiles.isEmpty {
            lines.append("\(t("skippedFiles")): \(report.skippedFiles.count)")
            lines.append(report.skippedFiles.joined(separator: "\n"))
        }
        if !report.skippedReasons.isEmpty {
            lines.append("\(t("skippedReasons")):")
            lines.append(report.skippedReasons.map { localizedIssue($0) }.joined(separator: "\n"))
        }
        if let dir = report.preRestoreDirectory {
            lines.append("\(t("preRestoreSaved")): \(dir.path)")
        }
        if report.rimeRestored { lines.append(t("rimeRestorePrompt")) }
        if !report.redactedFilesRestored.isEmpty {
            lines.append(t("redactedRestoreNote"))
            lines.append(report.redactedFilesRestored.map { "~/\($0)" }.joined(separator: "\n"))
        }
        if let cleanupDescription {
            lines.append("\(t("restoreCleanupFailed")): \(cleanupDescription)")
        }
        alertMessage = lines.joined(separator: "\n")
        finishOperation(context)
        scan()
    }

    private func completeRestoreFailure(
        _ error: Error,
        sessionID: UUID,
        cleanupDescription: String?,
        context: OperationContext
    ) {
        guard isCurrent(context) else { return }
        if restoreSessionID == sessionID { invalidateRestoreSelection() }
        finishOperation(context)
        alertTitle = isCancellation(error) ? t("operationCancelled") : t("restoreFailed")
        var message = L10n.errorDescription(error, language)
        if let cleanupDescription {
            message += "\n\(t("restoreCleanupFailed")): \(cleanupDescription)"
        }
        alertMessage = message
        scan()
    }

    func discardRestoreSession() {
        guard !isBusy, restoreSession != nil,
              let context = beginOperation(phase: "stage.restoreInspect") else { return }
        let extracted = restoreSession?.extractedDirectory
        invalidateRestoreSelection()
        Task.detached(priority: .userInitiated) {
            let failure = RestoreTemporaryCleaner.cleanupError(extracted)
            await MainActor.run {
                guard self.isCurrent(context) else { return }
                self.finishOperation(context)
                if let failure {
                    self.alertTitle = self.t("restoreCleanupFailed")
                    self.alertMessage = failure.localizedDescription
                }
            }
        }
    }

    private func invalidateRestoreSelection() {
        restoreSession = nil
        restoreSessionID = nil
        restoreSelectedIDs = []
    }

    func prepareForTermination() {
        let extracted = restoreSession?.extractedDirectory
        invalidateRestoreSelection()
        try? RestoreTemporaryCleaner.remove(extracted)
    }

    // MARK: Custom items

    func addCustomItem() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = home
        guard panel.runModal() == .OK, let url = panel.url,
              let context = beginOperation(phase: "stage.customValidate") else { return }

        let previous = customItems
        let home = self.home
        let store = self.store
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            do {
                let item = try CustomItemValidator.validate(
                    url: url, home: home, existing: previous,
                    shouldCancel: { cancellation.isCancelled })
                let updated = previous + [item]
                await MainActor.run {
                    self.updatePhase("stage.customSave", for: context)
                }
                if cancellation.isCancelled { throw ConfigMateError.cancelled }
                try store.saveCustomItems(updated)
                await MainActor.run {
                    self.completeCustomSave(updated: updated, previous: previous, context: context)
                }
            } catch {
                await MainActor.run {
                    self.completeCustomSaveFailure(error, previous: previous, context: context)
                }
            }
        }
    }

    func removeCustomItem(id: String) {
        guard !isBusy, customItems.contains(where: { $0.id == id }),
              let context = beginOperation(phase: "stage.customSave") else { return }
        let previous = customItems
        let updated = previous.filter { $0.id != id }
        let store = self.store
        let cancellation = context.cancellation
        Task.detached(priority: .userInitiated) {
            do {
                if cancellation.isCancelled { throw ConfigMateError.cancelled }
                try store.saveCustomItems(updated)
                await MainActor.run {
                    self.completeCustomSave(updated: updated, previous: previous, context: context)
                }
            } catch {
                await MainActor.run {
                    self.completeCustomSaveFailure(error, previous: previous, context: context)
                }
            }
        }
    }

    private func completeCustomSave(
        updated: [CustomItem], previous: [CustomItem], context: OperationContext
    ) {
        guard isCurrent(context) else { return }
        customItems = updated
        finishOperation(context)
        scan()
    }

    private func completeCustomSaveFailure(
        _ error: Error, previous: [CustomItem], context: OperationContext
    ) {
        guard isCurrent(context) else { return }
        customItems = previous
        finishOperation(context)
        if isCancellation(error) { return }
        if let validationError = error as? CustomItemValidationError {
            alertTitle = t("error")
            switch validationError {
            case .root: alertMessage = t("customRoot")
            case .outsideHome: alertMessage = t("customOutsideHome")
            case .sensitive: alertMessage = t("customSensitive")
            case .alreadyAdded: alertMessage = t("customAlreadyAdded")
            case .overlap: alertMessage = t("customOverlap")
            case .missing: alertMessage = t("customMissing")
            case .unreadable: alertMessage = t("customUnreadable")
            }
        } else {
            alertTitle = t("customSaveFailed")
            alertMessage = L10n.errorDescription(error, language)
        }
    }
}
