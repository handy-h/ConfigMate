import CryptoKit
import Darwin
import Foundation

struct RestoreSession: Sendable {
    var zipURL: URL
    var manifest: Manifest
    var extractedDirectory: URL
}

struct RestoreReport: Sendable {
    var restoredFileCount: Int
    var restoredDirectoryCount: Int = 0
    /// Files restored in redacted form; user must refill credentials.
    var redactedFilesRestored: [String] = []
    var skippedFiles: [String]
    /// Human-readable reasons corresponding to deliberate skips (notably Rime
    /// snapshot files that are regenerable or need a configured sync folder).
    var skippedReasons: [String] = []
    var preRestoreDirectory: URL?
    var rimeRestored: Bool
}

/// Restores a ConfigMate zip as a transaction. The complete archive and every
/// selected target are validated before home-directory writes begin. Existing
/// files are preserved once in a unique PreRestore directory, replacement uses
/// a same-directory temporary file plus rename, and any failure rolls back all
/// earlier changes.
struct RestoreEngine: Sendable {
    var home: URL
    var preRestoreBaseDirectory: URL

    private static let maxArchiveBytes: UInt64 = 4 * 1024 * 1024 * 1024
    private static let maxCentralDirectoryBytes = 32 * 1024 * 1024
    private static let maxManifestBytes = 8 * 1024 * 1024
    private static let maxEntries = 10_000
    private static let maxSingleFileBytes: UInt64 = 512 * 1024 * 1024
    private static let maxTotalFileBytes: UInt64 = 2 * 1024 * 1024 * 1024
    private static let maxPathBytes = 4_096
    private static let maxExtractedEntries = 160_000

    private struct ZIPEntry: Sendable {
        var path: String
        var isDirectory: Bool
        var uncompressedSize: UInt64
    }

    private struct TreeEntry: Sendable {
        var path: String
        var isDirectory: Bool
    }

