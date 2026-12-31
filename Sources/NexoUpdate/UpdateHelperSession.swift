import CNexoPosix
import Darwin
import Dispatch
import Foundation
import NexoProtocol

package protocol UpdateHelperSession: AnyObject, Sendable {
    var isAlive: Bool { get }
    func send(_ command: UpdateHelperCommand) throws(UpdateFailure)
    func nextEvent(timeout: Duration) async throws(UpdateFailure) -> UpdateHelperEvent
    func terminate()
    func detachAfterHandoff()
}

package protocol UpdateHelperLauncher: Sendable {
    func launch() async throws(UpdateFailure) -> any UpdateHelperSession
}

package protocol UpdatePreflightChecker: Sendable {
    func check(bundleURL: URL, expectedBytes: Int64) throws(UpdateFailure)
    func checkAtomicSwap(bundleURL: URL) throws(UpdateFailure)
}

/// Checks installation preconditions on the target volume before authorizing replacement.
package struct LiveUpdatePreflightChecker: UpdatePreflightChecker {
    private static let minimumFreeBytes: Int64 = 256 * 1024 * 1024

    package init() {}

    package func check(bundleURL: URL, expectedBytes: Int64) throws(UpdateFailure) {
        let resolvedApp = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedApp.pathExtension == "app" else { throw .noAccess }

        let appPath = resolvedApp.path(percentEncoded: false)
        if appPath.contains("/AppTranslocation/") {
            throw .noAccess
        }

        let parentURL = resolvedApp.deletingLastPathComponent()
        let parentPath = parentURL.path(percentEncoded: false)

        if let values = try? parentURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            throw .noAccess
        }

        guard access(parentPath, W_OK) == 0, access(appPath, W_OK) == 0 else {
            throw .noAccess
        }

        try checkAtomicSwap(bundleURL: resolvedApp)

        let required = max(Self.minimumFreeBytes, expectedBytes > 0 ? expectedBytes * 3 : Self.minimumFreeBytes)
        if let available = availableBytes(at: parentURL), available < required {
            throw .noSpace
        }
    }

    /// Requires APFS / volume atomic swap (`RENAME_SWAP`) so Sparkle never falls back to a non-atomic two-step move.
    package func checkAtomicSwap(bundleURL: URL) throws(UpdateFailure) {
        let parentURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let parentPath = parentURL.path(percentEncoded: false)
        let values = try? parentURL.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
        guard values?.volumeSupportsSwapRenaming == true,
              nexo_supports_copy_renames(parentPath) == 1
        else {
            throw .installation
        }
    }

    private func availableBytes(at url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }
}

