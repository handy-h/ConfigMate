import CryptoKit
import Foundation

/// Scans the home directory against the catalog and produces displayable items
/// with file lists, sizes and content hashes. Read-only.
struct Scanner {
    var home: URL
    var lastBackupHashes: [String: String]

    /// Cancellation is fail-safe for backup use: once requested, all partial
    /// results are discarded and an empty list is returned. The existing
    /// non-throwing API is retained; no partial item set can be mistaken for a
    /// complete scan.
    func scan(
        customItems: [CustomItem] = [],
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [ScannedItem] {
        var items: [ScannedItem] = []
        for definition in Catalog.definitions(home: home) {
            if shouldCancel() { return [] }
            if definition.kind == .rime {
                if let item = scanRime(definition, shouldCancel: shouldCancel) {
                    items.append(item)
                }
            } else if let item = scanStandard(definition, shouldCancel: shouldCancel) {
                items.append(item)
            }
        }
        for custom in customItems {
            if shouldCancel() { return [] }
            guard (try? PathSafety.validatedRelativePath(custom.relativePath)) != nil else {
                var item = ScannedItem(
                    id: custom.id, name: custom.name, categoryKey: "cat.custom", kind: .custom,
                    displayPaths: ["~/" + custom.relativePath], files: [], itemHash: "",
                    changeStatus: .unknown, unavailableReasonKey: "customMissing")
                item.issues = ["~/\(custom.relativePath): invalid relative path"]
                items.append(item)
                continue
            }
            let definition = CatalogDefinition(
                id: custom.id, name: custom.name, categoryKey: "cat.custom",
                relativePaths: [custom.relativePath], kind: .custom)
            if let item = scanStandard(definition, shouldCancel: shouldCancel) {
                items.append(item)
            } else {
                var item = ScannedItem(
                    id: custom.id, name: custom.name, categoryKey: "cat.custom", kind: .custom,
                    displayPaths: ["~/" + custom.relativePath], files: [], itemHash: "",
                    changeStatus: .unknown, unavailableReasonKey: "customMissing")
                item.issues = ["~/\(custom.relativePath): not found or unreadable"]
                items.append(item)
            }
        }
        return shouldCancel() ? [] : items
    }

    // MARK: Standard items

    private func scanStandard(
        _ definition: CatalogDefinition, shouldCancel: @Sendable () -> Bool
    ) -> ScannedItem? {
        var files: [ScannedFile] = []
        var directories: [String] = []
        var existingPaths: [String] = []
        var issues: [String] = []

        for relativePath in definition.relativePaths {
            if shouldCancel() { break }
            guard (try? PathSafety.validatedRelativePath(relativePath)) != nil else {
                issues.append("~/\(relativePath): invalid catalog path")
                continue
            }
            let url = home.appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }
            existingPaths.append(relativePath)

            if PathSafety.isSensitive(path: url.path) {
                issues.append(issue(url, "sensitive path"))
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ]) else {
                issues.append(issue(url, "cannot read file metadata"))
                continue
            }
            if values.isSymbolicLink == true {
                issues.append(issue(url, "top-level symbolic link is not followed"))
                continue
            }
            guard isSafeRealPath(url) else {
                issues.append(issue(url, "real path is outside home or sensitive"))
                continue
            }

            if values.isDirectory == true {
                directories.append(relativePath)
                let collected = collectFiles(in: url, shouldCancel: shouldCancel)
                files.append(contentsOf: collected.files)
                directories.append(contentsOf: collected.directories)
                issues.append(contentsOf: collected.issues)
            } else if values.isRegularFile == true {
                let result = makeScannedFile(url: url, shouldCancel: shouldCancel)
                if let file = result.file { files.append(file) }
                if let problem = result.issue { issues.append(problem) }
            } else {
                issues.append(issue(url, "not a regular file or directory"))
            }
        }
        guard !existingPaths.isEmpty || !issues.isEmpty else { return nil }
        files.sort { $0.archiveRelativePath < $1.archiveRelativePath }
        return makeItem(
            definition: definition,
            displayPaths: existingPaths.map { "~/" + $0 },
            files: files,
            directories: Array(Set(directories)).sorted(),
            issues: issues)
    }

    // MARK: Rime (official sync snapshot only)

    private func scanRime(
        _ definition: CatalogDefinition, shouldCancel: @Sendable () -> Bool
    ) -> ScannedItem? {
        let rimeDir = home.appendingPathComponent(RimeSupport.rimeRelativePath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rimeDir.path, isDirectory: &isDirectory) else {
            return nil
        }

        func unavailable(_ reasonKey: String, display: String, issues: [String]) -> ScannedItem {
            var item = ScannedItem(
                id: definition.id, name: definition.name,
                categoryKey: definition.categoryKey, kind: .rime,
                displayPaths: [display], files: [], itemHash: "",
                changeStatus: .unknown, unavailableReasonKey: reasonKey)
            item.issues = issues
            return item
        }

        if let values = try? rimeDir.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isSymbolicLink == true || values.isDirectory != true {
            return unavailable(
                "rimeNoSyncConfig", display: "~/" + RimeSupport.rimeRelativePath,
                issues: [issue(rimeDir, "Rime directory is symbolic or not a directory")])
        }
        guard isSafeRealPath(rimeDir) else {
            return unavailable(
                "rimeNoSyncConfig", display: "~/" + RimeSupport.rimeRelativePath,
                issues: [issue(rimeDir, "unsafe Rime real path")])
        }
        guard let installation = RimeSupport.installation(home: home) else {
            return unavailable(
                "rimeNoSyncConfig", display: "~/" + RimeSupport.rimeRelativePath,
                issues: ["~/\(RimeSupport.rimeRelativePath)/installation.yaml: missing or invalid safe sync configuration"])
        }
        guard let snapshot = RimeSupport.validatedSnapshotURL(
            home: home, installation: installation) else {
            return unavailable(
                "rimeNoSyncConfig", display: "~/" + RimeSupport.rimeRelativePath,
                issues: ["Rime sync_dir/installation_id is outside the allowed home boundary"])
        }
        guard let snapshotValues = try? snapshot.resourceValues(forKeys: [
            .isDirectoryKey, .isSymbolicLinkKey,
        ]) else {
            return unavailable(
                "rimeSnapshotMissing", display: snapshot.path,
                issues: [issue(snapshot, "cannot read snapshot metadata")])
        }
        guard snapshotValues.isDirectory == true,
              snapshotValues.isSymbolicLink != true, isSafeRealPath(snapshot) else {
            return unavailable(
                "rimeSnapshotMissing", display: snapshot.path,
                issues: [issue(snapshot, "snapshot is missing, symbolic, or not a real directory")])
        }

        var files: [ScannedFile] = []
        var issues: [String] = []
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: snapshot,
                includingPropertiesForKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                ])
        } catch {
            return unavailable(
                "rimeSnapshotMissing", display: snapshot.path,
                issues: [issue(snapshot, "unreadable snapshot: \(error.localizedDescription)")])
        }

        for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if shouldCancel() { break }
            guard let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ]) else {
                issues.append(issue(url, "cannot read snapshot entry metadata"))
                continue
            }
            if values.isSymbolicLink == true {
                issues.append(issue(url, "snapshot symbolic link is not followed"))
                continue
            }
            if values.isDirectory == true {
                issues.append(issue(url, "snapshot subdirectory is not part of the file-only snapshot"))
                continue
            }
            guard values.isRegularFile == true else {
                issues.append(issue(url, "snapshot entry is not a regular file"))
                continue
            }
            let result = makeScannedFile(
                url: url, archiveRelativePath: url.lastPathComponent,
                shouldCancel: shouldCancel)
            if let file = result.file { files.append(file) }
            if let problem = result.issue { issues.append(problem) }
        }

        var item = makeItem(
            definition: definition, displayPaths: [snapshot.path],
            files: files, issues: issues)
        item.rimeSnapshotStale = RimeSupport.snapshotIsStale(
            home: home, snapshotFiles: files)
        return item
    }

    // MARK: Helpers

    private func makeItem(
        definition: CatalogDefinition,
        displayPaths: [String],
        files: [ScannedFile],
        directories: [String] = [],
        issues: [String] = []
    ) -> ScannedItem {
        let hashEntries = files.map { (path: $0.archiveRelativePath, sha256: $0.sha256) }
            + directories.map { (path: "dir:" + $0, sha256: "") }
        let hash = hashEntries.isEmpty ? "" : Hashing.itemHash(files: hashEntries)
        let status: ChangeStatus
        if files.isEmpty && directories.isEmpty {
            status = .unknown
        } else if let previous = lastBackupHashes[definition.id] {
            status = previous == hash ? .unchanged : .changed
        } else {
            status = .neverBackedUp
        }
        var item = ScannedItem(
            id: definition.id, name: definition.name, categoryKey: definition.categoryKey,
            kind: definition.kind, displayPaths: displayPaths, files: files,
            directories: directories,
            itemHash: hash, changeStatus: status, unavailableReasonKey: nil)
        item.issues = issues
        return item
    }

    private func collectFiles(
        in directory: URL, shouldCancel: @Sendable () -> Bool
    ) -> (files: [ScannedFile], directories: [String], issues: [String]) {
        var files: [ScannedFile] = []
        var directories: [String] = []
        var issues: [String] = []
        guard isSafeRealPath(directory) else {
            return ([], [], [issue(directory, "unsafe directory real path")])
        }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ],
            options: [],
            errorHandler: { url, error in
                issues.append(issue(url, "directory traversal error: \(error.localizedDescription)"))
                return true
            }) else {
            return ([], [], [issue(directory, "directory is not readable")])
        }

        for case let url as URL in enumerator {
            if shouldCancel() { break }
            guard let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ]) else {
                issues.append(issue(url, "cannot read file metadata"))
                continue
            }
            let isDirectory = values.isDirectory == true
            if values.isSymbolicLink == true {
                if isDirectory { enumerator.skipDescendants() }
                issues.append(issue(url, "symbolic link is not followed"))
                continue
            }
            let name = url.lastPathComponent
            if PathSafety.isExcluded(name: name, isDirectory: isDirectory) {
                if isDirectory { enumerator.skipDescendants() }
                issues.append(issue(url, "excluded cache, history, or temporary content"))
                continue
            }
            if PathSafety.isSensitive(path: url.path) {
                if isDirectory { enumerator.skipDescendants() }
                issues.append(issue(url, "sensitive path"))
                continue
            }
            guard isSafeRealPath(url) else {
                if isDirectory { enumerator.skipDescendants() }
                issues.append(issue(url, "real path is outside home or sensitive"))
                continue
            }
            if isDirectory {
                if let relative = PathSafety.relativePath(of: url, to: home), !relative.isEmpty {
                    directories.append(relative)
                }
                continue
            }
            guard values.isRegularFile == true else {
                issues.append(issue(url, "special file is not read"))
                continue
            }
            let result = makeScannedFile(url: url, shouldCancel: shouldCancel)
            if let file = result.file { files.append(file) }
            if let problem = result.issue { issues.append(problem) }
        }
        return (files, directories, issues)
    }

    private func makeScannedFile(
        url: URL, archiveRelativePath: String? = nil,
        shouldCancel: @Sendable () -> Bool
    ) -> (file: ScannedFile?, issue: String?) {
        if PathSafety.isSensitive(path: url.path) {
            return (nil, issue(url, "sensitive path"))
        }
        if PathSafety.isExcluded(name: url.lastPathComponent, isDirectory: false) {
            return (nil, issue(url, "excluded history or temporary file"))
        }
        guard let relative = PathSafety.relativePath(of: url, to: home), !relative.isEmpty else {
            return (nil, issue(url, "path is outside home"))
        }
        let archivePath = archiveRelativePath ?? relative
        guard (try? PathSafety.validatedRelativePath(archivePath)) != nil else {
            return (nil, issue(url, "invalid archive-relative path"))
        }
        guard isSafeRealPath(url) else {
            return (nil, issue(url, "real path is outside home or sensitive"))
        }
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey,
        ]), values.isRegularFile == true, values.isSymbolicLink != true else {
            return (nil, issue(url, "not a regular file or is a symbolic link"))
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType, type == .typeRegular else {
            return (nil, issue(url, "cannot confirm regular-file metadata"))
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? .distantPast

        do {
            var hash: String
            var redactedContent: Data?
            var redacted = false
            if size <= Redaction.maxInspectBytes {
                let data = try Data(contentsOf: url)
                if shouldCancel() { return (nil, nil) }
                let result = Redaction.redact(
                    data: data, fileName: url.lastPathComponent, relativePath: relative)
                if let failure = result.failureReason {
                    return (nil, issue(url, failure))
                }
                redacted = result.wasRedacted
                redactedContent = redacted ? result.data : nil
                hash = Hashing.sha256(of: redacted ? result.data : data)
            } else {
                if Redaction.requiresTextInspection(
                    fileName: url.lastPathComponent, relativePath: relative) {
                    return (nil, issue(url, "credential-capable text file exceeds the inspection limit"))
                }
                hash = try hashLargeFileRejectingPrivateKey(url: url, shouldCancel: shouldCancel)
            }
            if shouldCancel() { return (nil, nil) }
            return (ScannedFile(
                sourcePath: url.path,
                archiveRelativePath: archivePath,
                originalRelativePath: relative,
                size: size,
                modified: modified,
                sha256: hash,
                redacted: redacted,
                redactedContent: redactedContent), nil)
        } catch is CancellationError {
            return (nil, nil)
        } catch ScanReadError.privateKey {
            return (nil, issue(url, "private key PEM content is never backed up"))
        } catch {
            return (nil, issue(url, "unreadable file: \(error.localizedDescription)"))
        }
    }

    private enum ScanReadError: Error { case privateKey }

    /// Streams large non-credential files instead of retaining them in memory.
    /// Adjacent chunks are overlapped so a PEM marker split at a read boundary
    /// is still detected.
    private func hashLargeFileRejectingPrivateKey(
        url: URL, shouldCancel: @Sendable () -> Bool
    ) throws -> String {
        if shouldCancel() { throw CancellationError() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var overlap = Data()
        while true {
            if shouldCancel() { throw CancellationError() }
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            var inspected = overlap
            inspected.append(chunk)
            if Redaction.containsPrivateKey(inspected) { throw ScanReadError.privateKey }
            overlap = inspected.suffix(128)
            hasher.update(data: chunk)
        }
        if shouldCancel() { throw CancellationError() }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func isSafeRealPath(_ url: URL) -> Bool {
        guard PathSafety.isReallyContained(url, in: home) else { return false }
        let real = url.resolvingSymlinksInPath().standardizedFileURL
        return !PathSafety.isSensitive(path: real.path)
    }

    private func issue(_ url: URL, _ reason: String) -> String {
        let path = PathSafety.relativePath(of: url, to: home).map { "~/" + $0 } ?? url.path
        return "\(path): \(reason)"
    }

    /// Returns the first unsafe/sensitive path found under a user-picked item.
    /// Enumeration stops at the first hit. Metadata/traversal failures and
    /// cancellation fail closed by returning a non-empty result.
    static func sensitivePaths(
        under url: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        shouldCancel: @Sendable () -> Bool = { false }
    ) -> [String] {
        if shouldCancel() { return [url.path] }
        if url.standardizedFileURL.path == home.standardizedFileURL.path
            || url.standardizedFileURL.path
                == home.appendingPathComponent("Library").standardizedFileURL.path {
            return [url.path]
        }
        if PathSafety.isSensitive(path: url.path) { return [url.path] }
        guard let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        ]), values.isSymbolicLink != true else { return [url.path] }
        guard PathSafety.isReallyContained(url, in: home),
              !PathSafety.isSensitive(path: url.resolvingSymlinksInPath().path) else {
            return [url.path]
        }
        if values.isRegularFile == true { return [] }
        guard values.isDirectory == true else { return [url.path] }

        var traversalFailure: String?
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [
                URLResourceKey.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ], options: [], errorHandler: { child, _ in
                traversalFailure = child.path
                return false
            }) else { return [url.path] }

        for case let child as URL in enumerator {
            if shouldCancel() { return [url.path] }
            if let traversalFailure { return [traversalFailure] }
            if PathSafety.isSensitive(path: child.path) { return [child.path] }
            guard let values = try? child.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            ]) else { return [child.path] }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                return [child.path]
            }
            guard PathSafety.isReallyContained(child, in: home),
                  !PathSafety.isSensitive(path: child.resolvingSymlinksInPath().path) else {
                return [child.path]
            }
            if values.isDirectory != true && values.isRegularFile != true {
                return [child.path]
            }
        }
        if let traversalFailure { return [traversalFailure] }
        return shouldCancel() ? [url.path] : []
    }
}
