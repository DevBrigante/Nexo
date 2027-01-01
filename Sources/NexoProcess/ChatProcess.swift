import Foundation

/// Frames bytes without interpreting JSON. The consumer decides how to handle malformed messages.
struct ChatLineReader {
    static let limit = 8 * 1024 * 1024
    private var line = Data()
    private var discarding = false

    mutating func read(_ bytes: UnsafeRawBufferPointer, emit: (ChatProcessEvent) -> Void) {
        var start = 0
        for end in bytes.indices where bytes[end] == 10 {
            append(UnsafeRawBufferPointer(rebasing: bytes[start..<end]), emit: emit)
            if !discarding { emit(.line(line)) }
            line = Data()
            discarding = false
            start = end + 1
        }
        append(UnsafeRawBufferPointer(rebasing: bytes[start...]), emit: emit)
    }

    private mutating func append(_ bytes: UnsafeRawBufferPointer, emit: (ChatProcessEvent) -> Void) {
        guard !discarding else { return }
        guard bytes.count <= Self.limit - line.count else {
            line = Data()
            discarding = true
            emit(.oversizedLine)
            return
        }
        line.append(contentsOf: bytes)
    }

    mutating func finish(emit: (ChatProcessEvent) -> Void) {
        if !line.isEmpty { emit(.unterminatedLine) }
        line = Data()
    }
}

package enum ChatProcessEvent: Equatable, Sendable {
    case line(Data)
    case oversizedLine
    case unterminatedLine
    case inputWritten(id: UInt64)
    case inputFailed(id: UInt64, acceptedBytes: Int, error: Int32)
    case launchFailed(error: Int32)
    case outputClosed
    case outputFailed(error: Int32)
    /// Exit code, or the negative signal number.
    case exited(Int32)
    /// Whether shutdown confirmed that the observed processes are gone. Stream evidence arrives separately.
    case finished(observedProcessesGone: Bool)
}

package struct ChatLaunch: Codable, Equatable, Sendable {
    /// Which folder it is, whatever comes to its path later.
    package struct DirectoryIdentity: Codable, Equatable, Hashable, Sendable {
        package let device: UInt64
        package let inode: UInt64

        package init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }

        package init(_ info: stat) {
            self.init(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
        }
    }

    package let executable: String
    /// Arguments after argv[0].
    package let arguments: [String]
    package let environment: [String: String]
    package let directory: String
    /// The keeper opens `directory`, and starts nothing when it is another one by then.
    package let directoryIdentity: DirectoryIdentity?

    package init(
        executable: String, arguments: [String], environment: [String: String], directory: String,
        directoryIdentity: DirectoryIdentity? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.directoryIdentity = directoryIdentity
    }

    fileprivate var valid: Bool {
        executable.hasPrefix("/") && directory.hasPrefix("/") &&
        ([executable, directory] + arguments).allSatisfy { !$0.utf8.contains(0) } &&
        environment.allSatisfy { key, value in
            !key.isEmpty && !key.contains("=") && !key.utf8.contains(0) && !value.utf8.contains(0)
        }
    }
}

#if os(macOS)
import CNexoPosix
import Darwin
import Synchronization

