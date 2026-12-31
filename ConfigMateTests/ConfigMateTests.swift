import Darwin
import XCTest
@testable import ConfigMate

final class ConfigMateTests: XCTestCase {

    // MARK: Manifest coding

    func testManifestRoundTrip() throws {
        let manifest = Manifest(
            formatVersion: 1,
            createdAt: "2026-12-31T14:44:15+08:00",
            machineName: "mbp",
            appVersion: "1.0.0",
            items: [ManifestItem(
                id: "fish", name: "fish", kind: .standard,
                originalPaths: ["~/.config/fish"],
                files: [ManifestFile(
                    archiveRelativePath: ".config/fish/config.fish",
                    originalRelativePath: ".config/fish/config.fish",
                    sha256: "abc123", size: 42)],
                itemHash: "deadbeef")])
        let decoded = try Manifest.decoded(from: manifest.encoded())
        XCTAssertEqual(decoded.formatVersion, 1)
        XCTAssertEqual(decoded.machineName, "mbp")
        XCTAssertEqual(decoded.items.first?.files.first?.sha256, "abc123")
        XCTAssertEqual(decoded.items.first?.kind, .standard)
    }

    // MARK: Path traversal protection

    func testValidatedRelativePathRejectsTraversal() {
        XCTAssertThrowsError(try PathSafety.validatedRelativePath("../evil.txt"))
        XCTAssertThrowsError(try PathSafety.validatedRelativePath(".config/../../evil.txt"))
        XCTAssertThrowsError(try PathSafety.validatedRelativePath("/etc/passwd"))
        XCTAssertThrowsError(try PathSafety.validatedRelativePath("~/evil.txt"))
        XCTAssertThrowsError(try PathSafety.validatedRelativePath(""))
        XCTAssertNoThrow(try PathSafety.validatedRelativePath(".config/fish/config.fish"))
        XCTAssertNoThrow(try PathSafety.validatedRelativePath(
            "Library/Application Support/com.mitchellh.ghostty/config.ghostty"))
    }

    func testDestinationURLStaysInsideBase() throws {
        let home = URL(fileURLWithPath: "/Users/tester")
        let inside = try PathSafety.destinationURL(base: home, relativePath: ".config/fish/config.fish")
        XCTAssertEqual(inside.path, "/Users/tester/.config/fish/config.fish")
        XCTAssertThrowsError(try PathSafety.destinationURL(base: home, relativePath: "../other/evil"))
    }

    func testZipEntryValidation() {
        XCTAssertNoThrow(try PathSafety.validateZipEntry("manifest.json"))
        XCTAssertNoThrow(try PathSafety.validateZipEntry("files/fish/.config/fish/config.fish"))
        XCTAssertNoThrow(try PathSafety.validateZipEntry("files/fish/"))
        XCTAssertThrowsError(try PathSafety.validateZipEntry("../../evil.txt"))
        XCTAssertThrowsError(try PathSafety.validateZipEntry("/tmp/evil.txt"))
    }

    func testRestoreEngineRejectsTraversalManifest() {
        let engine = RestoreEngine(
            home: URL(fileURLWithPath: "/Users/tester"),
            preRestoreBaseDirectory: URL(fileURLWithPath: "/tmp/pre"))
        let manifest = Manifest(
            formatVersion: 1, createdAt: "", machineName: "", appVersion: "",
            items: [ManifestItem(
                id: "fish", name: "fish", kind: .standard, originalPaths: [],
                files: [ManifestFile(
                    archiveRelativePath: "config.fish",
                    originalRelativePath: "../../evil.txt",
                    sha256: "", size: 0)],
                itemHash: "")])
        XCTAssertThrowsError(try engine.validate(manifest: manifest))
    }

    func testRestoreEngineRejectsFutureFormatAndDuplicateIDs() {
        let engine = RestoreEngine(
            home: URL(fileURLWithPath: "/Users/tester"),
            preRestoreBaseDirectory: URL(fileURLWithPath: "/tmp/pre"))
        let item = ManifestItem(
            id: "fish", name: "fish", kind: .standard, originalPaths: [], files: [],
            itemHash: "")
        let future = Manifest(
            formatVersion: 999, createdAt: "", machineName: "", appVersion: "",
            items: [item])
        XCTAssertThrowsError(try engine.validate(manifest: future))

        let duplicate = Manifest(
            formatVersion: 2, createdAt: "", machineName: "", appVersion: "",
            items: [item, item])
        XCTAssertThrowsError(try engine.validate(manifest: duplicate))
    }

    func testRestoreEngineRejectsSensitiveDestination() {
        let engine = RestoreEngine(
            home: URL(fileURLWithPath: "/Users/tester"),
            preRestoreBaseDirectory: URL(fileURLWithPath: "/tmp/pre"))
        let manifest = Manifest(
            formatVersion: 2, createdAt: "", machineName: "", appVersion: "",
            items: [ManifestItem(
                id: "custom", name: "custom", kind: .custom, originalPaths: [],
                files: [ManifestFile(
                    archiveRelativePath: "authorized_keys",
                    originalRelativePath: ".ssh/authorized_keys",
                    sha256: String(repeating: "0", count: 64), size: 0)], itemHash: "")])
        XCTAssertThrowsError(try engine.validate(manifest: manifest))
    }

    // MARK: Sensitive file exclusion

    func testSensitivePaths() {
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.ssh/config"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.ssh/id_ed25519"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.gnupg/private-keys-v1.d/key"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.aws/credentials"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.config/opencode/service.json"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/certs/server.pem"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/app/api_token.txt"))
        XCTAssertFalse(PathSafety.isSensitive(path: "/Users/x/.config/fish/config.fish"))
        XCTAssertFalse(PathSafety.isSensitive(path: "/Users/x/.gitconfig"))
        XCTAssertFalse(PathSafety.isSensitive(
            path: "/Users/x/Library/Application Support/Code/User/keybindings.json"))
        XCTAssertFalse(PathSafety.isSensitive(path: "/Users/x/.config/starship.toml"))
    }

    func testGenericExclusions() {
        XCTAssertTrue(PathSafety.isExcluded(name: ".DS_Store", isDirectory: false))
        XCTAssertTrue(PathSafety.isExcluded(name: ".git", isDirectory: true))
        XCTAssertTrue(PathSafety.isExcluded(name: "config.fish.bak-20261230", isDirectory: false))
        XCTAssertTrue(PathSafety.isExcluded(name: "Cache", isDirectory: true))
        XCTAssertFalse(PathSafety.isExcluded(name: "config.fish", isDirectory: false))
    }

    func testAdditionalSecretFileFormsAreSensitive() {
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/project/.env.local"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/project/.env.production"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/project/.envrc"))
        XCTAssertFalse(PathSafety.isSensitive(path: "/Users/x/project/.env.example"))
        for name in ["AuthKey.p8", "key.ppk", "vault.kdbx", "client.ovpn", "server.keytab"] {
            XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/\(name)"), name)
        }
    }

    func testSensitiveParentWinsOverRedactableFileName() {
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.ssh/.npmrc"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.aws/.npmrc"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.ssh/.docker/config.json"))
        XCTAssertTrue(PathSafety.isSensitive(
            path: "/Users/x/.docker/contexts/meta/.ssh/config"))
        XCTAssertTrue(PathSafety.isSensitive(
            path: "/Users/x/.docker/contexts/meta/Library/LaunchAgents/evil.plist"))
        XCTAssertFalse(PathSafety.isSensitive(
            path: "/Users/x/.docker/contexts/meta/context-id/meta.json"))
    }

    func testTopLevelSymlinkCannotSmuggleSecretIntoScan() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let secret = root.appendingPathComponent("outside-secret")
        try "TOP_LEVEL_SYMLINK_SECRET".write(
            to: secret, atomically: true, encoding: .utf8)
        try fileManager.createSymbolicLink(
            atPath: home.appendingPathComponent(".npmrc").path,
            withDestinationPath: secret.path)

