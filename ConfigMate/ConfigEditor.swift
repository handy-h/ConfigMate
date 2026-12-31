import Foundation

// MARK: - Field definitions

/// One curated, GUI-editable setting. Definitions are data, not code
/// branches: adding a tool or a setting means adding definitions.
struct KeybindAction: Sendable {
    let name: String
    let detailZh: String
    let detailEn: String
}

struct ConfigFieldDefinition: Identifiable, Sendable {
    enum Kind: Sendable {
        case toggle(trueValue: String = "true", falseValue: String = "false")
        case choice([String])
        case number(range: ClosedRange<Double>, step: Double, isInteger: Bool)
        case text
        /// Repeatable key edited as an ordered list (e.g. font fallback
        /// chain). Raw value is newline-joined entries.
        case textList
        /// Pick from known options (themes found on this machine, or
        /// presets), or type a custom value.
        case choiceOrText(fallback: [String])
        /// Repeatable keybinding lines edited as (keys, action) rows.
        /// Raw value is newline-joined "keys<separator>action" entries.
        case keybindList(separator: String, actions: [KeybindAction])
    }

    let key: String
    let groupZh: String
    let groupEn: String
    let labelZh: String
    let labelEn: String
    let helpZh: String
    let helpEn: String
    let kind: Kind
    /// The tool's built-in default as a raw config value, when it is
    /// well-defined. `nil` means "platform/tool default, not shown".
    let defaultRaw: String?
    /// TOML section for sectioned formats; nil for flat key/value files
    /// and for top-level TOML keys. `key` is then the full dotted path.
    var section: String? = nil

    var id: String { key }

    /// The bare key name inside its section (last dotted component).
    var leafKey: String { key.split(separator: ".").last.map(String.init) ?? key }

    func group(chinese: Bool) -> String { chinese ? groupZh : groupEn }
    func label(chinese: Bool) -> String { chinese ? labelZh : labelEn }
    func help(chinese: Bool) -> String { chinese ? helpZh : helpEn }
}

// MARK: - Key/value document (line-preserving)

enum ConfigEditError: LocalizedError {
    case duplicateKey(String)
    case unsupportedValue(String)
    case externalChange
    case outsideHome(String)
    case notRegularFile(String)
    case invalidValue(String)

    var errorDescription: String? {
        switch self {
        case .duplicateKey(let key):
            return "Duplicate key: \(key)"
        case .unsupportedValue(let key):
            return "Unsupported value form for key: \(key)"
        case .externalChange:
            return "The file changed on disk since it was loaded."
        case .invalidValue(let detail):
            return "Invalid value: \(detail)"
        case .outsideHome(let path):
            return "Refusing to write outside the home directory: \(path)"
        case .notRegularFile(let path):
            return "Not a regular file: \(path)"
        }
    }
}

/// A `key = value` config file kept as raw lines so that comments, blank
/// lines, unknown keys and ordering survive an edit byte-for-byte outside
/// the lines that actually change.
struct KeyValueDocument: Sendable {
    private(set) var lines: [String]
    private let commentPrefix: String
    private let extraCommentPrefixes: [String]
    /// Separator for newly appended lines (" = " for Ghostty, "=" for
    /// npm/Go). Rewritten lines keep their original spacing.
    private let separator: String
    /// kitty uses "key value" lines instead of "key = value".
    private let spaceSeparated: Bool

    init(
        text: String, commentPrefix: String = "#", separator: String = " = ",
        spaceSeparated: Bool = false, extraCommentPrefixes: [String] = []
    ) {
        self.commentPrefix = commentPrefix
        self.extraCommentPrefixes = extraCommentPrefixes
        self.separator = separator
        self.spaceSeparated = spaceSeparated
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        if normalized.isEmpty {
            lines = []
        } else {
            var parts = normalized.components(separatedBy: "\n")
            // A trailing newline produces a final empty component; drop it
            // and re-add on render so round-tripping is stable.
            if parts.last == "" { parts.removeLast() }
            lines = parts
        }
    }

