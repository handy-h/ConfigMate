import Foundation

enum LanguagePreference: String, CaseIterable, Sendable {
    case auto
    case zhHans = "zh-Hans"
    case en
}

/// Bilingual UI strings (Simplified Chinese / English). A manual preference
/// overrides the system language and takes effect immediately at runtime.
enum L10n {
    static func isChinese(_ preference: LanguagePreference) -> Bool {
        switch preference {
        case .zhHans: return true
        case .en: return false
        case .auto:
            // Do not let one unsupported first preference hide a later
            // supported language. Traditional Chinese is not presented as
            // Simplified Chinese; until a Traditional table exists it falls
            // back to English.
            for raw in Locale.preferredLanguages {
                let language = raw.replacingOccurrences(of: "_", with: "-").lowercased()
                if language.hasPrefix("en") { return false }
                if language.hasPrefix("zh") {
                    let traditional = language.contains("hant")
                        || language.contains("-tw") || language.contains("-hk")
                        || language.contains("-mo")
                    return !traditional
                }
            }
            return false
        }
    }

    static func locale(_ preference: LanguagePreference) -> Locale {
        Locale(identifier: isChinese(preference) ? "zh_Hans" : "en_US")
    }

    static func hasKey(_ key: String) -> Bool { table[key] != nil }

    static func t(_ key: String, _ preference: LanguagePreference) -> String {
        guard let entry = table[key] else { return key }
        return isChinese(preference) ? entry.zh : entry.en
    }

    static func localizedTextOrKey(_ key: String, _ preference: LanguagePreference) -> String {
        if hasKey(key) { return t(key, preference) }
        if let translationKey = scannerIssueReasons[key] { return t(translationKey, preference) }
        for (reason, translationKey) in scannerIssueReasons {
            let suffix = ": \(reason)"
            if key.hasSuffix(suffix) {
                return String(key.dropLast(suffix.count)) + ": " + t(translationKey, preference)
            }
        }
        return key
    }

    private static let scannerIssueReasons: [String: String] = [
        "invalid relative path": "issue.invalidPath",
        "invalid catalog path": "issue.invalidPath",
        "invalid archive-relative path": "issue.invalidPath",
        "not found or unreadable": "issue.unreadable",
        "cannot read file metadata": "issue.metadata",
        "cannot read snapshot metadata": "issue.metadata",
        "cannot read snapshot entry metadata": "issue.metadata",
        "cannot confirm regular-file metadata": "issue.metadata",
        "sensitive path": "issue.sensitive",
        "real path is outside home or sensitive": "issue.sensitive",
        "unsafe Rime real path": "issue.sensitive",
        "unsafe directory real path": "issue.sensitive",
        "top-level symbolic link is not followed": "issue.symlink",
        "symbolic link is not followed": "issue.symlink",
        "snapshot symbolic link is not followed": "issue.symlink",
        "Rime directory is symbolic or not a directory": "issue.symlink",
        "not a regular file or directory": "issue.specialFile",
        "not a regular file or is a symbolic link": "issue.specialFile",
        "snapshot entry is not a regular file": "issue.specialFile",
        "special file is not read": "issue.specialFile",
        "path is outside home": "customOutsideHome",
        "Rime sync_dir/installation_id is outside the allowed home boundary": "customOutsideHome",
        "missing or invalid safe sync configuration": "rimeNoSyncConfig",
        "snapshot is missing, symbolic, or not a real directory": "rimeSnapshotMissing",
        "snapshot subdirectory is not part of the file-only snapshot": "issue.snapshotLayout",
        "directory is not readable": "issue.unreadable",
        "excluded cache, history, or temporary content": "issue.excluded",
        "excluded history or temporary file": "issue.excluded",
        "credential-capable text file exceeds the inspection limit": "issue.credentialTooLarge",
        "private key PEM content is never backed up": "issue.privateKey",
    ]

