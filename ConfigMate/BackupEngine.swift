import Foundation

struct BackupResult {
    var zipURL: URL
    var manifest: Manifest
}

/// Creates `ConfigMate-yyyyMMdd-HHmmss.zip` containing `manifest.json`,
/// `environment-report.txt` (reference only) plus
/// `files/<item-id>/<original relative path>` for every backed-up file.
/// Whole-folder items also recreate their directory structure (empty
/// subdirectories included) inside the archive.
/// Uses the system `/usr/bin/zip`; no third-party dependencies.
struct BackupEngine {
    var appVersion: String
    /// Injectable for tests; production snapshots the real environment.
    var environmentReport: () -> String = { EnvironmentReport.generate() }

    static var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
    }

    func createBackup(items: [ScannedItem], destinationDirectory: URL,
                      now: Date = Date()) throws -> BackupResult {
        let fileManager = FileManager.default
        let selected = items.filter { !$0.files.isEmpty || !$0.directories.isEmpty }
        guard !selected.isEmpty else {
            throw ConfigMateError.message("Nothing selected to back up.")
        }
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateBackup-\(UUID().uuidString)")
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        var manifestItems: [ManifestItem] = []
        for item in selected {
            // Recreate the folder structure (empty subdirectories included).
            for directory in item.directories {
                let destination = try PathSafety.destinationURL(
                    base: staging.appendingPathComponent("files").appendingPathComponent(item.id),
                    relativePath: directory)
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            }
            var manifestFiles: [ManifestFile] = []
            for file in item.files {
                let destination = try PathSafety.destinationURL(
                    base: staging.appendingPathComponent("files").appendingPathComponent(item.id),
                    relativePath: file.archiveRelativePath)
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let redactedContent = file.redactedContent {
                    // Never archive plain-text credentials.
                    try redactedContent.write(to: destination)
                } else {
                    try fileManager.copyItem(
                        at: URL(fileURLWithPath: file.sourcePath), to: destination)
                }
                manifestFiles.append(ManifestFile(
                    archiveRelativePath: file.archiveRelativePath,
                    originalRelativePath: file.originalRelativePath,
                    sha256: file.sha256,
                    size: file.redactedContent.map { Int64($0.count) } ?? file.size))
            }
            manifestItems.append(ManifestItem(
                id: item.id, name: item.name, kind: item.kind,
                originalPaths: item.displayPaths, files: manifestFiles,
                itemHash: item.itemHash, directories: item.directories,
                redactedFiles: item.files.filter(\.redacted)
                    .map(\.archiveRelativePath)))
        }

        try environmentReport().write(
            to: staging.appendingPathComponent(EnvironmentReport.fileName),
            atomically: true, encoding: .utf8)

        let manifest = Manifest(
            formatVersion: 2,
            createdAt: Timestamp.iso8601(now),
            machineName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            appVersion: appVersion,
            items: manifestItems,
            hasEnvironmentReport: true)
        try manifest.encoded().write(to: staging.appendingPathComponent("manifest.json"))

        var zipURL = destinationDirectory
            .appendingPathComponent("ConfigMate-\(Timestamp.fileNameStamp(now)).zip")
        var suffix = 2
        while fileManager.fileExists(atPath: zipURL.path) {
            zipURL = destinationDirectory.appendingPathComponent(
                "ConfigMate-\(Timestamp.fileNameStamp(now))-\(suffix).zip")
            suffix += 1
        }
        try ProcessRunner.run("/usr/bin/zip", arguments: ["-r", "-q", zipURL.path, "."],
                              currentDirectory: staging)
        guard fileManager.fileExists(atPath: zipURL.path) else {
            throw ConfigMateError.message("Backup zip was not created.")
        }
        return BackupResult(zipURL: zipURL, manifest: manifest)
    }
}