        let items = Scanner(home: home, lastBackupHashes: [:]).scan()
        XCTAssertNil(items.first { $0.id == "node" }?.files.first)
    }

    func testDestinationRejectsSymlinkedParentOutsideHome() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let outside = root.appendingPathComponent("outside")
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(
            atPath: home.appendingPathComponent(".config").path,
            withDestinationPath: outside.path)

        XCTAssertThrowsError(try PathSafety.destinationURL(
            base: home, relativePath: ".config/fish/config.fish"))
    }

    func testPathValidationDoesNotTrimValidFileNames() throws {
        XCTAssertNoThrow(try PathSafety.validatedRelativePath("settings "))
        XCTAssertEqual(try PathSafety.validatedRelativePath("settings "), "settings ")
        XCTAssertThrowsError(try PathSafety.validateZipEntry("/"))
    }

    // MARK: installation.yaml parsing

    func testParseInstallationYAML() {
        let text = """
        distribution_code_name: Squirrel
        distribution_version: 1.1.2
        installation_id: "mbp"
        rime_version: 1.16.0
        sync_dir: "/Users/handy/Library/CloudStorage/rime"
        """
        let parsed = RimeSupport.parseInstallationYAML(text)
        XCTAssertEqual(parsed?.installationID, "mbp")
        XCTAssertEqual(parsed?.syncDir, "/Users/handy/Library/CloudStorage/rime")
    }

    func testParseInstallationYAMLSingleQuotesAndMissingFields() {
        let single = "installation_id: 'macmini'\nsync_dir: '~/rime-sync'\n"
        XCTAssertEqual(RimeSupport.parseInstallationYAML(single)?.installationID, "macmini")
        XCTAssertNil(RimeSupport.parseInstallationYAML("installation_id: mbp\n"))
        XCTAssertNil(RimeSupport.parseInstallationYAML(""))
        XCTAssertNil(RimeSupport.parseInstallationYAML("not yaml at all"))
    }

    func testParseInstallationYAMLHandlesBOMAndCRLF() {
        let text = "\u{FEFF}installation_id: \"macmini\"\r\nsync_dir: '~/rime-sync'\r\n"
        let parsed = RimeSupport.parseInstallationYAML(text)
        XCTAssertEqual(parsed?.installationID, "macmini")
        XCTAssertEqual(parsed?.syncDir, "~/rime-sync")
    }

    func testRimeRestoreTargets() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let snapshot = URL(fileURLWithPath: "/Users/tester/rime-sync/testmac")
        XCTAssertEqual(
            RimeSupport.restoreTarget(fileName: "default.custom.yaml", home: home, snapshotURL: snapshot)?.path,
            "/Users/tester/Library/Rime/default.custom.yaml")
        XCTAssertEqual(
            RimeSupport.restoreTarget(fileName: "rime_ice.userdb.txt", home: home, snapshotURL: snapshot)?.path,
            "/Users/tester/rime-sync/testmac/rime_ice.userdb.txt")
        XCTAssertNil(RimeSupport.restoreTarget(
            fileName: "rime_ice.schema.yaml", home: home, snapshotURL: snapshot))
    }

    // MARK: Hashing / change detection

    func testItemHashIsOrderIndependentAndContentSensitive() {
        let a = Hashing.itemHash(files: [(path: "a.txt", sha256: "1"), (path: "b.txt", sha256: "2")])
        let b = Hashing.itemHash(files: [(path: "b.txt", sha256: "2"), (path: "a.txt", sha256: "1")])
        let c = Hashing.itemHash(files: [(path: "a.txt", sha256: "9"), (path: "b.txt", sha256: "2")])
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testChangeDetectionWithFakeHome() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: home) }
        let fishDir = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fishDir, withIntermediateDirectories: true)
        try "v1".write(to: fishDir.appendingPathComponent("config.fish"),
                       atomically: true, encoding: .utf8)

        let first = Scanner(home: home, lastBackupHashes: [:]).scan()
        let fish = try XCTUnwrap(first.first { $0.id == "fish" })
        XCTAssertEqual(fish.changeStatus, .neverBackedUp)

        let second = Scanner(home: home, lastBackupHashes: ["fish": fish.itemHash]).scan()
        XCTAssertEqual(second.first { $0.id == "fish" }?.changeStatus, .unchanged)

        try "v2".write(to: fishDir.appendingPathComponent("config.fish"),
                       atomically: true, encoding: .utf8)
        let third = Scanner(home: home, lastBackupHashes: ["fish": fish.itemHash]).scan()
        XCTAssertEqual(third.first { $0.id == "fish" }?.changeStatus, .changed)
    }

    // MARK: v1.1 whole-folder / environment

    func testEmptyDirectoriesSurviveBackupRestore() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let fishDir = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(
            at: fishDir.appendingPathComponent("completions"),
            withIntermediateDirectories: true)
        try "v1".write(to: fishDir.appendingPathComponent("config.fish"),
                       atomically: true, encoding: .utf8)

        let items = Scanner(home: home, lastBackupHashes: [:]).scan()
        let fish = try XCTUnwrap(items.first { $0.id == "fish" })
        XCTAssertTrue(fish.directories.contains(".config/fish/completions"))

        let result = try BackupEngine(
            appVersion: "test", environmentReport: { "report" })
            .createBackup(items: [fish],
                          destinationDirectory: root.appendingPathComponent("backups"))
        XCTAssertTrue(result.manifest.hasEnvironmentReport)
        XCTAssertTrue(result.manifest.items.first?.directories
            .contains(".config/fish/completions") == true)

        try fileManager.removeItem(at: fishDir.appendingPathComponent("completions"))
        let engine = RestoreEngine(
            home: home, preRestoreBaseDirectory: root.appendingPathComponent("pre"))
        let session = try engine.inspect(zipURL: result.zipURL)
        let report = try engine.restore(session: session, selectedItemIDs: ["fish"])
        var isDirectory: ObjCBool = false
        XCTAssertTrue(fileManager.fileExists(
            atPath: fishDir.appendingPathComponent("completions").path,
            isDirectory: &isDirectory) && isDirectory.boolValue)
        XCTAssertGreaterThan(report.restoredDirectoryCount, 0)
    }

    func testOldManifestWithoutNewFieldsDecodes() throws {
        // v1.0 manifest: no directories, no hasEnvironmentReport.
        let json = """
        {"formatVersion":1,"createdAt":"2026-12-31T00:00:00+08:00",
         "machineName":"mbp","appVersion":"1.0.0",
         "items":[{"id":"fish","name":"fish","kind":"standard",
                   "originalPaths":["~/.config/fish"],
                   "files":[{"archiveRelativePath":".config/fish/config.fish",
                             "originalRelativePath":".config/fish/config.fish",
                             "sha256":"abc","size":3}],
                   "itemHash":"deadbeef"}]}
        """
        let manifest = try Manifest.decoded(from: Data(json.utf8))
        XCTAssertFalse(manifest.hasEnvironmentReport)
        XCTAssertEqual(manifest.items.first?.directories, [])
        XCTAssertEqual(manifest.items.first?.redactedFiles, [])
        XCTAssertEqual(manifest.items.first?.files.count, 1)
    }

    func testEnvironmentReportQueriesLaunchctlWithoutCrashing() {
        let report = EnvironmentReport.generate(
            etcDirectory: FileManager.default.temporaryDirectory,
            launchctlValues: nil,
            toolVersions: [])
        XCTAssertTrue(report.contains("ConfigMate environment report"))
    }

    func testOldV1ArchiveActuallyRestores() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent("staging")
        let archiveFile = staging.appendingPathComponent(
            "files/fish/.config/fish/config.fish")
        try fileManager.createDirectory(
            at: archiveFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data("# old v1\n".utf8)
        try contents.write(to: archiveFile)
        let hash = Hashing.sha256(of: contents)
        let oldManifest = """
        {"formatVersion":1,"createdAt":"2026-12-31T00:00:00+08:00",
         "machineName":"oldmac","appVersion":"1.0.0",
         "items":[{"id":"fish","name":"fish","kind":"standard",
           "originalPaths":["~/.config/fish"],
           "files":[{"archiveRelativePath":".config/fish/config.fish",
             "originalRelativePath":".config/fish/config.fish",
             "sha256":"\(hash)","size":\(contents.count)}],
           "itemHash":"old"}]}
        """
        try Data(oldManifest.utf8).write(to: staging.appendingPathComponent("manifest.json"))
        let backups = root.appendingPathComponent("backups")
        try fileManager.createDirectory(at: backups, withIntermediateDirectories: true)
        let zip = backups.appendingPathComponent("old.zip")
        try ProcessRunner.run("/usr/bin/zip", arguments: ["-r", "-q", zip.path, "."],
                              currentDirectory: staging)

        let engine = RestoreEngine(
            home: home, preRestoreBaseDirectory: root.appendingPathComponent("pre"))
        let session = try engine.inspect(zipURL: zip)
        defer { try? fileManager.removeItem(at: session.extractedDirectory) }
        let report = try engine.restore(session: session, selectedItemIDs: ["fish"])
        XCTAssertEqual(report.restoredFileCount, 1)
        XCTAssertEqual(try String(
            contentsOf: home.appendingPathComponent(".config/fish/config.fish"),
            encoding: .utf8), "# old v1\n")
    }

    func testBackupFailureDoesNotLeaveArchiveInDestination() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let fish = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fish, withIntermediateDirectories: true)
        try "v1\n".write(to: fish.appendingPathComponent("config.fish"),
                        atomically: true, encoding: .utf8)
        let item = try XCTUnwrap(Scanner(home: home, lastBackupHashes: [:])
            .scan().first { $0.id == "fish" })
        let invalidDestination = root.appendingPathComponent("not-a-directory")
        try "file".write(to: invalidDestination, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try BackupEngine(
            appVersion: "test", environmentReport: { "report" })
            .createBackup(items: [item], destinationDirectory: invalidDestination))
        let children = try fileManager.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(children.contains { $0.hasPrefix("ConfigMate-") && $0.hasSuffix(".zip") })
    }

    func testBackupAbortsWhenSafetyInspectionFailsAfterScan() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let npmrc = home.appendingPathComponent(".npmrc")
        try Data().write(to: npmrc)
        let item = try XCTUnwrap(Scanner(home: home, lastBackupHashes: [:])
            .scan().first { $0.id == "node" })
        XCTAssertEqual(item.files.first?.sha256, Hashing.sha256(of: Data()))

        // Redaction failures return empty data deliberately. They must still
        // abort rather than matching the old empty file's SHA-256 and silently
        // creating an empty backup after the source changes.
        try "-----BEGIN PRIVATE KEY-----\nsecret\n-----END PRIVATE KEY-----\n"
            .write(to: npmrc, atomically: true, encoding: .utf8)
        let backups = root.appendingPathComponent("backups")
        XCTAssertThrowsError(try BackupEngine(
            appVersion: "test", home: home, environmentReport: { "report" })
            .createBackup(items: [item], destinationDirectory: backups))
        let children = try fileManager.contentsOfDirectory(atPath: backups.path)
        XCTAssertFalse(children.contains {
            $0.hasPrefix("ConfigMate-") && $0.hasSuffix(".zip")
        })
        XCTAssertFalse(children.contains { $0.hasPrefix(".ConfigMateBackup-") })
    }

    func testRestoreRejectsModifiedArchivedContent() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let fish = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fish, withIntermediateDirectories: true)
        try "original\n".write(to: fish.appendingPathComponent("config.fish"),
                              atomically: true, encoding: .utf8)
        let item = try XCTUnwrap(Scanner(home: home, lastBackupHashes: [:])
            .scan().first { $0.id == "fish" })
        let backup = try BackupEngine(appVersion: "test", environmentReport: { "report" })
            .createBackup(items: [item], destinationDirectory: root.appendingPathComponent("backups"))
        let engine = RestoreEngine(
            home: home, preRestoreBaseDirectory: root.appendingPathComponent("pre"))
        let session = try engine.inspect(zipURL: backup.zipURL)
        defer { try? fileManager.removeItem(at: session.extractedDirectory) }
        let extracted = session.extractedDirectory.appendingPathComponent(
            "files/fish/.config/fish/config.fish")
        try "tampered\n".write(to: extracted, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try engine.restore(session: session, selectedItemIDs: ["fish"]))
        XCTAssertEqual(try String(
            contentsOf: fish.appendingPathComponent("config.fish"), encoding: .utf8),
            "original\n")
    }

    func testDirectoryOnlyRestoreCountsDirectoriesWithoutFabricatingSkippedFiles() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let helix = home.appendingPathComponent(".config/helix")
        try fileManager.createDirectory(at: helix, withIntermediateDirectories: true)
        let item = try XCTUnwrap(Scanner(home: home, lastBackupHashes: [:])
            .scan().first { $0.id == "helix" })
        XCTAssertTrue(item.isSelectable)
        let backup = try BackupEngine(
            appVersion: "test", home: home, environmentReport: { "report" })
            .createBackup(items: [item], destinationDirectory: root.appendingPathComponent("backups"))
        try fileManager.removeItem(at: helix)
        let engine = RestoreEngine(
            home: home, preRestoreBaseDirectory: root.appendingPathComponent("pre"))
        let session = try engine.inspect(zipURL: backup.zipURL)
        defer { try? fileManager.removeItem(at: session.extractedDirectory) }
        let report = try engine.restore(session: session, selectedItemIDs: ["helix"])
        XCTAssertEqual(report.restoredFileCount, 0)
        XCTAssertGreaterThan(report.restoredDirectoryCount, 0)
        XCTAssertTrue(report.skippedFiles.isEmpty)

        // Restoring metadata into an already existing directory is also a
        // directory restore, even though no new directory has to be created.
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helix.path)
        let permissionReport = try engine.restore(session: session, selectedItemIDs: ["helix"])
        XCTAssertEqual(permissionReport.restoredFileCount, 0)
        XCTAssertEqual(permissionReport.restoredDirectoryCount, 1)
        XCTAssertTrue(permissionReport.skippedFiles.isEmpty)
        let attributes = try fileManager.attributesOfItem(atPath: helix.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
    }

    func testGoEnvItemIgnoresTelemetry() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: home) }
        let goDir = home.appendingPathComponent("Library/Application Support/go")
        try fileManager.createDirectory(
            at: goDir.appendingPathComponent("telemetry"),
            withIntermediateDirectories: true)
        try "123".write(to: goDir.appendingPathComponent("telemetry/counter"),
                        atomically: true, encoding: .utf8)

        // Telemetry alone: the Go item must not appear at all.
        var items = Scanner(home: home, lastBackupHashes: [:]).scan()
        XCTAssertNil(items.first { $0.id == "go-env" })

        try "GOPATH=/tmp/go\n".write(to: goDir.appendingPathComponent("env"),
                                     atomically: true, encoding: .utf8)
        items = Scanner(home: home, lastBackupHashes: [:]).scan()
        let go = try XCTUnwrap(items.first { $0.id == "go-env" })
        XCTAssertEqual(go.files.count, 1)
        XCTAssertEqual(go.files.first?.originalRelativePath,
                       "Library/Application Support/go/env")
    }

    func testScannerDoesNotReadFIFOAsAFile() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: home) }
        let fish = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fish, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(fish.appendingPathComponent("config.fish").path, 0o600), 0)

        let items = Scanner(home: home, lastBackupHashes: [:]).scan()
        let item = try XCTUnwrap(items.first { $0.id == "fish" })
        XCTAssertTrue(item.files.isEmpty)
    }

    func testEnvironmentReportContainsPathsD() throws {
        let fileManager = FileManager.default
        let etc = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTestEtc-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: etc) }
        try fileManager.createDirectory(
            at: etc.appendingPathComponent("paths.d"), withIntermediateDirectories: true)
        try "/usr/local/bin\n/usr/bin\n".write(
            to: etc.appendingPathComponent("paths"), atomically: true, encoding: .utf8)
        try "/opt/homebrew/bin\n".write(
            to: etc.appendingPathComponent("paths.d/homebrew"),
            atomically: true, encoding: .utf8)

        let report = EnvironmentReport.generate(
            etcDirectory: etc,
            launchctlValues: [
                "PATH": "/usr/bin:/bin", "JAVA_HOME": nil,
                "HOME": "/Users/private-home-must-not-leak",
                "USER": "private-user-must-not-leak",
            ],
            toolVersions: [("go", "go version go1.25.0 darwin/amd64"),
                           ("brew", nil)])
        XCTAssertTrue(report.contains("/opt/homebrew/bin"))
        XCTAssertTrue(report.contains("homebrew"))
        XCTAssertTrue(report.contains("PATH=/usr/bin:/bin"))
        XCTAssertTrue(report.contains("JAVA_HOME=(not set"))
        XCTAssertTrue(report.contains("仅供核对"))
        XCTAssertTrue(report.contains("go: go version go1.25.0"))
        XCTAssertTrue(report.contains("brew: (not found"))
        XCTAssertTrue(report.contains("Machine / 机器: (redacted / 已脱敏)"))
        XCTAssertTrue(report.contains("HOME=(redacted / 已脱敏)"))
        XCTAssertTrue(report.contains("USER=(redacted / 已脱敏)"))
        XCTAssertFalse(report.contains("private-home-must-not-leak"))
        XCTAssertFalse(report.contains("private-user-must-not-leak"))
    }

    func testEnvironmentReportSkipsLinksNonRegularAndOversizedFiles() throws {
        let fileManager = FileManager.default
        let etc = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTestEtc-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: etc) }
        let pathsD = etc.appendingPathComponent("paths.d")
        try fileManager.createDirectory(at: pathsD, withIntermediateDirectories: true)
        try "/usr/bin\n".write(to: etc.appendingPathComponent("paths"),
                              atomically: true, encoding: .utf8)
        try "/opt/safe/bin\n".write(to: pathsD.appendingPathComponent("safe"),
                                   atomically: true, encoding: .utf8)

        let secret = "ENVIRONMENT_REPORT_SECRET_MUST_NOT_LEAK"
        let secretURL = etc.appendingPathComponent("secret-target")
        try secret.write(to: secretURL, atomically: true, encoding: .utf8)
        try fileManager.createSymbolicLink(
            atPath: pathsD.appendingPathComponent("linked").path,
            withDestinationPath: secretURL.path)
        try Data(repeating: 65, count: EnvironmentReport.maxFileBytes + 1)
            .write(to: pathsD.appendingPathComponent("oversized"))
        try fileManager.createDirectory(
            at: pathsD.appendingPathComponent("directory"), withIntermediateDirectories: true)
        try secret.write(to: pathsD.appendingPathComponent("directory/secret"),
                         atomically: true, encoding: .utf8)
        XCTAssertEqual(mkfifo(pathsD.appendingPathComponent("fifo").path, 0o600), 0)

        let report = EnvironmentReport.generate(
            etcDirectory: etc, launchctlValues: [:], toolVersions: [])
        XCTAssertTrue(report.contains("/opt/safe/bin"))
        XCTAssertFalse(report.contains(secret))
        XCTAssertFalse(report.contains(String(repeating: "A", count: 100)))
        XCTAssertTrue(report.contains("-- linked --"))
        XCTAssertTrue(report.contains("-- oversized --"))
        XCTAssertTrue(report.contains("-- fifo --"))
        XCTAssertTrue(report.contains("unreadable or skipped"))
    }

    func testVersionProbeUsesOnlyTrustedDirectoriesAndMinimalEnvironment() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateProbe-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let failing = root.appendingPathComponent("failing")
        let trusted = root.appendingPathComponent("trusted")
        let untrusted = root.appendingPathComponent("untrusted")
        for directory in [failing, trusted, untrusted] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try writeExecutable("""
        #!/bin/sh
        echo 'go version nonzero-must-not-be-accepted'
        exit 1
        """, to: failing.appendingPathComponent("go"))
        try writeExecutable("""
        #!/bin/sh
        [ -z "${NODE_OPTIONS+x}" ] || exit 40
        [ -z "${JAVA_TOOL_OPTIONS+x}" ] || exit 41
        [ -z "${AWS_SECRET_ACCESS_KEY+x}" ] || exit 42
        [ -z "${DYLD_INSERT_LIBRARIES+x}" ] || exit 43
        [ -z "${ZIPOPT+x}" ] || exit 44
        printf '%s\n' 'go version trusted-and-clean'
        """, to: trusted.appendingPathComponent("go"))

        let marker = root.appendingPathComponent("untrusted-was-executed")
        try writeExecutable("""
        #!/bin/sh
        /usr/bin/touch \(shellQuote(marker.path))
        printf '%s\n' 'go version malicious-PATH-tool'
        """, to: untrusted.appendingPathComponent("go"))
        let inherited = [
            "PATH": untrusted.path,
            "NODE_OPTIONS": "--require=malicious",
            "JAVA_TOOL_OPTIONS": "-javaagent:malicious.jar",
            "AWS_SECRET_ACCESS_KEY": "must-not-be-forwarded",
            "DYLD_INSERT_LIBRARIES": "malicious.dylib",
            "ZIPOPT": "-TT malicious",
        ]
        let results = EnvironmentReport.probeToolVersions(
            trustedDirectories: [failing.path, trusted.path],
            probes: [("go", ["version"])],
            inheritedEnvironment: inherited,
            perProbeTimeout: 2, totalTimeout: 5)
        XCTAssertEqual(results.first?.version, "go version trusted-and-clean")
        XCTAssertFalse(fileManager.fileExists(atPath: marker.path))

        let noTrustedDirectories = EnvironmentReport.probeToolVersions(
            trustedDirectories: [], probes: [("go", ["version"])],
            inheritedEnvironment: inherited,
            perProbeTimeout: 0.2, totalTimeout: 0.5)
        XCTAssertNil(noTrustedDirectories.first?.version)
        XCTAssertFalse(fileManager.fileExists(atPath: marker.path))
    }

    func testVersionProbeDrainsLargeStdoutAndStderrWithoutDeadlock() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateProbe-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try writeExecutable("""
        #!/bin/sh
        i=0
        while [ "$i" -lt 3000 ]; do
            printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' >&2
            i=$((i + 1))
        done
        printf '%s\n' 'go version large-pipes-safe'
        """, to: root.appendingPathComponent("go"))

        let results = EnvironmentReport.probeToolVersions(
            trustedDirectories: [root.path], probes: [("go", ["version"])],
            inheritedEnvironment: [:], perProbeTimeout: 5, totalTimeout: 5)
        XCTAssertEqual(results.first?.version, "go version large-pipes-safe")
    }

    func testVersionProbeTimeoutKillsProcessGroup() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateProbe-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("grandchild-survived")
        try writeExecutable("""
        #!/bin/sh
        ( /bin/sleep 1; /bin/echo survived > \(shellQuote(marker.path)) ) &
        wait
        """, to: root.appendingPathComponent("go"))

        let start = Date()
        let results = EnvironmentReport.probeToolVersions(
            trustedDirectories: [root.path], probes: [("go", ["version"])],
            inheritedEnvironment: [:], perProbeTimeout: 0.15, totalTimeout: 0.5)
        XCTAssertNil(results.first?.version)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertFalse(fileManager.fileExists(atPath: marker.path),
                       "the grandchild must not finish after the probe timeout")
    }

    func testVersionProbeTotalBudgetLimitsMultipleHungTools() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateProbe-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        for tool in ["go", "node", "npm"] {
            try writeExecutable("#!/bin/sh\n/bin/sleep 10\n",
                                to: root.appendingPathComponent(tool))
        }
        let probes: [(tool: String, arguments: [String])] = [
            ("go", ["version"]), ("node", ["--version"]), ("npm", ["--version"]),
        ]
        let start = Date()
        let results = EnvironmentReport.probeToolVersions(
            trustedDirectories: [root.path], probes: probes,
            inheritedEnvironment: [:], perProbeTimeout: 0.3, totalTimeout: 0.45)
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.allSatisfy { $0.version == nil })
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // MARK: Credential redaction

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func writeExecutable(_ content: String, to url: URL) throws {
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func redactedText(_ text: String, fileName: String,
                              relativePath: String) -> String {
        let result = Redaction.redact(
            data: Data(text.utf8), fileName: fileName, relativePath: relativePath)
        return String(data: result.data, encoding: .utf8) ?? ""
    }

    func testNpmrcRedaction() {
        let text = """
        registry=https://registry.npmmirror.com/
        //registry.npmjs.org/:_authToken=npm_SECRET123
        always-auth=true
        """
        let out = redactedText(text, fileName: ".npmrc", relativePath: ".npmrc")
        XCTAssertFalse(out.contains("npm_SECRET123"))
        XCTAssertTrue(out.contains("_authToken=\(Redaction.placeholder)"))
        XCTAssertTrue(out.contains("registry=https://registry.npmmirror.com/"))
        XCTAssertTrue(out.contains("always-auth=true"))
    }

    func testDockerConfigRedaction() {
        let text = """
        {"auths": {"https://index.docker.io/v1/": {"auth": "dXNlcjpwYXNz"}},
         "credsStore": "osxkeychain",
         "currentContext": "desktop-linux"}
        """
        let out = redactedText(text, fileName: "config.json",
                               relativePath: ".docker/config.json")
        XCTAssertFalse(out.contains("dXNlcjpwYXNz"))
        XCTAssertTrue(out.contains(Redaction.placeholder))
        XCTAssertTrue(out.contains("osxkeychain"))
        XCTAssertTrue(out.contains("desktop-linux"))
    }

    func testSettingsXMLAndPipURLRedaction() {
        let xml = """
        <server><id>nexus</id><username>deploy</username>
        <password>s3cret-pass</password></server>
        """
        let outXML = redactedText(xml, fileName: "settings.xml",
                                  relativePath: ".m2/settings.xml")
        XCTAssertFalse(outXML.contains("s3cret-pass"))
        XCTAssertTrue(outXML.contains("<password>\(Redaction.placeholder)</password>"))
        XCTAssertTrue(outXML.contains("<username>deploy</username>"))

        let pip = "[global]\nindex-url = https://user:p4ss@pypi.example.com/simple\n"
        let outPip = redactedText(pip, fileName: "pip.conf",
                                  relativePath: ".config/pip/pip.conf")
        XCTAssertFalse(outPip.contains("p4ss"))
        XCTAssertTrue(outPip.contains("pypi.example.com/simple"))
    }

    func testRedactedHashStableAcrossTokenRotation() throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: home) }
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        let npmrc = home.appendingPathComponent(".npmrc")
        try "registry=https://r.example.com/\n//r.example.com/:_authToken=TOKEN_A\n"
            .write(to: npmrc, atomically: true, encoding: .utf8)
        let first = Scanner(home: home, lastBackupHashes: [:]).scan()
        let node = try XCTUnwrap(first.first { $0.id == "node" })
        XCTAssertTrue(node.files.first?.redacted == true)

        try "registry=https://r.example.com/\n//r.example.com/:_authToken=TOKEN_B\n"
            .write(to: npmrc, atomically: true, encoding: .utf8)
        let second = Scanner(home: home, lastBackupHashes: ["node": node.itemHash]).scan()
        XCTAssertEqual(second.first { $0.id == "node" }?.changeStatus, .unchanged,
                       "token rotation alone must not report a change")
        XCTAssertEqual(second.first { $0.id == "node" }?.itemHash, node.itemHash)
    }

    func testManifestRedactedFilesCodingAndOldCompatibility() throws {
        let manifest = Manifest(
            formatVersion: 2, createdAt: "", machineName: "", appVersion: "1.1.0",
            items: [ManifestItem(
                id: "node", name: "Node", kind: .standard,
                originalPaths: ["~/.npmrc"],
                files: [ManifestFile(
                    archiveRelativePath: ".npmrc", originalRelativePath: ".npmrc",
                    sha256: "abc", size: 10)],
                itemHash: "hash", redactedFiles: [".npmrc"])],
            hasEnvironmentReport: true)
        let decoded = try Manifest.decoded(from: manifest.encoded())
        XCTAssertEqual(decoded.items.first?.redactedFiles, [".npmrc"])
        XCTAssertTrue(decoded.hasEnvironmentReport)
        // Old manifests without redactedFiles are covered by
        // testOldManifestWithoutNewFieldsDecodes (decodes as empty).
    }

    func testCargoCredentialsExcluded() throws {
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.cargo/credentials.toml"))
        XCTAssertTrue(PathSafety.isSensitive(path: "/Users/x/.config/atuin/key"))
        XCTAssertFalse(PathSafety.isSensitive(path: "/Users/x/.cargo/config.toml"))

        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: home) }
        let cargoDir = home.appendingPathComponent(".cargo")
        try fileManager.createDirectory(at: cargoDir, withIntermediateDirectories: true)
        try "[net]\n".write(to: cargoDir.appendingPathComponent("config.toml"),
                             atomically: true, encoding: .utf8)
        try "[registry]\ntoken = \"secret\"\n".write(
            to: cargoDir.appendingPathComponent("credentials.toml"),
            atomically: true, encoding: .utf8)

        let items = Scanner(home: home, lastBackupHashes: [:]).scan()
        let cargo = try XCTUnwrap(items.first { $0.id == "cargo" })
        XCTAssertEqual(cargo.files.map(\.originalRelativePath), [".cargo/config.toml"])
    }

    func testShellFishNushellAndYAMLCredentialsAreRedacted() {
        let cases = [
            ("export GITHUB_TOKEN=shell_SECRET", ".zshrc", "shell_SECRET"),
            ("set -gx MY_TOKEN fish_SECRET", "config.fish", "fish_SECRET"),
            ("SETUVAR MY_TOKEN:fish_variables_SECRET", "fish_variables", "fish_variables_SECRET"),
            ("$env.MY_TOKEN = nushell_SECRET", "config.nu", "nushell_SECRET"),
            ("- token: yaml_SECRET", "config.yaml", "yaml_SECRET"),
        ]
        for (line, name, secret) in cases {
            let output = redactedText(line, fileName: name, relativePath: name)
            XCTAssertFalse(output.contains(secret), line)
            XCTAssertTrue(output.contains(Redaction.placeholder), line)
        }
    }

    func testBOMYarnAuthorizationAndMultilineCredentialsAreRedacted() {
        let bom = "\u{FEFF}//registry.npmjs.org/:_authToken=BOM_SECRET\n"
        let bomOutput = redactedText(bom, fileName: ".npmrc", relativePath: ".npmrc")
        XCTAssertFalse(bomOutput.contains("BOM_SECRET"))
        XCTAssertTrue(bomOutput.contains(Redaction.placeholder))

        let yarn = "npmAuthIdent: \"yarn_USER:yarn_PASSWORD\"\n"
        let yarnOutput = redactedText(
            yarn, fileName: ".yarnrc.yml", relativePath: ".yarnrc.yml")
        XCTAssertFalse(yarnOutput.contains("yarn_USER:yarn_PASSWORD"))
        XCTAssertTrue(yarnOutput.contains(Redaction.placeholder))

        let header = "Authorization: Bearer header_SECRET"
        XCTAssertFalse(redactedText(
            header, fileName: "headers.txt", relativePath: "headers.txt")
            .contains("header_SECRET"))

        let block = "token: |\n  multiline_SECRET\n"
        XCTAssertFalse(redactedText(
            block, fileName: "config.yaml", relativePath: "config.yaml")
            .contains("multiline_SECRET"))
    }

    func testDynamicShellReferenceSurvivesButJSONLiteralIsRedacted() {
        let dynamic = "export GITHUB_TOKEN=\"$GITHUB_TOKEN\""
        XCTAssertEqual(redactedText(
            dynamic, fileName: ".zshrc", relativePath: ".zshrc"), dynamic)

        let json = "{\"password\":\"$3cret\"}"
        let output = redactedText(json, fileName: "config.json", relativePath: "config.json")
        XCTAssertFalse(output.contains("$3cret"))
        XCTAssertTrue(output.contains(Redaction.placeholder))

        let fallback = "export GITHUB_TOKEN=\"${GITHUB_TOKEN:-shell_SECRET}\""
        let fallbackOutput = redactedText(
            fallback, fileName: ".zshrc", relativePath: ".zshrc")
        XCTAssertFalse(fallbackOutput.contains("shell_SECRET"))
        XCTAssertTrue(fallbackOutput.contains(Redaction.placeholder))
    }

    func testJSONProxyCredentialsAndDuplicateKeysArePreservedSafely() {
        let json = """
        {"token":"JSON_SECRET","http.proxy":"https://user:PROXY_SECRET@proxy.example.com:8080",
         "visible":"first","visible":"second"}
        """
        let output = redactedText(json, fileName: "settings.json", relativePath: "settings.json")
        XCTAssertFalse(output.contains("JSON_SECRET"))
        XCTAssertFalse(output.contains("PROXY_SECRET"))
        XCTAssertTrue(output.contains("proxy.example.com"))
        XCTAssertTrue(output.contains("first"))
        XCTAssertTrue(output.contains("second"))
        XCTAssertEqual(output.components(separatedBy: "\"visible\"").count - 1, 2)

        let escapedJSON = #"{"http.proxy":"https:\/\/user:ESCAPED_PROXY_SECRET@proxy.example.com","channel":"https:\/\/conda.anaconda.org\/t\/ESCAPED_CONDA_SECRET\/private"}"#
        let escapedOutput = redactedText(
            escapedJSON, fileName: "settings.json", relativePath: "settings.json")
        XCTAssertFalse(escapedOutput.contains("ESCAPED_PROXY_SECRET"))
        XCTAssertFalse(escapedOutput.contains("ESCAPED_CONDA_SECRET"))
        XCTAssertTrue(escapedOutput.contains("proxy.example.com"))
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(escapedOutput.utf8)))
    }

    // MARK: Localization

    func testLanguagePreferenceOverridesSystem() {
        XCTAssertEqual(L10n.t("tab.backup", .zhHans), "备份")
        XCTAssertEqual(L10n.t("tab.backup", .en), "Backup")
        XCTAssertTrue(L10n.isChinese(.zhHans))
        XCTAssertFalse(L10n.isChinese(.en))
        let automatic = L10n.t("tab.backup", .auto)
        XCTAssertTrue(automatic == "备份" || automatic == "Backup")
    }

    func testCriticalLocalizationKeysHaveBothLanguages() {
        let keys = [
            "appName", "tab.backup", "tab.restore", "settings", "language",
            "cat.input", "cat.shell", "cat.editor", "cat.dev", "cat.env", "cat.custom",
            "searchPlaceholder", "noSearchResults", "redactedBadge", "redactedRestoreNote",
            "rescan", "selectAll", "selectNone", "addCustom", "removeCustom",
            "changed", "unchanged", "neverBackedUp", "unavailable",
            "destination", "startBackup", "backingUp", "backupSuccess", "backupFailed",
            "chooseZip", "startRestore", "restoring", "confirmRestoreTitle",
            "confirmRestoreMessage", "restoreSuccess", "restoreFailed", "restoredFiles",
            "skippedFiles", "preRestoreSaved", "rimeRestorePrompt", "error",
            "customOutsideHome", "customSensitive", "customAlreadyAdded",
        ]
        for key in keys {
            let chinese = L10n.t(key, .zhHans)
            let english = L10n.t(key, .en)
            XCTAssertNotEqual(chinese, key, "missing zh-Hans key: \(key)")
            XCTAssertNotEqual(english, key, "missing English key: \(key)")
            XCTAssertFalse(chinese.isEmpty, key)
            XCTAssertFalse(english.isEmpty, key)
        }
        XCTAssertEqual(L10n.t("test.key.that.does.not.exist", .en),
                       "test.key.that.does.not.exist")
    }

    @MainActor
    func testRescanPreservesUserDeselection() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let fish = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fish, withIntermediateDirectories: true)
        try "v1\n".write(to: fish.appendingPathComponent("config.fish"),
                        atomically: true, encoding: .utf8)
        let state = AppState(
            home: home, store: StateStore(directory: root.appendingPathComponent("state")))

        state.scan()
        for _ in 0..<500 where state.isBusy || !state.hasScanned {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(state.isBusy)
        XCTAssertTrue(state.selectedIDs.contains("fish"))
        state.selectedIDs.remove("fish")

        state.scan()
        for _ in 0..<500 where state.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(state.isBusy)
        XCTAssertFalse(state.selectedIDs.contains("fish"),
                       "a rescan must not reselect an item the user explicitly deselected")
    }

    @MainActor
    func testAppStateBackupFailureRestoresBusyStateAndShowsError() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let fish = home.appendingPathComponent(".config/fish")
        try fileManager.createDirectory(at: fish, withIntermediateDirectories: true)
        try "v1\n".write(to: fish.appendingPathComponent("config.fish"),
                        atomically: true, encoding: .utf8)
        let state = AppState(
            home: home, store: StateStore(directory: root.appendingPathComponent("state")))
        state.scan()
        for _ in 0..<500 where state.isBusy || !state.hasScanned {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let destination = root.appendingPathComponent("not-a-directory")
        try "file".write(to: destination, atomically: true, encoding: .utf8)
        state.destinationURL = destination

        state.performBackup()
        for _ in 0..<500 where state.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(state.isBusy)
        XCTAssertEqual(state.alertTitle, L10n.t("backupFailed", state.language))
        XCTAssertNotNil(state.alertMessage)
    }

    @MainActor
    func testLanguagePreferencePersistsAcrossAppStateInstances() {
        let defaults = UserDefaults.standard
        let key = "languagePreference"
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = AppState(home: root, store: StateStore(directory: root))
        first.language = .en
        let second = AppState(home: root, store: StateStore(directory: root))
        XCTAssertEqual(second.language, .en)
        second.language = .zhHans
        let third = AppState(home: root, store: StateStore(directory: root))
        XCTAssertEqual(third.language, .zhHans)
    }
}

