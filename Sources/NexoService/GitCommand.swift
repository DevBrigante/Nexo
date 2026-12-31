import Foundation
import NexoProtocol
import Synchronization

/// The `git` of this Mac. It runs nothing the repository asks for, and neither uses the network nor asks for a password.
/// Only `WorktreeCreation`, `WorktreeRemoval` and `WorktreeIntegration` change anything with it.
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
        /// Of a merge that failed: Git looked at every file first, and wrote none because of these.
        var obstacle: Obstacle?
        var text: String { String(decoding: data, as: UTF8.self) }
        /// With `--quiet`, 1 is a plain no. Anything above is an error.
        var isYesOrNo: Bool { code == 0 || code == 1 }
    }

    /// All that is ever told of what Git complains about. Its words stay here: they have paths, and names that the
    /// repository chose.
    enum Complaint { case noSpace, busy, denied }

    /// What Git would have to write over.
    enum Obstacle: Equatable { case changes, untracked }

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

        private init(remaining: @escaping @Sendable () -> Double) { self.remaining = remaining }

        init(_ instant: ContinuousClock.Instant) { remaining = { (instant - .now) / .seconds(1) } }

        /// The time the Mac sleeps does not count.
        init(awakeFor duration: Duration) { self.init(duration, on: SuspendingClock()) }

        init(_ duration: Duration, on clock: any Clock<Duration>) { remaining = Self.countdown(duration, clock) }

        private static func countdown<C: Clock>(_ duration: Duration, _ clock: C) -> @Sendable () -> Double where C.Duration == Duration {
            let instant = clock.now.advanced(by: duration)
            return { clock.now.duration(to: instant) / .seconds(1) }
        }

        /// The first of the two to come.
        func within(_ duration: Duration, on clock: any Clock<Duration> = SuspendingClock()) -> Deadline {
            let own = Deadline(duration, on: clock), all = remaining
            return Deadline(remaining: { min(own.remaining(), all()) })
        }
    }

    struct Options {
        /// Over the same ones written anywhere else. They go in the environment: with `-c`, a name with `=` would end there.
        var settings: [(name: String, value: String)] = []
        /// In the place of the index of the worktree.
        var index: String?
        /// The file that Git reads. Without one, and without `input`, it has nothing to read.
        var inputFile: String?
        var stop: Stop?
        /// Git gets a moment to take its locks away before it is killed.
        var isWriting = false
        /// Literal names or batch requests, never put into the command line.
        var input: Data?
        /// For a command that is only right when Git has nothing to complain about.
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
        var input: Pipe?
        if options.input != nil { input = try Self.pipeToGit(isBlocking: false) }
        let child = try Child(self, arguments, in: folder, options, input: input)
        defer {
            try? child.output.fileHandleForReading.close()
            try? child.errors.fileHandleForReading.close()
            try? input?.fileHandleForWriting.close()
        }
        var hearing = Hearing(child, options.consumeOutput)
        if let input, let words = options.input { hearing.say(words, to: input.fileHandleForWriting) }
        do throws(Failure) {
            try hearing.listen(until: deadline, limit: limit, options.stop) { _ in false }
            // One that has nothing else to say may still take long to end.
            while !child.hasEnded(within: Self.pause(deadline, options.stop)) {
                if options.stop?.isAsked == true { throw .stopped }
                guard deadline.remaining() > 0 else { throw .late }
            }
        } catch {
            child.end(gently: options.isWriting)
            throw error
        }
        guard child.process.terminationReason == .exit else {
            child.signal(SIGKILL)
            throw .killed
        }
        // No signal from here on: Git ended by itself, and the number may already be of another group.
        if options.rejectWarnings, hearing.hasComplaints { throw .killed }
        return hearing.answer(child.process.terminationStatus)
    }

    /// Git may be gone when something is written to it. The service does not listen to `SIGPIPE`, and here nobody gets one.
    private static func pipeToGit(isBlocking: Bool) throws(Failure) -> Pipe {
        let pipe = Pipe(), end = pipe.fileHandleForWriting.fileDescriptor
        // Whoever else has this end keeps Git waiting after the service is gone.
        guard fcntl(end, F_SETFD, FD_CLOEXEC) == 0, fcntl(end, F_SETNOSIGPIPE, 1) == 0,
              isBlocking || fcntl(end, F_SETFL, O_NONBLOCK) == 0 else { throw .notStarted }
        return pipe
    }

    /// A Git that was started. For one thread.
    fileprivate final class Child {
        let process = Process(), output = Pipe(), errors = Pipe()
        private let ended = DispatchSemaphore(value: 0), pid: pid_t, hasGroup: Bool
        private var hasEnded = false

        /// Without `input` it has nothing to read.
        init(
            _ git: GitCommand, _ arguments: [String], in folder: String, _ options: Options, input: Pipe? = nil
        ) throws(Failure) {
            process.executableURL = URL(filePath: git.executable)
            process.arguments = ["-C", folder] + GitCommand.fixedSettings.flatMap { ["-c", $0] } + arguments
            process.environment = git.environment(options)
            var file: FileHandle?
            if let path = options.inputFile {
                file = FileHandle(forReadingAtPath: path)
                guard file != nil else { throw .notStarted }
            }
            defer { try? file?.close() }
            process.standardInput = input ?? file ?? FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            process.terminationHandler = { [ended] _ in ended.signal() }
            do { try process.run() } catch { throw .notStarted }
            pid = process.processIdentifier
            hasGroup = getpgid(pid) == pid
        }

        /// In seconds.
        func hasEnded(within seconds: Double) -> Bool {
            hasEnded = hasEnded || ended.wait(timeout: .now() + seconds) == .success
            return hasEnded
        }

        /// With a group of its own, what it started hears it too, also after Git is gone. Without one, the number may already
        /// be of another process then.
        func signal(_ signal: Int32) {
            if hasGroup { kill(-pid, signal) } else if !hasEnded { kill(pid, signal) }
        }

        func end(gently: Bool) {
            _ = hasEnded(within: 0)
            if gently {
                // Not `SIGTERM`: the service ignores it, and what it starts does too.
                signal(SIGINT)
                let end = ContinuousClock.now + GitCommand.grace
                while hasGroup ? kill(-pid, 0) == 0 : !hasEnded, ContinuousClock.now < end {
                    usleep(20_000)
                    _ = hasEnded(within: 0)
                }
            }
            // One stuck in the disk only ends when the disk lets go, and nobody waits for it.
            signal(SIGKILL)
        }
    }

    // MARK: A change that waits

    enum Held {
        case ready(BranchChange)
        /// Git let go of everything, and nothing changed.
        case refused(Answer)
    }

    /// A change of one branch that Git has ready. Until it is made or given up, no Git commits to that branch, moves it or
    /// takes a worktree out of it. If the service ends first, Git finds that nobody is there anymore, and gives it up.
    ///
    /// For one thread.
    final class BranchChange {
        private let child: Child
        private let input: FileHandle
        private var hearing: Hearing
        private var isOver = false

        fileprivate init(_ child: Child, _ input: FileHandle) {
            self.child = child
            self.input = input
            hearing = Hearing(child)
        }

        deinit { giveUp() }

        /// Git answers each word that it understands. `nil` when it is ready to go on, and otherwise why it is not.
        fileprivate func ask(
            _ words: String, for answers: [String], until deadline: Deadline, _ stop: Stop?
        ) throws(Failure) -> Answer? {
            let before = hearing.said.count, wanted = Data(answers.map { $0 + ": ok\n" }.joined().utf8)
            say(words)
            try hearing.listen(until: deadline, limit: 64 << 10, stop) { $0.count >= before + wanted.count }
            if hearing.said.dropFirst(before).elementsEqual(wanted) { return nil }
            // It said no and ended, or it is not the Git that this expects.
            isOver = true
            try? input.close()
            guard child.hasEnded(within: GitCommand.pause(deadline, nil)) else {
                child.end(gently: true)
                throw .late
            }
            guard child.process.terminationReason == .exit else { throw .killed }
            return hearing.answer(child.process.terminationStatus)
        }

        /// `nil` when Git says that it made it, and otherwise why not. After an error, only the branch itself tells.
        func make(until deadline: Deadline) throws(Failure) -> Answer? {
            guard !isOver else { throw .killed }
            defer { giveUp() }
            return try ask("commit\n", for: ["commit"], until: deadline, nil)
        }

        /// Nothing changes, unless it was already made.
        func giveUp() {
            guard !isOver else { return }
            isOver = true
            try? input.close()
            // Killed, it would leave its locks behind.
            if !child.hasEnded(within: 10) { child.end(gently: true) }
        }

        private func say(_ words: String) {
            var left = Array(words.utf8)[...]
            while !left.isEmpty {
                let count = left.withUnsafeBytes { Darwin.write(input.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                left = left.dropFirst(count)
            }
        }
    }

    /// Takes the branch from one commit to the other, but only when told to. `before` goes before the command, and `note` to
    /// what Git keeps of where the branch was.
    func hold(
        _ branch: String, from old: String, to new: String, note: String, _ before: [String], in folder: String,
        until deadline: Deadline, _ options: Options
    ) throws(Failure) -> Held {
        try prepareRefs("update refs/heads/\(branch) \(new) \(old)\n", note: note, before, in: folder, until: deadline, options)
    }

    /// Read-only locks, from an isolated Git directory so that Git leaves the real HEAD alone.
    func holdChecking(
        _ heads: [BranchHead], record: String, in folder: String, until deadline: Deadline, _ options: Options
    ) throws(Failure) -> Held {
        let commands = heads.compactMap { head in
            head.branch.map { "option no-deref\nverify refs/heads/\($0) \(head.commit)\n" }
        }
        return try prepareRefs(commands.joined(), note: nil, ["--git-dir", record], in: folder, until: deadline, options)
    }

    private func prepareRefs(
        _ commands: String, note: String?, _ before: [String], in folder: String, until deadline: Deadline, _ options: Options
    ) throws(Failure) -> Held {
        if options.stop?.isAsked == true { throw .stopped }
        guard deadline.remaining() > 0 else { throw .late }
        let input = try Self.pipeToGit(isBlocking: true)
        let message = note.map { ["-m", $0] } ?? []
        let child = try Child(self, before + ["update-ref"] + message + ["--stdin"], in: folder, options, input: input)
        let change = BranchChange(child, input.fileHandleForWriting)
        do throws(Failure) {
            let refusal = try change.ask(
                "start\n\(commands)prepare\n", for: ["start", "prepare"], until: deadline, options.stop
            )
            return refusal.map(Held.refused) ?? .ready(change)
        } catch {
            change.giveUp()
            throw error
        }
    }

    // MARK: The end of a process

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
        // A name that macOS, or a disk of Windows, takes for `.git` is no file of a branch.
        "core.protectHFS=true", "core.protectNTFS=true",
        // With the file of the grafts named in the environment, Git talks about it before its own errors.
        "advice.graftFileDeprecated=false",
        // Everything happens in the one process that can be ended, and in no other repository.
        "checkout.workers=1", "submodule.recurse=false",
        // Nothing beside the index it was told to write.
        "core.splitIndex=false",
        // Never run pagers, editors, external diff tools, submodule diffs, or GPG signers from repository settings.
        "core.pager=cat", "core.editor=false", "diff.external=", "diff.submodule=short",
        // Even an empty context line needs its leading space for the patch reader.
        "diff.suppressBlankEmpty=false",
        "commit.gpgSign=false", "gpg.program=false", "gpg.ssh.program=false", "gpg.x509.program=false",
    ]

    private func environment(_ options: Options) -> [String: String] {
        var environment = [
            "HOME": home,
            "LC_ALL": "C",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_NO_LAZY_FETCH": "1",
            // An older Git does not know the line above. With no protocol allowed, it has nowhere to fetch from.
            "GIT_ALLOW_PROTOCOL": "none",
            // The history as the commits themselves tell it, and not as the repository says that it should be seen.
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_GRAFT_FILE": "/dev/null",
            "GIT_PAGER": "cat",
            "GIT_EDITOR": "false",
            "GIT_EXTERNAL_DIFF": "",
            "GIT_SSH_COMMAND": "false",
            "GIT_ASKPASS": "false",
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

    /// What one says, and what it complains about. Of the complaints, only the start is kept.
    fileprivate struct Hearing {
        private(set) var said = Data()
        /// Of the output, also of what `consume` got and is not in `said`.
        private var count = 0
        private var complaints = Data()
        private var sources: [pollfd]
        private let consume: ((Data) -> Void)?
        /// What Git still has to read, and where it goes. Written a little at a time: Git may only read while it is heard.
        private var words = Data()[...]
        private var writer: FileHandle?

        var hasComplaints: Bool { !complaints.isEmpty }

        init(_ child: Child, _ consume: ((Data) -> Void)? = nil) {
            self.consume = consume
            sources = [child.output, child.errors].map {
                pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            }
        }

        /// While it listens. `writer` does not block, and is closed after the last of `words`.
        mutating func say(_ words: Data, to writer: FileHandle) {
            guard !words.isEmpty else { return _ = try? writer.close() }
            self.words = words[...]
            self.writer = writer
            sources.append(pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0))
        }

        private mutating func write(to source: Int) throws(Failure) {
            let count = words.prefix(4096).withUnsafeBytes { Darwin.write(sources[source].fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            guard count > 0 else { throw .killed }
            words = words.dropFirst(count)
            guard words.isEmpty else { return }
            try? writer?.close()
            sources[source].fd = -1
        }

        /// Up to the end of both, or until what was said `isEnough`.
        mutating func listen(
            until deadline: Deadline, limit: Int, _ stop: Stop?, _ isEnough: (Data) -> Bool
        ) throws(Failure) {
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while sources.contains(where: { $0.fd >= 0 }), !isEnough(said) {
                if stop?.isAsked == true { throw .stopped }
                guard deadline.remaining() > 0 else { throw .late }
                let found = poll(&sources, nfds_t(sources.count), Int32(GitCommand.pause(deadline, stop) * 1000) + 1)
                guard found >= 0 || errno == EINTR else { throw .killed }
                guard found > 0 else { continue }
                for i in sources.indices where sources[i].fd >= 0 && sources[i].revents != 0 {
                    if i == 2 {
                        try write(to: i)
                        continue
                    }
                    let count = Darwin.read(sources[i].fd, &chunk, chunk.count)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw .killed }
                    if count == 0 {
                        // `poll` leaves out one that is negative.
                        sources[i].fd = -1
                    } else if i == 0 {
                        self.count += count
                        guard self.count <= limit else { throw .tooMuch }
                        if let consume { consume(Data(chunk.prefix(count))) } else { said += chunk.prefix(count) }
                    } else if complaints.count < GitCommand.complaintLimit {
                        complaints += chunk.prefix(count)
                    }
                }
            }
        }

        func answer(_ code: Int32) -> Answer {
            guard code != 0 else { return Answer(code: code, data: said) }
            return Answer(
                code: code, data: said, complaint: GitCommand.complaint(complaints), obstacle: GitCommand.obstacle(complaints)
            )
        }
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

    /// Only by the whole first line. No name of a file is in it, and in any other error one could pass for these words.
    static func obstacle(_ words: Data) -> Obstacle? {
        switch String(decoding: words.prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self) {
        case "error: Your local changes to the following files would be overwritten by merge:",
             "error: Your local changes to the following files would be overwritten by checkout:": .changes
        case "error: The following untracked working tree files would be overwritten by merge:",
             "error: The following untracked working tree files would be removed by merge:",
             "error: The following untracked working tree files would be overwritten by checkout:",
             "error: The following untracked working tree files would be removed by checkout:",
             "error: Updating the following directories would lose untracked files in them:": .untracked
        default: nil
        }
    }
}
