import Foundation

struct RimeInstallation: Equatable {
    var syncDir: String
    var installationID: String
}

/// Rime (Squirrel) is backed up through its official sync snapshot only:
/// `sync_dir/<installation_id>/` as declared in `~/Library/Rime/installation.yaml`.
enum RimeSupport {
    static let rimeRelativePath = "Library/Rime"

    /// Tolerant parser for the two fields we need. Handles quotes and extra fields.
    static func parseInstallationYAML(_ text: String) -> RimeInstallation? {
        var syncDir: String?
        var installationID: String?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "sync_dir": syncDir = value
            case "installation_id": installationID = value
            default: break
            }
        }
        guard let syncDir, !syncDir.isEmpty,
              let installationID, !installationID.isEmpty else {
            return nil
        }
        return RimeInstallation(syncDir: syncDir, installationID: installationID)
    }

    static func installation(home: URL) -> RimeInstallation? {
        let url = home.appendingPathComponent(rimeRelativePath)
            .appendingPathComponent("installation.yaml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parseInstallationYAML(text)
    }

    static func snapshotURL(home: URL, installation: RimeInstallation) -> URL {
        var syncDir = installation.syncDir
        if syncDir == "~" {
            syncDir = home.path
        } else if syncDir.hasPrefix("~/") {
            syncDir = home.path + String(syncDir.dropFirst(1))
        }
        let base: URL
        if syncDir.hasPrefix("/") {
            base = URL(fileURLWithPath: syncDir)
        } else {
            base = home.appendingPathComponent(syncDir)
        }
        return base.appendingPathComponent(installation.installationID)
    }

    /// True when local `*.custom.yaml` files are newer than everything in the snapshot,
    /// meaning the user probably has not run Rime sync since editing the config.
    static func snapshotIsStale(home: URL, snapshotFiles: [ScannedFile]) -> Bool {
        guard let snapshotLatest = snapshotFiles.map(\.modified).max() else { return false }
        let rimeDir = home.appendingPathComponent(rimeRelativePath)
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: rimeDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in contents where url.lastPathComponent.hasSuffix(".custom.yaml") {
            if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate, modified > snapshotLatest {
                return true
            }
        }
        return false
    }

    /// Where a snapshot file goes on restore. Returns nil for files we deliberately
    /// do not write back (schema/dict copies in the snapshot are regenerable and
    /// restoring them could overwrite a newer Rime installation).
    static func restoreTarget(fileName: String, home: URL, snapshotURL: URL?) -> URL? {
        if fileName.hasSuffix(".userdb.txt") {
            // Lexicon export: goes back to the sync snapshot so Rime's own
            // sync import merges it on the next sync.
            return snapshotURL?.appendingPathComponent(fileName)
        }
        if fileName.hasSuffix(".custom.yaml")
            || fileName == "user.yaml"
            || fileName == "custom_phrase.txt" {
            return home.appendingPathComponent(rimeRelativePath)
                .appendingPathComponent(fileName)
        }
        return nil
    }
}
