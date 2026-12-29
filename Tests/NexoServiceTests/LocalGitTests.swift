import Foundation
@testable import NexoService
import Synchronization
import Testing

/// A folder with repositories made by the test, with a made up author.
final class TestRepositories {
    /// Keeps Git away from the configuration of this Mac: a test must not depend on it, and a sandbox may refuse to read it.
    static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    let folder: String

    init() throws { folder = try temporaryFolder() }
    deinit { try? FileManager.default.removeItem(atPath: folder) }

    func create(_ name: String) throws -> String {
        let path = "\(folder)/\(name)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// With one commit, on `main`.
    func repository(_ name: String) throws -> String {
        let path = try create(name)
        try git(path, "init", "--quiet", "--initial-branch=main")
        try git(path, "commit", "--quiet", "--allow-empty", "--message=first")
        return path
    }

    /// A folder that says it is a repository and has only this HEAD.
    func repository(_ name: String, head: String) throws -> String {
        let path = try create(name)
        _ = try create(name + "/.git")
        try Data(head.utf8).write(to: URL(filePath: path + "/.git/HEAD"))
        return path
    }

    /// Inside a hook or a rebase, Git leaves variables such as `GIT_DIR`, which count more than `-C` and would send the
    /// commands of a test to the repository of the user. None of them goes through.
    @discardableResult
    func git(
        _ path: String, _ arguments: String..., inheriting inherited: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", path, "-c", "user.name=Test", "-c", "user.email=test"] + arguments
        process.environment = inherited.filter { !$0.key.hasPrefix("GIT_") }.merging(Self.isolation) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@Suite(.timeLimit(.minutes(2))) struct LocalGitTests {
    private let git = LocalGit(timeout: .seconds(30))

    /// For Swift, a mark after a bar makes one character with it. For the disk it is the start of a name.
    @Test func `a name that starts with a mark changes nothing in where the branch comes from`() async throws {
        let repositories = try TestRepositories(), worktree = repositories.folder + "/\u{301}fix"
        let nexo = try repositories.repository("\u{301}nexo"), inside = try repositories.create("\u{301}nexo/\u{301}src/\u{301}deep")
        try repositories.git(nexo, "worktree", "add", "--quiet", "-b", "fix/timeout", worktree)
        for (folder, branch) in [(nexo, "main"), (inside, "main"), (worktree, "fix/timeout")] {
            #expect(await git.head(of: folder) == branch)
        }
    }

    @Test func `the branch of a repository, of a folder in it, of a worktree and of a loose commit`() async throws {
        let repositories = try TestRepositories()
        let nexo = try repositories.repository("nexo")
        #expect(await git.head(of: nexo) == "main")
        let inside = try repositories.create("nexo/src/deep folder")
        #expect(await git.head(of: inside) == "main")
        try repositories.git(nexo, "switch", "--quiet", "--create", "feature/login")
        #expect(await git.head(of: inside) == "feature/login")

        let worktree = repositories.folder + "/nexo-fix"
        try repositories.git(nexo, "worktree", "add", "--quiet", "-b", "fix/timeout", worktree)
        #expect(await git.head(of: worktree) == "fix/timeout")
        #expect(await git.head(of: nexo) == "feature/login")
        // Git can also write this path from the worktree.
        try Data("gitdir: ../nexo/.git/worktrees/nexo-fix\n".utf8).write(to: URL(filePath: worktree + "/.git"))
        #expect(await git.head(of: worktree) == "fix/timeout")

        let loose = try repositories.repository("loose")
        try repositories.git(loose, "switch", "--quiet", "--detach")
        let commit = try repositories.git(loose, "rev-parse", "HEAD")
        #expect(await git.head(of: loose) == String(commit.prefix(7)))

        // Before the first commit there is already a branch.
        let empty = try repositories.create("empty")
        try repositories.git(empty, "init", "--quiet", "--initial-branch=start")
        #expect(await git.head(of: empty) == "start")
    }

    @Test func `the commands of a test stay in its repository, whatever Git left in the environment`() throws {
        let repositories = try TestRepositories()
        let outside = try repositories.repository("outside"), inside = try repositories.repository("inside")
        try Data("staged".utf8).write(to: URL(filePath: outside + "/file"))
        try repositories.git(outside, "add", "file")
        func state() throws -> [String] {
            [try repositories.git(outside, "log", "--format=%H %D"), try repositories.git(outside, "status", "--porcelain")]
        }
        let before = try state()
        #expect(before[1] == "A  file")

        let left = ["GIT_DIR": outside + "/.git", "GIT_WORK_TREE": outside, "GIT_INDEX_FILE": outside + "/.git/index"]
        let inherited = ProcessInfo.processInfo.environment.merging(left) { $1 }
        try repositories.git(inside, "commit", "--quiet", "--allow-empty", "--message=second", inheriting: inherited)
        try repositories.git(inside, "switch", "--quiet", "--create", "other", inheriting: inherited)
        #expect(try state() == before)
        #expect(try String(contentsOfFile: outside + "/file", encoding: .utf8) == "staged")
        #expect(try repositories.git(inside, "log", "--format=%s") == "second\nfirst")
        #expect(LocalGit.readHead(of: inside) == "other")
    }

    @Test func `outside Git there is no branch`() async throws {
        let repositories = try TestRepositories()
        #expect(await git.head(of: try repositories.create("docs")) == nil)
        #expect(await git.head(of: "/") == nil)
        #expect(await git.head(of: "/does/not/exist") == nil)
        #expect(await git.look(at: try repositories.create("docs")) == .branch(nil))
    }

    @Test(arguments: [
        "", "\n", "garbage", "ref: refs/heads/", "ref: refs/heads/.invalid\n", "ref: refs/remotes/origin/main\n", "ref: /etc/passwd",
        String(repeating: "a", count: 39), String(repeating: "g", count: 40), "ref: refs/heads/" + String(repeating: "a", count: 5 << 10),
    ])
    func `a HEAD that says nothing usable shows no branch`(head: String) async throws {
        let repositories = try TestRepositories()
        // It is in Git all the same, and that is not to be taken for a folder outside it.
        #expect(await git.look(at: try repositories.repository("a", head: head)) == .unreadable)
    }

    @Test func `a hostile name loses the controls and is cut`() async throws {
        let repositories = try TestRepositories()
        let hidden = try repositories.repository("a", head: "ref: refs/heads/ma\u{202E}i\u{07}n\nfake\u{1B}[31m\n")
        #expect(await git.head(of: hidden) == "mainfake[31m")
        let long = try repositories.repository("b", head: "ref: refs/heads/" + String(repeating: "a", count: 300) + "\n")
        #expect(await git.head(of: long) == String(repeating: "a", count: 255))
        // It is only text, whatever it looks like.
        let odd = try repositories.repository("c", head: "ref: refs/heads/-x;'$(id)\" ção\n")
        #expect(await git.head(of: odd) == "-x;'$(id)\" ção")
    }

    @Test func `what is not an ordinary file, or cannot be read, is left alone`() async throws {
        let repositories = try TestRepositories()
        let pipe = try repositories.create("pipe")
        _ = try repositories.create("pipe/.git")
        try #require(mkfifo(pipe + "/.git/HEAD", 0o600) == 0)
        let gitPipe = try repositories.create("git-pipe")
        try #require(mkfifo(gitPipe + "/.git", 0o600) == 0)
        let locked = try repositories.repository("locked", head: "ref: refs/heads/main\n")
        try #require(chmod(locked + "/.git/HEAD", 0) == 0)
        let folder = try repositories.create("folder")
        _ = try repositories.create("folder/.git/HEAD")
        let nowhere = try repositories.create("nowhere")
        try Data("gitdir: /does/not/exist\n".utf8).write(to: URL(filePath: nowhere + "/.git"))
        let device = try repositories.create("device")
        try Data("gitdir: /dev\n".utf8).write(to: URL(filePath: device + "/.git"))
        for path in [pipe, gitPipe, locked, folder, nowhere, device] {
            let time = await SuspendingClock().measure { #expect(await git.look(at: path) == .unreadable) }
            #expect(time < .seconds(20))
        }
    }

    @Test func `a stuck reading gives up in time, and another request does not start a second one`() async {
        let gate = DispatchSemaphore(value: 0), started = Atomic(0)
        let git = LocalGit(timeout: .milliseconds(100)) { folder in
            if folder != "/stuck" { return "main" }
            started.add(1, ordering: .relaxed)
            gate.wait()
            return "late"
        }
        #expect(await git.head(of: "/stuck") == nil)
        // On a busy computer the time may run out before the reading even starts.
        #expect(await waitUntil(.seconds(30)) { started.load(ordering: .relaxed) == 1 })
        for _ in 0..<2 { #expect(await git.head(of: "/stuck") == nil) }
        #expect(started.load(ordering: .relaxed) == 1)
        let patient = LocalGit(timeout: .seconds(30)) { _ in "main" }
        #expect(await patient.head(of: "/other") == "main")
        gate.signal()
    }

    @Test func `whoever asks during a reading gets what the next one finds`() async throws {
        let gate = DispatchSemaphore(value: 0), started = Atomic(0)
        let git = LocalGit(timeout: .seconds(30)) { _ in
            guard started.add(1, ordering: .relaxed).newValue == 1 else { return "after" }
            gate.wait()
            return "before"
        }
        let first = Task { await git.head(of: "/a") }
        try #require(await waitUntil { started.load(ordering: .relaxed) == 1 })
        // The branch changes here, with the first reading past it. Both of these ask before it ends.
        let later = (0..<2).map { _ in Task.immediate { await git.head(of: "/a") } }
        gate.signal()
        #expect(await first.value == "before")
        for reading in later { #expect(await reading.value == "after") }
        #expect(started.load(ordering: .relaxed) == 2)
    }

    @Test func `waiting for a thread is not a slow disk`() async throws {
        let queue = DispatchQueue(label: "nexo.test.git", attributes: .concurrent)
        let git = LocalGit(timeout: .seconds(1), queue: queue) { _ in "main" }
        queue.suspend()
        let reading = Task.immediate { await git.look(at: "/a") }
        // Well past the time the disk has.
        try? await Task.sleep(for: .seconds(2))
        queue.resume()
        #expect(await reading.value == .branch("main"))
    }
}