final class GhosttyConfigEditorTests: XCTestCase {

    func testKeyValueDocumentPreservesCommentsAndUnknownKeys() throws {
        let original = """
        # my ghostty config
        theme = Catppuccin Mocha
        unknown-key = keep-me

        font-size = 13 # main font
        """
        let document = KeyValueDocument(text: original + "\n")
        XCTAssertEqual(try document.value(forKey: "theme"), "Catppuccin Mocha")
        XCTAssertNil(try document.value(forKey: "cursor-style"))

        let updated = try document.applying(changes: [
            "font-size": "14.5",
            "cursor-style": "bar",
            "theme": nil,
        ])
        XCTAssertEqual(updated.text, """
        # my ghostty config
        unknown-key = keep-me

        font-size = 14.5 # main font
        cursor-style = bar

        """)
    }

    func testKeyValueDocumentRejectsDuplicateKeys() {
        let document = KeyValueDocument(text: "font-size = 13\nfont-size = 14\n")
        XCTAssertThrowsError(try document.value(forKey: "font-size"))
        XCTAssertThrowsError(try document.applying(changes: ["font-size": "15"]))
    }

    func testEditEngineSaveBackupRollbackAndConflict() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateGhosttyTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let store = root.appendingPathComponent("store")
        let configURL = home.appendingPathComponent(".config/ghostty/config.ghostty")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try "font-size = 13\n".write(to: configURL, atomically: true, encoding: .utf8)