    var text: String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Parsed (key, value) for a line, or nil for comments/blank/garbage.
    private func parse(_ line: String) -> (key: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(commentPrefix),
              !extraCommentPrefixes.contains(where: { trimmed.hasPrefix($0) })
        else { return nil }
        if spaceSeparated {
            let parts = trimmed.split(
                maxSplits: 1, omittingEmptySubsequences: true,
                whereSeparator: { $0 == " " || $0 == "\t" })
            guard let key = parts.first, !key.contains("=") else { return nil }
            var value = parts.count > 1
                ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if let comment = value.range(of: " \(commentPrefix)") {
                value = String(value[..<comment.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
            }
            return (String(key), value)
        }
        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !key.contains(" ") else { return nil }
        var value = trimmed[trimmed.index(after: eq)...]
            .trimmingCharacters(in: .whitespaces)
        // Strip a trailing comment for value purposes; it is preserved
        // verbatim when the line is rewritten (see applying).
        for prefix in [commentPrefix] + extraCommentPrefixes {
            if let comment = value.range(of: " \(prefix)") {
                value = String(value[..<comment.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        return (key, value)
    }

    func occurrences(of key: String) -> [Int] {
        lines.indices.filter { parse(lines[$0])?.key == key }
    }

    /// Current raw value, nil when unset. Throws on duplicate keys so the
    /// caller can mark the field read-only instead of guessing.
    func value(forKey key: String) throws -> String? {
        let found = occurrences(of: key)
        guard found.count <= 1 else { throw ConfigEditError.duplicateKey(key) }
        guard let index = found.first else { return nil }
        return parse(lines[index])?.value
    }

    /// All values for a repeatable key, in file order.
    func values(forKey key: String) -> [String] {
        occurrences(of: key).compactMap { parse(lines[$0])?.value }
            .filter { !$0.isEmpty }
    }

    /// Returns a new document with `changes` applied. A nil value deletes
    /// the key's line (restore tool default); a new key is appended.
    /// Keys in `listKeys` may repeat; their change value is
    /// newline-joined entries replacing all existing lines at the
    /// position of the first one.
    func applying(
        changes: [String: String?], listKeys: Set<String> = []
    ) throws -> KeyValueDocument {
        var result = self
        // Apply in a stable order so diffs and tests are deterministic.
        for key in changes.keys.sorted() {
            guard let change = changes[key] else { continue }
            let found = result.occurrences(of: key)
            if listKeys.contains(key) {
                let entries = (change ?? "")
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let comments = found.map { index -> String in
                    let line = result.lines[index]
                    guard let comment = line.range(of: " \(commentPrefix)")
                    else { return "" }
                    return " " + String(line[comment.lowerBound...])
                        .trimmingCharacters(in: .whitespaces)
                }
                let newLines = entries.enumerated().map { offset, entry in
                    let base = spaceSeparated
                        ? "\(key) \(entry)" : "\(key)\(separator)\(entry)"
                    return base + (offset < comments.count ? comments[offset] : "")
                }
                if let first = found.first {
                    for index in found.reversed() { result.lines.remove(at: index) }
                    result.lines.insert(contentsOf: newLines, at: first)
                } else {
                    result.lines.append(contentsOf: newLines)
                }
                continue
            }
            guard found.count <= 1 else { throw ConfigEditError.duplicateKey(key) }
            if let newValue = change {
                if let index = found.first {
                    result.lines[index] = result.rewrittenLine(
                        original: result.lines[index], key: key, value: newValue)
                } else {
                    result.lines.append(result.spaceSeparated
                    ? "\(key) \(newValue)"
                    : "\(key)\(result.separator)\(newValue)")
                }
            } else if let index = found.first {
                result.lines.remove(at: index)
            }
        }
        return result
    }

    /// Rewrites one assignment line, keeping its indentation and any
    /// trailing comment.
    private func rewrittenLine(original: String, key: String, value: String) -> String {
        let indent = String(original.prefix { $0 == " " || $0 == "\t" })
        var suffix = ""
        if spaceSeparated, let comment = original.range(of: " \(commentPrefix)") {
            suffix = " " + String(original[comment.lowerBound...])
                .trimmingCharacters(in: .whitespaces)
        } else if let eq = original.firstIndex(of: "=") {
            let rest = original[original.index(after: eq)...]
            if let comment = rest.range(of: " \(commentPrefix)") {
                suffix = " " + String(rest[comment.lowerBound...])
                    .trimmingCharacters(in: .whitespaces)
            }
        }
        if spaceSeparated {
            return "\(indent)\(key) \(value)\(suffix)"
        }
        let style: String
        if let eq = original.firstIndex(of: "=") {
            let before = eq > original.startIndex
                ? original[original.index(before: eq)] : " "
            let afterIndex = original.index(after: eq)
            let after = afterIndex < original.endIndex
                ? original[afterIndex] : " "
            style = (before == " " && after == " ") ? " = " : separator
        } else {
            style = separator
        }
        return "\(indent)\(key)\(style)\(value)\(suffix)"
    }

    /// Line-level diff in file order with one context line around each
    /// change. Credential-looking values are redacted.
    static func diffLines(old: String, new: String) -> [String] {
        let oldLines = KeyValueDocument(text: old).lines
        let newLines = KeyValueDocument(text: new).lines
        let difference = newLines.difference(from: oldLines)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        func redact(_ line: String) -> String {
            var result = line
            result = result.replacingOccurrences(
                of: "://[^/@\\s]+:[^/@\\s]+@",
                with: "://***@", options: .regularExpression)
            result = result.replacingOccurrences(
                of: "(_authToken|_password|password|token)\\s*=\\s*\\S+",
                with: "$1=***", options: .regularExpression)
            return result
        }
        var output: [String] = []
        var lastShownOld = -2
        for (index, line) in oldLines.enumerated() {
            if removed.contains(index) {
                if index - 1 > lastShownOld, index > 0 {
                    output.append("  " + redact(oldLines[index - 1]))
                }
                output.append("- " + redact(line))
                lastShownOld = index
            } else if removed.contains(index - 1) || removed.contains(index + 1) {
                if index > lastShownOld {
                    output.append("  " + redact(line))
                    lastShownOld = index
                }
            }
        }
        for (index, line) in newLines.enumerated() where inserted.contains(index) {
            output.append("+ " + redact(line))
        }
        return output
    }
}

// MARK: - Edit engine (load / save / rollback)

struct LoadedConfig: Sendable {
    let url: URL
    /// Symlink-resolved URL that writes actually target.
    let resolvedURL: URL
    let exists: Bool
    let text: String
    let hash: String
}

/// Owns the save contract from docs/gui-config-design.md: conflict check,
/// PreEdit backup, atomic write, rollback. Writes never leave the home
/// directory, including through symlinks.
struct ConfigEditEngine: Sendable {
    let home: URL
    let backupRoot: URL

    init(home: URL, storeDirectory: URL) {
        self.home = home.resolvingSymlinksInPath().standardizedFileURL
        self.backupRoot = storeDirectory.appendingPathComponent("PreEdit")
    }

    private func checkedResolvedURL(for url: URL) throws -> URL {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let homePath = home.path
        guard resolved.path.lowercased() == homePath.lowercased()
            || resolved.path.lowercased().hasPrefix(homePath.lowercased() + "/") else {
            throw ConfigEditError.outsideHome(resolved.path)
        }
        return resolved
    }

    func load(url: URL) throws -> LoadedConfig {
        let resolved = try checkedResolvedURL(for: url)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: resolved.path, isDirectory: &isDirectory)
        if exists {
            let values = try? resolved.resourceValues(
                forKeys: [.isRegularFileKey])
            if isDirectory.boolValue || values?.isRegularFile != true {
                throw ConfigEditError.notRegularFile(resolved.path)
            }
        }
        let text = exists
            ? try String(contentsOf: resolved, encoding: .utf8)
            : ""
        return LoadedConfig(
            url: url, resolvedURL: resolved, exists: exists,
            text: text, hash: Hashing.sha256(of: text))
    }

    /// Backup directory for one specific config file, so rollback can
    /// never restore another file's backup (Ghostty has several).
    private func backupDirectory(toolID: String, for url: URL) -> URL {
        precondition(
            toolID.range(of: "^[A-Za-z0-9_-]+$",
                         options: .regularExpression) != nil,
            "toolID must be a plain identifier")
        let fileKey = String(Hashing.sha256(of: url.path).prefix(16))
        return backupRoot
            .appendingPathComponent(toolID)
            .appendingPathComponent(fileKey)
    }

    /// Saves `newText` if the file still matches `loaded`. Returns the
    /// PreEdit backup URL, or nil when creating a new file.
    @discardableResult
    func save(loaded: LoadedConfig, newText: String, toolID: String) throws -> URL? {
        let current = try load(url: loaded.url)
        guard current.hash == loaded.hash, current.exists == loaded.exists,
              current.resolvedURL == loaded.resolvedURL else {
            throw ConfigEditError.externalChange
        }

        var backupURL: URL?
        if loaded.exists {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            let directory = backupDirectory(toolID: toolID, for: loaded.resolvedURL)
                .appendingPathComponent(
                    formatter.string(from: Date())
                        + "-" + UUID().uuidString.prefix(8))
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            // Backups may contain credentials; keep the whole tree private.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: backupRoot.path)
            let destination = directory.appendingPathComponent(
                loaded.resolvedURL.lastPathComponent)
            try FileManager.default.copyItem(at: loaded.resolvedURL, to: destination)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: destination.path)
            backupURL = destination
        } else {
            try FileManager.default.createDirectory(
                at: loaded.resolvedURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
        }

        let existingPermissions = (try? FileManager.default.attributesOfItem(
            atPath: loaded.resolvedURL.path))?[.posixPermissions] as? NSNumber
        let sensitiveTools: Set<String> = ["npm", "zshrc", "fish", "zsh"]
        let permissions = existingPermissions?.intValue
            ?? (sensitiveTools.contains(toolID) ? 0o600 : 0o644)
        // Write via a temp file that already has the final permissions,
        // so a 600 file is never briefly world-readable.
        let temporary = loaded.resolvedURL.deletingLastPathComponent()
            .appendingPathComponent(
                ".configmate-tmp-" + UUID().uuidString)
        let linkCount = (try? FileManager.default.attributesOfItem(
            atPath: loaded.resolvedURL.path))?[.referenceCount] as? NSNumber
        if loaded.exists, (linkCount?.intValue ?? 1) > 1 {
            // Preserve the inode so hard-linked copies stay in sync.
            let handle = try FileHandle(forWritingTo: loaded.resolvedURL)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(newText.utf8))
            try handle.close()
            pruneBackups(toolID: toolID, for: loaded.resolvedURL, keeping: 10)
            return backupURL
        }
        do {
            try Data(newText.utf8).write(to: temporary)
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: temporary.path)
            if loaded.exists {
                _ = try FileManager.default.replaceItemAt(
                    loaded.resolvedURL, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: loaded.resolvedURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        if loaded.exists {
            pruneBackups(toolID: toolID, for: loaded.resolvedURL, keeping: 10)
        }
        return backupURL
    }

    /// Restores a PreEdit backup over the config file. The current file is
    /// itself backed up first, so rollback is reversible. Refuses when
    /// the file changed since it was loaded.
    func rollback(backupURL: URL, loaded: LoadedConfig, toolID: String) throws {
        let backupText = try String(contentsOf: backupURL, encoding: .utf8)
        let current = try load(url: loaded.url)
        guard current.hash == loaded.hash else {
            throw ConfigEditError.externalChange
        }
        try save(loaded: current, newText: backupText, toolID: toolID)
    }

    func latestBackup(toolID: String, for url: URL) -> URL? {
        let directory = backupDirectory(
            toolID: toolID, for: url.resolvingSymlinksInPath())
        let stamps = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for stamp in stamps {
            let candidate = stamp.appendingPathComponent(url.lastPathComponent)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private func pruneBackups(toolID: String, for url: URL, keeping limit: Int) {
        let directory = backupDirectory(toolID: toolID, for: url)
        let entries = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for stale in entries.dropLast(limit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}

// MARK: - Ghostty definitions

enum GhosttyConfig {
    static let toolID = "ghostty"

    /// Candidate config files in Ghostty's load order. Both the current
    /// `config.ghostty` name and the pre-1.2.3 `config` name are read;
    /// Application Support files load after XDG files and win on conflict.
    static func candidateURLs(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".config/ghostty/config"),
            home.appendingPathComponent(".config/ghostty/config.ghostty"),
            home.appendingPathComponent(
                "Library/Application Support/com.mitchellh.ghostty/config"),
            home.appendingPathComponent(
                "Library/Application Support/com.mitchellh.ghostty/config.ghostty"),
        ]
    }

    /// Where a new config file is created when none exists yet.
    static func defaultCreateURL(home: URL) -> URL {
        home.appendingPathComponent(".config/ghostty/config.ghostty")
    }

    static let fields: [ConfigFieldDefinition] = [
        .init(key: "theme", groupZh: "外观", groupEn: "Appearance",
              labelZh: "主题", labelEn: "Theme",
              helpZh: "从本机主题中选择，或填写自定义名称；留空使用默认配色",
              helpEn: "Pick an installed theme or type a custom name; empty uses default colors",
              kind: .choiceOrText(fallback: [
                  "Catppuccin Mocha", "Catppuccin Latte", "Dracula", "Gruvbox Dark",
                  "Nord", "One Dark", "Solarized Dark", "TokyoNight",
              ]), defaultRaw: nil),
        .init(key: "font-family", groupZh: "外观", groupEn: "Appearance",
              labelZh: "字体", labelEn: "Font family",
              helpZh: "按顺序回退，可添加多个字体（如英文 + 中文）",
              helpEn: "Fallback chain in order; add multiple fonts (e.g. Latin + CJK)",
              kind: .textList, defaultRaw: nil),
        .init(key: "font-size", groupZh: "外观", groupEn: "Appearance",
              labelZh: "字号", labelEn: "Font size",
              helpZh: "以 pt 为单位", helpEn: "In points",
              kind: .number(range: 6...32, step: 0.5, isInteger: false), defaultRaw: nil),
        .init(key: "background-opacity", groupZh: "外观", groupEn: "Appearance",
              labelZh: "背景不透明度", labelEn: "Background opacity",
              helpZh: "1 为完全不透明", helpEn: "1 is fully opaque",
              kind: .number(range: 0...1, step: 0.05, isInteger: false), defaultRaw: "1"),
        .init(key: "window-theme", groupZh: "窗口", groupEn: "Window",
              labelZh: "窗口主题", labelEn: "Window theme",
              helpZh: "窗口边框与标题栏的明暗", helpEn: "Light/dark appearance of window chrome",
              kind: .choice(["auto", "system", "light", "dark", "ghostty"]),
              defaultRaw: "auto"),
        .init(key: "window-padding-x", groupZh: "窗口", groupEn: "Window",
              labelZh: "水平内边距", labelEn: "Horizontal padding",
              helpZh: "窗口左右内边距（像素）", helpEn: "Left/right window padding in pixels",
              kind: .number(range: 0...64, step: 1, isInteger: true), defaultRaw: nil),
        .init(key: "window-padding-y", groupZh: "窗口", groupEn: "Window",
              labelZh: "垂直内边距", labelEn: "Vertical padding",
              helpZh: "窗口上下内边距（像素）", helpEn: "Top/bottom window padding in pixels",
              kind: .number(range: 0...64, step: 1, isInteger: true), defaultRaw: nil),
        .init(key: "confirm-close-surface", groupZh: "窗口", groupEn: "Window",
              labelZh: "关闭前确认", labelEn: "Confirm before closing",
              helpZh: "关闭仍有进程的窗口时询问", helpEn: "Ask before closing a window with a running process",
              kind: .toggle(), defaultRaw: "true"),
        .init(key: "cursor-style", groupZh: "光标", groupEn: "Cursor",
              labelZh: "光标样式", labelEn: "Cursor style",
              helpZh: "块、竖线或下划线", helpEn: "Block, bar, or underline",
              kind: .choice(["block", "bar", "underline", "block_hollow"]),
              defaultRaw: "block"),
        .init(key: "cursor-style-blink", groupZh: "光标", groupEn: "Cursor",
              labelZh: "光标闪烁", labelEn: "Cursor blinking",
              helpZh: "是否闪烁光标", helpEn: "Whether the cursor blinks",
              kind: .toggle(), defaultRaw: nil),
        .init(key: "scrollback-limit", groupZh: "行为", groupEn: "Behavior",
              labelZh: "滚动历史上限", labelEn: "Scrollback limit",
              helpZh: "滚动历史占用的字节数上限", helpEn: "Scrollback size limit in bytes",
              kind: .number(range: 0...1_000_000_000, step: 1_000_000, isInteger: true),
              defaultRaw: nil),
        .init(key: "copy-on-select", groupZh: "行为", groupEn: "Behavior",
              labelZh: "选中即复制", labelEn: "Copy on select",
              helpZh: "选中文本后自动复制", helpEn: "Copy selected text automatically",
              kind: .choice(["true", "clipboard", "false"]), defaultRaw: "true"),
        .init(key: "mouse-hide-while-typing", groupZh: "行为", groupEn: "Behavior",
              labelZh: "打字时隐藏鼠标", labelEn: "Hide mouse while typing",
              helpZh: "输入时隐藏鼠标指针", helpEn: "Hide the pointer while typing",
              kind: .toggle(), defaultRaw: "false"),
        .init(key: "shell-integration", groupZh: "行为", groupEn: "Behavior",
              labelZh: "Shell 集成", labelEn: "Shell integration",
              helpZh: "自动检测或指定 shell", helpEn: "Auto-detect or pick a shell",
              kind: .choice(["detect", "none", "bash", "elvish", "fish", "zsh"]),
              defaultRaw: "detect"),
        .init(key: "macos-option-as-alt", groupZh: "行为", groupEn: "Behavior",
              labelZh: "Option 作为 Alt", labelEn: "Option as Alt",
              helpZh: "把 Option 键作为 Alt 发送", helpEn: "Send the Option key as Alt",
              kind: .choice(["false", "true", "left", "right"]), defaultRaw: "false"),
        .init(key: "keybind", groupZh: "快捷键", groupEn: "Keybindings",
              labelZh: "快捷键绑定", labelEn: "Keybindings",
              helpZh: "每行一条：按键组合与动作，如 cmd+d 与 new_split:right；动作 unbind 可解除默认绑定",
              helpEn: "One per row: key trigger and action, e.g. cmd+d and new_split:right; use unbind to remove a default",
              kind: .keybindList(separator: "=", actions: [
                  .init(name: "new_tab", detailZh: "新建标签页", detailEn: "New tab"),
                  .init(name: "close_tab", detailZh: "关闭标签页", detailEn: "Close tab"),
                  .init(name: "previous_tab", detailZh: "上一个标签页", detailEn: "Previous tab"),
                  .init(name: "next_tab", detailZh: "下一个标签页", detailEn: "Next tab"),
                  .init(name: "move_tab:-1", detailZh: "标签页左移", detailEn: "Move tab left"),
                  .init(name: "move_tab:1", detailZh: "标签页右移", detailEn: "Move tab right"),
                  .init(name: "new_window", detailZh: "新建窗口", detailEn: "New window"),
                  .init(name: "close_window", detailZh: "关闭窗口", detailEn: "Close window"),
                  .init(name: "close_surface", detailZh: "关闭当前面板/标签", detailEn: "Close surface"),
                  .init(name: "new_split:right", detailZh: "向右分屏", detailEn: "Split right"),
                  .init(name: "new_split:down", detailZh: "向下分屏", detailEn: "Split down"),
                  .init(name: "new_split:left", detailZh: "向左分屏", detailEn: "Split left"),
                  .init(name: "new_split:up", detailZh: "向上分屏", detailEn: "Split up"),
                  .init(name: "goto_split:left", detailZh: "聚焦左侧分屏", detailEn: "Focus split left"),
                  .init(name: "goto_split:right", detailZh: "聚焦右侧分屏", detailEn: "Focus split right"),
                  .init(name: "goto_split:up", detailZh: "聚焦上方分屏", detailEn: "Focus split up"),
                  .init(name: "goto_split:down", detailZh: "聚焦下方分屏", detailEn: "Focus split down"),
                  .init(name: "goto_split:previous", detailZh: "聚焦上一个分屏", detailEn: "Focus previous split"),
                  .init(name: "goto_split:next", detailZh: "聚焦下一个分屏", detailEn: "Focus next split"),
                  .init(name: "toggle_split_zoom", detailZh: "分屏缩放切换", detailEn: "Toggle split zoom"),
                  .init(name: "equalize_splits", detailZh: "均分分屏大小", detailEn: "Equalize splits"),
                  .init(name: "resize_split:left,10", detailZh: "分屏向左调整", detailEn: "Resize split left"),
                  .init(name: "resize_split:right,10", detailZh: "分屏向右调整", detailEn: "Resize split right"),
                  .init(name: "resize_split:up,10", detailZh: "分屏向上调整", detailEn: "Resize split up"),
                  .init(name: "resize_split:down,10", detailZh: "分屏向下调整", detailEn: "Resize split down"),
                  .init(name: "copy_to_clipboard", detailZh: "复制到剪贴板", detailEn: "Copy to clipboard"),
                  .init(name: "paste_from_clipboard", detailZh: "从剪贴板粘贴", detailEn: "Paste from clipboard"),
                  .init(name: "select_all", detailZh: "全选", detailEn: "Select all"),
                  .init(name: "clear_screen", detailZh: "清屏", detailEn: "Clear screen"),
                  .init(name: "reset", detailZh: "重置终端", detailEn: "Reset terminal"),
                  .init(name: "increase_font_size:1", detailZh: "增大字号", detailEn: "Increase font size"),
                  .init(name: "decrease_font_size:1", detailZh: "减小字号", detailEn: "Decrease font size"),
                  .init(name: "reset_font_size", detailZh: "恢复默认字号", detailEn: "Reset font size"),
                  .init(name: "toggle_fullscreen", detailZh: "全屏切换", detailEn: "Toggle fullscreen"),
                  .init(name: "toggle_maximize", detailZh: "最大化切换", detailEn: "Toggle maximize"),
                  .init(name: "toggle_window_float_on_top", detailZh: "窗口置顶切换", detailEn: "Toggle float on top"),
                  .init(name: "scroll_page_up", detailZh: "向上翻页", detailEn: "Scroll page up"),
                  .init(name: "scroll_page_down", detailZh: "向下翻页", detailEn: "Scroll page down"),
                  .init(name: "scroll_to_top", detailZh: "滚到顶部", detailEn: "Scroll to top"),
                  .init(name: "scroll_to_bottom", detailZh: "滚到底部", detailEn: "Scroll to bottom"),
                  .init(name: "jump_to_prompt:-1", detailZh: "跳到上一条命令", detailEn: "Jump to previous prompt"),
                  .init(name: "jump_to_prompt:1", detailZh: "跳到下一条命令", detailEn: "Jump to next prompt"),
                  .init(name: "start_search", detailZh: "开始搜索", detailEn: "Start search"),
                  .init(name: "end_search", detailZh: "结束搜索", detailEn: "End search"),
                  .init(name: "reload_config", detailZh: "重新加载配置", detailEn: "Reload config"),
                  .init(name: "open_config", detailZh: "打开配置文件", detailEn: "Open config file"),
                  .init(name: "quit", detailZh: "退出", detailEn: "Quit"),
                  .init(name: "unbind", detailZh: "解除默认绑定", detailEn: "Remove default binding"),
                  .init(name: "ignore", detailZh: "忽略该按键", detailEn: "Ignore key"),
              ]), defaultRaw: nil),
    ]
}

// MARK: - TOML document (section-aware, line-preserving)

/// Minimal TOML handling for curated single-line settings: section
/// headers plus `key = value` lines. Anything it cannot model exactly
/// (inline tables, dotted keys, arrays of tables) makes the affected
/// field read-only instead of being rewritten.
struct TomlDocument: Sendable {
    private(set) var lines: [String]

    init(text: String) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        if normalized.isEmpty {
            lines = []
        } else {
            var parts = normalized.components(separatedBy: "\n")
            if parts.last == "" { parts.removeLast() }
            lines = parts
        }
    }

    var text: String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Section name for a header line, "" for top level, nil otherwise.
    /// Array-of-tables headers return a sentinel that matches nothing.
    private func sectionHeader(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else { return nil }
        if trimmed.hasPrefix("[[") { return "\u{1}array-table" }
        guard let close = trimmed.firstIndex(of: "]") else { return nil }
        return trimmed[trimmed.index(after: trimmed.startIndex)..<close]
            .trimmingCharacters(in: .whitespaces)
    }

    private func parseAssignment(_ line: String) -> (key: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
              !trimmed.hasPrefix("[") else { return nil }
        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        var value = trimmed[trimmed.index(after: eq)...]
            .trimmingCharacters(in: .whitespaces)
        value = Self.stripTrailingComment(value)
        return (key, value)
    }

    /// Removes a trailing ` # comment` that is outside quotes/brackets.
    static func stripTrailingComment(_ value: String) -> String {
        var inSingle = false
        var inDouble = false
        var depth = 0
        var previous: Character?
        for index in value.indices {
            let character = value[index]
            switch character {
            case "'" where !inDouble: inSingle.toggle()
            case "\"" where !inSingle: inDouble.toggle()
            case "[" where !inSingle && !inDouble: depth += 1
            case "]" where !inSingle && !inDouble: depth -= 1
            case "#" where !inSingle && !inDouble && depth == 0
                && (previous == " " || previous == "\t"):
                return String(value[..<index])
                    .trimmingCharacters(in: .whitespaces)
            default: break
            }
            previous = character
        }
        return value
    }

    /// Line indices where `field` is assigned, in its own section.
    private func occurrences(of field: ConfigFieldDefinition) -> [Int] {
        var section = ""
        var found: [Int] = []
        for (index, line) in lines.enumerated() {
            if let header = sectionHeader(line) {
                section = header
                continue
            }
            guard let assignment = parseAssignment(line) else { continue }
            if section == (field.section ?? ""), assignment.key == field.leafKey {
                found.append(index)
            } else if section.isEmpty, assignment.key == field.key, field.section != nil {
                // Dotted key at top level, e.g. editor.line-number = ...
                found.append(index)
            }
        }
        return found
    }

    /// Decoded raw value for the UI (strings unquoted), nil when unset.
    func value(for field: ConfigFieldDefinition) throws -> String? {
        let found = occurrences(of: field)
        guard found.count <= 1 else { throw ConfigEditError.duplicateKey(field.key) }
        guard let index = found.first,
              let assignment = parseAssignment(lines[index]) else { return nil }
        if assignment.key != field.leafKey {
            throw ConfigEditError.unsupportedValue(field.key)
        }
        return try decode(assignment.value, field: field)
    }

    private func decode(_ raw: String, field: ConfigFieldDefinition) throws -> String {
        if raw.hasPrefix("\"\"\"") || raw.hasPrefix("'''")
            || (raw.hasPrefix("[") && !raw.contains("]")) {
            throw ConfigEditError.unsupportedValue(field.key)
        }
        if raw.hasPrefix("{") {
            throw ConfigEditError.unsupportedValue(field.key)
        }
        if raw.hasPrefix("\"") {
            guard raw.count >= 2, raw.hasSuffix("\"") else {
                throw ConfigEditError.unsupportedValue(field.key)
            }
            var decoded = String(raw.dropFirst().dropLast())
            decoded = decoded.replacingOccurrences(
                of: "\\\\u([0-9A-Fa-f]{4})", with: "\\u{$1}",
                options: .regularExpression)
            // Expand \u{XXXX} placeholders produced above.
            while let match = decoded.range(
                of: "\\u\\{([0-9A-Fa-f]{4})\\}",
                options: .regularExpression) {
                let hex = decoded[match].dropFirst(3).dropLast()
                if let code = UInt32(hex, radix: 16),
                   let scalar = Unicode.Scalar(code) {
                    decoded.replaceSubrange(match, with: String(scalar))
                } else { break }
            }
            return decoded
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.hasPrefix("'"), raw.hasSuffix("'"), raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    private func encode(_ raw: String, field: ConfigFieldDefinition) -> String {
        switch field.kind {
        case .toggle, .number:
            return raw
        case .choice, .text, .textList, .choiceOrText, .keybindList:
            // Arrays (e.g. rulers) are entered in TOML form already.
            if raw.hasPrefix("[") { return raw }
            let escaped = raw
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\t", with: "\\t")
                .replacingOccurrences(of: "\r", with: "\\r")
            return "\"\(escaped)\""
        }
    }

    /// Fields whose existing definition uses a form this editor cannot
    /// model (inline tables, dotted keys inside a section, quoted
    /// keys/sections). Editing them would create duplicate definitions.
    func unsupportedFieldKeys(fields: [ConfigFieldDefinition]) -> Set<String> {
        var result = Set<String>()
        var section = ""
        for line in lines {
            if let header = sectionHeader(line) {
                section = header
                if header.contains("\"") || header.contains("'") {
                    let bare = header.replacingOccurrences(of: "\"", with: "")
                        .replacingOccurrences(of: "'", with: "")
                    for field in fields where field.section == bare {
                        result.insert(field.key)
                    }
                }
                continue
            }
            guard let assignment = parseAssignment(line) else { continue }
            let key = assignment.key
            if section.isEmpty, assignment.value.hasPrefix("{") {
                // Inline table, e.g. editor = { line-number = "relative" }
                for field in fields where field.section == key {
                    result.insert(field.key)
                }
            }
            if key.hasPrefix("\"") || key.hasPrefix("'") {
                let bare = key.trimmingCharacters(
                    in: CharacterSet(charactersIn: "\"'"))
                for field in fields
                where (field.section ?? "") == section && field.leafKey == bare {
                    result.insert(field.key)
                }
            }
            if key.contains(".") {
                // Dotted key inside a section defines a sub-table.
                let full = section.isEmpty ? key : section + "." + key
                for field in fields
                where field.key == full
                    || full.hasPrefix((field.section ?? "\u{1}") + ".") {
                    result.insert(field.key)
                }
            }
        }
        return result
    }

    func applying(
        fields: [ConfigFieldDefinition], changes: [String: String?]
    ) throws -> TomlDocument {
        let unsupported = unsupportedFieldKeys(fields: fields)
        for key in changes.keys where unsupported.contains(key) {
            throw ConfigEditError.unsupportedValue(key)
        }
        var result = self
        let byKey = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0) })
        for key in changes.keys.sorted() {
            guard let field = byKey[key], let change = changes[key] else { continue }
            let found = result.occurrences(of: field)
            guard found.count <= 1 else { throw ConfigEditError.duplicateKey(key) }
            if let newRaw = change {
                let encoded = result.encode(newRaw, field: field)
                if let index = found.first {
                    guard result.parseAssignment(result.lines[index])?.key == field.leafKey
                    else { throw ConfigEditError.unsupportedValue(key) }
                    let original = result.lines[index]
                    let indent = String(original.prefix {
                        $0 == " " || $0 == "\t"
                    })
                    var suffix = ""
                    if let assignment = result.parseAssignment(original) {
                        let rawValue = original
                            .split(separator: "=", maxSplits: 1)
                            .last.map(String.init) ?? ""
                        let stripped = Self.stripTrailingComment(
                            rawValue.trimmingCharacters(in: .whitespaces))
                        if stripped != rawValue.trimmingCharacters(in: .whitespaces),
                           let hash = original.range(of: " #", options: .backwards) {
                            suffix = " " + String(original[hash.lowerBound...])
                                .trimmingCharacters(in: .whitespaces)
                        }
                        _ = assignment
                    }
                    result.lines[index] =
                        "\(indent)\(field.leafKey) = \(encoded)\(suffix)"
                } else {
                    result.insert(field: field, encodedValue: encoded)
                }
            } else if let index = found.first {
                result.lines.remove(at: index)
            }
        }
        return result
    }

    /// Inserts a new key at the end of its section, creating the section
    /// at the end of the file when needed. Top-level keys go before the
    /// first section header.
    private mutating func insert(field: ConfigFieldDefinition, encodedValue: String) {
        let newLine = "\(field.leafKey) = \(encodedValue)"
        guard let section = field.section else {
            if let firstHeader = lines.firstIndex(where: { sectionHeader($0) != nil }) {
                lines.insert(contentsOf: [newLine, ""], at: firstHeader)
            } else {
                lines.append(newLine)
            }
            return
        }
        var sectionStart: Int?
        var sectionEnd = lines.count
        for (index, line) in lines.enumerated() {
            guard let header = sectionHeader(line) else { continue }
            if header == section {
                sectionStart = index
            } else if sectionStart != nil {
                sectionEnd = index
                break
            }
        }
        if sectionStart != nil {
            // Insert before trailing blank lines of the section.
            var insertAt = sectionEnd
            while insertAt > 0,
                  lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                insertAt -= 1
            }
            lines.insert(newLine, at: insertAt)
        } else {
            if !lines.isEmpty,
               !lines[lines.count - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("")
            }
            lines.append("[\(section)]")
            lines.append(newLine)
        }
    }
}

// MARK: - Helix definitions

enum HelixConfig {
    static let toolID = "helix"

    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent(".config/helix/config.toml")]
    }

    static func defaultCreateURL(home: URL) -> URL {
        home.appendingPathComponent(".config/helix/config.toml")
    }

    static let fields: [ConfigFieldDefinition] = [
        .init(key: "theme", groupZh: "外观", groupEn: "Appearance",
              labelZh: "主题", labelEn: "Theme",
              helpZh: "从本机主题中选择，或填写自定义名称；留空使用默认主题",
              helpEn: "Pick an installed theme or type a custom name; empty uses the default theme",
              kind: .choiceOrText(fallback: [
                  "ayu_mirage", "catppuccin_mocha", "dracula", "gruvbox",
                  "nord", "onedark", "solarized_dark", "tokyonight",
              ]), defaultRaw: nil),
        .init(key: "editor.line-number", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "行号", labelEn: "Line numbers",
              helpZh: "绝对行号或相对行号", helpEn: "Absolute or relative line numbers",
              kind: .choice(["absolute", "relative"]), defaultRaw: "absolute",
              section: "editor"),
        .init(key: "editor.cursorline", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "高亮当前行", labelEn: "Highlight cursor line",
              helpZh: "突出显示光标所在行", helpEn: "Highlight the line the cursor is on",
              kind: .toggle(), defaultRaw: "false", section: "editor"),
        .init(key: "editor.mouse", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "鼠标支持", labelEn: "Mouse support",
              helpZh: "允许用鼠标定位与选择", helpEn: "Allow mouse positioning and selection",
              kind: .toggle(), defaultRaw: "true", section: "editor"),
        .init(key: "editor.auto-completion", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "自动补全", labelEn: "Auto completion",
              helpZh: "输入时自动弹出补全", helpEn: "Show completions automatically while typing",
              kind: .toggle(), defaultRaw: "true", section: "editor"),
        .init(key: "editor.auto-save", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "自动保存", labelEn: "Auto save",
              helpZh: "空闲时自动保存文件", helpEn: "Save files automatically when idle",
              kind: .toggle(), defaultRaw: "false", section: "editor"),
        .init(key: "editor.idle-timeout", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "空闲超时（毫秒）", labelEn: "Idle timeout (ms)",
              helpZh: "触发自动保存等空闲动作的等待时间", helpEn: "Delay before idle actions such as auto save",
              kind: .number(range: 0...60_000, step: 50, isInteger: true),
              defaultRaw: "250", section: "editor"),
        .init(key: "editor.rulers", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "标尺列", labelEn: "Rulers",
              helpZh: "如 [80, 120]，留空不显示", helpEn: "For example [80, 120]; empty hides rulers",
              kind: .text, defaultRaw: nil, section: "editor"),
        .init(key: "editor.indent-guides.render", groupZh: "编辑器", groupEn: "Editor",
              labelZh: "缩进参考线", labelEn: "Indent guides",
              helpZh: "显示缩进参考线", helpEn: "Render indent guides",
              kind: .toggle(), defaultRaw: "false", section: "editor.indent-guides"),
        .init(key: "editor.lsp.display-messages", groupZh: "LSP", groupEn: "LSP",
              labelZh: "显示 LSP 消息", labelEn: "Display LSP messages",
              helpZh: "在状态栏显示语言服务器消息", helpEn: "Show language server messages in the status line",
              kind: .toggle(), defaultRaw: "false", section: "editor.lsp"),
        .init(key: "editor.file-picker.hidden", groupZh: "文件选择器", groupEn: "File picker",
              labelZh: "显示隐藏文件", labelEn: "Show hidden files",
              helpZh: "文件选择器中显示隐藏文件", helpEn: "Show hidden files in the file picker",
              kind: .toggle(), defaultRaw: "true", section: "editor.file-picker"),
    ]
}


// MARK: - npm definitions

enum NpmConfig {
    static let toolID = "npm"

    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent(".npmrc")]
    }

    static func defaultCreateURL(home: URL) -> URL {
        home.appendingPathComponent(".npmrc")
    }

    // Credential lines (_authToken, _password, scoped registry auth,
    // proxy credentials) are deliberately not fields: they never enter
    // the form or the diff, and are preserved byte-for-byte.
    static let fields: [ConfigFieldDefinition] = [
        .init(key: "registry", groupZh: "源", groupEn: "Registry",
              labelZh: "Registry 地址", labelEn: "Registry URL",
              helpZh: "包来源地址，切换会影响供应链", helpEn: "Package source; switching affects your supply chain",
              kind: .choiceOrText(fallback: [
                  "https://registry.npmjs.org/",
                  "https://registry.npmmirror.com/",
              ]), defaultRaw: "https://registry.npmjs.org/"),
        .init(key: "cache", groupZh: "路径", groupEn: "Paths",
              labelZh: "缓存目录", labelEn: "Cache directory",
              helpZh: "npm 缓存位置，留空使用默认", helpEn: "npm cache location; empty uses the default",
              kind: .text, defaultRaw: nil),
        .init(key: "prefix", groupZh: "路径", groupEn: "Paths",
              labelZh: "全局安装前缀", labelEn: "Global prefix",
              helpZh: "全局包安装位置，留空使用默认", helpEn: "Where global packages install; empty uses the default",
              kind: .text, defaultRaw: nil),
        .init(key: "save-exact", groupZh: "安装", groupEn: "Install",
              labelZh: "精确保存版本", labelEn: "Save exact versions",
              helpZh: "保存依赖时不加 ^ 前缀", helpEn: "Save dependencies without the ^ prefix",
              kind: .toggle(), defaultRaw: "false"),
        .init(key: "engine-strict", groupZh: "安装", groupEn: "Install",
              labelZh: "严格检查引擎版本", labelEn: "Strict engine checks",
              helpZh: "Node 版本不满足 engines 时报错", helpEn: "Fail when Node does not satisfy engines",
              kind: .toggle(), defaultRaw: "false"),
        .init(key: "ignore-scripts", groupZh: "安装", groupEn: "Install",
              labelZh: "忽略安装脚本", labelEn: "Ignore install scripts",
              helpZh: "不运行包的 preinstall/install/postinstall 脚本",
              helpEn: "Do not run package install scripts",
              kind: .toggle(), defaultRaw: "false"),
        .init(key: "audit", groupZh: "提示", groupEn: "Output",
              labelZh: "安全审计", labelEn: "Security audit",
              helpZh: "安装时运行安全审计", helpEn: "Run security audit on install",
              kind: .toggle(), defaultRaw: "true"),
        .init(key: "fund", groupZh: "提示", groupEn: "Output",
              labelZh: "资助提示", labelEn: "Funding messages",
              helpZh: "显示包的资助信息提示", helpEn: "Show package funding messages",
              kind: .toggle(), defaultRaw: "true"),
        .init(key: "loglevel", groupZh: "提示", groupEn: "Output",
              labelZh: "日志级别", labelEn: "Log level",
              helpZh: "npm 输出的详细程度", helpEn: "How verbose npm output is",
              kind: .choice([
                  "silent", "error", "warn", "notice", "http",
                  "timing", "info", "verbose", "silly",
              ]), defaultRaw: "notice"),
    ]
}

// MARK: - Go definitions

enum GoConfig {
    static let toolID = "go"

    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent("Library/Application Support/go/env")]
    }

    static func defaultCreateURL(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/go/env")
    }

    // GOPRIVATE is not a field (it can reveal private repository paths),
    // and neither is GOROOT (managed by the toolchain).
    static let fields: [ConfigFieldDefinition] = [
        .init(key: "GOPROXY", groupZh: "模块代理", groupEn: "Module proxy",
              labelZh: "GOPROXY", labelEn: "GOPROXY",
              helpZh: "模块下载代理，逗号分隔的回退链", helpEn: "Module download proxy, comma-separated fallback chain",
              kind: .choiceOrText(fallback: [
                  "https://proxy.golang.org,direct",
                  "https://goproxy.cn,direct",
                  "direct",
                  "off",
              ]), defaultRaw: "https://proxy.golang.org,direct"),
        .init(key: "GOSUMDB", groupZh: "模块代理", groupEn: "Module proxy",
              labelZh: "GOSUMDB", labelEn: "GOSUMDB",
              helpZh: "校验和数据库，off 表示不校验", helpEn: "Checksum database; off disables verification",
              kind: .choiceOrText(fallback: ["sum.golang.org", "off"]),
              defaultRaw: "sum.golang.org"),
        .init(key: "GOPATH", groupZh: "路径", groupEn: "Paths",
              labelZh: "GOPATH", labelEn: "GOPATH",
              helpZh: "工作区路径，留空使用 ~/go", helpEn: "Workspace path; empty uses ~/go",
              kind: .text, defaultRaw: nil),
        .init(key: "GOBIN", groupZh: "路径", groupEn: "Paths",
              labelZh: "GOBIN", labelEn: "GOBIN",
              helpZh: "go install 的输出目录，留空使用 GOPATH/bin",
              helpEn: "Where go install puts binaries; empty uses GOPATH/bin",
              kind: .text, defaultRaw: nil),
        .init(key: "GOTOOLCHAIN", groupZh: "工具链", groupEn: "Toolchain",
              labelZh: "GOTOOLCHAIN", labelEn: "GOTOOLCHAIN",
              helpZh: "auto 允许自动下载更新的工具链，local 只用本机版本",
              helpEn: "auto may download newer toolchains; local never does",
              kind: .choiceOrText(fallback: ["auto", "local"]),
              defaultRaw: "auto"),
        .init(key: "GO111MODULE", groupZh: "工具链", groupEn: "Toolchain",
              labelZh: "GO111MODULE", labelEn: "GO111MODULE",
              helpZh: "模块模式开关", helpEn: "Module mode switch",
              kind: .choice(["on", "off", "auto"]), defaultRaw: "on"),
        .init(key: "GOFLAGS", groupZh: "工具链", groupEn: "Toolchain",
              labelZh: "GOFLAGS", labelEn: "GOFLAGS",
              helpZh: "默认附加到 go 命令的参数", helpEn: "Default flags added to go commands",
              kind: .text, defaultRaw: nil),
    ]
}


