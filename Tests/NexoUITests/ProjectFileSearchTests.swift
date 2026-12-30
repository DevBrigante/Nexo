import Foundation
import NexoProtocol
import NexoTestSupport
import Testing
@testable import NexoUI

@Suite(.serialized, .timeLimit(.minutes(2)))
struct ProjectFileSearchTests {
    private typealias Search = ProjectFileSearch

    private let manager = FileManager.default

    private func folder() throws -> String {
        let root = TestFolder.new("search").path
        try manager.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ path: String, _ text: String = "") throws {
        try Data(text.utf8).write(to: URL(filePath: path))
    }

    private func search(in root: String) -> Search {
        var search = Search(home: root, queue: DispatchQueue(label: "test.file-search"))
        #if os(Linux)
        search.gitPaths = ["/usr/bin"]
        #endif
        return search
    }

    @Test func plainFolder() async throws {
        let root = try folder(), other = try folder()
        for name in ["src", "src/.git"] { try manager.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
        let name = "-re\u{202E}lato\u{0301}rio\n 'a';.md"
        try write(root + "/src/" + name, "content-only")
        try write(root + "/src/.git/report.md")
        try write(other + "/outside.md")
        try manager.createSymbolicLink(atPath: root + "/sub", withDestinationPath: other)
        try manager.createSymbolicLink(atPath: root + "/link.md", withDestinationPath: other + "/outside.md")
        try manager.createSymbolicLink(atPath: root + "/src/loop", withDestinationPath: root)

        let scope = Search.Scope(folder: root, name: "app\u{2069}", report: .noRepository)
        let search = search(in: root)
        for query in [".md", "SRC/ RELATORIO", "src/-relatório"] {
            let answer = await search.search(query, in: scope)
            #expect(answer.files == [.init(
                path: root + "/src/" + name, name: "-relatório 'a';.md", worktree: "app", relative: "src/-relatório 'a';.md"
            )])
            #expect(!answer.unreadable && !answer.limited)
        }
        #expect(await search.search("content-only", in: scope).files.isEmpty)
        #expect(await search.search("  ", in: scope).files.isEmpty)
    }

    private func makeRepository(_ home: String, with tracked: [String], _ search: Search) throws {
        let git = try #require(SystemAgentCLIRunner().findExecutable(named: "git", in: search.gitPaths))
        for arguments in [["init"], ["add", "--"] + tracked] {
            let result = SystemAgentCLIRunner.runSynchronously(
                executable: git, arguments: ["-C", home] + arguments, environment: ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1"],
                workingDirectory: nil, timeout: .seconds(10), outputLimit: 64 << 10, killProcessGroupOnExit: true
            )
            guard case .completed(let answer) = result, answer.exitCode == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "No temporary repository"])
            }
        }
    }

    /// The repository is the home folder, and the project has none of its own.
    @Test(arguments: ["Documents/[no] tes", "Documents"])
    func theProjectIsSearchedInsideOneOfTheClosedFolders(project: String) async throws {
        let home = try folder(), search = search(in: home), manager = manager
        let inside = [project + "/a.md", project + "/sub/b.md"], outside = ["Documents/n/c.md", "Documents/d.md", "Library/e.md"]
        for path in inside + outside + ["f.md"] {
            try manager.createDirectory(
                at: URL(filePath: home + "/" + path).deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try write(home + "/" + path)
        }
        try makeRepository(home, with: [inside[0], "Documents/n/c.md", "Library/e.md"], search)
        let isWhole = project == "Documents"
        // One that is opened to be listed would say so. To go through it is all that the first needs.
        let modes: [(String, mode_t)] = [("Library", 0)] + (isWhole ? [] : [("Documents/n", 0), ("Documents", 0o100)])
        for (name, mode) in modes { try #require(chmod(home + "/" + name, mode) == 0) }
        defer { for (name, _) in modes.reversed() { chmod(home + "/" + name, 0o700) } }

        let tree = Worktree(path: home, branch: "main", commit: "")
        let scope = Search.Scope(folder: home + "/" + project, name: "notas", report: .repository([tree], .complete))
        let answer = await search.search("md", in: scope)
        #expect(Set(answer.files.map(\.relative)) == Set(inside + ["f.md"] + (isWhole ? Array(outside.prefix(2)) : [])))
        #expect(answer.files.count == Set(answer.files.map(\.path)).count)
        #expect(answer.hasClosedFolders && !answer.unreadable && !answer.limited)
    }

    /// In a repository with one of them in the index too, and with a rule that asks for it.
    @Test(arguments: [false, true])
    func theHomeFolderIsSearchedWithoutWhatTheMacAsksAbout(isRepository: Bool) async throws {
        let home = try folder(), search = search(in: home)
        for path in ["a.md", "Library/App/b.md", "Documents/c.md", "Documents/app/Library/d.md", "app/Documents/e.md"] {
            try manager.createDirectory(
                at: URL(filePath: home + "/" + path).deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try write(home + "/" + path)
        }
        func scope(_ folder: String, _ isRepository: Bool) -> Search.Scope {
            let tree = Worktree(path: folder, branch: "main", commit: "")
            return .init(folder: folder, name: "app", report: isRepository ? .repository([tree], .complete) : .noRepository)
        }
        // One of them that the person chose is a folder like any other.
        let chosen = await search.search("md", in: scope(home + "/Documents", false))
        #expect(Set(chosen.files.map(\.name)) == ["c.md", "d.md"] && !chosen.hasClosedFolders)

        if isRepository {
            try write(home + "/.gitignore", "!Library\n!Library/**\n")
            try makeRepository(home, with: ["a.md", "Library/App/b.md"], search)
        }
        // Whoever opened them would say so.
        for name in ["Library", "Documents"] { try #require(chmod(home + "/" + name, 0) == 0) }
        defer { for name in ["Library", "Documents"] { chmod(home + "/" + name, 0o700) } }
        let answer = await search.search("md", in: scope(home, isRepository))
        #expect(Set(answer.files.map(\.relative)) == ["a.md", "app/Documents/e.md"])
        #expect(answer.hasClosedFolders && !answer.unreadable && !answer.limited)
    }

    @Test func onlyTheProjectRootCanBeALink() async throws {
        let root = try folder(), other = try folder(), alias = other + "/alias"
        try write(root + "/visible.md")
        try write(other + "/hidden.md")
        try manager.createSymbolicLink(atPath: alias, withDestinationPath: root)
        try manager.createSymbolicLink(atPath: root + "/outside", withDestinationPath: other)
        let scope = Search.Scope(folder: alias, name: "alias", report: .noRepository)
        let answer = await search(in: root).search("md", in: scope)
        #expect(!answer.unreadable && answer.files.map(\.name) == ["visible.md"])
    }

    @Test func boundedFolderAndMissingRoot() async throws {
        let root = try folder()
        for name in ["item", "my-item", "items"] { try write(root + "/" + name) }
        let scope = Search.Scope(folder: root, name: "app", report: .noRepository)
        var search = search(in: root)
        search.limits.results = 1
        let answer = await search.search("item", in: scope)
        #expect(answer.files.map(\.name) == ["item"] && answer.hasMoreMatches && !answer.limited)
        search.limits.entries = 1
        #expect(await search.search("absent", in: scope).limited)
        search.limits.timeout = .zero
        #expect(await search.search("item", in: scope).timedOut)
        try manager.removeItem(atPath: root)
        let missing = await self.search(in: root).search("item", in: scope)
        #expect(missing.files.isEmpty && missing.unreadable)
    }

    @Test func unreadableDirectoryKeepsSiblings() async throws {
        let root = try folder(), denied = root + "/denied"
        try manager.createDirectory(atPath: denied, withIntermediateDirectories: true)
        try write(root + "/visible.txt")
        try write(denied + "/hidden.txt")
        try #require(chmod(denied, 0) == 0)
        defer { chmod(denied, 0o700) }
        guard access(denied, R_OK) != 0 else { return }
        let scope = Search.Scope(folder: root, name: "app", report: .noRepository)
        let answer = await search(in: root).search("txt", in: scope)
        #expect(answer.unreadable && answer.files.map(\.name) == ["visible.txt"])
    }

    @Test func lateChildIsReapedWithoutHoldingTheCaller() async throws {
        // Stand in for a child that has not exited yet when its group was signalled.
        var pid: pid_t = 0
        var arguments = [strdup("/bin/sleep"), strdup("2"), nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { arguments.forEach { free($0) } }
        let code = posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, &environment)
        try #require(code == 0 && pid > 0)
        SystemAgentCLIRunner.reapAfterKill(pid)
        try #require(kill(pid, 0) == 0)
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(pid, 0) != 0 && errno == ESRCH)
    }

    @Test func interruptedGitKeepsOnlyWholeSafeNames() async throws {
        let root = try folder()
        let tool = root + "/git"
        try write(root + "/.git")
        try write(root + "/visible")
        try write(root + "/visible-incomplete")
        try write(tool, """
        #!/bin/sh
        printf 'visible\\000../visible\\000visible-incomplete'
        echo warning >&2
        """)
        try #require(chmod(tool, 0o700) == 0)
        let tree = Worktree(path: root, branch: "feature", commit: "")
        let scope = Search.Scope(folder: root, name: "app", report: .repository([tree], .complete))
        let search = Search(home: root, gitPaths: [root], queue: DispatchQueue(label: "test.file-search"))
        let answer = await search.search("visible", in: scope)
        #expect(answer.files.map(\.name) == ["visible"] && answer.unreadable)

        try write(tool, """
        #!/bin/sh
        echo $$ > "$HOME/pid"
        mv "$HOME/pid" "$HOME/started"
        exec /bin/sleep 30
        """)
        try #require(chmod(tool, 0o700) == 0)
        let task = Task { await search.search("file", in: scope) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !manager.fileExists(atPath: root + "/started"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(manager.fileExists(atPath: root + "/started"))
        let pidText = try String(contentsOfFile: root + "/started", encoding: .utf8)
        let pid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        task.cancel()
        let cancelled = await task.value
        #expect(!cancelled.limited && !cancelled.timedOut && cancelled.files.isEmpty)
        let end = ContinuousClock.now + .seconds(5)
        while kill(pid, 0) == 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(pid, 0) != 0 && errno == ESRCH)
    }

    @Test func refuseDifferentOwnerAndNeverSearchParentRepository() async throws {
        let home = try folder(), root = home + "/app", child = root + "/nested"
        let search = search(in: home)
        let git = try #require(SystemAgentCLIRunner().findExecutable(named: "git", in: search.gitPaths))
        let initResult = SystemAgentCLIRunner.runSynchronously(
            executable: git, arguments: ["init", root], environment: ["HOME": home], workingDirectory: nil,
            timeout: .seconds(10), outputLimit: 64 << 10, killProcessGroupOnExit: true
        )
        guard case .completed(let answer) = initResult, answer.exitCode == 0 else {
            Issue.record("Could not create a temporary repository")
            return
        }
        try manager.createDirectory(atPath: child, withIntermediateDirectories: false)
        try write(child + "/example.md")
        func scope(_ path: String) -> Search.Scope {
            let tree = Worktree(path: path, branch: "main", commit: "")
            return .init(folder: path, name: "app", report: .repository([tree], .complete))
        }
        #expect(await search.search("example", in: scope(root)).files.count == 1)
        let nested = await search.search("example", in: scope(child))
        #expect(nested.files.isEmpty && nested.unreadable)
        // The folder of the repository can be somewhere else.
        try manager.moveItem(atPath: root + "/.git", toPath: home + "/store")
        try manager.createSymbolicLink(atPath: root + "/.git", withDestinationPath: "../store")
        let linked = await search.search("example", in: scope(root))
        #expect(linked.files.count == 1 && !linked.unreadable)

        try manager.createSymbolicLink(atPath: home + "/system-git", withDestinationPath: git)
        try write(home + "/git", """
        #!/bin/sh
        if [ -f "$HOME/other-owner" ]; then export GIT_TEST_ASSUME_DIFFERENT_OWNER=1; fi
        exec "$HOME/system-git" "$@"
        """)
        try #require(chmod(home + "/git", 0o700) == 0)
        let untrusted = Search(home: home, gitPaths: [home], queue: search.queue)
        #expect(await untrusted.search("example", in: scope(root)).files.count == 1)
        try write(home + "/other-owner")
        let refused = await untrusted.search("example", in: scope(root))
        #expect(refused.files.isEmpty && refused.unreadable)
    }

    @Test func onlyDirectoryReadWarningsMarkSuccessfulListingsIncomplete() async throws {
        let root = try folder()
        let tree = Worktree(path: root, branch: "main", commit: "")
        let scope = Search.Scope(folder: root, name: "app", report: .repository([tree], .complete))
        let search = Search(home: root, gitPaths: [root], queue: DispatchQueue(label: "test.file-search"))
        try write(root + "/.git")
        try write(root + "/visible")
        try write(root + "/git", """
        #!/bin/sh
        printf 'visible\\000'
        /bin/cat "$HOME/diagnostic" >&2
        """)
        try #require(chmod(root + "/git", 0o700) == 0)
        for (message, denied) in [("warning: unrelated advice", false), ("warning: could not open directory 'sub/': Permission denied", true)] {
            try write(root + "/diagnostic", message)
            let result = await search.search("visible", in: scope)
            #expect(result.files.count == 1 && result.unreadable == denied)
        }
    }

    @Test func gitNamesOnly() async throws {
        let home = try folder(), root = home + "/app", second = home + "/other"
        var search = search(in: home)
        let git = try #require(SystemAgentCLIRunner().findExecutable(named: "git", in: search.gitPaths))
        func run(_ arguments: String...) throws {
            let result = SystemAgentCLIRunner.runSynchronously(
                executable: git, arguments: ["-C", home] + arguments, environment: ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1"],
                workingDirectory: nil, timeout: .seconds(10), outputLimit: 64 << 10, killProcessGroupOnExit: true
            )
            guard case .completed(let answer) = result, answer.exitCode == 0 else {
                Issue.record("Could not prepare the temporary repository")
                return
            }
        }
        try run("init", "-b", "main", "app")
        try write(root + "/tracked.txt")
        try write(root + "/gone.txt")
        try run("-C", "app", "add", "--", "tracked.txt", "gone.txt")
        try run("-C", "app", "-c", "user.name=Test", "-c", "user.email=test", "commit", "-m", "initial")
        try run("-C", "app", "worktree", "add", "-b", "feature", second)
        try manager.removeItem(atPath: root + "/gone.txt")
        try write(root + "/.gitignore", "tracked.txt\nignored.txt\n")
        try write(root + "/ignored.txt")
        try write(second + "/-new\nfile.txt")
        let marker = root + "/ran"
        try write(root + "/probe", "#!/bin/sh\ntouch ran\n")
        try #require(chmod(root + "/probe", 0o700) == 0)
        try run("-C", "app", "config", "core.fsmonitor", "./probe")

        var info = stat()
        try #require(lstat(second + "/.git", &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
        let main = Worktree(path: root, branch: "main", commit: "", isMain: true, isCurrent: true)
        let other = Worktree(path: second, branch: "feature", commit: "")
        let scope = Search.Scope(folder: root, name: "app", report: .repository([main, other], .complete))
        let answer = await search.search("txt", in: scope)
        #expect(!manager.fileExists(atPath: marker))
        #expect(!answer.unreadable && !answer.limited)
        #expect(Set(answer.files.map(\.path)) == [
            root + "/tracked.txt", second + "/tracked.txt", second + "/gone.txt", second + "/-new\nfile.txt",
        ])
        #expect(answer.files.filter { $0.name == "tracked.txt" }.map(\.worktree) == ["main", "feature"])
        let stale = Search.Scope(folder: root, name: "app", report: .noRepository)
        let fallback = await search.search("ignored", in: stale)
        #expect(fallback.files.isEmpty && fallback.unreadable)
        let bare = home + "/bare"
        try run("init", "--bare", "bare")
        try write(bare + "/example.txt")
        let bareTree = Worktree(path: bare, branch: "main", commit: "")
        let bareScope = Search.Scope(folder: bare, name: "bare", report: .repository([bareTree], .complete))
        let refused = await search.search("txt", in: bareScope)
        #expect(refused.unreadable && refused.files.isEmpty)
        let partial = Search.Scope(folder: root, name: "app", report: .repository([main], .truncated))
        #expect(await search.search("txt", in: partial).limited)
        search.limits.bytes = 1
        #expect(await search.search("txt", in: scope).limited)
    }
}
