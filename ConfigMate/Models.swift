import Foundation

enum ItemKind: String, Codable {
    case standard
    case rime
    case custom
}

enum ChangeStatus: String {
    case changed
    case unchanged
    case neverBackedUp
    case unknown
}

struct ScannedFile: Identifiable, Hashable {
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
    /// `sha256` is then the hash of the redacted content, and
    /// `redactedContent` is what backup writes into the zip.
    var redacted: Bool = false
    var redactedContent: Data? = nil

    var id: String { archiveRelativePath }
}

struct ScannedItem: Identifiable {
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
    var itemHash: String
    var changeStatus: ChangeStatus
    /// Set when the tool exists but cannot be backed up (e.g. Rime without sync setup).
    var unavailableReasonKey: String?
    /// Rime only: the sync snapshot is older than the local custom files.
    var rimeSnapshotStale: Bool = false

    var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }
    var latestModified: Date? { files.map(\.modified).max() }
    var isEmpty: Bool { files.isEmpty && unavailableReasonKey == nil }
    var isSelectable: Bool {
        (!files.isEmpty || !directories.isEmpty) && unavailableReasonKey == nil
    }
}

struct CustomItem: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    /// Path relative to the home directory.
    var relativePath: String
}

// MARK: - Backup manifest (stored as manifest.json inside the zip)

struct ManifestFile: Codable, Hashable {
    var archiveRelativePath: String
    var originalRelativePath: String
    var sha256: String
    var size: Int64
}

struct ManifestItem: Codable, Identifiable, Hashable {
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

    var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    init(id: String, name: String, kind: ItemKind, originalPaths: [String],
         files: [ManifestFile], itemHash: String, directories: [String] = [],
         redactedFiles: [String] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.originalPaths = originalPaths
        self.files = files
        self.itemHash = itemHash
        self.directories = directories
        self.redactedFiles = redactedFiles
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, originalPaths, files, itemHash, directories
        case redactedFiles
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
    }
}

struct Manifest: Codable {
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

enum ConfigMateError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