// MARK: - kitty definitions

enum KittyConfig {
    static let toolID = "kitty"

    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent(".config/kitty/kitty.conf")]
    }

    static func defaultCreateURL(home: URL) -> URL {
        home.appendingPathComponent(".config/kitty/kitty.conf")
    }

    // kitty booleans are yes/no. `include`d files are not edited
    // here; `map` keybindings are edited as a list field.
    static let fields: [ConfigFieldDefinition] = [
        .init(key: "font_family", groupZh: "字体", groupEn: "Font",
              labelZh: "字体", labelEn: "Font family",
              helpZh: "字体名称，留空使用默认", helpEn: "Font name; empty uses the default",
              kind: .text, defaultRaw: nil),
        .init(key: "font_size", groupZh: "字体", groupEn: "Font",
              labelZh: "字号", labelEn: "Font size",
              helpZh: "以 pt 为单位", helpEn: "In points",
              kind: .number(range: 6...48, step: 0.5, isInteger: false),
              defaultRaw: "11"),
        .init(key: "background_opacity", groupZh: "窗口", groupEn: "Window",
              labelZh: "背景不透明度", labelEn: "Background opacity",
              helpZh: "1 为完全不透明", helpEn: "1 is fully opaque",
              kind: .number(range: 0...1, step: 0.05, isInteger: false),
              defaultRaw: "1"),
        .init(key: "window_padding_width", groupZh: "窗口", groupEn: "Window",
              labelZh: "窗口内边距", labelEn: "Window padding",
              helpZh: "内容与窗口边缘的距离（pt）", helpEn: "Padding between content and window edge (pt)",
              kind: .number(range: 0...64, step: 1, isInteger: true),
              defaultRaw: nil),
        .init(key: "hide_window_decorations", groupZh: "窗口", groupEn: "Window",
              labelZh: "隐藏窗口装饰", labelEn: "Hide window decorations",
              helpZh: "titlebar-only 只隐藏标题栏", helpEn: "titlebar-only hides just the title bar",
              kind: .choiceOrText(fallback: ["no", "yes", "titlebar-only"]),
              defaultRaw: "no"),
        .init(key: "confirm_os_window_close", groupZh: "窗口", groupEn: "Window",
              labelZh: "关闭窗口确认", labelEn: "Confirm window close",
              helpZh: "-1 总是确认，0 从不确认，正数表示窗口数阈值",
              helpEn: "-1 always confirms, 0 never, positive values are a window-count threshold",
              kind: .choiceOrText(fallback: ["-1", "0"]), defaultRaw: nil),
        .init(key: "initial_window_width", groupZh: "窗口", groupEn: "Window",
              labelZh: "初始窗口宽度", labelEn: "Initial window width",
              helpZh: "列数，或带 px 后缀的像素值", helpEn: "Columns, or pixels with a px suffix",
              kind: .text, defaultRaw: nil),
        .init(key: "initial_window_height", groupZh: "窗口", groupEn: "Window",
              labelZh: "初始窗口高度", labelEn: "Initial window height",
              helpZh: "行数，或带 px 后缀的像素值", helpEn: "Rows, or pixels with a px suffix",
              kind: .text, defaultRaw: nil),
        .init(key: "cursor_shape", groupZh: "光标", groupEn: "Cursor",
              labelZh: "光标形状", labelEn: "Cursor shape",
              helpZh: "块、竖线或下划线", helpEn: "Block, beam or underline",
              kind: .choice(["block", "beam", "underline"]),
              defaultRaw: "block"),
        .init(key: "cursor_blink_interval", groupZh: "光标", groupEn: "Cursor",
              labelZh: "光标闪烁间隔", labelEn: "Cursor blink interval",
              helpZh: "秒；0 不闪烁，-1 使用系统设置", helpEn: "Seconds; 0 disables blinking, -1 uses the system setting",
              kind: .text, defaultRaw: nil),
        .init(key: "scrollback_lines", groupZh: "行为", groupEn: "Behavior",
              labelZh: "回滚行数", labelEn: "Scrollback lines",
              helpZh: "保留的历史输出行数", helpEn: "History lines kept",
              kind: .number(range: 0...100000, step: 500, isInteger: true),
              defaultRaw: "2000"),
        .init(key: "copy_on_select", groupZh: "行为", groupEn: "Behavior",
              labelZh: "选中即复制", labelEn: "Copy on select",
              helpZh: "选中文本时复制到剪贴板", helpEn: "Copy selected text to the clipboard",
              kind: .choiceOrText(fallback: ["yes", "no", "clipboard"]),
              defaultRaw: "no"),
        .init(key: "mouse_hide_wait", groupZh: "行为", groupEn: "Behavior",
              labelZh: "隐藏鼠标等待", labelEn: "Mouse hide wait",
              helpZh: "秒；0 表示不隐藏，负数立即隐藏",
              helpEn: "Seconds; 0 never hides, negative hides immediately",
              kind: .number(range: -1...30, step: 0.5, isInteger: false),
              defaultRaw: "3"),
        .init(key: "enable_audio_bell", groupZh: "行为", groupEn: "Behavior",
              labelZh: "声音提示铃", labelEn: "Audio bell",
              helpZh: "响铃时播放声音", helpEn: "Play a sound on bell",
              kind: .toggle(trueValue: "yes", falseValue: "no"),
              defaultRaw: "yes"),
        .init(key: "shell_integration", groupZh: "行为", groupEn: "Behavior",
              labelZh: "Shell 集成", labelEn: "Shell integration",
              helpZh: "enabled 启用，disabled 关闭", helpEn: "enabled or disabled",
              kind: .choiceOrText(fallback: ["enabled", "disabled", "no-rc"]),
              defaultRaw: "enabled"),
        .init(key: "macos_option_as_alt", groupZh: "行为", groupEn: "Behavior",
              labelZh: "Option 作为 Alt", labelEn: "Option as Alt",
              helpZh: "把 Option 键当作 Alt 发送", helpEn: "Send Option as Alt",
              kind: .choiceOrText(fallback: ["left", "right", "both", "none"]),
              defaultRaw: nil),
        .init(key: "tab_bar_style", groupZh: "标签栏", groupEn: "Tab bar",
              labelZh: "标签栏样式", labelEn: "Tab bar style",
              helpZh: "hidden 隐藏标签栏", helpEn: "hidden hides the tab bar",
              kind: .choice(["fade", "slant", "separator", "powerline", "hidden", "custom"]),
              defaultRaw: "fade"),
        .init(key: "map", groupZh: "快捷键", groupEn: "Keybindings",
              labelZh: "快捷键绑定", labelEn: "Keybindings",
              helpZh: "每行一条：按键组合与动作，如 ctrl+shift+t 与 new_tab",
              helpEn: "One per row: key combination and action, e.g. ctrl+shift+t and new_tab",
              kind: .keybindList(separator: " ", actions: [
                  .init(name: "new_tab", detailZh: "新建标签页", detailEn: "New tab"),
                  .init(name: "close_tab", detailZh: "关闭标签页", detailEn: "Close tab"),
                  .init(name: "next_tab", detailZh: "下一个标签页", detailEn: "Next tab"),
                  .init(name: "previous_tab", detailZh: "上一个标签页", detailEn: "Previous tab"),
                  .init(name: "move_tab_forward", detailZh: "标签页右移", detailEn: "Move tab forward"),
                  .init(name: "move_tab_backward", detailZh: "标签页左移", detailEn: "Move tab backward"),
                  .init(name: "new_window", detailZh: "新建窗口", detailEn: "New window"),
                  .init(name: "close_window", detailZh: "关闭窗口", detailEn: "Close window"),
                  .init(name: "next_window", detailZh: "下一个窗口", detailEn: "Next window"),
                  .init(name: "previous_window", detailZh: "上一个窗口", detailEn: "Previous window"),
                  .init(name: "copy_to_clipboard", detailZh: "复制到剪贴板", detailEn: "Copy to clipboard"),
                  .init(name: "paste_from_clipboard", detailZh: "从剪贴板粘贴", detailEn: "Paste from clipboard"),
                  .init(name: "scroll_line_up", detailZh: "向上滚一行", detailEn: "Scroll line up"),
                  .init(name: "scroll_line_down", detailZh: "向下滚一行", detailEn: "Scroll line down"),
                  .init(name: "scroll_page_up", detailZh: "向上翻页", detailEn: "Scroll page up"),
                  .init(name: "scroll_page_down", detailZh: "向下翻页", detailEn: "Scroll page down"),
                  .init(name: "scroll_home", detailZh: "滚到顶部", detailEn: "Scroll to top"),
                  .init(name: "scroll_end", detailZh: "滚到底部", detailEn: "Scroll to bottom"),
                  .init(name: "increase_font_size", detailZh: "增大字号", detailEn: "Increase font size"),
                  .init(name: "decrease_font_size", detailZh: "减小字号", detailEn: "Decrease font size"),
                  .init(name: "restore_font_size", detailZh: "恢复默认字号", detailEn: "Restore font size"),
                  .init(name: "toggle_fullscreen", detailZh: "全屏切换", detailEn: "Toggle fullscreen"),
                  .init(name: "toggle_maximized", detailZh: "最大化切换", detailEn: "Toggle maximized"),
                  .init(name: "clear_terminal clear active", detailZh: "清屏", detailEn: "Clear terminal"),
                  .init(name: "launch", detailZh: "启动新窗口/程序", detailEn: "Launch"),
                  .init(name: "edit_config_file", detailZh: "编辑配置文件", detailEn: "Edit config file"),
                  .init(name: "load_config_file", detailZh: "重新加载配置", detailEn: "Reload config"),
                  .init(name: "kitten hints", detailZh: "提示模式（选链接等）", detailEn: "Hints kitten"),
                  .init(name: "show_last_command_output", detailZh: "查看上一条命令输出", detailEn: "Show last command output"),
                  .init(name: "quit", detailZh: "退出", detailEn: "Quit"),
                  .init(name: "no_op", detailZh: "无操作（屏蔽按键）", detailEn: "No operation"),
              ]), defaultRaw: nil),
    ]
}


