import Foundation

/// Persists ConfigMate's own state (last-backup hashes, custom items) as JSON
/// under `~/Library/Application Support/ConfigMate/`.
struct StateStore {
    var directory: URL

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ConfigMate")
    }

    init(directory: URL = StateStore.defaultDirectory) {
        self.directory = directory
    }

    var preRestoreDirectory: URL {
        directory.appendingPathComponent("PreRestore")
    }

    // MARK: Last-backup hashes (change detection)

    private var hashesURL: URL { directory.appendingPathComponent("last-backup-hashes.json") }

    func loadLastBackupHashes() -> [String: String] {
        guard let data = try? Data(contentsOf: hashesURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    func saveLastBackupHashes(_ hashes: [String: String]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(hashes).write(to: hashesURL, options: .atomic)
    }

    // MARK: Custom items

    private var customItemsURL: URL { directory.appendingPathComponent("custom-items.json") }

    func loadCustomItems() -> [CustomItem] {
        guard let data = try? Data(contentsOf: customItemsURL),
              let decoded = try? JSONDecoder().decode([CustomItem].self, from: data) else {
            return []
        }
        return decoded
    }

    func saveCustomItems(_ items: [CustomItem]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(items).write(to: customItemsURL, options: .atomic)
    }
}
