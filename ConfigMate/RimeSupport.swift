import Foundation

struct RimeInstallation: Equatable {
    var syncDir: String
    var installationID: String
}

/// Rime (Squirrel) is backed up through its official sync snapshot only:
/// `sync_dir/<installation_id>/` as declared in `~/Library/Rime/installation.yaml`.
enum RimeSupport {
    static let rimeRelativePath = "Library/Rime"

    /// Parses only top-level sync_dir/installation_id keys. Inline comments,
    /// CRLF, a UTF-8 BOM and YAML single-quote escaping are handled without
    /// accepting nested lookalike keys or silently letting duplicates win.
    static func parseInstallationYAML(_ text: String) -> RimeInstallation? {
        let input = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var syncDir: String?
        var installationID: String?

        // String.split treats CRLF as one grapheme cluster on some Swift
        // versions; NSString-style components reliably separates the LF first.
        for rawLine in input.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            guard !line.isEmpty, line.first != " ", line.first != "\t",
                  line.first != "#", let colon = line.firstIndex(of: ":") else {
                continue
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard key == "sync_dir" || key == "installation_id" else { continue }
            guard let value = parseScalar(String(line[line.index(after: colon)...])),
                  !value.isEmpty else { return nil }

            switch key {
            case "sync_dir":
                guard syncDir == nil else { return nil }
                syncDir = value
            case "installation_id":
                guard installationID == nil else { return nil }
                installationID = value
            default:
                break
            }
        }
        guard let syncDir, !syncDir.isEmpty,
              let installationID, isValidComponent(installationID) else {
            return nil
        }
        return RimeInstallation(syncDir: syncDir, installationID: installationID)
    }

    private static func parseScalar(_ raw: String) -> String? {
        guard let firstIndex = raw.firstIndex(where: { !$0.isWhitespace }) else { return nil }
        let first = raw[firstIndex]
        if first == "'" || first == "\"" {
            let quote = first
            var index = raw.index(after: firstIndex)
            var value = ""
            while index < raw.endIndex {
                let character = raw[index]
                if character == quote {
                    if quote == "'" {
                        let next = raw.index(after: index)
                        if next < raw.endIndex, raw[next] == "'" {
                            value.append("'")
                            index = raw.index(after: next)
                            continue
                        }
                    }
                    let remainder = raw[raw.index(after: index)...]
                    guard remainder.allSatisfy({ $0.isWhitespace })
                            || remainder.first(where: { !$0.isWhitespace }) == "#" else {
                        return nil
                    }
                    return value
                }
                if character == "\\" && quote == "\"" {
                    let next = raw.index(after: index)
                    guard next < raw.endIndex else { return nil }
                    let escaped = raw[next]
                    switch escaped {
                    case "\"": value.append("\"")
                    case "\\": value.append("\\")
                    case "/": value.append("/")
                    case "n": value.append("\n")
                    case "r": value.append("\r")
                    case "t": value.append("\t")
                    case "u":
                        let hexStart = raw.index(after: next)
                        guard let hexEnd = raw.index(
                            hexStart, offsetBy: 4, limitedBy: raw.endIndex),
                            hexEnd <= raw.endIndex else { return nil }
                        let hex = String(raw[hexStart..<hexEnd])
                        guard hex.count == 4, let scalarValue = UInt32(hex, radix: 16),
                              let scalar = UnicodeScalar(scalarValue) else { return nil }
                        value.unicodeScalars.append(scalar)
                        index = hexEnd
                        continue
                    default:
                        return nil
                    }
                    index = raw.index(after: next)
                    continue
                }
                if character.isNewline || character == "\0" { return nil }
                value.append(character)
                index = raw.index(after: index)
            }
            return nil
        }

        var end = raw.endIndex
        var index = firstIndex
        while index < raw.endIndex {
            if raw[index] == "#" {
                if index == firstIndex {
                    end = index
                    break
                }
                let previous = raw.index(before: index)
                if raw[previous].isWhitespace {
                    end = index
                    break
                }
            }
            index = raw.index(after: index)
        }
        return raw[firstIndex..<end].trimmingCharacters(in: .whitespaces)
    }

