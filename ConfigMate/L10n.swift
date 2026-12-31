import Foundation

enum LanguagePreference: String, CaseIterable {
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
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh")
        }
    }

    static func t(_ key: String, _ preference: LanguagePreference) -> String {
        guard let entry = table[key] else { return key }
        return isChinese(preference) ? entry.zh : entry.en
    }

    private static let table: [String: (zh: String, en: String)] = [
        "appName": ("配置管家", "ConfigMate"),
        "tab.backup": ("备份", "Backup"),
        "tab.restore": ("还原", "Restore"),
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
        "modified": ("修改于", "Modified"),
        "emptyDir": ("空目录", "Empty"),
        "changed": ("自上次备份后有变化", "Changed since last backup"),
        "unchanged": ("未变化", "Unchanged"),
        "neverBackedUp": ("从未备份", "Never backed up"),
        "unavailable": ("不可用", "Unavailable"),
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

        "chooseZip": ("选择备份 zip…", "Choose Backup Zip…"),
        "noZipChosen": ("尚未选择备份文件", "No backup file chosen"),
        "backupInfo": ("备份信息", "Backup Info"),
        "fromMachine": ("来源机器", "From"),
        "createdAt": ("备份时间", "Created"),
        "startRestore": ("开始还原", "Restore"),
        "restoring": ("正在还原…", "Restoring…"),
        "confirmRestoreTitle": ("确认还原？", "Restore these configs?"),
        "confirmRestoreMessage": ("现有配置会被覆盖；覆盖前会自动另存到 PreRestore 目录。",
                                  "Existing configs will be overwritten; they are first saved to the PreRestore folder."),
        "restoreSuccess": ("还原完成", "Restore complete"),
        "restoreFailed": ("还原失败", "Restore failed"),
        "restoredFiles": ("已还原文件", "Files restored"),
        "skippedFiles": ("跳过（无需写回）", "Skipped (not written back)"),
        "preRestoreSaved": ("原配置已另存到", "Previous configs saved to"),
        "rimeRestorePrompt": ("Rime 已还原：请在鼠须管菜单执行「重新部署」，再执行一次同步以导入词库。",
                              "Rime restored: choose Redeploy in the Squirrel menu, then run sync once to import the lexicon."),

        "cancel": ("取消", "Cancel"),
        "ok": ("好", "OK"),
        "error": ("出错", "Error"),
        "customOutsideHome": ("只能添加家目录内的文件或目录。", "Only files inside your home folder can be added."),
        "customSensitive": ("该路径包含敏感文件（密钥/token 等），已拒绝添加。",
                            "This path contains sensitive files (keys/tokens) and was refused."),
        "customAlreadyAdded": ("该路径已经在列表中。", "This path is already in the list."),
    ]
}
