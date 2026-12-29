import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// Time for a busy machine, where the limits of the app would say something about the machine.
let patient = WorktreeCreation.Limits(check: .seconds(60), contents: .seconds(60), adding: .seconds(60), files: .seconds(60))

extension Disk {
    /// In the command that writes the files, and in no other.
    static let filling = "read-tree -m"

    func make(
        _ project: String, _ start: WorktreePlan.Start, at folder: String, git: GitCommand? = nil,
        limits: WorktreeCreation.Limits = patient
    ) async -> WorktreeOutcome {
        await WorktreeMaker(git: git ?? self.git, limits: limits).create(
            WorktreePlan(project: project, start: start, folder: folder)
        )
    }

    /// The Git of this Mac, except for the commands that have `part`: those go through `text`, where `git "$@"` is the real one.
    func git(at part: String, _ text: String) throws -> GitCommand {
        let real = git.executable
        return GitCommand(executable: try script("git-\(UUID().uuidString.prefix(8))", """
        git() { '\(real)' "$@"; }
        case "$*" in
        *"\(part)"*)
        \(text)
        ;;
        esac
        exec '\(real)' "$@"
        """), home: base)
    }

    /// A repository with files of every kind, and two commits.
    func project(_ name: String = "app") async throws -> String {
        let (folder, _) = try await repository(name), files = FileManager.default
        _ = try self.folder(name + "/src/açaí")
        for (path, text) in [("a.txt", "a\n"), ("src/b c.txt", "b\r\n"), ("src/açaí/\"d\".txt", "d"), ("run.sh", "#!/bin/sh\n")] {
            try text.write(toFile: folder + "/" + path, atomically: true, encoding: .utf8)
        }
        try #require(chmod(folder + "/run.sh", 0o755) == 0)
        try files.createSymbolicLink(atPath: folder + "/link", withDestinationPath: "src/b c.txt")
        try await run(folder, "add", "-A")
        try await run(folder, "commit", "-m", "files")
        return folder
    }

    /// Every file of a worktree, with its kind, whether it can be run, and what is in it. Git keeps no other permission.
    func files(_ folder: String) throws -> [String: String] {
        var all: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder) where name != ".git" && !name.hasPrefix(".git/") {
            var info = stat()
            try #require(lstat(folder + "/" + name, &info) == 0)
            let isLink = info.st_mode & S_IFMT == S_IFLNK
            let text = isLink
                ? try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/" + name)
                : String(decoding: FileManager.default.contents(atPath: folder + "/" + name) ?? Data(), as: UTF8.self)
            all[name] = String(info.st_mode & (S_IFMT | S_IXUSR), radix: 8) + " " + text
        }
        return all
    }

    /// Everything in the repository, with what is in each file.
    func contents(_ folder: String) throws -> [String: Data] {
        try FileManager.default.subpathsOfDirectory(atPath: folder).reduce(into: [:]) {
            let path = folder + "/" + $1
            var info = stat()
            // One of the tests has gigabytes, with nothing in them.
            let isLarge = stat(path, &info) == 0 && info.st_size > 64 << 20
            $0[$1] = isLarge ? Data("\(info.st_size)".utf8) : FileManager.default.contents(atPath: path) ?? Data()
        }
    }

    func branches(_ folder: String) async throws -> Set<String> {
        Set(try await run(folder, "for-each-ref", "--format=%(refname:short)", "refs/heads/").split(separator: "\n").map(String.init))
    }

    func worktrees(_ project: String) async -> [Worktree] {
        guard case .repository(let worktrees, _) = await WorktreeReader(git: git, timeout: .seconds(60)).read(project) else { return [] }
        return worktrees
    }
}

