import Foundation
import NexoProtocol
import Synchronization

/// The `git` of this Mac. It runs nothing the repository asks for, and neither uses the network nor asks for a password.
/// Only `WorktreeCreation` and `WorktreeRemoval` change anything with it.
///
/// `LocalGit` tells the branch of a terminal without it. This is for what only Git knows: which repository a folder is of,
/// and which worktrees it has.
/// The arguments go straight to the process, never through a shell. Nothing of its output or of its errors goes to a log.
struct GitCommand: Sendable {
    /// `/usr/bin/git` is not here: without the tools of Apple, it opens an installer on the screen.
    private static let candidates = [
        "/var/db/xcode_select_link/usr/bin/git",
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        "/opt/homebrew/bin/git",
    ]

    let executable: String
    /// Where Git looks for the settings of the person.
    private let home: String

    /// `nil` without any Git on this Mac.
    init?(home: String = NSHomeDirectory()) {
        guard let found = Self.candidates.first(where: { access($0, X_OK) == 0 }) else { return nil }
        self.init(executable: found, home: home)
    }

    init(executable: String, home: String = NSHomeDirectory()) {
        self.executable = executable
        self.home = home
    }

    /// Blocks its thread until it is done, up to `timeout` for everything. `folder` is absolute.
    func state(of folder: String, knownCommit: String?, timeout: Duration) -> GitState {
        switch Self.repository(around: folder) {
        case .folder: break
        case .none: return .none
        case .unreadable: return .unreadable
        }
        let deadline = ContinuousClock.now + timeout
        func git(_ arguments: String...) -> Answer? { run(arguments, in: folder, until: deadline, limit: 64 << 10) }

        guard let head = git("symbolic-ref", "--quiet", "HEAD"), head.isYesOrNo,
              let commit = git("rev-parse", "--verify", "--quiet", "HEAD^{commit}"), commit.isYesOrNo
        else { return .unreadable }

        var firstCommit: String?
        if let knownCommit, Self.isCommit(knownCommit) {
            guard let known = git("cat-file", "-e", "\(knownCommit)^{commit}") else { return .unreadable }
            // With one it does not have, Git ends with an error of its own, and not with 1.
            if known.code == 0 { firstCommit = knownCommit }
        }
        if firstCommit == nil, commit.code == 0 {
            // The last argument says that `HEAD` is not a file: the repository may have one with this name.
            guard let roots = git("rev-list", "--max-parents=0", "HEAD", "--"), roots.code == 0 else { return .unreadable }
            firstCommit = roots.text.split(separator: "\n").last.map(String.init).flatMap { Self.isCommit($0) ? $0 : nil }
        }
        return .repository(
            // Not the short name of Git, which changes when a tag has the same.
            branch: head.code == 0 ? LocalGit.branchName(ofReference: head.text.trimmingCharacters(in: .newlines)) : nil,
            hasCommits: commit.code == 0, firstCommit: firstCommit
        )
    }

    enum Repository: Equatable {
        /// The one with a `.git`: the folder itself or the nearest above.
        case folder(String)
        case none
        /// The disk or macOS refused, and there may be one.
        case unreadable
    }

    /// Starts no process.
    static func repository(around folder: String) -> Repository {
        var url = URL(filePath: folder, directoryHint: .isDirectory)
        while true {
            var info = stat()
            let found = lstat(url.appending(path: ".git").path(percentEncoded: false), &info), reason = errno
            if found == 0 {
                let path = url.path(percentEncoded: false)
                return .folder(path != "/" && path.hasSuffix("/") ? String(path.dropLast()) : path)
            }
            guard reason == ENOENT || reason == ENOTDIR else { return .unreadable }
            guard url.pathComponents.count > 1 else { return .none }
            url.deleteLastPathComponent()
        }
    }

