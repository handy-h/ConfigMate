import Foundation

/// Errors which must be shown instead of silently replacing a user's state.
enum StateStoreError: LocalizedError {
    case readFailed(path: String, underlying: Error)
    case corrupted(path: String, quarantinedPath: String?, reason: String)
    case writeBlocked(path: String)

    var errorDescription: String? {
        switch self {
        case .readFailed(let path, let underlying):
            return "Could not read state at \(path): \(underlying.localizedDescription)"
        case .corrupted(let path, let quarantinedPath, let reason):
            if let quarantinedPath {
                return "Invalid state at \(path) was moved to \(quarantinedPath). \(reason)"
            }
            return "Invalid state at \(path) could not be quarantined; writes are blocked. \(reason)"
        case .writeBlocked(let path):
            return "Writes to \(path) are blocked until its original state can be preserved."
        }
    }
}

/// Persists ConfigMate's own state (last-backup hashes, custom items) as
/// versioned JSON under `~/Library/Application Support/ConfigMate/`.
///
/// A single process owns this directory (enforced by ConfigMateApp). The lock
/// also makes every instance safe when a background operation and a scan read
/// or write at the same time. Corrupt files are quarantined before any default
/// value is returned, and are never silently overwritten.
final class StateStore: @unchecked Sendable {
    private static let schemaVersion = 1

    private struct Envelope<Payload: Codable>: Codable {
        var schemaVersion: Int
        var value: Payload
    }

    let directory: URL
    private let lock = NSLock()
    private var blockedWritePaths: Set<String> = []
    private var lastLoadError: Error?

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

    /// The latest persistence problem, primarily for non-UI verification modes.
    var lastError: Error? {
        synchronized { lastLoadError }
    }

    // MARK: Last-backup hashes (change detection)

    private var hashesURL: URL { directory.appendingPathComponent("last-backup-hashes.json") }

    func loadLastBackupHashes() -> [String: String] {
        (try? loadLastBackupHashesWithDiagnostics()) ?? [:]
    }

    func loadLastBackupHashesWithDiagnostics() throws -> [String: String] {
        try synchronized {
            try load(hashesURL, legacy: [String: String].self, empty: [:])
        }
    }

    func saveLastBackupHashes(_ hashes: [String: String]) throws {
        try synchronized {
            try save(hashes, to: hashesURL)
        }
    }

    // MARK: Custom items

    private var customItemsURL: URL { directory.appendingPathComponent("custom-items.json") }

    func loadCustomItems() -> [CustomItem] {
        (try? loadCustomItemsWithDiagnostics()) ?? []
    }

    func loadCustomItemsWithDiagnostics() throws -> [CustomItem] {
        try synchronized {
            try load(customItemsURL, legacy: [CustomItem].self, empty: [])
        }
    }

    func saveCustomItems(_ items: [CustomItem]) throws {
        try synchronized {
            try save(items, to: customItemsURL)
        }
    }

    // MARK: Versioned, atomic persistence

    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func load<Payload: Codable>(
        _ url: URL,
        legacy: Payload.Type,
        empty: Payload
    ) throws -> Payload {
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let failure = StateStoreError.readFailed(path: url.path, underlying: error)
            lastLoadError = failure
            throw failure
        }

        do {
            // Files written before schema versioning remain readable and are
            // migrated on the next successful save.
            if let envelope = try? JSONDecoder().decode(Envelope<Payload>.self, from: data) {
                guard envelope.schemaVersion == Self.schemaVersion else {
                    throw ConfigMateError.message(
                        "Unsupported state schema version \(envelope.schemaVersion).")
                }
                return envelope.value
            }
            return try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            let quarantine = url.deletingLastPathComponent().appendingPathComponent(
                "\(url.deletingPathExtension().lastPathComponent).corrupted-\(UUID().uuidString).json")
            let reason = error.localizedDescription
            do {
                try FileManager.default.moveItem(at: url, to: quarantine)
            } catch {
                blockedWritePaths.insert(url.path)
                let failure = StateStoreError.corrupted(
                    path: url.path, quarantinedPath: nil,
                    reason: "\(reason); \(error.localizedDescription)")
                lastLoadError = failure
                throw failure
            }
            let failure = StateStoreError.corrupted(
                path: url.path, quarantinedPath: quarantine.path, reason: reason)
            lastLoadError = failure
            throw failure
        }
    }

    private func save<Payload: Codable>(_ value: Payload, to url: URL) throws {
        guard !blockedWritePaths.contains(url.path) else {
            throw StateStoreError.writeBlocked(path: url.path)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Envelope(schemaVersion: Self.schemaVersion, value: value))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        // State contains private file paths. This is best-effort because the
        // atomic write has already succeeded and must not be reported as a
        // rollback when only a permission adjustment is unsupported.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