/// Owns one CLI. Callbacks run serially on its I/O queue and must return promptly.
package final class ChatProcess: Sendable {
    package enum Failure: Error {
        case invalidLaunch
        case instanceLimit
        case system(Int32)
    }

    private struct FailedStartup: Error {
        let pid: pid_t
        let reason: Int32
    }

    package enum Submission: Equatable {
        case queued
        case busy
        case closed
        case invalidLine
    }

    private struct Write {
        let id: UInt64
        let bytes: Data
        var offset = 0
    }

    private struct Input {
        var pending: Write?
        var closed = false
        var stopping = false
    }

    private struct Instances {
        var active = 0
        var abandoned: [UUID: any DispatchSourceProcess] = [:]
    }

    private static let instances = Mutex(Instances())
    private static let reaper = DispatchQueue(label: "nexo.chat-reaper")
    private let input = Mutex(Input())
    private let wakeup: ChatWakeup

    /// The helper path comes from the trusted installation. Launch happens on the I/O queue.
    package init(
        _ launch: ChatLaunch, supervisor: String, opening: Duration = .seconds(3), onEvent: @escaping @Sendable (ChatProcessEvent) -> Void
    ) throws {
        guard opening >= .milliseconds(1), opening <= .seconds(60), launch.valid, supervisor.hasPrefix("/"), !supervisor.utf8.contains(0),
              let config = try? JSONEncoder().encode(launch), config.count <= Self.configurationLimit
        else { throw Failure.invalidLaunch }

        wakeup = try ChatWakeup()
        guard Self.instances.withLock({ instances in
            // One for each chat that may be open, and one for a question about an account.
            guard instances.active < 5, instances.abandoned.count < 4 else { return false }
            instances.active += 1
            return true
        }) else { throw Failure.instanceLimit }

        DispatchQueue(label: "nexo.chat-process").async {
            defer { self.wakeup.closeWriter() }
            do {
                let (pid, cli, fds) = try self.start(supervisor: supervisor, configuration: config, opening: opening)
                self.run(pid: pid, cli: cli, fds: fds, emit: onEvent)
            } catch let failure as FailedStartup {
                Self.abandon(failure.pid)
                self.finishOpening(failure.reason, emit: onEvent)
            } catch Failure.system(let reason) {
                Self.instances.withLock { $0.active -= 1 }
                self.finishOpening(reason, emit: onEvent)
            } catch {
                Self.instances.withLock { $0.active -= 1 }
                self.finishOpening(EIO, emit: onEvent)
            }
        }
    }

    private func finishOpening(_ reason: Int32, emit: (ChatProcessEvent) -> Void) {
        failInput(reason, emit: emit)
        emit(.launchFailed(error: reason))
        emit(.finished(observedProcessesGone: false))
    }

    /// Queues a serialized JSON value. The capacity includes the record currently being written.
    package func send(_ json: Data, id: UInt64) -> Submission {
        guard !json.isEmpty, json.count <= ChatLineReader.limit, !json.contains(10),
              (try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed])) != nil
        else { return .invalidLine }
        let submission: Submission = input.withLock { state in
            guard !state.closed, !state.stopping else { return .closed }
            guard state.pending == nil else { return .busy }
            var bytes = json
            bytes.append(10)
            state.pending = Write(id: id, bytes: bytes)
            return .queued
        }
        if submission == .queued { wakeup.ring() }
        return submission
    }

    package func stop() {
        input.withLock { $0.stopping = true }
        wakeup.ring()
    }

    private func start(supervisor: String, configuration: Data, opening: Duration) throws -> (pid_t, ProcessRun, [Int32]) {
        guard !input.withLock({ $0.stopping }) else { throw Failure.system(ECANCELED) }
        var owned: [Int32] = []
        defer { owned.forEach { close($0) } }
        func pair(socket: Bool = false) throws -> [Int32] {
            var fds = [Int32](repeating: -1, count: 2)
            let result = socket ? socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) : pipe(&fds)
            guard result == 0 else { throw Failure.system(errno) }
            owned.append(contentsOf: fds)
            for fd in fds {
                guard fd > STDERR_FILENO, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                    throw Failure.system(fd <= STDERR_FILENO ? EBADF : errno)
                }
            }
            return fds
        }

        let control = try pair(socket: true)
        let stdin = try pair()
        let stdout = try pair()
        let stderr = try pair()
        let parent = [control[0], stdin[1], stdout[0], stderr[0]]
        let child = [control[1], stdin[0], stdout[1], stderr[1]]
        for fd in parent {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.system(errno) }
        }
        for fd in [control[0], stdin[1]] {
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.system(errno) }
        }

        var pid: pid_t = 0
        let arguments = [supervisor, "keep-chat", String(Int64(opening / .milliseconds(1)))]
        var args = arguments.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { args.forEach { free($0) } }
        guard !args.dropLast().contains(nil) else { throw Failure.system(ENOMEM) }
        guard nexo_spawn_detached(supervisor, &args, &environment, child, Int32(child.count), &pid) == 0 else {
            throw Failure.system(errno)
        }

        for fd in child { close(fd) }
        owned = parent
        let deadline = SuspendingClock.now + opening
        var length = Int32(configuration.count)
        let cancelled = { self.input.withLock { $0.stopping } }
        let sentLength = withUnsafeMutableBytes(of: &length) {
            Self.transfer(control[0], $0, writing: true, until: deadline, cancelled: cancelled)
        }
        var config = configuration
        let response = sentLength && config.withUnsafeMutableBytes({
            Self.transfer(control[0], $0, writing: true, until: deadline, cancelled: cancelled)
        }) ? Self.readWord(control[0], until: deadline, cancelled: cancelled) : nil
        guard response == 0 else {
            let reason = response ?? errno
            throw FailedStartup(pid: pid, reason: reason == 0 ? EIO : reason)
        }
        guard let child = Self.readWord(control[0], until: deadline, cancelled: cancelled), child > 1,
              let low = Self.readWord(control[0], until: deadline, cancelled: cancelled), let high = Self.readWord(control[0], until: deadline, cancelled: cancelled),
              let microseconds = Self.readWord(control[0], until: deadline, cancelled: cancelled)
        else { throw FailedStartup(pid: pid, reason: errno == 0 ? EIO : errno) }
        let seconds = (Int64(high) << 32) | Int64(UInt32(bitPattern: low))
        owned.removeAll()
        return (pid, ProcessRun(pid: child, seconds: seconds, microseconds: microseconds), parent)
    }

    private func run(pid: pid_t, cli: ProcessRun, fds: [Int32], emit: (ChatProcessEvent) -> Void) {
        let watcher = ChatProcessWatcher(wakeup)
        let supervisor = ProcessRecord.read(pid)?.run
        var known = ChatDescendants(leader: cli)
        var descriptors = fds
        func closeAt(_ index: Int) {
            if descriptors[index] >= 0 { close(descriptors[index]) }
            descriptors[index] = -1
        }

        var reader = ChatLineReader()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var stopBy: SuspendingClock.Instant?
        var sawExit = false
        var recovering = false
        var status: Int32 = 0
        var reaped = false
        var refreshBy = SuspendingClock.now

        func stopSupervisor() {
            if stopBy == nil { stopBy = .now + .seconds(9) }
            if descriptors[0] >= 0 { shutdown(descriptors[0], SHUT_WR) }
            closeAt(1)
            failInput(ECANCELED, emit: emit)
        }

        while true {
            let (stopping, pending) = input.withLock { ($0.stopping, $0.pending != nil) }
            if stopping && stopBy == nil { stopSupervisor() }
            if !reaped {
                let collected = waitpid(pid, &status, WNOHANG)
                reaped = collected == pid || (collected < 0 && errno == ECHILD)
                if collected < 0 && errno == ECHILD { status = -1 }
            }
            if reaped && descriptors[0] < 0 && descriptors[2] < 0 && descriptors[3] < 0 { break }
            if SuspendingClock.now >= refreshBy {
                watcher.refresh(&known, holdsLeaderPID: false, additional: supervisor)
                refreshBy = .now + .seconds(1)
            }
            if reaped && status != 0 && !recovering {
                recovering = true
                _ = ProcessEnding.endChat(cli, tracking: known, holdsPID: false)
                if stopBy == nil { stopBy = .now + .seconds(1) }
            }
            if let stopBy, SuspendingClock.now >= stopBy { break }

            var ready = descriptors.enumerated().map { index, fd in
                pollfd(fd: index == 1 && !pending ? -1 : fd,
                       events: index == 1 ? Int16(POLLOUT) : Int16(POLLIN), revents: 0)
            }
            ready.append(wakeup.pollDescriptor)
            let polled = poll(&ready, nfds_t(ready.count), ChatWakeup.delay(until: stopBy))
            if ready.last?.revents != 0 {
                wakeup.drain()
                refreshBy = .now
            }
            if polled < 0 {
                if errno == EINTR { continue }
                break
            }
            for index in [2, 3] where ready[index].revents != 0 {
                let fd = descriptors[index]
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    if index == 2 {
                        buffer.withUnsafeBytes { reader.read(UnsafeRawBufferPointer(rebasing: $0[..<count]), emit: emit) }
                    }
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    let reason = errno
                    closeAt(index)
                    if index == 2 {
                        reader.finish(emit: emit)
                        emit(count == 0 ? .outputClosed : .outputFailed(error: reason))
                    }
                }
            }
            if ready[0].revents != 0 {
                if !sawExit, let code = Self.readWord(descriptors[0], until: .now + .milliseconds(100)) {
                    sawExit = true
                    if stopBy == nil { stopBy = .now + .seconds(9) }
                    closeAt(1)
                    failInput(EPIPE, emit: emit)
                    emit(.exited(code))
                } else {
                    // A keeper lost before the CLI exited. Closing the input may end the CLI, and what it left without a parent
                    // can only be tied to it while it lives: look first.
                    if !sawExit { watcher.refresh(&known, holdsLeaderPID: false, additional: supervisor) }
                    closeAt(0)
                    if stopBy == nil { stopBy = .now + .seconds(9) }
                    closeAt(1)
                    failInput(EPIPE, emit: emit)
                }
            }
            if descriptors[1] >= 0 && ready[1].revents != 0, let event = writeInput(descriptors[1]) {
                if case .inputFailed = event { closeAt(1) }
                emit(event)
            }
            if sawExit && descriptors[2] < 0 && descriptors[3] < 0 && descriptors[0] >= 0 {
                shutdown(descriptors[0], SHUT_WR)
            }
        }

        let confirmed = sawExit && reaped && status == 0 &&
            !known.runs.contains(where: \.isAlive)
        for index in descriptors.indices { closeAt(index) }
        if !confirmed && !recovering {
            // The keeper can die before or after reporting CLI exit. Use only identities learned
            // while we could still prove their relationship to the CLI.
            _ = ProcessEnding.endChat(cli, tracking: known, holdsPID: false)
        }
        failInput(ECANCELED, emit: emit)
        if !reaped {
            Self.abandon(pid)
        } else {
            Self.instances.withLock { $0.active -= 1 }
        }
        emit(.finished(observedProcessesGone: confirmed))
    }

    private func writeInput(_ fd: Int32) -> ChatProcessEvent? {
        input.withLock { state in
            guard var pending = state.pending, !state.stopping else { return nil }
            let count = pending.bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + pending.offset, $0.count - pending.offset)
            }
            if count > 0 {
                pending.offset += count
                if pending.offset < pending.bytes.count {
                    state.pending = pending
                    return nil
                }
                state.pending = nil
                return .inputWritten(id: pending.id)
            }
            let reason = count == 0 ? EIO : errno
            guard reason != EAGAIN, reason != EINTR else { return nil }
            state.pending = nil
            state.closed = true
            return .inputFailed(id: pending.id, acceptedBytes: pending.offset, error: reason)
        }
    }

    private func failInput(_ error: Int32, emit: (ChatProcessEvent) -> Void) {
        let pending = input.withLock { state in
            state.closed = true
            defer { state.pending = nil }
            return state.pending
        }
        if let pending { emit(.inputFailed(id: pending.id, acceptedBytes: pending.offset, error: error)) }
    }

    fileprivate static let configurationLimit = 1024 * 1024

    fileprivate static func readWord(
        _ fd: Int32, until deadline: SuspendingClock.Instant, cancelled: () -> Bool = { false }
    ) -> Int32? {
        var word: Int32 = 0
        return withUnsafeMutableBytes(of: &word, { transfer(fd, $0, writing: false, until: deadline, cancelled: cancelled) }) ? word : nil
    }

    fileprivate static func transfer(
        _ fd: Int32, _ bytes: UnsafeMutableRawBufferPointer, writing: Bool, until deadline: SuspendingClock.Instant, cancelled: () -> Bool = { false }
    ) -> Bool {
        var offset = 0
        while offset < bytes.count {
            guard !cancelled() else { errno = ECANCELED; return false }
            guard SuspendingClock.now < deadline else {
                errno = ETIMEDOUT
                return false
            }
            let address = bytes.baseAddress! + offset
            let count = writing ? Darwin.write(fd, address, bytes.count - offset) : Darwin.read(fd, address, bytes.count - offset)
            if count > 0 { offset += count }
            else if count == 0 {
                errno = EPIPE
                return false
            } else if errno == EAGAIN {
                var ready = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
                if poll(&ready, 1, 20) < 0 && errno != EINTR { return false }
            } else if errno != EINTR { return false }
        }
        return true
    }

    private static func abandon(_ pid: pid_t) {
        let id = UUID()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reaper)
        let collect: @Sendable () -> Void = {
            instances.withLock { state in
                guard let source = state.abandoned[id] else { return }
                var result: pid_t
                repeat { result = waitpid(pid, nil, WNOHANG) } while result < 0 && errno == EINTR
                guard result == pid || (result < 0 && errno == ECHILD) else { return }
                state.abandoned.removeValue(forKey: id)
                source.cancel()
            }
        }
        // Check once after registration in case the child exited before the source was armed.
        source.setRegistrationHandler(handler: collect)
        // The exit is announced once, a moment before the child can be collected. So this waits, and does not only look.
        source.setEventHandler {
            guard instances.withLock({ $0.abandoned[id] != nil }) else { return }
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            instances.withLock { $0.abandoned.removeValue(forKey: id) }?.cancel()
        }
        instances.withLock {
            $0.active -= 1
            $0.abandoned[id] = source
        }
        source.activate()
    }
}

