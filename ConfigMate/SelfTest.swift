import Foundation

/// Hidden verification modes:
/// - `--self-test`: full scan → backup zip → change detection → restore cycle
///   against a temporary fake home directory. Never touches real configs.
/// - `--scan-only`: read-only scan of the real home directory, prints results.
enum SelfTest {
    static func run() -> Int32 {
        do {
            try runOrThrow()
            print("SELF-TEST PASS")
            return 0
        } catch {
            print("SELF-TEST FAIL: \(error.localizedDescription)")
            return 1
        }
    }

    private static func check(_ condition: Bool, _ label: String) throws {
        if condition {
            print("  ok: \(label)")
        } else {
            throw ConfigMateError.message("check failed: \(label)")
        }
    }

    /// Fails when the operation succeeds, and only accepts the expected error
    /// type. In particular, the failure thrown by this helper is outside the
    /// `do` block so it can never be caught and reported as a successful check.
    private static func expectConfigMateError(
        _ label: String, _ operation: () throws -> Void
    ) throws {
        do {
            try operation()
        } catch is ConfigMateError {
            print("  ok: \(label)")
            return
        }
        throw ConfigMateError.message("check failed: \(label): operation did not throw")
    }

    private static func runOrThrow() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateSelfTest-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let storeDir = root.appendingPathComponent("store")
        let backupDir = root.appendingPathComponent("backups")
        defer { try? fileManager.removeItem(at: root) }

