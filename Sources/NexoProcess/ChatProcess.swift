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

enum ChatProcessEvent: Equatable, Sendable {
    case line(Data)
    case oversizedLine
    case unterminatedLine
    case inputWritten(id: UInt64)
    case inputFailed(id: UInt64, acceptedBytes: Int, error: Int32)
    case outputClosed
    case outputFailed(error: Int32)
    /// Exit code, or the negative signal number.
    case exited(Int32)
    /// True when the supervisor confirmed cleanup and the streams reached EOF.
    case finished(complete: Bool)
}

#if os(macOS)
import CNexoPosix
import Darwin
import Synchronization

struct ChatLaunch: Codable, Sendable {
    let executable: String
    /// Arguments after argv[0].
    let arguments: [String]
    let environment: [String: String]
    let directory: String

    fileprivate var valid: Bool {
        executable.hasPrefix("/") && directory.hasPrefix("/") &&
        ([executable, directory] + arguments).allSatisfy { !$0.utf8.contains(0) } &&
        environment.allSatisfy { key, value in
            !key.isEmpty && !key.contains("=") && !key.utf8.contains(0) && !value.utf8.contains(0)
        }
    }
}

/// Owns one CLI. Callbacks run serially on its I/O queue and must return promptly.
final class ChatProcess: Sendable {
    enum Failure: Error {
        case invalidLaunch
        case instanceLimit
        case system(Int32)
    }

    private struct FailedStartup: Error {
        let pid: pid_t
        let reason: Int32
    }

    enum Submission: Equatable {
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

    private static let instances = Mutex(0)
    private let input = Mutex(Input())

    /// The supervisor path comes from the trusted installation, independently of the CLI path.
    init(
        _ launch: ChatLaunch, supervisor: String, onEvent: @escaping @Sendable (ChatProcessEvent) -> Void
    ) throws {
        guard launch.valid, supervisor.hasPrefix("/"), !supervisor.utf8.contains(0),
              let config = try? JSONEncoder().encode(launch), config.count <= Self.configurationLimit
        else { throw Failure.invalidLaunch }

        guard Self.instances.withLock({ count in
            guard count < 4 else { return false }
            count += 1
            return true
        }) else { throw Failure.instanceLimit }

        do {
            let (pid, fds) = try Self.start(supervisor: supervisor, configuration: config)
            DispatchQueue(label: "nexo.chat-process").async {
                self.run(pid: pid, fds: fds, emit: onEvent)
            }
        } catch let failure as FailedStartup {
            DispatchQueue.global().async {
                Self.reap(failure.pid)
                Self.instances.withLock { $0 -= 1 }
            }
            throw Failure.system(failure.reason)
        } catch {
            Self.instances.withLock { $0 -= 1 }
            throw error
        }
    }

