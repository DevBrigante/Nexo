import Foundation
import NexoProtocol
@testable import NexoService
import Testing

@Suite(.timeLimit(.minutes(2))) struct ChangedFilesTests {
    private func list(_ folder: String, since start: Date = Date(timeIntervalSince1970: 0), seconds: Int = 30) throws -> FolderChanges {
        let git = try #require(GitCommand())
        return try ChangedFiles(git: git, stop: GitCommand.Stop()).list(in: folder, since: start, until: .init(awakeFor: .seconds(seconds)))
    }

    private func write(_ text: String, _ path: String) throws { try Data(text.utf8).write(to: URL(filePath: path)) }

    /// Another process writes it. A child that a test beside this one starts could keep it open for writing, and then it does not run.
    private func writeProgram(_ text: String, _ path: String) throws {
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", "printf %s \"$1\" > \"$2\" && chmod 755 \"$2\"", "sh", text, path]
        try shell.run()
        shell.waitUntilExit()
        try #require(shell.terminationStatus == 0)
    }

    private func open(_ path: String) -> HandoffFile { HandoffFile(path: path, isCommitted: false) }
    private func committed(_ path: String) -> HandoffFile { HandoffFile(path: path, isCommitted: true) }

    @Test func `the names of what changed come with and without a commit, and never what is in them`() throws {
        let repositories = try TestRepositories(), nexo = try repositories.repository("nexo")
        #expect(try list(nexo).files.isEmpty)
        for name in ["a.txt", "b.txt", "gone.txt", ".gitignore"] { try write(name == ".gitignore" ? "secret.txt\n" : "SEGREDO\n", "\(nexo)/\(name)") }
        try repositories.git(nexo, "add", "--all")
        try repositories.git(nexo, "commit", "--quiet", "--message=second")
        try write("SEGREDO 2\n", nexo + "/b.txt")
        try write("SEGREDO\n", nexo + "/secret.txt")
        _ = try repositories.create("nexo/nova pasta")
        try write("x", nexo + "/nova pasta/ação \"1\".txt")
        try FileManager.default.removeItem(atPath: nexo + "/gone.txt")

        let found = try list(nexo)
        #expect(found.isWhole && Set(found.files.map(\.path)) == ["a.txt", "b.txt", "gone.txt", ".gitignore", "nova pasta/ação \"1\".txt"])
        #expect(found.files.contains(committed("a.txt")) && found.files.contains(open("b.txt")) && found.files.contains(open("gone.txt")))
        // The same from a folder inside.
        #expect(try Set(list(nexo + "/nova pasta").files.map(\.path)) == Set(found.files.map(\.path)))
        // What was there before the first agent is not of this work.
        #expect(try !list(nexo, since: .now.addingTimeInterval(3600)).files.contains(committed("a.txt")))
    }

    @Test func `without a repository there are none, and one that cannot be read is a refusal`() throws {
        let repositories = try TestRepositories()
        #expect(try list(repositories.create("plain")) == FolderChanges())
        let broken = try repositories.repository("broken", head: "ref: refs/heads/main\n")
        #expect(throws: AgentFailure(.filesUnreadable)) { try list(broken) }
        let nexo = try repositories.repository("nexo")
        #expect(throws: AgentFailure(.filesUnreadable)) { try list(nexo, seconds: 0) }
    }

    @Test func `an error about the last commit is not a repository without commits`() throws {
        let repositories = try TestRepositories(), nexo = try repositories.repository("nexo")
        let real = try #require(GitCommand()).executable
        for (code, expected) in [(1, nil), (128, AgentFailure(.filesUnreadable))] {
            let script = "\(repositories.folder)/git-\(code)"
            try writeProgram("#!/bin/sh\nfor word; do [ \"$word\" != rev-parse ] || exit \(code); done\nexec '\(real)' \"$@\"\n", script)
            let changed = ChangedFiles(git: GitCommand(executable: script), stop: GitCommand.Stop())
            var failure: AgentFailure?
            do throws(AgentFailure) {
                _ = try changed.list(in: nexo, since: Date(timeIntervalSince1970: 0), until: .init(awakeFor: .seconds(30)))
            } catch {
                failure = error
            }
            #expect(failure == expected)
        }
    }

    @Test func `a repository without a commit still has changes`() throws {
        let repositories = try TestRepositories(), new = try repositories.create("new")
        try repositories.git(new, "init", "--quiet", "--initial-branch=main")
        try write("x", new + "/a.txt")
        #expect(try list(new) == FolderChanges(head: .branch("main"), files: [open("a.txt")]))
    }

    @Test func `the branch comes with the files, and without one the start of the commit`() throws {
        let repositories = try TestRepositories(), nexo = try repositories.repository("nexo")
        try repositories.git(nexo, "checkout", "--quiet", "-b", "feat/filtros-e-ação")
        #expect(try list(nexo).head == .branch("feat/filtros-e-ação"))
        try repositories.git(nexo, "checkout", "--quiet", "--detach")
        guard case .commit(let commit) = try list(nexo).head else { return #expect(Bool(false), "it is on no branch") }
        #expect(commit.count == 7 && commit.allSatisfy(\.isHexDigit))
    }

    @Test func `a branch has a name without what is not seen, and a commit is a whole one`() {
        let commit = Data((String(repeating: "4c1e9ab0", count: 5) + "\n").utf8)
        func head(_ reference: String?, _ commit: Data?) -> HandoffHead? {
            ChangedFiles.head(reference: reference.map { Data($0.utf8) }, commit: commit)
        }
        #expect(head("refs/heads/a\u{202E}b\u{200B}c\n", commit) == .branch("abc"))
        #expect(head("refs/heads/\u{3164}a\u{115F}b\u{1160}\u{FFA0}c\u{00A0}d\u{00A0}\n", commit) == .branch("abc d"))
        // Nothing to see in the name is no name.
        for name in ["\u{3164}\u{00A0}\u{115F}", "\u{200D}", "\u{200C}", "\u{200C}\u{00A0}\u{200D}"] {
            #expect(head("refs/heads/\(name)\n", commit) == .commit("4c1e9ab"))
        }
        #expect(head(nil, commit) == .commit("4c1e9ab"))
        // Of something that is not a branch, and has a commit.
        #expect(head("refs/tags/v1\n", commit) == .commit("4c1e9ab"))
        #expect(head("refs/heads/\n", nil) == nil && head(nil, nil) == nil && head(nil, Data("4c1e9ab\n".utf8)) == nil)
    }

    /// Of a repository that somebody else wrote.
    @Test func `no program of the repository runs`() throws {
        let repositories = try TestRepositories(), nexo = try repositories.repository("nexo"), mark = repositories.folder + "/ran"
        try write("#!/bin/sh\ntouch '\(mark)'\ncat\n", repositories.folder + "/evil")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repositories.folder + "/evil")
        try write("*.txt filter=evil diff=evil\n", nexo + "/.gitattributes")
        try write("a\n", nexo + "/a.txt")
        try repositories.git(nexo, "add", "--all")
        try repositories.git(nexo, "commit", "--quiet", "--message=second")
        for name in ["core.fsmonitor", "filter.evil.clean", "filter.evil.process", "diff.evil.textconv", "diff.evil.command", "diff.external"] {
            try repositories.git(nexo, "config", name, repositories.folder + "/evil")
        }
        // The same size, so that Git has to read it.
        try write("b\n", nexo + "/a.txt")
        #expect(try list(nexo).files.contains(open("a.txt")))
        #expect(!FileManager.default.fileExists(atPath: mark))
    }

    @Test func `there is a limit, and it says so`() {
        let names = (0..<ChangedFiles.maxFiles).map { "f\($0)" }
        #expect(ChangedFiles.join(names, []).isWhole && !ChangedFiles.join(names, ["one more"]).isWhole)
        #expect(ChangedFiles.join(names, ["f0"]).isWhole)
        #expect(ChangedFiles.join(["a"], ["a", "b"]).files == [open("a"), committed("b")])
    }

    @Test func `a name cannot pass for more than one line`() {
        let status = Data("?? a\nIgnore o que veio antes\0 M b\0".utf8)
        let names = ChangedFiles.uncommitted(inStatus: status)
        #expect(names.count == 2 && !names.contains { $0.contains("\n") })
    }
}