        let engine = ConfigEditEngine(home: home, storeDirectory: store)
        let loaded = try engine.load(url: configURL)
        XCTAssertTrue(loaded.exists)
        let backup = try engine.save(
            loaded: loaded, newText: "font-size = 15\n", toolID: "ghostty")
        XCTAssertNotNil(backup)
        XCTAssertEqual(
            try String(contentsOf: configURL, encoding: .utf8), "font-size = 15\n")
        XCTAssertEqual(
            try String(contentsOf: XCTUnwrap(backup), encoding: .utf8),
            "font-size = 13\n")

        // External change after load must block the next save.
        let stale = try engine.load(url: configURL)
        try "font-size = 16\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try engine.save(
            loaded: stale, newText: "font-size = 17\n", toolID: "ghostty"))

        // Rollback restores the PreEdit backup (the pre-save 13), and the
        // externally written 16 is itself backed up first.
        let current = try engine.load(url: configURL)
        try engine.rollback(
            backupURL: XCTUnwrap(engine.latestBackup(toolID: "ghostty", for: configURL)),
            loaded: current, toolID: "ghostty")
        XCTAssertEqual(
            try String(contentsOf: configURL, encoding: .utf8), "font-size = 13\n")
        XCTAssertEqual(
            try String(
                contentsOf: XCTUnwrap(engine.latestBackup(toolID: "ghostty", for: configURL)),
                encoding: .utf8),
            "font-size = 16\n")
    }

    func testEditEngineCreatesMissingFileAndRejectsOutsideHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateGhosttyTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let engine = ConfigEditEngine(
            home: home, storeDirectory: root.appendingPathComponent("store"))
        let configURL = GhosttyConfig.defaultCreateURL(home: home)
        let loaded = try engine.load(url: configURL)
        XCTAssertFalse(loaded.exists)
        let backup = try engine.save(
            loaded: loaded, newText: "theme = Dracula\n", toolID: "ghostty")
        XCTAssertNil(backup)
        XCTAssertEqual(
            try String(contentsOf: configURL, encoding: .utf8), "theme = Dracula\n")

        XCTAssertThrowsError(try engine.load(
            url: root.appendingPathComponent("outside/config.ghostty")))
    }
}

