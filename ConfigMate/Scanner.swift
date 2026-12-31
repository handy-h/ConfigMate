import Foundation

/// Scans the home directory against the catalog and produces displayable items
/// with file lists, sizes and content hashes. Read-only.
struct Scanner {
    var home: URL
    var lastBackupHashes: [String: String]

    func scan(customItems: [CustomItem] = []) -> [ScannedItem] {
        var items: [ScannedItem] = []
        for definition in Catalog.definitions {
            if definition.kind == .rime {
                if let item = scanRime(definition) { items.append(item) }
            } else if let item = scanStandard(definition) {
                items.append(item)
            }
        }
        for custom in customItems {
            let definition = CatalogDefinition(
                id: custom.id, name: custom.name, categoryKey: "cat.custom",
                relativePaths: [custom.relativePath], kind: .custom)
            if let item = scanStandard(definition) {
                items.append(item)
            } else {
                items.append(ScannedItem(
                    id: custom.id, name: custom.name, categoryKey: "cat.custom", kind: .custom,
                    displayPaths: ["~/" + custom.relativePath], files: [], itemHash: "",
                    changeStatus: .unknown, unavailableReasonKey: "customMissing"))
            }
        }
        return items
    }

    // MARK: Standard items

    private func scanStandard(_ definition: CatalogDefinition) -> ScannedItem? {
        var files: [ScannedFile] = []
        var directories: [String] = []
        var existingPaths: [String] = []
        for relativePath in definition.relativePaths {
            let url = home.appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }
            existingPaths.append(relativePath)
            if isDirectory.boolValue {
                // Whole-folder semantics: record the folder itself and every
                // subdirectory (empty ones included) so restore rebuilds it.
                directories.append(relativePath)
                let collected = collectFiles(in: url)
                files.append(contentsOf: collected.files)
                directories.append(contentsOf: collected.directories)
            } else if let file = makeScannedFile(url: url) {
                files.append(file)
            }
        }
        guard !existingPaths.isEmpty else { return nil }
        files.sort { $0.archiveRelativePath < $1.archiveRelativePath }
        return makeItem(definition: definition,
                        displayPaths: existingPaths.map { "~/" + $0 },
                        files: files,
                        directories: Array(Set(directories)).sorted())
    }

    // MARK: Rime (official sync snapshot only)

    private func scanRime(_ definition: CatalogDefinition) -> ScannedItem? {
        let rimeDir = home.appendingPathComponent(RimeSupport.rimeRelativePath)
        guard FileManager.default.fileExists(atPath: rimeDir.path) else { return nil }

        func unavailable(_ reasonKey: String, display: String) -> ScannedItem {
            ScannedItem(id: definition.id, name: definition.name,
                        categoryKey: definition.categoryKey, kind: .rime,
                        displayPaths: [display], files: [], itemHash: "",
                        changeStatus: .unknown, unavailableReasonKey: reasonKey)
        }

        guard let installation = RimeSupport.installation(home: home) else {
            return unavailable("rimeNoSyncConfig", display: "~/" + RimeSupport.rimeRelativePath)
        }
        let snapshot = RimeSupport.snapshotURL(home: home, installation: installation)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: snapshot.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return unavailable("rimeSnapshotMissing", display: snapshot.path)
        }

        var files: [ScannedFile] = []
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: snapshot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }
            if PathSafety.isSensitive(path: url.path)
                || PathSafety.isExcluded(name: url.lastPathComponent, isDirectory: false) {
                continue
            }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let hash = try? Hashing.sha256(ofFileAt: url) else { continue }
            let snapshotRelative = PathSafety.relativePath(of: url, to: home)
                ?? url.lastPathComponent
            files.append(ScannedFile(
                sourcePath: url.path,
                archiveRelativePath: url.lastPathComponent,
                originalRelativePath: snapshotRelative,
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                modified: (attributes[.modificationDate] as? Date) ?? .distantPast,
                sha256: hash))
        }

        var item = makeItem(definition: definition,
                            displayPaths: [snapshot.path],
                            files: files)
        item.rimeSnapshotStale = RimeSupport.snapshotIsStale(home: home, snapshotFiles: files)
        return item
    }

    // MARK: Helpers

    private func makeItem(definition: CatalogDefinition,
                          displayPaths: [String],
                          files: [ScannedFile],
                          directories: [String] = []) -> ScannedItem {
        // Directory structure is part of the item identity: adding an empty
        // subfolder counts as a change since the last backup.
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
        return ScannedItem(
            id: definition.id, name: definition.name, categoryKey: definition.categoryKey,
            kind: definition.kind, displayPaths: displayPaths, files: files,
            directories: directories,
            itemHash: hash, changeStatus: status, unavailableReasonKey: nil)
    }

    private func collectFiles(in directory: URL)
        -> (files: [ScannedFile], directories: [String]) {
        var files: [ScannedFile] = []
        var directories: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []) else { return (files, directories) }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory = values?.isDirectory ?? false
            let name = url.lastPathComponent
            if PathSafety.isExcluded(name: name, isDirectory: isDirectory)
                || PathSafety.isSensitive(path: url.path) {
                if isDirectory { enumerator.skipDescendants() }
                continue
            }
            if values?.isSymbolicLink == true {
                if isDirectory { enumerator.skipDescendants() }
                continue
            }
            if isDirectory {
                if let relative = PathSafety.relativePath(of: url, to: home),
                   !relative.isEmpty {
                    directories.append(relative)
                }
                continue
            }
            if let file = makeScannedFile(url: url) {
                files.append(file)
            }
        }
        return (files, directories)
    }

    private func makeScannedFile(url: URL) -> ScannedFile? {
        if PathSafety.isSensitive(path: url.path)
            || PathSafety.isExcluded(name: url.lastPathComponent, isDirectory: false) {
            return nil
        }
        guard let relative = PathSafety.relativePath(of: url, to: home), !relative.isEmpty,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        // Credential-bearing text configs are backed up redacted; the hash
        // is taken over the redacted content so token rotation alone does
        // not report a change. This applies to custom items too.
        var hash: String
        var redacted = false
        var redactedContent: Data? = nil
        if size <= Redaction.maxInspectBytes,
           let data = try? Data(contentsOf: url) {
            let result = Redaction.redact(
                data: data, fileName: url.lastPathComponent, relativePath: relative)
            if result.wasRedacted {
                redacted = true
                redactedContent = result.data
                hash = Hashing.sha256(of: result.data)
            } else {
                hash = Hashing.sha256(of: data)
            }
        } else if let fileHash = try? Hashing.sha256(ofFileAt: url) {
            hash = fileHash
        } else {
            return nil
        }
        return ScannedFile(
            sourcePath: url.path,
            archiveRelativePath: relative,
            originalRelativePath: relative,
            size: size,
            modified: (attributes[.modificationDate] as? Date) ?? .distantPast,
            sha256: hash,
            redacted: redacted,
            redactedContent: redactedContent)
    }

    /// Returns the sensitive paths found under a user-picked file/directory, if any.
    static func sensitivePaths(under url: URL) -> [String] {
        if PathSafety.isSensitive(path: url.path) { return [url.path] }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
        else { return [] }
        var found: [String] = []
        for case let child as URL in enumerator where PathSafety.isSensitive(path: child.path) {
            found.append(child.path)
        }
        return found
    }
}
