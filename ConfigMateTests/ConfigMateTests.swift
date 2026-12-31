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
        XCTAssertEqual(manifest.items.first?.files.count, 1)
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
            launchctlValues: ["PATH": "/usr/bin:/bin", "JAVA_HOME": nil],
            toolVersions: [("go", "go version go1.25.0 darwin/amd64"),
                           ("brew", nil)])
        XCTAssertTrue(report.contains("/opt/homebrew/bin"))
        XCTAssertTrue(report.contains("homebrew"))
        XCTAssertTrue(report.contains("PATH=/usr/bin:/bin"))
        XCTAssertTrue(report.contains("JAVA_HOME=(not set"))
        XCTAssertTrue(report.contains("仅供核对"))
        XCTAssertTrue(report.contains("go: go version go1.25.0"))
        XCTAssertTrue(report.contains("brew: (not found"))
    }

    // MARK: Credential redaction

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

    // MARK: Localization

    func testLanguagePreferenceOverridesSystem() {
        XCTAssertEqual(L10n.t("tab.backup", .zhHans), "备份")
        XCTAssertEqual(L10n.t("tab.backup", .en), "Backup")
        XCTAssertTrue(L10n.isChinese(.zhHans))
        XCTAssertFalse(L10n.isChinese(.en))
    }
}