final class HelixConfigEditorTests: XCTestCase {

    func testTomlDocumentPreservesCommentsAndUnknownKeys() throws {
        let original = """
        # helix config
        theme = "dracula"
        unknown-top = 1

        [editor]
        line-number = "relative"
        bufferline = "multiple"

        [keys.normal]
        space = "file_picker"
        """
        let (values, readOnly) = ConfigTool.helix.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(values["theme"] ?? nil, "dracula")
        XCTAssertEqual(values["editor.line-number"] ?? nil, "relative")
        XCTAssertNil(values["editor.mouse"] ?? nil)

        let updated = try ConfigTool.helix.applying(changes: [
            "editor.line-number": "absolute",
            "editor.mouse": "false",
            "theme": nil,
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        # helix config
        unknown-top = 1

        [editor]
        line-number = "absolute"
        bufferline = "multiple"
        mouse = false

        [keys.normal]
        space = "file_picker"

        """)
    }

    func testTomlDocumentCreatesMissingSections() throws {
        let updated = try ConfigTool.helix.applying(changes: [
            "theme": "onedark",
            "editor.cursorline": "true",
            "editor.lsp.display-messages": "true",
            "editor.rulers": "[80, 120]",
        ], to: "")
        XCTAssertEqual(updated, """
        theme = "onedark"

        [editor]
        cursorline = true
        rulers = [80, 120]

        [editor.lsp]
        display-messages = true

        """)
        let (values, _) = ConfigTool.helix.readValues(text: updated)
        XCTAssertEqual(values["editor.rulers"] ?? nil, "[80, 120]")
        XCTAssertEqual(values["editor.lsp.display-messages"] ?? nil, "true")
    }

    func testTomlDocumentMarksTableAndDottedKeysReadOnly() {
        let table = """
        [editor]
        auto-save = { focus-lost = true }
        """
        let (_, tableReadOnly) = ConfigTool.helix.readValues(text: table)
        XCTAssertEqual(tableReadOnly["editor.auto-save"], "config.unsupportedValue")

        let dotted = "editor.line-number = \"relative\"\n"
        let (_, dottedReadOnly) = ConfigTool.helix.readValues(text: dotted)
        XCTAssertEqual(
            dottedReadOnly["editor.line-number"], "config.unsupportedValue")

        let duplicate = """
        [editor]
        mouse = true
        mouse = false
        """
        let (_, duplicateReadOnly) = ConfigTool.helix.readValues(text: duplicate)
        XCTAssertEqual(duplicateReadOnly["editor.mouse"], "config.duplicateKey")
    }
}

final class GhosttyFontListTests: XCTestCase {

    func testFontFamilyFallbackChainRoundTrip() throws {
        let original = """
        theme = Catppuccin Mocha
        font-family = JetBrains Mono
        font-family = PingFang SC
        font-size = 18
        """
        let (values, readOnly) = ConfigTool.ghostty.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(
            values["font-family"] ?? nil, "JetBrains Mono\nPingFang SC")

        let updated = try ConfigTool.ghostty.applying(changes: [
            "font-family": "Maple Mono\nPingFang SC\nSymbols Nerd Font",
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        theme = Catppuccin Mocha
        font-family = Maple Mono
        font-family = PingFang SC
        font-family = Symbols Nerd Font
        font-size = 18

        """)

        let cleared = try ConfigTool.ghostty.applying(
            changes: ["font-family": nil], to: original + "\n")
        XCTAssertEqual(cleared, "theme = Catppuccin Mocha\nfont-size = 18\n")
    }

    func testThemeOptionsFallbackWhenNothingInstalled() {
        let emptyHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateNoThemes-\(UUID().uuidString)")
        // Helix runtime themes may exist on the test machine; the fallback
        // contract is only that options are never empty.
        XCTAssertFalse(ConfigTool.helix.themeOptions(home: emptyHome).isEmpty)
        XCTAssertFalse(ConfigTool.ghostty.themeOptions(home: emptyHome).isEmpty)
    }
}

final class NpmGoConfigEditorTests: XCTestCase {

