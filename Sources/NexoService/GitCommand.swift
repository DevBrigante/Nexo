import Foundation
import NexoProtocol

/// The `git` of this Mac. Only reads: it changes nothing in the repository, runs nothing the repository asks for, and
/// neither uses the network nor asks for a password.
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
        var text: String { String(decoding: data, as: UTF8.self) }
        /// With `--quiet`, 1 is a plain no. Anything above is an error.
        var isYesOrNo: Bool { code == 0 || code == 1 }
    }

    /// `nil` when it did not start, was too slow, said more than `limit` bytes or was killed. The only way `git` runs, so that
    /// what is turned off below is off for every command.
    func run(
        _ arguments: [String], in folder: String, until deadline: ContinuousClock.Instant, limit: Int
    ) -> Answer? {
        guard ContinuousClock.now < deadline else { return nil }
        let process = Process(), output = Pipe(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(filePath: executable)
        // The configuration of the repository may name a program for Git to run even in a reading, and a folder inside it
        // may pretend to be a repository.
        process.arguments = ["-C", folder, "-c", "core.fsmonitor=false", "-c", "safe.bareRepository=explicit"] + arguments
        process.environment = [
            "HOME": home,
            "LC_ALL": "C",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_NO_LAZY_FETCH": "1",
            // An older Git does not know the line above. With no protocol allowed, it has nowhere to fetch from.
            "GIT_ALLOW_PROTOCOL": "none",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return nil }
        let pid = process.processIdentifier
        // With a group of its own, what it started ends with it.
        let hasGroup = getpgid(pid) == pid

        let bytes = Self.read(output.fileHandleForReading.fileDescriptor, until: deadline, limit: limit)
        // One stuck in the disk only ends when the disk lets go. Nobody waits for it.
        guard let bytes, ended.wait(timeout: .now() + Self.seconds(until: deadline)) == .success else {
            kill(hasGroup ? -pid : pid, SIGKILL)
            return nil
        }
        guard process.terminationReason == .exit else { return nil }
        return Answer(code: process.terminationStatus, data: bytes)
    }

    /// Everything up to the end. `nil` when it does not come in time or does not fit.
    private static func read(_ descriptor: Int32, until deadline: ContinuousClock.Instant, limit: Int) -> Data? {
        var all = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let found = poll(&waiting, 1, Int32(seconds(until: deadline) * 1000))
            if found < 0, errno == EINTR { continue }
            guard found > 0 else { return nil }
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return all }
            all += chunk.prefix(count)
            guard all.count <= limit else { return nil }
        }
    }

    private static func seconds(until deadline: ContinuousClock.Instant) -> Double {
        max(0, (deadline - .now) / .seconds(1))
    }
}
