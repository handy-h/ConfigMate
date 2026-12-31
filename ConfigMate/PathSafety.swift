import Foundation

/// Rules that keep secrets out of backups and keep restore paths inside the home directory.
enum PathSafety {

    // MARK: Sensitive files (never scanned, never backed up)

    private static let sensitiveDirectoryNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker",
        "keychains", "cookies", "mail", "launchagents",
    ]

    private static let sensitiveExtensions: Set<String> = [
        "pem", "key", "p8", "ppk", "p12", "pfx", "keystore", "jks",
        "kdbx", "ovpn", "keytab",
    ]

    private static let sensitiveNameFragments: [String] = [
        "token", "secret", "password", "passwd", "credential",
        "private_key", "privatekey", "access_key", "api_key", "apikey",
    ]

    private static let sensitiveExactNames: Set<String> = [
        ".netrc", "service.json", "credentials", "credentials.toml",
        "auth.json", "auth.toml", "key", ".env",
    ]

    static func isSensitive(path: String) -> Bool {
        let components = path.split(separator: "/").map { $0.lowercased() }
        guard let name = components.last else { return false }

        // These exact files/subtrees are backed up with redaction. A sensitive
        // ancestor must be checked *before* granting either exception. For the
        // Docker exception, .docker itself is excluded from that ancestor pass,
        // but an outer .ssh/.aws/etc. still wins.
        let isNpmrc = name == ".npmrc"
        let dockerIndex = components.lastIndex(of: ".docker")
        let isDockerConfig = dockerIndex == components.count - 2 && name == "config.json"
        let isDockerContext: Bool = {
            guard let index = dockerIndex, index + 2 < components.count,
                  components[index + 1] == "contexts", components[index + 2] == "meta" else {
                return false
            }
            return true
        }()
        let redactableDockerPath = isDockerConfig || isDockerContext

        if isNpmrc || redactableDockerPath {
            for (index, component) in components.dropLast().enumerated() {
                // The sole exception is the expected .docker component itself.
                // Sensitive directories both outside and inside contexts/meta
                // still win over the redactable-file exception.
                if redactableDockerPath && index == dockerIndex { continue }
                if sensitiveDirectoryNames.contains(component) { return true }
            }
        }

        // GitHub CLI hosts.yml holds the OAuth token: always excluded.
        if name == "hosts.yml" && components.contains("gh") { return true }
        if sensitiveExactNames.contains(name) { return true }
        if name.hasPrefix(".env") && name != ".env.example" { return true }
        if name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519")
            || name.hasPrefix("id_ecdsa") || name.hasPrefix("id_dsa") {
            return true
        }
        let ext = (name as NSString).pathExtension
        if sensitiveExtensions.contains(ext) { return true }
        if sensitiveNameFragments.contains(where: { name.contains($0) }) { return true }

        // Atuin's live data directory contains full command history. Its
        // .config directory remains eligible for selective, redacted backup.
        if containsSequence([".local", "share", "atuin"], in: components) {
            return true
        }

        if isNpmrc || redactableDockerPath { return false }
        if components.contains(where: { sensitiveDirectoryNames.contains($0) }) {
            return true
        }
        return false
    }

    private static func containsSequence(
        _ sequence: [String], in components: [String]
    ) -> Bool {
        guard !sequence.isEmpty, components.count >= sequence.count else { return false }
        for start in 0...(components.count - sequence.count) {
            if Array(components[start..<(start + sequence.count)]) == sequence { return true }
        }
        return false
    }

    // MARK: Generic exclusions (caches, logs, histories, editor state)

    private static let excludedDirectoryNames: Set<String> = [
        ".git", "cache", "caches", "cacheddata", "code cache", "gpucache",
        "logs", "log", "crashpad", "automatic_backups",
        "workspacestorage", "globalstorage", "service worker",
        "watch_later", "undodir", "undo", "swap", "swaps", "plugged", "pack",
        "node_modules",
    ]

    private static let excludedFileNames: Set<String> = [
        ".ds_store", "history", "history.txt", "history.db", "history.sqlite",
        "history.sqlite3", "cookies", "cookies.txt", "cookies.sqlite",
        "cookies.sqlite3", ".viminfo", ".zsh_history", ".bash_history",
        ".python_history", ".lesshst", "places.sqlite", "places.sqlite3",
    ]

    static func isExcluded(name: String, isDirectory: Bool) -> Bool {
        let lower = name.lowercased()
        if isDirectory && excludedDirectoryNames.contains(lower) { return true }
        if !isDirectory && excludedFileNames.contains(lower) { return true }
        if lower.contains(".bak") { return true }
        if lower.hasSuffix("~") || lower.hasSuffix(".swp") || lower.hasSuffix(".tmp") {
            return true
        }
        if !isDirectory && (lower.hasSuffix(".sqlite") || lower.hasSuffix(".sqlite3")) {
            return true
        }
        return false
    }

    // MARK: Relative path validation (zip-slip / manifest traversal protection)

    /// Validates a relative path without changing it. In particular, leading
    /// and trailing whitespace are real filename characters and are preserved.
    static func validatedRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty else {
            throw ConfigMateError.message("Empty path in backup manifest.")
        }
        guard !path.utf8.contains(0) else {
            throw ConfigMateError.message("NUL is not allowed in backup paths.")
        }
        guard !path.hasPrefix("/") && !path.hasPrefix("~") else {
            throw ConfigMateError.message("Absolute path is not allowed in backup manifest: \(path)")
        }
        let components = path.split(
            separator: "/", omittingEmptySubsequences: false).map(String.init)
        for component in components {
            if component.isEmpty {
                throw ConfigMateError.message("Empty path component is not allowed: \(path)")
            }
            if component == ".." || component == "." {
                throw ConfigMateError.message("Path traversal is not allowed in backup manifest: \(path)")
            }
        }
        return path
    }

    /// Resolves a validated relative path under `base`, checks lexical
    /// containment, and also checks the real parent path so an existing
    /// intermediate symlink cannot redirect a write outside `base`.
    static func destinationURL(base: URL, relativePath: String) throws -> URL {
        let safe = try validatedRelativePath(relativePath)
        let standardizedBase = base.standardizedFileURL
        let destination = standardizedBase.appendingPathComponent(safe).standardizedFileURL
        guard isContained(destination, in: standardizedBase) else {
            throw ConfigMateError.message("Path escapes its destination directory: \(relativePath)")
        }

        let realBase = resolvingExistingAncestor(of: standardizedBase)
        let realParent = resolvingExistingAncestor(of: destination.deletingLastPathComponent())
        guard isContained(realParent, in: realBase) else {
            throw ConfigMateError.message("Destination parent symlink escapes its root: \(relativePath)")
        }
        if pathEntryExists(destination) {
            let realDestination = resolvingExistingAncestor(of: destination)
            guard isContained(realDestination, in: realBase) else {
                throw ConfigMateError.message("Destination symlink escapes its root: \(relativePath)")
            }
        }
        return destination
    }

    /// Validates one entry name from a zip archive listing without trimming or
    /// otherwise changing the entry name.
    static func validateZipEntry(_ entry: String) throws {
        if entry.hasSuffix("/") && !entry.hasPrefix("/") {
            let path = String(entry.dropLast())
            _ = try validatedRelativePath(path)
        } else {
            _ = try validatedRelativePath(entry)
        }
    }

    /// Path of `url` relative to `home`, or nil when it is outside the home directory.
    static func relativePath(of url: URL, to home: URL) -> String? {
        let standardizedHome = home.standardizedFileURL
        let standardizedURL = url.standardizedFileURL
        guard isContained(standardizedURL, in: standardizedHome) else { return nil }
        if standardizedURL.path == standardizedHome.path { return "" }
        if standardizedHome.path == "/" {
            return String(standardizedURL.path.dropFirst())
        }
        return String(standardizedURL.path.dropFirst(standardizedHome.path.count + 1))
    }

    /// Component-safe containment check (unlike raw string prefix matching).
    static func isContained(_ url: URL, in base: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let basePath = base.standardizedFileURL.path
        if path == basePath { return true }
        let prefix = basePath == "/" ? "/" : basePath + "/"
        return path.hasPrefix(prefix)
    }

    /// Resolves both sides before applying the component-safe boundary check.
    static func isReallyContained(_ url: URL, in base: URL) -> Bool {
        let realURL = resolvingExistingAncestor(of: url)
        let realBase = resolvingExistingAncestor(of: base)
        return isContained(realURL, in: realBase)
    }

    /// `resolvingSymlinksInPath()` alone is insufficient for a non-existent
    /// child below a symlink. Resolve the nearest existing ancestor (including
    /// a broken symlink itself), then append the not-yet-created components.
    private static func resolvingExistingAncestor(of url: URL) -> URL {
        var existing = url.standardizedFileURL
        var missingComponents: [String] = []
        while !pathEntryExists(existing) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            missingComponents.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
        var resolved = existing.resolvingSymlinksInPath().standardizedFileURL
        for component in missingComponents {
            resolved = resolved.appendingPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    private static func pathEntryExists(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey])) != nil
    }
}
