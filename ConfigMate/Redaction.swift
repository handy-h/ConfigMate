import Foundation

/// Credential redaction for text configs that are worth backing up but may
/// contain secrets (.npmrc, Docker config.json, Maven settings.xml, …).
///
/// Replacements are made in the original text rather than by re-encoding a
/// parsed document. Besides preserving formatting, this keeps duplicate JSON
/// keys and comments intact. A file that cannot safely be inspected is reported
/// through `Result.failureReason`; Scanner treats that result as fail-closed.
enum Redaction {
    static let placeholder = "__CONFIGMATE_REDACTED__"

    /// Files larger than this are never fully inspected for redaction.
    static let maxInspectBytes = 4 * 1024 * 1024

    struct Result {
        var data: Data
        var wasRedacted: Bool
        /// Non-nil means the original data must not be archived. The data is
        /// deliberately empty so accidentally ignoring this field cannot leak
        /// the original credential-bearing input.
        var failureReason: String? = nil
    }

    /// True for formats and well-known files where skipping text inspection
    /// could copy a literal credential into a backup.
    static func requiresTextInspection(fileName: String, relativePath: String) -> Bool {
        let name = fileName.lowercased()
        let path = relativePath.lowercased()
        let exactNames: Set<String> = [
            ".npmrc", ".yarnrc", ".yarnrc.yml", ".condarc", ".gemrc", ".netrc",
            ".bunfig.toml", "bunfig.toml", "fish_variables", "direnvrc",
            ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout",
            ".bashrc", ".bash_profile", ".profile", "config.fish",
            "pip.conf", "settings.xml", "gradle.properties", "config.nu", "env.nu",
        ]
        if exactNames.contains(name) { return true }
        if path.hasSuffix(".bundle/config") || path.hasSuffix(".docker/config.json") {
            return true
        }
        let ext = (name as NSString).pathExtension
        let textExtensions: Set<String> = [
            "json", "jsonc", "xml", "yaml", "yml", "toml", "properties",
            "conf", "config", "cfg", "ini", "fish", "sh", "zsh", "bash", "nu",
        ]
        if textExtensions.contains(ext) { return true }
        return path.contains("/fish/") || path.contains("/nushell/")
            || path.contains("/direnv/") || path.hasPrefix(".config/zsh/")
    }

    /// Detects PEM private keys independently of their file name or extension.
    /// The ASCII marker remains detectable even when the rest is not valid UTF-8.
    static func containsPrivateKey(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        return firstMatch(in: text, pattern: Pattern.privateKey) != nil
    }

    /// Returns the redacted form of `data` when it is UTF-8 text containing
    /// credential-looking values. Known credential formats fail closed when
    /// they are too large or cannot be decoded as UTF-8.
    static func redact(data: Data, fileName: String, relativePath: String) -> Result {
        if containsPrivateKey(data) {
            return failure("Private key PEM content is never backed up.")
        }

        let mustInspect = requiresTextInspection(
            fileName: fileName, relativePath: relativePath)
        guard data.count <= maxInspectBytes else {
            if mustInspect {
                return failure("Credential-capable text file exceeds the inspection limit.")
            }
            return Result(data: data, wasRedacted: false)
        }
        guard !data.contains(0), let decoded = String(data: data, encoding: .utf8) else {
            if mustInspect {
                return failure("Credential-capable text file is not valid UTF-8.")
            }
            return Result(data: data, wasRedacted: false)
        }

        // A BOM is not part of the first key. Preserve it in the output while
        // removing it during matching (notably for the first .npmrc line).
        let hasBOM = decoded.hasPrefix("\u{FEFF}")
        let input = hasBOM ? String(decoded.dropFirst()) : decoded
        var text = input
        let isJSON = fileName.lowercased().hasSuffix(".json")

        if isJSON, let json = JSONTextRedactor.redact(text) {
            text = json
        }

        // These rules deliberately run after JSON processing too. Structured
        // JSON handling must never bypass proxy URLs, Authorization values,
        // query parameters, conda tokens, or other generic credential forms.
        text = redactGenericSecrets(in: text)

        text = redactLines(
            text, relativePath: relativePath,
            allowDynamicReferences: !isJSON)

        guard text != input else { return Result(data: data, wasRedacted: false) }
        let output = hasBOM ? "\u{FEFF}" + text : text
        return Result(data: Data(output.utf8), wasRedacted: true)
    }