/// Spawns `Contents/Helpers/NexoUpdater.app/Contents/MacOS/NexoUpdater` over an authenticated Unix `socketpair`.
package struct LiveUpdateHelperLauncher: UpdateHelperLauncher {
    private static let handshakeCall: UInt8 = 0xFF
    private static let challengeLength = 32
    private static let handshakeLimit: Duration = .seconds(2)

    private let helperExecutable: URL
    private let expectedHash: CodeHash

    package init?(bundleURL: URL) {
        let resolvedBundle = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let executable = resolvedBundle.appending(path: "Contents/Helpers/NexoUpdater.app/Contents/MacOS/NexoUpdater")
        var info = stat()
        guard lstat(executable.path(percentEncoded: false), &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              access(executable.path(percentEncoded: false), X_OK) == 0,
              let hash = CodeHash.ofFile(executable)
        else { return nil }
        self.helperExecutable = executable
        self.expectedHash = hash
    }

    package func launch() async throws(UpdateFailure) -> any UpdateHelperSession {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw .installation
        }
        let windowFD = pair[0]
        let helperFD = pair[1]
        guard fcntl(windowFD, F_SETFD, FD_CLOEXEC) == 0 else {
            close(windowFD)
            close(helperFD)
            throw .installation
        }

        let helperPath = helperExecutable.path(percentEncoded: false)
        var arguments = [strdup(helperPath), nil]
        var environment = Self.sanitizedEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for item in arguments + environment { free(item) }
        }

        var childPid: pid_t = 0
        var inherited = helperFD
        let spawned = nexo_spawn_detached(helperPath, &arguments, &environment, &inherited, 1, &childPid)
        close(helperFD)
        guard spawned == 0, childPid > 1 else {
            close(windowFD)
            throw .installation
        }

        let pid = childPid
        let expected = expectedHash
        let authenticated: Bool = await withCheckedContinuation { continuation in
            DispatchQueue(label: "nexo.updater-handshake").async {
                let ok = Self.authenticate(descriptor: windowFD, expectedPid: pid, expectedHash: expected)
                continuation.resume(returning: ok)
            }
        }

        guard authenticated else {
            close(windowFD)
            kill(pid, SIGKILL)
            Self.reap(pid)
            throw .installation
        }

        return LiveUpdateHelperSession(descriptor: windowFD, pid: pid)
    }

    private static func sanitizedEnvironment() -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var clean: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LC_ALL": "C",
        ]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR"] {
            if let value = current[key], !value.isEmpty {
                clean[key] = value
            }
        }
        return clean
    }

    private static func authenticate(descriptor: Int32, expectedPid: pid_t, expectedHash: CodeHash) -> Bool {
        let origFlags = fcntl(descriptor, F_GETFL)
        guard origFlags >= 0, fcntl(descriptor, F_SETFL, origFlags | O_NONBLOCK) == 0 else { return false }
        defer { _ = fcntl(descriptor, F_SETFL, origFlags) }

        let deadline = ContinuousClock.now + handshakeLimit
        guard sendExact(descriptor, [handshakeCall], deadline: deadline),
              let greeting = recvExact(descriptor, count: 1 + challengeLength, deadline: deadline),
              greeting.first == handshakeCall
        else { return false }

        var firstAudit = audit_token_t()
        guard nexo_peer_token(descriptor, &firstAudit) == 0 else { return false }
        let peerProcess = ProcessToken(firstAudit)
        guard peerProcess.pid == expectedPid, expectedHash.isRunning(in: firstAudit) else { return false }

        let helperNonce = Array(greeting.dropFirst())
        let windowNonce = (0..<challengeLength).map { _ in UInt8.random(in: .min ... .max) }
        guard sendExact(descriptor, windowNonce + helperNonce, deadline: deadline),
              let echoed = recvExact(descriptor, count: challengeLength, deadline: deadline),
              constantTimeEqual(echoed, windowNonce),
              ProcessToken(peerOf: descriptor) == peerProcess
        else { return false }
        return true
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhs.count {
            diff |= lhs[index] ^ rhs[index]
        }
        return diff == 0
    }

    private static func sendExact(_ fd: Int32, _ bytes: [UInt8], deadline: ContinuousClock.Instant) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress! + sent, bytes.count - sent, Int32(MSG_NOSIGNAL))
            }
            if count > 0 {
                sent += count
                continue
            }
            guard count < 0, errno == EAGAIN || errno == EINTR else { return false }
            let remaining = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
            guard remaining > 0 else { return false }
            var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            _ = poll(&wait, 1, Int32(remaining.rounded(.up)))
        }
        return true
    }

    private static func recvExact(_ fd: Int32, count: Int, deadline: ContinuousClock.Instant) -> [UInt8]? {
        var received: [UInt8] = []
        received.reserveCapacity(count)
        while received.count < count {
            var chunk = [UInt8](repeating: 0, count: count - received.count)
            let got = recv(fd, &chunk, chunk.count, MSG_DONTWAIT)
            if got > 0 {
                received.append(contentsOf: chunk.prefix(got))
                continue
            }
            guard got < 0, errno == EAGAIN || errno == EINTR else { return nil }
            let remaining = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
            guard remaining > 0 else { return nil }
            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&wait, 1, Int32(remaining.rounded(.up)))
        }
        return received
    }

    fileprivate static func reap(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            source.cancel()
        }
        source.activate()
    }
}

