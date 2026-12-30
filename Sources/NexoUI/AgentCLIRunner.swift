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
    /// Returns the ordered directories where CLIs are looked up for `home`.
    func searchPaths(home: String) async -> [String]

    /// Finds an executable regular file named `name` inside `paths`.
    func findExecutable(named name: String, in paths: [String]) -> String?

    /// Executes `executable` directly with `arguments` (never through a shell).
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: Duration,
        outputLimit: Int
    ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult
}

/// Strips ANSI escapes, terminal control characters, and bidi overrides from untrusted CLI output.
enum AgentTextSanitizer {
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

    /// Formats a path with `~` for `home` and backslash-escapes spaces and shell metacharacters for display.
    static func shellDisplayPath(_ path: String, home: String) -> String {
        let shortened = abbreviateHome(path, home: home)
        var escaped = ""
        escaped.reserveCapacity(shortened.count)
        let special = Set(" \t\"'`$\\;&|<>()*?![]{}#")
        for character in shortened {
            if special.contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// Shortens a leading `home` prefix to `~` when on a path boundary.
    static func abbreviateHome(_ path: String, home: String) -> String {
        let cleanHome = home.hasSuffix("/") && home != "/" ? String(home.dropLast()) : home
        guard !cleanHome.isEmpty else { return path }
        if path == cleanHome { return "~" }
        if path.hasPrefix(cleanHome + "/") {
            return "~" + path.dropFirst(cleanHome.count)
        }
        return path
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

/// Real process runner used by the window on macOS (and tested with fake scripts on Linux).
struct SystemAgentCLIRunner: AgentCLIRunning {
    private static let shellProbeTimeout = Duration.seconds(3)
    private static let shellProbeOutputLimit = 64 << 10
    private static let terminationGrace = Duration.seconds(1)
    private static let pollSliceMilliseconds: Int32 = 100
    private static let readBufferBytes = 16 << 10

    /// Optional fixed search paths used in tests so the real login shell is never spawned.
    private let fixedSearchPaths: [String]?
    private let shellPathOverride: String?
    private let baseEnvironment: [String: String]

    init(
        fixedSearchPaths: [String]? = nil,
        shellPathOverride: String? = nil,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.fixedSearchPaths = fixedSearchPaths
        self.shellPathOverride = shellPathOverride
        self.baseEnvironment = baseEnvironment
    }

    func searchPaths(home: String) async -> [String] {
        if let fixedSearchPaths { return deduplicated(fixedSearchPaths) }
        var combined: [String] = []
        if let shellPATH = await readLoginShellPATH(home: home) {
            combined.append(contentsOf: splitPATH(shellPATH))
        }
        if let inherited = baseEnvironment["PATH"] {
            combined.append(contentsOf: splitPATH(inherited))
        }
        combined.append(contentsOf: Self.fallbackDirectories(home: home))
        return deduplicated(combined)
    }

    func findExecutable(named name: String, in paths: [String]) -> String? {
        guard !name.isEmpty,
              !name.contains("/"),
              name.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value != 0x7F })
        else { return nil }
        for directory in paths where !directory.isEmpty {
            let candidate = URL(filePath: directory, directoryHint: .isDirectory)
                .appending(path: name, directoryHint: .notDirectory)
                .path(percentEncoded: false)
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
        timeout: Duration,
        outputLimit: Int
    ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult {
        guard access(executable, X_OK) == 0 else { throw .notFound }
        var info = stat()
        guard stat(executable, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw .notFound }

        let result: Result<AgentCLIRunResult, AgentCLIRunFailure> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runSynchronously(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    timeout: timeout,
                    outputLimit: outputLimit
                ))
            }
        }
        return try result.get()
    }

    /// Builds a clean environment for a CLI command without leaking unrelated window variables.
    static func commandEnvironment(
        home: String,
        paths: [String],
        temporaryDirectory: String = NSTemporaryDirectory()
    ) -> [String: String] {
        [
            "HOME": home,
            "PATH": paths.joined(separator: ":"),
            "TMPDIR": temporaryDirectory,
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "CLICOLOR": "0",
        ]
    }

    static func fallbackDirectories(home: String) -> [String] {
        let cleanHome = home.hasSuffix("/") && home != "/" ? String(home.dropLast()) : home
        return [
            cleanHome + "/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
    }

    private func readLoginShellPATH(home: String) async -> String? {
        let shell = resolveAccountShell()
        guard access(shell, X_OK) == 0 else { return nil }
        let shellName = URL(filePath: shell).lastPathComponent
        let arguments: [String]
        switch shellName {
        case "fish":
            arguments = ["-l", "-c", "string join : $PATH"]
        case "csh", "tcsh":
            arguments = ["-l", "-c", "echo $PATH"]
        default:
            arguments = ["-l", "-c", "printf '%s' \"$PATH\""]
        }
        let environment: [String: String] = [
            "HOME": home,
            "SHELL": shell,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "dumb",
        ]
        guard let output = try? await run(
            executable: shell,
            arguments: arguments,
            environment: environment,
            timeout: Self.shellProbeTimeout,
            outputLimit: Self.shellProbeOutputLimit
        ), output.exitCode == 0 else {
            return nil
        }
        let text = AgentTextSanitizer.sanitize(output.stdout, allowNewlines: false)
        return text.isEmpty ? nil : text
    }

    private func resolveAccountShell() -> String {
        if let shellPathOverride, !shellPathOverride.isEmpty { return shellPathOverride }
        if let account = getpwuid(getuid())?.pointee, let rawShell = account.pw_shell, rawShell.pointee != 0 {
            return String(cString: rawShell)
        }
        if let envShell = baseEnvironment["SHELL"], !envShell.isEmpty { return envShell }
        return "/bin/zsh"
    }

    private func splitPATH(_ value: String) -> [String] {
        value.split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }

    private func deduplicated(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for path in paths where seen.insert(path).inserted {
            ordered.append(path)
        }
        return ordered
    }

    private static func runSynchronously(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: Duration,
        outputLimit: Int
    ) -> Result<AgentCLIRunResult, AgentCLIRunFailure> {
        let deadline = ContinuousClock.now + timeout
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let errFD = stderrPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(outFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(errFD, F_SETFD, FD_CLOEXEC)

        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }

        do {
            try process.run()
        } catch {
            return .failure(.notStarted)
        }
        defer {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }
        // Close our write ends so poll observes EOF as soon as the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let pid = process.processIdentifier
        let hasGroup = getpgid(pid) == pid
        var hasExited = false

        func waitExit(milliseconds: Int) -> Bool {
            if hasExited { return true }
            hasExited = ended.wait(timeout: .now() + .milliseconds(max(0, milliseconds))) == .success
            return hasExited
        }

        func terminateChild() {
            _ = waitExit(milliseconds: 0)
            if hasGroup {
                _ = kill(-pid, SIGINT)
            } else if !hasExited {
                _ = kill(pid, SIGINT)
            }
            let graceDeadline = ContinuousClock.now + terminationGrace
            while !waitExit(milliseconds: 20), ContinuousClock.now < graceDeadline {}
            if hasGroup {
                _ = kill(-pid, SIGKILL)
            } else if !hasExited {
                _ = kill(pid, SIGKILL)
            }
            _ = waitExit(milliseconds: 200)
        }

        var stdoutData = Data()
        var stderrData = Data()
        var totalBytes = 0
        var sources = [
            pollfd(fd: outFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: errFD, events: Int16(POLLIN), revents: 0),
        ]
        var chunk = [UInt8](repeating: 0, count: readBufferBytes)

        while sources.contains(where: { $0.fd >= 0 }) {
            let remaining = remainingMilliseconds(until: deadline)
            if remaining <= 0 {
                terminateChild()
                return .failure(.timedOut)
            }
            let slice = Int32(min(remaining, Int(pollSliceMilliseconds)))
            let ready = poll(&sources, nfds_t(sources.count), max(1, slice))
            if ready < 0 {
                if errno == EINTR { continue }
                terminateChild()
                return .failure(.terminated)
            }
            if ready == 0 { continue }
            for index in sources.indices where sources[index].fd >= 0 && sources[index].revents != 0 {
                let readCount = Self.posixRead(sources[index].fd, &chunk, chunk.count)
                if readCount < 0 {
                    if errno == EINTR { continue }
                    terminateChild()
                    return .failure(.terminated)
                }
                if readCount == 0 {
                    sources[index].fd = -1
                    continue
                }
                totalBytes += readCount
                if totalBytes > outputLimit {
                    terminateChild()
                    return .failure(.outputLimitExceeded)
                }
                if index == 0 {
                    stdoutData.append(contentsOf: chunk.prefix(readCount))
                } else {
                    stderrData.append(contentsOf: chunk.prefix(readCount))
                }
            }
        }

        while !waitExit(milliseconds: Int(pollSliceMilliseconds)) {
            if remainingMilliseconds(until: deadline) <= 0 {
                terminateChild()
                return .failure(.timedOut)
            }
        }

        guard process.terminationReason == .exit else {
            return .failure(.terminated)
        }
        return .success(AgentCLIRunResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        ))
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
