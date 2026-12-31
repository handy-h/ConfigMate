import Foundation

enum ItemKind: String, Codable, Sendable {
    case standard
    case rime
    case custom
}

enum ChangeStatus: String, Sendable {
    case changed
    case unchanged
    case neverBackedUp
    case unknown
}

struct ScannedFile: Identifiable, Hashable, Sendable {
    /// Absolute path of the source file on this machine.
    var sourcePath: String
    /// Path inside the backup archive, relative to `files/<item-id>/`.
    var archiveRelativePath: String
    /// Original path relative to the home directory (recorded in the manifest).
    var originalRelativePath: String
    var size: Int64
    var modified: Date
    var sha256: String
    /// True when credential values were replaced with a placeholder.
    /// `sha256` is then the hash of the redacted content. Backup deliberately
    /// does not trust `redactedContent`; it reads and redacts the source again.
    var redacted: Bool = false
    var redactedContent: Data? = nil

    var id: String { archiveRelativePath }
}

struct ScannedItem: Identifiable, Sendable {
    var id: String
    var name: String
    var categoryKey: String
    var kind: ItemKind
    /// Human-readable source paths shown in the list.
    var displayPaths: [String]
    var files: [ScannedFile]
    /// Directories (relative to home) covered by this item, including empty
    /// ones, so a whole-folder backup restores the folder structure too.
    var directories: [String] = []
    /// Non-fatal problems found while scanning, for display in the UI.
    var issues: [String] = []
    var itemHash: String
    var changeStatus: ChangeStatus
    /// Set when the tool exists but cannot be backed up (e.g. Rime without sync setup).
    var unavailableReasonKey: String?
    /// Rime only: the sync snapshot is older than the local custom files.
    var rimeSnapshotStale: Bool = false

    var totalSize: Int64 { SizeMath.sum(files.map(\.size)) }
    var latestModified: Date? { files.map(\.modified).max() }
    var isEmpty: Bool { files.isEmpty && unavailableReasonKey == nil }
    var isSelectable: Bool {
        (!files.isEmpty || !directories.isEmpty) && unavailableReasonKey == nil
    }
}

struct CustomItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    /// Path relative to the home directory.
    var relativePath: String
}

// MARK: - Backup manifest (stored as manifest.json inside the zip)

struct ManifestFile: Codable, Hashable, Sendable {
    var archiveRelativePath: String
    var originalRelativePath: String
    var sha256: String
    var size: Int64
    /// POSIX permission bits (the lower nine bits). Absent in v1 manifests.
    var posixPermissions: Int? = nil
}

/// Directory metadata added to v2 manifests. `ManifestItem.directories` is
/// retained so older readers can still recreate the directory structure.
struct ManifestDirectory: Codable, Hashable, Sendable {
    var path: String
    var posixPermissions: Int? = nil

    init(path: String, posixPermissions: Int? = nil) {
        self.path = path
        self.posixPermissions = posixPermissions
    }
}

struct ManifestItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: ItemKind
    var originalPaths: [String]
    var files: [ManifestFile]
    var itemHash: String
    /// Directories (relative to home) to recreate on restore, empty ones
    /// included. Absent in v1.0 manifests; decodes as empty there.
    var directories: [String] = []
    /// Archive-relative paths of files whose credentials were redacted.
    /// Absent in older manifests; decodes as empty there.
    var redactedFiles: [String] = []
    /// POSIX metadata for `directories`; absent in older v2 manifests.
    var directoryRecords: [ManifestDirectory] = []

    var totalSize: Int64 { SizeMath.sum(files.map(\.size)) }

    init(id: String, name: String, kind: ItemKind, originalPaths: [String],
         files: [ManifestFile], itemHash: String, directories: [String] = [],
         redactedFiles: [String] = [], directoryRecords: [ManifestDirectory] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.originalPaths = originalPaths
        self.files = files
        self.itemHash = itemHash
        self.directories = directories
        self.redactedFiles = redactedFiles
        self.directoryRecords = directoryRecords
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, originalPaths, files, itemHash, directories
        case redactedFiles, directoryRecords
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decode(ItemKind.self, forKey: .kind)
        originalPaths = try container.decode([String].self, forKey: .originalPaths)
        files = try container.decode([ManifestFile].self, forKey: .files)
        itemHash = try container.decode(String.self, forKey: .itemHash)
        directories = try container.decodeIfPresent([String].self, forKey: .directories) ?? []
        redactedFiles = try container.decodeIfPresent(
            [String].self, forKey: .redactedFiles) ?? []
        directoryRecords = try container.decodeIfPresent(
            [ManifestDirectory].self, forKey: .directoryRecords) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encode(originalPaths, forKey: .originalPaths)
        try container.encode(files, forKey: .files)
        try container.encode(itemHash, forKey: .itemHash)
        try container.encode(directories, forKey: .directories)
        try container.encode(redactedFiles, forKey: .redactedFiles)
        try container.encode(directoryRecords, forKey: .directoryRecords)
    }
}