    /// Queues a serialized JSON value. The capacity includes the record currently being written.
    func send(_ json: Data, id: UInt64) -> Submission {
        guard !json.isEmpty, json.count <= ChatLineReader.limit, !json.contains(10),
              (try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed])) != nil
        else { return .invalidLine }
        return input.withLock { state in
            guard !state.closed, !state.stopping else { return .closed }
            guard state.pending == nil else { return .busy }
            var bytes = json
            bytes.append(10)
            state.pending = Write(id: id, bytes: bytes)
            return .queued
        }
    }

    func stop() {
        input.withLock { $0.stopping = true }
    }

    private static func start(supervisor: String, configuration: Data) throws -> (pid_t, [Int32]) {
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
        var args = [strdup(supervisor), nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { free(args[0]) }
        guard args[0] != nil else { throw Failure.system(ENOMEM) }
        guard nexo_spawn_detached(supervisor, &args, &environment, child, Int32(child.count), &pid) == 0 else {
            throw Failure.system(errno)
        }

        for fd in child { close(fd) }
        owned = parent
        let deadline = ContinuousClock.now + .seconds(3)
        var length = Int32(configuration.count)
        let sentLength = withUnsafeMutableBytes(of: &length) {
            transfer(control[0], $0, writing: true, until: deadline)
        }
        var config = configuration
        let response = sentLength && config.withUnsafeMutableBytes({
            transfer(control[0], $0, writing: true, until: deadline)
        }) ? readWord(control[0], until: deadline) : nil
        guard response == 0 else {
            let reason = response ?? errno
            throw FailedStartup(pid: pid, reason: reason == 0 ? EIO : reason)
        }
        owned.removeAll()
        return (pid, parent)
    }

    private func run(pid: pid_t, fds: [Int32], emit: (ChatProcessEvent) -> Void) {
        var descriptors = fds
        func closeAt(_ index: Int) {
            if descriptors[index] >= 0 { close(descriptors[index]) }
            descriptors[index] = -1
        }

        var reader = ChatLineReader()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var stopBy: ContinuousClock.Instant?
        var sawExit = false
        var outputOK = true
        var status: Int32 = 0
        var reaped = false

        func stopSupervisor() {
            if stopBy == nil { stopBy = .now + .seconds(4) }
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
            if let stopBy, ContinuousClock.now >= stopBy { break }

            var ready = descriptors.enumerated().map { index, fd in
                pollfd(fd: index == 1 && !pending ? -1 : fd,
                       events: index == 1 ? Int16(POLLOUT) : Int16(POLLIN), revents: 0)
            }
            let polled = poll(&ready, nfds_t(ready.count), 20)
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
                    outputOK = outputOK && count == 0
                    if index == 2 {
                        reader.finish(emit: emit)
                        emit(count == 0 ? .outputClosed : .outputFailed(error: reason))
                    }
                }
            }
            if ready[0].revents != 0 {
                if !sawExit, let code = Self.readWord(descriptors[0], until: .now + .milliseconds(100)) {
                    sawExit = true
                    if stopBy == nil { stopBy = .now + .seconds(4) }
                    closeAt(1)
                    failInput(EPIPE, emit: emit)
                    emit(.exited(code))
                } else {
                    closeAt(0)
                    if stopBy == nil { stopBy = .now + .seconds(4) }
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

        let complete = sawExit && descriptors[2] < 0 && descriptors[3] < 0 && outputOK && reaped && status == 0
        for index in descriptors.indices { closeAt(index) }
        failInput(ECANCELED, emit: emit)
        if !reaped {
            DispatchQueue.global().async {
                Self.reap(pid)
                Self.instances.withLock { $0 -= 1 }
            }
        } else {
            Self.instances.withLock { $0 -= 1 }
        }
        emit(.finished(complete: complete))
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

    fileprivate static func readWord(_ fd: Int32, until deadline: ContinuousClock.Instant) -> Int32? {
        var word: Int32 = 0
        return withUnsafeMutableBytes(of: &word, { transfer(fd, $0, writing: false, until: deadline) }) ? word : nil
    }

    fileprivate static func transfer(
        _ fd: Int32, _ bytes: UnsafeMutableRawBufferPointer, writing: Bool, until deadline: ContinuousClock.Instant
    ) -> Bool {
        var offset = 0
        while offset < bytes.count {
            guard ContinuousClock.now < deadline else {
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

    private static func reap(_ pid: pid_t) {
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }
}

/// Entry point only for the standalone supervisor. Its control socket is never passed to the CLI.
package func runChatSupervisor() -> Int32 {
    let control: Int32 = 3
    let standard: [Int32] = [4, 5, 6]
    guard fcntl(control, F_SETNOSIGPIPE, 1) == 0, fcntl(control, F_SETFL, O_NONBLOCK) == 0 else { return 1 }

    func report(_ value: Int32) -> Bool {
        var word = value
        return withUnsafeMutableBytes(of: &word) {
            ChatProcess.transfer(control, $0, writing: true, until: .now + .milliseconds(100))
        }
    }

    let deadline = ContinuousClock.now + .seconds(3)
    guard let length = ChatProcess.readWord(control, until: deadline), length > 0, length <= ChatProcess.configurationLimit
    else { return 1 }
    var config = Data(count: Int(length))
    guard config.withUnsafeMutableBytes({ ChatProcess.transfer(control, $0, writing: false, until: deadline) }),
          let launch = try? JSONDecoder().decode(ChatLaunch.self, from: config), launch.valid
    else { return 1 }

    var ready = pollfd(fd: control, events: Int16(POLLIN), revents: 0)
    guard poll(&ready, 1, 0) == 0 else { return 1 }

    let folder = open(launch.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else {
        _ = report(errno)
        return 1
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
    let reason = nexo_spawn_chat(launch.executable, &args, &environment, standard, &pid)
    standard.forEach { close($0) }
    guard reason == 0 else {
        _ = report(reason)
        return 1
    }

    var known: Set<ProcessRun> = []
    let leader = ProcessRecord.read(pid)?.run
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

    if report(0) {
        var drainBy: ContinuousClock.Instant?
        while true {
            if let leader { known.formUnion(ProcessEnding.descendants(of: leader)) }
            known = known.filter(\.isAlive)
            for child in Array(known) { known.formUnion(ProcessEnding.descendants(of: child)) }
            guard observeExit() else { return 1 }
            if sawExit && drainBy == nil { drainBy = .now + .seconds(1) }
            if let drainBy, ContinuousClock.now >= drainBy { break }
            var ready = pollfd(fd: control, events: Int16(POLLIN), revents: 0)
            let result = poll(&ready, 1, 20)
            if result > 0 || (result < 0 && errno != EINTR) { break }
        }
    }

    let clean = ProcessEnding.endChatGroup(pid, tracking: known)
    guard observeExit(), sawExit else { return 1 }
    var collected: pid_t
    repeat { collected = waitpid(pid, nil, 0) } while collected < 0 && errno == EINTR
    return clean && collected == pid ? 0 : 1
}
#endif