    static func installation(home: URL) -> RimeInstallation? {
        let url = home.appendingPathComponent(rimeRelativePath)
            .appendingPathComponent("installation.yaml")
        guard let values = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
            values.isRegularFile == true, values.isSymbolicLink != true,
            let size = values.fileSize, size <= 64 * 1024,
            let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8),
            let installation = parseInstallationYAML(text),
            validatedSnapshotURL(home: home, installation: installation) != nil else {
            return nil
        }
        return installation
    }

    /// Compatibility wrapper for existing callers. New code that needs to
    /// distinguish invalid configuration should use `validatedSnapshotURL`.
    /// Invalid input maps to a fresh, non-existent path inside Library/Rime;
    /// it can never redirect a read or write outside the home directory.
    static func snapshotURL(home: URL, installation: RimeInstallation) -> URL {
        validatedSnapshotURL(home: home, installation: installation)
            ?? home.appendingPathComponent(rimeRelativePath)
                .appendingPathComponent(".invalid-rime-snapshot-\(UUID().uuidString)")
    }

    /// Returns nil unless the standardized sync directory and its real path
    /// stay inside home, and the snapshot is exactly one direct child below it.
    static func validatedSnapshotURL(
        home: URL, installation: RimeInstallation
    ) -> URL? {
        guard isValidComponent(installation.installationID),
              !installation.syncDir.isEmpty, !installation.syncDir.utf8.contains(0) else {
            return nil
        }

        let standardizedHome = home.standardizedFileURL
        var syncDir = installation.syncDir
        if syncDir == "~" {
            syncDir = standardizedHome.path
        } else if syncDir.hasPrefix("~/") {
            syncDir = standardizedHome.path + String(syncDir.dropFirst(1))
        } else if syncDir.hasPrefix("~") {
            return nil
        }

        let base: URL
        if syncDir.hasPrefix("/") {
            base = URL(fileURLWithPath: syncDir).standardizedFileURL
        } else {
            base = standardizedHome.appendingPathComponent(syncDir).standardizedFileURL
        }
        let snapshot = base.appendingPathComponent(
            installation.installationID, isDirectory: true).standardizedFileURL

        guard PathSafety.isContained(base, in: standardizedHome),
              PathSafety.isReallyContained(base, in: standardizedHome),
              PathSafety.isReallyContained(snapshot, in: standardizedHome),
              snapshot.deletingLastPathComponent().standardizedFileURL.path == base.path,
              !PathSafety.isSensitive(path: base.path),
              !PathSafety.isSensitive(path: base.resolvingSymlinksInPath().path),
              !PathSafety.isSensitive(path: snapshot.path),
              !PathSafety.isSensitive(path: snapshot.resolvingSymlinksInPath().path) else {
            return nil
        }
        return snapshot
    }

    private static func isValidComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", value != "~",
              !value.hasPrefix("/"), !value.contains("/"), !value.contains("\\"),
              !value.utf8.contains(0),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Compares content for matching config/export files, avoiding both
    /// touch-only false positives and cloud-download mtime false negatives.
    /// Live LevelDB userdb directories have no byte-equivalent snapshot file,
    /// so their latest content mtime remains a conservative fallback.
    static func snapshotIsStale(home: URL, snapshotFiles: [ScannedFile]) -> Bool {
        let snapshotByName = Dictionary(
            snapshotFiles.map { (($0.archiveRelativePath as NSString).lastPathComponent, $0) },
            uniquingKeysWith: { _, value in value })
        let snapshotLatest = snapshotFiles.map(\.modified).max()
        let rimeDir = home.appendingPathComponent(rimeRelativePath)
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: rimeDir,
            includingPropertiesForKeys: [
                .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                .contentModificationDateKey, .fileSizeKey,
            ]) else { return false }

        for url in contents {
            guard let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                .contentModificationDateKey, .fileSizeKey,
            ]), values.isSymbolicLink != true else { continue }
            let name = url.lastPathComponent
            let comparable = name.hasSuffix(".custom.yaml")
                || name == "custom_phrase.txt" || name == "user.yaml"
                || name.hasSuffix(".userdb.txt")

            if values.isRegularFile == true && comparable {
                guard PathSafety.isReallyContained(url, in: home),
                      !PathSafety.isSensitive(path: url.resolvingSymlinksInPath().path),
                      let snapshot = snapshotByName[name] else {
                    if comparable { return true }
                    continue
                }
                if let hash = contentHashForComparison(url: url, size: values.fileSize) {
                    if hash != snapshot.sha256 { return true }
                } else if let modified = values.contentModificationDate,
                          let latest = snapshotLatest, modified > latest {
                    return true
                }
            }

            if values.isDirectory == true && name.hasSuffix(".userdb") {
                if let latest = latestRegularFileModification(in: url) {
                    guard let snapshotLatest else { return true }
                    if latest > snapshotLatest { return true }
                }
            }
        }
        return false
    }

    private static func contentHashForComparison(url: URL, size: Int?) -> String? {
        if let size, size > maxInspectBytesForComparison {
            return try? Hashing.sha256(ofFileAt: url)
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let relative = PathSafety.relativePath(of: url, to: url.deletingLastPathComponent())
            ?? url.lastPathComponent
        let result = Redaction.redact(
            data: data, fileName: url.lastPathComponent, relativePath: relative)
        return result.failureReason == nil ? Hashing.sha256(of: result.data) : nil
    }

    private static let maxInspectBytesForComparison = 4 * 1024 * 1024

    private static func latestRegularFileModification(in directory: URL) -> Date? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
            ]) else { return nil }
        var latest: Date?
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
            ]) else { continue }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isRegularFile == true, let modified = values.contentModificationDate {
                latest = max(latest ?? .distantPast, modified)
            }
        }
        return latest
    }

    /// Where a snapshot file goes on restore. Returns nil for files we deliberately
    /// do not write back (schema/dict copies in the snapshot are regenerable and
    /// restoring them could overwrite a newer Rime installation).
    static func restoreTarget(fileName: String, home: URL, snapshotURL: URL?) -> URL? {
        guard isValidComponent(fileName) else { return nil }
        if fileName.hasSuffix(".userdb.txt") {
            guard let snapshotURL,
                  PathSafety.isReallyContained(snapshotURL, in: home),
                  !PathSafety.isSensitive(path: snapshotURL.resolvingSymlinksInPath().path) else {
                return nil
            }
            return snapshotURL.appendingPathComponent(fileName)
        }
        if fileName.hasSuffix(".custom.yaml")
            || fileName == "user.yaml"
            || fileName == "custom_phrase.txt" {
            let rimeDirectory = home.appendingPathComponent(rimeRelativePath)
            guard PathSafety.isReallyContained(rimeDirectory, in: home),
                  !PathSafety.isSensitive(path: rimeDirectory.resolvingSymlinksInPath().path) else {
                return nil
            }
            return rimeDirectory.appendingPathComponent(fileName)
        }
        return nil
    }
}
