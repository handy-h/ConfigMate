import Darwin
import Foundation

enum ProcessRunner: Sendable {
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        private var readError: Error?

        func append(_ data: Data) {
            lock.lock()
            storage.append(data)
            lock.unlock()
        }

        func fail(_ error: Error) {
            lock.lock()
            if readError == nil { readError = error }
            lock.unlock()
        }

        func result() throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            if let readError { throw readError }
            return storage
        }
    }

    private struct PipeReader: @unchecked Sendable {
        let handle: FileHandle
        let buffer: OutputBuffer

        func readToEnd() {
            do {
                while true {
                    let data = try handle.read(upToCount: 64 * 1024) ?? Data()
                    if data.isEmpty { break }
                    buffer.append(data)
                }
            } catch {
                buffer.fail(error)
            }
            try? handle.close()
        }

        func close() { try? handle.close() }
    }

    /// Runs a system tool and returns its stdout. stdout/stderr are drained
    /// concurrently, execution has a deadline, and timeout/cancellation kills
    /// the complete spawned process group rather than only its direct child.
    @discardableResult
    static func run(_ executable: String, arguments: [String],
                    currentDirectory: URL? = nil, timeout: TimeInterval = 60,
                    shouldCancel: @Sendable () -> Bool = { false }) throws -> String {
        guard !shouldCancel() else { throw ConfigMateError.cancelled }
        guard timeout > 0, timeout.isFinite else {
            throw ConfigMateError.message("Invalid process timeout.")
        }

        var outputPipe: [Int32] = [-1, -1]
        var errorPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outputPipe) == 0, Darwin.pipe(&errorPipe) == 0 else {
            let message = String(cString: strerror(errno))
            if outputPipe[0] >= 0 { closePipe(outputPipe) }
            throw ConfigMateError.message("Unable to create process pipes: \(message)")
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        var pid = pid_t()
        var actionsInitialized = false
        var attributesInitialized = false
        var readersStarted = false
        let outputBuffer = OutputBuffer()
        let errorBuffer = OutputBuffer()
        let readerGroup = DispatchGroup()
        var outputReader: PipeReader?
        var errorReader: PipeReader?

        func closeParentPipeEnds() {
            if outputPipe[1] >= 0 {
                _ = Darwin.close(outputPipe[1])
                outputPipe[1] = -1
            }
            if errorPipe[1] >= 0 {
                _ = Darwin.close(errorPipe[1])
                errorPipe[1] = -1
            }
        }

        func startReaders() {
            guard !readersStarted else { return }
            readersStarted = true
            let out = PipeReader(
                handle: FileHandle(fileDescriptor: outputPipe[0], closeOnDealloc: true),
                buffer: outputBuffer)
            let err = PipeReader(
                handle: FileHandle(fileDescriptor: errorPipe[0], closeOnDealloc: true),
                buffer: errorBuffer)
            outputReader = out
            errorReader = err
            outputPipe[0] = -1
            errorPipe[0] = -1
            readerGroup.enter()
            DispatchQueue.global().async {
                out.readToEnd()
                readerGroup.leave()
            }
            readerGroup.enter()
            DispatchQueue.global().async {
                err.readToEnd()
                readerGroup.leave()
            }
        }

        defer {
            closeParentPipeEnds()
            if !readersStarted {
                closePipe(outputPipe)
                closePipe(errorPipe)
            }
            if actionsInitialized { posix_spawn_file_actions_destroy(&actions) }
            if attributesInitialized { posix_spawnattr_destroy(&attributes) }
            // These retain the handles until any blocking reader has exited.
            _ = outputReader
            _ = errorReader
        }

        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw ConfigMateError.message("Unable to initialize process execution.")
        }
        actionsInitialized = true
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw ConfigMateError.message("Unable to initialize process attributes.")
        }
        attributesInitialized = true

        func checkSpawn(_ result: Int32) throws {
            guard result == 0 else {
                throw ConfigMateError.message(
                    "Unable to prepare \(executable): \(String(cString: strerror(result)))")
            }
        }
        try checkSpawn(posix_spawn_file_actions_addopen(
            &actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try checkSpawn(posix_spawn_file_actions_adddup2(
            &actions, outputPipe[1], STDOUT_FILENO))
        try checkSpawn(posix_spawn_file_actions_adddup2(
            &actions, errorPipe[1], STDERR_FILENO))
        try checkSpawn(posix_spawn_file_actions_addclose(&actions, outputPipe[0]))
        try checkSpawn(posix_spawn_file_actions_addclose(&actions, errorPipe[0]))
        if outputPipe[1] != STDOUT_FILENO {
            try checkSpawn(posix_spawn_file_actions_addclose(&actions, outputPipe[1]))
        }
        if errorPipe[1] != STDERR_FILENO {
            try checkSpawn(posix_spawn_file_actions_addclose(&actions, errorPipe[1]))
        }
        if let currentDirectory {
            try checkSpawn(posix_spawn_file_actions_addchdir_np(&actions, currentDirectory.path))
        }
        try checkSpawn(posix_spawnattr_setpgroup(&attributes, 0))
        try checkSpawn(posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP)))

        let argumentStrings = [executable] + arguments
        let environmentStrings = minimalEnvironment().map { "\($0.key)=\($0.value)" }
        let cArguments = argumentStrings.map { strdup($0) } + [nil]
        let cEnvironment = environmentStrings.map { strdup($0) } + [nil]
        defer {
            for pointer in cArguments { free(pointer) }
            for pointer in cEnvironment { free(pointer) }
        }
        guard cArguments.dropLast().allSatisfy({ $0 != nil }),
              cEnvironment.dropLast().allSatisfy({ $0 != nil }) else {
            throw ConfigMateError.message("Unable to allocate process arguments.")
        }

        let spawnResult = cArguments.withUnsafeBufferPointer { argv in
            cEnvironment.withUnsafeBufferPointer { env in
                posix_spawn(&pid, executable, &actions, &attributes,
                            argv.baseAddress, env.baseAddress)
            }
        }
        guard spawnResult == 0 else {
            throw ConfigMateError.message(
                "Unable to run \(executable): \(String(cString: strerror(spawnResult)))")
        }
        closeParentPipeEnds()
        startReaders()

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var status = Int32(0)
        var exited = false
        var failure: ConfigMateError?

        while !exited {
            if shouldCancel() {
                failure = .cancelled
            } else if ProcessInfo.processInfo.systemUptime >= deadline {
                failure = .message("\(executable) timed out after \(Int(timeout)) seconds.")
            }
            if failure != nil {
                terminateProcessGroup(pid, signal: SIGTERM)
                break
            }

            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                exited = true
            } else if result == -1 {
                if errno == EINTR { continue }
                if errno == ECHILD {
                    exited = true
                } else {
                    failure = .message("Unable to wait for \(executable): \(String(cString: strerror(errno)))")
                    terminateProcessGroup(pid, signal: SIGTERM)
                }
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        if !exited {
            let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
            while ProcessInfo.processInfo.systemUptime < killDeadline {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result == -1 && errno == ECHILD) {
                    exited = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            if !exited {
                terminateProcessGroup(pid, signal: SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                exited = true
            }
        }

        // A child can exit while a grandchild still owns a pipe writer. Do not
        // let that inherit the original deadline indefinitely.
        if readerGroup.wait(timeout: .now() + 0.25) == .timedOut {
            terminateProcessGroup(pid, signal: SIGTERM)
            if readerGroup.wait(timeout: .now() + 0.25) == .timedOut {
                terminateProcessGroup(pid, signal: SIGKILL)
                outputReader?.close()
                errorReader?.close()
                _ = readerGroup.wait(timeout: .now() + 1)
            }
        }

        if let failure { throw failure }
        let outData = try outputBuffer.result()
        let errData = try errorBuffer.result()
        let exitStatus = decodedTerminationStatus(status)
        guard exitStatus == 0 else {
            let message = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ConfigMateError.message(
                "\(executable) failed (\(exitStatus)): \(message)")
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    private static func closePipe(_ pipe: [Int32]) {
        for descriptor in pipe where descriptor >= 0 { _ = Darwin.close(descriptor) }
    }

    private static func terminateProcessGroup(_ pid: pid_t, signal: Int32) {
        _ = Darwin.kill(-pid, signal)
        _ = Darwin.kill(pid, signal)
    }

    private static func decodedTerminationStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        if signal == 0 { return (status >> 8) & 0xff }
        if signal == 0x7f { return 1 }
        return 128 + signal
    }

    /// An explicit allowlist is safer than deleting a growing list of dangerous
    /// variables. It excludes ZIP*/UNZIP*, NODE_OPTIONS, JAVA_TOOL_OPTIONS,
    /// DYLD_*, credential variables, and shell startup customizations.
    private static func minimalEnvironment() -> [String: String] {
        var environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
        ]
        let inherited = ProcessInfo.processInfo.environment
        if let temporary = inherited["TMPDIR"], temporary.hasPrefix("/"),
           !temporary.utf8.contains(0), !temporary.contains("\n") {
            environment["TMPDIR"] = temporary
        }
        return environment
    }
}

enum Timestamp: Sendable {
    static func fileNameStamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func iso8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