    private static func failure(_ reason: String) -> Result {
        Result(data: Data(), wasRedacted: false, failureReason: reason)
    }

    /// Generic rules are also applied to decoded JSON string values. This
    /// covers valid JSON that escapes slashes (for example `https:\/\/`),
    /// which a regex over the raw JSON bytes cannot reliably recognize.
    private static func redactGenericSecrets(in text: String) -> String {
        var result = text
        result = replace(
            in: result, pattern: Pattern.urlCredentials,
            template: "$1\(placeholder)@")
        result = replace(
            in: result, pattern: Pattern.authorization,
            template: "$1\(placeholder)")
        result = replace(
            in: result, pattern: Pattern.urlQuerySecret,
            template: "$1\(placeholder)")
        result = replace(
            in: result, pattern: Pattern.condaToken,
            template: "$1\(placeholder)")
        result = replace(
            in: result, pattern: Pattern.xmlSecret,
            template: "$1\(placeholder)$3")
        return result
    }

    // MARK: Line-based patterns (INI / YAML / TOML / properties / XML / shell)

    private static let sensitiveKeyFragments = [
        "authtoken", "authident", "_auth", "password", "passwd", "passphrase",
        "token", "secret", "api_key", "apikey", "api-key", "authorization",
        "identitytoken", "credential", "private_key", "privatekey", "private-key",
        "access_key", "accesskey", "access-key", "bearer", "cookie", "session",
        "signingkey", "signing_key", "signing-key",
    ]

    /// Keys that mention a secret-ish word but hold no secret themselves.
    private static let benignKeySuffixes = [
        "_url", "_uri", "_endpoint", "_host", "_user", "_username",
        "_name", "_file", "_path", "_dir", "_provider", "_store",
    ]

    private static func isSensitiveKey(_ rawKey: String) -> Bool {
        var key = rawKey
        if key.count >= 2,
           (key.hasPrefix("\"") && key.hasSuffix("\""))
            || (key.hasPrefix("'") && key.hasSuffix("'")) {
            key = String(key.dropFirst().dropLast())
        }
        if key.lowercased().hasPrefix("$env.") {
            key = String(key.dropFirst(5))
        }
        let lower = key.lowercased()
        if benignKeySuffixes.contains(where: { lower.hasSuffix($0) }) {
            return false
        }
        if ["auth", "oauth", "key", "bearer", "cookie", "session"].contains(lower) {
            return true
        }
        return sensitiveKeyFragments.contains { lower.contains($0) }
    }

