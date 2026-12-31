import Foundation

/// Generates `environment-report.txt`, stored at the root of every backup zip.
///
/// This is a reference snapshot of the machine-level environment (system PATH
/// files and launchctl variables) so a new machine can be compared against
/// the old one. It is never restored automatically: writing `/etc` or
/// launchctl variables would need admin rights and is deliberately out of
/// scope. Shell variables themselves are backed up and restored with the
/// zsh / fish / bash items, and per-tool environment files (Go, direnv,
/// mise, Cargo, …) are regular catalog items in the Environment category.
enum EnvironmentReport {
    static let fileName = "environment-report.txt"

    /// launchctl variables worth recording.
    static let launchctlVariables = [
        "PATH", "JAVA_HOME", "GOPATH", "GOROOT", "ANDROID_HOME",
        "LANG", "LC_ALL", "EDITOR", "SHELL", "HOME", "USER",
    ]

    /// Builds the report. Parameters are injectable for tests; production
    /// reads `/etc` and queries `launchctl getenv`.
    /// Tools whose versions are recorded so a new machine can install the
    /// same set. Probing is best-effort and never fails the backup.
    static let versionProbes: [(tool: String, arguments: [String])] = [
        ("go", ["version"]),
        ("node", ["--version"]),
        ("npm", ["--version"]),
        ("python3", ["--version"]),
        ("java", ["--version"]),
        ("gradle", ["--version"]),
        ("fish", ["--version"]),
        ("git", ["--version"]),
        ("brew", ["--version"]),
    ]

    static func generate(
        etcDirectory: URL = URL(fileURLWithPath: "/etc"),
        launchctlValues: [String: String?]? = nil,
        toolVersions: [(tool: String, version: String?)]? = nil,
        now: Date = Date()
    ) -> String {
        let values = launchctlValues ?? currentLaunchctlValues()
        var lines: [String] = []
        lines.append("ConfigMate environment report / 环境变量报告")
        lines.append("Generated / 生成时间: \(Timestamp.iso8601(now))")
        lines.append("Machine / 机器: \(Host.current().localizedName ?? ProcessInfo.processInfo.hostName)")
        lines.append("")
        lines.append("Note / 说明:")
        lines.append("- Shell variables (exported in .zshrc, fish conf.d, fish_variables, …)")
        lines.append("  are backed up and restored with the zsh / fish / bash items.")
        lines.append("  Shell 变量随 zsh / fish / bash 项目一起备份还原。")
        lines.append("- Per-tool environment files (go env, direnv, mise, Cargo, …) are")
        lines.append("  regular items in the Environment category.")
        lines.append("  各工具环境文件（go env、direnv、mise、Cargo 等）在「环境变量」分类中备份。")
        lines.append("- This report is for reference only. System PATH files and launchctl")
        lines.append("  variables below are NOT restored automatically.")
        lines.append("  本报告仅供核对：下列系统级路径与 launchctl 变量不会自动还原。")
        lines.append("")

        for name in ["paths", "manpaths"] {
            lines.append("== /etc/\(name) ==")
            lines.append(contents(of: etcDirectory.appendingPathComponent(name))
                ?? "(missing / 不存在)")
            lines.append("")
        }
        for name in ["paths.d", "manpaths.d"] {
            lines.append("== /etc/\(name)/* ==")
            let directory = etcDirectory.appendingPathComponent(name)
            let entries = ((try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if entries.isEmpty {
                lines.append("(empty or missing / 为空或不存在)")
            }
            for entry in entries {
                lines.append("-- \(entry.lastPathComponent) --")
                lines.append(contents(of: entry) ?? "(unreadable / 无法读取)")
            }
            lines.append("")
        }

        lines.append("== launchctl getenv ==")
        for variable in launchctlVariables {
            if let value = values[variable] ?? nil, !value.isEmpty {
                lines.append("\(variable)=\(value)")
            } else {
                lines.append("\(variable)=(not set / 未设置)")
            }
        }
        lines.append("")

        lines.append("== Tool versions / 工具版本 ==")
        lines.append("(best-effort probe for reinstalling the same tools / 尽力探测，方便新机对照安装)")
        for probe in toolVersions ?? probeToolVersions() {
            if let version = probe.version, !version.isEmpty {
                lines.append("\(probe.tool): \(version)")
            } else {
                lines.append("\(probe.tool): (not found / 未找到)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func contents(of url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Searches PATH plus common install locations (MacPorts, Homebrew,
    /// ~/Builds/Runtimes/*/bin) and runs each tool's version command with a
    /// short timeout. No network, no state changes; missing tools are
    /// reported as not found.
    static func probeToolVersions() -> [(tool: String, version: String?)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var searchDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        searchDirs += ["/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                       "/usr/local/go/bin", "/usr/bin", "/bin"]
        let runtimes = home.appendingPathComponent("Builds/Runtimes")
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: runtimes, includingPropertiesForKeys: nil) {
            for entry in entries {
                searchDirs.append(entry.appendingPathComponent("bin").path)
                // JDK bundles: Runtimes/jdk-*.jdk/Contents/Home/bin
                searchDirs.append(entry
                    .appendingPathComponent("Contents/Home/bin").path)
                if let nested = try? FileManager.default.contentsOfDirectory(
                    at: entry, includingPropertiesForKeys: nil) {
                    for child in nested {
                        searchDirs.append(child.appendingPathComponent("bin").path)
                    }
                }
            }
        }
        // Tools like npm (env node) and gradle (needs java) only run when
        // their companions are on PATH, so probe with the full search path.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Array(NSOrderedSet(array: searchDirs))
            .compactMap { $0 as? String }.joined(separator: ":")
        if environment["JAVA_HOME"] == nil,
           let entries = try? FileManager.default.contentsOfDirectory(
               at: runtimes, includingPropertiesForKeys: nil) {
            for entry in entries {
                let javaHome = entry.appendingPathComponent("Contents/Home")
                if FileManager.default.fileExists(
                    atPath: javaHome.appendingPathComponent("bin/java").path) {
                    environment["JAVA_HOME"] = javaHome.path
                    break
                }
            }
        }
        return versionProbes.map { probe in
            var tried: Set<String> = []
            for directory in searchDirs {
                let candidate = (directory as NSString)
                    .appendingPathComponent(probe.tool)
                guard !tried.contains(candidate),
                      FileManager.default.isExecutableFile(atPath: candidate)
                else { continue }
                tried.insert(candidate)
                guard let output = runWithTimeout(
                    executable: candidate, arguments: probe.arguments,
                    environment: environment) else {
                    continue
                }
                // Skip the macOS /usr/bin/java shim message and keep looking.
                if output.contains("Unable to locate a Java Runtime") {
                    continue
                }
                // First meaningful line (gradle prints a dashed banner).
                let version = output.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { line in
                        !line.isEmpty
                            && line.contains(where: { $0.isLetter || $0.isNumber })
                    } ?? ""
                if !version.isEmpty {
                    return (probe.tool, String(version.prefix(120)))
                }
            }
            return (probe.tool, nil)
        }
    }

    private static func runWithTimeout(
        executable: String, arguments: [String],
        environment: [String: String]? = nil, timeout: TimeInterval = 8
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    private static func currentLaunchctlValues() -> [String: String?] {
        var values: [String: String?] = [:]
        for variable in launchctlVariables {
            // `launchctl getenv` exits non-zero when the variable is unset.
            let output = try? ProcessRunner.run(
                "/bin/launchctl", arguments: ["getenv", variable])
            values[variable] = output?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return values
    }
}