// MARK: - Shell managed snippets (fish / zsh)
//
// ConfigMate never rewrites the user's own shell scripts. It owns one
// snippet file per shell and only parses/generates its own line forms;
// any other line in the snippet is preserved verbatim.

enum ShellSnippet {
    enum Shell { case fish, zsh }

    static let header = "# Managed by ConfigMate. Edit via ConfigMate's Config tab; other lines are preserved."
    static let zshReferenceLine = "[ -f ~/.config/configmate/zshrc.zsh ] && source ~/.config/configmate/zshrc.zsh # ConfigMate"

    private static func quote(_ rawValue: String, shell: Shell) -> String {
        let value = rawValue.hasPrefix("~/")
            ? "$HOME/" + rawValue.dropFirst(2) : rawValue
        // Values referencing variables ($HOME, $JAVA_HOME, ...) need
        // double quotes so the shell still expands them.
        if value.contains("$") {
            var escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "`", with: "\\`")
            // Only plain $VAR / ${VAR} references may expand; escape
            // every other $ so $(...) and ${var:-$(...)} cannot run.
            escaped = Self.escapeUnsafeDollars(escaped)
            return "\"\(escaped)\""
        }
        switch shell {
        case .fish:
            return "'" + value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'") + "'"
        case .zsh:
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    private static func escapeUnsafeDollars(_ value: String) -> String {
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let character = value[index]
            guard character == "$" else {
                result.append(character)
                index = value.index(after: index)
                continue
            }
            let rest = value[value.index(after: index)...]
            if let match = rest.range(
                of: "^\\{[A-Za-z_][A-Za-z0-9_]*\\}|^[A-Za-z_][A-Za-z0-9_]*",
                options: .regularExpression) {
                result.append("$")
                result.append(contentsOf: rest[match])
                index = value.index(
                    value.index(after: index),
                    offsetBy: rest[match].count)
            } else {
                result.append("\\$")
                index = value.index(after: index)
            }
        }
        return result
    }

