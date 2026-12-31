import CryptoKit
import Darwin
import Foundation

struct BackupResult: Sendable {
    var zipURL: URL
    var manifest: Manifest
}

/// Creates `ConfigMate-yyyyMMdd-HHmmss.zip` containing `manifest.json`,
/// `environment-report.txt` (reference only) plus
/// `files/<item-id>/<original relative path>` for every backed-up file.
/// Only freshly read, allowlisted staging files are passed to zip, so a backup
/// destination inside a source directory can never recursively include itself.
struct BackupEngine: Sendable {
    var appVersion: String
    /// Used for directory-only items and to validate standard source paths.
    var home: URL = FileManager.default.homeDirectoryForCurrentUser
    /// Injectable for tests; production snapshots the real environment.
    var environmentReport: @Sendable () -> String = { EnvironmentReport.generate() }

    private struct FreshFile: Sendable {
        var sha256: String
        var size: Int64
        var permissions: Int
        var redacted: Bool
    }

    static var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0"
    }

    func createBackup(items: [ScannedItem], destinationDirectory: URL,
                      now: Date = Date(),
                      shouldCancel: @Sendable () -> Bool = { false }) throws -> BackupResult {
        let fileManager = FileManager.default
        let selected = items.filter { !$0.files.isEmpty || !$0.directories.isEmpty }
        guard !selected.isEmpty else {
            throw ConfigMateError.message("Nothing selected to back up.")
        }
        try checkCancellation(shouldCancel)
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        // All real scans share one home. Infer it from file-backed items so
        // existing fake-home/test callers also work for directory-only items.
        let inferredHome = selected.lazy.compactMap { item in
            (item.kind != .rime ? item.files.first : nil).flatMap { file in
                Self.inferredHome(sourcePath: file.sourcePath,
                                  originalRelativePath: file.originalRelativePath)
            }
        }.first
        let sourceHome = inferredHome ?? home

        try prevalidate(selected, sourceHome: sourceHome,
                        destinationDirectory: destinationDirectory)

        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateBackup-\(UUID().uuidString)")
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        try setPermissions(0o700, at: staging)
        defer { try? fileManager.removeItem(at: staging) }
        let filesRoot = staging.appendingPathComponent("files")
        try fileManager.createDirectory(at: filesRoot, withIntermediateDirectories: false)
        try setPermissions(0o700, at: filesRoot)

        // The temporary archive lives on the destination volume, beneath a
        // 0700 transaction directory. Thus rename is atomic and no partial zip
        // is ever visible under a normal ConfigMate-*.zip filename.
        let transaction = destinationDirectory
            .appendingPathComponent(".ConfigMateBackup-\(UUID().uuidString)")
        try fileManager.createDirectory(at: transaction, withIntermediateDirectories: false)
        try setPermissions(0o700, at: transaction)
        defer { try? fileManager.removeItem(at: transaction) }
        let temporaryZip = transaction.appendingPathComponent("backup.tmp.zip")

        var manifestItems: [ManifestItem] = []
        for item in selected {
            try checkCancellation(shouldCancel)
            let itemRoot = filesRoot.appendingPathComponent(item.id)
            try fileManager.createDirectory(at: itemRoot, withIntermediateDirectories: false)
            try setPermissions(0o700, at: itemRoot)

            var directoryRecords: [ManifestDirectory] = []
            for directory in item.directories {
                try checkCancellation(shouldCancel)
                let destination = try ArchivePath.destination(
                    base: itemRoot, relativePath: directory)
                try fileManager.createDirectory(
                    at: destination, withIntermediateDirectories: true)

                if item.kind != .rime {
                    let source = try ArchivePath.destination(
                        base: sourceHome, relativePath: directory)
                    let metadata = try metadata(at: source)
                    guard metadata.isDirectory, !metadata.isSymbolicLink else {
                        throw ConfigMateError.message(
                            "Directory changed after scanning; scan again: \(directory)")
                    }
                    try validateNoSymlinkComponents(home: sourceHome, relativePath: directory)
                    try validateResolvedSource(source)
                    directoryRecords.append(ManifestDirectory(
                        path: directory, posixPermissions: metadata.permissions))
                } else {
                    directoryRecords.append(ManifestDirectory(
                        path: directory, posixPermissions: 0o755))
                }
            }

            var manifestFiles: [ManifestFile] = []
            var freshlyRedacted: [String] = []
            for file in item.files {
                try checkCancellation(shouldCancel)
                let source = URL(fileURLWithPath: file.sourcePath)
                if item.kind != .rime {
                    let expected = try ArchivePath.destination(
                        base: sourceHome, relativePath: file.originalRelativePath)
                    guard source.standardizedFileURL.path == expected.path else {
                        throw ConfigMateError.message(
                            "Source path changed after scanning; scan again: \(file.sourcePath)")
                    }
                    try validateNoSymlinkComponents(
                        home: sourceHome, relativePath: file.originalRelativePath)
                }
                try validateResolvedSource(source)

                let destination = try ArchivePath.destination(
                    base: itemRoot, relativePath: file.archiveRelativePath)
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fresh = try readRedactHashAndStage(
                    source: source, destination: destination,
                    fileName: source.lastPathComponent,
                    relativePath: file.originalRelativePath,
                    shouldCancel: shouldCancel)
                guard fresh.sha256 == file.sha256 else {
                    throw ConfigMateError.message(
                        "File changed after scanning; scan again before backing up: \(file.sourcePath)")
                }
                manifestFiles.append(ManifestFile(
                    archiveRelativePath: file.archiveRelativePath,
                    originalRelativePath: file.originalRelativePath,
                    sha256: fresh.sha256,
                    size: fresh.size,
                    posixPermissions: fresh.permissions))
                if fresh.redacted { freshlyRedacted.append(file.archiveRelativePath) }
            }

            let hashEntries = manifestFiles.map {
                (path: $0.archiveRelativePath, sha256: $0.sha256)
            } + item.directories.map { (path: "dir:" + $0, sha256: "") }
            let itemHash = hashEntries.isEmpty ? "" : Hashing.itemHash(files: hashEntries)
            manifestItems.append(ManifestItem(
                id: item.id, name: item.name, kind: item.kind,
                originalPaths: item.displayPaths, files: manifestFiles,
                itemHash: itemHash, directories: item.directories,
                redactedFiles: freshlyRedacted, directoryRecords: directoryRecords))
        }

        try checkCancellation(shouldCancel)
        try writeSecure(Data(environmentReport().utf8),
                        to: staging.appendingPathComponent(EnvironmentReport.fileName))
        let manifest = Manifest(
            formatVersion: 2,
            createdAt: Timestamp.iso8601(now),
            machineName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            appVersion: appVersion,
            items: manifestItems,
            hasEnvironmentReport: true)
        try writeSecure(try manifest.encoded(),
                        to: staging.appendingPathComponent("manifest.json"))

        try checkCancellation(shouldCancel)
        try ProcessRunner.run(
            "/usr/bin/zip",
            arguments: ["-r", "-q", temporaryZip.path,
                        "manifest.json", EnvironmentReport.fileName, "files"],
            currentDirectory: staging, timeout: 60 * 60, shouldCancel: shouldCancel)
        try checkCancellation(shouldCancel)
        let zipMetadata = try metadata(at: temporaryZip)
        guard zipMetadata.isRegularFile, !zipMetadata.isSymbolicLink else {
            throw ConfigMateError.message("Backup zip was not created as a regular file.")
        }
        try setPermissions(0o600, at: temporaryZip)

        let stamp = Timestamp.fileNameStamp(now)
        var suffix = 1
        while true {
            try checkCancellation(shouldCancel)
            let name = suffix == 1 ? "ConfigMate-\(stamp).zip"
                : "ConfigMate-\(stamp)-\(suffix).zip"
            let finalURL = destinationDirectory.appendingPathComponent(name)
            do {
                // moveItem maps to rename on the same volume and, unlike zip's
                // update mode, can never merge entries with an existing archive.
                try fileManager.moveItem(at: temporaryZip, to: finalURL)
                return BackupResult(zipURL: finalURL, manifest: manifest)
            } catch {
                if fileManager.fileExists(atPath: finalURL.path) {
                    suffix += 1
                    continue
                }
                throw error
            }
        }
    }

    private func prevalidate(_ items: [ScannedItem], sourceHome: URL,
                             destinationDirectory: URL) throws {
        var itemIDs: [String: String] = [:]
        var archiveFiles: [String] = []
        var archiveDirectories: [String] = []
        var targetFiles: [String] = []
        var targetDirectories: [String] = []

        for item in items {
            let id = try ArchivePath.validated(item.id)
            guard !id.contains("/") else {
                throw ConfigMateError.message("Item id must be one path component: \(item.id)")
            }
            let idKey = ArchivePath.collisionKey(id)
            if let previous = itemIDs[idKey] {
                throw ConfigMateError.message(
                    "Duplicate or case-conflicting item ids: \(previous) and \(item.id)")
            }
            itemIDs[idKey] = item.id

            for directory in item.directories {
                let safe = try ArchivePath.validated(directory)
                archiveDirectories.append("files/\(item.id)/\(safe)")
                if item.kind != .rime { targetDirectories.append(safe) }
            }
            for file in item.files {
                guard file.size >= 0 else {
                    throw ConfigMateError.message("Negative source file size: \(file.sourcePath)")
                }
                let archive = try ArchivePath.validated(file.archiveRelativePath)
                let original = try ArchivePath.validated(file.originalRelativePath)
                archiveFiles.append("files/\(item.id)/\(archive)")
                if item.kind != .rime { targetFiles.append(original) }
                if item.kind == .rime, archive.contains("/") {
                    throw ConfigMateError.message("Rime snapshot paths must be flat: \(archive)")
                }
            }
        }
        try ArchivePath.validateNoConflicts(
            files: archiveFiles, directories: archiveDirectories, context: "backup archive")
        try ArchivePath.validateNoConflicts(
            files: targetFiles, directories: targetDirectories, context: "restore target")

        let destination = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
        for item in items {
            if item.kind != .rime {
                for directory in item.directories {
                    let source = try ArchivePath.destination(base: sourceHome, relativePath: directory)
                        .resolvingSymlinksInPath().standardizedFileURL
                    guard !Self.isInside(destination, insideOrEqualTo: source) else {
                        throw ConfigMateError.message(
                            "Backup destination is inside a selected source directory: \(source.path)")
                    }
                }
            } else {
                for file in item.files {
                    let parent = URL(fileURLWithPath: file.sourcePath)
                        .deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    guard !Self.isInside(destination, insideOrEqualTo: parent) else {
                        throw ConfigMateError.message(
                            "Backup destination is inside the Rime snapshot directory.")
                    }
                }
            }
        }
    }

    private func readRedactHashAndStage(
        source: URL, destination: URL, fileName: String, relativePath: String,
        shouldCancel: @Sendable () -> Bool
    ) throws -> FreshFile {
        let inputDescriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW)
        guard inputDescriptor >= 0 else {
            throw ConfigMateError.message(
                "Unable to read source without following symlinks: \(source.path)")
        }
        let input = FileHandle(fileDescriptor: inputDescriptor, closeOnDealloc: true)
        defer { try? input.close() }

        var sourceInfo = Darwin.stat()
        guard Darwin.fstat(inputDescriptor, &sourceInfo) == 0,
              Self.isRegularFile(sourceInfo.st_mode) else {
            throw ConfigMateError.message("Source is no longer a regular file: \(source.path)")
        }
        let permissions = Int(sourceInfo.st_mode) & 0o777

        let outputDescriptor = Darwin.open(
            destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard outputDescriptor >= 0 else {
            throw ConfigMateError.message("Unable to create staging file: \(destination.path)")
        }
        let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
        defer { try? output.close() }

        var prefix = Data()
        var reachedEnd = false
        while prefix.count <= Redaction.maxInspectBytes {
            try checkCancellation(shouldCancel)
            let remaining = Redaction.maxInspectBytes + 1 - prefix.count
            let chunk = try input.read(upToCount: min(remaining, 1024 * 1024)) ?? Data()
            if chunk.isEmpty {
                reachedEnd = true
                break
            }
            prefix.append(chunk)
        }

        var contentHash: String
        var contentSize: Int64
        var redacted = false
        var rawSize = Int64(prefix.count)

        if reachedEnd && prefix.count <= Redaction.maxInspectBytes {
            let result = Redaction.redact(
                data: prefix, fileName: fileName, relativePath: relativePath)
            if let failure = result.failureReason {
                throw ConfigMateError.message(
                    "Source failed credential safety inspection: \(source.path): \(failure)")
            }
            redacted = result.wasRedacted
            contentHash = Hashing.sha256(of: result.data)
            contentSize = Int64(result.data.count)
            try output.write(contentsOf: result.data)
        } else {
            var hasher = SHA256()
            hasher.update(data: prefix)
            try output.write(contentsOf: prefix)
            while true {
                try checkCancellation(shouldCancel)
                let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                let (nextSize, overflow) = rawSize.addingReportingOverflow(Int64(chunk.count))
                guard !overflow else {
                    throw ConfigMateError.message("Source file is too large: \(source.path)")
                }
                rawSize = nextSize
                hasher.update(data: chunk)
                try output.write(contentsOf: chunk)
            }
            contentHash = Self.hex(hasher.finalize())
            contentSize = rawSize
        }

        var finalInfo = Darwin.stat()
        guard Darwin.fstat(inputDescriptor, &finalInfo) == 0,
              Self.isRegularFile(finalInfo.st_mode),
              finalInfo.st_size == rawSize else {
            throw ConfigMateError.message("File changed while it was being read: \(source.path)")
        }
        try output.synchronize()
        try setPermissions(0o600, at: destination)
        let restoredPermissions = redacted ? (permissions & 0o700) | 0o600 : permissions
        return FreshFile(sha256: contentHash, size: contentSize,
                         permissions: restoredPermissions, redacted: redacted)
    }

    private func validateResolvedSource(_ source: URL) throws {
        let resolved = source.resolvingSymlinksInPath()
        if PathSafety.isSensitive(path: source.path) || PathSafety.isSensitive(path: resolved.path) {
            throw ConfigMateError.message("Sensitive source is not backed up: \(source.path)")
        }
    }

    private func validateNoSymlinkComponents(home: URL, relativePath: String) throws {
        var current = home
        for component in relativePath.split(separator: "/").map(String.init) {
            current.appendPathComponent(component)
            let info = try metadata(at: current)
            guard !info.isSymbolicLink else {
                throw ConfigMateError.message(
                    "Source contains a symbolic link after scanning: \(current.path)")
            }
        }
    }

    private struct Metadata: Sendable {
        var permissions: Int
        var isRegularFile: Bool
        var isDirectory: Bool
        var isSymbolicLink: Bool
    }

    private func metadata(at url: URL) throws -> Metadata {
        var info = Darwin.stat()
        guard Darwin.lstat(url.path, &info) == 0 else {
            throw ConfigMateError.message(
                "Unable to inspect \(url.path): \(String(cString: strerror(errno)))")
        }
        return Metadata(
            permissions: Int(info.st_mode) & 0o777,
            isRegularFile: Self.isRegularFile(info.st_mode),
            isDirectory: Self.isDirectory(info.st_mode),
            isSymbolicLink: Self.isSymbolicLink(info.st_mode))
    }

    private func writeSecure(_ data: Data, to url: URL) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw ConfigMateError.message("Unable to create protected file: \(url.path)")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try setPermissions(0o600, at: url)
    }

    private func setPermissions(_ permissions: Int, at url: URL) throws {
        guard Darwin.chmod(url.path, mode_t(permissions)) == 0 else {
            throw ConfigMateError.message(
                "Unable to set permissions on \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    private func checkCancellation(_ shouldCancel: @Sendable () -> Bool) throws {
        if shouldCancel() { throw ConfigMateError.cancelled }
    }

    private static func inferredHome(sourcePath: String, originalRelativePath: String) -> URL? {
        guard let safe = try? ArchivePath.validated(originalRelativePath) else { return nil }
        let source = URL(fileURLWithPath: sourcePath).standardizedFileURL
        var root = source
        for _ in safe.split(separator: "/") { root.deleteLastPathComponent() }
        guard root.appendingPathComponent(safe).standardizedFileURL.path == source.path else {
            return nil
        }
        return root
    }

    private static func isInside(_ child: URL, insideOrEqualTo parent: URL) -> Bool {
        let parentPath = parent.path
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        return child.path == parentPath || child.path.hasPrefix(prefix)
    }

    private static func isRegularFile(_ mode: mode_t) -> Bool {
        Int(mode) & 0xF000 == 0x8000
    }

    private static func isDirectory(_ mode: mode_t) -> Bool {
        Int(mode) & 0xF000 == 0x4000
    }

    private static func isSymbolicLink(_ mode: mode_t) -> Bool {
        Int(mode) & 0xF000 == 0xA000
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