package final class LiveUpdateHelperSession: UpdateHelperSession, @unchecked Sendable {
    private let lock = NSLock()
    private let readQueue = DispatchQueue(label: "nexo.updater-session.read")
    private var descriptor: Int32
    private let pid: pid_t
    private var exitSource: (any DispatchSourceProcess)?
    private var buffer = Data()
    private var closed = false
    private var installSent = false
    private var handedOff = false
    private var childExited = false

    init(descriptor: Int32, pid: pid_t) {
        self.descriptor = descriptor
        self.pid = pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { [weak self] in
            if let self {
                self.reapUnderLock()
            } else {
                var status: Int32 = 0
                _ = waitpid(pid, &status, WNOHANG)
            }
            source.cancel()
        }
        exitSource = source
        source.activate()
    }

    deinit {
        let fd: Int32 = lock.withLock {
            let current = descriptor
            descriptor = -1
            closed = true
            if !handedOff && !installSent && !childExited {
                var status: Int32 = 0
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped > 0 || (reaped < 0 && errno == ECHILD) {
                    childExited = true
                } else {
                    _ = kill(pid, SIGTERM)
                }
            }
            return current
        }
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func reapUnderLock() {
        lock.withLock {
            if !childExited {
                var status: Int32 = 0
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped > 0 || (reaped < 0 && errno == ECHILD) {
                    childExited = true
                    exitSource = nil
                }
            }
        }
    }

    package var isAlive: Bool {
        let canBeAlive = lock.withLock { !closed && !childExited && descriptor >= 0 }
        guard canBeAlive else { return false }
        return kill(pid, 0) == 0
    }

    package func send(_ command: UpdateHelperCommand) throws(UpdateFailure) {
        guard let line = command.encodeLine() else { throw .badPackage }
        let fd: Int32 = lock.withLock {
            guard !closed else { return -1 }
            if command == .install { installSent = true }
            return descriptor
        }
        guard fd >= 0 else { throw .interrupted }

        var sent = 0
        while sent < line.count {
            let written = line.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress! + sent, line.count - sent, Int32(MSG_NOSIGNAL))
            }
            if written > 0 {
                sent += written
                continue
            }
            if written < 0 && errno == EINTR { continue }
            throw .interrupted
        }
    }

    package func nextEvent(timeout: Duration) async throws(UpdateFailure) -> UpdateHelperEvent {
        let result: Result<UpdateHelperEvent, UpdateFailure> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                readQueue.async {
                    continuation.resume(returning: self.readNextEventBlocking(timeout: timeout))
                }
            }
        } onCancel: {
            self.shutdownSocket()
        }
        return try result.get()
    }

    private func readNextEventBlocking(timeout: Duration) -> Result<UpdateHelperEvent, UpdateFailure> {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let line = popLineFromBuffer() {
                guard let event = UpdateHelperProtocol.decodeEvent(line) else {
                    return .failure(.badPackage)
                }
                return .success(event)
            }
            if buffer.count > UpdateHelperProtocol.maxLineBytes {
                return .failure(.badPackage)
            }

            let fd = lock.withLock { closed ? -1 : descriptor }
            guard fd >= 0 else { return .failure(.interrupted) }

            let remainingMs = ContinuousClock.now.duration(to: deadline) / .milliseconds(1)
            guard remainingMs > 0 else { return .failure(.interrupted) }
            let sliceMs = Int32(min(remainingMs.rounded(.up), 250))

            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&wait, 1, sliceMs)
            if ready == 0 {
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                return .failure(.interrupted)
            }
            if (wait.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                return .failure(.interrupted)
            }

            var chunk = [UInt8](repeating: 0, count: 2048)
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                buffer.append(contentsOf: chunk.prefix(count))
                if buffer.count > UpdateHelperProtocol.maxLineBytes {
                    return .failure(.badPackage)
                }
                continue
            }
            if count < 0 && errno == EINTR { continue }
            return .failure(.interrupted)
        }
    }

    private func popLineFromBuffer() -> Data? {
        guard let index = buffer.firstIndex(of: 0x0A) else { return nil }
        let line = Data(buffer[..<index])
        buffer.removeSubrange(...index)
        return line
    }

    private func shutdownSocket() {
        lock.withLock {
            guard !closed, descriptor >= 0 else { return }
            _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        }
    }

    /// Closes the socket descriptor strictly on `readQueue` after any active `poll`/`recv` loop has exited.
    private func closeDescriptorOnReadQueue() {
        let fd: Int32 = lock.withLock {
            let current = descriptor
            descriptor = -1
            return current
        }
        if fd >= 0 {
            close(fd)
        }
    }

    package func terminate() {
        let shouldKill: Bool = lock.withLock {
            let wasClosed = closed
            closed = true
            let fd = descriptor
            if !wasClosed, fd >= 0 {
                if !handedOff, let discardLine = UpdateHelperCommand.discard.encodeLine() {
                    _ = discardLine.withUnsafeBytes { raw in
                        Darwin.send(fd, raw.baseAddress, raw.count, Int32(MSG_NOSIGNAL | MSG_DONTWAIT))
                    }
                }
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                readQueue.async { self.closeDescriptorOnReadQueue() }
            }
            // After `install` has been sent, never SIGTERM/SIGKILL immediately: let the helper handle
            // discard/EOF cleanly (skip before handoff or complete swap cleanly).
            return !handedOff && !installSent && !wasClosed && !childExited
        }
        if shouldKill {
            sendSignalIfStillRunning(SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
                self?.sendSignalIfStillRunning(SIGKILL)
            }
        }
    }

    private func sendSignalIfStillRunning(_ signalNumber: Int32) {
        lock.withLock {
            guard !handedOff, !installSent, !childExited else { return }
            var status: Int32 = 0
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped > 0 || (reaped < 0 && errno == ECHILD) {
                childExited = true
                return
            }
            _ = kill(pid, signalNumber)
        }
    }

    package func detachAfterHandoff() {
        let hasFD: Bool = lock.withLock {
            handedOff = true
            closed = true
            return descriptor >= 0
        }
        if hasFD {
            readQueue.async { self.closeDescriptorOnReadQueue() }
        }
    }
}