    static func isCommit(_ text: String) -> Bool {
        [40, 64].contains(text.utf8.count) && text.utf8.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }
    }

    // MARK: Process

    struct Answer {
        var code: Int32
        var data: Data
        /// Of one that failed.
        var complaint: Complaint?
        var text: String { String(decoding: data, as: UTF8.self) }
        /// With `--quiet`, 1 is a plain no. Anything above is an error.
        var isYesOrNo: Bool { code == 0 || code == 1 }
    }

    /// All that is ever told of what Git complains about. Its words stay here: they have paths, and names that the
    /// repository chose.
    enum Complaint { case noSpace, busy, denied }

    /// Why there is no answer.
    enum Failure: Error { case notStarted, late, tooMuch, killed, stopped }

    /// Ends every command that has it, and lets no other start. From any thread.
    final class Stop: Sendable {
        private let asked = Mutex(false)
        var isAsked: Bool { asked.withLock { $0 } }
        func ask() { asked.withLock { $0 = true } }
    }

    struct Deadline: Sendable {
        /// In seconds.
        let remaining: @Sendable () -> Double

        init(_ instant: ContinuousClock.Instant) { remaining = { (instant - .now) / .seconds(1) } }

        /// The time the Mac sleeps does not count.
        init(awakeFor duration: Duration) {
            let instant = SuspendingClock.now + duration
            remaining = { (instant - .now) / .seconds(1) }
        }
    }

    struct Options {
        /// Over the same ones written anywhere else. They go in the environment: with `-c`, a name with `=` would end there.
        var settings: [(name: String, value: String)] = []
        /// In the place of the index of the worktree.
        var index: String?
        var stop: Stop?
        /// Git gets a moment to take its locks away before it is killed.
        var isWriting = false
        /// Literal names or batch requests, never put into the command line.
        var input: Data?
        var rejectWarnings = false
        /// When set, deliver stdout in bounded chunks instead of retaining it in the answer.
        var consumeOutput: ((Data) -> Void)?
    }

    /// `nil` when it did not start, was too slow, said more than `limit` bytes or was killed.
    func run(
        _ arguments: [String], in folder: String, until deadline: ContinuousClock.Instant, limit: Int
    ) -> Answer? {
        try? run(arguments, in: folder, until: Deadline(deadline), limit: limit, Options())
    }

    /// The only way `git` runs, so that what is turned off below is off for every command.
    func run(
        _ arguments: [String], in folder: String, until deadline: Deadline, limit: Int, _ options: Options
    ) throws(Failure) -> Answer {
        if options.stop?.isAsked == true { throw .stopped }
        guard deadline.remaining() > 0 else { throw .late }
        let process = Process(), output = Pipe(), errors = Pipe(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(filePath: executable)
        process.arguments = ["-C", folder] + Self.fixedSettings.flatMap { ["-c", $0] } + arguments
        process.environment = environment(options)
        let input = options.input.map { _ in Pipe() }
        defer {
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            try? input?.fileHandleForWriting.close()
        }
        if let input {
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw .notStarted }
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { throw .notStarted }
        let pid = process.processIdentifier, hasGroup = getpgid(pid) == pid
        var hasEnded = false
        func wait(_ seconds: Double) { hasEnded = hasEnded || ended.wait(timeout: .now() + seconds) == .success }
        /// With a group of its own, what it started hears it too, also after Git is gone. Without one, the number may already
        /// be of another process then.
        func signal(_ signal: Int32) {
            if hasGroup { kill(-pid, signal) } else if !hasEnded { kill(pid, signal) }
        }

        let said: (output: Data, errors: Data)
        do throws(Failure) {
            said = try Self.read(
                output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor,
                until: deadline, limit: limit, options.stop, input?.fileHandleForWriting, options.input ?? Data(), options.consumeOutput
            )
            // One that has nothing else to say may still take long to end.
            while true {
                wait(Self.pause(deadline, options.stop))
                if hasEnded { break }
                if options.stop?.isAsked == true { throw .stopped }
                guard deadline.remaining() > 0 else { throw .late }
            }
        } catch {
            wait(0)
            if options.isWriting {
                // Not `SIGTERM`: the service ignores it, and what it starts does too.
                signal(SIGINT)
                let end = ContinuousClock.now + Self.grace
                while hasGroup ? kill(-pid, 0) == 0 : !hasEnded, ContinuousClock.now < end {
                    usleep(20_000)
                    wait(0)
                }
            }
            // One stuck in the disk only ends when the disk lets go, and nobody waits for it.
            signal(SIGKILL)
            throw error
        }
        guard process.terminationReason == .exit else {
            signal(SIGKILL)
            throw .killed
        }
        // No signal from here on: Git ended by itself, and the number may already be of another group.
        let code = process.terminationStatus
        if options.rejectWarnings && !said.errors.isEmpty { throw .killed }
        return Answer(code: code, data: said.output, complaint: code == 0 ? nil : Self.complaint(said.errors))
    }

    /// How long Git has to end by itself. The service waits a little more than this before it exits.
    private static let grace = Duration.seconds(1.5)

    /// In seconds. While there is nothing to hear from Git, it still has to hear that it must stop.
    private static func pause(_ deadline: Deadline, _ stop: Stop?) -> Double {
        let remaining = max(0, deadline.remaining())
        return stop == nil ? remaining : min(remaining, 0.1)
    }

    /// Over what is written anywhere.
    private static let fixedSettings = [
        // The configuration of the repository may name a program for Git to run even in a reading.
        "core.fsmonitor=false",
        // A folder inside it may pretend to be a repository.
        "safe.bareRepository=explicit",
        // Every hook that is a file. `GitPrograms` has the ones that are settings.
        "core.hooksPath=/dev/null",
        // A name that macOS takes for `.git` is no file of a branch.
        "core.protectHFS=true",
        // Everything happens in the one process that can be ended, and in no other repository.
        "checkout.workers=1", "submodule.recurse=false",
        // Nothing beside the index it was told to write.
        "core.splitIndex=false",
    ]

    private func environment(_ options: Options) -> [String: String] {
        var environment = [
            "HOME": home,
            "LC_ALL": "C",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_NO_LAZY_FETCH": "1",
            // An older Git does not know the line above. With no protocol allowed, it has nowhere to fetch from.
            "GIT_ALLOW_PROTOCOL": "",
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_PAGER": "cat",
        ]
        environment["GIT_INDEX_FILE"] = options.index
        guard !options.settings.isEmpty else { return environment }
        environment["GIT_CONFIG_COUNT"] = String(options.settings.count)
        for (i, setting) in options.settings.enumerated() {
            environment["GIT_CONFIG_KEY_\(i)"] = setting.name
            environment["GIT_CONFIG_VALUE_\(i)"] = setting.value
        }
        return environment
    }

    /// Everything up to the end of both. Of the errors, only the start is kept.
    private static func read(
        _ output: Int32, _ errors: Int32, until deadline: Deadline, limit: Int, _ stop: Stop?,
        _ writer: FileHandle?, _ input: Data, _ consume: ((Data) -> Void)?
    ) throws(Failure) -> (output: Data, errors: Data) {
        var all = Data(), complaints = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        var sources = [output, errors].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var offset = 0, remaining = limit
        if let writer {
            if input.isEmpty { try? writer.close() }
            else { sources.append(pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0)) }
        }
        while sources.contains(where: { $0.fd >= 0 }) {
            if stop?.isAsked == true { throw .stopped }
            guard deadline.remaining() > 0 else { throw .late }
            let found = poll(&sources, nfds_t(sources.count), Int32(pause(deadline, stop) * 1000) + 1)
            guard found >= 0 || errno == EINTR else { throw .killed }
            guard found > 0 else { continue }
            for i in sources.indices where sources[i].fd >= 0 && sources[i].revents != 0 {
                if i == 2 {
                    let count = input.withUnsafeBytes { bytes in
                        Darwin.write(sources[i].fd, bytes.baseAddress! + offset, min(input.count - offset, 4096))
                    }
                    if count < 0, errno == EINTR || errno == EAGAIN { continue }
                    guard count > 0 else { throw .killed }
                    offset += count
                    if offset == input.count {
                        try? writer?.close()
                        sources[i].fd = -1
                    }
                    continue
                }
                let count = Darwin.read(sources[i].fd, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw .killed }
                if count == 0 {
                    // `poll` leaves out one that is negative.
                    sources[i].fd = -1
                } else if i == 0 {
                    guard count <= remaining else { throw .tooMuch }
                    remaining -= count
                    if let consume { consume(Data(chunk.prefix(count))) }
                    else { all += chunk.prefix(count) }
                } else if complaints.count < complaintLimit {
                    complaints += chunk.prefix(count)
                }
            }
        }
        return (all, complaints)
    }

    private static let complaintLimit = 16 << 10

    /// The name of a file may have any of these words too. The worst of it is another explanation on the screen.
    static func complaint(_ words: Data) -> Complaint? {
        let text = String(decoding: words, as: UTF8.self)
        func has(_ parts: String...) -> Bool { parts.contains { text.contains($0) } }
        // Git does not always tell the reason why it could not write, and a full disk is the usual one.
        if has("No space left on device", "Out of diskspace", "Disc quota exceeded", "unable to write file", "couldn't write") {
            return .noSpace
        }
        if has(".lock': File exists") { return .busy }
        if has("Permission denied", "Operation not permitted", "Read-only file system") { return .denied }
        return nil
    }
}
