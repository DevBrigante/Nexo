import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

private let commit = String(repeating: "0a", count: 20)

private extension Disk {
    /// A Git that says these bytes, whatever it is asked.
    func saying(_ output: Data) throws -> GitCommand {
        let file = base + "/output"
        try output.write(to: URL(filePath: file))
        return GitCommand(executable: try script("git", "exec /bin/cat '\(file)'"), home: base)
    }

    func read(_ folder: String, _ git: GitCommand? = nil) async -> WorktreeReport {
        await WorktreeReader(git: git ?? self.git, timeout: .seconds(30)).read(folder)
    }

    /// Enough for Git to be asked.
    func marked(_ name: String) throws -> String {
        _ = try folder(name + "/.git")
        return base + "/" + name
    }
}

private func record(_ path: String, _ rest: String = "branch refs/heads/main") -> Data {
    Data("worktree \(path)\0HEAD \(commit)\0\(rest)\0\0".utf8)
}

private func listed(_ report: WorktreeReport, _ extent: WorktreeReport.Extent = .complete) throws -> [Worktree] {
    guard case .repository(let worktrees, extent) = report else {
        Issue.record("not a list, or not this much of it")
        throw NexoError.invalidResponse
    }
    return worktrees
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(2))) struct GitWorktreesTests {
    // MARK: What Git has

    @Test func `the worktrees of a repository, with their branches, and which one is gone`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app-pedidos"), head = try await disk.run(folder, "rev-parse", "HEAD")
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", disk.base + "/two\nlines")
        try await disk.run(folder, "worktree", "add", "--detach", disk.base + "/revisão")
        try await disk.run(folder, "worktree", "add", "-b", "gone", disk.base + "/gone")
        try FileManager.default.removeItem(atPath: disk.base + "/gone")

        let worktrees = try listed(await disk.read(folder))
        #expect(worktrees.first == Worktree(
            path: folder, branch: "main", commit: head, isMain: true, isCurrent: true, identity: Worktree.mainIdentity
        ))
        #expect(worktrees.count == 4)
        for (name, branch, folder) in [
            ("two\nlines", "feat/exportar", .ready), ("revisão", nil, .ready), ("gone", "gone", .missing),
        ] as [(String, String?, Worktree.Folder)] {
            let found = try #require(worktrees.first { $0.path == disk.base + "/" + name })
            let expected = Worktree(path: found.path, branch: branch, commit: head, folder: folder, identity: found.identity)
            #expect(found == expected && (found.identity == nil) == (folder == .missing), "\(expected.title)")
        }
        #expect(Set(worktrees.compactMap(\.identity)).count == 3)
        #expect(worktrees.map(\.title).contains(String(head.prefix(7))))
    }

    /// Git goes on with a worktree whose folder it cannot reach, and the reason is another in each case.
    @Test func `the folder of each worktree says why it cannot be used, and one that Git moved has the new path`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app")
        for name in ["here", "gone", "file", "closed", "before"] {
            try await disk.run(folder, "worktree", "add", "-b", "feat/" + name, disk.base + "/" + name)
        }
        for name in ["gone", "file"] { try FileManager.default.removeItem(atPath: disk.base + "/" + name) }
        try Data().write(to: URL(filePath: disk.base + "/file"))
        try await disk.run(folder, "worktree", "move", disk.base + "/before", disk.base + "/after")
        try #require(chmod(disk.base + "/closed", 0) == 0)
        let worktrees = try listed(await disk.read(folder)).dropFirst()
        #expect(Dictionary(uniqueKeysWithValues: worktrees.map { (URL(filePath: $0.path).lastPathComponent, $0.folder) }) == [
            "here": .ready, "gone": .missing, "file": .missing, "closed": .denied, "after": .ready,
        ])
        #expect(worktrees.first { $0.path == disk.base + "/after" }?.branch == "feat/before")
    }

    @Test func `a worktree on a disk that is not connected is not a folder that is gone`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        let output = record(project) + record("/Volumes/nexo-absent-\(UUID().uuidString)/exportar", "branch refs/heads/feat/exportar")
        let worktrees = try listed(await disk.read(project, try disk.saying(output)))
        #expect(worktrees.map(\.folder) == [.ready, .volumeMissing] && worktrees.map(\.branch) == ["main", "feat/exportar"])
    }

    @Test func `without commits there is only the branch of now, and without a repository there is nothing`() async throws {
        let disk = try Disk(), (empty, _) = try await disk.repository("empty", commits: 0), plain = try disk.folder("plain")
        let worktrees = try listed(await disk.read(empty))
        #expect(worktrees.map(\.branch) == ["main"] && worktrees.map(\.isCurrent) == [true])
        #expect(await disk.read(plain) == .noRepository)
        #expect(await disk.read(disk.base + "/absent") == .unreadable)
        #expect(await disk.read("relative") == .unreadable)
    }

    @Test func `the worktree of a project is the innermost one around its folder, also through a link`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), inside = try disk.folder("app/api")
        try await disk.run(folder, "worktree", "add", "-b", "inner", folder + "/trees/inner")
        // Starts the same way, and is not above anything here.
        try await disk.run(folder, "worktree", "add", "-b", "similar", disk.base + "/ap")
        let link = disk.base + "/shortcut"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: inside)
        for (path, branch) in [(folder, "main"), (inside, "main"), (link, "main"), (folder + "/trees/inner", "inner")] {
            let current = try listed(await disk.read(path)).filter(\.isCurrent)
            #expect(current.map(\.branch) == [branch], "\(branch)")
        }
    }

    /// As in a submodule, where `.git` only says where the repository is.
    @Test func `a repository kept in another folder still has its worktree where the files are`() async throws {
        let disk = try Disk(), folder = try disk.folder("module"), inside = try disk.folder("module/src")
        try await disk.run(folder, "init", "-b", "main", "--separate-git-dir", disk.base + "/kept")
        try await disk.run(folder, "commit", "--allow-empty", "-m", "first")
        try await disk.run(folder, "worktree", "add", "-b", "other", disk.base + "/other")
        for (path, current) in [(folder, folder), (inside, folder), (disk.base + "/other", disk.base + "/other")] {
            let worktrees = try listed(await disk.read(path))
            #expect(worktrees.filter(\.isCurrent).map(\.path) == [current])
            #expect(worktrees.count == 2)
        }
        // From another worktree nobody can tell where it is, and the repository is not a folder to work in.
        let hidden = try #require(try listed(await disk.read(disk.base + "/other")).first)
        #expect(hidden.isMain && hidden.path == disk.base + "/kept" && hidden.folder == .missing)
        // A submodule has it written.
        try await disk.run(folder, "config", "core.worktree", "../module")
        for path in [folder, inside, disk.base + "/other"] {
            let main = try #require(try listed(await disk.read(path)).first)
            #expect(main.isMain && main.path == folder && main.folder == .ready && main.identity == Worktree.mainIdentity)
        }
    }

    @Test func `the entry of a bare repository is not a worktree`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app")
        try await disk.run(disk.base, "clone", "--bare", folder, disk.base + "/app.git")
        try await disk.run(disk.base + "/app.git", "worktree", "add", disk.base + "/one", "main")
        try await disk.run(disk.base + "/app.git", "worktree", "add", "-b", "two", disk.base + "/two")
        let worktrees = try listed(await disk.read(disk.base + "/one"))
        #expect(Set(worktrees.compactMap(\.branch)) == ["main", "two"] && worktrees.count == 2)
        #expect(worktrees.filter(\.isCurrent).map(\.branch) == ["main"])
        #expect(!worktrees.contains { $0.isMain })
    }

    // MARK: Which worktree a folder is

    @Test func `a worktree is the same after Git moves it, and another one in its place is not`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app")
        let before = disk.base + "/exportar", after = disk.base + "/novo"
        func identity(_ path: String) async throws -> String? {
            try listed(await disk.read(folder)).first { $0.path == path }?.identity
        }
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", before)
        let first = try #require(try await identity(before))
        try await disk.run(folder, "worktree", "move", before, after)
        #expect(try await identity(after) == first)
        // A new one gets the record with the same name only after this one is gone.
        try await disk.run(folder, "worktree", "remove", after)
        try await disk.run(folder, "worktree", "add", before, "feat/exportar")
        let second = try #require(try await identity(before))
        #expect(second != first)

        func isStill(_ path: String, _ identity: String?) -> Bool {
            GitCommand.isWorktree(path, WorktreeClaim(project: folder, identity: identity))
        }
        #expect(isStill(before, second) && isStill(before, nil))
        #expect(!isStill(before, first) && !isStill(after, first) && !isStill(after, nil))
        #expect(isStill(folder, nil) && !isStill(folder, second))
        #expect(isStill(folder, Worktree.mainIdentity) && !isStill(before, Worktree.mainIdentity))
        // From a project that is itself a worktree, and by a link to it.
        let link = disk.base + "/shortcut"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: before)
        #expect(GitCommand.isWorktree(before, WorktreeClaim(project: link, identity: second)))
        #expect(!GitCommand.isWorktree(before, WorktreeClaim(project: disk.base, identity: second)))
    }

    enum Intruder: CaseIterable { case nothing, repository, link, linkToSibling, copyOfSibling, copyOfMain }

    @Test(arguments: Intruder.allCases)
    func `a folder that gave its place to something else is not its worktree any more`(intruder: Intruder) async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), files = FileManager.default
        let (other, _) = try await disk.repository("other"), place = disk.base + "/exportar", sibling = disk.base + "/busca"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/busca", sibling)
        let identity = try #require(try listed(await disk.read(folder)).first { $0.path == place }?.identity)
        try files.removeItem(atPath: place)
        switch intruder {
        case .nothing: _ = try disk.folder("exportar")
        case .repository: try files.moveItem(atPath: other, toPath: place)
        case .link: try files.createSymbolicLink(atPath: place, withDestinationPath: other)
        case .linkToSibling: try files.createSymbolicLink(atPath: place, withDestinationPath: sibling)
        case .copyOfSibling: try files.copyItem(atPath: sibling, toPath: place)
        // It is in the repository, and is not the worktree the list has here.
        case .copyOfMain:
            _ = try disk.folder("exportar")
            try "gitdir: \(folder)/.git\n".write(toFile: place + "/.git", atomically: true, encoding: .utf8)
        }
        let worktrees = try listed(await disk.read(folder))
        #expect(worktrees.first { $0.path == place }?.folder == .missing)
        #expect(worktrees.first { $0.path == sibling }?.folder == .ready)
        let reader = WorktreeReader(git: nil, timeout: .seconds(30))
        #expect(await !reader.isStill(place, WorktreeClaim(project: folder, identity: identity)))
        if intruder != .copyOfMain { #expect(await !reader.isStill(place, WorktreeClaim(project: folder, identity: nil))) }
        #expect(await reader.isStill(sibling, WorktreeClaim(project: folder, identity: nil)))
    }

    /// The folder and its record still name each other.
    @Test(arguments: ["other", "absent", nil] as [String?])
    func `a record that says it is of another repository is not of this one`(target: String?) async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar"
        _ = try await disk.repository("other")
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        let identity = try #require(try listed(await disk.read(folder)).last?.identity)
        let claim = WorktreeClaim(project: folder, identity: identity), pointer = folder + "/.git/worktrees/exportar/commondir"
        try #require(GitCommand.isWorktree(place, claim))
        if let target {
            try "\(disk.base)/\(target)/.git\n".write(toFile: pointer, atomically: true, encoding: .utf8)
        } else {
            try FileManager.default.removeItem(atPath: pointer)
        }
        #expect(!GitCommand.isWorktree(place, claim))
        let output = record(folder) + record(place, "branch refs/heads/feat/exportar")
        let worktrees = try listed(await disk.read(folder, try disk.saying(output)))
        #expect(worktrees.map(\.folder) == [.ready, .missing] && worktrees.last?.identity == nil)
    }

    /// The folder was moved by hand, and a link was left where it was.
    @Test func `a worktree behind a link to its own folder is still the same`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        try FileManager.default.moveItem(atPath: place, toPath: disk.base + "/novo")
        try FileManager.default.createSymbolicLink(atPath: place, withDestinationPath: disk.base + "/novo")
        #expect(try listed(await disk.read(folder)).map(\.folder) == [.ready, .ready])
        #expect(GitCommand.isWorktree(place, WorktreeClaim(project: folder, identity: nil)))
    }

    @Test func `a worktree with a path written from the record is as good as any other`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        func write(_ text: String, _ path: String) throws {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        try write("gitdir: ../app/.git/worktrees/exportar\n", place + "/.git")
        try write("../../../../exportar/.git\n", folder + "/.git/worktrees/exportar/gitdir")
        #expect(GitCommand.isWorktree(place, WorktreeClaim(project: folder, identity: nil)))
        #expect(!GitCommand.isWorktree(folder + "/src", WorktreeClaim(project: folder, identity: nil)))
        // One that leads nowhere is equal to nothing.
        try write("../../../../absent/.git\n", folder + "/.git/worktrees/exportar/gitdir")
        #expect(!GitCommand.isWorktree(place, WorktreeClaim(project: folder, identity: nil)))
    }

    /// Whatever a link leads to is of somebody else, and its permission says nothing of the disk. Only the `.git` of the folder
    /// may be one.
    @Test func `a link in what Git keeps of a worktree makes it of nobody, and what it leads to is not asked for`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar", files = FileManager.default
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        let record = folder + "/.git/worktrees/exportar", outside = disk.base + "/outside"
        for name in ["commondir", "gitdir"] {
            try files.moveItem(atPath: record + "/" + name, toPath: outside)
            try files.createSymbolicLink(atPath: record + "/" + name, withDestinationPath: outside)
            for mode in [0o600, 0] as [mode_t] {
                try #require(chmod(outside, mode) == 0)
                #expect(WorktreeRecords(top: folder)?.owner(of: place) == .other)
            }
            try files.removeItem(atPath: record + "/" + name)
            try #require(chmod(outside, 0o600) == 0)
            try files.moveItem(atPath: outside, toPath: record + "/" + name)
        }
        try files.moveItem(atPath: place + "/.git", toPath: outside)
        try files.createSymbolicLink(atPath: place + "/.git", withDestinationPath: outside)
        guard case .linked? = WorktreeRecords(top: folder)?.owner(of: place) else { throw NexoError.invalidResponse }
        try #require(chmod(outside, 0) == 0)
        #expect(WorktreeRecords(top: folder)?.owner(of: place) == .unreadable(EACCES))
    }

    @Test(arguments: ["worktrees", "worktrees/exportar"])
    func `a record behind a link says nothing of a folder`(name: String) async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar", files = FileManager.default
        try await disk.run(folder, "worktree", "add", "--lock", "--reason", "mine", "-b", "feat/exportar", place)
        let records = try #require(WorktreeRecords(top: folder)), git = folder + "/.git/", record = git + "worktrees/exportar"
        #expect(records.isLocked(place, for: ["mine"]) && WorktreeRecords.leads(record, to: place))
        try files.moveItem(atPath: git + name, toPath: disk.base + "/outside")
        try files.createSymbolicLink(atPath: git + name, withDestinationPath: disk.base + "/outside")
        try #require(isPresent(record + "/locked"))
        #expect(!records.isLocked(place, for: ["mine"]) && !WorktreeRecords.leads(record, to: place))
    }

    @Test func `a disk that refuses to answer does not say that there is no Git`() async throws {
        let disk = try Disk(), inside = try disk.folder("closed/inside"), plain = try disk.folder("plain")
        #expect(GitCommand.repository(around: inside) == .none && GitCommand.repository(around: plain + "/absent") == .none)
        try #require(chmod(disk.base + "/closed", 0) == 0)
        #expect(GitCommand.repository(around: inside) == .unreadable)
        #expect(disk.git.state(of: inside, knownCommit: nil, timeout: .seconds(30)) == .unreadable)
    }

    // MARK: What Git may say

    @Test func `of too many worktrees, the main one and the one of the project always come`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        var output = Data()
        for i in 0..<250 { output += record(i == 240 ? project : "/nexo-absent/\(i)", "branch refs/heads/b\(i)") }
        let worktrees = try listed(await disk.read(project, try disk.saying(output)), .truncated)
        #expect(worktrees.count == 200)
        #expect(worktrees.first?.branch == "b0" && worktrees.first?.isMain == true)
        #expect(worktrees.filter(\.isCurrent).map(\.branch) == ["b240"])
        #expect(Set(worktrees.map(\.path)).count == 200)
    }

    @Test func `a path that cannot be used takes only itself away`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        let long = "/" + String(repeating: "a", count: 1024)
        var output = record(project) + record("relative/path") + record(long)
        output += Data("worktree /".utf8)
        output += Data([0xFF, 0xFE])
        output += Data("\0HEAD \(commit)\0detached\0\0".utf8)
        output += record(String(long.dropLast()), "detached")
        output += Data("worktree /no-commit\0\0".utf8)
        let worktrees = try listed(await disk.read(project, try disk.saying(output)), .partial)
        #expect(worktrees.map(\.path) == [project, String(long.dropLast())])
        #expect(worktrees.map(\.isMain) == [true, false])
    }

    /// What is not in the list is not gone.
    @Test func `a list with something missing says so, and shows the rest`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        let other = record("/nexo-absent/a", "branch refs/heads/a"), bare = Data("worktree /b\0bare\0\0".utf8)
        for (output, count) in [
            (Data(), 0), (record("/nexo-absent/b") + other, 2), (record(project) + other.dropLast(), 2),
            (record(project) + record("relative"), 1), (record(project) + bare, 1),
        ] as [(Data, Int)] {
            #expect(try listed(await disk.read(project, try disk.saying(output)), .partial).count == count)
        }
        // Only in the place of the main one.
        #expect(try listed(await disk.read(project, try disk.saying(bare + record(project)))).map(\.isCurrent) == [true])
    }

    @Test func `the name of a branch arrives without controls and with a limit`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        let name = "a\u{1B}[31m\u{202E}" + String(repeating: "b", count: 300)
        let output = record(project, "branch refs/heads/\(name)\0locked worktree /other\nHEAD x")
        let worktrees = try listed(await disk.read(project, try disk.saying(output)))
        #expect(worktrees.map(\.branch) == ["a[31m" + String(repeating: "b", count: 250)])
    }

    // MARK: A Git with a problem

    @Test func `without a good Git nothing is said of the folder`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        #expect(await WorktreeReader(git: nil).read(project) == .unreadable)
        #expect(await disk.read(project, GitCommand(executable: disk.base + "/absent", home: disk.base)) == .unreadable)
        for text in ["exit 128", "kill -9 $$"] {
            let git = GitCommand(executable: try disk.script("git", text), home: disk.base)
            #expect(await disk.read(project, git) == .unreadable, "\(text)")
        }
    }

    @Test(arguments: [0, 1])
    func `one that says more than a mebibyte is not heard`(extra: Int) async throws {
        let disk = try Disk(), project = try disk.marked("project")
        let start = Data("worktree \(project)\0HEAD \(commit)\0locked ".utf8), end = Data([0, 0])
        let output = start + Data(repeating: 0x61, count: (1 << 20) - start.count - end.count + extra) + end
        try #require(output.count == (1 << 20) + extra)
        let report = await disk.read(project, try disk.saying(output))
        let expected = WorktreeReport.repository(
            [Worktree(
                path: project, branch: nil, commit: commit, isMain: true, isCurrent: true, identity: Worktree.mainIdentity
            )], .complete
        )
        #expect(report == (extra == 0 ? expected : .unreadable))
    }

    @Test func `past the time for everything, Git does not even start`() async throws {
        #expect(WorktreeReader.limit == .seconds(5))
        let disk = try Disk(), project = try disk.marked("project"), note = disk.base + "/started"
        let git = GitCommand(executable: try disk.script("git", "/usr/bin/touch '\(note)'\nexit 1"), home: disk.base)
        #expect(git.worktrees(of: project, until: ContinuousClock.now) == .unreadable)
        #expect(!FileManager.default.fileExists(atPath: note))
        #expect(git.worktrees(of: project, until: ContinuousClock.now + .seconds(60)) == .unreadable)
        #expect(FileManager.default.fileExists(atPath: note))
    }

    /// On a busy machine the limit may pass before Git even starts, which proves nothing: then it is done again.
    @Test func `one that never answers ends, with what it started`() async throws {
        let disk = try Disk(), project = try disk.marked("project")
        var started: [pid_t] = []
        for limit in [2, 8, 32] where started.count < 2 {
            let note = disk.base + "/started-\(limit)"
            let git = GitCommand(executable: try disk.script(
                "git-\(limit)", "/bin/sleep 600 &\necho $! >> '\(note)'\necho $$ >> '\(note)'\nwait"
            ), home: disk.base)
            let reader = WorktreeReader(git: git, timeout: .seconds(limit)), start = ContinuousClock.now
            #expect(await reader.read(project) == .unreadable)
            #expect(ContinuousClock.now - start >= .seconds(limit - 1))
            let pids = (try? String(contentsOfFile: note, encoding: .utf8)) ?? ""
            started = pids.split(separator: "\n").compactMap { pid_t($0) }
        }
        try #require(started.count == 2)
        for pid in started { #expect(await waitUntil { kill(pid, 0) != 0 }) }
    }

    // MARK: A hostile repository

    @Test func `a repository runs nothing while it is read, and stays as it was`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("trap"), tree = disk.base + "/segredo-ficticio"
        let traces = try disk.folder("traces"), hooks = try disk.folder("hooks")
        _ = try disk.folder("trap/.git/hooks")
        func fired() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: traces).sorted() }
        func trap(_ name: String, at path: String? = nil, then rest: String = "") throws -> String {
            try disk.script(path ?? "program-\(name)", "touch '\(traces)/\(name)'\n\(rest)")
        }
        func write(_ text: String, _ path: String) throws {
            try text.write(toFile: folder + "/" + path, atomically: true, encoding: .utf8)
        }
        /// What a Git without any care does. Some of the programs are not good filters, and it complains.
        /// Before it calls the program of `diff.external`, Git writes a temporary file, and `/tmp` may be closed to the tests.
        func careless(_ arguments: String...) async {
            _ = try? await runToEnd(
                disk.git.executable, ["-C", folder, "-c", "user.name=Test", "-c", "user.email=test"] + arguments,
                environment: [
                    "HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin", "TMPDIR": disk.base,
                ]
            )
        }

        try write("*.txt filter=plain\n*.bin filter=long\n", ".gitattributes")
        try write("text\n", "a.txt")
        try write("data\n", "b.bin")
        try await disk.run(folder, "add", "-A")
        try await disk.run(folder, "commit", "-m", "files")
        try await disk.run(folder, "worktree", "add", "-b", "segredo-ficticio", tree)

        // Each trap works: a careless Git falls into it.
        _ = try trap("hook", at: "trap/.git/hooks/post-checkout")
        await careless("checkout", "--detach")
        await careless("checkout", "main")
        _ = try trap("hooks-path", at: "hooks/post-checkout")
        await careless("config", "core.hooksPath", hooks)
        await careless("checkout", "--detach")
        await careless("checkout", "main")
        await careless("config", "core.fsmonitor", try trap("fsmonitor"))
        await careless("status")
        await careless("config", "filter.plain.clean", try trap("clean", then: "cat"))
        await careless("config", "filter.plain.smudge", try trap("smudge", then: "cat"))
        await careless("config", "filter.long.process", try trap("process"))
        for name in ["a.txt", "b.bin"] {
            try FileManager.default.removeItem(atPath: folder + "/" + name)
            await careless("checkout", "--", name)
        }
        try write("changed\n", "a.txt")
        await careless("add", "a.txt")
        let included = try trap("include")
        try "[diff]\n\texternal = \(included)\n".write(toFile: disk.base + "/extra", atomically: true, encoding: .utf8)
        await careless("config", "include.path", disk.base + "/extra")
        try write("changed again\n", "a.txt")
        await careless("diff")
        let sprung = try fired()
        try #require(sprung == ["clean", "fsmonitor", "hook", "hooks-path", "include", "process", "smudge"])
        for name in sprung { try FileManager.default.removeItem(atPath: traces + "/" + name) }

        /// Everything in the repository and in its worktree, with what is in each file.
        func contents() throws -> [String: Data] {
            var all: [String: Data] = [:]
            for root in [folder, tree] {
                for name in try FileManager.default.subpathsOfDirectory(atPath: root) {
                    all[root + "/" + name] = FileManager.default.contents(atPath: root + "/" + name) ?? Data()
                }
            }
            return all
        }
        let before = try contents()
        for path in [folder, tree] {
            let worktrees = try listed(await disk.read(path))
            #expect(worktrees.compactMap(\.branch).sorted() == ["main", "segredo-ficticio"])
            #expect(worktrees.filter(\.isCurrent).map(\.path) == [path])
        }
        #expect(try fired().isEmpty)
        #expect(try contents() == before)
    }

    // MARK: In the service

    @Test func `the window gets the list, and the terminals go on while Git does not answer`() async throws {
        let factory = Factory(), wasAsked = Flag(), released = Flag()
        let report = WorktreeReport.repository([Worktree(path: "/a", branch: "main", commit: commit)], .complete)
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, power: FakePower(),
            opener: { _, _, _, queue throws(NexoError) in factory.create(queue) },
            inspectFolder: { folder, _ in .ready(path: folder, git: .none) },
            readWorktrees: { folder in
                guard folder == "/slow" else { return .noRepository }
                wasAsked.set()
                while !released.isSet { try? await Task.sleep(for: .milliseconds(10)) }
                return report
            }
        )
        let (client, inbox) = try window(core)
        let id = try await open(client).id
        let slow = Task { try await client.request(.worktrees(folder: "/slow"), as: WorktreeReport.self) }
        try #require(await waitUntil { wasAsked.isSet })
        #expect(try await client.request(.worktrees(folder: "/other"), as: WorktreeReport.self) == .noRepository)
        client.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { factory.created[0].typed == "echo ok" })
        factory.created[0].emit("ok")
        #expect(await waitUntil { await inbox.text[id]?.hasSuffix("ok") == true })
        released.set()
        #expect(try await slow.value == report)
    }

    @Test func `a terminal opens in a worktree only while its folder is still the one that was chosen`() async throws {
        let disk = try Disk(), (folder, _) = try await disk.repository("app"), place = disk.base + "/exportar"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        let identity = try listed(await disk.read(folder)).last?.identity
        let factory = Factory(), core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, git: LocalGit(timeout: .seconds(30)), power: FakePower(),
            opener: { _, _, _, queue throws(NexoError) in factory.create(queue) }
        )
        let (client, _) = try window(core)
        func open() async throws -> TerminalState {
            try await client.request(.open(
                id: TerminalID(), project: UUID(), folder: place, expectedBranch: "feat/exportar",
                worktree: WorktreeClaim(project: folder, identity: identity), grid: defaultGrid
            ), as: TerminalState.self)
        }
        #expect(try await open().folder == place)
        // On a branch with the same name, in another repository.
        try FileManager.default.removeItem(atPath: place)
        let (other, _) = try await disk.repository("other", branch: "feat/exportar")
        try FileManager.default.createSymbolicLink(atPath: place, withDestinationPath: other)
        await #expect(throws: NexoError.destinationChanged) { try await open() }
        #expect(factory.created.count == 1)
    }
}