    private static func unquote(_ raw: String, shell: Shell) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        // Accept hand-written unquoted values in the snippet too.
        if !trimmed.hasPrefix("'"), !trimmed.hasPrefix("\""),
           !trimmed.isEmpty, !trimmed.contains(" ") {
            return trimmed
        }
        guard trimmed.count >= 2,
              (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
                || (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
        else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        if trimmed.hasPrefix("\"") {
            return inner
                .replacingOccurrences(of: "\\$", with: "$")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\`", with: "`")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        switch shell {
        case .fish:
            return inner
                .replacingOccurrences(of: "\\'", with: "'")
                .replacingOccurrences(of: "\\\\", with: "\\")
        case .zsh:
            return inner.replacingOccurrences(of: "'\\''", with: "'")
        }
    }

    /// Lines ConfigMate generates for one field, or nil if the line is
    /// not one of ours for that field.
    private static func parseLine(
        _ line: String, shell: Shell
    ) -> (field: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        switch shell {
        case .fish:
            if trimmed.hasPrefix("set -gx ") {
                let rest = String(trimmed.dropFirst("set -gx ".count))
                let parts = rest.split(maxSplits: 1, whereSeparator: { $0 == " " })
                guard parts.count == 2 else { return nil }
                let name = String(parts[0])
                guard ["EDITOR", "PAGER", "LANG"].contains(name),
                      let value = unquote(String(parts[1]), shell: shell)
                else { return nil }
                return (name, value)
            }
            if trimmed.hasPrefix("fish_add_path ") {
                var rest = String(trimmed.dropFirst("fish_add_path ".count))
                for flag in ["--path ", "--prepend ", "--append ",
                             "--move ", "--verbose ", "-p ", "-m "] {
                    if rest.hasPrefix(flag) {
                        rest = String(rest.dropFirst(flag.count))
                    }
                }
                guard let value = unquote(rest, shell: shell) else { return nil }
                return ("path", value)
            }
            if trimmed.hasPrefix("alias ") {
                let rest = String(trimmed.dropFirst("alias ".count))
                let parts = rest.split(maxSplits: 1, whereSeparator: { $0 == " " })
                guard parts.count == 2,
                      let value = unquote(String(parts[1]), shell: shell)
                else { return nil }
                return ("alias", "\(parts[0])=\(value)")
            }
            return nil
        case .zsh:
            if trimmed.hasPrefix("export PATH=") {
                let rest = String(trimmed.dropFirst("export PATH=".count))
                // Our form: export PATH='<dir>':"$PATH"
                let suffix = ":\"$PATH\""
                guard rest.hasSuffix(suffix),
                      let value = unquote(
                        String(rest.dropLast(suffix.count)), shell: shell)
                else { return nil }
                return ("path", value)
            }
            if trimmed.hasPrefix("export ") {
                let rest = String(trimmed.dropFirst("export ".count))
                guard let eq = rest.firstIndex(of: "=") else { return nil }
                let name = String(rest[..<eq])
                guard ["EDITOR", "PAGER", "LANG"].contains(name),
                      let value = unquote(
                        String(rest[rest.index(after: eq)...]), shell: shell)
                else { return nil }
                return (name, value)
            }
            if trimmed.hasPrefix("alias ") {
                let rest = String(trimmed.dropFirst("alias ".count))
                guard let eq = rest.firstIndex(of: "="),
                      let value = unquote(
                        String(rest[rest.index(after: eq)...]), shell: shell)
                else { return nil }
                return ("alias", "\(rest[..<eq])=\(value)")
            }
            return nil
        }
    }

    private static func generateLines(
        field: String, value: String, shell: Shell
    ) -> [String] {
        switch field {
        case "EDITOR", "PAGER", "LANG":
            switch shell {
            case .fish: return ["set -gx \(field) \(quote(value, shell: shell))"]
            case .zsh: return ["export \(field)=\(quote(value, shell: shell))"]
            }
        case "path":
            let entries = value.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            switch shell {
            case .fish:
                return entries.map { "fish_add_path \(quote($0, shell: shell))" }
            case .zsh:
                // Reverse so the first listed entry ends up first in PATH.
                return entries.reversed().map {
                    "export PATH=\(quote($0, shell: shell)):\"$PATH\""
                }
            }
        case "alias":
            let entries = value.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return entries.compactMap { entry in
                guard let eq = entry.firstIndex(of: "=") else { return nil }
                let name = entry[..<eq].trimmingCharacters(in: .whitespaces)
                let command = entry[entry.index(after: eq)...]
                    .trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !command.isEmpty,
                      !name.contains(" ") else { return nil }
                switch shell {
                case .fish: return "alias \(name) \(quote(command, shell: shell))"
                case .zsh: return "alias \(name)=\(quote(command, shell: shell))"
                }
            }
        default:
            return []
        }
    }

    static func readValues(
        text: String, shell: Shell
    ) -> (values: [String: String?], readOnlyReasons: [String: String]) {
        var collected: [String: [String]] = [:]
        for line in text.components(separatedBy: "\n") {
            guard let parsed = parseLine(line, shell: shell) else { continue }
            collected[parsed.field, default: []].append(parsed.value)
        }
        var values: [String: String?] = [:]
        var readOnly: [String: String] = [:]
        for field in ["EDITOR", "PAGER", "LANG"] {
            let found = collected[field] ?? []
            if found.count > 1 {
                values[field] = .some(nil)
                readOnly[field] = "config.duplicateKey"
            } else {
                values[field] = .some(found.first)
            }
        }
        // zsh PATH lines prepend, so file order is reverse priority.
        var pathEntries = collected["path"] ?? []
        if shell == .zsh { pathEntries.reverse() }
        values["path"] = .some(
            pathEntries.isEmpty ? nil : pathEntries.joined(separator: "\n"))
        let aliases = collected["alias"] ?? []
        values["alias"] = .some(
            aliases.isEmpty ? nil : aliases.joined(separator: "\n"))
        return (values, readOnly)
    }

    static func applying(
        changes: [String: String?], to text: String, shell: Shell
    ) throws -> String {
        if let aliasChange = changes["alias"] ?? nil {
            for entry in aliasChange.split(separator: "\n") {
                let name = entry.split(separator: "=", maxSplits: 1)
                    .first.map(String.init) ?? ""
                guard name.range(
                    of: "^[A-Za-z0-9_][A-Za-z0-9_.-]*$",
                    options: .regularExpression) != nil else {
                    throw ConfigEditError.invalidValue("alias name: \(name)")
                }
            }
        }
        var lines = text.isEmpty
            ? [header]
            : text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for field in changes.keys.sorted() {
            guard let change = changes[field] else { continue }
            let firstIndex = lines.firstIndex {
                parseLine($0, shell: shell)?.field == field
            }
            lines.removeAll { parseLine($0, shell: shell)?.field == field }
            let newLines = change.map {
                generateLines(field: field, value: $0, shell: shell)
            } ?? []
            if let firstIndex {
                lines.insert(contentsOf: newLines, at: min(firstIndex, lines.count))
            } else {
                lines.append(contentsOf: newLines)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

enum FishConfig {
    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent(".config/fish/conf.d/configmate.fish")]
    }
    static func defaultCreateURL(home: URL) -> URL { candidateURLs(home: home)[0] }
    static let fields = ShellFields.make()
}

enum ZshConfig {
    static func candidateURLs(home: URL) -> [URL] {
        [home.appendingPathComponent(".config/configmate/zshrc.zsh")]
    }
    static func defaultCreateURL(home: URL) -> URL { candidateURLs(home: home)[0] }
    static let fields = ShellFields.make()
}

enum ShellFields {
    static func make() -> [ConfigFieldDefinition] {
        [
            .init(key: "EDITOR", groupZh: "环境变量", groupEn: "Environment",
                  labelZh: "EDITOR", labelEn: "EDITOR",
                  helpZh: "默认编辑器命令", helpEn: "Default editor command",
                  kind: .choiceOrText(fallback: ["hx", "nvim", "vim", "code --wait"]),
                  defaultRaw: nil),
            .init(key: "PAGER", groupZh: "环境变量", groupEn: "Environment",
                  labelZh: "PAGER", labelEn: "PAGER",
                  helpZh: "默认分页器命令", helpEn: "Default pager command",
                  kind: .choiceOrText(fallback: ["less", "bat", "more"]),
                  defaultRaw: nil),
            .init(key: "LANG", groupZh: "环境变量", groupEn: "Environment",
                  labelZh: "LANG", labelEn: "LANG",
                  helpZh: "语言区域，如 zh_CN.UTF-8", helpEn: "Locale, e.g. zh_CN.UTF-8",
                  kind: .choiceOrText(fallback: [
                      "zh_CN.UTF-8", "en_US.UTF-8", "ja_JP.UTF-8",
                  ]), defaultRaw: nil),
            .init(key: "path", groupZh: "PATH", groupEn: "PATH",
                  labelZh: "附加 PATH 目录", labelEn: "Extra PATH directories",
                  helpZh: "每行一个目录，排在前面的优先", helpEn: "One directory per line; earlier entries win",
                  kind: .textList, defaultRaw: nil),
            .init(key: "alias", groupZh: "别名", groupEn: "Aliases",
                  labelZh: "别名", labelEn: "Aliases",
                  helpZh: "每行一条，格式 名称=命令", helpEn: "One per line, as name=command",
                  kind: .textList, defaultRaw: nil),
        ]
    }
}


// MARK: - Importing existing shell settings
//
// Read-only scan of the user's own shell files for line forms that map
// exactly onto snippet fields. Candidates are copied into the draft;
// the source files are never modified.

struct ShellImportCandidate: Identifiable, Hashable, Sendable {
    let field: String
    let value: String
    let sourceName: String
    var id: String { "\(field)\u{1}\(value)" }
}

enum ShellImport {
    /// Splits a line into tokens respecting single/double quotes.
    static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for character in line {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let active = quote {
                if character == active { quote = nil }
                else { current.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == " " || character == "\t" {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func unquoted(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
            || (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    static func scan(
        text: String, shell: ShellSnippet.Shell, sourceName: String
    ) -> [ShellImportCandidate] {
        var result: [ShellImportCandidate] = []
        func add(_ field: String, _ value: String) {
            let cleaned = value.trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty else { return }
            if field == "alias" {
                let name = cleaned.split(separator: "=", maxSplits: 1)
                    .first.map(String.init) ?? ""
                guard name.range(
                    of: "^[A-Za-z0-9_][A-Za-z0-9_.-]*$",
                    options: .regularExpression) != nil else { return }
            }
            result.append(ShellImportCandidate(
                field: field, value: cleaned, sourceName: sourceName))
        }
        for rawLine in text.components(separatedBy: "\n") {
            // Only top-level lines: indented lines are inside
            // if/function/for blocks and are conditional.
            guard !rawLine.hasPrefix(" "), !rawLine.hasPrefix("\t") else { continue }
            let line = TomlDocument.stripTrailingComment(
                rawLine.trimmingCharacters(in: .whitespaces))
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            switch shell {
            case .fish:
                if line.hasPrefix("fish_add_path ") {
                    for token in tokenize(String(line.dropFirst("fish_add_path ".count)))
                    where !token.hasPrefix("-") {
                        add("path", token)
                    }
                } else if line.hasPrefix("alias ") {
                    let rest = String(line.dropFirst("alias ".count))
                    if let eq = rest.firstIndex(of: "="),
                       !rest[..<eq].contains(" ") {
                        add("alias", "\(rest[..<eq])=\(unquoted(String(rest[rest.index(after: eq)...])))")
                    } else {
                        let tokens = tokenize(rest)
                        if tokens.count >= 2 {
                            add("alias", "\(tokens[0])=\(tokens.dropFirst().joined(separator: " "))")
                        }
                    }
                } else if line.hasPrefix("set ") {
                    let tokens = tokenize(line)
                    // set -gx EDITOR hx / set -x EDITOR hx
                    if tokens.count >= 4, tokens[1].hasPrefix("-"),
                       tokens[1].contains("x"),
                       ["EDITOR", "PAGER", "LANG"].contains(tokens[2]) {
                        add(tokens[2], tokens.dropFirst(3).joined(separator: " "))
                    }
                }
            case .zsh:
                if line.hasPrefix("alias ") {
                    let rest = String(line.dropFirst("alias ".count))
                    if let eq = rest.firstIndex(of: "="),
                       !rest[..<eq].contains(" ") {
                        add("alias", "\(rest[..<eq])=\(unquoted(String(rest[rest.index(after: eq)...])))")
                    }
                } else {
                    var rest = line
                    if rest.hasPrefix("export ") {
                        rest = String(rest.dropFirst("export ".count))
                    }
                    guard let eq = rest.firstIndex(of: "=") else { continue }
                    let name = String(rest[..<eq])
                    let value = unquoted(String(rest[rest.index(after: eq)...]))
                    if name == "PATH" {
                        for segment in value.split(separator: ":") {
                            let entry = String(segment)
                            if entry != "$PATH", entry != "${PATH}" {
                                add("path", entry)
                            }
                        }
                    } else if ["EDITOR", "PAGER", "LANG"].contains(name) {
                        add(name, value)
                    }
                }
            }
        }
        return result
    }
}

// MARK: - Tool registry

/// A tool with a curated GUI panel. Adding a tool means adding a case
/// here plus its field definitions; the view and view model are shared.
enum ConfigTool: String, CaseIterable, Identifiable, Sendable {
    case ghostty
    case helix
    case npm
    case go
    case kitty
    case fish
    case zsh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ghostty: return "Ghostty"
        case .helix: return "Helix"
        case .npm: return "npm"
        case .go: return "Go"
        case .kitty: return "kitty"
        case .fish: return "fish"
        case .zsh: return "zsh"
        }
    }

    var fields: [ConfigFieldDefinition] {
        switch self {
        case .ghostty: return GhosttyConfig.fields
        case .helix: return HelixConfig.fields
        case .npm: return NpmConfig.fields
        case .go: return GoConfig.fields
        case .kitty: return KittyConfig.fields
        case .fish: return FishConfig.fields
        case .zsh: return ZshConfig.fields
        }
    }

    var savedStatusKey: String {
        switch self {
        case .ghostty: return "config.savedGhostty"
        case .helix: return "config.savedHelix"
        case .npm: return "config.savedNpm"
        case .go: return "config.savedGo"
        case .kitty: return "config.savedKitty"
        case .fish: return "config.savedFish"
        case .zsh: return "config.savedZsh"
        }
    }

    var keyValueSeparator: String { self == .ghostty ? " = " : "=" }

    /// Optional note shown under the file path (L10n key).
    var noteKey: String? {
        switch self {
        case .npm: return "config.npmNote"
        case .go: return "config.goNote"
        case .kitty: return "config.kittyNote"
        case .fish: return "config.fishNote"
        case .zsh: return "config.zshNote"
        case .ghostty, .helix: return nil
        }
    }

    func candidateURLs(home: URL) -> [URL] {
        switch self {
        case .ghostty: return GhosttyConfig.candidateURLs(home: home)
        case .helix: return HelixConfig.candidateURLs(home: home)
        case .npm: return NpmConfig.candidateURLs(home: home)
        case .go: return GoConfig.candidateURLs(home: home)
        case .kitty: return KittyConfig.candidateURLs(home: home)
        case .fish: return FishConfig.candidateURLs(home: home)
        case .zsh: return ZshConfig.candidateURLs(home: home)
        }
    }

    func defaultCreateURL(home: URL) -> URL {
        switch self {
        case .ghostty: return GhosttyConfig.defaultCreateURL(home: home)
        case .helix: return HelixConfig.defaultCreateURL(home: home)
        case .npm: return NpmConfig.defaultCreateURL(home: home)
        case .go: return GoConfig.defaultCreateURL(home: home)
        case .kitty: return KittyConfig.defaultCreateURL(home: home)
        case .fish: return FishConfig.defaultCreateURL(home: home)
        case .zsh: return ZshConfig.defaultCreateURL(home: home)
        }
    }

    /// Reads current values; fields that cannot be modeled exactly are
    /// returned in the read-only set with a reason key.
    func readValues(
        text: String
    ) -> (values: [String: String?], readOnlyReasons: [String: String]) {
        if self == .fish { return ShellSnippet.readValues(text: text, shell: .fish) }
        if self == .zsh { return ShellSnippet.readValues(text: text, shell: .zsh) }
        var values: [String: String?] = [:]
        var readOnly: [String: String] = [:]
        switch self {
        case .ghostty, .npm, .go, .kitty:
            let document = KeyValueDocument(
                text: text, separator: keyValueSeparator,
                spaceSeparated: self == .kitty,
                extraCommentPrefixes: self == .npm ? [";"] : [])
            for field in fields {
                let isList: Bool = {
                    switch field.kind {
                    case .textList, .keybindList: return true
                    default: return false
                    }
                }()
                if isList {
                    let entries = document.values(forKey: field.key)
                    values[field.key] = .some(
                        entries.isEmpty ? nil : entries.joined(separator: "\n"))
                    continue
                }
                do {
                    var value = try document.value(forKey: field.key)
                    if self == .go, let raw = value, raw.count >= 2,
                       raw.hasPrefix("'"), raw.hasSuffix("'") {
                        value = String(raw.dropFirst().dropLast())
                    }
                    values[field.key] = .some(value)
                } catch { readOnly[field.key] = "config.duplicateKey" }
            }
        case .fish, .zsh:
            break // handled above
        case .helix:
            let document = TomlDocument(text: text)
            let unsupported = document.unsupportedFieldKeys(fields: fields)
            for field in fields {
                if unsupported.contains(field.key) {
                    values[field.key] = .some(nil)
                    readOnly[field.key] = "config.unsupportedValue"
                    continue
                }
                do { values[field.key] = .some(try document.value(for: field)) }
                catch ConfigEditError.unsupportedValue {
                    readOnly[field.key] = "config.unsupportedValue"
                } catch {
                    readOnly[field.key] = "config.duplicateKey"
                }
            }
        }
        return (values, readOnly)
    }

    /// Theme names installed on this machine, for the theme picker.
    /// Falls back to the field's curated list when nothing is found.
    func themeOptions(home: URL) -> [String] {
        let directories: [(URL, stripExtension: Bool)]
        switch self {
        case .ghostty:
            directories = [
                (URL(fileURLWithPath:
                    "/Applications/Ghostty.app/Contents/Resources/ghostty/themes"), false),
                (home.appendingPathComponent(".config/ghostty/themes"), false),
                (home.appendingPathComponent(
                    "Library/Application Support/com.mitchellh.ghostty/themes"), false),
            ]
        case .npm, .go, .kitty, .fish, .zsh:
            directories = []
        case .helix:
            directories = [
                (home.appendingPathComponent(".config/helix/themes"), true),
                (home.appendingPathComponent(".config/helix/runtime/themes"), true),
                (URL(fileURLWithPath: "/opt/local/share/helix/runtime/themes"), true),
                (URL(fileURLWithPath: "/opt/homebrew/share/helix/runtime/themes"), true),
                (URL(fileURLWithPath: "/usr/local/share/helix/runtime/themes"), true),
            ]
        }
        var names = Set<String>()
        for (directory, strip) in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            for entry in entries {
                var name = entry.lastPathComponent
                if name.hasPrefix(".") || name == "README.md" { continue }
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(
                    atPath: entry.path, isDirectory: &isDirectory)
                if isDirectory.boolValue { continue }
                if name.contains("\n") { continue }
                if strip {
                    guard name.hasSuffix(".toml") else { continue }
                    name = String(name.dropLast(".toml".count))
                }
                names.insert(name)
            }
        }
        if self == .ghostty || self == .helix {
            for field in fields {
                if case .choiceOrText(let fallback) = field.kind {
                    names.formUnion(fallback)
                    break
                }
            }
        }
        return names.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    /// Engine-level value validation so invalid input never reaches disk.
    func validate(changes: [String: String?]) throws {
        let byKey = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0) })
        for (key, change) in changes {
            guard let field = byKey[key], let value = change else { continue }
            switch field.kind {
            case .number(let range, _, _):
                guard let number = Double(value), range.contains(number) else {
                    throw ConfigEditError.invalidValue(key)
                }
            case .textList, .keybindList:
                break // entries are line-based by construction
            case .toggle, .choice, .text, .choiceOrText:
                guard !value.contains("\n") else {
                    throw ConfigEditError.invalidValue(key)
                }
                if key == "editor.rulers" {
                    guard value.range(
                        of: "^\\[\\s*\\d+(\\s*,\\s*\\d+)*\\s*\\]$|^\\[\\s*\\]$",
                        options: .regularExpression) != nil else {
                        throw ConfigEditError.invalidValue(key)
                    }
                }
            }
        }
    }

    func applying(changes: [String: String?], to text: String) throws -> String {
        try validate(changes: changes)
        var changes = changes
        if self == .go {
            for (key, change) in changes {
                if let value = change,
                   value.contains(" ") || value.contains("#") {
                    changes[key] = .some("'\(value)'")
                }
            }
        }
        if self == .fish {
            return try ShellSnippet.applying(changes: changes, to: text, shell: .fish)
        }
        if self == .zsh {
            return try ShellSnippet.applying(changes: changes, to: text, shell: .zsh)
        }
        switch self {
        case .ghostty, .npm, .go, .kitty:
            let listKeys = Set(fields.compactMap { field -> String? in
                switch field.kind {
                case .textList, .keybindList: return field.key
                default: return nil
                }
            })
            return try KeyValueDocument(
                text: text, separator: keyValueSeparator,
                spaceSeparated: self == .kitty,
                extraCommentPrefixes: self == .npm ? [";"] : [])
                .applying(changes: changes, listKeys: listKeys).text
        case .fish, .zsh:
            return text // handled above
        case .helix:
            return try TomlDocument(text: text)
                .applying(fields: fields, changes: changes).text
        }
    }
}

// MARK: - Keybind recording format

enum KeybindFormat {
    /// Formats a captured key event as a Ghostty/kitty trigger string,
    /// e.g. "cmd+shift+d". Modifier flags use NSEvent raw values so this
    /// stays testable without AppKit.
    static func format(
        modifierFlagsRawValue: UInt, keyCode: UInt16,
        charactersIgnoringModifiers: String?
    ) -> String? {
        // NSEvent.ModifierFlags raw values.
        let shift: UInt = 1 << 17
        let control: UInt = 1 << 18
        let option: UInt = 1 << 19
        let command: UInt = 1 << 20
        var parts: [String] = []
        if modifierFlagsRawValue & control != 0 { parts.append("ctrl") }
        if modifierFlagsRawValue & option != 0 { parts.append("alt") }
        if modifierFlagsRawValue & shift != 0 { parts.append("shift") }
        if modifierFlagsRawValue & command != 0 { parts.append("cmd") }

        let specialKeys: [UInt16: String] = [
            36: "enter", 76: "enter", 48: "tab", 49: "space", 51: "backspace",
            53: "escape", 117: "delete",
            123: "left", 124: "right", 125: "down", 126: "up",
            115: "home", 119: "end", 116: "page_up", 121: "page_down",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5",
            97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
            103: "f11", 111: "f12",
        ]
        let key: String
        if let special = specialKeys[keyCode] {
            key = special
        } else if let characters = charactersIgnoringModifiers,
                  let first = characters.first,
                  !first.isWhitespace, first.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0)
                  }) {
            key = first == "+" ? "plus" : String(first).lowercased()
        } else {
            return nil
        }
        parts.append(key)
        return parts.joined(separator: "+")
    }
}