/// A nonblocking pipe coalesces work requests and process notifications into the I/O poll.
private final class ChatWakeup: Sendable {
    private let reader: Int32
    private let writer: Mutex<Int32?>

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw ChatProcess.Failure.system(errno) }
        for end in ends {
            guard fcntl(end, F_SETFD, FD_CLOEXEC) == 0, fcntl(end, F_SETFL, O_NONBLOCK) == 0 else {
                let reason = errno
                ends.forEach { close($0) }
                throw ChatProcess.Failure.system(reason)
            }
        }
        reader = ends[0]
        writer = Mutex(ends[1])
    }

    deinit {
        closeWriter()
        close(reader)
    }

    func closeWriter() {
        writer.withLock { end in
            if let end { close(end) }
            end = nil
        }
    }

    func ring() {
        writer.withLock { end in
            guard let end else { return }
            var byte: UInt8 = 0
            while write(end, &byte, 1) < 0 && errno == EINTR {}
        }
    }

    var pollDescriptor: pollfd { pollfd(fd: reader, events: Int16(POLLIN), revents: 0) }

    func drain() {
        var bytes = [UInt8](repeating: 0, count: 256)
        _ = read(reader, &bytes, bytes.count)
    }

    /// Periodic reconciliation covers a process that exits before its notification is registered.
    static func delay(until deadline: SuspendingClock.Instant?) -> Int32 {
        guard let deadline else { return 1000 }
        let left = (deadline - .now) / .milliseconds(1)
        return Int32(max(0, min(1000, left.rounded(.up))))
    }
}

