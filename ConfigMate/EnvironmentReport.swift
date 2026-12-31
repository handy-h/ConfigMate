import Darwin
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
    static let maxFileBytes = 64 * 1024
    private static let maxDirectoryEntries = 128
    private static let maxProbeOutputBytes = 64 * 1024

    /// launchctl variables worth recording. HOME and USER are deliberately
    /// listed so their presence can be checked, but their values are redacted.
    static let launchctlVariables = [
        "PATH", "JAVA_HOME", "GOPATH", "GOROOT", "ANDROID_HOME",
        "LANG", "LC_ALL", "EDITOR", "SHELL", "HOME", "USER",
    ]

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

    /// Do not add PATH, home-directory runtime folders, or other user-writable
    /// search locations here. A version probe executes the binary it finds.
    static let trustedToolDirectories = [
        "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
        "/usr/local/go/bin", "/usr/bin", "/bin",
    ]

    /// Builds the report. Parameters are injectable for tests; production
    /// reads `/etc` and queries `launchctl getenv`.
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
        lines.append("Machine / 机器: (redacted / 已脱敏)")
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
        lines.append("- Machine name, HOME and USER values are redacted. Other values are")
        lines.append("  bounded snapshots, not a general-purpose secret scan.")
        lines.append("  机器名、HOME 与 USER 的值会脱敏；其他内容有大小上限，但并非通用凭据扫描。")
        lines.append("")

        for name in ["paths", "manpaths"] {
            lines.append("== /etc/\(name) ==")
            lines.append(contents(of: etcDirectory.appendingPathComponent(name))
                ?? "(missing, unreadable, or unsafe / 不存在、无法读取或不是安全普通文件)")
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
            for entry in entries.prefix(maxDirectoryEntries) {
                lines.append("-- \(entry.lastPathComponent) --")
                lines.append(contents(of: entry)
                    ?? "(unreadable or skipped / 无法读取或已跳过非普通文件、链接、超限文件)")
            }
            if entries.count > maxDirectoryEntries {
                lines.append("(truncated after \(maxDirectoryEntries) entries / 条目过多已截断)")
            }
            lines.append("")
        }

        lines.append("== launchctl getenv ==")
        for variable in launchctlVariables {
            if let value = values[variable] ?? nil, !value.isEmpty {
                if variable == "HOME" || variable == "USER" {
                    lines.append("\(variable)=(redacted / 已脱敏)")
                } else {
                    lines.append("\(variable)=\(value)")
                }
            } else {
                lines.append("\(variable)=(not set / 未设置)")
            }
        }
        lines.append("")

        lines.append("== Tool versions / 工具版本 ==")
        lines.append("(best-effort, trusted locations only / 尽力探测，仅执行可信目录中的工具)")
        for probe in toolVersions ?? probeToolVersions() {
            if let version = probe.version, !version.isEmpty {
                lines.append("\(probe.tool): \(version)")
            } else {
                lines.append("\(probe.tool): (not found, failed, or timed out / 未找到、失败或超时)")
            }
        }
        lines.append("")
        return redactPrivatePaths(in: lines.joined(separator: "\n"))
    }

    /// Reads at most `maxFileBytes` from a regular file. O_NOFOLLOW plus
    /// fstat closes the symlink-check/open race; O_NONBLOCK prevents a FIFO
    /// from blocking before its type can be checked.
    private static func contents(of url: URL) -> String? {
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }

        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0,
              (information.st_mode & S_IFMT) == S_IFREG,
              information.st_size >= 0,
              information.st_size <= maxFileBytes
        else { return nil }

        // Do not reserveCapacity on an empty Data: on current macOS Foundation
        // a reserved-but-unwritten buffer traps when appended or concatenated.
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count <= maxFileBytes {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            return nil
        }
        guard data.count <= maxFileBytes else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Probes only the explicitly trusted directories (system and common
    /// package-manager locations). The inherited PATH is never searched and
    /// only a small set of non-secret environment values is forwarded.
    ///
    /// The parameters remain injectable for regression tests. Production uses
    /// the defaults, which enforce a total time budget as well as per-process
    /// timeouts. A timed-out process group is killed, including grandchildren.
    static func probeToolVersions(
        trustedDirectories: [String] = trustedToolDirectories,
        probes: [(tool: String, arguments: [String])] = versionProbes,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        perProbeTimeout: TimeInterval = 3,
        totalTimeout: TimeInterval = 20
    ) -> [(tool: String, version: String?)] {
        let searchDirectories = uniquePaths(trustedDirectories.filter {
            $0.hasPrefix("/") && !$0.isEmpty
        })
        let environment = probeEnvironment(
            inherited: inheritedEnvironment, trustedDirectories: searchDirectories)
        let totalDeadline = monotonicDeadline(after: totalTimeout)
        var results: [(tool: String, version: String?)] = []
        results.reserveCapacity(probes.count)

        for probe in probes {
            guard !Task.isCancelled,
                  probe.tool == (probe.tool as NSString).lastPathComponent,
                  !probe.tool.isEmpty, !probe.tool.contains("/")
            else {
                results.append((probe.tool, nil))
                continue
            }

            var version: String?
            var tried: Set<String> = []
            for directory in searchDirectories {
                let remaining = monotonicRemaining(until: totalDeadline)
                guard remaining > 0, !Task.isCancelled else { break }
                let candidate = (directory as NSString)
                    .appendingPathComponent(probe.tool)
                let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
                guard !tried.contains(standardized),
                      FileManager.default.isExecutableFile(atPath: candidate)
                else { continue }
                tried.insert(standardized)

                let timeout = min(perProbeTimeout, remaining)
                guard let output = runVersionTool(
                    executable: candidate, arguments: probe.arguments,
                    environment: environment, timeout: timeout)
                else { continue }

                // Skip the macOS /usr/bin/java shim message and keep looking.
                if output.contains("Unable to locate a Java Runtime") {
                    continue
                }
                // First meaningful line (gradle prints a dashed banner).
                let firstLine = output.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { line in
                        !line.isEmpty
                            && line.contains(where: { $0.isLetter || $0.isNumber })
                    } ?? ""
                if !firstLine.isEmpty {
                    version = String(firstLine.prefix(120))
                    break
                }
            }
            results.append((probe.tool, version))
        }
        return results
    }

    /// Only these inherited values are eligible for forwarding. In particular,
    /// NODE_OPTIONS, JAVA_TOOL_OPTIONS, DYLD_*, proxy and credential variables
    /// never reach a probed executable. PATH and Java selection are not inherited.
    private static func probeEnvironment(
        inherited: [String: String], trustedDirectories: [String]
    ) -> [String: String] {
        let allowed = ["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ"]
        var environment: [String: String] = [:]
        for key in allowed {
            if let value = inherited[key] { environment[key] = value }
        }
        environment["PATH"] = uniquePaths(
            trustedDirectories + ["/usr/bin", "/bin"]
        ).joined(separator: ":")
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_ANALYTICS"] = "1"
        environment["NO_COLOR"] = "1"
        return environment
    }

    private static func uniquePaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.filter { seen.insert($0).inserted }
    }

    private static func redactPrivatePaths(in text: String) -> String {
        var result = text
        var homePaths = Set([FileManager.default.homeDirectoryForCurrentUser.path])
        if let home = ProcessInfo.processInfo.environment["HOME"] {
            homePaths.insert(home)
        }
        let userName = NSUserName()
        if !userName.isEmpty { homePaths.insert("/Users/\(userName)") }
        for path in homePaths.sorted(by: { $0.count > $1.count })
        where !path.isEmpty && path != "/" {
            result = result.replacingOccurrences(of: path, with: "~")
        }
        let machineNames = Set([
            Host.current().localizedName ?? "", ProcessInfo.processInfo.hostName,
        ])
        for name in machineNames where name.count >= 4 {
            result = result.replacingOccurrences(of: name, with: "(redacted-machine)")
        }
        return result
    }

    // MARK: - Bounded process execution

    private static func monotonicDeadline(after timeout: TimeInterval) -> UInt64 {
        let bounded = timeout.isFinite ? max(0, min(timeout, 120)) : 0
        let interval = UInt64(bounded * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        return now > UInt64.max - interval ? UInt64.max : now + interval
    }

    private static func monotonicRemaining(until deadline: UInt64) -> TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { return 0 }
        return TimeInterval(deadline - now) / 1_000_000_000
    }

    /// Runs one absolute executable with concurrently drained, non-blocking
    /// stdout/stderr. Returns output only for a normal exit status of zero.
    /// posix_spawn starts the child in a new process group so a timeout can
    /// reliably kill descendants that would otherwise keep the pipes open.
    private static func runVersionTool(
        executable: String, arguments: [String],
        environment: [String: String], timeout: TimeInterval
    ) -> String? {
        var stdoutPair = [Int32](repeating: -1, count: 2)
        var stderrPair = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&stdoutPair) == 0 else { return nil }
        guard Darwin.pipe(&stderrPair) == 0 else {
            _ = Darwin.close(stdoutPair[0]); _ = Darwin.close(stdoutPair[1])
            return nil
        }

        let readDescriptors = [stdoutPair[0], stderrPair[0]]
        var allDescriptors = readDescriptors + [stdoutPair[1], stderrPair[1]]
        func closeDescriptors(_ descriptors: [Int32]) {
            for descriptor in descriptors where descriptor >= 0 {
                _ = Darwin.close(descriptor)
            }
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            closeDescriptors(allDescriptors)
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            closeDescriptors(allDescriptors)
            return nil
        }
        defer { posix_spawnattr_destroy(&attributes) }

        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPair[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPair[1], STDERR_FILENO)
        for descriptor in allDescriptors {
            posix_spawn_file_actions_addclose(&actions, descriptor)
        }

        var childPID = pid_t()
        var argv = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv { free(pointer) } }
        let environmentStrings = environment.map { "\($0.key)=\($0.value)" }.sorted()
        var envp = environmentStrings.map { strdup($0) }
        envp.append(nil)
        defer { for pointer in envp { free(pointer) } }

        let spawnResult = posix_spawn(
            &childPID, executable, &actions, &attributes, argv, envp)
        guard spawnResult == 0 else {
            closeDescriptors(allDescriptors)
            return nil
        }
        // The child owns duplicates of the write ends now.
        _ = Darwin.close(stdoutPair[1])
        _ = Darwin.close(stderrPair[1])
        allDescriptors = readDescriptors
        defer { closeDescriptors(allDescriptors) }
        for descriptor in readDescriptors {
            let flags = Darwin.fcntl(descriptor, F_GETFL)
            if flags >= 0 { _ = Darwin.fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        }

        let deadline = monotonicDeadline(after: timeout)
        // `reserveCapacity` on an unwritten Data crashes Foundation's CoW
        // append path when both streams are empty (`launchctl getenv` exits 0
        // with empty stdout for unset variables).
        var output = Data()
        var errorOutput = Data()
        var pipeOpen = [true, true]
        var waitStatus: Int32 = 0
        var didReap = false
        var completed = false

        while !completed || pipeOpen.contains(true) {
            if !didReap {
                while true {
                    let result = Darwin.waitpid(childPID, &waitStatus, WNOHANG)
                    if result == childPID {
                        didReap = true
                        completed = true
                        break
                    }
                    if result == 0 { break }
                    if errno == EINTR { continue }
                    // An unexpected wait failure is a failed probe. Kill the
                    // group rather than risking an unbounded wait.
                    completed = true
                    break
                }
            }

            if monotonicRemaining(until: deadline) == 0 {
                _ = Darwin.kill(-childPID, SIGKILL)
                _ = Darwin.kill(childPID, SIGKILL)
                if !didReap {
                    while Darwin.waitpid(childPID, &waitStatus, 0) < 0 && errno == EINTR {}
                    didReap = true
                }
                return nil
            }

            if completed && !didReap {
                _ = Darwin.kill(-childPID, SIGKILL)
                _ = Darwin.kill(childPID, SIGKILL)
                return nil
            }

            // Once a non-zero child has exited, no version output is useful.
            // Do not wait for descendants holding either pipe open.
            if didReap && ((waitStatus & 0x7f) != 0 || ((waitStatus >> 8) & 0xff) != 0) {
                if pipeOpen.contains(true) { _ = Darwin.kill(-childPID, SIGKILL) }
                return nil
            }

            var pollDescriptors = [
                pollfd(fd: pipeOpen[0] ? readDescriptors[0] : -1,
                       events: Int16(POLLIN | POLLHUP), revents: 0),
                pollfd(fd: pipeOpen[1] ? readDescriptors[1] : -1,
                       events: Int16(POLLIN | POLLHUP), revents: 0),
            ]
            let remainingMilliseconds = monotonicRemaining(until: deadline) * 1_000
            let waitMilliseconds = Int32(max(0, min(50, remainingMilliseconds)))
            if pipeOpen.contains(true) {
                _ = Darwin.poll(&pollDescriptors, nfds_t(pollDescriptors.count), waitMilliseconds)
            } else {
                Thread.sleep(forTimeInterval: min(0.01, monotonicRemaining(until: deadline)))
            }

            for index in 0..<2 where pipeOpen[index] {
                let events = pollDescriptors[index].revents
                guard events != 0 else { continue }
                let reachedEOF: Bool
                if index == 0 {
                    reachedEOF = drain(descriptor: readDescriptors[index], into: &output)
                } else {
                    reachedEOF = drain(descriptor: readDescriptors[index], into: &errorOutput)
                }
                if reachedEOF
                    || (events & Int16(POLLERR | POLLNVAL)) != 0 {
                    pipeOpen[index] = false
                }
            }
        }

        // Normal termination has a zero low status byte and a zero exit code.
        guard didReap, (waitStatus & 0x7f) == 0,
              ((waitStatus >> 8) & 0xff) == 0
        else { return nil }
        // Preserve stdout before stderr, as Java writes its version to stderr.
        return String(data: output + errorOutput, encoding: .utf8)
    }

    /// Drains one non-blocking descriptor to EOF/EAGAIN. Output is capped but
    /// input is always consumed, so a noisy child cannot deadlock on a full pipe.
    private static func drain(descriptor: Int32, into data: inout Data) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                let remaining = max(0, maxProbeOutputBytes - data.count)
                if remaining > 0 {
                    data.append(contentsOf: buffer.prefix(min(count, remaining)))
                }
                continue
            }
            if count == 0 { return true }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return false }
            return true
        }
    }

    private static func currentLaunchctlValues() -> [String: String?] {
        var values: [String: String?] = [:]
        let environment = probeEnvironment(
            inherited: ProcessInfo.processInfo.environment,
            trustedDirectories: ["/bin", "/usr/bin"])
        for variable in launchctlVariables {
            // `launchctl getenv` exits non-zero when the variable is unset.
            let output = runVersionTool(
                executable: "/bin/launchctl", arguments: ["getenv", variable],
                environment: environment, timeout: 1)
            values[variable] = output?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return values
    }
}
