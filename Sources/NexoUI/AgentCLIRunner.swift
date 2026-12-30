#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Output captured from one CLI command.
struct AgentCLIRunResult: Equatable, Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var combinedErrorText: String {
        let primary = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { return primary }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Failure to start or finish a CLI command cleanly within its bounds.
enum AgentCLIRunFailure: Error, Equatable, Sendable {
    case notFound
    case notStarted
    case timedOut
    case outputLimitExceeded
    case terminated
}

/// Runs external agent CLIs off the main thread with argument lists, timeouts, and output caps.
/// Tests provide a fake implementation or fake executables in a temporary directory.
protocol AgentCLIRunning: Sendable {
    /// Returns the ordered absolute directories where CLIs are looked up for `home`.
    func searchPaths(home: String) async -> [String]

    /// Finds an executable regular file named `name` inside `paths`.
    func findExecutable(named name: String, in paths: [String]) -> String?

    /// Executes `executable` directly with `arguments` (never through a shell).
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        timeout: Duration,
        outputLimit: Int
    ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult
}

extension AgentCLIRunning {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: Duration,
        outputLimit: Int
    ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult {
        try await run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: environment["HOME"],
            timeout: timeout,
            outputLimit: outputLimit
        )
    }
}

/// Strips ANSI escapes, terminal control characters, and bidi overrides from untrusted CLI output,
/// and formats paths without trailing slashes for commands and dialogs.
enum AgentTextSanitizer {
    static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    static func sanitize(_ input: String, allowNewlines: Bool = false) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let value = scalar.value
            if value == 0x1B {
                index = skipEscape(scalars, from: index)
                continue
            }
            if value == 0x9B {
                index = skipCSIBody(scalars, from: index + 1)
                continue
            }
            if value == 0x9D || value == 0x90 || value == 0x98 || value == 0x9E || value == 0x9F {
                index = skipStringTerminated(scalars, from: index + 1, allowBEL: value == 0x9D)
                continue
            }
            if value == 0x0D {
                index += (index + 1 < scalars.count && scalars[index + 1].value == 0x0A) ? 2 : 1
                output.append(allowNewlines ? "\n" : " ")
                continue
            }
            if value == 0x0A || value == 0x85 || value == 0x2028 || value == 0x2029 {
                output.append(allowNewlines ? "\n" : " ")
                index += 1
                continue
            }
            if value == 0x09 {
                output.append(" ")
                index += 1
                continue
            }
            if value < 0x20 || value == 0x7F || (value >= 0x80 && value <= 0x9F) || isDisallowedInvisible(value) {
                index += 1
                continue
            }
            output.append(scalar)
            index += 1
        }
        let cleaned = String(output)
        if allowNewlines {
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Formats a path without trailing slash, using `~` for `home`, and backslash-escaping spaces/metacharacters for display.
    static func shellDisplayPath(_ path: String, home: String) -> String {
        let shortened = abbreviateHome(stripTrailingSlash(path), home: home)
        var escaped = ""
        escaped.reserveCapacity(shortened.count)
        let special = Set(" \t\"'`$\\;&|<>()*?![]{}#")
        for character in shortened {
            if special.contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// Wraps a path or literal argument in POSIX single quotes, safely protecting spaces, `$`, backticks, and `'`.
    static func posixSingleQuoted(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Shortens a leading `home` prefix to `~` when on a path boundary.
    static func abbreviateHome(_ path: String, home: String) -> String {
        let cleanHome = stripTrailingSlash(home)
        let cleanPath = stripTrailingSlash(path)
        guard !cleanHome.isEmpty else { return cleanPath }
        if cleanPath == cleanHome { return "~" }
        if cleanPath.hasPrefix(cleanHome + "/") {
            return "~" + cleanPath.dropFirst(cleanHome.count)
        }
        return cleanPath
    }

    private static func skipEscape(_ scalars: [UnicodeScalar], from start: Int) -> Int {
        let next = start + 1
        guard next < scalars.count else { return next }
        let value = scalars[next].value
        if value == 0x5B { return skipCSIBody(scalars, from: next + 1) } // CSI: ESC [
        if value == 0x5D { return skipStringTerminated(scalars, from: next + 1, allowBEL: true) } // OSC: ESC ]
        if value == 0x50 || value == 0x58 || value == 0x5E || value == 0x5F {
            return skipStringTerminated(scalars, from: next + 1, allowBEL: false)
        }
        if value >= 0x20 && value <= 0x2F {
            var cursor = next + 1
            while cursor < scalars.count && scalars[cursor].value >= 0x20 && scalars[cursor].value <= 0x2F {
                cursor += 1
            }
            return cursor < scalars.count ? cursor + 1 : cursor
        }
        return next + 1
    }

    private static func skipCSIBody(_ scalars: [UnicodeScalar], from start: Int) -> Int {
        var cursor = start
        while cursor < scalars.count {
            let value = scalars[cursor].value
            cursor += 1
            if value >= 0x40 && value <= 0x7E { return cursor }
        }
        return start
    }

    private static func skipStringTerminated(_ scalars: [UnicodeScalar], from start: Int, allowBEL: Bool) -> Int {
        var cursor = start
        while cursor < scalars.count {
            let value = scalars[cursor].value
            if allowBEL && value == 0x07 { return cursor + 1 }
            if value == 0x9C { return cursor + 1 }
            if value == 0x1B && cursor + 1 < scalars.count && scalars[cursor + 1].value == 0x5C {
                return cursor + 2
            }
            cursor += 1
        }
        return start
    }

    private static func isDisallowedInvisible(_ value: UInt32) -> Bool {
        switch value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF:
            return true
        default:
            return false
        }
    }
}

/// Real process runner using `posix_spawn` in its own session (`POSIX_SPAWN_SETSID`), with explicit working directory,
/// bounded output, timeout with process-group cleanup, and immediate exit detection even if a grandchild holds the pipe.
struct SystemAgentCLIRunner: AgentCLIRunning {
    private static let defaultShellProbeTimeout = Duration.seconds(3)
    private static let shellProbeOutputLimit = 64 << 10
    private static let terminationGrace = Duration.seconds(1)
    private static let pollSliceMilliseconds: Int32 = 50
    private static let readBufferBytes = 16 << 10
    static let pathStartMarker = "__NEXO_PATH_START__"
    static let pathEndMarker = "__NEXO_PATH_END__"

    /// Optional fixed search paths used in tests so the real login shell is never spawned.
    private let fixedSearchPaths: [String]?
    private let shellPathOverride: String?
    private let shellProbeTimeout: Duration
    private let baseEnvironment: [String: String]

    init(
        fixedSearchPaths: [String]? = nil,
        shellPathOverride: String? = nil,
        shellProbeTimeout: Duration = Duration.seconds(3),
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.fixedSearchPaths = fixedSearchPaths
        self.shellPathOverride = shellPathOverride
        self.shellProbeTimeout = shellProbeTimeout
        self.baseEnvironment = baseEnvironment
    }

    func searchPaths(home: String) async -> [String] {
        if let fixedSearchPaths { return normalizeAbsolutePaths(fixedSearchPaths) }
        var combined: [String] = []
        if let shellPATH = await readLoginShellPATH(home: home) {
            combined.append(contentsOf: splitPATH(shellPATH))
        }
        if let inherited = baseEnvironment["PATH"] {
            combined.append(contentsOf: splitPATH(inherited))
        }
        combined.append(contentsOf: Self.fallbackDirectories(home: home))
        return normalizeAbsolutePaths(combined)
    }

    func findExecutable(named name: String, in paths: [String]) -> String? {
        guard !name.isEmpty,
              !name.contains("/"),
              name.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value != 0x7F })
        else { return nil }
        for directory in paths where directory.hasPrefix("/") {
            let cleanDir = AgentTextSanitizer.stripTrailingSlash(directory)
            let candidate = cleanDir == "/" ? "/" + name : cleanDir + "/" + name
            guard access(candidate, X_OK) == 0 else { continue }
            var info = stat()
            guard stat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            return candidate
        }
        return nil
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        timeout: Duration,
        outputLimit: Int
    ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult {
        let outcome = await runCapturingPartial(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            timeout: timeout,
            outputLimit: outputLimit
        )
        switch outcome {
        case .completed(let result): return result
        case .failed(let failure, _): throw failure
        }
    }

    /// Builds a clean environment for a CLI command matching the basic account terminal environment.
    static func commandEnvironment(
        home: String,
        paths: [String],
        temporaryDirectory: String = NSTemporaryDirectory()
    ) -> [String: String] {
        let account = accountIdentity(fallbackHome: home)
        let absolutePaths = paths
            .map(AgentTextSanitizer.stripTrailingSlash)
            .filter { $0.hasPrefix("/") }
        return [
            "HOME": AgentTextSanitizer.stripTrailingSlash(home),
            "USER": account.user,
            "LOGNAME": account.user,
            "SHELL": account.shell,
            "PATH": absolutePaths.joined(separator: ":"),
            "TMPDIR": temporaryDirectory,
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "CLICOLOR": "0",
        ]
    }

    static func fallbackDirectories(home: String) -> [String] {
        let cleanHome = AgentTextSanitizer.stripTrailingSlash(home)
        return [
            cleanHome + "/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
    }

    /// Extracts the `PATH` printed between our unique markers, ignoring any shell startup noise before or after.
    static func extractMarkedPATH(from output: String) -> String? {
        guard let startRange = output.range(of: pathStartMarker),
              let endRange = output.range(of: pathEndMarker, range: startRange.upperBound..<output.endIndex)
        else { return nil }
        let extracted = String(output[startRange.upperBound..<endRange.lowerBound])
        let cleaned = AgentTextSanitizer.sanitize(extracted, allowNewlines: false)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func readLoginShellPATH(home: String) async -> String? {
        let cleanHome = AgentTextSanitizer.stripTrailingSlash(home)
        let account = Self.accountIdentity(fallbackHome: cleanHome)
        let shell = shellPathOverride.flatMap { $0.isEmpty ? nil : $0 } ?? account.shell
        guard access(shell, X_OK) == 0 else { return nil }
        let shellName = URL(filePath: shell).lastPathComponent
        let start = Self.pathStartMarker
        let end = Self.pathEndMarker
        let arguments: [String]
        switch shellName {
        case "fish":
            arguments = ["-l", "-i", "-c", "printf '\(start)%s\(end)' (string join : $PATH)"]
        case "csh", "tcsh":
            arguments = ["-l", "-i", "-c", "printf '\(start)%s\(end)' \"$PATH\""]
        default:
            arguments = ["-l", "-i", "-c", "printf '\(start)%s\(end)' \"$PATH\""]
        }
        let environment: [String: String] = [
            "HOME": cleanHome,
            "USER": account.user,
            "LOGNAME": account.user,
            "SHELL": shell,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
        ]
        let outcome = await runCapturingPartial(
            executable: shell,
            arguments: arguments,
            environment: environment,
            workingDirectory: cleanHome,
            timeout: shellProbeTimeout,
            outputLimit: Self.shellProbeOutputLimit
        )
        switch outcome {
        case .completed(let result):
            return Self.extractMarkedPATH(from: result.stdout)
        case .failed(.timedOut, let partialStdout):
            // Interactive startup may hang after emitting PATH; still salvage what was printed between markers.
            return Self.extractMarkedPATH(from: partialStdout)
        case .failed:
            return nil
        }
    }

    private static func accountIdentity(fallbackHome: String) -> (user: String, shell: String) {
        var user = NSUserName()
        var shell = "/bin/zsh"
        if let account = getpwuid(getuid())?.pointee {
            if let pwName = account.pw_name, pwName.pointee != 0 { user = String(cString: pwName) }
            if let pwShell = account.pw_shell, pwShell.pointee != 0 { shell = String(cString: pwShell) }
        }
        return (user: user, shell: shell)
    }

    private func splitPATH(_ value: String) -> [String] {
        value.split(separator: ":").map(String.init)
    }

    private func normalizeAbsolutePaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else { continue }
            let clean = AgentTextSanitizer.stripTrailingSlash(trimmed)
            if seen.insert(clean).inserted {
                ordered.append(clean)
            }
        }
        return ordered
    }

    private enum SpawnOutcome: Sendable {
        case completed(AgentCLIRunResult)
        case failed(AgentCLIRunFailure, partialStdout: String)
    }

    private func runCapturingPartial(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        timeout: Duration,
        outputLimit: Int
    ) async -> SpawnOutcome {
        let cleanExecutable = AgentTextSanitizer.stripTrailingSlash(executable)
        guard cleanExecutable.hasPrefix("/"), access(cleanExecutable, X_OK) == 0 else {
            return .failed(.notFound, partialStdout: "")
        }
        var info = stat()
        guard stat(cleanExecutable, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return .failed(.notFound, partialStdout: "")
        }
        let workDir = workingDirectory.map(AgentTextSanitizer.stripTrailingSlash)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runSynchronously(
                    executable: cleanExecutable,
                    arguments: arguments,
                    environment: environment,
                    workingDirectory: workDir,
                    timeout: timeout,
                    outputLimit: outputLimit
                ))
            }
        }
    }

    private static func runSynchronously(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        timeout: Duration,
        outputLimit: Int
    ) -> SpawnOutcome {
        let deadline = ContinuousClock.now + timeout

        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { return .failed(.notStarted, partialStdout: "") }
        guard pipe(&errFDs) == 0 else {
            _ = close(outFDs[0])
            _ = close(outFDs[1])
            return .failed(.notStarted, partialStdout: "")
        }
        let outRead = outFDs[0], outWrite = outFDs[1]
        let errRead = errFDs[0], errWrite = errFDs[1]
        for fd in [outRead, outWrite, errRead, errWrite] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif

        guard posix_spawn_file_actions_init(&actions) == 0 else {
            closeAll([outRead, outWrite, errRead, errWrite])
            return .failed(.notStarted, partialStdout: "")
        }
        defer { _ = posix_spawn_file_actions_destroy(&actions) }

        guard posix_spawnattr_init(&attributes) == 0 else {
            closeAll([outRead, outWrite, errRead, errWrite])
            return .failed(.notStarted, partialStdout: "")
        }
        defer { _ = posix_spawnattr_destroy(&attributes) }

        _ = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_adddup2(&actions, outWrite, STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&actions, errWrite, STDERR_FILENO)
        _ = posix_spawn_file_actions_addclose(&actions, outRead)
        _ = posix_spawn_file_actions_addclose(&actions, outWrite)
        _ = posix_spawn_file_actions_addclose(&actions, errRead)
        _ = posix_spawn_file_actions_addclose(&actions, errWrite)

        if let workingDirectory, !workingDirectory.isEmpty {
            var dirInfo = stat()
            if stat(workingDirectory, &dirInfo) == 0, (dirInfo.st_mode & S_IFMT) == S_IFDIR {
                _ = posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
            }
        }

        // Start in a new session (own process group, no controlling terminal).
        #if canImport(Darwin)
        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
        let spawnFlags = Int16(0x80) // POSIX_SPAWN_SETSID in glibc <spawn.h>
        #endif
        _ = posix_spawnattr_setflags(&attributes, spawnFlags)

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp)
        // Parent never writes to these ends.
        _ = close(outWrite)
        _ = close(errWrite)
        guard spawnResult == 0, pid > 0 else {
            _ = close(outRead)
            _ = close(errRead)
            return .failed(.notStarted, partialStdout: "")
        }
        defer {
            _ = close(outRead)
            _ = close(errRead)
        }

        _ = fcntl(outRead, F_SETFL, O_NONBLOCK)
        _ = fcntl(errRead, F_SETFL, O_NONBLOCK)

        var stdoutData = Data()
        var stderrData = Data()
        var totalBytes = 0
        var sources = [
            pollfd(fd: outRead, events: Int16(POLLIN), revents: 0),
            pollfd(fd: errRead, events: Int16(POLLIN), revents: 0),
        ]
        var chunk = [UInt8](repeating: 0, count: readBufferBytes)
        var exitStatus: Int32?

        func pollWaitNoHang() -> Bool {
            if exitStatus != nil { return true }
            var status: Int32 = 0
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                exitStatus = status
                return true
            }
            return false
        }

        func terminateSession() {
            if pollWaitNoHang() { return }
            _ = kill(-pid, SIGINT)
            let graceDeadline = ContinuousClock.now + terminationGrace
            while !pollWaitNoHang(), ContinuousClock.now < graceDeadline {
                usleep(20_000)
            }
            if !pollWaitNoHang() {
                _ = kill(-pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                exitStatus = status
            }
        }

        func drainReadyBytes() -> Bool {
            for index in sources.indices where sources[index].fd >= 0 {
                while true {
                    let count = Self.posixRead(sources[index].fd, &chunk, chunk.count)
                    if count < 0 {
                        if errno == EINTR { continue }
                        if errno == EAGAIN || errno == EWOULDBLOCK { break }
                        sources[index].fd = -1
                        break
                    }
                    if count == 0 {
                        sources[index].fd = -1
                        break
                    }
                    totalBytes += count
                    if totalBytes > outputLimit {
                        return false
                    }
                    if index == 0 {
                        stdoutData.append(contentsOf: chunk.prefix(count))
                    } else {
                        stderrData.append(contentsOf: chunk.prefix(count))
                    }
                }
            }
            return true
        }

        while true {
            if !drainReadyBytes() {
                terminateSession()
                return .failed(.outputLimitExceeded, partialStdout: String(decoding: stdoutData, as: UTF8.self))
            }

            if pollWaitNoHang() {
                // Direct child has exited; drain any bytes already buffered in the pipe and return its exit code
                // without waiting for a detached grandchild that may still hold stdout/stderr open.
                var drainPoll = sources
                if drainPoll.contains(where: { $0.fd >= 0 }) {
                    _ = poll(&drainPoll, nfds_t(drainPoll.count), 10)
                    if !drainReadyBytes() {
                        return .failed(.outputLimitExceeded, partialStdout: String(decoding: stdoutData, as: UTF8.self))
                    }
                }
                break
            }

            let remaining = remainingMilliseconds(until: deadline)
            if remaining <= 0 {
                terminateSession()
                return .failed(.timedOut, partialStdout: String(decoding: stdoutData, as: UTF8.self))
            }

            let slice = Int32(min(remaining, Int(pollSliceMilliseconds)))
            let hasOpenPipe = sources.contains(where: { $0.fd >= 0 })
            if hasOpenPipe {
                let ready = poll(&sources, nfds_t(sources.count), max(1, slice))
                if ready < 0 && errno != EINTR {
                    terminateSession()
                    return .failed(.terminated, partialStdout: String(decoding: stdoutData, as: UTF8.self))
                }
            } else {
                usleep(UInt32(min(slice, 20)) * 1000)
            }
        }

        guard let rawStatus = exitStatus else {
            return .failed(.terminated, partialStdout: String(decoding: stdoutData, as: UTF8.self))
        }
        // Standard POSIX WIFEXITED / WEXITSTATUS decoding (portable across Darwin and glibc).
        guard (rawStatus & 0x7F) == 0 else {
            return .failed(.terminated, partialStdout: String(decoding: stdoutData, as: UTF8.self))
        }
        let code = (rawStatus >> 8) & 0xFF
        return .completed(AgentCLIRunResult(
            exitCode: code,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        ))
    }

    private static func closeAll(_ fds: [Int32]) {
        for fd in fds where fd >= 0 { _ = close(fd) }
    }

    private static func remainingMilliseconds(until deadline: ContinuousClock.Instant) -> Int {
        let remaining = deadline - ContinuousClock.now
        if remaining <= .zero { return 0 }
        let seconds = remaining.components.seconds
        let attoseconds = remaining.components.attoseconds
        let millisFromSeconds = seconds > Int64(Int.max / 1000) ? Int.max : Int(seconds) * 1000
        let millisFromFraction = Int(attoseconds / 1_000_000_000_000_000)
        return max(0, millisFromSeconds + millisFromFraction)
    }

    private static func posixRead(_ fd: Int32, _ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.read(fd, buffer, count)
        #else
        Glibc.read(fd, buffer, count)
        #endif
    }
}