/// Dispatch process sources use the kernel's fork and exit notifications on macOS.
private final class ChatProcessWatcher {
    private let queue = DispatchQueue(label: "nexo.chat-process-watch")
    private let wakeup: ChatWakeup
    private var watched: [ProcessRun: any DispatchSourceProcess] = [:]

    init(_ wakeup: ChatWakeup) { self.wakeup = wakeup }

    deinit { watched.values.forEach { $0.cancel() } }

    func refresh(_ tracked: inout ChatDescendants, holdsLeaderPID: Bool, additional: ProcessRun? = nil) {
        for _ in 0..<4 {
            tracked.refresh(holdsLeaderPID: holdsLeaderPID)
            var active = tracked.runs.union([tracked.leader])
            if let additional { active.insert(additional) }
            active = Set(active.filter { $0.isAlive })
            guard watch(active) else { return }
        }
    }

    private func watch(_ runs: Set<ProcessRun>) -> Bool {
        for run in Array(watched.keys) where !runs.contains(run) {
            watched.removeValue(forKey: run)?.cancel()
        }
        var added = false
        for run in runs where watched[run] == nil && run.isAlive {
            let source = DispatchSource.makeProcessSource(identifier: run.pid, eventMask: [.fork, .exec, .exit], queue: queue)
            source.setRegistrationHandler { [wakeup] in wakeup.ring() }
            source.setEventHandler { [wakeup] in wakeup.ring() }
            source.activate()
            watched[run] = source
            added = true
        }
        return added
    }

}