        func write(_ relativePath: String, _ content: String) throws {
            let url = home.appendingPathComponent(relativePath)
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        func read(_ url: URL) -> String? {
            try? String(contentsOf: url, encoding: .utf8)
        }

        // Fake configs: fish, Ghostty, zsh, Helix (empty), plus a fake Rime
        // installation whose sync snapshot lives inside the fake home.
        try write(".config/fish/config.fish", "# fish v1\nset -g fish_greeting ''\n")
        try write(".config/fish/functions/hello.fish", "function hello; echo hi; end\n")
        try write(".config/fish/conf.d/runtimes.fish", "set -gx GOPATH $HOME/go\n")
        try write(".config/fish/fish_variables", "# fish_variables\nSETUVAR EDITOR:hx\n")
        // Empty subdirectories must survive the whole-folder backup.
        try fileManager.createDirectory(
            at: home.appendingPathComponent(".config/fish/completions"),
            withIntermediateDirectories: true)
        // Go environment file (telemetry must never be picked up).
        try write("Library/Application Support/go/env", "GOPATH=/tmp/fake-go\n")
        try write("Library/Application Support/go/telemetry/counter", "123\n")
        // Credential-bearing config: must be backed up redacted.
        try write(".npmrc",
                  "registry=https://registry.npmmirror.com/\n"
                  + "//registry.npmjs.org/:_authToken=npm_FAKESECRET123\n")
        try write(".config/fish/config.fish.bak-20260101", "old backup, must be excluded\n")
        try write("Library/Application Support/com.mitchellh.ghostty/config.ghostty",
                  "theme = Catppuccin Mocha\n")
        try write(".zshrc", "# zsh v1\nexport EDITOR=hx\n")
        try fileManager.createDirectory(
            at: home.appendingPathComponent(".config/helix"), withIntermediateDirectories: true)
        try write("Library/Rime/installation.yaml",
                  "distribution_code_name: Squirrel\ninstallation_id: \"testmac\"\nsync_dir: \"\(home.path)/rime-sync\"\n")
        try write("Library/Rime/default.custom.yaml", "patch:\n  menu/page_size: 9\n")
        try write("rime-sync/testmac/default.custom.yaml", "patch:\n  menu/page_size: 9\n")
        try write("rime-sync/testmac/squirrel.custom.yaml", "patch:\n  style/font_point: 18\n")
        try write("rime-sync/testmac/user.yaml", "var:\n  previously_selected_schema: rime_ice\n")
        try write("rime-sync/testmac/custom_phrase.txt", "测试\tceshi\n")
        try write("rime-sync/testmac/rime_ice.userdb.txt", "#@/db_name\trime_ice\n测试\tceshi\t1\n")
        try write("rime-sync/testmac/rime_ice.schema.yaml", "schema:\n  schema_id: rime_ice\n")

        let store = StateStore(directory: storeDir)

        // 1. Scan
        print("scan:")
        let items = Scanner(home: home, lastBackupHashes: [:]).scan()
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        try check(byID["fish"]?.files.count == 4,
                  "fish whole folder scanned (config/conf.d/functions/fish_variables), .bak excluded")
        try check(byID["fish"]?.directories.contains(".config/fish/completions") == true,
                  "empty fish/completions directory recorded")
        try check(byID["go-env"]?.files.count == 1,
                  "go env file scanned, telemetry ignored")
        try check(byID["node"]?.files.first?.redacted == true,
                  ".npmrc scanned as redacted")
        try check(byID["ghostty"]?.files.count == 1, "ghostty scanned")
        try check(byID["zsh"]?.files.count == 1, "zsh scanned")
        try check(byID["helix"]?.isEmpty == true, "empty helix dir shown as empty")
        try check(byID["rime"]?.files.count == 6, "rime snapshot scanned (6 files)")
        try check(byID["rime"]?.unavailableReasonKey == nil, "rime available")
        try check(items.allSatisfy { $0.changeStatus == .neverBackedUp || $0.isEmpty },
                  "everything starts as never backed up")

        // 2. Backup to zip
        print("backup:")
        let selected = items.filter(\.isSelectable)
        let result = try BackupEngine(appVersion: "self-test")
            .createBackup(items: selected, destinationDirectory: backupDir)
        try check(fileManager.fileExists(atPath: result.zipURL.path), "zip created")
        try check(result.zipURL.lastPathComponent.hasPrefix("ConfigMate-")
                  && result.zipURL.pathExtension == "zip", "zip file name format")
        let listing = try ProcessRunner.run("/usr/bin/unzip", arguments: ["-Z1", result.zipURL.path])
        try check(listing.contains("manifest.json"), "manifest.json inside zip")
        try check(listing.contains("environment-report.txt"),
                  "environment-report.txt inside zip")
        try check(result.manifest.hasEnvironmentReport, "manifest flags environment report")
        try check(result.manifest.items.first { $0.id == "fish" }?
                    .directories.contains(".config/fish/completions") == true,
                  "manifest records empty directories")
        try check(result.manifest.items.first { $0.id == "node" }?
                    .redactedFiles == [".npmrc"],
                  "manifest marks .npmrc as redacted")
        try check(listing.contains("files/fish/.config/fish/config.fish"),
                  "fish config inside zip at original relative path")
        try check(listing.contains("files/rime/rime_ice.userdb.txt"),
                  "rime userdb export inside zip")

        var hashes = store.loadLastBackupHashes()
        for item in result.manifest.items { hashes[item.id] = item.itemHash }
        try store.saveLastBackupHashes(hashes)

        // 3. Change detection
        print("change detection:")
        try write(".config/fish/config.fish", "# fish v2 changed\n")
        let rescanned = Scanner(home: home, lastBackupHashes: store.loadLastBackupHashes()).scan()
        let rescannedByID = Dictionary(uniqueKeysWithValues: rescanned.map { ($0.id, $0) })
        try check(rescannedByID["fish"]?.changeStatus == .changed, "fish marked changed")
        try check(rescannedByID["ghostty"]?.changeStatus == .unchanged, "ghostty marked unchanged")

        // 4. Damage current configs, then restore
        print("restore:")
        try write("Library/Rime/default.custom.yaml", "patch:\n  menu/page_size: 5\n")
        try fileManager.removeItem(at: home.appendingPathComponent(".zshrc"))
        try fileManager.removeItem(
            at: home.appendingPathComponent(".config/fish/completions"))
        try fileManager.removeItem(at: home.appendingPathComponent(".config/helix"))
        let engine = RestoreEngine(home: home, preRestoreBaseDirectory: store.preRestoreDirectory)
        let session = try engine.inspect(zipURL: result.zipURL)
        try check(session.manifest.items.count == selected.count, "manifest item count")
        let report = try engine.restore(
            session: session, selectedItemIDs: Set(session.manifest.items.map(\.id)))
        try check(read(home.appendingPathComponent(".config/fish/config.fish"))
                  == "# fish v1\nset -g fish_greeting ''\n", "fish restored to v1")
        try check(read(home.appendingPathComponent(".zshrc")) == "# zsh v1\nexport EDITOR=hx\n",
                  "deleted .zshrc restored")
        var completionsIsDir: ObjCBool = false
        try check(fileManager.fileExists(
                    atPath: home.appendingPathComponent(".config/fish/completions").path,
                    isDirectory: &completionsIsDir) && completionsIsDir.boolValue,
                  "empty fish/completions directory restored")
        try check(fileManager.fileExists(
                    atPath: home.appendingPathComponent(".config/helix").path),
                  "empty helix folder restored")
        try check(report.restoredDirectoryCount > 0, "report counts restored directories")
        let restoredNpmrc = read(home.appendingPathComponent(".npmrc")) ?? ""
        try check(!restoredNpmrc.contains("npm_FAKESECRET123")
                  && restoredNpmrc.contains(Redaction.placeholder)
                  && restoredNpmrc.contains("registry=https://registry.npmmirror.com/"),
                  ".npmrc restored redacted, registry line kept, no plain token")
        try check(report.redactedFilesRestored.contains(".npmrc"),
                  "report flags redacted restore for user warning")
        try check(read(home.appendingPathComponent("Library/Rime/default.custom.yaml"))
                  == "patch:\n  menu/page_size: 9\n", "rime custom written back to ~/Library/Rime")
        try check(read(home.appendingPathComponent("rime-sync/testmac/rime_ice.userdb.txt")) != nil,
                  "rime userdb back in sync snapshot")
        try check(!fileManager.fileExists(
                    atPath: home.appendingPathComponent("Library/Rime/rime_ice.schema.yaml").path),
                  "rime schema copy deliberately not written back")
        try check(report.rimeRestored, "report flags rime restore")
        try check(report.preRestoreDirectory != nil
                  && fileManager.fileExists(atPath: report.preRestoreDirectory!.path),
                  "pre-restore copies saved")
        if let preRestore = report.preRestoreDirectory {
            try check(read(preRestore.appendingPathComponent(".config/fish/config.fish"))
                      == "# fish v2 changed\n", "pre-restore holds the overwritten fish v2")
        }
        try? fileManager.removeItem(at: session.extractedDirectory)

        // 5. Path traversal must be rejected. Exercise standard and Rime
        // entries separately: their originalRelativePath fields intentionally
        // have different restore semantics.
        print("path safety:")
        guard let standardIndex = result.manifest.items.firstIndex(where: {
            $0.kind != .rime && !$0.files.isEmpty
        }) else {
            throw ConfigMateError.message("self-test has no standard file item")
        }
        var evilStandard = result.manifest
        evilStandard.items[standardIndex].files[0].originalRelativePath = "../evil.txt"
        try expectConfigMateError("../ traversal in a standard manifest item rejected") {
            try engine.validate(manifest: evilStandard)
        }

        guard let rimeIndex = result.manifest.items.firstIndex(where: {
            $0.kind == .rime && !$0.files.isEmpty
        }) else {
            throw ConfigMateError.message("self-test has no Rime file item")
        }
        var evilRime = result.manifest
        evilRime.items[rimeIndex].files[0].archiveRelativePath = "../evil.txt"
        try expectConfigMateError("../ traversal in a Rime archive path rejected") {
            try engine.validate(manifest: evilRime)
        }

        try expectConfigMateError("../ traversal zip entry rejected") {
            try PathSafety.validateZipEntry("../../evil.txt")
        }
        try expectConfigMateError("absolute root zip entry rejected") {
            try PathSafety.validateZipEntry("/")
        }
        try check(PathSafety.isSensitive(path: "/Users/x/.ssh/id_ed25519"), "ssh key is sensitive")
        try check(PathSafety.isSensitive(path: "/Users/x/.config/opencode/service.json"),
                  "token service.json is sensitive")
        try check(!PathSafety.isSensitive(path: "/Users/x/Library/Application Support/Code/User/keybindings.json"),
                  "keybindings.json is not sensitive")
    }

    /// Read-only scan of the real home directory.
    static func scanOnly() -> Int32 {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let store = StateStore()
        let items = Scanner(home: home, lastBackupHashes: store.loadLastBackupHashes())
            .scan(customItems: store.loadCustomItems())
        for item in items {
            let size = ByteCountFormatter.string(fromByteCount: item.totalSize, countStyle: .file)
            var line = "\(item.id)\t\(item.name)\t\(item.files.count) files\t\(size)"
            if item.isEmpty { line += "\t(empty)" }
            if let reason = item.unavailableReasonKey { line += "\t(unavailable: \(reason))" }
            if item.rimeSnapshotStale { line += "\t(rime snapshot stale)" }
            line += "\t\(item.displayPaths.joined(separator: ", "))"
            print(line)
        }
        print("SCAN-ONLY DONE: \(items.count) items")
        return 0
    }
}
