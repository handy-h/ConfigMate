import Foundation

/// Rules that keep secrets out of backups and keep restore paths inside the home directory.
enum PathSafety {

    // MARK: Sensitive files (never scanned, never backed up)

    private static let sensitiveDirectoryNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker",
    ]

    private static let sensitiveExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "keystore", "jks",
    ]

    private static let sensitiveNameFragments: [String] = [
        "token", "secret", "password", "passwd", "credential",
        "private_key", "privatekey", "access_key", "api_key", "apikey",
    ]

    private static let sensitiveExactNames: Set<String> = [
        ".netrc", "service.json", "credentials", "auth.json",
        "key", ".env",
    ]

    static func isSensitive(path: String) -> Bool {
        let components = path.split(separator: "/").map { $0.lowercased() }
        // Known config files that may hold credentials but are backed up in
        // redacted form instead of being excluded (see Redaction).
        if components.last == ".npmrc" { return false }
        if Array(components.suffix(2)) == [".docker", "config.json"] {
            return false
        }
        // GitHub CLI hosts.yml holds the OAuth token: always excluded.
        if components.last == "hosts.yml" && components.contains("gh") {
            return true
        }
        if components.contains(where: { sensitiveDirectoryNames.contains($0) }) {
            return true
        }
        guard let name = components.last else { return false }
        if sensitiveExactNames.contains(name) { return true }
        if name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519")
            || name.hasPrefix("id_ecdsa") || name.hasPrefix("id_dsa") {
            return true
        }
        let ext = (name as NSString).pathExtension
        if sensitiveExtensions.contains(ext) { return true }
        if sensitiveNameFragments.contains(where: { name.contains($0) }) { return true }
        return false
    }

    // MARK: Generic exclusions (caches, logs, editor backups, VCS internals)

    private static let excludedDirectoryNames: Set<String> = [
        ".git", "cache", "caches", "cacheddata", "code cache", "gpucache",
        "logs", "log", "crashpad", "automatic_backups",
        "workspacestorage", "globalstorage", "service worker",
    ]

    static func isExcluded(name: String, isDirectory: Bool) -> Bool {
        let lower = name.lowercased()
        if lower == ".ds_store" { return true }
        if isDirectory && excludedDirectoryNames.contains(lower) { return true }
        if lower.contains(".bak") { return true }
        if lower.hasSuffix("~") || lower.hasSuffix(".swp") || lower.hasSuffix(".tmp") {
            return true
        }
        return false
    }

    // MARK: Relative path validation (zip-slip / manifest traversal protection)

    /// Validates that `path` is a safe relative path and returns it normalized.
    /// Throws for absolute paths, `..` / `.` components, or empty paths.
    static func validatedRelativePath(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConfigMateError.message("Empty path in backup manifest.")
        }
        guard !trimmed.hasPrefix("/") && !trimmed.hasPrefix("~") else {
            throw ConfigMateError.message("Absolute path is not allowed in backup manifest: \(path)")
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for component in components {
            if component == ".." || component == "." {
                throw ConfigMateError.message("Path traversal is not allowed in backup manifest: \(path)")
            }
        }
        guard !components.isEmpty else {
            throw ConfigMateError.message("Empty path in backup manifest.")
        }
        return components.joined(separator: "/")
    }

    /// Resolves a validated relative path under `base` and double-checks containment.
    static func destinationURL(base: URL, relativePath: String) throws -> URL {
        let safe = try validatedRelativePath(relativePath)
        let basePath = base.standardizedFileURL.path
        let destination = base.appendingPathComponent(safe).standardizedFileURL
        guard destination.path == basePath || destination.path.hasPrefix(basePath + "/") else {
            throw ConfigMateError.message("Path escapes its destination directory: \(relativePath)")
        }
        return destination
    }

    /// Validates one entry name from a zip archive listing.
    static func validateZipEntry(_ entry: String) throws {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        // Directory entries end with "/"; validate the path without the trailing slash.
        let path = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if path.isEmpty { return }
        _ = try validatedRelativePath(path)
    }

    /// Path of `url` relative to `home`, or nil when it is outside the home directory.
    static func relativePath(of url: URL, to home: URL) -> String? {
        let homePath = home.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == homePath { return "" }
        guard path.hasPrefix(homePath + "/") else { return nil }
        return String(path.dropFirst(homePath.count + 1))
    }
}