/// Entry point for the hidden keeper mode. Its control socket is never passed to the CLI.
package func runChatSupervisor(opening: Duration) -> Int32 {
    let control: Int32 = 3
    let standard: [Int32] = [4, 5, 6]
    let parent = getppid()
    var peer: uid_t = 0
    guard parent > 1, let launcher = ProcessRecord.read(parent)?.run, getppid() == parent,
          nexo_peer_uid(control, &peer) == 0, peer == getuid(),
          fcntl(control, F_SETFD, FD_CLOEXEC) == 0, fcntl(control, F_SETNOSIGPIPE, 1) == 0,
          fcntl(control, F_SETFL, O_NONBLOCK) == 0
    else { return 1 }

    func report(_ value: Int32) -> Bool {
        var word = value
        return withUnsafeMutableBytes(of: &word) {
            ChatProcess.transfer(control, $0, writing: true, until: .now + .milliseconds(100))
        }
    }

    guard let wakeup = try? ChatWakeup() else { return 1 }
    let termination = Mutex(false)
    signal(SIGTERM, SIG_IGN)
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global())
    termSource.setEventHandler {
        termination.withLock { $0 = true }
        wakeup.ring()
    }
    termSource.activate()
    defer { termSource.cancel() }

    let deadline = SuspendingClock.now + opening
    guard let length = ChatProcess.readWord(control, until: deadline), length > 0, length <= ChatProcess.configurationLimit
    else { return 1 }
    var config = Data(count: Int(length))
    guard config.withUnsafeMutableBytes({ ChatProcess.transfer(control, $0, writing: false, until: deadline) }),
          let launch = try? JSONDecoder().decode(ChatLaunch.self, from: config), launch.valid
    else { return 1 }

    func mayLaunch() -> Bool {
        var ready = pollfd(fd: control, events: Int16(POLLIN), revents: 0)
        return !termination.withLock { $0 } && SuspendingClock.now < deadline &&
            poll(&ready, 1, 0) == 0 && launcher.isAlive && getppid() == parent
    }
    guard mayLaunch() else { return 1 }

    let folder = open(launch.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else {
        _ = report(errno)
        return 1
    }
    if let expected = launch.directoryIdentity {
        var info = stat()
        guard fstat(folder, &info) == 0, ChatLaunch.DirectoryIdentity(info) == expected else {
            close(folder)
            _ = report(ESTALE)
            return 1
        }
    }
    let changed = fchdir(folder)
    let folderError = errno
    close(folder)
    guard changed == 0 else {
        _ = report(folderError)
        return 1
    }

    var args = ([launch.executable] + launch.arguments).map { strdup($0) }
    var environment = launch.environment.map { strdup("\($0.key)=\($0.value)") }
    defer { (args + environment).forEach { free($0) } }
    guard !args.contains(nil), !environment.contains(nil) else {
        _ = report(ENOMEM)
        return 1
    }
    args.append(nil)
    environment.append(nil)
    var pid: pid_t = 0
    guard mayLaunch() else { return 1 }
    let reason = nexo_spawn_chat(launch.executable, &args, &environment, standard, &pid)
    standard.forEach { close($0) }
    guard reason == 0 else {
        _ = report(reason)
        return 1
    }

    var seconds: Int64 = 0
    var microseconds: Int32 = 0
    let hasIdentity = nexo_chat_child_start(pid, &seconds, &microseconds) == 0
    let leader = ProcessRun(pid: pid, seconds: seconds, microseconds: microseconds)
    var known = ChatDescendants(leader: leader)
    var exitStatus: Int32 = 0
    var sawExit = false
    func observeExit() -> Bool {
        if sawExit { return true }
        let result = nexo_chat_exit(pid, &exitStatus)
        if result == 1 {
            sawExit = true
            _ = report(exitStatus)
        }
        return result >= 0
    }

    if !hasIdentity { _ = report(ESRCH) }
    if hasIdentity && report(0) && report(pid) && report(Int32(truncatingIfNeeded: seconds))
        && report(Int32(truncatingIfNeeded: seconds >> 32)) && report(microseconds) {
        let watcher = ChatProcessWatcher(wakeup)
        var drainBy: SuspendingClock.Instant?
        while true {
            watcher.refresh(&known, holdsLeaderPID: true)
            if termination.withLock({ $0 }) { break }
            guard observeExit() else { return 1 }
            if sawExit && drainBy == nil { drainBy = .now + .seconds(2) }
            if let drainBy, SuspendingClock.now >= drainBy { break }
            var ready = [pollfd(fd: control, events: Int16(POLLIN), revents: 0), wakeup.pollDescriptor]
            let delay = ChatWakeup.delay(until: drainBy)
            let result = poll(&ready, nfds_t(ready.count), delay)
            if ready[0].revents != 0 || (result < 0 && errno != EINTR) { break }
            if ready[1].revents != 0 { wakeup.drain() }
        }
    }

    let clean = ProcessEnding.endChat(leader, tracking: known, holdsPID: true)
    // macOS stops telling of a process as it starts to exit, a moment before it can be waited for.
    let exitBy = SuspendingClock.now + .seconds(1)
    while observeExit(), !sawExit, SuspendingClock.now < exitBy { usleep(1_000) }
    guard sawExit else { return 1 }
    var collected: pid_t
    repeat { collected = waitpid(pid, nil, 0) } while collected < 0 && errno == EINTR
    return clean && collected == pid ? 0 : 1
}
#endif