func isPresent(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeCreationTests {
    // MARK: What is made

    @Test func `a new branch gets the same files as with a common Git, and the project stays as it was`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/trees/exportar"
        let commit = try await disk.run(project, "rev-parse", "main"), before = try disk.files(project)
        let settings = try Data(contentsOf: URL(filePath: project + "/.git/config"))
        let outcome = await disk.make(project, .new(branch: "feat/exportar", from: .branch("main")), at: place)
        guard case .created(let made) = outcome else { throw NexoError.invalidResponse }
        #expect(made.path == place && made.branch == "feat/exportar" && made.commit == commit && made.creation == .done)
        #expect(await disk.worktrees(project).last == made)
        #expect(!isPresent(project + "/.git/worktrees/exportar/index.lock"))

        try await disk.run(project, "worktree", "add", "-b", "common", disk.base + "/common")
        #expect(try disk.files(place) == disk.files(disk.base + "/common"))
        #expect(try disk.files(place).count == 7)
        #expect(try await disk.run(place, "status", "--porcelain").isEmpty)
        #expect(try await disk.run(place, "rev-parse", "HEAD") == commit)
        // Nothing keeps it locked, and it follows no other branch.
        #expect(!isPresent(project + "/.git/worktrees/exportar/locked"))
        #expect(try Data(contentsOf: URL(filePath: project + "/.git/config")) == settings)
        #expect(try disk.files(project) == before)
        #expect(try await disk.run(project, "symbolic-ref", "HEAD") == "refs/heads/main")
        #expect(try await disk.run(project, "status", "--porcelain").isEmpty)
    }

    @Test func `an existing branch, another base and a commit without a branch are where the worktree starts`() async throws {
        let disk = try Disk(), project = try await disk.project()
        try await disk.run(project, "branch", "feat/pronta", "main~1")
        try await disk.run(project, "branch", "base", "main~2")
        let (first, second) = (try await disk.run(project, "rev-parse", "main~1"), try await disk.run(project, "rev-parse", "main~2"))
        for (start, branch, commit) in [
            (.existing(branch: "feat/pronta"), "feat/pronta", first), (.new(branch: "a", from: .branch("base")), "a", second),
            (.new(branch: "b", from: .commit(first)), "b", first),
        ] as [(WorktreePlan.Start, String, String)] {
            guard case .created(let made) = await disk.make(project, start, at: disk.base + "/trees/" + branch) else {
                Issue.record("not made: \(branch)")
                continue
            }
            #expect(made.branch == branch && made.commit == commit)
            #expect(try await disk.run(made.path, "symbolic-ref", "HEAD") == "refs/heads/" + branch)
        }
        #expect(try await disk.branches(project) == ["main", "feat/pronta", "base", "a", "b"])
    }

    @Test(arguments: ["-loja \"2\"; x", "$(touch hacked)", "revisão", "revisa\u{303}o", "👩‍💻", "--detach"])
    func `a folder of any name gets the files, and the name does nothing else`(name: String) async throws {
        let disk = try Disk(), project = try await disk.project()
        // One that is there and empty is as good as none.
        _ = try disk.folder(name)
        for (i, folder) in [disk.base + "/" + name, disk.base + "/new/" + name + "/"].enumerated() {
            guard case .created(let made) = await disk.make(project, .new(branch: "b\(i)", from: .branch("main")), at: folder) else {
                Issue.record("not made")
                continue
            }
            #expect(try disk.files(made.path) == disk.files(project))
            #expect(await disk.worktrees(project).contains(made))
        }
        #expect(!isPresent(disk.base + "/hacked") && !isPresent(project + "/hacked"))
    }

    // MARK: What is refused, with nothing changed

    @Test func `a name that Git or Nexo cannot use is refused`() async throws {
        let disk = try Disk(), project = try await disk.project(), before = try disk.contents(project)
        let blank = ["", " \n"], invalid = [
            "-x", "-\u{301}x", "HEAD", "@", "@{-1}", "a..b", "feat/../x", "a b", "a.lock", "a/", "/a", "a//b", ".a", "a~1", "a^", "a:b",
            "a\u{1B}b", "a\u{202E}b", String(repeating: "a", count: 201),
        ]
        for name in blank + invalid {
            let outcome = await disk.make(project, .new(branch: name, from: .branch("main")), at: disk.base + "/new")
            let problem = blank.contains(name) ? WorktreeProblem.blankName : .invalidName
            #expect(outcome == .failed(problem, leavesWorktree: false), "\(name.debugDescription)")
        }
        #expect(!isPresent(disk.base + "/new"))
        #expect(try disk.contents(project) == before)
    }

    @Test func `a branch that is there, in use or gone is refused, and so is one that Git cannot keep beside another`() async throws {
        let disk = try Disk(), project = try await disk.project()
        for name in ["Feat", "fix/a", "livre"] { try await disk.run(project, "branch", name) }
        try await disk.run(project, "worktree", "add", "-b", "usada", disk.base + "/usada")
        // Git would make a branch of its own for this one.
        try await disk.run(project, "update-ref", "refs/remotes/origin/longe", "main")
        try await disk.run(project, "config", "remote.origin.url", "/nexo-absent")
        try await disk.run(project, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
        try await disk.run(project, "symbolic-ref", "refs/heads/apelido", "refs/heads/livre")
        let before = try disk.contents(project)
        func new(_ name: String) -> WorktreePlan.Start { .new(branch: name, from: .branch("main")) }
        for (start, problem) in [
            (new("Feat"), .branchExists), (new("feat"), .branchExists), (new("USADA"), .branchExists),
            (new("feat/exportar"), .nameConflict(branch: "Feat")), (new("fix"), .nameConflict(branch: "fix/a")),
            (.new(branch: "nova", from: .branch("sumiu")), .branchMissing), (.new(branch: "nova", from: .branch("HEAD")), .branchMissing),
            (.new(branch: "nova", from: .branch("main~1")), .branchMissing),
            (.new(branch: "nova", from: .commit(String(repeating: "0a", count: 20))), .branchMissing),
            (.new(branch: "nova", from: .commit("--all")), .branchMissing),
            (.existing(branch: "main"), .branchInUse(folder: project)),
            (.existing(branch: "usada"), .branchInUse(folder: disk.base + "/usada")),
            (.existing(branch: "longe"), .branchMissing), (.existing(branch: "apelido"), .branchMissing),
            (.existing(branch: "--detach"), .branchMissing),
        ] as [(WorktreePlan.Start, WorktreeProblem)] {
            let plan = WorktreePlan(project: project, start: start, folder: disk.base + "/new")
            #expect(await WorktreeMaker(git: disk.git, limits: patient).check(plan) == WorktreeCheck(problem: problem), "\(start)")
            // The check of the window protects nothing.
            #expect(await disk.make(project, start, at: plan.folder) == .failed(problem, leavesWorktree: false), "\(start)")
        }
        #expect(!isPresent(disk.base + "/new"))
        #expect(try disk.contents(project) == before)
    }

    /// Git shows it in no list, and would make the other branch, or write what it keeps of it through the other name.
    @Test(arguments: [
        ("git symbolic-ref refs/heads/nova refs/heads/outra", .branchExists), ("echo broken > .git/refs/heads/nova", .branchExists),
        ("printf '%040d\\n' 0 > .git/refs/heads/nova", .branchExists), ("ln -s ../../../outside .git/refs/heads/nova", .other),
        ("mkdir -p .git/logs/refs/heads; ln ../outside .git/logs/refs/heads/nova", .other),
        ("mkdir -p .git/logs/refs/heads; mkfifo .git/logs/refs/heads/nova", .other),
    ] as [(String, WorktreeProblem)])
    func `something that already has the name of a new branch is left as it is`(text: String, problem: WorktreeProblem) async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new", outside = disk.base + "/outside"
        try "outside\n".write(toFile: outside, atomically: true, encoding: .utf8)
        let script = "cd '\(project)' || exit 1\ngit() { '\(disk.git.executable)' \"$@\"; }\n\(text)"
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        // While the files are looked at, and from the start.
        let late = try disk.git(at: "rev-list", script.replacing("git() {", with: "careful() {"))
        for git in [late, disk.git] {
            #expect(await disk.make(project, start, at: place, git: git) == .failed(problem, leavesWorktree: false))
            #expect(try await disk.branches(project) == ["main"])
            #expect(!isPresent(place) && !isPresent(project + "/.git/refs/heads/outra") && !isPresent(project + "/.git/worktrees/new"))
            #expect(try String(contentsOfFile: outside, encoding: .utf8) == "outside\n")
        }
    }

    /// Where branches are not files, only Git tells.
    @Test func `the name of a new branch is also looked for where Git keeps no file of it`() async throws {
        let disk = try Disk(), project = try disk.folder("app")
        let made = try await runToEnd(
            disk.git.executable, ["init", "-b", "main", "--ref-format=reftable", project], environment: ["HOME": disk.base]
        )
        // An older Git does not have it.
        guard made.code == 0 else { return }
        try await disk.run(project, "commit", "--allow-empty", "-m", "first")
        try await disk.run(project, "symbolic-ref", "refs/heads/nova", "refs/heads/outra")
        func new(_ name: String) -> WorktreePlan.Start { .new(branch: name, from: .branch("main")) }
        #expect(await disk.make(project, new("nova"), at: disk.base + "/new") == .failed(.branchExists, leavesWorktree: false))
        #expect(try await disk.branches(project) == ["main"])
        guard case .created = await disk.make(project, new("livre"), at: disk.base + "/new") else { throw NexoError.invalidResponse }
    }

    /// It is in no list of branches, and Git only finds out after it wrote in what it keeps of `HEAD`.
    @Test func `a branch without a commit is in use by the worktree that has it`() async throws {
        let disk = try Disk(), project = try await disk.project(), other = disk.base + "/other"
        try await disk.run(project, "worktree", "add", "--detach", other)
        try await disk.run(other, "symbolic-ref", "HEAD", "refs/heads/nova")
        let before = try disk.contents(project)
        for name in ["nova", "Nova"] {
            #expect(await disk.make(project, .new(branch: name, from: .branch("main")), at: disk.base + "/new")
                == .failed(.branchInUse(folder: other), leavesWorktree: false))
        }
        #expect(try disk.contents(project) == before && !isPresent(disk.base + "/new"))

        // Also by one whose folder has a path that nobody can use.
        let path = "/" + String(repeating: "a", count: GitCommand.pathLimit) + "/.git\n"
        try path.write(toFile: project + "/.git/worktrees/other/gitdir", atomically: true, encoding: .utf8)
        #expect(await disk.make(project, .new(branch: "Nova", from: .branch("main")), at: disk.base + "/new")
            == .failed(.branchInUse(folder: nil), leavesWorktree: false))
        guard case .created = await disk.make(project, .new(branch: "livre", from: .branch("main")), at: disk.base + "/new")
        else { throw NexoError.invalidResponse }
    }

    /// Such a repository is in the list without its branch.
    @Test func `a branch without a commit is in use also when the repository says it has no files`() async throws {
        let disk = try Disk(), project = try await disk.project(), other = disk.base + "/other"
        try await disk.run(project, "worktree", "add", "--detach", other)
        try await disk.run(project, "symbolic-ref", "HEAD", "refs/heads/nova")
        for (isBare, from, folder) in [(false, other, project), (true, project, project), (true, other, nil)] {
            try await disk.run(project, "config", "core.bare", String(isBare))
            let before = try disk.contents(project)
            for name in ["nova", "Nova"] {
                #expect(await disk.make(from, .new(branch: name, from: .branch("main")), at: disk.base + "/new")
                    == .failed(.branchInUse(folder: folder), leavesWorktree: false))
            }
            #expect(try disk.contents(project) == before && !isPresent(disk.base + "/new"))
        }
        guard case .created = await disk.make(project, .new(branch: "livre", from: .branch("main")), at: disk.base + "/new")
        else { throw NexoError.invalidResponse }
    }

    /// The two ways of writing the same letter, each one the name of another branch for Git.
    @Test(arguments: ["feat/n\u{E3}o", "feat/na\u{303}o"])
    func `a name with an accent is the branch it says, or is refused with nothing changed`(name: String) async throws {
        let disk = try Disk(), project = try await disk.project()
        // By the scalars: in a text, Swift may not find the accent apart from its letter.
        let isComposed = !name.unicodeScalars.contains("\u{303}"), other = isComposed ? "feat/na\u{303}o" : "feat/n\u{E3}o"
        try #require(!name.utf8.elementsEqual(other.utf8))
        /// On a Mac, not every way to write a name may get to Git.
        func expect(_ outcome: WorktreeOutcome, _ place: String, _ commit: String, _ before: [String: Data]) throws {
            guard case .created(let made) = outcome else {
                #expect(!isComposed && outcome != .failed(.other, leavesWorktree: true), "\(outcome)")
                #expect(try disk.contents(project) == before && !isPresent(place))
                return
            }
            #expect(made.commit == commit && made.branch?.utf8.elementsEqual(name.utf8) == true)
            let head = LocalGit.content(of: project + "/.git/worktrees/\((place as NSString).lastPathComponent)/HEAD")
            #expect(head?.utf8.elementsEqual("ref: refs/heads/\(name)".utf8) == true)
        }
        let commit = try await disk.run(project, "rev-parse", "main")
        var before = try disk.contents(project)
        let new = WorktreePlan.Start.new(branch: name, from: .branch("main"))
        try expect(await disk.make(project, new, at: disk.base + "/new"), disk.base + "/new", commit, before)

        // By hand, so that the bytes are these. The other one has another commit.
        let next = try await disk.project("next")
        let last = try await disk.run(next, "rev-parse", "main"), first = try await disk.run(next, "rev-parse", "main~1")
        let start = WorktreePlan.Start.existing(branch: name)
        for hasOther in [false, true] {
            let lines = ["\(first) refs/heads/\(name)\n"] + (hasOther ? ["\(last) refs/heads/\(other)\n"] : [])
            try ("# pack-refs with: peeled fully-peeled \n" + lines.joined())
                .write(toFile: next + "/.git/packed-refs", atomically: true, encoding: .utf8)
            before = try disk.contents(next)
            let place = disk.base + "/existing-\(hasOther)", outcome = await disk.make(next, start, at: place)
            if case .created(let made) = outcome {
                #expect(made.commit == first && made.branch?.utf8.elementsEqual(name.utf8) == true)
                let head = LocalGit.content(of: next + "/.git/worktrees/existing-\(hasOther)/HEAD")
                #expect(head?.utf8.elementsEqual("ref: refs/heads/\(name)".utf8) == true)
                try await disk.run(next, "worktree", "remove", "--force", place)
            } else {
                #expect(!isComposed && outcome == .failed(.other, leavesWorktree: false))
                #expect(try disk.contents(next) == before && !isPresent(place))
            }
        }
    }

    /// As when the disk takes the file of `Feat` for `feat`, or when an accent changes on the way.
    @Test func `a branch that is another one for Git is refused before anything is made`() async throws {
        let disk = try Disk(), project = try await disk.project()
        try await disk.run(project, "branch", "livre", "main~1")
        let before = try disk.contents(project), wrong = try await disk.run(project, "rev-parse", "main")
        let git = try disk.git(at: "rev-parse --verify --quiet refs/heads/livre", "echo \(wrong); exit 0")
        #expect(await disk.make(project, .existing(branch: "livre"), at: disk.base + "/new", git: git)
            == .failed(.other, leavesWorktree: false))
        let changing = try disk.git(at: "check-ref-format", "echo outra; exit 0")
        for (start, problem) in [
            (.existing(branch: "livre"), .other), (.new(branch: "nova", from: .branch("main")), .invalidName),
        ] as [(WorktreePlan.Start, WorktreeProblem)] {
            #expect(await disk.make(project, start, at: disk.base + "/new", git: changing) == .failed(problem, leavesWorktree: false))
        }
        #expect(try disk.contents(project) == before && !isPresent(disk.base + "/new"))
    }

    @Test func `a folder that is taken, hidden behind a link, in the repository or closed is refused`() async throws {
        let disk = try Disk(), project = try await disk.project(), files = FileManager.default
        let full = try disk.folder("full"), empty = try disk.folder("empty")
        try Data().write(to: URL(filePath: full + "/.hidden"))
        try Data().write(to: URL(filePath: disk.base + "/file"))
        try files.createSymbolicLink(atPath: disk.base + "/link", withDestinationPath: empty)
        try files.createSymbolicLink(atPath: disk.base + "/broken", withDestinationPath: disk.base + "/absent")
        try files.createSymbolicLink(atPath: disk.base + "/inside", withDestinationPath: project + "/.git")
        try await disk.run(project, "worktree", "add", "-b", "gone", disk.base + "/gone")
        try files.removeItem(atPath: disk.base + "/gone")
        _ = try disk.folder("closed")
        try #require(chmod(disk.base + "/closed", 0o500) == 0)
        let before = try disk.contents(project)
        for (folder, problem) in [
            ("relative/a", .folderInvalid), ("~/a", .folderInvalid), ("/", .folderInvalid), ("", .folderInvalid),
            (disk.base + "/a/../b", .folderInvalid), (disk.base + "/a\nb", .folderInvalid),
            (disk.base + "/" + String(repeating: "a/", count: 600), .folderInvalid),
            (disk.base + "/link", .folderInvalid), (disk.base + "/link/", .folderInvalid), (disk.base + "/broken/a", .folderInvalid),
            (disk.base + "/file/a", .folderInvalid), (project + "/.git/a", .folderInvalid), (project + "/.git/worktrees/a", .folderInvalid),
            (disk.base + "/inside/a", .folderInvalid), (disk.base + "/new/.GIT/a", .folderInvalid),
            // A mark after a bar makes one character with it, and for the disk it is still a bar.
            (disk.base + "/new/.git/\u{301}a", .folderInvalid), (disk.base + "/new/../\u{301}a", .folderInvalid),
            (full, .folderOccupied), (disk.base + "/file", .folderOccupied), (project, .folderOccupied),
            (disk.base + "/gone", .folderOccupied), (disk.base + "/closed/a", .folderDenied),
        ] as [(String, WorktreeProblem)] {
            let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: folder)
            #expect(outcome == .failed(problem, leavesWorktree: false), "\(folder.suffix(40).debugDescription)")
        }
        #expect(try files.contentsOfDirectory(atPath: empty).isEmpty)
        #expect(try disk.contents(project) == before)
        // Through a link above it, the folder is the real one.
        try files.createSymbolicLink(atPath: disk.base + "/way", withDestinationPath: empty)
        guard case .created(let made) = await disk.make(
            project, .new(branch: "nova", from: .branch("main")), at: disk.base + "/way/a"
        ) else { throw NexoError.invalidResponse }
        #expect(made.path == empty + "/a")
    }

    /// Where Git keeps the repository has any name, and is not always inside the project.
    @Test func `a repository kept somewhere else takes no worktree inside`() async throws {
        let disk = try Disk(), folder = try disk.folder("module"), kept = disk.base + "/kept"
        try await disk.run(folder, "init", "-b", "main", "--separate-git-dir", kept)
        try await disk.run(folder, "commit", "--allow-empty", "-m", "first")
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        #expect(await disk.make(folder, start, at: kept + "/worktrees/a") == .failed(.folderInvalid, leavesWorktree: false))
        guard case .created = await disk.make(folder, start, at: disk.base + "/a") else { throw NexoError.invalidResponse }
    }

    /// Git goes on to the folders above when a `.git` is not a repository for it.
    @Test func `a repository that is another one for Git gets nothing`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let inside = try disk.folder("app/inside"), start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        _ = try disk.folder("app/inside/.git")
        let before = try disk.contents(project)
        #expect(await disk.make(inside, start, at: place) == .failed(.other, leavesWorktree: false))
        for question in ["--absolute-git-dir", "--git-common-dir"] {
            let git = try disk.git(at: question, "echo '\(disk.base)'; exit 0")
            #expect(await disk.make(project, start, at: place, git: git) == .failed(.other, leavesWorktree: false))
        }
        #expect(try disk.contents(project) == before && !isPresent(place))
    }

    @Test func `without a repository, a commit or a Git there is nothing to make`() async throws {
        let disk = try Disk(), (empty, _) = try await disk.repository("empty", commits: 0), plain = try disk.folder("plain")
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        #expect(await disk.make(empty, start, at: disk.base + "/new") == .failed(.branchMissing, leavesWorktree: false))
        for project in [plain, disk.base + "/absent", "relative"] {
            #expect(await disk.make(project, start, at: disk.base + "/new") == .failed(.other, leavesWorktree: false))
        }
        let maker = WorktreeMaker(git: nil), plan = WorktreePlan(project: empty, start: start, folder: disk.base + "/new")
        #expect(await maker.create(plan) == .failed(.other, leavesWorktree: false))
        #expect(await maker.check(plan).problem == .other)
        #expect(await maker.branches(of: empty) == .unreadable)
        #expect(!isPresent(disk.base + "/new"))
    }

    @Test func `a repository without some of its files is refused before anything is made`() async throws {
        let disk = try Disk(), project = try await disk.project(), before = try await disk.branches(project)
        let blob = try await disk.run(project, "rev-parse", "HEAD:a.txt")
        try FileManager.default.removeItem(atPath: project + "/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: disk.base + "/new")
        #expect(outcome == .failed(.filesMissing, leavesWorktree: false))
        #expect(!isPresent(disk.base + "/new"))
        #expect(try await disk.branches(project) == before)
    }

    // MARK: What goes wrong on the way

    /// The start of what `git worktree add` did, for the tests where the rest does not come.
    private func expectUnfinished(_ disk: Disk, _ project: String, _ place: String) async {
        let left = await disk.worktrees(project).first { $0.path == place }
        #expect(left?.creation == .unfinished && left?.folder == .ready && left?.branch == "nova")
        #expect(LocalGit.content(of: project + "/.git/worktrees/new/locked") == WorktreeCreation.lockReason)
    }

    @Test func `a repository in use says so, before and after the worktree is there`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main")), lock = project + "/.git/refs/heads/nova.lock"
        try Data().write(to: URL(filePath: lock))
        #expect(await disk.make(project, start, at: place) == .failed(.gitBusy, leavesWorktree: false))
        #expect(!isPresent(place) && isPresent(lock))
        try FileManager.default.removeItem(atPath: lock)

        let late = try disk.git(at: Disk.filling, ": > '\(project)/.git/worktrees/new/index.lock'")
        #expect(await disk.make(project, start, at: place, git: late) == .failed(.gitBusy, leavesWorktree: true))
        #expect(isPresent(project + "/.git/worktrees/new/index.lock"))
        await expectUnfinished(disk, project, place)
    }

    @Test func `with a full disk nothing that was made is taken away`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new", before = try disk.files(project)
        let git = try disk.git(at: Disk.filling, """
        echo part > '\(place)/a.txt'
        echo "error: unable to write file src/b c.txt" >&2
        exit 128
        """)
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.noSpace, leavesWorktree: true))
        #expect(try disk.files(place) == ["a.txt": "100000 part\n"])
        await expectUnfinished(disk, project, place)
        #expect(try disk.files(project) == before)
        // To try again, somebody has to look at it first.
        #expect(await disk.make(project, .existing(branch: "nova"), at: place) == .failed(.branchInUse(folder: place), leavesWorktree: false))
        #expect(await disk.make(project, .new(branch: "outra", from: .branch("main")), at: place)
            == .failed(.folderOccupied, leavesWorktree: false))
    }

    @Test(arguments: [
        ("fatal: could not write to 'x': No space left on device", .noSpace),
        ("fatal: sha1 file 'x/index.lock' write error. Out of diskspace", .noSpace),
        ("error: unable to write file d/999\nfatal: Could not reset index file to revision 'HEAD'.", .noSpace),
        ("fatal: cannot update ref 'refs/heads/c': couldn't write 'x/refs/heads/c.lock'", .noSpace),
        ("fatal: cannot lock ref 'refs/heads/a': Unable to create 'x/a.lock': File exists.\n\nAnother git process", .busy),
        ("fatal: could not create leading directories of 'x/.git': Permission denied", .denied),
        ("fatal: cannot lock ref 'refs/heads/feat/x': 'refs/heads/feat' exists; cannot create 'refs/heads/feat/x'", nil),
        ("", nil),
    ] as [(String, GitCommand.Complaint?)])
    func `what Git complains about is told by its words`(words: String, complaint: GitCommand.Complaint?) {
        #expect(GitCommand.complaint(Data(words.utf8)) == complaint)
    }

    @Test func `a link that takes the place of the folder gets no file`() async throws {
        let disk = try Disk(), project = try await disk.project(), outside = try disk.folder("outside")
        let above = disk.base + "/above", place = disk.base + "/place"
        for (branch, folder, swap) in [
            ("a", above + "/new", "mv '\(above)' '\(disk.base)/moved'; ln -s '\(disk.base)/moved' '\(above)'"),
            ("b", place, "mv '\(place)' '\(disk.base)/moved-too'; ln -s '\(outside)' '\(place)'"),
        ] {
            let git = try disk.git(at: "worktree add", "git \"$@\" || exit 1\n\(swap)\nexit 0")
            let outcome = await disk.make(project, .new(branch: branch, from: .branch("main")), at: folder, git: git)
            guard case .failed(.other, _) = outcome else {
                Issue.record("made through a link: \(branch)")
                continue
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.base + "/moved/new") == [".git"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.base + "/moved-too") == [".git"])
    }

    /// Right after Git looked at what is there for the last time before the files.
    private func afterLook(_ disk: Disk, _ place: String, _ text: String) throws -> GitCommand {
        try disk.git(at: "--work-tree \(place) config", "git \"$@\" || exit 1\n\(text)\nexit 0")
    }

    /// To another worktree, and to an empty folder, where nothing would be in the way of the files.
    @Test(arguments: [true, false])
    func `a link that comes after the look leads the files nowhere`(isWorktree: Bool) async throws {
        let disk = try Disk(), project = try await disk.project(), other = try disk.folder("other"), place = disk.base + "/new"
        if isWorktree {
            try await disk.run(project, "worktree", "add", "-b", "outra", other)
            try "mine\n".write(toFile: other + "/a.txt", atomically: true, encoding: .utf8)
        }
        let before = try disk.files(other)
        let git = try afterLook(disk, place, "mv '\(place)' '\(disk.base)/moved'; ln -s '\(other)' '\(place)'")
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: true))
        #expect(try disk.files(other) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.base + "/moved") == [".git"])
        #expect(await disk.worktrees(project).first { $0.path == place }?.creation == .unfinished)
    }

    /// Each one is something in the place of a file or of a folder of the branch.
    @Test(arguments: [
        "echo mine > a.txt", "echo a > a.txt", "mkdir src; echo mine > src/x.log", "mkdir a.txt; echo mine > a.txt/x", "echo mine > src",
        "ln -s ../outside src", "ln -s ../outside/file a.txt",
    ])
    func `what comes to the folder before the files stays as it is, and so does everything else`(text: String) async throws {
        let disk = try Disk(), project = try await disk.project(), outside = try disk.folder("outside"), place = disk.base + "/new"
        try "outside\n".write(toFile: outside + "/file", atomically: true, encoding: .utf8)
        // One that Git would take as of no value.
        try "*.log\n".write(toFile: project + "/.gitignore", atomically: true, encoding: .utf8)
        try "log\n".write(toFile: project + "/src/x.log", atomically: true, encoding: .utf8)
        try await disk.run(project, "add", "-f", ".gitignore", "src/x.log")
        try await disk.run(project, "commit", "-m", "log")
        let model = try disk.folder("model")
        _ = try await runToEnd("/bin/sh", ["-c", "cd \"$1\" && \(text)", "sh", model])
        try #require(try !disk.files(model).isEmpty)
        for git in [
            try disk.git(at: "worktree add", "git \"$@\" || exit 1\ncd '\(place)' && \(text)\nexit 0"),
            try disk.git(at: Disk.filling, "cd '\(place)' && \(text)"),
        ] {
            let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
            #expect(outcome == .failed(.other, leavesWorktree: true))
            #expect(try disk.files(place) == disk.files(model))
            #expect(try disk.files(outside) == ["file": "100000 outside\n"])
            await expectUnfinished(disk, project, place)
            try await disk.run(project, "worktree", "remove", "--force", "--force", place)
            try await disk.run(project, "branch", "-D", "nova")
        }
    }

    /// With the files in the index, Git would take them for its own, and write over them.
    @Test(arguments: ["echo mine > a.txt; git add a.txt", "git read-tree HEAD", "echo mine > new.txt"])
    func `a worktree where somebody already works is not filled`(text: String) async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let git = try disk.git(at: "worktree add", """
        git "$@" || exit 1
        cd '\(place)' && \(text)
        cp '\(project)/.git/worktrees/new/index' '\(disk.base)/index' 2>/dev/null
        exit 0
        """)
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: true))
        #expect(try disk.files(place).values.allSatisfy { $0 == "100000 mine\n" })
        #expect(try disk.files(place).isEmpty == !text.contains("mine"))
        let files = FileManager.default
        #expect(files.contents(atPath: project + "/.git/worktrees/new/index") == files.contents(atPath: disk.base + "/index"))
        await expectUnfinished(disk, project, place)
    }

    @Test(arguments: ["symbolic-ref HEAD refs/heads/outra", "update-ref refs/heads/nova main~1"])
    func `a worktree that changed while its files came is not given as the one that was asked`(change: String) async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        try await disk.run(project, "branch", "outra")
        let git = try disk.git(at: Disk.filling, "git \"$@\" || exit 1\ngit -C '\(place)' \(change)\nexit 0")
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: true))
        #expect(try disk.files(place) == disk.files(project))
        #expect(LocalGit.content(of: project + "/.git/worktrees/new/locked") == WorktreeCreation.lockReason)
    }

    @Test func `the lock of somebody else stays, and the worktree is whole`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let lock = project + "/.git/worktrees/new/locked"
        let git = try disk.git(at: Disk.filling, "git \"$@\" || exit 1\necho 'on another disk' > '\(lock)'\nexit 0")
        guard case .created(let made) = await disk.make(
            project, .new(branch: "nova", from: .branch("main")), at: place, git: git
        ) else { throw NexoError.invalidResponse }
        #expect(LocalGit.content(of: lock) == "on another disk")
        #expect(await disk.worktrees(project).last == made)
        #expect(try disk.files(place) == disk.files(project))
    }

    @Test func `another worktree that takes the place at the end keeps its lock`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new", record = project + "/.git/worktrees/new"
        let git = try disk.git(at: Disk.filling, """
        git "$@" || exit 1
        git -C '\(project)' worktree remove --force --force '\(place)' || exit 1
        git -C '\(project)' worktree add --lock --reason '\(WorktreeCreation.lockReason)' -b outra '\(place)' || exit 1
        exit 0
        """)
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: true))
        #expect(LocalGit.content(of: record + "/locked") == WorktreeCreation.lockReason)
    }

    @Test(arguments: [true, false])
    func `a failure says what is in the list, also when only the end went wrong`(isUnlocked: Bool) async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let git = try disk.git(at: "worktree unlock", isUnlocked ? "git \"$@\"; exit 1" : "exit 1")
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: !isUnlocked))
        #expect(await disk.worktrees(project).last?.creation == (isUnlocked ? .done : .unfinished))
    }

    @Test func `one that Git itself did not finish is told the same way by the failure and by the list`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let git = try disk.git(at: "worktree add", "git \"$@\"; echo ' initializing ' > '\(project)/.git/worktrees/new/locked'; exit 1")
        let outcome = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place, git: git)
        #expect(outcome == .failed(.other, leavesWorktree: true))
        #expect(await disk.worktrees(project).last?.creation == .unfinished)
    }

    /// Git may write a path from the record, and the folder may be gone.
    @Test func `what a failure leaves is told by the record`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        try await disk.run(project, "worktree", "add", "--no-checkout", "--lock", "-b", "nova", place)
        let record = project + "/.git/worktrees/new", records = try #require(WorktreeRecords(top: project))
        for path in [place + "/.git", "../../../../new/.git"] {
            try (path + "\n").write(toFile: record + "/gitdir", atomically: true, encoding: .utf8)
            try "mine\n".write(toFile: record + "/locked", atomically: true, encoding: .utf8)
            #expect(records.isLocked(place, for: ["other", "mine"]) && !records.isLocked(place, for: ["other"]))
            #expect(!records.isLocked(disk.base + "/ne", for: ["mine"]) && !records.isLocked(project, for: ["mine"]))
        }
        try FileManager.default.removeItem(atPath: place)
        #expect(records.isLocked(place, for: ["mine"]))
    }

    /// What a terminal keeps of its worktree does not take it to the next one in the same folder.
    @Test func `a worktree made where another one was is not that one`() async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let reader = WorktreeReader(git: nil, timeout: .seconds(60))
        var claims: [WorktreeClaim] = []
        for _ in 0..<2 {
            guard case .created(let made) = await disk.make(project, .new(branch: "nova", from: .branch("main")), at: place)
            else { throw NexoError.invalidResponse }
            claims.append(WorktreeClaim(project: project, identity: made.identity))
            #expect(await reader.isStill(place, claims[claims.count - 1]))
            #expect(await disk.worktrees(project).last?.identity == made.identity)
            guard claims.count == 1 else { break }
            try await disk.run(project, "worktree", "remove", "--force", place)
            try await disk.run(project, "branch", "-D", "nova")
        }
        #expect(await !reader.isStill(place, claims[0]))
    }

    // MARK: More than one

    /// The first one waits right before Git makes its folder, so nothing on the disk tells the others.
    @Test func `one folder is not given to two, and neither is one inside another`() async throws {
        let disk = try Disk(), project = try await disk.project(), other = try await disk.project("other")
        let release = disk.base + "/release", note = disk.base + "/note", place = disk.base + "/trees/Nova"
        let git = try disk.git(at: "worktree add", """
        case "$2" in */app) echo $$ > '\(note)'; while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done;; esac
        """)
        let maker = WorktreeMaker(git: git, limits: patient)
        @Sendable func create(_ project: String, _ branch: String, _ folder: String) async -> WorktreeOutcome {
            await maker.create(WorktreePlan(project: project, start: .new(branch: branch, from: .branch("main")), folder: folder))
        }
        let first = Task { await create(project, "nova", place) }
        _ = try await pid(note)
        for folder in [place, disk.base + "/trees/nova", disk.base + "/trees", place + "/a/b"] {
            #expect(await create(other, "nova", folder) == .failed(.folderOccupied, leavesWorktree: false), "\(folder)")
        }
        #expect(maker.folders == [place] && !isPresent(disk.base + "/trees"))
        #expect(try await disk.branches(other) == ["main"])
        guard case .created = await create(other, "nova", place + "s") else { throw NexoError.invalidResponse }
        try Data().write(to: URL(filePath: release))
        guard case .created = await first.value else { throw NexoError.invalidResponse }
        #expect(maker.folders.isEmpty && !maker.isWorking)
        #expect(try disk.files(place) == disk.files(project))
    }

    @Test func `two projects of the same repository make one at a time`() async throws {
        let disk = try Disk(), project = try await disk.project(), linked = disk.base + "/linked", release = disk.base + "/release"
        try await disk.run(project, "worktree", "add", "-b", "linked", linked)
        let (git, note) = try hold(disk, "while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done")
        let maker = WorktreeMaker(git: git, limits: patient), base = disk.base
        @Sendable func create(_ project: String, _ branch: String) async -> WorktreeOutcome {
            await maker.create(WorktreePlan(
                project: project, start: .new(branch: branch, from: .branch("main")), folder: base + "/" + branch
            ))
        }
        let first = Task { await create(project, "um") }
        _ = try await pid(note)
        #expect(await create(linked, "dois") == .failed(.gitBusy, leavesWorktree: false))
        try Data().write(to: URL(filePath: release))
        guard case .created = await first.value, case .created = await create(linked, "dois") else { throw NexoError.invalidResponse }
    }

    /// `hold` runs in the place of the command that writes the files, after the number of the process is in the note. With
    /// that, what comes in `before` is already done.
    private func hold(_ disk: Disk, before: String = "", _ hold: String) throws -> (git: GitCommand, note: String) {
        let note = disk.base + "/started-\(UUID().uuidString.prefix(8))"
        return (try disk.git(at: Disk.filling, "\(before)\necho $$ >> '\(note)'\n\(hold)"), note)
    }

    private func pid(_ note: String) async throws -> pid_t {
        func read() -> pid_t? {
            (try? String(contentsOfFile: note, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .newlines)) }
        }
        try #require(await waitUntil { read() != nil })
        return try #require(read())
    }

    /// The last one says that it has nothing else to say long before it ends.
    @Test(arguments: [
        ("", "exec /bin/sleep 600"), ("trap '' INT TERM", "while :; do /bin/sleep 1; done"),
        ("exec >&- 2>&-", "exec /bin/sleep 600"),
    ])
    func `stopping in the middle leaves no process, and the worktree says it is not whole`(
        before: String, text: String
    ) async throws {
        let disk = try Disk(), project = try await disk.project(), place = disk.base + "/new"
        let (git, note) = try hold(disk, before: before, text), maker = WorktreeMaker(git: git, limits: patient)
        let plan = WorktreePlan(project: project, start: .new(branch: "nova", from: .branch("main")), folder: place)
        let making = Task { await maker.create(plan) }
        let process = try await pid(note)
        #expect(maker.isWorking && maker.folders == [place])
        maker.stop()
        #expect(await making.value == .failed(.interrupted, leavesWorktree: true))
        #expect(await waitUntil { kill(process, 0) != 0 })
        #expect(!maker.isWorking && maker.folders.isEmpty)
        await expectUnfinished(disk, project, place)
        // Nothing else starts.
        #expect(await maker.create(plan) == .failed(.interrupted, leavesWorktree: false))
        #expect(await maker.check(plan).problem == .interrupted)
    }

    /// After an answer nothing gets a signal: by then the number may be of something else.
    @Test(arguments: ["git \"$@\"; exit $?", "exec /bin/sleep 600", "exec >&- 2>&-; exec /bin/sleep 600"])
    func `what Git started ends with it when it is stopped, and is left alone when it is done`(text: String) async throws {
        let disk = try Disk(), project = try await disk.project(), started = disk.base + "/child"
        let child = try disk.script("child.sh", """
        trap '' INT TERM
        echo $$ > '\(started)'
        while [ -e '\(started)' ]; do /bin/sleep 1; done
        """)
        let (git, note) = try hold(disk, before: """
        '\(child)' > /dev/null 2>&1 < /dev/null &
        while [ ! -s '\(started)' ]; do /bin/sleep 0.05; done
        """, text)
        let maker = WorktreeMaker(git: git, limits: patient), start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        let making = Task { await maker.create(WorktreePlan(project: project, start: start, folder: disk.base + "/new")) }
        _ = try await pid(note)
        let left = try await pid(started)
        if text.contains("sleep") {
            maker.stop()
            #expect(await making.value == .failed(.interrupted, leavesWorktree: true))
        } else {
            guard case .created = await making.value else { throw NexoError.invalidResponse }
            #expect(await !waitUntil(.milliseconds(300)) { kill(left, 0) != 0 })
            try FileManager.default.removeItem(atPath: started)
        }
        #expect(await waitUntil { kill(left, 0) != 0 })
    }

    /// The service ignores the usual way to ask, and what it starts does too.
    @Test func `Git is asked to stop in a way it hears`() async throws {
        let disk = try Disk(), project = try await disk.project(), heard = disk.base + "/heard"
        let (git, note) = try hold(
            disk, before: "trap '' TERM; trap \"echo yes > '\(heard)'; exit 1\" INT", "while :; do /bin/sleep 0.1; done"
        )
        let maker = WorktreeMaker(git: git, limits: patient)
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        let making = Task { await maker.create(WorktreePlan(project: project, start: start, folder: disk.base + "/new")) }
        _ = try await pid(note)
        maker.stop()
        #expect(await making.value == .failed(.interrupted, leavesWorktree: true))
        #expect(isPresent(heard))
    }

    @Test func `files that take too long end, with nothing left running`() async throws {
        let disk = try Disk(), project = try await disk.project(), (git, note) = try hold(disk, "exec /bin/sleep 600")
        var limits = patient
        limits.files = .seconds(2)
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main"))
        let outcome = await disk.make(project, start, at: disk.base + "/new", git: git, limits: limits)
        #expect(outcome == .failed(.tooSlow, leavesWorktree: true))
        await expectUnfinished(disk, project, disk.base + "/new")
        // On a busy machine the time may pass before it starts.
        if isPresent(note) {
            let process = try await pid(note)
            #expect(await waitUntil { kill(process, 0) != 0 })
        }
    }

    // MARK: In the service

    @Test func `the branches come with the worktree of each one, the newest first`() async throws {
        let disk = try Disk(), project = try await disk.project(), maker = WorktreeMaker(git: disk.git)
        for name in ["feat/a", "feat/b"] { try await disk.run(project, "branch", name) }
        try await disk.run(project, "worktree", "add", "-b", "usada", disk.base + "/usada")
        try await disk.run(project, "symbolic-ref", "refs/heads/apelido", "refs/heads/feat/a")
        guard case .branches(let list, false) = await maker.branches(of: project) else { throw NexoError.invalidResponse }
        #expect(Set(list.map(\.name)) == ["main", "feat/a", "feat/b", "usada"] && list.count == 4)
        #expect(list.filter { $0.worktree != nil }.map(\.name).sorted() == ["main", "usada"])
        #expect(list.first { $0.name == "usada" }?.worktree == disk.base + "/usada")
        #expect(list.allSatisfy { $0.isInUse == ($0.worktree != nil) })
        let (empty, _) = try await disk.repository("empty", commits: 0)
        #expect(await maker.branches(of: empty) == .branches([], isTruncated: false))
        let plain = try disk.folder("plain")
        #expect(await maker.branches(of: plain) == .unreadable)
    }

    @Test func `too many branches are cut, and it says so`() async throws {
        let disk = try Disk(), project = try await disk.project(), output = disk.base + "/output"
        let commit = String(repeating: "0a", count: 20)
        try (0..<2001).map { "refs/heads/b\($0)\0\(commit)\0\0\0\n" }.joined()
            .write(toFile: output, atomically: true, encoding: .utf8)
        let maker = WorktreeMaker(git: try disk.git(at: "for-each-ref", "exec /bin/cat '\(output)'"))
        guard case .branches(let list, true) = await maker.branches(of: project) else { throw NexoError.invalidResponse }
        #expect(list.count == 2000 && list.first?.name == "b0" && list.last?.name == "b1999")
    }

    /// Everything comes from the repository, and the answer still has to fit in one frame.
    @Test func `long names and folders are cut by their size, and it says so`() async throws {
        let disk = try Disk(), project = try await disk.project(), output = disk.base + "/output"
        let commit = String(repeating: "0a", count: 20), git = try disk.git(at: "for-each-ref", "exec /bin/cat '\(output)'")
        let maker = WorktreeMaker(git: git)
        func branches(_ name: String, _ folder: String) async throws -> (list: [Branch], isTruncated: Bool) {
            try (0..<2000).map { "refs/heads/\($0)\(name)\0\(commit)\0\0\(folder)\0\n" }.joined()
                .write(toFile: output, atomically: true, encoding: .utf8)
            let report = await maker.branches(of: project)
            guard case .branches(let list, let isTruncated) = report else { throw NexoError.invalidResponse }
            #expect(try JSONEncoder().encode(report).count < Frame.serviceToWindowLimit * 3 / 4)
            return (list, isTruncated)
        }
        // The worst that a folder can be in the answer.
        let long = try await branches("x", "/" + String(repeating: "/\"", count: 511))
        #expect(long.isTruncated && long.list.count > 1500 && long.list.allSatisfy { $0.worktree != nil })
        let marks = try await branches("a" + String(repeating: "\u{301}", count: 2000), "")
        #expect(marks.isTruncated && marks.list.count > 400)
        // One that cannot be used takes no room, and no branch away.
        let bad = try await branches("x", "/" + String(repeating: "\u{1}", count: 700))
        #expect(!bad.isTruncated && bad.list.count == 2000 && bad.list.allSatisfy { $0.isInUse && $0.worktree == nil })
        let start = WorktreePlan.Start.existing(branch: "0x")
        let outcome = await disk.make(project, start, at: disk.base + "/new", git: git)
        #expect(outcome == .failed(.branchInUse(folder: nil), leavesWorktree: false))
    }

    @Test(arguments: ["relative", "/a\nb", "/a\u{1B}b", "/a\u{85}b", "/" + String(repeating: "a", count: 1024)])
    func `a branch in a folder that cannot be used is still in use`(folder: String) throws {
        let commit = String(repeating: "0a", count: 20)
        let records = try #require(GitCommand.parseBranches(Data("refs/heads/a\0\(commit)\0\0\(folder)\0\n".utf8)))
        #expect(records == [BranchRecord(name: "a", commit: commit, isInUse: true, worktree: nil, isUsable: true)])
    }

    @Test func `of the branches, only what comes back the same is offered`() throws {
        let commit = String(repeating: "0a", count: 20)
        func line(_ name: String, _ symbolic: String = "", _ folder: String = "") -> Data {
            Data("refs/heads/\(name)\0\(commit)\0\(symbolic)\0\(folder)\0\n".utf8)
        }
        let hidden = "a\u{202E}b", long = String(repeating: "x", count: 256)
        let broken = Data("refs/heads/".utf8) + Data([0xFF]) + Data("\0\(commit)\0\0\0\n".utf8)
        let data = line("main", "", "/a b") + line(hidden) + line(long) + line("alias", "refs/heads/main") + broken + line("-x")
        let records = try #require(GitCommand.parseBranches(data))
        #expect(records.map(\.isUsable) == [true, false, false, false, false, true])
        #expect(records[0] == BranchRecord(name: "main", commit: commit, isInUse: true, worktree: "/a b", isUsable: true))
        let raw = Data("refs/heads/a\0\(commit)\0\0/".utf8) + Data([0xFF]) + Data("\0\n".utf8)
        #expect(GitCommand.parseBranches(raw) == [BranchRecord(name: "a", commit: commit, isInUse: true, isUsable: true)])
        // They still take their names.
        #expect(WorktreeCreation.conflict(of: hidden, with: records) == .branchExists)
        let large = BranchRecord(name: "a/b" + String(repeating: "\u{301}", count: 10_000), commit: commit, isUsable: false)
        guard case .nameConflict(let shown) = WorktreeCreation.conflict(of: "a", with: [large]) else { throw NexoError.invalidResponse }
        #expect(shown.hasPrefix("a/") && shown.unicodeScalars.count == 255)
        #expect(GitCommand.parseBranches(Data()) == [])
        #expect(GitCommand.parseBranches(data.dropLast(3)) == nil && GitCommand.parseBranches(Data("fatal".utf8 + [0, 0, 0, 0])) == nil)
        // A mark after a bar is the name of another file.
        #expect(WorktreeCreation.conflict(of: "a", with: [BranchRecord(name: "a/\u{301}b", commit: commit, isUsable: true)]) != nil)
        // Two that Swift takes as the same one.
        #expect(!BranchRecord(name: "\u{E9}", commit: commit, isUsable: true).isNamed("e\u{301}"))
    }

    private func core(_ maker: WorktreeMaker, _ disk: Disk, _ factory: Factory, onFinish: @escaping @Sendable () -> Void = {}) -> ServiceCore {
        let reader = WorktreeReader(git: disk.git, timeout: .seconds(60))
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .milliseconds(100), onFinish: onFinish,
            power: FakePower(), opener: { _, _, _, queue throws(NexoError) in factory.create(queue) },
            inspectFolder: { folder, _ in .ready(path: folder, git: .none) }, readWorktrees: { await reader.read($0) }, maker: maker
        )
    }

    @Test func `one repository makes one at a time, and the terminals and the other repositories go on`() async throws {
        let disk = try Disk(), project = try await disk.project(), other = try await disk.project("other"), release = disk.base + "/release"
        let (git, note) = try hold(disk, """
        case "$2" in */new) while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done;; esac
        """)
        let factory = Factory(), (client, _) = try window(core(WorktreeMaker(git: git, limits: patient), disk, factory))
        let id = try await open(client).id, base = disk.base
        @Sendable func create(_ project: String, _ branch: String, _ folder: String) async throws -> WorktreeOutcome {
            try await client.request(.createWorktree(WorktreePlan(
                project: project, start: .new(branch: branch, from: .branch("main")), folder: base + "/" + folder
            )), as: WorktreeOutcome.self)
        }
        let first = Task { try await create(project, "nova", "new") }
        _ = try await pid(note)
        #expect(try await create(project, "segunda", "second") == .failed(.gitBusy, leavesWorktree: false))
        guard case .created = try await create(other, "nova", "elsewhere") else { throw NexoError.invalidResponse }
        client.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { factory.created[0].typed == "echo ok" })
        func state() async throws -> Worktree.Creation? {
            guard case .repository(let list, _) = try await client.request(.worktrees(folder: project), as: WorktreeReport.self)
            else { return nil }
            return list.first { $0.path == disk.base + "/new" }?.creation
        }
        #expect(try await state() == .underway)
        try Data().write(to: URL(filePath: release))
        guard case .created = try await first.value else { throw NexoError.invalidResponse }
        #expect(try await state() == .done)
        #expect(try await disk.branches(project) == ["main", "nova"])
        // It is free again.
        guard case .created = try await create(project, "segunda", "second") else { throw NexoError.invalidResponse }
    }

    @Test func `a window that leaves does not stop it, and the service only exits after it is whole`() async throws {
        let disk = try Disk(), project = try await disk.project(), release = disk.base + "/release", finished = Flag()
        let (git, note) = try hold(disk, "while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done")
        let core = core(WorktreeMaker(git: git, limits: patient), disk, Factory()) { finished.set() }
        let (client, serving) = try windowToClose(core)
        let plan = WorktreePlan(project: project, start: .new(branch: "nova", from: .branch("main")), folder: disk.base + "/new")
        let making = Task { try await client.request(.createWorktree(plan), as: WorktreeOutcome.self) }
        _ = try await pid(note)
        client.close()
        await serving.value
        _ = try? await making.value
        // Several times what an empty service waits.
        try await Task.sleep(for: .milliseconds(600))
        #expect(!finished.isSet)
        try Data().write(to: URL(filePath: release))
        #expect(await waitUntil { finished.isSet })
        #expect(await disk.worktrees(project).last?.creation == .done)
        #expect(try disk.files(disk.base + "/new") == disk.files(project))
    }

    @Test func `ending the service in the middle leaves nothing running, and it says so in the list`() async throws {
        let disk = try Disk(), project = try await disk.project(), finished = Flag(), (git, note) = try hold(disk, "exec /bin/sleep 600")
        let factory = Factory(), core = core(WorktreeMaker(git: git, limits: patient), disk, factory) { finished.set() }
        let (client, _) = try window(core)
        _ = try await open(client)
        let plan = WorktreePlan(project: project, start: .new(branch: "nova", from: .branch("main")), folder: disk.base + "/new")
        let making = Task { try? await client.request(.createWorktree(plan), as: WorktreeOutcome.self) }
        let process = try await pid(note)
        _ = try await client.request(.quit(confirmed: []), as: QuitResult.self)
        #expect(await waitUntil { finished.isSet })
        #expect(kill(process, 0) != 0)
        #expect(factory.created.allSatisfy { $0.terminated })
        await expectUnfinished(disk, project, disk.base + "/new")
        client.close()
        _ = await making.value
    }
}