    private static func redactLines(
        _ text: String, relativePath: String, allowDynamicReferences: Bool
    ) -> String {
        var blockParentIndent: Int?
        let lines = text.components(separatedBy: "\n")
        return lines.map { rawLine in
            let hasCR = rawLine.hasSuffix("\r")
            let line = hasCR ? String(rawLine.dropLast()) : rawLine

            if let parentIndent = blockParentIndent {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    return rawLine
                }
                let indentation = line.prefix { $0 == " " || $0 == "\t" }
                if indentation.count > parentIndent {
                    let content = String(line.dropFirst(indentation.count))
                    var redactedContent = content
                    if content != placeholder,
                       !(allowDynamicReferences && isDynamicReference(content)) {
                        redactedContent = placeholder
                    }
                    return String(indentation) + redactedContent + (hasCR ? "\r" : "")
                }
                blockParentIndent = nil
            }

            var result = line
            if relativePath.hasSuffix(".bundle/config") {
                result = replace(
                    in: result, pattern: Pattern.bundlerQuoted,
                    template: "$1\(placeholder)$2")
                result = replace(
                    in: result, pattern: Pattern.bundlerBare,
                    template: "$1\(placeholder)$2")
            }

            result = redactQuotedAssignments(
                result, pattern: Pattern.doubleQuotedAssignment,
                allowDynamicReferences: allowDynamicReferences)
            result = redactQuotedAssignments(
                result, pattern: Pattern.singleQuotedAssignment,
                allowDynamicReferences: allowDynamicReferences)

            if let match = firstMatch(in: result, pattern: Pattern.lineAssignment),
               match.numberOfRanges == 5 {
                let source = result as NSString
                let key = source.substring(with: match.range(at: 2))
                if isSensitiveKey(key) {
                    let rawValue = source.substring(with: match.range(at: 4))
                    if isYAMLBlockMarker(rawValue) {
                        blockParentIndent = result.prefix { $0 == " " || $0 == "\t" }.count
                    } else if let redactedValue = redactAssignedValue(
                        rawValue, allowDynamicReferences: allowDynamicReferences) {
                        let whole = source.substring(with: match.range) as NSString
                        let localRange = NSRange(
                            location: match.range(at: 4).location - match.range.location,
                            length: match.range(at: 4).length)
                        result = whole.replacingCharacters(
                            in: localRange, with: redactedValue)
                    }
                }
            }
            return result + (hasCR ? "\r" : "")
        }.joined(separator: "\n")
    }

    private static func redactQuotedAssignments(
        _ text: String, pattern: String, allowDynamicReferences: Bool
    ) -> String {
        transformMatches(in: text, pattern: pattern) { match, source in
            guard match.numberOfRanges == 4 else {
                return source.substring(with: match.range)
            }
            let key = source.substring(with: match.range(at: 1))
            let value = source.substring(with: match.range(at: 3))
            guard isSensitiveKey(key),
                  value != placeholder,
                  !(allowDynamicReferences && isDynamicReference(value)) else {
                return source.substring(with: match.range)
            }
            let whole = source.substring(with: match.range) as NSString
            let localRange = NSRange(
                location: match.range(at: 3).location - match.range.location,
                length: match.range(at: 3).length)
            return whole.replacingCharacters(in: localRange, with: placeholder)
        }
    }

    /// Replaces only the value, preserving quotes, whitespace and comments.
    private static func redactAssignedValue(
        _ raw: String, allowDynamicReferences: Bool
    ) -> String? {
        guard !raw.isEmpty else { return nil }
        if raw.first == "\"" || raw.first == "'" {
            let quote = raw.first!
            var index = raw.index(after: raw.startIndex)
            var escaped = false
            while index < raw.endIndex {
                let character = raw[index]
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == quote {
                    let content = String(raw[raw.index(after: raw.startIndex)..<index])
                    if content.isEmpty || content == placeholder
                        || (allowDynamicReferences && isDynamicReference(content)) {
                        return nil
                    }
                    var result = raw
                    result.replaceSubrange(
                        raw.index(after: raw.startIndex)..<index, with: placeholder)
                    return result
                }
                index = raw.index(after: index)
            }
            // An unterminated quoted credential is still a literal secret.
            return String(quote) + placeholder
        }

        var valueEnd = raw.endIndex
        var index = raw.startIndex
        while index < raw.endIndex {
            if raw[index] == "#" {
                let atStart = index == raw.startIndex
                let previousIsWhitespace = !atStart
                    && raw[raw.index(before: index)].isWhitespace
                if atStart || previousIsWhitespace {
                    valueEnd = index
                    break
                }
            }
            index = raw.index(after: index)
        }
        let value = raw[..<valueEnd]
        guard let last = value.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let secretEnd = value.index(after: last)
        let secret = String(value[..<secretEnd])
        if secret == placeholder
            || (allowDynamicReferences && isDynamicReference(secret)) {
            return nil
        }
        return placeholder + String(raw[secretEnd...])
    }

    private static func isYAMLBlockMarker(_ value: String) -> Bool {
        firstMatch(in: value, pattern: Pattern.yamlBlockMarker) != nil
    }

    /// Only complete syntactic references are preserved. In particular, a
    /// JSON string has no shell expansion semantics and is always treated as a
    /// literal by the caller.
    private static func isDynamicReference(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return firstMatch(in: trimmed, pattern: Pattern.shellReference) != nil
            || firstMatch(in: trimmed, pattern: Pattern.percentReference) != nil
            || firstMatch(in: trimmed, pattern: Pattern.braceReference) != nil
    }

    // MARK: Cached regular expressions

    private enum Pattern {
        static let privateKey = #"(?i)-----BEGIN(?: [A-Z0-9]+)* PRIVATE KEY-----"#
        static let urlCredentials = #"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s\"'<>]+:[^/@\s\"'<>]+@"#
        static let authorization = #"(?i)(authorization\s*[:=]\s*(?:bearer|basic|token)\s+)[^\s\"'<>]+"#
        static let urlQuerySecret = #"(?i)([?&](?:[A-Za-z0-9_.-]*(?:token|secret|password|passwd|passphrase|api[_-]?key|auth|credential|session|signature|signing[_-]?key)[A-Za-z0-9_.-]*)=)[^&#\s\"'<>]*"#
        static let condaToken = #"(?i)(https?://conda\.anaconda\.org/t/)[^/\s\"'<>?#]+"#
        static let xmlSecret = #"(?is)(<(?:password|passwd|passphrase|token|secret|api[_-]?key|auth|bearer|cookie|session|signing[_-]?key)(?:\s[^>]*)?>)(.*?)(</(?:password|passwd|passphrase|token|secret|api[_-]?key|auth|bearer|cookie|session|signing[_-]?key)\s*>)"#
        static let bundlerQuoted = #"^(\s*BUNDLE_[A-Z0-9_]+\s*:\s*\")[^\"]*:[^\"]*(\".*)$"#
        static let bundlerBare = #"^(\s*BUNDLE_[A-Z0-9_]+\s*:\s*)[^\s\"']+:[^\s\"']+(\s*)$"#
        static let doubleQuotedAssignment = #"(?i)([A-Za-z0-9_./:@$-]+|\"[^\"\r\n]+\")(\s*[:=]\s*)\"((?:\\.|[^\"\\])*)\""#
        static let singleQuotedAssignment = #"(?i)([A-Za-z0-9_./:@$-]+|'[^'\r\n]+')(\s*[:=]\s*)'((?:\\.|[^'\\])*)'"#
        static let lineAssignment = #"^(\s*(?:(?:export|local|readonly|typeset|declare)(?:\s+-[A-Za-z]+)*\s+|set\s+(?:-[A-Za-z]+\s+)*|SETUVAR(?:\s+--[A-Za-z-]+)*\s+|-\s+|\$env\.))?(\"[^\"]+\"|'[^']+'|[A-Za-z0-9_./:@-]+)(\s*[:=]\s*|\s+)(.*)$"#
        static let yamlBlockMarker = #"^[|>][0-9+-]*(?:\s+#.*)?\s*$"#
        static let shellReference = #"^\$(?:[A-Za-z_][A-Za-z0-9_]*|env\.[A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*\}|\([^\r\n]*\))$"#
        static let percentReference = #"^%[A-Za-z_][A-Za-z0-9_]*%$"#
        static let braceReference = #"^\{\{[^{}\r\n]+\}\}$"#

        static let all = [
            privateKey, urlCredentials, authorization, urlQuerySecret, condaToken,
            xmlSecret, bundlerQuoted, bundlerBare, doubleQuotedAssignment,
            singleQuotedAssignment, lineAssignment, yamlBlockMarker,
            shellReference, percentReference, braceReference,
        ]
    }

    /// NSRegularExpression is immutable after compilation and safe to reuse.
    /// Every pattern used by the hot line loop is compiled exactly once.
    private static let regexCache: [String: NSRegularExpression] = {
        var cache: [String: NSRegularExpression] = [:]
        for pattern in Pattern.all {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                cache[pattern] = regex
            }
        }
        return cache
    }()

    private static func firstMatch(
        in text: String, pattern: String
    ) -> NSTextCheckingResult? {
        regexCache[pattern]?.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func replace(in text: String, pattern: String, template: String) -> String {
        guard let regex = regexCache[pattern] else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: template)
    }

    private static func transformMatches(
        in text: String, pattern: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = regexCache[pattern] else { return text }
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        let output = NSMutableString(string: text)
        for match in matches.reversed() {
            output.replaceCharacters(
                in: match.range, with: transform(match, source))
        }
        return output as String
    }

    // MARK: Text-preserving JSON walk

    /// Parent keys whose string descendants are credentials regardless of
    /// their own key (for example github-oauth: { "github.com": "…" }).
    private static let sensitiveParentKeys: Set<String> = [
        "auths", "github-oauth", "gitlab-oauth", "http-basic",
        "bearer", "oauth", "credentials",
    ]

    /// A small JSON parser used only to locate string/scalar value ranges.
    /// It never materializes a dictionary, so duplicate keys cannot collapse.
    private enum JSONTextRedactor {
        static func redact(_ text: String) -> String? {
            var parser = Parser(text)
            guard parser.parseDocument() else { return nil }
            return parser.applyingReplacements()
        }

        private struct Replacement {
            var range: Range<Int>
            var bytes: [UInt8]
        }

        private struct Parser {
            let bytes: [UInt8]
            var index = 0
            var replacements: [Replacement] = []

            init(_ text: String) { bytes = Array(text.utf8) }

            mutating func parseDocument() -> Bool {
                skipWhitespace()
                guard parseValue(parentKey: nil, inheritedSensitivity: false) else {
                    return false
                }
                skipWhitespace()
                return index == bytes.count
            }

            private mutating func skipWhitespace() {
                while index < bytes.count,
                      [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                    index += 1
                }
            }

            private mutating func parseValue(
                parentKey: String?, inheritedSensitivity: Bool
            ) -> Bool {
                skipWhitespace()
                guard index < bytes.count else { return false }
                let start = index
                let lowerKey = parentKey?.lowercased()
                let valueSensitivity = inheritedSensitivity
                    || (lowerKey.map { Redaction.isSensitiveKey($0)
                        || Redaction.sensitiveParentKeys.contains($0) } ?? false)

                switch bytes[index] {
                case 0x22: // string
                    guard let string = scanString() else { return false }
                    if valueSensitivity {
                        let raw = String(decoding: bytes[string.contentRange], as: UTF8.self)
                        if !raw.isEmpty && raw != Redaction.placeholder {
                            replacements.append(Replacement(
                                range: string.contentRange,
                                bytes: Array(Redaction.placeholder.utf8)))
                        }
                    } else {
                        let redacted = Redaction.redactGenericSecrets(in: string.decoded)
                        if redacted != string.decoded,
                           let encoded = try? JSONSerialization.data(
                               withJSONObject: redacted, options: [.fragmentsAllowed]) {
                            replacements.append(Replacement(
                                range: string.fullRange, bytes: Array(encoded)))
                        }
                    }
                    return true
                case 0x7B: // {
                    return parseObject(inheritedSensitivity: valueSensitivity)
                case 0x5B: // [
                    return parseArray(parentKey: parentKey,
                                      inheritedSensitivity: valueSensitivity)
                default:
                    guard scanPrimitive() else { return false }
                    let end = index
                    let raw = String(decoding: bytes[start..<end], as: UTF8.self)
                    if valueSensitivity && raw != "null" {
                        replacements.append(Replacement(
                            range: start..<end,
                            bytes: Array("\"\(Redaction.placeholder)\"".utf8)))
                    }
                    return true
                }
            }

            private mutating func parseObject(inheritedSensitivity: Bool) -> Bool {
                index += 1
                skipWhitespace()
                if consume(0x7D) { return true }
                while index < bytes.count {
                    skipWhitespace()
                    guard index < bytes.count, bytes[index] == 0x22,
                          let key = scanString() else { return false }
                    skipWhitespace()
                    guard consume(0x3A) else { return false }
                    guard parseValue(
                        parentKey: key.decoded,
                        inheritedSensitivity: inheritedSensitivity) else { return false }
                    skipWhitespace()
                    if consume(0x7D) { return true }
                    guard consume(0x2C) else { return false }
                }
                return false
            }

            private mutating func parseArray(
                parentKey: String?, inheritedSensitivity: Bool
            ) -> Bool {
                index += 1
                skipWhitespace()
                if consume(0x5D) { return true }
                while index < bytes.count {
                    guard parseValue(
                        parentKey: parentKey,
                        inheritedSensitivity: inheritedSensitivity) else { return false }
                    skipWhitespace()
                    if consume(0x5D) { return true }
                    guard consume(0x2C) else { return false }
                }
                return false
            }

            private mutating func scanString() -> (
                fullRange: Range<Int>, contentRange: Range<Int>, decoded: String
            )? {
                let stringStart = index
                index += 1
                let contentStart = index
                while index < bytes.count {
                    switch bytes[index] {
                    case 0x22:
                        let contentEnd = index
                        index += 1
                        let token = Data(bytes[stringStart..<index])
                        guard let object = try? JSONSerialization.jsonObject(
                            with: token, options: [.fragmentsAllowed]),
                            let decoded = object as? String else { return nil }
                        return (stringStart..<index, contentStart..<contentEnd, decoded)
                    case 0x5C: // backslash
                        index += 1
                        guard index < bytes.count else { return nil }
                        if bytes[index] == 0x75 { // \uXXXX
                            for offset in 1...4 {
                                guard index + offset < bytes.count,
                                      isHex(bytes[index + offset]) else { return nil }
                            }
                            index += 4
                        }
                        index += 1
                    case let byte where byte < 0x20:
                        return nil
                    default:
                        index += 1
                    }
                }
                return nil
            }

            private mutating func scanPrimitive() -> Bool {
                if consumeLiteral("true") || consumeLiteral("false") || consumeLiteral("null") {
                    return true
                }
                let start = index
                _ = consume(0x2D)
                if consume(0x30) {
                    if index < bytes.count, isDigit(bytes[index]) { return false }
                } else {
                    guard index < bytes.count, bytes[index] >= 0x31, bytes[index] <= 0x39 else {
                        return false
                    }
                    while index < bytes.count, isDigit(bytes[index]) { index += 1 }
                }
                if consume(0x2E) {
                    guard index < bytes.count, isDigit(bytes[index]) else { return false }
                    while index < bytes.count, isDigit(bytes[index]) { index += 1 }
                }
                if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                    index += 1
                    if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                        index += 1
                    }
                    guard index < bytes.count, isDigit(bytes[index]) else { return false }
                    while index < bytes.count, isDigit(bytes[index]) { index += 1 }
                }
                return index > start
            }

            private mutating func consumeLiteral(_ literal: String) -> Bool {
                let literalBytes = Array(literal.utf8)
                guard index + literalBytes.count <= bytes.count,
                      Array(bytes[index..<(index + literalBytes.count)]) == literalBytes else {
                    return false
                }
                index += literalBytes.count
                return true
            }

            private mutating func consume(_ byte: UInt8) -> Bool {
                guard index < bytes.count, bytes[index] == byte else { return false }
                index += 1
                return true
            }

            private func isDigit(_ byte: UInt8) -> Bool {
                byte >= 0x30 && byte <= 0x39
            }

            private func isHex(_ byte: UInt8) -> Bool {
                isDigit(byte) || (byte >= 0x41 && byte <= 0x46)
                    || (byte >= 0x61 && byte <= 0x66)
            }

            func applyingReplacements() -> String? {
                guard !replacements.isEmpty else { return String(decoding: bytes, as: UTF8.self) }
                var output: [UInt8] = []
                var cursor = 0
                for replacement in replacements.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
                    guard replacement.range.lowerBound >= cursor,
                          replacement.range.upperBound <= bytes.count else { return nil }
                    output.append(contentsOf: bytes[cursor..<replacement.range.lowerBound])
                    output.append(contentsOf: replacement.bytes)
                    cursor = replacement.range.upperBound
                }
                output.append(contentsOf: bytes[cursor...])
                return String(decoding: output, as: UTF8.self)
            }
        }
    }
}