    private struct Fingerprint: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
    }

    private struct Metadata: Sendable {
        var permissions: Int
        var size: Int64
        var isRegularFile: Bool
        var isDirectory: Bool
        var isSymbolicLink: Bool
        var fingerprint: Fingerprint
    }

    private struct FilePlan: Sendable {
        var archivePath: String
        var originalPath: String
        var source: URL
        var target: URL
        var allowedRoot: URL
        var preRestoreRelativePath: String
        var expectedSHA256: String
        var expectedSize: Int64
        var permissions: Int
        var redacted: Bool
        var isRime: Bool
        var hadOriginal = false
        var originalPermissions = 0o600
        var originalFingerprint: Fingerprint?
        var preservedURL: URL?
        var temporaryURL: URL?
        var applied = false
    }

    private struct DirectoryPlan: Sendable {
        var target: URL
        var allowedRoot: URL
        var permissions: Int?
        var didCreate = false
        var originalPermissions: Int?
        var permissionApplied = false
    }

    // MARK: - Inspection and archive validation

    /// Parses the ZIP central directory before extraction, enforces resource
    /// limits, then verifies the extracted tree and every manifest file hash.
    func inspect(zipURL: URL,
                 shouldCancel: @Sendable () -> Bool = { false }) throws -> RestoreSession {
        try checkCancellation(shouldCancel)
        let entries = try parseCentralDirectory(zipURL: zipURL)
        try checkCancellation(shouldCancel)
        let extracted = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateRestore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        try setPermissions(0o700, at: extracted)
        do {
            try ProcessRunner.run(
                "/usr/bin/unzip",
                arguments: ["-q", "-o", zipURL.path, "-d", extracted.path],
                timeout: 10 * 60, shouldCancel: shouldCancel)
            try checkCancellation(shouldCancel)
            let actual = try scanExtractedTree(extracted)
            try compareTrees(actual, expected: expandedTree(entries), context: "ZIP extraction")

            let manifestEntry = entries.first {
                $0.path == "manifest.json" && !$0.isDirectory
            }
            guard let manifestEntry,
                  manifestEntry.uncompressedSize <= UInt64(Self.maxManifestBytes) else {
                throw ConfigMateError.message("manifest.json is missing or too large.")
            }
            let manifestURL = extracted.appendingPathComponent("manifest.json")
            let manifestMetadata = try metadata(at: manifestURL)
            guard manifestMetadata.isRegularFile, !manifestMetadata.isSymbolicLink,
                  manifestMetadata.size <= Int64(Self.maxManifestBytes) else {
                throw ConfigMateError.message("manifest.json is not a bounded regular file.")
            }
            let manifest = try Manifest.decoded(from: try Data(contentsOf: manifestURL))
            try validate(manifest: manifest)
            let expected = try manifestTree(manifest)
            try compareTrees(expandedTree(entries), expected: expected,
                             context: "manifest/archive reconciliation")
            try verifyManifestFiles(manifest, extractedDirectory: extracted)
            try checkCancellation(shouldCancel)
            return RestoreSession(zipURL: zipURL, manifest: manifest,
                                  extractedDirectory: extracted)
        } catch {
            try? FileManager.default.removeItem(at: extracted)
            throw error
        }
    }

    /// Validates every structural property that can be checked without the
    /// current machine's Rime configuration. Versions 1 and 2 are supported;
    /// unknown future formats fail closed.
    func validate(manifest: Manifest) throws {
        guard manifest.formatVersion == 1 || manifest.formatVersion == 2 else {
            throw ConfigMateError.message(
                "Unsupported backup formatVersion: \(manifest.formatVersion).")
        }
        var itemIDs: [String: String] = [:]
        var archiveFiles: [String] = []
        var archiveDirectories: [String] = []
        var targetFiles: [String] = []
        var targetDirectories: [String] = []
        var fileCount = 0
        var totalSize: UInt64 = 0

        for item in manifest.items {
            let id = try ArchivePath.validated(item.id)
            guard !id.contains("/") else {
                throw ConfigMateError.message("Manifest item id must be one component: \(item.id)")
            }
            let idKey = ArchivePath.collisionKey(id)
            if let previous = itemIDs[idKey] {
                throw ConfigMateError.message(
                    "Duplicate or case-conflicting manifest item ids: \(previous) and \(item.id)")
            }
            itemIDs[idKey] = item.id
            if item.kind == .rime && !item.directories.isEmpty {
                throw ConfigMateError.message("Rime manifest items cannot declare directories.")
            }

            var directoryKeys = Set<String>()
            for directory in item.directories {
                let safe = try ArchivePath.validated(directory)
                let key = ArchivePath.collisionKey(safe)
                guard directoryKeys.insert(key).inserted else {
                    throw ConfigMateError.message("Duplicate manifest directory: \(safe)")
                }
                if item.kind != .rime {
                    try validateSensitive(path: safe)
                    targetDirectories.append(safe)
                }
                archiveDirectories.append("files/\(item.id)/\(safe)")
            }
            if !item.directoryRecords.isEmpty {
                guard item.directoryRecords.count == item.directories.count else {
                    throw ConfigMateError.message(
                        "Directory metadata does not match directories for item \(item.id).")
                }
                var recordKeys = Set<String>()
                for record in item.directoryRecords {
                    let safe = try ArchivePath.validated(record.path)
                    let key = ArchivePath.collisionKey(safe)
                    guard directoryKeys.contains(key), recordKeys.insert(key).inserted else {
                        throw ConfigMateError.message(
                            "Unexpected or duplicate directory metadata: \(safe)")
                    }
                    try validatePermissions(record.posixPermissions)
                }
            }

            var itemFileKeys = Set<String>()
            for file in item.files {
                let archive = try ArchivePath.validated(file.archiveRelativePath)
                let original = try ArchivePath.validated(file.originalRelativePath)
                guard file.size >= 0, UInt64(file.size) <= Self.maxSingleFileBytes else {
                    throw ConfigMateError.message("Invalid or excessive manifest file size: \(archive)")
                }
                guard Self.isSHA256(file.sha256) else {
                    throw ConfigMateError.message("Invalid SHA-256 for manifest file: \(archive)")
                }
                try validatePermissions(file.posixPermissions)
                let (newTotal, overflow) = totalSize.addingReportingOverflow(UInt64(file.size))
                guard !overflow, newTotal <= Self.maxTotalFileBytes else {
                    throw ConfigMateError.message("Backup exceeds the total restore size limit.")
                }
                totalSize = newTotal
                fileCount += 1
                guard fileCount <= Self.maxEntries else {
                    throw ConfigMateError.message("Backup contains too many manifest files.")
                }
                let key = ArchivePath.collisionKey(archive)
                guard itemFileKeys.insert(key).inserted else {
                    throw ConfigMateError.message(
                        "Duplicate or case-conflicting archive path in item \(item.id): \(archive)")
                }
                archiveFiles.append("files/\(item.id)/\(archive)")
                if item.kind == .rime {
                    guard !archive.contains("/") else {
                        throw ConfigMateError.message("Rime snapshot paths must be flat: \(archive)")
                    }
                    if Self.rimeHomeTargetExists(fileName: archive) {
                        targetFiles.append("\(RimeSupport.rimeRelativePath)/\(archive)")
                    }
                } else {
                    try validateSensitive(path: original)
                    targetFiles.append(original)
                }
            }

            var redactedKeys = Set<String>()
            for redacted in item.redactedFiles {
                let safe = try ArchivePath.validated(redacted)
                let key = ArchivePath.collisionKey(safe)
                guard itemFileKeys.contains(key), redactedKeys.insert(key).inserted else {
                    throw ConfigMateError.message(
                        "Unexpected or duplicate redactedFiles entry: \(safe)")
                }
            }
        }
        try ArchivePath.validateNoConflicts(
            files: archiveFiles, directories: archiveDirectories, context: "manifest archive")
        try ArchivePath.validateNoConflicts(
            files: targetFiles, directories: targetDirectories, context: "manifest target")
    }

    // MARK: - Transactional restore

    func restore(session: RestoreSession, selectedItemIDs: Set<String>,
                 now: Date = Date(),
                 shouldCancel: @Sendable () -> Bool = { false }) throws -> RestoreReport {
        try checkCancellation(shouldCancel)
        try validate(manifest: session.manifest)

        // Repeat every inspection check: callers can keep a session for an
        // arbitrary time, during which either the zip or temp tree may change.
        let entries = try parseCentralDirectory(zipURL: session.zipURL)
        let actual = try scanExtractedTree(session.extractedDirectory)
        try compareTrees(actual, expected: expandedTree(entries), context: "ZIP extraction")
        let expected = try manifestTree(session.manifest)
        try compareTrees(expandedTree(entries), expected: expected,
                         context: "manifest/archive reconciliation")
        try verifyManifestFiles(session.manifest,
                                extractedDirectory: session.extractedDirectory)

        let fileManager = FileManager.default
        let rimeSnapshot: URL? = RimeSupport.installation(home: home).map {
            RimeSupport.snapshotURL(home: home, installation: $0)
        }
        var filePlans: [FilePlan] = []
        var directoryPlans: [DirectoryPlan] = []
        var directoryIndices: [String: Int] = [:]
        var skipped: [String] = []
        var skippedReasons: [String] = []

        func addDirectory(_ target: URL, root: URL, permissions: Int?) throws {
            guard Self.isInside(target, root: root, allowEqual: false) else {
                throw ConfigMateError.message("Directory target escapes its allowed root: \(target.path)")
            }
            let key = ArchivePath.collisionKey(target.standardizedFileURL.path)
            if let index = directoryIndices[key] {
                if permissions != nil { directoryPlans[index].permissions = permissions }
                return
            }
            directoryIndices[key] = directoryPlans.count
            directoryPlans.append(DirectoryPlan(
                target: target, allowedRoot: root, permissions: permissions))
        }

        func addMissingParents(of target: URL, root: URL) throws {
            var parents: [URL] = []
            var current = target.deletingLastPathComponent()
            while Self.isInside(current, root: root, allowEqual: false) {
                parents.append(current)
                current = current.deletingLastPathComponent()
            }
            guard current.standardizedFileURL.path == root.standardizedFileURL.path else {
                throw ConfigMateError.message("Target parent escapes its allowed root: \(target.path)")
            }
            for parent in parents.reversed() {
                try addDirectory(parent, root: root, permissions: nil)
            }
        }

        for item in session.manifest.items where selectedItemIDs.contains(item.id) {
            if item.kind != .rime {
                let permissions = Dictionary(uniqueKeysWithValues: item.directoryRecords.map {
                    (ArchivePath.collisionKey($0.path), $0.posixPermissions)
                })
                for directory in item.directories {
                    let target = try ArchivePath.destination(base: home, relativePath: directory)
                    try addMissingParents(of: target, root: home)
                    try addDirectory(target, root: home,
                                     permissions: permissions[ArchivePath.collisionKey(directory)] ?? nil)
                }
            }

            for file in item.files {
                try checkCancellation(shouldCancel)
                let source = try ArchivePath.destination(
                    base: session.extractedDirectory.appendingPathComponent("files")
                        .appendingPathComponent(item.id),
                    relativePath: file.archiveRelativePath)
                let target: URL?
                let allowedRoot: URL
                let preRestoreRelative: String
                if item.kind == .rime {
                    target = RimeSupport.restoreTarget(
                        fileName: (file.archiveRelativePath as NSString).lastPathComponent,
                        home: home, snapshotURL: rimeSnapshot)
                    allowedRoot = file.archiveRelativePath.hasSuffix(".userdb.txt")
                        ? rimeSnapshot ?? home : home
                    preRestoreRelative = "rime/" + file.archiveRelativePath
                } else {
                    target = try ArchivePath.destination(
                        base: home, relativePath: file.originalRelativePath)
                    allowedRoot = home
                    preRestoreRelative = file.originalRelativePath
                }
                guard let target else {
                    skipped.append(file.archiveRelativePath)
                    if item.kind == .rime && file.archiveRelativePath.hasSuffix(".userdb.txt") {
                        skippedReasons.append(
                            "\(file.archiveRelativePath): Rime sync snapshot is unavailable; configure sync_dir first.")
                    } else {
                        skippedReasons.append(
                            "\(file.archiveRelativePath): this Rime snapshot file is regenerable and is not restored.")
                    }
                    continue
                }
                if item.kind == .rime && file.archiveRelativePath.hasSuffix(".userdb.txt"),
                   let snapshot = rimeSnapshot,
                   (try? metadata(at: snapshot).isDirectory) != true {
                    skipped.append(file.archiveRelativePath)
                    skippedReasons.append(
                        "\(file.archiveRelativePath): Rime sync snapshot directory does not exist.")
                    continue
                }
                guard Self.isInside(target, root: allowedRoot, allowEqual: false) else {
                    throw ConfigMateError.message("Restore target escapes its allowed root: \(target.path)")
                }
                try validateSensitive(path: target.path)
                try validateSensitive(path: target.resolvingSymlinksInPath().path)
                try addMissingParents(of: target, root: allowedRoot)
                let redacted = item.redactedFiles.contains {
                    ArchivePath.collisionKey($0) == ArchivePath.collisionKey(file.archiveRelativePath)
                }
                let defaultPermissions = redacted ? 0o600 : 0o644
                let recordedPermissions = file.posixPermissions ?? defaultPermissions
                let safePermissions = redacted
                    ? (recordedPermissions & 0o700) | 0o600
                    : recordedPermissions & 0o777
                filePlans.append(FilePlan(
                    archivePath: file.archiveRelativePath,
                    originalPath: file.originalRelativePath,
                    source: source, target: target, allowedRoot: allowedRoot,
                    preRestoreRelativePath: preRestoreRelative,
                    expectedSHA256: file.sha256, expectedSize: file.size,
                    permissions: safePermissions, redacted: redacted,
                    isRime: item.kind == .rime))
            }
        }

        // Include dynamically resolved Rime targets in duplicate/case checks.
        try ArchivePath.validateNoConflicts(
            files: filePlans.map { Self.relativeToFilesystemRoot($0.target) },
            directories: directoryPlans.map { Self.relativeToFilesystemRoot($0.target) },
            context: "restore target")

        // Complete target preflight before creating PreRestore or changing any
        // destination. Dangling symlinks are detected by lstat, not fileExists.
        for index in filePlans.indices {
            try validateRealParent(of: filePlans[index].target,
                                   root: filePlans[index].allowedRoot)
            if let existing = try optionalMetadata(at: filePlans[index].target) {
                guard existing.isRegularFile, !existing.isSymbolicLink else {
                    throw ConfigMateError.message(
                        "Restore target is not a regular file: \(filePlans[index].target.path)")
                }
                filePlans[index].hadOriginal = true
                filePlans[index].originalPermissions = existing.permissions
                filePlans[index].originalFingerprint = existing.fingerprint
            }
        }
        for directory in directoryPlans {
            try validateRealParent(of: directory.target, root: directory.allowedRoot)
            if let existing = try optionalMetadata(at: directory.target) {
                guard existing.isDirectory, !existing.isSymbolicLink else {
                    throw ConfigMateError.message(
                        "Restore directory target is not a real directory: \(directory.target.path)")
                }
            }
        }

        var preRestoreDirectory: URL?
        var restoredDirectories = 0
        do {
            if filePlans.contains(where: \.hadOriginal) {
                let directory = try makeUniquePreRestoreDirectory(now: now)
                preRestoreDirectory = directory
                for index in filePlans.indices where filePlans[index].hadOriginal {
                    try checkCancellation(shouldCancel)
                    let preserved = try ArchivePath.destination(
                        base: directory, relativePath: filePlans[index].preRestoreRelativePath)
                    guard (try optionalMetadata(at: preserved)) == nil else {
                        // Never overwrite an earlier original, even if the plan
                        // or a caller supplied an unexpectedly colliding path.
                        throw ConfigMateError.message(
                            "PreRestore destination already exists: \(preserved.path)")
                    }
                    try validateRealParent(of: preserved, root: directory)
                    try fileManager.createDirectory(
                        at: preserved.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try validateRealParent(of: preserved, root: directory)
                    try secureCopy(from: filePlans[index].target, to: preserved,
                                   permissions: filePlans[index].originalPermissions,
                                   shouldCancel: shouldCancel)
                    filePlans[index].preservedURL = preserved
                }
            }

            // Create parents before files. Permissions are deliberately applied
            // last so a recorded read-only directory cannot block its children.
            directoryPlans.sort {
                if $0.target.pathComponents.count == $1.target.pathComponents.count {
                    return $0.target.path < $1.target.path
                }
                return $0.target.pathComponents.count < $1.target.pathComponents.count
            }
            for index in directoryPlans.indices {
                try checkCancellation(shouldCancel)
                try validateRealParent(of: directoryPlans[index].target,
                                       root: directoryPlans[index].allowedRoot)
                if let existing = try optionalMetadata(at: directoryPlans[index].target) {
                    guard existing.isDirectory, !existing.isSymbolicLink else {
                        throw ConfigMateError.message(
                            "Directory target changed during restore: \(directoryPlans[index].target.path)")
                    }
                    directoryPlans[index].originalPermissions = existing.permissions
                } else {
                    guard Darwin.mkdir(directoryPlans[index].target.path, 0o700) == 0 else {
                        throw ConfigMateError.message(
                            "Unable to create directory \(directoryPlans[index].target.path): \(String(cString: strerror(errno)))")
                    }
                    directoryPlans[index].didCreate = true
                    directoryPlans[index].originalPermissions = nil
                    restoredDirectories += 1
                }
            }

            for index in filePlans.indices {
                try checkCancellation(shouldCancel)
                try validateRealParent(of: filePlans[index].target,
                                       root: filePlans[index].allowedRoot)
                let temporary = filePlans[index].target.deletingLastPathComponent()
                    .appendingPathComponent(".ConfigMateRestore-\(UUID().uuidString).tmp")
                filePlans[index].temporaryURL = temporary
                try secureCopy(from: filePlans[index].source, to: temporary,
                               permissions: 0o600, shouldCancel: shouldCancel)
                let staged = try hashRegularFile(temporary)
                guard staged.sha256 == filePlans[index].expectedSHA256,
                      staged.size == filePlans[index].expectedSize else {
                    throw ConfigMateError.message(
                        "Source changed before atomic replacement: \(filePlans[index].archivePath)")
                }
                try setPermissions(filePlans[index].permissions, at: temporary)
                try checkCancellation(shouldCancel)
                try validateTargetUnchanged(filePlans[index])

                guard Darwin.rename(temporary.path, filePlans[index].target.path) == 0 else {
                    throw ConfigMateError.message(
                        "Atomic replacement failed for \(filePlans[index].target.path): \(String(cString: strerror(errno)))")
                }
                filePlans[index].temporaryURL = nil
                filePlans[index].applied = true
            }

            for index in directoryPlans.indices.sorted(by: {
                directoryPlans[$0].target.pathComponents.count
                    > directoryPlans[$1].target.pathComponents.count
            }) {
                guard let permissions = directoryPlans[index].permissions
                    ?? (directoryPlans[index].didCreate ? 0o755 : nil) else { continue }
                try checkCancellation(shouldCancel)
                try setPermissions(permissions & 0o777, at: directoryPlans[index].target)
                directoryPlans[index].permissionApplied = true
                if !directoryPlans[index].didCreate {
                    restoredDirectories += 1
                }
            }
            try checkCancellation(shouldCancel)
        } catch {
            let rollbackProblems = rollback(
                filePlans: &filePlans, directoryPlans: &directoryPlans)
            var message = "Restore failed: \(error.localizedDescription)."
            message += rollbackProblems.isEmpty
                ? " All applied changes were rolled back."
                : " Rollback problems: \(rollbackProblems.joined(separator: "; "))"
            if let preRestoreDirectory {
                message += " Original files remain in \(preRestoreDirectory.path)."
            }
            throw ConfigMateError.message(message)
        }

        let redactedRestored = filePlans.filter(\.redacted).map(\.originalPath)
        return RestoreReport(
            restoredFileCount: filePlans.count,
            restoredDirectoryCount: restoredDirectories,
            redactedFilesRestored: redactedRestored,
            skippedFiles: skipped,
            skippedReasons: skippedReasons,
            preRestoreDirectory: preRestoreDirectory,
            rimeRestored: filePlans.contains(where: \.isRime))
    }

    // MARK: - ZIP central directory

    private func parseCentralDirectory(zipURL: URL) throws -> [ZIPEntry] {
        let archiveMetadata = try metadata(at: zipURL)
        guard archiveMetadata.isRegularFile, !archiveMetadata.isSymbolicLink else {
            throw ConfigMateError.message("Backup is not a regular zip file.")
        }
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22, fileSize <= Self.maxArchiveBytes else {
            throw ConfigMateError.message("Zip is empty, too small, or too large.")
        }
        let tailLength = Int(min(fileSize, UInt64(22 + 65_535)))
        try handle.seek(toOffset: fileSize - UInt64(tailLength))
        let tail = try handle.read(upToCount: tailLength) ?? Data()
        guard tail.count == tailLength else {
            throw ConfigMateError.message("Unable to read the zip end record.")
        }
        var eocd: Int?
        if tailLength >= 22 {
            for index in stride(from: tailLength - 22, through: 0, by: -1) {
                guard Self.uint32(tail, index) == 0x0605_4B50 else { continue }
                let commentLength = Self.uint16(tail, index + 20)
                if index + 22 + commentLength == tailLength {
                    eocd = index
                    break
                }
            }
        }
        guard let eocd else {
            throw ConfigMateError.message("Zip end of central directory was not found.")
        }
        guard Self.uint16(tail, eocd + 4) == 0,
              Self.uint16(tail, eocd + 6) == 0,
              Self.uint16(tail, eocd + 8) == Self.uint16(tail, eocd + 10) else {
            throw ConfigMateError.message("Multi-disk zip archives are not supported.")
        }
        let count = Self.uint16(tail, eocd + 10)
        let centralSize32 = Self.uint32(tail, eocd + 12)
        let centralOffset32 = Self.uint32(tail, eocd + 16)
        guard count > 0, count <= Self.maxEntries,
              count != 0xFFFF, centralSize32 != UInt32.max,
              centralOffset32 != UInt32.max else {
            throw ConfigMateError.message("Zip64 or excessive zip entries are not supported.")
        }
        let centralSize = UInt64(centralSize32)
        let centralOffset = UInt64(centralOffset32)
        let eocdOffset = fileSize - UInt64(tailLength) + UInt64(eocd)
        guard centralSize > 0, centralSize <= UInt64(Self.maxCentralDirectoryBytes),
              centralOffset < eocdOffset, centralSize <= eocdOffset - centralOffset else {
            throw ConfigMateError.message("Invalid or excessive zip central directory.")
        }
        try handle.seek(toOffset: centralOffset)
        let central = try handle.read(upToCount: Int(centralSize)) ?? Data()
        guard central.count == Int(centralSize) else {
            throw ConfigMateError.message("Unable to read the complete zip central directory.")
        }

        var entries: [ZIPEntry] = []
        var offset = 0
        var totalSize: UInt64 = 0
        for _ in 0..<count {
            guard offset + 46 <= central.count,
                  Self.uint32(central, offset) == 0x0201_4B50 else {
                throw ConfigMateError.message("Malformed zip central directory entry.")
            }
            let madeBy = Self.uint16(central, offset + 4)
            let flags = Self.uint16(central, offset + 8)
            let compression = Self.uint16(central, offset + 10)
            let compressedSize = Self.uint32(central, offset + 20)
            let uncompressedSize = Self.uint32(central, offset + 24)
            let nameLength = Self.uint16(central, offset + 28)
            let extraLength = Self.uint16(central, offset + 30)
            let commentLength = Self.uint16(central, offset + 32)
            let externalAttributes = Self.uint32(central, offset + 38)
            let localOffset = Self.uint32(central, offset + 42)
            let entryLength = 46 + nameLength + extraLength + commentLength
            guard nameLength > 0, nameLength <= Self.maxPathBytes,
                  offset + entryLength <= central.count,
                  compressedSize != UInt32.max, uncompressedSize != UInt32.max,
                  UInt64(localOffset) < centralOffset else {
                throw ConfigMateError.message("Unsupported or malformed zip entry metadata.")
            }
            guard flags & 0x0041 == 0 else {
                throw ConfigMateError.message("Encrypted zip entries are not supported.")
            }
            guard compression == 0 || compression == 8 else {
                throw ConfigMateError.message("Unsupported zip compression method: \(compression).")
            }
            let nameData = central.subdata(in: offset + 46..<offset + 46 + nameLength)
            guard var name = String(data: nameData, encoding: .utf8), !name.utf8.contains(0) else {
                throw ConfigMateError.message("Zip entry names must be valid UTF-8.")
            }
            let directoryHint = name.hasSuffix("/")
            if directoryHint { name = String(name.dropLast()) }
            let path = try ArchivePath.validated(name)
            let fileType = Int(externalAttributes >> 16) & 0xF000
            let madeBySystem = madeBy >> 8
            if fileType == 0xA000 {
                throw ConfigMateError.message("Symbolic links in zip archives are not allowed: \(path)")
            }
            if madeBySystem == 3 && fileType != 0
                && fileType != 0x8000 && fileType != 0x4000 {
                throw ConfigMateError.message("Non-regular zip entry is not allowed: \(path)")
            }
            if directoryHint && fileType == 0x8000 {
                throw ConfigMateError.message("Zip entry type conflicts with its name: \(path)")
            }
            let isDirectory = directoryHint || (madeBySystem == 3 && fileType == 0x4000)
            if isDirectory && uncompressedSize != 0 {
                throw ConfigMateError.message("Zip directory entry contains file data: \(path)")
            }
            if !isDirectory && UInt64(uncompressedSize) > Self.maxSingleFileBytes {
                throw ConfigMateError.message("Zip entry exceeds the single-file limit: \(path)")
            }
            let (newTotal, overflow) = totalSize.addingReportingOverflow(UInt64(uncompressedSize))
            guard !overflow, newTotal <= Self.maxTotalFileBytes else {
                throw ConfigMateError.message("Zip exceeds the total uncompressed size limit.")
            }
            totalSize = newTotal
            guard path == "manifest.json" || path == EnvironmentReport.fileName
                || path == "files" || path.hasPrefix("files/") else {
                throw ConfigMateError.message("Unexpected top-level zip entry: \(path)")
            }
            if path == "files" && !isDirectory {
                throw ConfigMateError.message("The zip files root cannot be a regular file.")
            }
            entries.append(ZIPEntry(path: path, isDirectory: isDirectory,
                                    uncompressedSize: UInt64(uncompressedSize)))
            offset += entryLength
        }
        guard offset == central.count else {
            throw ConfigMateError.message("Unexpected data in zip central directory.")
        }
        try ArchivePath.validateNoConflicts(
            files: entries.filter { !$0.isDirectory }.map(\.path),
            directories: entries.filter(\.isDirectory).map(\.path), context: "zip")
        return entries
    }

    private static func uint16(_ data: Data, _ offset: Int) -> Int {
        Int(data[offset]) | (Int(data[offset + 1]) << 8)
    }

    private static func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: - Extracted-tree reconciliation and hashes

    private func scanExtractedTree(_ root: URL) throws -> [TreeEntry] {
        var result: [TreeEntry] = []
        func walk(_ directory: URL, relativeBase: String?) throws {
            let children = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
            for child in children {
                guard result.count < Self.maxExtractedEntries else {
                    throw ConfigMateError.message("Extracted archive contains too many entries.")
                }
                let path = relativeBase.map { "\($0)/\(child.lastPathComponent)" }
                    ?? child.lastPathComponent
                _ = try ArchivePath.validated(path)
                let info = try metadata(at: child)
                guard !info.isSymbolicLink else {
                    throw ConfigMateError.message("Extracted symbolic link is not allowed: \(path)")
                }
                if info.isDirectory {
                    result.append(TreeEntry(path: path, isDirectory: true))
                    try walk(child, relativeBase: path)
                } else if info.isRegularFile {
                    result.append(TreeEntry(path: path, isDirectory: false))
                } else {
                    throw ConfigMateError.message("Extracted non-regular entry is not allowed: \(path)")
                }
            }
        }
        try walk(root, relativeBase: nil)
        try ArchivePath.validateNoConflicts(
            files: result.filter { !$0.isDirectory }.map(\.path),
            directories: result.filter(\.isDirectory).map(\.path), context: "extracted tree")
        return result
    }

    private func expandedTree(_ entries: [ZIPEntry]) -> [TreeEntry] {
        var files: [String: TreeEntry] = [:]
        var directories: [String: TreeEntry] = [:]
        for entry in entries {
            if entry.isDirectory {
                directories[ArchivePath.collisionKey(entry.path)] = TreeEntry(
                    path: entry.path, isDirectory: true)
            } else {
                files[ArchivePath.collisionKey(entry.path)] = TreeEntry(
                    path: entry.path, isDirectory: false)
            }
            let components = entry.path.split(separator: "/").map(String.init)
            if components.count > 1 {
                for count in 1..<components.count {
                    let parent = components.prefix(count).joined(separator: "/")
                    directories[ArchivePath.collisionKey(parent)] = TreeEntry(
                        path: parent, isDirectory: true)
                }
            }
        }
        return Array(files.values) + Array(directories.values)
    }

    private func manifestTree(_ manifest: Manifest) throws -> [TreeEntry] {
        var entries = [
            ZIPEntry(path: "manifest.json", isDirectory: false, uncompressedSize: 0),
        ]
        if manifest.hasEnvironmentReport {
            entries.append(ZIPEntry(path: EnvironmentReport.fileName,
                                    isDirectory: false, uncompressedSize: 0))
        }
        for item in manifest.items {
            for file in item.files {
                entries.append(ZIPEntry(
                    path: "files/\(item.id)/\(file.archiveRelativePath)",
                    isDirectory: false, uncompressedSize: UInt64(file.size)))
            }
            for directory in item.directories {
                entries.append(ZIPEntry(path: "files/\(item.id)/\(directory)",
                                        isDirectory: true, uncompressedSize: 0))
            }
        }
        return expandedTree(entries)
    }

    private func compareTrees(_ lhs: [TreeEntry], _ rhs: [TreeEntry]? = nil,
                              expected rhsEntries: [TreeEntry], context: String) throws {
        let right = rhs ?? rhsEntries
        func dictionary(_ entries: [TreeEntry]) -> [String: TreeEntry] {
            Dictionary(uniqueKeysWithValues: entries.map {
                (ArchivePath.collisionKey($0.path), $0)
            })
        }
        let leftMap = dictionary(lhs)
        let rightMap = dictionary(right)
        guard leftMap.count == rightMap.count else {
            throw ConfigMateError.message("\(context): entry count does not match exactly.")
        }
        for (key, left) in leftMap {
            guard let right = rightMap[key], left.isDirectory == right.isDirectory else {
                throw ConfigMateError.message(
                    "\(context): missing entry or file/directory type mismatch at \(left.path).")
            }
        }
    }

    private func verifyManifestFiles(_ manifest: Manifest, extractedDirectory: URL) throws {
        for item in manifest.items {
            for file in item.files {
                let source = try ArchivePath.destination(
                    base: extractedDirectory.appendingPathComponent("files")
                        .appendingPathComponent(item.id),
                    relativePath: file.archiveRelativePath)
                let hashed = try hashRegularFile(source)
                guard hashed.size == file.size, hashed.sha256 == file.sha256 else {
                    throw ConfigMateError.message(
                        "Archived file failed size or SHA-256 validation: \(file.archiveRelativePath)")
                }
            }
        }
    }

    private func hashRegularFile(_ url: URL) throws -> (sha256: String, size: Int64) {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ConfigMateError.message("Unable to open regular file safely: \(url.path)")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = Darwin.stat()
        guard Darwin.fstat(descriptor, &info) == 0, Self.isRegularFile(info.st_mode),
              info.st_size >= 0, UInt64(info.st_size) <= Self.maxSingleFileBytes else {
            throw ConfigMateError.message("Expected a bounded regular file: \(url.path)")
        }
        var hasher = SHA256()
        var size: Int64 = 0
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            let (next, overflow) = size.addingReportingOverflow(Int64(data.count))
            guard !overflow, next <= Int64(Self.maxSingleFileBytes) else {
                throw ConfigMateError.message("File grew beyond the restore limit: \(url.path)")
            }
            size = next
            hasher.update(data: data)
        }
        var finalInfo = Darwin.stat()
        guard Darwin.fstat(descriptor, &finalInfo) == 0, finalInfo.st_size == size else {
            throw ConfigMateError.message("File changed while being hashed: \(url.path)")
        }
        return (Self.hex(hasher.finalize()), size)
    }

    // MARK: - Target safety and rollback

    private func validateRealParent(of target: URL, root: URL) throws {
        guard Self.isInside(target, root: root, allowEqual: false) else {
            throw ConfigMateError.message("Target escapes its allowed root: \(target.path)")
        }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var rootInfo = Darwin.stat()
        guard Darwin.lstat(resolvedRoot.path, &rootInfo) == 0, Self.isDirectory(rootInfo.st_mode) else {
            throw ConfigMateError.message("Restore root is not an existing directory: \(root.path)")
        }
        let resolvedParent = target.deletingLastPathComponent()
            .resolvingSymlinksInPath().standardizedFileURL
        guard Self.isInside(resolvedParent, root: resolvedRoot, allowEqual: true) else {
            throw ConfigMateError.message(
                "A parent symbolic link escapes the restore root: \(target.path)")
        }
        var existingAncestor = target.deletingLastPathComponent()
        while true {
            if try optionalMetadata(at: existingAncestor) != nil { break }
            if existingAncestor.standardizedFileURL.path == root.standardizedFileURL.path { break }
            let parent = existingAncestor.deletingLastPathComponent()
            guard parent.path != existingAncestor.path else { break }
            existingAncestor = parent
        }
        let resolvedAncestor = existingAncestor.resolvingSymlinksInPath().standardizedFileURL
        guard Self.isInside(resolvedAncestor, root: resolvedRoot, allowEqual: true) else {
            throw ConfigMateError.message(
                "An existing parent symbolic link escapes the restore root: \(target.path)")
        }
    }

    private func validateTargetUnchanged(_ plan: FilePlan) throws {
        try validateRealParent(of: plan.target, root: plan.allowedRoot)
        let current = try optionalMetadata(at: plan.target)
        switch (plan.hadOriginal, current) {
        case (false, nil):
            return
        case (true, let existing?):
            guard existing.isRegularFile, existing.fingerprint == plan.originalFingerprint else {
                throw ConfigMateError.message(
                    "Target changed after PreRestore; refusing to overwrite it: \(plan.target.path)")
            }
        default:
            throw ConfigMateError.message(
                "Target appeared or disappeared during restore: \(plan.target.path)")
        }
    }

    private func rollback(filePlans: inout [FilePlan],
                          directoryPlans: inout [DirectoryPlan]) -> [String] {
        var problems: [String] = []

        // Restore write access before creating rollback temp files.
        for directory in directoryPlans where directory.permissionApplied {
            let permissions = directory.didCreate ? 0o700 : directory.originalPermissions
            if let permissions, Darwin.chmod(directory.target.path, mode_t(permissions)) != 0 {
                problems.append("cannot restore directory permissions at \(directory.target.path)")
            }
        }
        for index in filePlans.indices.reversed() {
            if let temporary = filePlans[index].temporaryURL {
                _ = Darwin.unlink(temporary.path)
                filePlans[index].temporaryURL = nil
            }
            guard filePlans[index].applied else { continue }
            do {
                if filePlans[index].hadOriginal {
                    guard let preserved = filePlans[index].preservedURL else {
                        throw ConfigMateError.message("missing PreRestore copy")
                    }
                    let temporary = filePlans[index].target.deletingLastPathComponent()
                        .appendingPathComponent(".ConfigMateRollback-\(UUID().uuidString).tmp")
                    defer { _ = Darwin.unlink(temporary.path) }
                    try secureCopy(from: preserved, to: temporary,
                                   permissions: filePlans[index].originalPermissions)
                    guard Darwin.rename(temporary.path, filePlans[index].target.path) == 0 else {
                        throw ConfigMateError.message(String(cString: strerror(errno)))
                    }
                } else {
                    let current = try metadata(at: filePlans[index].target)
                    guard current.isRegularFile, !current.isSymbolicLink else {
                        throw ConfigMateError.message("restored target is no longer a regular file")
                    }
                    guard Darwin.unlink(filePlans[index].target.path) == 0 else {
                        throw ConfigMateError.message(String(cString: strerror(errno)))
                    }
                }
                filePlans[index].applied = false
            } catch {
                problems.append("\(filePlans[index].target.path): \(error.localizedDescription)")
            }
        }
        for index in directoryPlans.indices.sorted(by: {
            directoryPlans[$0].target.pathComponents.count
                > directoryPlans[$1].target.pathComponents.count
        }) where directoryPlans[index].didCreate {
            if Darwin.rmdir(directoryPlans[index].target.path) != 0 {
                problems.append("cannot remove created directory \(directoryPlans[index].target.path)")
            }
        }
        return problems
    }

    private func makeUniquePreRestoreDirectory(now: Date) throws -> URL {
        try FileManager.default.createDirectory(
            at: preRestoreBaseDirectory, withIntermediateDirectories: true)
        let stamp = Timestamp.fileNameStamp(now)
        for _ in 0..<100 {
            let candidate = preRestoreBaseDirectory.appendingPathComponent(
                "\(stamp)-\(UUID().uuidString)")
            if Darwin.mkdir(candidate.path, 0o700) == 0 { return candidate }
            if errno != EEXIST {
                throw ConfigMateError.message(
                    "Unable to create PreRestore directory: \(String(cString: strerror(errno)))")
            }
        }
        throw ConfigMateError.message("Unable to allocate a unique PreRestore directory.")
    }

    // MARK: - File and metadata helpers

    private func secureCopy(from source: URL, to destination: URL, permissions: Int,
                            shouldCancel: @Sendable () -> Bool = { false }) throws {
        let inputDescriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW)
        guard inputDescriptor >= 0 else {
            throw ConfigMateError.message("Unable to open source file safely: \(source.path)")
        }
        let input = FileHandle(fileDescriptor: inputDescriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var sourceInfo = Darwin.stat()
        guard Darwin.fstat(inputDescriptor, &sourceInfo) == 0,
              Self.isRegularFile(sourceInfo.st_mode) else {
            throw ConfigMateError.message("Source is not a regular file: \(source.path)")
        }
        let outputDescriptor = Darwin.open(
            destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard outputDescriptor >= 0 else {
            throw ConfigMateError.message("Unable to create temporary file: \(destination.path)")
        }
        let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
        do {
            var copied: Int64 = 0
            while true {
                try checkCancellation(shouldCancel)
                let data = try input.read(upToCount: 1024 * 1024) ?? Data()
                if data.isEmpty { break }
                let (next, overflow) = copied.addingReportingOverflow(Int64(data.count))
                guard !overflow else { throw ConfigMateError.message("File is too large to copy.") }
                copied = next
                try output.write(contentsOf: data)
            }
            var finalInfo = Darwin.stat()
            guard Darwin.fstat(inputDescriptor, &finalInfo) == 0,
                  Self.isRegularFile(finalInfo.st_mode), finalInfo.st_size == copied else {
                throw ConfigMateError.message("Source changed while being copied: \(source.path)")
            }
            try output.synchronize()
            try output.close()
            guard Darwin.chmod(destination.path, mode_t(permissions & 0o777)) == 0 else {
                throw ConfigMateError.message("Unable to set restored file permissions.")
            }
        } catch {
            try? output.close()
            _ = Darwin.unlink(destination.path)
            throw error
        }
    }

    private func metadata(at url: URL) throws -> Metadata {
        guard let metadata = try optionalMetadata(at: url) else {
            throw ConfigMateError.message("File does not exist: \(url.path)")
        }
        return metadata
    }

    private func optionalMetadata(at url: URL) throws -> Metadata? {
        var info = Darwin.stat()
        guard Darwin.lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw ConfigMateError.message(
                "Unable to inspect \(url.path): \(String(cString: strerror(errno)))")
        }
        return Metadata(
            permissions: Int(info.st_mode) & 0o777,
            size: Int64(info.st_size),
            isRegularFile: Self.isRegularFile(info.st_mode),
            isDirectory: Self.isDirectory(info.st_mode),
            isSymbolicLink: Self.isSymbolicLink(info.st_mode),
            fingerprint: Fingerprint(
                device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec)))
    }

    private func validateSensitive(path: String) throws {
        if PathSafety.isSensitive(path: path) {
            throw ConfigMateError.message("Sensitive restore target is not allowed: \(path)")
        }
    }

    private func validatePermissions(_ permissions: Int?) throws {
        if let permissions, !(0...0o777).contains(permissions) {
            throw ConfigMateError.message("Invalid POSIX permissions in manifest.")
        }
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

    private static func relativeToFilesystemRoot(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    private static func isInside(_ child: URL, root: URL, allowEqual: Bool) -> Bool {
        let childPath = child.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        if childPath == rootPath { return allowEqual }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return childPath.hasPrefix(prefix)
    }

    private static func rimeHomeTargetExists(fileName: String) -> Bool {
        fileName.hasSuffix(".custom.yaml") || fileName == "user.yaml"
            || fileName == "custom_phrase.txt"
    }

    private static func isSHA256(_ string: String) -> Bool {
        string.count == 64 && string.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
        }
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
