import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

/// Temporary folders and repositories, with a Git that does not know the settings of whoever runs the tests.
final class Disk: Sendable {
    /// Without links, as `FolderInspector` answers.
    let base: String
    let git: GitCommand

    init() throws {
        let folder = TestFolder.new("folders")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resolved = try #require(realpath(folder.path, nil))
        defer { free(resolved) }
        base = String(cString: resolved)
        git = try #require(GitCommand(home: base))
    }

    deinit {
        chmod(base + "/closed", 0o700)
        try? FileManager.default.removeItem(atPath: base)
    }

    func folder(_ name: String) throws -> String {
        let path = base + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func script(_ name: String, _ text: String) throws -> String {
        let path = base + "/" + name
        try "#!/bin/sh\n\(text)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try #require(chmod(path, 0o700) == 0)
        return path
    }

    @discardableResult
    func run(_ folder: String, _ arguments: String...) async throws -> String {
        let (code, output) = try await runToEnd(
            git.executable, ["-C", folder, "-c", "user.name=Test", "-c", "user.email=test"] + arguments,
            environment: ["HOME": base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        )
        try #require(code == 0, "git \(arguments.first ?? "")")
        return output.trimmingCharacters(in: .newlines)
    }

    /// With this many commits. Returns the folder and the first one.
    func repository(_ name: String, branch: String = "main", commits: Int = 2) async throws -> (folder: String, first: String?) {
        let path = try folder(name)
        try await run(path, "init", "-b", branch)
        for i in 0..<commits { try await run(path, "commit", "--allow-empty", "-m", "\(name) \(i)") }
        return (path, commits == 0 ? nil : try await run(path, "rev-list", "--max-parents=0", "HEAD"))
    }

    func inspect(_ folder: String, knownCommit: String? = nil) async -> FolderReport {
        await inspector(git).inspect(folder, .git(knownCommit: knownCommit))
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isSet = false
    var isSet: Bool { lock.withLock { _isSet } }
    func set() { lock.withLock { _isSet = true } }
}

/// Every name in a folder, hidden ones included.
private func names(in folder: String) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: folder).sorted() }

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(2))) struct FolderInspectorTests {
    @Test(arguments: ["app-pedidos", "-loja nova", "açaí \"2\"; x", "two\nlines", "$(touch hacked)"])
    func `a folder of any name is found, with and without Git, and nothing is created in it`(name: String) async throws {
        let disk = try Disk(), plain = try disk.folder("plain/" + name)
        #expect(await disk.inspect(plain) == .ready(path: plain, git: .none))
        #expect(try names(in: plain).isEmpty)
        let (folder, first) = try await disk.repository("git/" + name)
        let before = try names(in: folder)
        #expect(await disk.inspect(folder) == .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: first)))
        #expect(try names(in: folder) == before)
    }

    @Test func `a link and another spelling lead to the folder on the disk`() async throws {
        let disk = try Disk(), folder = try disk.folder("app-pedidos"), link = disk.base + "/shortcut"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
        for path in [folder, folder + "/", link, "/" + folder] {
            #expect(await disk.inspect(path) == .ready(path: folder, git: .none), "\(path)")
        }
        let shouted = disk.base + "/APP-PEDIDOS"
        // Only on a disk that does not tell them apart.
        if FileManager.default.fileExists(atPath: shouted) {
            #expect(await disk.inspect(shouted) == .ready(path: folder, git: .none))
        }
    }

    @Test func `the state of the repository`() async throws {
        let disk = try Disk()
        let (empty, _) = try await disk.repository("empty", commits: 0)
        #expect(await disk.inspect(empty) == .ready(path: empty, git: .repository(branch: "main", hasCommits: false, firstCommit: nil)))

        let (folder, first) = try await disk.repository("work", branch: "feature/filtros")
        let inside = try disk.folder("work/src/app")
        let state = GitState.repository(branch: "feature/filtros", hasCommits: true, firstCommit: first)
        #expect(await disk.inspect(inside) == .ready(path: inside, git: state))
        try await disk.run(folder, "worktree", "add", "-b", "fix", disk.base + "/tree")
        #expect(await disk.inspect(disk.base + "/tree") == .ready(
            path: disk.base + "/tree", git: .repository(branch: "fix", hasCommits: true, firstCommit: first)
        ))
        try await disk.run(folder, "checkout", "--detach")
        #expect(await disk.inspect(folder) == .ready(path: folder, git: .repository(branch: nil, hasCommits: true, firstCommit: first)))
    }

    /// On a disk that ignores case, a file called `head` is also `HEAD`.
    @Test(arguments: ["head", "HEAD"], [true, false])
    func `a file with the name of a revision does not hide the first commit`(name: String, isFolder: Bool) async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("a"), path = folder + "/" + name
        if isFolder { _ = try disk.folder("a/" + name) } else { try "".write(toFile: path, atomically: true, encoding: .utf8) }
        #expect(await disk.inspect(folder) == .ready(
            path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: first)
        ))
    }

    @Test func `a history that Git cannot read is not a repository without a first commit`() async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("a"), commit = try #require(first)
        try FileManager.default.removeItem(atPath: folder + "/.git/objects/\(commit.prefix(2))/\(commit.dropFirst(2))")
        #expect(await disk.inspect(folder) == .ready(path: folder, git: .unreadable))
    }

    /// `heads/main` is how Git tells it from the tag.
    @Test(arguments: ["main", "feature/filtros"])
    func `a tag with the name of the branch does not change it, and the footer says the same`(branch: String) async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("a", branch: branch)
        try await disk.run(folder, "tag", branch)
        #expect(await disk.inspect(folder) == .ready(
            path: folder, git: .repository(branch: branch, hasCommits: true, firstCommit: first)
        ))
        #expect(LocalGit.readHead(of: folder) == branch)
    }

    @Test func `the first commit already known is the one that counts while the repository has it`() async throws {
        let disk = try Disk()
        let (folder, first) = try await disk.repository("a"), (_, other) = try await disk.repository("b")
        let last = try await disk.run(folder, "rev-parse", "HEAD")
        func commit(_ known: String?) async -> String? {
            guard case .ready(_, .repository(_, true, let commit)) = await disk.inspect(folder, knownCommit: known) else { return nil }
            return commit
        }
        #expect(first != nil && last != first)
        #expect(await commit(last) == last)
        for known in [nil, other, String(repeating: "0", count: 40), "--help", "HEAD"] { #expect(await commit(known) == first) }
    }

    @Test func `a repository runs nothing while it is read, not even to fetch what it does not have`() async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("trap")
        let trace = disk.base + "/executed", program = try disk.script("program", "touch '\(trace)'")
        for (name, value) in [
            ("core.fsmonitor", program), ("core.pager", program), ("core.sshCommand", program),
            ("remote.origin.url", "ext::\(program)"), ("remote.origin.promisor", "true"),
            ("remote.origin.partialclonefilter", "blob:none"), ("extensions.partialClone", "origin"),
            ("protocol.ext.allow", "always"),
        ] { try await disk.run(folder, "config", name, value) }
        #expect(await disk.inspect(folder, knownCommit: String(repeating: "1", count: 40)) == .ready(
            path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: first)
        ))
        #expect(!FileManager.default.fileExists(atPath: trace))
        // The trap works: a Git without the care taken here falls into it.
        _ = try? await disk.run(folder, "status")
        #expect(FileManager.default.fileExists(atPath: trace))
    }

    @Test func `without a good Git the folder is still ready, and nothing says it has no Git`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("a"), plain = try disk.folder("plain")
        let unreadable = FolderReport.ready(path: folder, git: .unreadable)
        #expect(await inspector(nil).inspect(folder, .git(knownCommit: nil)) == unreadable)
        #expect(await inspector(nil).inspect(plain, .git(knownCommit: nil)) == .ready(path: plain, git: .unreadable))
        for text in ["exit 128", "kill -9 $$", "/usr/bin/yes | /usr/bin/head -c 70000"] {
            let git = GitCommand(executable: try disk.script("git", text), home: disk.base)
            #expect(await inspector(git).inspect(folder, .git(knownCommit: nil)) == unreadable, "\(text)")
        }
        try "garbage".write(toFile: folder + "/.git/HEAD", atomically: true, encoding: .utf8)
        #expect(await disk.inspect(folder) == unreadable)
    }

    @Test func `a Git that never answers is stopped`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("a")
        let (started, reports) = try await askStuckGit(disk) { [await $0.inspect(folder, .git(knownCommit: nil))] }
        #expect(reports == [.ready(path: folder, git: .unreadable)])
        let pid = try #require(started.first)
        #expect(await waitUntil { kill(pid, 0) != 0 })
    }

    @Test func `a slow Git does not hold the folder, and whoever waits for it gets what it finds from then on`() async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("a"), commit = try #require(first)
        let branch = disk.base + "/branch", asked = disk.base + "/asked", release = disk.base + "/release"
        try "before".write(toFile: branch, atomically: true, encoding: .utf8)
        // The branch is the first thing Git is asked.
        let script = try disk.script("git", """
            \(skipGitSettings)
            case "$1" in
            symbolic-ref) echo "refs/heads/$(/bin/cat '\(branch)')" ;;
            rev-parse)
                echo >> '\(asked)'
                while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done
                echo \(commit) ;;
            esac
            """)
        let inspector = inspector(
            GitCommand(executable: script, home: disk.base), gitTimeout: .seconds(60), gitPatience: .milliseconds(100)
        )
        let opened = FolderReport.ready(path: folder, git: .notChecked)
        #expect(await inspector.inspect(folder, .git(knownCommit: commit)) == opened)
        try #require(await waitUntil { FileManager.default.fileExists(atPath: asked) })

        try "after".write(toFile: branch, atomically: true, encoding: .utf8)
        let answers = try await withThrowingTaskGroup(of: (waits: Bool, report: FolderReport).self) { group in
            for waits in [false, true, false] {
                group.addTask { (waits, await inspector.inspect(folder, .git(knownCommit: commit, waitsForGit: waits))) }
            }
            // The ones that do not wait never take the place of the one that does.
            var answers = [try await group.next(), try await group.next()]
            try "".write(toFile: release, atomically: true, encoding: .utf8)
            answers.append(try await group.next())
            return answers
        }
        #expect(answers.map { $0?.waits } == [false, false, true])
        #expect(answers.map { $0?.report } == [
            opened, opened, .ready(path: folder, git: .repository(branch: "after", hasCommits: true, firstCommit: commit)),
        ])
    }

    /// `ask` goes to a Git that never answers, and this returns the processes it took and what it said. On a busy machine
    /// the limit may pass before Git even starts, or before the folder opens, which proves nothing: then it is done again,
    /// with more time.
    private func askStuckGit(
        _ disk: Disk, _ ask: (FolderInspector) async -> [FolderReport]
    ) async throws -> (started: [pid_t], reports: [FolderReport]) {
        var started: [pid_t] = [], reports: [FolderReport] = []
        for limit in [2, 8, 32] where started.isEmpty || reports.contains(.notResponding) {
            let note = disk.base + "/started-\(limit)"
            let script = try disk.script("git-\(limit)", "echo $$ >> '\(note)'\nexec /bin/sleep 600")
            reports = await ask(inspector(GitCommand(executable: script, home: disk.base), gitTimeout: .seconds(limit)))
            let pids = (try? String(contentsOfFile: note, encoding: .utf8)) ?? ""
            started = pids.split(separator: "\n").compactMap { pid_t($0) }
        }
        return (started, reports)
    }

    // MARK: Folders with a problem

    @Test(arguments: [FolderCheck.presence, .git(knownCommit: nil)])
    func `what is wrong with a folder`(check: FolderCheck) async throws {
        let disk = try Disk(), inspector = inspector(disk.git)
        let file = try disk.script("file", "")
        let long = disk.base + String(repeating: "/abcdefghi", count: 110)
        for path in [disk.base + "/gone", file, file + "/inside", "relative", "", "/tmp/a\0b", long] {
            #expect(await inspector.inspect(path, check) == .missing, "\(path)")
        }
        for path in ["/Volumes/nexo-test-absent", "/Volumes/nexo-test-absent/biblioteca", "//Volumes/nexo-test-absent/a"] {
            #expect(await inspector.inspect(path, check) == .volumeMissing)
        }
        let inside = try disk.folder("closed/inside")
        try #require(chmod(disk.base + "/closed", 0) == 0)
        #expect(await inspector.inspect(inside, check) == .denied)
    }

    @Test func `a folder nobody may open is there, and only opening it tells`() async throws {
        let disk = try Disk(), folder = try disk.folder("closed"), inspector = inspector(disk.git)
        for mode: mode_t in [0, 0o400] {
            try #require(chmod(folder, mode) == 0)
            #expect(await inspector.inspect(folder, .presence) == .ready(path: folder, git: .notChecked))
            #expect(await inspector.inspect(folder, .git(knownCommit: nil)) == .denied)
            #expect(await inspector.look(into: folder) == .denied)
        }
    }

    @Test func `looking into a folder asks Git nothing`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("a"), note = disk.base + "/note"
        let git = GitCommand(executable: try disk.script("git", "echo asked > '\(note)'"), home: disk.base)
        #expect(await inspector(git).look(into: folder) == .ready(path: folder, git: .notChecked))
        #expect(await inspector(git).look(into: disk.base + "/gone") == .missing)
        #expect(!FileManager.default.fileExists(atPath: note))
    }

    @Test func `many requests for a stuck folder hold one process at a time, and all of them get an answer`() async throws {
        let disk = try Disk(), (folder, first) = try await disk.repository("a"), commit = try #require(first)
        let note = disk.base + "/note", release = disk.base + "/release"
        let script = try disk.script("git", """
            echo start >> '\(note)'
            while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done
            echo end >> '\(note)'
            \(skipGitSettings)
            case "$1" in
            symbolic-ref) echo refs/heads/main ;;
            *) echo \(commit) ;;
            esac
            """)
        let inspector = inspector(GitCommand(executable: script, home: disk.base), gitTimeout: .seconds(60))
        func notes() -> [Substring] { ((try? String(contentsOfFile: note, encoding: .utf8)) ?? "").split(separator: "\n") }
        let reports: [FolderReport] = try await withThrowingTaskGroup(of: FolderReport.self) { group in
            for _ in 0..<20 { group.addTask { await inspector.inspect(folder, .git(knownCommit: nil)) } }
            try #require(await waitUntil { !notes().isEmpty })
            // Time for any other to start too.
            #expect(await !waitUntil(.milliseconds(300)) { notes().count > 1 })
            try "".write(toFile: release, atomically: true, encoding: .utf8)
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let good = FolderReport.ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: commit))
        #expect(reports == Array(repeating: good, count: 20))
        // However the requests arrive, one only starts after the one before. `FreshReadingsTests` counts the readings.
        let all = notes().map(String.init)
        #expect(all == (0..<all.count / 2).flatMap { _ in ["start", "end"] })
    }

    // MARK: In the service

    @Test func `a stuck folder does not hold the terminals, nor lets a shell wait for it`() async throws {
        let factory = Factory(), released = Flag()
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, power: FakePower(),
            opener: { _, _, _, queue throws(NexoError) in factory.create(queue) },
            inspectFolder: { folder, _ in
                guard folder == "/stuck" else { return .ready(path: folder, git: .none) }
                while !released.isSet { try? await Task.sleep(for: .milliseconds(10)) }
                return .notResponding
            }
        )
        let (client, inbox) = try window(core)
        let id = try await open(client).id
        let report = Task { try await client.request(.inspectFolder("/stuck", .git(knownCommit: nil)), as: FolderReport.self) }
        let refused = Task {
            try await client.request(
                .open(id: TerminalID(), project: UUID(), folder: "/stuck", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
            )
        }
        client.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { factory.created[0].typed == "echo ok" })
        factory.created[0].emit("ok")
        #expect(await waitUntil { await inbox.text[id]?.hasSuffix("ok") == true })
        released.set()
        #expect(try await report.value == .notResponding)
        await #expect(throws: NexoError.invalidFolder) { try await refused.value }
        #expect(factory.created.count == 1)
    }
}