    func testNpmPreservesCredentialLines() throws {
        let original = """
        registry=https://registry.npmmirror.com/
        //registry.npmjs.org/:_authToken=npm_secretvalue
        # comment
        """
        let (values, readOnly) = ConfigTool.npm.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(
            values["registry"] ?? nil, "https://registry.npmmirror.com/")

        let updated = try ConfigTool.npm.applying(changes: [
            "registry": "https://registry.npmjs.org/",
            "save-exact": "true",
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        registry=https://registry.npmjs.org/
        //registry.npmjs.org/:_authToken=npm_secretvalue
        # comment
        save-exact=true

        """)
        // The diff only contains changed lines, never the credential.
        let diff = KeyValueDocument.diffLines(old: original + "\n", new: updated)
        XCTAssertFalse(diff.joined().contains("npm_secretvalue"))
    }

    func testGoEnvRoundTrip() throws {
        let original = """
        GO111MODULE=on
        GOPROXY=https://goproxy.cn,direct
        GOSUMDB=sum.golang.org
        """
        let (values, readOnly) = ConfigTool.go.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(values["GOPROXY"] ?? nil, "https://goproxy.cn,direct")

        let updated = try ConfigTool.go.applying(changes: [
            "GOPROXY": "https://proxy.golang.org,direct",
            "GOTOOLCHAIN": "local",
            "GO111MODULE": nil,
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        GOPROXY=https://proxy.golang.org,direct
        GOSUMDB=sum.golang.org
        GOTOOLCHAIN=local

        """)
    }
}

final class KittyConfigEditorTests: XCTestCase {