struct Manifest: Codable, Sendable {
    var formatVersion: Int
    var createdAt: String
    var machineName: String
    var appVersion: String
    var items: [ManifestItem]
    /// True when the zip root contains environment-report.txt (v1.1+).
    /// Absent in v1.0 manifests; decodes as false there.
    var hasEnvironmentReport: Bool = false

    init(formatVersion: Int, createdAt: String, machineName: String,
         appVersion: String, items: [ManifestItem],
         hasEnvironmentReport: Bool = false) {
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.machineName = machineName
        self.appVersion = appVersion
        self.items = items
        self.hasEnvironmentReport = hasEnvironmentReport
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, createdAt, machineName, appVersion, items
        case hasEnvironmentReport
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        machineName = try container.decode(String.self, forKey: .machineName)
        appVersion = try container.decode(String.self, forKey: .appVersion)
        items = try container.decode([ManifestItem].self, forKey: .items)
        hasEnvironmentReport = try container.decodeIfPresent(
            Bool.self, forKey: .hasEnvironmentReport) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(machineName, forKey: .machineName)
        try container.encode(appVersion, forKey: .appVersion)
        try container.encode(items, forKey: .items)
        try container.encode(hasEnvironmentReport, forKey: .hasEnvironmentReport)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    static func decoded(from data: Data) throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: data)
    }
}

enum ConfigMateError: LocalizedError, Sendable {
    case message(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .cancelled: return "Operation cancelled."
        }
    }
}

/// Saturating addition keeps malformed metadata from trapping UI calculations.
enum SizeMath: Sendable {
    static func sum<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 {
        values.reduce(Int64(0)) { total, value in
            guard value >= 0 else { return total }
            let (next, overflow) = total.addingReportingOverflow(value)
            return overflow ? Int64.max : next
        }
    }
}

/// Lossless path handling shared by backup and restore. In particular, this
/// does not trim whitespace: `settings ` and `settings` are different files.
enum ArchivePath: Sendable {
    static func validated(_ path: String) throws -> String {
        guard !path.isEmpty, !path.utf8.contains(0) else {
            throw ConfigMateError.message("Empty or invalid path in backup manifest.")
        }
        guard !path.hasPrefix("/") && !path.hasPrefix("~") else {
            throw ConfigMateError.message("Absolute path is not allowed: \(path)")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            throw ConfigMateError.message("Empty path in backup manifest.")
        }
        for component in components {
            guard !component.isEmpty else {
                throw ConfigMateError.message("Ambiguous path is not allowed: \(path)")
            }
            guard component != "." && component != ".." else {
                throw ConfigMateError.message("Path traversal is not allowed: \(path)")
            }
        }
        return path
    }

    static func destination(base: URL, relativePath: String) throws -> URL {
        let safe = try validated(relativePath)
        let basePath = base.standardizedFileURL.path
        let result = base.appendingPathComponent(safe).standardizedFileURL
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard result.path != basePath, result.path.hasPrefix(prefix) else {
            throw ConfigMateError.message("Path escapes its destination: \(relativePath)")
        }
        return result
    }

    /// Key used to detect collisions on case-insensitive, normalization-
    /// insensitive volumes before staging or writing any files.
    static func collisionKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func validateNoConflicts(files: [String], directories: [String] = [],
                                    context: String) throws {
        var seen: [String: String] = [:]
        var fileKeys: Set<String> = []
        for (path, isDirectory) in files.map({ ($0, false) }) + directories.map({ ($0, true) }) {
            _ = try validated(path)
            let key = collisionKey(path)
            if let previous = seen[key] {
                throw ConfigMateError.message(
                    "Duplicate or case-conflicting \(context) paths: \(previous) and \(path)")
            }
            seen[key] = path
            if !isDirectory { fileKeys.insert(key) }
        }
        for key in seen.keys {
            let components = key.split(separator: "/").map(String.init)
            guard components.count > 1 else { continue }
            for count in 1..<components.count {
                let ancestor = components.prefix(count).joined(separator: "/")
                if fileKeys.contains(ancestor) {
                    throw ConfigMateError.message(
                        "A file is also used as a parent directory in \(context): \(ancestor)")
                }
            }
        }
    }
}