    /// UI-language errors rather than process-locale errors wherever a stable
    /// error code or ConfigMate message is available. The original detail is
    /// retained as a fallback so diagnostics are never discarded.
    static func errorDescription(_ error: Error, _ preference: LanguagePreference) -> String {
        if error is CancellationError { return t("operationCancelled", preference) }

        if let stateError = error as? StateStoreError {
            switch stateError {
            case .readFailed(let path, let underlying):
                return "\(t("stateReadFailed", preference)): \(path)\n\(underlying.localizedDescription)"
            case .corrupted(let path, let quarantinedPath, let reason):
                if let quarantinedPath {
                    return "\(t("stateCorruptedQuarantined", preference))\n\(path)\n\(quarantinedPath)\n\(reason)"
                }
                return "\(t("stateCorruptedBlocked", preference))\n\(path)\n\(reason)"
            case .writeBlocked(let path):
                return "\(t("stateWriteBlocked", preference))\n\(path)"
            }
        }

        let text = error.localizedDescription
        let exactMessages = [
            "Nothing selected to back up.": "error.nothingSelected",
            "Backup zip was not created.": "error.zipNotCreated",
            "Backup zip was not created as a regular file.": "error.zipNotCreated",
            "Empty path in backup manifest.": "error.emptyManifestPath",
            "Empty or invalid path in backup manifest.": "error.emptyManifestPath",
            "NUL is not allowed in backup paths.": "error.invalidArchivePath",
            "Backup destination is inside the Rime snapshot directory.": "error.destinationInsideSource",
            "Invalid process timeout.": "error.process",
            "Operation cancelled.": "operationCancelled",
            "The operation was cancelled.": "operationCancelled",
        ]
        if let key = exactMessages[text] { return t(key, preference) }

        let dynamicPrefixes: [(String, String)] = [
            ("Absolute path is not allowed in backup manifest:", "error.absoluteManifestPath"),
            ("Absolute path is not allowed:", "error.absoluteManifestPath"),
            ("Path traversal is not allowed in backup manifest:", "error.pathTraversal"),
            ("Path traversal is not allowed:", "error.pathTraversal"),
            ("Path escapes its destination directory:", "error.pathEscapes"),
            ("Path escapes its destination:", "error.pathEscapes"),
            ("Destination parent symlink escapes its root:", "error.pathEscapes"),
            ("Destination symlink escapes its root:", "error.pathEscapes"),
            ("Empty path component is not allowed:", "error.invalidArchivePath"),
            ("Ambiguous path is not allowed:", "error.invalidArchivePath"),
            ("Duplicate or case-conflicting", "error.duplicatePaths"),
            ("A file is also used as a parent directory", "error.invalidArchivePath"),
            ("Item id must be one path component:", "error.invalidItem"),
            ("Negative source file size:", "error.invalidArchivePath"),
            ("Rime snapshot paths must be flat:", "error.invalidArchivePath"),
            ("Directory changed after scanning; scan again:", "error.sourceChanged"),
            ("Source path changed after scanning; scan again:", "error.sourceChanged"),
            ("File changed after scanning; scan again before backing up:", "error.sourceChanged"),
            ("File changed while it was being read:", "error.sourceChanged"),
            ("Sensitive source is not backed up:", "error.sensitiveSource"),
            ("Source contains a symbolic link after scanning:", "error.symlinkSource"),
            ("Source is no longer a regular file:", "error.regularFile"),
            ("Source file is too large:", "error.sourceTooLarge"),
            ("Backup destination is inside a selected source directory:", "error.destinationInsideSource"),
            ("Unable to read source without following symlinks:", "error.noPermission"),
            ("Unable to create staging file:", "error.noPermission"),
            ("Unable to create protected file:", "error.noPermission"),
            ("Unable to inspect ", "error.inspectFailed"),
            ("Unable to set permissions on ", "error.noPermission"),
            ("Unable to remove previous restore temporary directory:", "restoreCleanupFailed"),
        ]
        for (prefix, key) in dynamicPrefixes where text.hasPrefix(prefix) {
            let detail = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return "\(t(key, preference)): \(detail)"
        }

        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            let cocoaKeys = [
                // NSFileNoSuchFileError and NSFileReadNoSuchFileError share
                // code 4, so include that code only once in this literal.
                NSFileNoSuchFileError: "error.fileMissing",
                NSFileReadNoPermissionError: "error.noPermission",
                NSFileWriteNoPermissionError: "error.noPermission",
                NSFileWriteOutOfSpaceError: "error.outOfSpace",
                NSFileWriteFileExistsError: "error.fileExists",
            ]
            if let key = cocoaKeys[nsError.code] {
                return "\(t(key, preference))\n\(text)"
            }
        }
        if text.hasPrefix("/") && text.contains(" failed (") {
            return "\(t("error.process", preference))\n\(text)"
        }
        return text
    }

    private static let table: [String: (zh: String, en: String)] = [
        "appName": ("配置管家", "ConfigMate"),
        "tab.backup": ("备份", "Backup"),
        "tab.restore": ("还原", "Restore"),
        "tab.configure": ("配置", "Configure"),
        "config.file": ("配置文件", "Config file"),
        "config.willCreate": ("文件不存在，保存时创建", "File does not exist; created on save"),
        "config.multipleFiles": ("检测到多份 Ghostty 配置，后加载的文件优先；当前只编辑所选文件。", "Multiple Ghostty config files found; later files win. Only the selected file is edited."),
        "config.unset": ("未设置", "Unset"),
        "config.default": ("默认", "default"),
        "config.explicit": ("已设置", "Set"),
        "config.modified": ("已修改，待保存", "Modified, not saved"),
        "config.duplicateKey": ("文件中重复出现，只读", "Duplicated in file, read-only"),
        "config.resetDefault": ("恢复默认（删除该行）", "Reset to default (remove line)"),
        "config.openFile": ("打开原文件", "Open File"),
        "config.rollback": ("恢复上次修改", "Undo Last Save"),
        "config.discard": ("放弃修改", "Discard"),
        "config.viewDiff": ("查看 diff", "View Diff"),
        "config.save": ("保存", "Save"),
        "config.savedGhostty": ("已保存。Ghostty 中按 ⌘⇧, 重新加载配置。", "Saved. Press ⌘⇧, in Ghostty to reload."),
        "config.rolledBack": ("已恢复到上次修改前。Ghostty 中按 ⌘⇧, 重新加载配置。", "Restored to before the last save. Press ⌘⇧, in Ghostty to reload."),
        "config.externalChange": ("文件已被外部修改，已重新加载，未保存本次修改。", "The file changed externally; reloaded without saving."),
        "config.savedHelix": ("已保存。Helix 中执行 :config-reload 重新加载，或重启 Helix。", "Saved. Run :config-reload in Helix, or restart Helix."),
        "config.unsupportedValue": ("现有写法不支持图形化编辑，只读", "Existing form is not supported for GUI editing, read-only"),
        "config.discardMessage": ("当前工具有未保存的修改，切换工具将放弃这些修改。", "The current tool has unsaved changes; switching tools discards them."),
        "config.addItem": ("添加", "Add"),
        "config.removeItem": ("移除", "Remove"),
        "config.themeSearch": ("搜索主题", "Search themes"),
        "config.chooseTheme": ("选择主题", "Choose theme"),
        "config.savedNpm": ("已保存。重新运行 npm 命令即生效。", "Saved. New npm commands pick it up."),
        "config.savedGo": ("已保存。重新运行 go 命令即生效；shell 环境变量会覆盖配置文件值。", "Saved. New go commands pick it up; shell environment variables override the file."),
        "config.npmNote": ("凭据行（如 _authToken）不在此显示或编辑，保存时原样保留。", "Credential lines (e.g. _authToken) are not shown or edited here and are preserved on save."),
        "config.goNote": ("这里编辑配置文件值；shell 环境变量会覆盖它。", "Editing the config file values; shell environment variables override them."),
        "config.searchOptions": ("搜索", "Search"),
        "config.chooseOption": ("选择", "Choose"),
        "config.savedKitty": ("已保存。在 kitty 中按 ctrl+shift+f5 重新加载配置。", "Saved. Press ctrl+shift+f5 in kitty to reload."),
        "config.kittyNote": ("只编辑 kitty.conf 本身；include 的文件和 map 快捷键不在此编辑。", "Only kitty.conf itself is edited; included files and map keybindings are left alone."),
        "config.savedFish": ("已保存。新开 fish 会话生效。", "Saved. New fish sessions pick it up."),
        "config.savedZsh": ("已保存。新开 zsh 会话生效。", "Saved. New zsh sessions pick it up."),
        "config.fishNote": ("托管片段位于 conf.d，在 config.fish 之前加载；你的 config.fish 可以覆盖这里的值。", "Managed snippet in conf.d, loaded before config.fish; your config.fish can override these values."),
        "config.zshNote": ("托管片段为独立文件，由 .zshrc 末尾的引用行加载；不改动你 .zshrc 的其他内容。", "Managed snippet in its own file, loaded by a reference line at the end of .zshrc; the rest of .zshrc is untouched."),
        "config.zshReferenceMissing": ("~/.zshrc 还没有引用托管片段，保存的值不会生效。", "~/.zshrc does not reference the snippet yet; saved values will not take effect."),
        "config.zshAddReference": ("添加引用行", "Add reference line"),
        "config.zshReferenceAdded": ("已在 ~/.zshrc 末尾添加引用行（原文件已备份）。", "Reference line added to ~/.zshrc (original backed up)."),
        "config.importTitle": ("已有设置", "Existing settings"),
        "config.importNote": ("在你的 shell 文件中找到以下设置。勾选后复制到托管片段（原文件不动），再查看 diff 保存。", "Found in your shell files. Select to copy into the managed snippet (originals untouched), then review the diff and save."),
        "config.importButton": ("导入所选", "Import selected"),
        "config.importStaged": ("已加入草稿，查看 diff 后保存。", "Added to the draft; review the diff and save."),
        "config.selectAll": ("全选", "Select all"),
        "config.selectNone": ("取消全选", "Select none"),
        "config.keybindKeys": ("按键", "Keys"),
        "config.keybindAction": ("动作", "Action"),
        "config.recordKeys": ("录制按键", "Record keys"),
        "config.pressKeys": ("按下按键…", "Press keys…"),
        "config.rollbackMessage": ("将用上次保存前的备份覆盖当前文件；当前文件会先备份，可再次恢复。未保存的修改会被丢弃。", "The backup from before the last save will overwrite the current file; the current file is backed up first. Unsaved changes will be discarded."),
        "config.ghosttyIncludeNote": ("此文件包含 config-file 引入的其他文件，后加载的值可能覆盖这里的设置。", "This file includes others via config-file; later-loaded values may override these settings."),
        "settings": ("设置", "Settings"),
        "language": ("界面语言", "Interface Language"),
        "language.auto": ("跟随系统", "Follow System"),
        "language.zh": ("简体中文", "Simplified Chinese"),
        "language.en": ("English", "English"),

        "cat.input": ("输入法", "Input Method"),
        "cat.shell": ("Shell", "Shell"),
        "cat.terminal": ("终端", "Terminal"),
        "cat.editor": ("编辑器", "Editors"),
        "cat.dev": ("开发工具", "Development"),
        "cat.env": ("环境变量", "Environment"),
        "cat.tools": ("其他工具", "Other Tools"),
        "cat.custom": ("自定义", "Custom"),

        "item.rime": ("Rime（鼠须管）", "Rime (Squirrel)"),
        "item.go-env": ("Go 环境 (go env)", "Go Environment (go env)"),
        "item.cargo": ("Cargo 配置", "Cargo Configuration"),

        "searchPlaceholder": ("搜索名称或路径，如 fish", "Search name or path, e.g. fish"),
        "noSearchResults": ("没有符合搜索的项目。", "No items match your search."),
        "directoriesCount": ("个目录", "folders"),
        "redactedBadge": ("含凭据，已脱敏备份", "Credentials redacted"),
        "redactedRestoreNote": ("以下文件以脱敏形式还原（凭据为占位符），请重新登录或补填 token/密码：",
                                 "These files were restored with credentials redacted (placeholder values); sign in again or refill the token/password:"),
        "envReportNote": ("此备份含 environment-report.txt（系统路径与 launchctl 变量清单），仅供核对，不会自动还原；shell 变量已随 zsh / fish / bash 项目备份。",
                          "This backup contains environment-report.txt (system PATH and launchctl variables) for reference only; it is not restored automatically. Shell variables are backed up with the zsh / fish / bash items."),
        "rescan": ("重新扫描", "Rescan"),
        "selectAll": ("全选", "Select All"),
        "selectNone": ("全不选", "Select None"),
        "addCustom": ("添加自定义…", "Add Custom…"),
        "removeCustom": ("移除", "Remove"),
        "scanning": ("正在扫描…", "Scanning…"),
        "noItems": ("没有扫描到可备份的配置。", "No backup-able configs found."),
        "filesCount": ("个文件", "files"),
        "itemsCount": ("个项目", "items"),
        "modified": ("修改于", "Modified"),
        "emptyDir": ("空目录", "Empty"),
        "changed": ("自上次备份后有变化", "Changed since last backup"),
        "unchanged": ("未变化", "Unchanged"),
        "neverBackedUp": ("从未备份", "Never backed up"),
        "unavailable": ("不可用", "Unavailable"),
        "largeItem": ("大型项目：新发现时默认不勾选", "Large item: not selected automatically when first found"),
        "rimeNoSyncConfig": ("未找到同步设置（installation.yaml 缺少 sync_dir / installation_id）",
                             "No sync setup found (installation.yaml lacks sync_dir / installation_id)"),
        "rimeSnapshotMissing": ("同步快照目录不存在，请先在鼠须管菜单执行一次同步",
                                "Sync snapshot folder missing — run sync once from the Squirrel menu"),
        "customMissing": ("路径已不存在", "Path no longer exists"),
        "rimeStale": ("同步快照比本地配置旧，建议先在鼠须管菜单执行同步再备份",
                      "Sync snapshot is older than local config — run Rime sync before backing up"),
        "rimeStaleTitle": ("Rime 快照可能不是最新", "Rime snapshot may be outdated"),
        "rimeStaleMessage": ("同步快照比本地 *.custom.yaml 旧，词库可能不是最新。仍要继续备份吗？",
                             "The sync snapshot is older than your local *.custom.yaml files, so the lexicon may not be current. Back up anyway?"),
        "continueAnyway": ("仍要备份", "Back Up Anyway"),

        "destination": ("备份目录", "Backup Folder"),
        "choose": ("选择…", "Choose…"),
        "notChosen": ("尚未选择", "Not chosen"),
        "startBackup": ("开始备份", "Back Up"),
        "backingUp": ("正在备份…", "Backing up…"),
        "selectedSummary": ("已选", "Selected"),
        "backupSuccess": ("备份完成", "Backup complete"),
        "backupFailed": ("备份失败", "Backup failed"),
        "backupSuccessHashesFailed": ("备份已完成，但变更记录保存失败", "Backup completed, but change history could not be saved"),
        "destinationMissing": ("备份目录不存在或已不可用，请重新选择。", "The backup folder is missing or unavailable. Choose it again."),

        "chooseZip": ("选择备份 zip…", "Choose Backup Zip…"),
        "clearRestore": ("清除所选 zip", "Clear Selected Zip"),
        "noZipChosen": ("尚未选择备份文件", "No backup file chosen"),
        "backupInfo": ("备份信息", "Backup Info"),
        "fromMachine": ("来源机器", "From"),
        "createdAt": ("备份时间", "Created"),
        "startRestore": ("开始还原", "Restore"),
        "restoring": ("正在还原…", "Restoring…"),
        "confirmRestoreTitle": ("确认破坏性还原？", "Confirm destructive restore?"),
        "confirmRestoreMessage": ("同名现有配置会被覆盖；覆盖前会自动另存到 PreRestore 目录。",
                                  "Existing files with the same paths will be overwritten; they are first saved to the PreRestore folder."),
        "restoreMergeSemantics": ("这是合并还原，不是镜像：zip 中未包含的现有文件会保留并可能继续生效。",
                                  "This is a merge, not a mirror: existing files absent from the zip remain and may still take effect."),
        "restoreDestructiveWarning": ("此操作会修改配置且可能无法完整撤销，请核对 zip 和覆盖范围。",
                                      "This modifies configurations and may not be fully reversible. Check the zip and overwrite scope."),
        "restoreZip": ("备份 zip", "Backup zip"),
        "restoreScope": ("覆盖范围", "Restore scope"),
        "restoreSessionChanged": ("备份会话已变化，请重新核对后再确认。", "The backup session changed. Review it again before confirming."),
        "rimeRestoreTargetMissing": ("Rime 词库无法写回：本机尚未配置同步目录。请先在鼠须管中配置同步；相关文件会被明确列为跳过。",
                                     "The Rime lexicon cannot be written back because no sync folder is configured. Configure Squirrel sync first; affected files will be listed as skipped."),
        "restoreSuccess": ("还原完成", "Restore complete"),
        "restorePartial": ("还原部分完成", "Restore partially completed"),
        "restoreNothing": ("未还原任何文件或目录", "No files or folders were restored"),
        "restoreFailed": ("还原失败", "Restore failed"),
        "restoredFiles": ("已还原文件", "Files restored"),
        "restoredDirectories": ("已还原目录", "Folders restored"),
        "skippedFiles": ("跳过（未写回）", "Skipped (not written back)"),
        "skippedReasons": ("跳过原因", "Skip reasons"),
        "preRestoreSaved": ("原配置已另存到", "Previous configs saved to"),
        "restoreCleanupFailed": ("还原临时目录清理失败", "Could not clean the restore temporary folder"),
        "rimeRestorePrompt": ("Rime 已还原：请在鼠须管菜单执行「重新部署」，再执行一次同步以导入词库。",
                              "Rime restored: choose Redeploy in the Squirrel menu, then run sync once to import the lexicon."),

        "operationInProgress": ("操作尚未结束", "Operation still in progress"),
        "busyExitMessage": ("为避免配置损坏，忙碌时不能退出或关闭窗口。请先取消当前操作并等待它安全停止。",
                            "To avoid damaged configs, ConfigMate cannot quit or close while busy. Cancel the operation and wait for it to stop safely."),
        "cancelOperation": ("取消操作", "Cancel Operation"),
        "cancelling": ("正在安全取消，请稍候…", "Cancelling safely…"),
        "operationCancelled": ("操作已取消", "Operation cancelled"),
        "stage.scan": ("正在扫描、检查安全性并计算哈希；可取消。", "Scanning, checking safety, and calculating hashes; cancellation is available."),
        "stage.backup": ("正在生成备份 zip；可取消。", "Creating the backup zip; cancellation is available."),
        "stage.backupHashes": ("zip 已生成，正在保存变更记录。", "The zip is ready; saving change history."),
        "stage.restoreInspect": ("正在校验并解压所选 zip；开始后可取消。", "Validating and extracting the selected zip; cancellation is available."),
        "stage.restore": ("正在合并还原并保存原配置；可取消。", "Merging files and preserving previous configs; cancellation is available."),
        "stage.customValidate": ("正在后台检查自定义路径的安全性、重叠和敏感文件；可取消。", "Validating path safety, overlap, and sensitive files in the background; cancellation is available."),
        "stage.customSave": ("正在保存自定义项目。", "Saving custom items."),

        "cancel": ("取消", "Cancel"),
        "ok": ("好", "OK"),
        "error": ("出错", "Error"),
        "customOutsideHome": ("只能添加家目录内的文件或目录，且符号链接不能指向家目录外。", "Only files inside your home folder can be added; symlinks must not point outside it."),
        "customSensitive": ("该路径包含敏感文件、密钥或符号链接风险，已拒绝添加。", "This path contains sensitive files, keys, or a symlink risk and was refused."),
        "customAlreadyAdded": ("该路径已经在列表中。", "This path is already in the list."),
        "customRoot": ("不能添加整个家目录、系统根目录或 Library 等高风险根目录。", "The home folder, system root, Library, and other high-risk roots cannot be added."),
        "customOverlap": ("该路径与内置项目或已有自定义项目重叠，请改用不重叠的具体路径。", "This path overlaps a built-in or existing custom item. Choose a more specific, non-overlapping path."),
        "customUnreadable": ("无法完整检查该路径，出于安全考虑未添加。", "The path could not be fully inspected and was not added for safety."),
        "customSaveFailed": ("自定义项目保存失败，已恢复原列表", "Could not save custom items; the previous list was restored"),
        "stateWarning": ("状态文件需要处理", "State file attention required"),
        "stateReadFailed": ("无法读取状态文件", "Could not read the state file"),
        "stateCorruptedQuarantined": ("状态文件无效，已隔离保留而没有静默清零。原文件和隔离副本：", "Invalid state was quarantined instead of being silently reset. Original and quarantined copy:"),
        "stateCorruptedBlocked": ("状态文件无效且无法隔离。为防止覆盖原始数据，已阻止写入该文件：", "Invalid state could not be quarantined. Writes are blocked to preserve the original data:"),
        "stateWriteBlocked": ("原始状态尚未安全隔离，已阻止覆盖：", "The original state has not been preserved safely; overwriting is blocked:"),

        "accessibility.backupToggle": ("备份项目选择", "Backup item selection"),
        "accessibility.restoreToggle": ("还原项目选择", "Restore item selection"),

        "issue.invalidPath": ("路径无效", "Invalid path"),
        "issue.unreadable": ("不存在或无法读取", "Missing or unreadable"),
        "issue.metadata": ("无法读取文件元数据", "Could not read file metadata"),
        "issue.sensitive": ("敏感路径或真实路径超出安全边界", "Sensitive path or real path outside the safety boundary"),
        "issue.symlink": ("不跟随符号链接", "Symbolic links are not followed"),
        "issue.specialFile": ("不是可备份的普通文件或目录", "Not a backup-able regular file or folder"),
        "issue.snapshotLayout": ("Rime 快照只接受顶层普通文件", "The Rime snapshot accepts only top-level regular files"),
        "issue.excluded": ("已排除缓存、历史或临时内容", "Excluded cache, history, or temporary content"),
        "issue.credentialTooLarge": ("可能含凭据的文本超过安全检查上限，未备份", "Credential-capable text exceeds the safety inspection limit and was not backed up"),
        "issue.privateKey": ("检测到 PEM 私钥内容，永不备份", "PEM private-key content detected; never backed up"),

        "size.bytes": ("字节", "bytes"),
        "size.kb": ("KB", "KB"),
        "size.mb": ("MB", "MB"),
        "size.gb": ("GB", "GB"),
        "size.tb": ("TB", "TB"),

        "error.nothingSelected": ("没有选中可备份的内容。", "Nothing selected to back up."),
        "error.zipNotCreated": ("备份 zip 未生成。", "The backup zip was not created."),
        "error.emptyManifestPath": ("备份清单包含空路径。", "The backup manifest contains an empty path."),
        "error.absoluteManifestPath": ("备份清单包含不允许的绝对路径", "The backup manifest contains a forbidden absolute path"),
        "error.pathTraversal": ("备份清单包含路径穿越", "The backup manifest contains path traversal"),
        "error.pathEscapes": ("路径超出允许的目标目录", "A path escapes its allowed destination"),
        "error.invalidArchivePath": ("备份或清单包含无效路径", "The backup or manifest contains an invalid path"),
        "error.duplicatePaths": ("项目或路径重复，或在大小写不敏感磁盘上冲突", "Items or paths are duplicated or conflict on a case-insensitive volume"),
        "error.invalidItem": ("项目标识无效", "An item identifier is invalid"),
        "error.sourceChanged": ("扫描后源文件已变化，请重新扫描再备份", "A source changed after scanning; rescan before backing up"),
        "error.sensitiveSource": ("敏感文件不会备份", "A sensitive source was not backed up"),
        "error.symlinkSource": ("扫描后源路径出现符号链接，已停止备份", "A symbolic link appeared after scanning; backup stopped"),
        "error.regularFile": ("源路径已不再是普通文件", "A source is no longer a regular file"),
        "error.sourceTooLarge": ("源文件过大", "A source file is too large"),
        "error.destinationInsideSource": ("备份目录不能位于所选源目录内", "The backup folder cannot be inside a selected source folder"),
        "error.inspectFailed": ("无法检查源文件或目录", "Could not inspect a source file or folder"),
        "error.fileMissing": ("文件或目录不存在。", "A file or folder does not exist."),
        "error.noPermission": ("没有读取或写入所需位置的权限。", "Permission to read or write the required location was denied."),
        "error.outOfSpace": ("磁盘空间不足。", "There is not enough disk space."),
        "error.fileExists": ("目标已存在。", "The destination already exists."),
        "error.process": ("系统工具执行失败。", "A system tool failed."),
    ]
}
