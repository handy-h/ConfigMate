import Foundation

struct RestoreSession {
    var zipURL: URL
    var manifest: Manifest
    var extractedDirectory: URL
}

struct RestoreReport {
    var restoredFileCount: Int
    var restoredDirectoryCount: Int = 0
    /// Files restored in redacted form; user must refill credentials.
    var redactedFilesRestored: [String] = []
    var skippedFiles: [String]
    var preRestoreDirectory: URL?
    var rimeRestored: Bool
}

/// Restores a ConfigMate zip. Every path from the archive and the manifest is
/// validated so nothing can be written outside the home directory, and files
/// that are about to be overwritten are first copied to the PreRestore folder.
struct RestoreEngine {
    var home: URL
    var preRestoreBaseDirectory: URL

    /// Lists and validates zip entries, extracts to a temp directory, reads the manifest.
    func inspect(zipURL: URL) throws -> RestoreSession {
        let listing = try ProcessRunner.run("/usr/bin/unzip", arguments: ["-Z1", zipURL.path])
        for entry in listing.split(separator: "\n") {
            try PathSafety.validateZipEntry(String(entry))
        }
        let extracted = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateRestore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        do {
            try ProcessRunner.run("/usr/bin/unzip",
                                  arguments: ["-q", "-o", zipURL.path, "-d", extracted.path])
            let manifestData = try Data(contentsOf: extracted.appendingPathComponent("manifest.json"))
            let manifest = try Manifest.decoded(from: manifestData)
            try validate(manifest: manifest)
            return RestoreSession(zipURL: zipURL, manifest: manifest,
                                  extractedDirectory: extracted)
        } catch {
            try? FileManager.default.removeItem(at: extracted)
            throw error
        }
    }

    /// Validates every path recorded in the manifest.
    func validate(manifest: Manifest) throws {
        for item in manifest.items {
            _ = try PathSafety.validatedRelativePath(item.id)
            for directory in item.directories {
                _ = try PathSafety.validatedRelativePath(directory)
            }
            for redacted in item.redactedFiles {
                _ = try PathSafety.validatedRelativePath(redacted)
            }
            for file in item.files {
                _ = try PathSafety.validatedRelativePath(file.archiveRelativePath)
                if item.kind != .rime {
                    _ = try PathSafety.validatedRelativePath(file.originalRelativePath)
                }
            }
        }
    }

    func restore(session: RestoreSession, selectedItemIDs: Set<String>,
                 now: Date = Date()) throws -> RestoreReport {
        let fileManager = FileManager.default
        let preRestoreDir = preRestoreBaseDirectory
            .appendingPathComponent(Timestamp.fileNameStamp(now))
        var restored = 0
        var restoredDirectories = 0
        var redactedRestored: [String] = []
        var skipped: [String] = []
        var rimeRestored = false
        var madePreRestoreDir = false

        let rimeSnapshot: URL? = RimeSupport.installation(home: home).map {
            RimeSupport.snapshotURL(home: home, installation: $0)
        }

        for item in session.manifest.items where selectedItemIDs.contains(item.id) {
            // Rebuild the folder structure first (empty directories included).
            // Rime items carry no directories; their targets are special-cased.
            if item.kind != .rime {
                for directory in item.directories {
                    let target = try PathSafety.destinationURL(
                        base: home, relativePath: directory)
                    try fileManager.createDirectory(
                        at: target, withIntermediateDirectories: true)
                    restoredDirectories += 1
                }
            }
            for file in item.files {
                let source = try PathSafety.destinationURL(
                    base: session.extractedDirectory
                        .appendingPathComponent("files").appendingPathComponent(item.id),
                    relativePath: file.archiveRelativePath)
                guard fileManager.fileExists(atPath: source.path) else {
                    skipped.append(file.archiveRelativePath)
                    continue
                }

                let target: URL?
                let preRestoreRelative: String
                if item.kind == .rime {
                    target = RimeSupport.restoreTarget(
                        fileName: (file.archiveRelativePath as NSString).lastPathComponent,
                        home: home, snapshotURL: rimeSnapshot)
                    preRestoreRelative = "rime/" + file.archiveRelativePath
                } else {
                    target = try PathSafety.destinationURL(
                        base: home, relativePath: file.originalRelativePath)
                    preRestoreRelative = file.originalRelativePath
                }
                guard let target else {
                    skipped.append(file.archiveRelativePath)
                    continue
                }

                // Preserve whatever is about to be overwritten.
                if fileManager.fileExists(atPath: target.path) {
                    let preserved = try PathSafety.destinationURL(
                        base: preRestoreDir, relativePath: preRestoreRelative)
                    try fileManager.createDirectory(
                        at: preserved.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    if fileManager.fileExists(atPath: preserved.path) {
                        try fileManager.removeItem(at: preserved)
                    }
                    try fileManager.copyItem(at: target, to: preserved)
                    madePreRestoreDir = true
                    try fileManager.removeItem(at: target)
                }
                try fileManager.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.copyItem(at: source, to: target)
                restored += 1
                if item.redactedFiles.contains(file.archiveRelativePath) {
                    redactedRestored.append(file.originalRelativePath)
                }
                if item.kind == .rime { rimeRestored = true }
            }
        }

        return RestoreReport(
            restoredFileCount: restored,
            restoredDirectoryCount: restoredDirectories,
            redactedFilesRestored: redactedRestored,
            skippedFiles: skipped,
            preRestoreDirectory: madePreRestoreDir ? preRestoreDir : nil,
            rimeRestored: rimeRestored)
    }
}
