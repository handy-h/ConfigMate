import Foundation

/// Credential redaction for text configs that are worth backing up but may
/// contain secrets (.npmrc, Docker config.json, Maven settings.xml, …).
///
/// Instead of excluding those files entirely or archiving tokens in plain
/// text, secret values are replaced with a placeholder at scan time. The
/// change-detection hash, the zip content and the restored file therefore
/// all use the redacted form, and the manifest records which files were
/// redacted so restore can warn the user to sign in again / refill secrets.
enum Redaction {
    static let placeholder = "__CONFIGMATE_REDACTED__"

    /// Files larger than this are never inspected for redaction.
    static let maxInspectBytes = 4 * 1024 * 1024

    struct Result {
        var data: Data
        var wasRedacted: Bool
    }

    /// Returns the redacted form of `data` when it is UTF-8 text containing
    /// credential-looking values; otherwise returns it unchanged.
    static func redact(data: Data, fileName: String, relativePath: String) -> Result {
        guard data.count <= maxInspectBytes,
              !data.contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return Result(data: data, wasRedacted: false)
        }
        // JSON configs (Docker, Composer): walk the structure so nested
        // credential fields (auths.*.auth, github-oauth.*, http-basic.*)
        // are caught regardless of key naming.
        if fileName.lowercased().hasSuffix(".json"),
           let jsonResult = redactJSON(data: data) {
            return jsonResult
        }
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let redacted = redactLine(line, relativePath: relativePath)
            if redacted != line { changed = true }
            return redacted
        }
        guard changed else { return Result(data: data, wasRedacted: false) }
        return Result(data: Data(lines.joined(separator: "\n").utf8),
                      wasRedacted: true)
    }

    // MARK: Line-based patterns (INI / YAML / TOML / properties / XML / shell)

    private static let sensitiveKeyFragments = [
        "authtoken", "_auth", "password", "passwd", "token", "secret",
        "api_key", "apikey", "api-key", "authorization", "identitytoken",
        "credential", "private_key", "privatekey", "access_key",
    ]

    /// Keys that mention a secret-ish word but hold no secret themselves.
    private static let benignKeySuffixes = [
        "_url", "_uri", "_endpoint", "_host", "_user", "_username",
        "_name", "_file", "_path", "_dir", "_provider", "_store",
    ]

    private static func isSensitiveKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        if benignKeySuffixes.contains(where: { lower.hasSuffix($0) }) {
            return false
        }
        if lower == "auth" || lower == "oauth" { return true }
        return sensitiveKeyFragments.contains { lower.contains($0) }
    }

    private static func redactLine(_ line: String, relativePath: String) -> String {
        var result = line

        // URL-embedded credentials: scheme://user:pass@host
        result = replace(
            in: result,
            pattern: #"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s"']+:[^/@\s"']+@"#,
            template: "$1\(placeholder)@")

        // Authorization headers: Authorization: Bearer/Basic xxx
        result = replace(
            in: result,
            pattern: #"(?i)(authorization\s*[:=]\s*(?:bearer|basic|token)\s+)\S+"#,
            template: "$1\(placeholder)")

        // XML elements: <password>…</password> etc.
        result = replace(
            in: result,
            pattern: #"(?i)(<(?:password|passwd|token|secret|api[_-]?key|auth)>)[^<]*(</(?:password|passwd|token|secret|api[_-]?key|auth)>)"#,
            template: "$1\(placeholder)$2")

        // Bundler config values are often bare "user:password" pairs whose
        // key (BUNDLE_<HOST>) does not mention a secret.
        if relativePath.hasSuffix(".bundle/config") {
            result = replace(
                in: result,
                pattern: #"^(\s*BUNDLE_[A-Z0-9_]+\s*:\s*")[^"]*:[^"]*(".*)$"#,
                template: "$1\(placeholder)$2")
            result = replace(
                in: result,
                pattern: #"^(\s*BUNDLE_[A-Z0-9_]+\s*:\s*)[^\s"']+:[^\s"']+(\s*)$"#,
                template: "$1\(placeholder)$2")
        }

        // Inline quoted assignments, e.g. bunfig registry = { token = "…" }
        result = replace(
            in: result,
            pattern: #"(?i)([A-Za-z0-9_-]*(?:authtoken|password|passwd|token|secret|api[_-]?key)[A-Za-z0-9_-]*\s*[:=]\s*")[^"]*(")"#,
            template: "$1\(placeholder)$2")
        result = replace(
            in: result,
            pattern: #"(?i)([A-Za-z0-9_-]*(?:authtoken|password|passwd|token|secret|api[_-]?key)[A-Za-z0-9_-]*\s*[:=]\s*')[^']*(')"#,
            template: "$1\(placeholder)$2")

        // key = value / key: value / key="value" / "key": "value"
        // The key may be a full npmrc-style key (//registry…/:_authToken).
        let pattern = #"^(\s*"?)([A-Za-z0-9_./:@-]+)("\s*[:=]\s*|\s*[:=]\s*)("?)([^"\s#;]+)("?.*)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(
               in: result, range: NSRange(result.startIndex..., in: result)),
           match.numberOfRanges == 7 {
            let ns = result as NSString
            let key = ns.substring(with: match.range(at: 2))
            let value = ns.substring(with: match.range(at: 5))
            if isSensitiveKey(key), isSecretValue(value) {
                let prefix = ns.substring(with: NSRange(
                    location: 0, length: match.range(at: 5).location))
                let suffix = ns.substring(with: NSRange(
                    location: match.range(at: 5).location + match.range(at: 5).length,
                    length: ns.length - match.range(at: 5).location
                        - match.range(at: 5).length))
                result = prefix + placeholder + suffix
            }
        }
        return result
    }

    /// Values that are references rather than literal secrets stay untouched.
    private static func isSecretValue(_ value: String) -> Bool {
        if value.isEmpty || value == placeholder { return false }
        if value.hasPrefix("$") || value.hasPrefix("{{") || value.hasPrefix("%") {
            return false
        }
        return true
    }

    private static func replace(in text: String, pattern: String,
                                template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: template)
    }

    // MARK: JSON structure walk (Docker / Composer config.json)

    /// Parent keys whose string values are credentials whatever their own
    /// key is called (e.g. github-oauth: { "github.com": "…" }).
    private static let sensitiveParentKeys: Set<String> = [
        "auths", "github-oauth", "gitlab-oauth", "http-basic",
        "bearer", "oauth", "credentials",
    ]

    private static func redactJSON(data: Data) -> Result? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              var dict = object as? [String: Any] else {
            return nil
        }
        var changed = false
        func walk(_ value: Any, parentKey: String?) -> Any {
            if var dict = value as? [String: Any] {
                for (key, child) in dict {
                    if let string = child as? String,
                       isSecretValue(string),
                       isSensitiveKey(key)
                        || sensitiveParentKeys.contains(parentKey?.lowercased() ?? "") {
                        dict[key] = placeholder
                        changed = true
                    } else {
                        dict[key] = walk(child, parentKey: key)
                    }
                }
                return dict
            }
            if let array = value as? [Any] {
                return array.map { walk($0, parentKey: parentKey) }
            }
            return value
        }
        dict = walk(dict, parentKey: nil) as? [String: Any] ?? dict
        guard changed,
              let out = try? JSONSerialization.data(
                  withJSONObject: dict,
                  options: [.prettyPrinted, .sortedKeys]) else {
            return Result(data: data, wasRedacted: false)
        }
        return Result(data: out + Data("\n".utf8), wasRedacted: true)
    }
}