    func testSpaceSeparatedRoundTrip() throws {
        let original = """
        # kitty config
        font_family JetBrains Mono
        font_size 13.0 # bigger
        include themes/mocha.conf
        map ctrl+shift+t new_tab
        enable_audio_bell yes
        """
        let (values, readOnly) = ConfigTool.kitty.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(values["font_family"] ?? nil, "JetBrains Mono")
        XCTAssertEqual(values["font_size"] ?? nil, "13.0")
        XCTAssertEqual(values["enable_audio_bell"] ?? nil, "yes")

        let updated = try ConfigTool.kitty.applying(changes: [
            "font_size": "14",
            "enable_audio_bell": "no",
            "cursor_shape": "beam",
            "font_family": nil,
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        # kitty config
        font_size 14 # bigger
        include themes/mocha.conf
        map ctrl+shift+t new_tab
        enable_audio_bell no
        cursor_shape beam

        """)
    }

    func testDuplicateKeyIsReadOnly() {
        let (values, readOnly) = ConfigTool.kitty.readValues(
            text: "font_size 12\nfont_size 13\n")
        XCTAssertNil(values["font_size"] ?? nil)
        XCTAssertEqual(readOnly["font_size"], "config.duplicateKey")
    }
}

final class ShellSnippetTests: XCTestCase {

    func testFishRoundTrip() throws {
        let created = try ConfigTool.fish.applying(changes: [
            "EDITOR": "hx",
            "path": "/opt/local/bin\n$HOME/.local/bin",
            "alias": "ll=ls -la\ngs=git status",
        ], to: "")
        XCTAssertEqual(created, """
        # Managed by ConfigMate. Edit via ConfigMate's Config tab; other lines are preserved.
        set -gx EDITOR 'hx'
        alias ll 'ls -la'
        alias gs 'git status'
        fish_add_path '/opt/local/bin'
        fish_add_path "$HOME/.local/bin"

        """)
        let (values, readOnly) = ConfigTool.fish.readValues(text: created)
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(values["EDITOR"] ?? nil, "hx")
        XCTAssertEqual(values["path"] ?? nil, "/opt/local/bin\n$HOME/.local/bin")
        XCTAssertEqual(values["alias"] ?? nil, "ll=ls -la\ngs=git status")
    }

    func testZshRoundTripPreservesUnknownLines() throws {
        let original = """
        # Managed by ConfigMate. Edit via ConfigMate's Config tab; other lines are preserved.
        export EDITOR='vim'
        export PATH='/opt/local/bin':"$PATH"
        export PATH='/usr/local/bin':"$PATH"
        alias ll='ls -la'
        my_custom_function() { echo hi; }
        """
        let (values, _) = ConfigTool.zsh.readValues(text: original + "\n")
        XCTAssertEqual(values["EDITOR"] ?? nil, "vim")
        // First listed entry has highest priority.
        XCTAssertEqual(values["path"] ?? nil, "/usr/local/bin\n/opt/local/bin")

        let updated = try ConfigTool.zsh.applying(changes: [
            "EDITOR": "hx",
            "alias": "ll=ls -lah",
        ], to: original + "\n")
        XCTAssertTrue(updated.contains("export EDITOR='hx'"))
        XCTAssertTrue(updated.contains("alias ll='ls -lah'"))
        XCTAssertTrue(updated.contains("my_custom_function() { echo hi; }"))
    }

    func testQuotingEscapesSingleQuotes() throws {
        let created = try ConfigTool.zsh.applying(
            changes: ["alias": "say=echo 'hi'"], to: "")
        XCTAssertTrue(created.contains("alias say='echo '\\''hi'\\'''"))
        let (values, _) = ConfigTool.zsh.readValues(text: created)
        XCTAssertEqual(values["alias"] ?? nil, "say=echo 'hi'")
    }
}

final class ShellImportTests: XCTestCase {

    func testFishScan() {
        let text = """
        alias ls="ls -aFGhl"
        fish_add_path /opt/local/bin /opt/local/sbin
        fish_add_path "$HOME/.opencode/bin"
        fish_add_path --path --prepend "$JAVA_HOME/bin" "$NODE_HOME/bin"
        set -gx EDITOR hx
        # alias ignored=1
        function foo; echo bar; end
        """
        let found = ShellImport.scan(text: text, shell: .fish, sourceName: "config.fish")
        XCTAssertEqual(found.map { "\($0.field)=\($0.value)" }, [
            "alias=ls=ls -aFGhl",
            "path=/opt/local/bin",
            "path=/opt/local/sbin",
            "path=$HOME/.opencode/bin",
            "path=$JAVA_HOME/bin",
            "path=$NODE_HOME/bin",
            "EDITOR=hx",
        ])
    }

    func testZshScan() {
        let text = """
        export PATH=/Users/handy/.opencode/bin:$PATH
        export EDITOR='hx'
        alias ll='ls -la'
        export SECRET_TOKEN=abc
        source ~/.something
        """
        let found = ShellImport.scan(text: text, shell: .zsh, sourceName: ".zshrc")
        XCTAssertEqual(found.map { "\($0.field)=\($0.value)" }, [
            "path=/Users/handy/.opencode/bin",
            "EDITOR=hx",
            "alias=ll=ls -la",
        ])
    }
}

final class KeybindEditorTests: XCTestCase {

    func testGhosttyKeybindRoundTrip() throws {
        let original = """
        theme = Catppuccin Mocha
        keybind = cmd+d=new_split:right
        keybind = cmd+shift+d=new_split:down
        font-size = 18
        """
        let (values, readOnly) = ConfigTool.ghostty.readValues(text: original + "\n")
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(
            values["keybind"] ?? nil,
            "cmd+d=new_split:right\ncmd+shift+d=new_split:down")

        let updated = try ConfigTool.ghostty.applying(changes: [
            "keybind": "cmd+d=new_split:right\ncmd+t=new_tab",
        ], to: original + "\n")
        XCTAssertEqual(updated, """
        theme = Catppuccin Mocha
        keybind = cmd+d=new_split:right
        keybind = cmd+t=new_tab
        font-size = 18

        """)
    }

    func testKittyMapRoundTrip() throws {
        let original = """
        font_size 13
        map ctrl+shift+t new_tab
        map ctrl+shift+w close_tab
        """
        let (values, _) = ConfigTool.kitty.readValues(text: original + "\n")
        XCTAssertEqual(
            values["map"] ?? nil,
            "ctrl+shift+t new_tab\nctrl+shift+w close_tab")

        let updated = try ConfigTool.kitty.applying(
            changes: ["map": "ctrl+shift+t new_tab"], to: original + "\n")
        XCTAssertEqual(updated, "font_size 13\nmap ctrl+shift+t new_tab\n")
    }
}

final class KeybindFormatTests: XCTestCase {

    func testFormatModifiersAndKey() {
        let cmd: UInt = 1 << 20
        let shift: UInt = 1 << 17
        let ctrl: UInt = 1 << 18
        XCTAssertEqual(
            KeybindFormat.format(
                modifierFlagsRawValue: cmd | shift, keyCode: 2,
                charactersIgnoringModifiers: "D"),
            "shift+cmd+d")
        XCTAssertEqual(
            KeybindFormat.format(
                modifierFlagsRawValue: ctrl, keyCode: 17,
                charactersIgnoringModifiers: "t"),
            "ctrl+t")
        XCTAssertEqual(
            KeybindFormat.format(
                modifierFlagsRawValue: cmd, keyCode: 36,
                charactersIgnoringModifiers: "\r"),
            "cmd+enter")
        XCTAssertEqual(
            KeybindFormat.format(
                modifierFlagsRawValue: 0, keyCode: 53,
                charactersIgnoringModifiers: nil),
            "escape")
    }
}

final class BugfixBatch1Tests: XCTestCase {

    func testShellQuoteEscapesCommandSubstitution() throws {
        let created = try ConfigTool.zsh.applying(
            changes: ["path": "$(touch /tmp/pwn)\n$HOME/bin\n${JAVA_HOME}/bin"],
            to: "")
        XCTAssertTrue(created.contains("'\\$(touch /tmp/pwn)'") == false)
        XCTAssertTrue(created.contains("\"\\$(touch /tmp/pwn)\""))
        XCTAssertTrue(created.contains("\"$HOME/bin\""))
        XCTAssertTrue(created.contains("\"${JAVA_HOME}/bin\""))
        let (values, _) = ConfigTool.zsh.readValues(text: created)
        XCTAssertEqual(
            values["path"] ?? nil,
            "$(touch /tmp/pwn)\n$HOME/bin\n${JAVA_HOME}/bin")
    }

    func testAliasNameInjectionRejected() {
        XCTAssertThrowsError(try ConfigTool.fish.applying(
            changes: ["alias": "x;rm -rf ~/y=ls"], to: ""))
        XCTAssertNoThrow(try ConfigTool.fish.applying(
            changes: ["alias": "ll=ls -la"], to: ""))
    }

    func testTomlInlineTableIsReadOnly() throws {
        let text = "editor = { line-number = \"relative\" }\n"
        let (_, readOnly) = ConfigTool.helix.readValues(text: text)
        XCTAssertEqual(readOnly["editor.line-number"], "config.unsupportedValue")
        XCTAssertThrowsError(try ConfigTool.helix.applying(
            changes: ["editor.line-number": "absolute"], to: text))
    }

    func testTomlDottedKeyInSectionIsReadOnly() {
        let text = "[editor]\nlsp.display-messages = true\n"
        let (_, readOnly) = ConfigTool.helix.readValues(text: text)
        XCTAssertEqual(
            readOnly["editor.lsp.display-messages"], "config.unsupportedValue")
    }

    func testTomlMultilineArrayIsReadOnly() {
        let text = "[editor]\nrulers = [\n  80,\n]\n"
        let (_, readOnly) = ConfigTool.helix.readValues(text: text)
        XCTAssertEqual(readOnly["editor.rulers"], "config.unsupportedValue")
    }

    func testInvalidNumberRejected() {
        XCTAssertThrowsError(try ConfigTool.ghostty.applying(
            changes: ["font-size": "abc"], to: ""))
        XCTAssertThrowsError(try ConfigTool.ghostty.applying(
            changes: ["font-size": "999"], to: ""))
        XCTAssertThrowsError(try ConfigTool.helix.applying(
            changes: ["editor.rulers": "[80,,]"], to: ""))
    }

    func testBackupIsPerFile() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigMateTest-\(UUID().uuidString)")
        let store = home.appendingPathComponent("store")
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = ConfigEditEngine(home: home, storeDirectory: store)
        let fileA = home.appendingPathComponent("config")
        let fileB = home.appendingPathComponent("config.ghostty")
        try "a=1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "b=2\n".write(to: fileB, atomically: true, encoding: .utf8)
        try engine.save(
            loaded: engine.load(url: fileA), newText: "a=9\n", toolID: "ghostty")
        XCTAssertNotNil(engine.latestBackup(toolID: "ghostty", for: fileA))
        XCTAssertNil(engine.latestBackup(toolID: "ghostty", for: fileB))
        let backup = try XCTUnwrap(
            engine.latestBackup(toolID: "ghostty", for: fileA))
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "a=1\n")
    }
}

final class BugfixBatch34Tests: XCTestCase {

    func testImportScanIgnoresCommentsAndBlocks() {
        let text = """
        fish_add_path /opt/local/bin # work
        if test -d /tmp
            fish_add_path /conditional/bin
        end
        set -g EDITOR vim
        set -gx PAGER less
        export EDITOR=hx # comment
        """
        let fish = ShellImport.scan(text: text, shell: .fish, sourceName: "config.fish")
        XCTAssertEqual(fish.map { "\($0.field)=\($0.value)" }, [
            "path=/opt/local/bin", "PAGER=less",
        ])
    }

    func testTildePathExpandsViaHome() throws {
        let created = try ConfigTool.zsh.applying(
            changes: ["path": "~/bin"], to: "")
        XCTAssertTrue(created.contains("\"$HOME/bin\""))
    }

    func testTomlQuotedValueWithComment() throws {
        let text = "theme = \"ayu_mirage\" # my theme\n"
        let (values, readOnly) = ConfigTool.helix.readValues(text: text)
        XCTAssertTrue(readOnly.isEmpty)
        XCTAssertEqual(values["theme"] ?? nil, "ayu_mirage")
        let updated = try ConfigTool.helix.applying(
            changes: ["theme": "nord"], to: text)
        XCTAssertEqual(updated, "theme = \"nord\" # my theme\n")
    }

    func testCRLFAndBOM() throws {
        let text = "\u{FEFF}theme = Catppuccin Mocha\r\nfont-size = 18\r\n"
        let (values, _) = ConfigTool.ghostty.readValues(text: text)
        XCTAssertEqual(values["theme"] ?? nil, "Catppuccin Mocha")
        XCTAssertEqual(values["font-size"] ?? nil, "18")
    }

    func testDiffRedactsCredentials() {
        let diff = KeyValueDocument.diffLines(
            old: "registry=https://user:pass@example.com/\n",
            new: "registry=https://registry.npmjs.org/\n")
        XCTAssertFalse(diff.joined().contains("pass"))
        XCTAssertTrue(diff.joined().contains("***"))
    }

    func testNpmSemicolonComment() throws {
        let text = "; comment\nregistry=https://registry.npmjs.org/ ; official\n"
        let (values, _) = ConfigTool.npm.readValues(text: text)
        XCTAssertEqual(values["registry"] ?? nil, "https://registry.npmjs.org/")
    }

    func testKeybindListPreservesComments() throws {
        let text = """
        keybind = cmd+d=new_split:right # split
        keybind = cmd+t=new_tab # tab
        """
        let updated = try ConfigTool.ghostty.applying(changes: [
            "keybind": "cmd+d=new_split:right\ncmd+shift+t=new_tab",
        ], to: text)
        XCTAssertTrue(updated.contains("# split"))
        XCTAssertTrue(updated.contains("# tab"))
    }
}
