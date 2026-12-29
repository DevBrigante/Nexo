import Foundation
@testable import NexoProtocol
@testable import NexoService
@testable import NexoStorage
import NexoTestSupport
import Synchronization
import Testing

/// A project with a worktree that is ready to go, and a folder that stands for the Trash.
struct RemovalSite {
    let disk: Disk
    let project: String
    /// The worktree, in `feat/exportar`.
    let place: String
    let claim: WorktreeClaim
    /// Everything in it.
    let files: [String: Entry]
    let commit: String
    /// The folder of the service.
    var service: String

    var trash: String { disk.base + "/trash" }
    var trashed: String { trash + "/exportar" }
    var journal: PrivateFolder { PrivateFolder(URL(filePath: service)).subfolder("removals") }

    init() async throws {
        disk = try Disk()
        service = disk.base + "/service"
        project = try await disk.project()
        place = disk.base + "/trees/exportar"
        try "*.log\n.env\nnode_modules/\n".write(toFile: project + "/.gitignore", atomically: true, encoding: .utf8)
        try await disk.run(project, "add", "-A")
        try await disk.run(project, "commit", "-m", "ignore")
        try await disk.run(project, "worktree", "add", "-b", "feat/exportar", place)
        _ = try disk.folder("trash")
        _ = try disk.folder("trees/exportar/node_modules/a")
        for (name, text) in [(".env", "SEGREDO=1"), ("node_modules/a/b.js", "b"), ("src/ação 1.log", "c")] {
            try text.write(toFile: place + "/" + name, atomically: true, encoding: .utf8)
        }
        claim = WorktreeClaim(project: project, identity: try await Self.identity(of: place, disk, project))
        files = try Self.entries(place)
        commit = try await disk.run(place, "rev-parse", "HEAD")
    }

    struct Entry: Equatable {
        /// The kind and every permission.
        var mode: mode_t
        /// What is in the file, or where the link leads.
        var data: Data
    }

    /// Everything in a folder, with its `.git`.
    static func entries(_ folder: String) throws -> [String: Entry] {
        try FileManager.default.subpathsOfDirectory(atPath: folder).reduce(into: [:]) { all, name in
            var info = stat()
            try #require(lstat(folder + "/" + name, &info) == 0)
            let path = folder + "/" + name
            all[name] = Entry(mode: info.st_mode, data: info.st_mode & S_IFMT == S_IFLNK
                ? Data(try FileManager.default.destinationOfSymbolicLink(atPath: path).utf8)
                : FileManager.default.contents(atPath: path) ?? Data())
        }
    }

    /// The same, without what goes along to the Trash. There the `.git` has another name.
    static func ownEntries(_ folder: String) throws -> [String: Entry] {
        var all = try entries(folder)
        if let pointer = all[RecordCopy.name + "/" + RecordCopy.pointer] { all[".git"] = pointer }
        return all.filter { $0.key != RecordCopy.name && !$0.key.hasPrefix(RecordCopy.name + "/") }
    }

    static func identity(of place: String, _ disk: Disk, _ project: String) async throws -> String {
        try #require(await disk.worktrees(project).first { $0.path == place }?.identity)
    }

    /// The moves of the app, with the Trash of the test. `step` hears of each one before and after it.
    func moves(_ step: @escaping @Sendable (Step) -> Void = { _ in }, refusesTrash: Bool = false) -> FolderMoves {
        Self.moves(to: trash, step, refusesTrash: refusesTrash)
    }

    static func moves(to trash: String, _ step: @escaping @Sendable (Step) -> Void, refusesTrash: Bool = false) -> FolderMoves {
        let real = FolderMoves(), hasLeft = Mutex(false)
        return FolderMoves(
            rename: { from, name, to, newName in
                let (before, after): (Step, Step) = switch newName {
                case RecordCopy.name: (.beforeCopy, .afterCopy)
                case RecordCopy.name + "/" + RecordCopy.pointer: (.beforePointer, .afterPointer)
                case ".git": (.beforePointerBack, .afterPointerBack)
                default: hasLeft.withLock { left in
                    defer { left = true }
                    return left ? (.beforeComingBack, .afterComingBack) : (.beforeLeaving, .afterLeaving)
                }
                }
                step(before)
                let answer = real.rename(from, name, to, newName)
                step(after)
                return answer
            },
            trash: { path in
                step(.beforeTrash)
                if refusesTrash { throw NexoError.storageFailed }
                let place = trash + "/" + (path as NSString).lastPathComponent
                try FileManager.default.moveItem(atPath: path, toPath: place)
                step(.afterTrash)
                return URL(filePath: place)
            }
        )
    }

    enum Step: String, CaseIterable, Sendable {
        case beforeLeaving, afterLeaving, beforeCopy, afterCopy, beforePointer, afterPointer, beforeTrash, afterTrash, beforeGit, afterGit
        case beforePointerBack, afterPointerBack, beforeComingBack, afterComingBack
    }

    func maker(_ moves: FolderMoves? = nil, git: GitCommand? = nil, journal: PrivateFolder? = nil) -> WorktreeMaker {
        WorktreeMaker(git: git ?? disk.git, limits: patient, journal: journal ?? self.journal, moves: moves ?? self.moves())
    }

    /// As a service leaves it that ends right after the folder left.
    func leaveHalfway(_ phase: RemovalJournal.Phase = .leaving, _ then: (Departure) throws -> Void = { _ in }) throws {
        var info = stat()
        try #require(lstat(place, &info) == 0)
        let departure = Departure(id: UUID(), folder: place, moves: FolderMoves()), number = UInt64(info.st_ino)
        try #require(RemovalJournal(files: journal).write(departure, number, phase) && departure.leave(number))
        try then(departure)
    }

    func look(_ claim: WorktreeClaim? = nil, at folder: String? = nil, _ maker: WorktreeMaker? = nil) async -> WorktreeRemoval.Look {
        await (maker ?? self.maker()).inspect(folder ?? place, claim ?? self.claim) { _ in nil }
    }

    /// Looks, and confirms what it saw.
    func remove(
        _ maker: WorktreeMaker, _ terminals: @escaping WorktreeMaker.Occupation = { _ in nil }
    ) async throws -> WorktreeMaker.Removal {
        guard case .found(let found) = await look() else { throw NexoError.invalidResponse }
        return await maker.remove(found, place, claim, terminals)
    }

    /// Where the worktree waits, if it does.
    func waiting() throws -> String? {
        let rooms = try rooms()
        try #require(rooms.count <= 1)
        return rooms.first.map { disk.base + "/trees/\($0)/exportar" }.flatMap { isPresent($0) ? $0 : nil }
    }

    func rooms() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: disk.base + "/trees").filter { $0.hasPrefix(".nexo-removing-") }
    }

    enum Place: Equatable { case home, waiting, trash }

    /// Every place that has the worktree with all of its files.
    func whole() throws -> [Place] {
        var places: [Place] = []
        for (place, path) in [(.home, place), (.waiting, try waiting()), (.trash, trashed)] as [(Place, String?)] {
            guard let path, isPresent(path) else { continue }
            // At home nothing of Nexo may be left.
            if try (place == .home ? Self.entries(path) : Self.ownEntries(path)) == files { places.append(place) }
        }
        return places
    }

    /// As if nobody had touched it, also for Git.
    func expectUntouched(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try whole() == [.home], sourceLocation: sourceLocation)
        #expect(try rooms().isEmpty && journal.names().isEmpty, sourceLocation: sourceLocation)
        let found = await disk.worktrees(project).first { $0.path == place }
        #expect(found?.identity == claim.identity && found?.folder == .ready, sourceLocation: sourceLocation)
        #expect(try await disk.run(place, "status", "--porcelain").isEmpty, sourceLocation: sourceLocation)
        try await expectBranch(sourceLocation: sourceLocation)
    }

    func expectBranch(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try await disk.run(project, "rev-parse", "refs/heads/feat/exportar") == commit, sourceLocation: sourceLocation)
    }
}

extension Disk {
    /// Whether the disk takes these for two files.
    func tells(_ one: String, _ other: String) throws -> Bool {
        let folder = try folder("names-" + UUID().uuidString)
        try Data().write(to: URL(filePath: folder + "/" + one))
        return !isPresent(folder + "/" + other)
    }

    /// Git stops halfway, or does nothing, and says that it failed.
    func stop(_ folder: String, _ arguments: String...) async throws {
        let answer = try await runToEnd(
            git.executable, ["-C", folder, "-c", "user.name=Test", "-c", "user.email=test"] + arguments,
            environment: ["HOME": base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        )
        try #require(answer.code != 0)
    }
}

extension WorktreeRemoval.Look {
    var problem: RemovalProblem? { if case .blocked(let problem, _) = self { problem } else { nil } }
    var found: WorktreeRemoval.Found? { if case .found(let found) = self { found } else { nil } }
}

extension WorktreeMaker.Removal {
    var outcome: RemovalOutcome? { if case .ended(let outcome) = self { outcome } else { nil } }
    var look: WorktreeRemoval.Look? { if case .changed(let look) = self { look } else { nil } }
}

/// Removes the worktree in a process of its own, which is killed at this point.
func killRemoval(of site: RemovalSite, at step: RemovalSite.Step) async throws {
    let names = ["BASE", "PROJECT", "PLACE", "SERVICE", "STEP"].map { "NEXO_TEST_" + $0 }
    // The body of the other process gets nothing from this one but its environment.
    for (name, value) in zip(names, [site.disk.base, site.project, site.place, site.service, step.rawValue]) { setenv(name, value, 1) }
    defer { for name in names { unsetenv(name) } }
    await #expect(processExitsWith: .signal(SIGKILL)) {
        let environment = ProcessInfo.processInfo.environment
        func value(_ name: String) throws -> String { try #require(environment["NEXO_TEST_" + name]) }
        let base = try value("BASE"), project = try value("PROJECT"), place = try value("PLACE")
        let step = try #require(RemovalSite.Step(rawValue: try value("STEP")))
        guard case .linked(let identity)? = WorktreeRecords(top: project)?.owner(of: place) else { throw NexoError.invalidResponse }
        let claim = WorktreeClaim(project: project, identity: identity)
        let maker = WorktreeMaker(
            git: GitCommand(home: base), limits: patient, journal: PrivateFolder(URL(filePath: try value("SERVICE"))).subfolder("removals"),
            moves: RemovalSite.moves(to: base + "/trash", { if $0 == step { kill(getpid(), SIGKILL) } })
        )
        let found = try #require(await maker.inspect(place, claim) { _ in nil }.found)
        _ = await maker.remove(found, place, claim) { _ in nil }
    }
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeRemovalTests {
    // MARK: What is removed

    @Test func `the folder goes whole to the Trash, and the branch and the other worktrees stay`() async throws {
        let site = try await RemovalSite(), disk = site.disk, other = disk.base + "/trees/outra", away = disk.base + "/trees/longe"
        try await disk.run(site.project, "worktree", "add", "-b", "outra", other)
        try await disk.run(site.project, "worktree", "add", "-b", "longe", away)
        // As one on a disk that is not connected.
        try FileManager.default.moveItem(atPath: away, toPath: disk.base + "/longe")
        let before = try disk.files(site.project), found = try #require(await site.look().found)
        #expect(found.branch == "feat/exportar" && found.commit == site.commit)
        #expect(found.ignored == [".env", "node_modules/", "src/ação 1.log"])
        try await site.expectUntouched()

        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        #expect(try site.whole() == [.trash])
        #expect(try site.rooms().isEmpty && site.journal.names().isEmpty)
        try await site.expectBranch()
        #expect(try disk.files(site.project) == before)
        #expect(await disk.worktrees(site.project).map(\.path) == [site.project, away, other].sorted { $0 == site.project || $0 < $1 })
        // The branch is free again.
        guard case .created = await disk.make(site.project, .existing(branch: "feat/exportar"), at: site.place) else {
            throw NexoError.invalidResponse
        }
    }

    @Test func `what a link inside it leads to stays, and a commit that only this worktree remembered can still be found`() async throws {
        let site = try await RemovalSite(), disk = site.disk, outside = try disk.folder("outside")
        try "x".write(toFile: outside + "/file", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: site.place + "/node_modules/out", withDestinationPath: outside)
        try await disk.run(site.place, "checkout", "--detach")
        try await disk.run(site.place, "commit", "--allow-empty", "-m", "lost")
        let lost = try await disk.run(site.place, "rev-parse", "HEAD")
        try await disk.run(site.place, "checkout", "feat/exportar")
        let record = try #require(WorktreeRecords.record(of: site.place)), kept = try RemovalSite.entries(record).mapValues(\.data)
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        // The record is not in the repository anymore, and all of it is with the folder.
        #expect(!isPresent(record))
        var copy = try RemovalSite.entries(site.trashed + "/" + RecordCopy.name).mapValues(\.data)
        #expect(copy.removeValue(forKey: RecordCopy.pointer) == site.files[".git"]?.data)
        #expect(copy == kept && String(decoding: copy["logs/HEAD"] ?? Data(), as: UTF8.self).contains(lost))
        #expect(try await disk.run(site.project, "cat-file", "-t", lost) == "commit")
        #expect(try disk.files(outside).count == 1)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: site.trashed + "/node_modules/out") == outside)
    }

    @Test func `the list has every ignored file, with its name as it is`() async throws {
        let site = try await RemovalSite(), names = ["two\nlines.log", "\u{202E}gol.log", " a .log", "-x.log", "\"q\"\\.log"]
        for name in names { try Data().write(to: URL(filePath: site.place + "/" + name)) }
        let ignored = try #require(await site.look().found?.ignored)
        #expect(Set(ignored) == Set(names + [".env", "node_modules/", "src/ação 1.log"]) && ignored.count == 8)

        for i in ignored.count..<1000 { try Data().write(to: URL(filePath: site.place + "/\(i).log")) }
        #expect(await site.look().found?.ignored.count == 1000)
        try Data().write(to: URL(filePath: site.place + "/last.log"))
        #expect(await site.look().problem == .tooManyIgnored)
    }

    /// Out of the Trash, it is a folder like any other: another worktree may have its name in the repository by then.
    @Test func `a folder that the person takes back from the Trash changes nothing in the worktree that took its place`() async throws {
        let site = try await RemovalSite(), disk = site.disk, back = disk.base + "/exportar"
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        guard case .created = await disk.make(site.project, .existing(branch: "feat/exportar"), at: site.place) else {
            throw NexoError.invalidResponse
        }
        try FileManager.default.moveItem(atPath: site.trashed, toPath: back)
        let record = site.project + "/.git/worktrees/exportar", before = try RemovalSite.entries(record)
        try await disk.stop(back, "add", "-A")
        #expect(try RemovalSite.entries(record) == before)
        #expect(try RemovalSite.ownEntries(back) == site.files)
    }

    /// Git leaves these behind after what is over, and none of them is work.
    @Test func `what stays in the record after a rebase, a conflict and a merge of notes is no reason to refuse`() async throws {
        let site = try await RemovalSite(), disk = site.disk, place = site.place
        let record = try #require(WorktreeRecords.record(of: place))
        func commit(_ folder: String, _ text: String) async throws {
            try text.write(toFile: folder + "/a.txt", atomically: true, encoding: .utf8)
            try await disk.run(folder, "commit", "-am", text)
        }
        try await commit(site.project, "theirs")
        try await commit(place, "own")
        try await disk.stop(place, "rebase", "main")
        try "both".write(toFile: place + "/a.txt", atomically: true, encoding: .utf8)
        try await disk.run(place, "add", "a.txt")
        try await disk.run(place, "-c", "core.editor=true", "rebase", "--continue")
        try "kept".write(toFile: place + "/a.txt", atomically: true, encoding: .utf8)
        try await disk.run(place, "stash")
        try await commit(place, "after")
        try await disk.stop(place, "stash", "apply")
        try await disk.run(place, "restore", "--staged", "--worktree", "a.txt")
        try await disk.run(place, "notes", "add", "-m", "a")
        try await disk.run(place, "notes", "--ref", "x", "add", "-m", "b")
        try await disk.stop(place, "notes", "merge", "x")
        try await disk.run(place, "notes", "merge", "--abort")
        try await disk.run(place, "update-index", "--split-index")
        // Of the monitor of Git, which works in a Mac. Its socket cannot be copied.
        _ = try disk.folder("app/.git/worktrees/exportar/fsmonitor--daemon/cookies")
        try #require(mkfifo(record + "/fsmonitor--daemon.ipc", 0o600) == 0)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: record))
        #expect(names.isSuperset(of: ["REBASE_HEAD", "AUTO_MERGE", "NOTES_MERGE_WORKTREE"]))
        #expect(names.contains { $0.hasPrefix("sharedindex.") })
        #expect(await site.look().problem == nil)
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        #expect(isPresent(site.trashed) && !isPresent(record))
    }

    /// Only a newer Git has these repositories, where few things have a file.
    @Test func `a repository that keeps its references together is no different`() async throws {
        let disk = try Disk(), project = try disk.folder("app"), place = disk.base + "/trees/exportar", trash = try disk.folder("trash")
        guard (try? await runToEnd(disk.git.executable, ["-C", project, "init", "-b", "main", "--ref-format=reftable"], environment: [
            "HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin",
        ]).code) == 0, isPresent(project + "/.git/reftable") else { return }
        try "a".write(toFile: project + "/a.txt", atomically: true, encoding: .utf8)
        try await disk.run(project, "add", "-A")
        try await disk.run(project, "commit", "-m", "a")
        try await disk.run(project, "worktree", "add", "-b", "feat/exportar", place)
        try "b".write(toFile: project + "/a.txt", atomically: true, encoding: .utf8)
        try await disk.run(project, "commit", "-am", "b")
        try "c".write(toFile: place + "/a.txt", atomically: true, encoding: .utf8)
        try await disk.run(place, "commit", "-am", "c")
        let claim = WorktreeClaim(project: project, identity: try await RemovalSite.identity(of: place, disk, project))
        let maker = WorktreeMaker(
            git: disk.git, limits: patient, journal: PrivateFolder(URL(filePath: disk.base + "/service")),
            moves: FolderMoves(trash: {
                try FileManager.default.moveItem(atPath: $0, toPath: trash + "/exportar")
                return URL(filePath: trash)
            })
        )
        func problem() async -> RemovalProblem? { await maker.inspect(place, claim) { _ in nil }.problem }
        try await disk.stop(place, "cherry-pick", "main")
        try await disk.run(place, "checkout", "HEAD", "--", "a.txt")
        #expect(await problem() == .operationUnderway)
        try await disk.run(place, "cherry-pick", "--abort")
        #expect(await problem() == nil)
        try await disk.run(place, "update-ref", "refs/worktree/mine", "HEAD")
        #expect(await problem() == .extraRecord)
        try await disk.run(place, "update-ref", "-d", "refs/worktree/mine")
        let found = try #require(await maker.inspect(place, claim) { _ in nil }.found)
        #expect(await maker.remove(found, place, claim) { _ in nil }.outcome == .removed(branch: "feat/exportar"))
        #expect(isPresent(trash + "/exportar/\(RecordCopy.name)/reftable/tables.list"))
    }

    enum Clone: CaseIterable { case checkout, bare, xcode, notIgnored, otherName, otherFolder, deeper, withWorktree, linked, module }

    @Test(arguments: Clone.allCases)
    func `only the clones that SwiftPM and Xcode make again do not hold the worktree`(clone: Clone) async throws {
        let site = try await RemovalSite(), disk = site.disk, build = "trees/exportar/.build"
        let ignored = clone == .notIgnored ? "" : ".build/\nSourcePackages/\n"
        try (ignored + "*.log\n.env\nnode_modules/\n").write(toFile: site.place + "/.gitignore", atomically: true, encoding: .utf8)
        try await disk.run(site.place, "commit", "--allow-empty", "-am", "ignore")
        let place = switch clone {
        case .bare: build + "/repositories/lib-1a2b"
        case .xcode: "trees/exportar/ios/SourcePackages/checkouts/lib"
        case .otherName: build + "/clones/lib"
        case .otherFolder: "trees/exportar/node_modules/checkouts/lib"
        case .deeper: build + "/checkouts/group/lib"
        default: build + "/checkouts/lib"
        }
        if clone == .bare {
            try await disk.run(try disk.folder(place), "init", "--bare")
        } else {
            _ = try await disk.repository(place)
        }
        switch clone {
        case .withWorktree: try await disk.run(disk.base + "/" + place, "worktree", "add", "-b", "own", disk.base + "/own")
        case .linked:
            try FileManager.default.moveItem(atPath: disk.base + "/" + place + "/.git", toPath: disk.base + "/lib.git")
            try "gitdir: \(disk.base)/lib.git".write(toFile: disk.base + "/" + place + "/.git", atomically: true, encoding: .utf8)
        case .module: _ = try await disk.repository(place + "/Modules/inner")
        default: break
        }
        let look = await site.look()
        if [.checkout, .bare, .xcode].contains(clone) {
            #expect(look.found?.ignored.contains(clone == .xcode ? "ios/SourcePackages/" : ".build/") == true)
            #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        } else {
            #expect(look.problem == (clone == .notIgnored ? .changes(files: 0, untracked: 1) : .hasRepository))
        }
    }

    // MARK: What is not

    /// As with a name that Git and the disk write in two ways.
    @Test func `a file that Git says nothing about holds the worktree`() async throws {
        let site = try await RemovalSite(), silent = try site.disk.git(at: "status", "exit 0")
        #expect(await site.look(nil, at: nil, site.maker(git: silent)).problem == .hiddenFiles)
    }

    enum Reason: String, CaseIterable, Sendable {
        case staged, unstaged, deleted, untracked, hiddenUntracked, both, stashConflict
        case merge, mergeConflict, rebase, cherryPick, bisect, assumeUnchanged, skipWorktree, sparse, submodule, submoduleOut
        case emptyPick, notesMerge, autostash, ownReference, bisectReference, otherProgram, sparseWithAll, moduleOfAnotherBranch
        case checkStat, fileMode, symlinks, caseOfDisk, nameOfCopy, registeredInside
        case cleanFilter, processFilter, includeIf, partial, locked, unfinished, detached, unborn, indexLock
        case repository, bareRepository, worktree, gone, replaced, link, main, projectInside, unknownIdentity
    }

    /// The disk of a Mac may take them for two files or for a single one, and what is there is not the same.
    @Test(arguments: [("x.log", "X.log"), ("\u{E9}.log", "e\u{301}.log")])
    func `names that are almost the same hold the worktree only where they are two files`(one: String, other: String) async throws {
        let site = try await RemovalSite(), before = try #require(await site.look().found).ignored
        for name in [one, other] { try name.write(toFile: site.place + "/" + name, atomically: true, encoding: .utf8) }
        let look = await site.look()
        if try site.disk.tells(one, other) {
            #expect(look.problem == .hiddenFiles)
        } else {
            // The person sees the one that there is, by the name that the disk kept.
            let new = try #require(look.found).ignored.filter { !before.contains($0) }
            #expect(new.count == 1 && new.first?.lowercased() == one)
            #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
            #expect(try String(contentsOfFile: site.trashed + "/" + one, encoding: .utf8) == other)
        }
    }

    @Test(arguments: Reason.allCases)
    func `a worktree with anything to lose stays as it is, and the reason is told`(reason: Reason) async throws {
        let site = try await RemovalSite(), disk = site.disk, place = site.place, files = FileManager.default
        func write(_ name: String, _ text: String = "mine\n") throws {
            try text.write(toFile: place + "/" + name, atomically: true, encoding: .utf8)
        }
        func commit(_ folder: String, _ text: String) async throws {
            try text.write(toFile: folder + "/a.txt", atomically: true, encoding: .utf8)
            try await disk.run(folder, "commit", "-am", text)
        }
        var claim = site.claim, folder = place, expected: RemovalProblem
        let record = try #require(WorktreeRecords.record(of: place))
        switch reason {
        case .staged:
            try write("new.txt")
            try write("a.txt")
            try await disk.run(place, "add", "-A")
            // It is only in the index.
            try files.removeItem(atPath: place + "/new.txt")
            expected = .changes(files: 2, untracked: 0)
        case .unstaged:
            try write("a.txt")
            expected = .changes(files: 1, untracked: 0)
        case .deleted:
            try files.removeItem(atPath: place + "/a.txt")
            expected = .changes(files: 1, untracked: 0)
        case .untracked:
            _ = try disk.folder("trees/exportar/new")
            for name in ["new/1", "new/2", "3"] { try write(name) }
            expected = .changes(files: 0, untracked: 3)
        case .hiddenUntracked:
            try await disk.run(place, "config", "status.showUntrackedFiles", "no")
            try write("3")
            expected = .changes(files: 0, untracked: 1)
        case .both:
            try write("a.txt")
            try write("3")
            expected = .changes(files: 1, untracked: 1)
        case .stashConflict:
            try write("a.txt")
            try await disk.run(place, "stash")
            try await commit(place, "theirs")
            try await disk.stop(place, "stash", "pop")
            expected = .changes(files: 1, untracked: 0)
        case .merge:
            try await disk.run(site.project, "commit", "--allow-empty", "-m", "other")
            try await disk.run(place, "commit", "--allow-empty", "-m", "own")
            try await disk.run(place, "merge", "--no-commit", "--no-ff", "main")
            expected = .operationUnderway
        case .mergeConflict, .rebase, .cherryPick:
            try await commit(site.project, "theirs")
            try await commit(place, "own")
            try await disk.stop(place, reason == .rebase ? "rebase" : reason == .cherryPick ? "cherry-pick" : "merge", "main")
            expected = .operationUnderway
        case .bisect:
            try await disk.run(place, "bisect", "start")
            expected = .operationUnderway
        case .assumeUnchanged, .skipWorktree:
            try await disk.run(place, "update-index", reason == .skipWorktree ? "--skip-worktree" : "--assume-unchanged", "a.txt")
            try write("a.txt")
            expected = .hiddenFiles
        case .sparse:
            try await disk.run(place, "sparse-checkout", "set", "none")
            expected = .hiddenFiles
        case .emptyPick:
            try await commit(site.project, "theirs")
            try await commit(place, "own")
            try await disk.stop(place, "cherry-pick", "main")
            try await disk.run(place, "checkout", "HEAD", "--", "a.txt")
            expected = .operationUnderway
        case .notesMerge:
            try await disk.run(place, "notes", "add", "-m", "a")
            try await disk.run(place, "notes", "--ref", "x", "add", "-m", "b")
            try await disk.stop(place, "notes", "merge", "x")
            expected = .operationUnderway
        case .autostash:
            try site.commit.write(toFile: record + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
            expected = .operationUnderway
        case .ownReference, .bisectReference:
            try await disk.run(place, "update-ref", reason == .ownReference ? "refs/worktree/mine" : "refs/bisect/bad", "HEAD")
            expected = .extraRecord
        case .otherProgram:
            try "diff".write(toFile: record + "/lint-staged_unstaged.patch", atomically: true, encoding: .utf8)
            expected = .extraRecord
        case .sparseWithAll:
            try await disk.run(place, "config", "core.sparseCheckout", "true")
            expected = .hiddenFiles
        case .moduleOfAnotherBranch:
            _ = try disk.folder("app/.git/worktrees/exportar/modules/lib")
            expected = .hasSubmodule
        case .checkStat:
            // The same size and date. Only the disk knows.
            try await disk.run(place, "config", "core.trustctime", "false")
            try await disk.run(place, "config", "core.checkStat", "minimal")
            let old = Date(timeIntervalSince1970: 1_000_000)
            try files.setAttributes([.modificationDate: old], ofItemAtPath: place + "/a.txt")
            try await disk.run(place, "update-index", "--refresh")
            // Git counts in seconds.
            try await Task.sleep(for: .milliseconds(1100))
            let handle = try FileHandle(forUpdating: URL(filePath: place + "/a.txt"))
            try handle.write(contentsOf: Data("b\n".utf8))
            try handle.close()
            try files.setAttributes([.modificationDate: old], ofItemAtPath: place + "/a.txt")
            try #require(try await disk.run(place, "status", "--porcelain").isEmpty)
            expected = .changes(files: 1, untracked: 0)
        case .fileMode:
            try await disk.run(place, "config", "core.fileMode", "false")
            try #require(chmod(place + "/a.txt", 0o755) == 0)
            try #require(try await disk.run(place, "status", "--porcelain").isEmpty)
            expected = .changes(files: 1, untracked: 0)
        case .symlinks:
            try await disk.run(place, "config", "core.symlinks", "false")
            try files.removeItem(atPath: place + "/link")
            try "src/b c.txt".write(toFile: place + "/link", atomically: true, encoding: .utf8)
            try #require(try await disk.run(place, "status", "--porcelain").isEmpty)
            expected = .changes(files: 1, untracked: 0)
        case .caseOfDisk:
            try await disk.run(place, "config", "core.ignoreCase", "true")
            let isAnother = try disk.tells("a.txt", "A.txt")
            try write("A.txt")
            // Git takes it for the one that it has. Where the disk does too, that one has another text now.
            try #require(try await disk.run(place, "status", "--porcelain").isEmpty == isAnother)
            expected = isAnother ? .changes(files: 0, untracked: 1) : .changes(files: 1, untracked: 0)
        case .nameOfCopy:
            _ = try disk.folder("trees/exportar/" + RecordCopy.name)
            expected = .extraRecord
        case .registeredInside:
            try await disk.run(site.project, "worktree", "add", "-b", "inner", place + "/node_modules/inner")
            try files.removeItem(atPath: place + "/node_modules/inner/.git")
            expected = .hasRepository
        case .submodule:
            try await disk.run(place, "update-index", "--add", "--cacheinfo", "160000,\(site.commit),module")
            try await disk.run(place, "commit", "-m", "module")
            expected = .hasSubmodule
        case .submoduleOut:
            try await disk.run(place, "update-index", "--add", "--cacheinfo", "160000,\(site.commit),module")
            try await disk.run(place, "commit", "-m", "module")
            try await disk.run(place, "rm", "--cached", "module")
            expected = .hasSubmodule
        case .cleanFilter, .processFilter:
            try write(".gitattributes", "a.txt filter=lfs\n")
            try await disk.run(place, "add", "-A")
            try await disk.run(place, "commit", "-m", "filter")
            try await disk.run(place, "config", "filter.lfs." + (reason == .cleanFilter ? "clean" : "process"), "cat")
            expected = .git(.needsPrograms)
        case .includeIf:
            try await disk.run(place, "config", "includeIf.gitdir:/x/.path", "/x")
            expected = .git(.conditionalSettings)
        case .partial:
            try await disk.run(place, "config", "remote.origin.promisor", "true")
            expected = .git(.filesMissing)
        case .locked:
            try await disk.run(site.project, "worktree", "lock", place)
            expected = .locked
        case .unfinished:
            try await disk.run(site.project, "worktree", "lock", "--reason", WorktreeCreation.lockReason, place)
            expected = .locked
        case .detached:
            try await disk.run(place, "checkout", "--detach")
            expected = .detached
        case .unborn:
            try await disk.run(place, "symbolic-ref", "HEAD", "refs/heads/none")
            expected = .git(.other)
        case .indexLock:
            try Data().write(to: URL(filePath: record + "/index.lock"))
            expected = .git(.gitBusy)
        case .repository:
            _ = try await disk.repository("trees/exportar/node_modules/inner")
            expected = .hasRepository
        case .bareRepository:
            _ = try disk.folder("trees/exportar/node_modules/inner")
            try await disk.run(place + "/node_modules/inner", "init", "--bare")
            expected = .hasRepository
        case .worktree:
            try await disk.run(site.project, "worktree", "add", "-b", "inner", place + "/node_modules/inner")
            expected = .hasRepository
        case .gone:
            try files.moveItem(atPath: place, toPath: disk.base + "/away")
            expected = .gone
        case .replaced:
            try files.moveItem(atPath: place, toPath: disk.base + "/away")
            _ = try await disk.repository("trees/exportar")
            expected = .gone
        case .link:
            try files.moveItem(atPath: disk.base + "/trees", toPath: disk.base + "/real")
            try files.createSymbolicLink(atPath: disk.base + "/trees", withDestinationPath: disk.base + "/real")
            expected = .linked
        case .main:
            (claim, folder) = (WorktreeClaim(project: place, identity: Worktree.mainIdentity), site.project)
            expected = .mainWorktree
        case .projectInside:
            claim.project = place + "/src"
            expected = .projectWorktree
        case .unknownIdentity:
            claim.identity = nil
            expected = .gone
        }
        let before = try disk.contents(disk.base)
        #expect(await site.look(claim, at: folder).problem == expected)
        #expect(try disk.contents(disk.base) == before)
    }

    @Test func `what the person saw is all that goes`() async throws {
        let site = try await RemovalSite(), maker = site.maker(), found = try #require(await site.look().found)
        // The same size, in a file that Git ignores.
        try "SEGREDO=2".write(toFile: site.place + "/.env", atomically: true, encoding: .utf8)
        let look = await maker.remove(found, site.place, site.claim) { _ in nil }.look
        #expect(look?.found?.ignored == found.ignored)
        #expect(isPresent(site.place) && !isPresent(site.trashed) && site.journal.names().isEmpty)

        try "x".write(toFile: site.place + "/new", atomically: true, encoding: .utf8)
        #expect(await maker.remove(try #require(look?.found), site.place, site.claim) { _ in nil }.look?.problem
            == .changes(files: 0, untracked: 1))
        try FileManager.default.removeItem(atPath: site.place + "/new")
        // Another branch in the same commit.
        let last = try #require(await site.look().found)
        try await site.disk.run(site.place, "checkout", "-b", "outra")
        #expect(await maker.remove(last, site.place, site.claim) { _ in nil }.look?.found?.branch == "outra")
        #expect(!isPresent(site.trashed))
    }

    @Test func `while the repository makes a worktree, it removes none`() async throws {
        let site = try await RemovalSite(), disk = site.disk, note = disk.base + "/note", release = disk.base + "/release"
        let held = try disk.git(at: "worktree add", """
            /usr/bin/touch '\(note)'; while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done; git "$@"; exit $?
            """)
        let maker = site.maker(git: held), found = try #require(await site.look().found)
        let plan = WorktreePlan(project: site.project, start: .new(branch: "nova", from: .branch("main")), folder: disk.base + "/nova")
        let making = Task { await maker.create(plan) }
        try #require(await waitUntil { isPresent(note) })
        #expect(await maker.remove(found, site.place, site.claim) { _ in nil }.look?.problem == .git(.gitBusy))
        try await site.expectUntouched()
        try Data().write(to: URL(filePath: release))
        guard case .created = await making.value else { throw NexoError.invalidResponse }
        #expect(try await site.remove(maker).outcome == .removed(branch: "feat/exportar"))
    }

    // MARK: Failures

    /// The service, or the Mac, ends right there: nothing else of it ever runs.
    @Test(arguments: RemovalSite.Step.allCases)
    func `wherever it stops, the worktree is whole in one place, and the next service puts it back`(step: RemovalSite.Step) async throws {
        let site = try await RemovalSite(), reached = Flag(), note = site.disk.base + "/note"
        let hold = "/usr/bin/touch '\(note)'; exec /bin/sleep 600"
        let git: GitCommand? = switch step {
        case .beforeGit: try site.disk.git(at: "worktree remove", hold)
        case .afterGit: try site.disk.git(at: "worktree remove", "git \"$@\"; " + hold)
        default: nil
        }
        let isBack = [.beforePointerBack, .afterPointerBack, .beforeComingBack, .afterComingBack].contains(step)
        let moves = site.moves({ if $0 == step { reached.set(); while true { sleep(1000) } } }, refusesTrash: isBack)
        let first = site.maker(moves, git: git), found = try #require(await site.look().found)
        let (place, claim) = (site.place, site.claim)
        let removing = Task { await first.remove(found, place, claim) { _ in nil } }
        try #require(await waitUntil { reached.isSet || isPresent(note) })

        let isGone = [.afterTrash, .beforeGit, .afterGit].contains(step)
        let expected: RemovalSite.Place = switch step {
        case .beforeLeaving, .afterComingBack: .home
        case .afterTrash, .beforeGit, .afterGit: .trash
        default: .waiting
        }
        if step == .afterComingBack {
            // What went along for nothing is still there.
            #expect(try RemovalSite.ownEntries(place) == site.files && !isPresent(site.trashed) && site.waiting() == nil)
        } else {
            #expect(try site.whole() == [expected])
        }
        #expect(site.journal.names().count == (expected == .trash && step != .afterTrash ? 0 : 1))

        let next = site.maker()
        #expect(await next.recover().isEmpty)
        if isGone {
            #expect(try site.whole() == [.trash])
            #expect(site.journal.names().isEmpty)
            try await site.expectBranch()
            #expect(await site.disk.worktrees(site.project).first { $0.path == place }?.folder == (step == .afterGit ? nil : .missing))
        } else {
            try await site.expectUntouched()
            // And it can go this time.
            #expect(try await site.remove(next).outcome == .removed(branch: "feat/exportar"))
        }
        first.stop()
        if git != nil { #expect(await removing.value.outcome == .trashed(branch: "feat/exportar")) }
    }

    @Test(arguments: [false, true])
    func `when macOS refuses, the worktree is where it was`(leaves: Bool) async throws {
        let site = try await RemovalSite(), trash = site.trash
        let moves = leaves ? site.moves(refusesTrash: true) : FolderMoves(rename: { _, _, _, _ in EPERM }, trash: { _ in
            try Data().write(to: URL(filePath: trash + "/never"))
            return nil
        })
        #expect(try await site.remove(site.maker(moves)).outcome == .refused)
        try await site.expectUntouched()
        #expect(!isPresent(trash + "/never"))
    }

    /// A folder where the person may not write.
    @Test func `without permission for the folder above, nothing moves`() async throws {
        let site = try await RemovalSite(), above = site.disk.base + "/trees"
        try #require(chmod(above, 0o500) == 0)
        defer { chmod(above, 0o700) }
        #expect(try await site.remove(site.maker()).outcome == .refused)
        try await site.expectUntouched()
    }

    @Test func `without a record of it on the disk, nothing moves`() async throws {
        let site = try await RemovalSite()
        // Where the folder of the service should be.
        try Data().write(to: URL(filePath: site.disk.base + "/service"))
        #expect(try await site.remove(site.maker()).outcome == .refused)
        #expect(try site.whole() == [.home] && site.rooms().isEmpty)
    }

    /// Everything that may happen between the last look and the Trash.
    enum Late: CaseIterable { case newFile, sameSize, newIgnored, deleted, staged, terminal, end }

    @Test(arguments: Late.allCases)
    func `what changes on the way out brings the worktree back with the change`(late: Late) async throws {
        let site = try await RemovalSite(), trees = site.disk.base + "/trees", ending = Mutex<WorktreeMaker?>(nil)
        let record = try #require(WorktreeRecords.record(of: site.place)), entered = Mutex<String?>(nil)
        let maker = site.maker(site.moves { step in
            guard step == .afterLeaving else { return }
            let room = (try? FileManager.default.contentsOfDirectory(atPath: trees))?.first { $0.hasPrefix(".nexo-removing-") } ?? ""
            let place = trees + "/" + room + "/exportar"
            func write(_ name: String, _ text: String) { try? Data(text.utf8).write(to: URL(filePath: name)) }
            switch late {
            case .newFile: write(place + "/new", "x")
            case .sameSize: write(place + "/.env", "SEGREDO=2")
            case .newIgnored: write(place + "/node_modules/a/c.js", "c")
            case .deleted: unlink(place + "/a.txt")
            case .staged: write(record + "/index", "x")
            case .terminal: entered.withLock { $0 = place }
            case .end: ending.withLock { $0?.stop() }
            }
        })
        ending.withLock { $0 = maker }
        let removal = try await site.remove(maker) { folder in
            entered.withLock { $0 } == folder ? .terminals(1) : nil
        }
        ending.withLock { $0 = nil }
        let look = try #require(removal.look), place = site.place
        #expect(isPresent(place) && !isPresent(site.trashed))
        #expect(try site.rooms().isEmpty && site.journal.names().isEmpty)
        func text(_ name: String) -> String? {
            FileManager.default.contents(atPath: place + "/" + name).map { String(decoding: $0, as: UTF8.self) }
        }
        switch late {
        case .newFile: #expect(look.problem == .changes(files: 0, untracked: 1) && text("new") == "x")
        case .sameSize: #expect(look.found != nil && text(".env") == "SEGREDO=2")
        case .newIgnored: #expect(look.found != nil && text("node_modules/a/c.js") == "c")
        case .deleted: #expect(look.problem == .changes(files: 1, untracked: 0))
        case .staged: #expect(look.problem == .git(.other))
        // It is already out of there, with the folder.
        case .terminal: #expect(look.found != nil)
        case .end: #expect(look.problem == .git(.interrupted))
        }
        if [.terminal, .end].contains(late) { try await site.expectUntouched() }
    }

    /// Before the first move, or when it is too late to stop it.
    @Test(arguments: [false, true])
    func `another folder that comes to the place in the last moment goes back too, or never leaves`(isLate: Bool) async throws {
        let site = try await RemovalSite(), place = site.place, away = site.disk.base + "/away", hasLeft = Flag()
        @Sendable func swap() {
            rename(place, away)
            mkdir(place, 0o700)
            try? Data("theirs".utf8).write(to: URL(filePath: place + "/file"))
        }
        var journal = site.journal
        journal.disk.sync = {
            if !isLate, !isPresent(away) { swap() }
            return fsync($0)
        }
        let removal = try await site.remove(site.maker(site.moves { step in
            if isLate, step == .beforeLeaving { swap() }
            if step == .afterLeaving { hasLeft.set() }
        }, journal: journal))
        #expect(hasLeft.isSet == isLate)
        #expect(isLate ? removal.look?.problem == .gone : removal.outcome == .refused)
        #expect(FileManager.default.contents(atPath: place + "/file") == Data("theirs".utf8))
        #expect(try RemovalSite.entries(away) == site.files)
        #expect(try site.rooms().isEmpty && site.journal.names().isEmpty && !isPresent(site.trashed))
    }

    @Test func `with something else in its place it waits, whole, and every service says where until it can go back`() async throws {
        let site = try await RemovalSite(), place = site.place
        let outcome = try await site.remove(site.maker(site.moves({ step in
            guard step == .beforeTrash else { return }
            mkdir(place, 0o700)
            try? Data("theirs".utf8).write(to: URL(filePath: place + "/file"))
        }, refusesTrash: true))).outcome
        let stranded = StrandedFolder(folder: place, place: try #require(try site.waiting())), waiting = try #require(stranded.place)
        #expect(outcome == .stranded(stranded))
        for _ in 0..<2 { #expect(await site.maker().recover() == [stranded]) }
        #expect(try RemovalSite.ownEntries(waiting) == site.files && RemovalSite.entries(place).count == 1)

        try FileManager.default.removeItem(atPath: place)
        #expect(await site.maker().recover().isEmpty)
        try await site.expectUntouched()
    }

    enum Telling: CaseIterable { case refused, changed, nextService }

    @Test(arguments: Telling.allCases)
    func `a worktree that the person takes from where it waits is no longer told`(who: Telling) async throws {
        let site = try await RemovalSite(), place = site.place
        if who == .nextService {
            try site.leaveHalfway()
            mkdir(place, 0o700)
            #expect(await site.maker().recover().first?.place == (try site.waiting()))
        } else {
            let outcome = try await site.remove(site.maker(site.moves({ step in
                if step == (who == .changed ? .afterLeaving : .beforeTrash) { mkdir(place, 0o700) }
            }, refusesTrash: true)), { who == .changed && $0 != place ? .terminals(1) : nil }).outcome
            #expect(outcome == .stranded(StrandedFolder(folder: place, place: try site.waiting())))
        }
        let waiting = try #require(try site.waiting()), taken = site.disk.base + "/taken"
        try FileManager.default.moveItem(atPath: waiting, toPath: taken)
        #expect(await site.maker().recover().isEmpty)
        #expect(try RemovalSite.ownEntries(taken) == site.files && site.rooms().isEmpty && site.journal.names().isEmpty)
    }

    enum Lie: CaseIterable { case refusesAfterTaking, doesNotSayWhere, leavesItThere }

    /// Without the folder and without the word of macOS, nobody knows where it is. Then Git keeps the worktree.
    @Test(arguments: Lie.allCases)
    func `only what macOS says that is in the Trash is taken from Git`(lie: Lie) async throws {
        let site = try await RemovalSite(), away = site.disk.base + "/away", real = site.moves()
        let maker = site.maker(FolderMoves(rename: real.rename, trash: { path in
            if lie == .leavesItThere { return URL(filePath: path) }
            try FileManager.default.moveItem(atPath: path, toPath: away)
            if lie == .refusesAfterTaking { throw NexoError.storageFailed }
            return nil
        }))
        let outcome = try await site.remove(maker).outcome
        if lie == .leavesItThere {
            #expect(outcome == .refused)
            return try await site.expectUntouched()
        }
        let stranded = StrandedFolder(folder: site.place, place: nil)
        #expect(outcome == .stranded(stranded))
        #expect(try RemovalSite.ownEntries(away) == site.files)
        #expect(await site.disk.worktrees(site.project).first { $0.path == site.place }?.folder == .missing)
        for _ in 0..<2 { #expect(await site.maker().recover() == [stranded]) }

        // The person finds it, and puts it where the notice says that it was.
        try FileManager.default.moveItem(atPath: away, toPath: site.place)
        #expect(await site.maker().recover().isEmpty && site.journal.names().isEmpty)
    }

    @Test(arguments: [RemovalJournal.Phase.leaving, .trashing, .told])
    func `a folder that is nowhere only counts as gone when macOS or the person may have it`(phase: RemovalJournal.Phase) async throws {
        let site = try await RemovalSite(), away = site.disk.base + "/away"
        try site.leaveHalfway(phase) { try FileManager.default.moveItem(atPath: $0.place, toPath: away) }
        for _ in 0..<2 {
            #expect(await site.maker().recover() == (phase == .leaving ? [StrandedFolder(folder: site.place, place: nil)] : []))
        }
        #expect(site.journal.names().isEmpty == (phase != .leaving))
        #expect(try RemovalSite.entries(away) == site.files)
    }

    @Test(arguments: [RemovalJournal.Phase.leaving, .trashing])
    func `while its disk is away the worktree is told, and it goes back with the disk`(phase: RemovalJournal.Phase) async throws {
        let site = try await RemovalSite(), trees = site.disk.base + "/trees"
        try site.leaveHalfway(phase)
        try FileManager.default.moveItem(atPath: trees, toPath: trees + "-away")
        for _ in 0..<2 { #expect(await site.maker().recover() == [StrandedFolder(folder: site.place, place: nil)]) }
        try FileManager.default.moveItem(atPath: trees + "-away", toPath: trees)
        #expect(await site.maker().recover().isEmpty)
        try await site.expectUntouched()
    }

    @Test func `a folder above that changes its name on the way changes nothing`() async throws {
        let site = try await RemovalSite(), trees = site.disk.base + "/trees"
        let removal = try await site.remove(site.maker(site.moves({ step in
            if step == .afterLeaving { rename(trees, trees + "-new") }
        })))
        #expect(removal.look?.problem == .gone)
        try FileManager.default.moveItem(atPath: trees + "-new", toPath: trees)
        #expect(try site.whole() == [.home] && !isPresent(site.trashed) && site.journal.names().isEmpty)
    }

    enum DiskError: CaseIterable { case full, partial, sync, rename }

    /// In each of the two times that the journal is written before the folder may go.
    @Test(arguments: DiskError.allCases, [1, 2])
    func `a disk that refuses a record of the journal keeps the worktree`(error: DiskError, time: Int) async throws {
        let site = try await RemovalSite(), writes = Mutex(0)
        var journal = site.journal
        @Sendable func fails(_ one: DiskError) -> Bool { one == error && writes.withLock { $0 } == time }
        journal.disk.write = { file, data in
            writes.withLock { $0 += 1 }
            if fails(.full) { throw CocoaError(.fileWriteOutOfSpace) }
            if fails(.partial) {
                try file.write(contentsOf: data.prefix(5))
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try file.write(contentsOf: data)
        }
        journal.disk.sync = { fails(.sync) ? -1 : fsync($0) }
        journal.disk.rename = { fails(.rename) ? -1 : rename($0, $1) }
        #expect(try await site.remove(site.maker(journal: journal)).outcome == .refused)
        try await site.expectUntouched()
    }

    @Test func `without a whole copy of its record the worktree stays`() async throws {
        let site = try await RemovalSite(), record = try #require(WorktreeRecords.record(of: site.place))
        // Git does not need it to answer.
        try "text".write(toFile: record + "/COMMIT_EDITMSG", atomically: true, encoding: .utf8)
        try #require(chmod(record + "/COMMIT_EDITMSG", 0) == 0)
        #expect(try await site.remove(site.maker()).outcome == .refused)
        try await site.expectUntouched()
    }

    enum Half: CaseIterable { case cut, whole, moved, pruned, strange }

    /// Only a copy of what Git still has goes away.
    @Test(arguments: Half.allCases)
    func `a copy that a service left halfway goes away only when it has nothing more`(half: Half) async throws {
        let site = try await RemovalSite(), record = try #require(WorktreeRecords.record(of: site.place))
        let copy = site.place + "/" + RecordCopy.name, files = FileManager.default
        try site.leaveHalfway { departure in
            if half == .cut || half == .whole {
                let room = (departure.place as NSString).deletingLastPathComponent + "/" + RecordCopy.name
                try #require(RecordCopy.make(of: record, at: room))
                if half == .cut { try #require(truncate(room + "/index", 7) == 0 && unlink(room + "/HEAD") == 0) }
                return
            }
            try #require(departure.pack(record) && !isPresent(departure.place + "/.git"))
            if half == .strange { try Data("x".utf8).write(to: URL(filePath: departure.place + "/" + RecordCopy.name + "/index")) }
            if half == .pruned { try files.moveItem(atPath: record, toPath: site.disk.base + "/pruned") }
        }
        #expect(await site.maker().recover().isEmpty)
        #expect(try RemovalSite.ownEntries(site.place) == site.files && site.rooms().isEmpty)
        switch half {
        case .cut, .whole, .moved: try await site.expectUntouched()
        case .strange: #expect(try files.contentsOfDirectory(atPath: copy) == ["index"])
        // It is the only one now.
        case .pruned:
            let pruned = try RemovalSite.entries(site.disk.base + "/pruned").mapValues(\.data)
            #expect(try RemovalSite.entries(copy).mapValues(\.data) == pruned)
        }
    }

    /// Nothing that Swift or macOS would do at the end of a process happens.
    @Test(arguments: [RemovalSite.Step.afterLeaving, .afterCopy, .afterPointer, .beforeTrash, .afterTrash])
    func `a service that is killed leaves the worktree whole, and the next one finishes`(step: RemovalSite.Step) async throws {
        let site = try await RemovalSite()
        try await killRemoval(of: site, at: step)
        #expect(try site.whole() == [step == .afterTrash ? .trash : .waiting] && site.journal.names().count == 1)
        #expect(await site.maker().recover().isEmpty)
        if step != .afterTrash { return try await site.expectUntouched() }
        #expect(try site.whole() == [.trash] && site.rooms().isEmpty && site.journal.names().isEmpty)
        #expect(await site.disk.worktrees(site.project).first { $0.path == site.place }?.folder == .missing)
    }

    /// The person may take it out of the Trash at any time. Without any care, Git would delete it with the ignored files.
    @Test(arguments: ["back", "fails", "nothing", "another", "moved", "deleted"])
    func `after the Trash, what goes wrong with Git deletes nothing`(what: String) async throws {
        let site = try await RemovalSite(), real = site.disk.git.executable
        try await site.disk.run(site.project, "worktree", "add", "-b", "outra", site.disk.base + "/trees/outra")
        let step = switch what {
        case "back": """
            /bin/mv '\(site.trashed)' '\(site.place)'
            /bin/mv '\(site.place)/\(RecordCopy.name)/\(RecordCopy.pointer)' '\(site.place)/.git'
            /bin/rm -r '\(site.place)/\(RecordCopy.name)'
            """
        case "fails": "exit 1"
        case "nothing": "exit 0"
        case "another": "git \"$@\"; /bin/rm -r '\(site.project)/.git/worktrees/outra'; exit 0"
        case "moved": "git -C '\(site.project)' update-ref refs/heads/feat/exportar main~1"
        default: "git \"$@\"; git -C '\(site.project)' branch -D feat/exportar; exit 0"
        }
        let outcome = try await site.remove(site.maker(git: site.disk.git(at: "worktree remove", step))).outcome
        #expect(outcome == .trashed(branch: "feat/exportar"))
        #expect(try site.whole() == [what == "back" ? .home : .trash])
        #expect(try site.rooms().isEmpty && site.journal.names().isEmpty)
        let left = await site.disk.worktrees(site.project).first { $0.path == site.place }
        #expect(left?.folder == ["back": .ready, "fails": .missing, "nothing": .missing][what])
        guard what == "back" else { return }
        try await site.expectUntouched()
        // And this is what it is about.
        let remove = ["-C", site.project, "worktree", "remove", "--", site.place]
        #expect(try await runToEnd(real, remove, environment: ["HOME": site.disk.base]).code == 0)
        #expect(!isPresent(site.place))
    }

    // MARK: What the last service left

    enum Forgery: CaseIterable { case otherNumber, otherName, relative, dots, linkAbove, roomIsLink, notJSON, newer, large, noRoom, noDisk }

    /// Any program of the person can write in the folder of the service.
    @Test(arguments: Forgery.allCases)
    func `a record that somebody changed moves nothing`(forgery: Forgery) async throws {
        let site = try await RemovalSite(), disk = site.disk, id = UUID(), files = FileManager.default
        let room = disk.base + "/trees/.nexo-removing-" + id.uuidString.lowercased()
        mkdir(room, 0o700)
        try files.moveItem(atPath: site.place, toPath: room + "/exportar")
        var info = stat(), name = id.uuidString.lowercased() + ".json", folder = site.place
        try #require(lstat(room + "/exportar", &info) == 0)
        var number = UInt64(info.st_ino), version = 1, text: String?
        switch forgery {
        case .otherNumber: number += 1
        case .otherName: name = UUID().uuidString.lowercased() + ".json"
        case .relative: folder = "trees/exportar"
        case .dots: folder = try disk.folder("trees/x") + "/../exportar"
        case .linkAbove:
            try files.createSymbolicLink(atPath: disk.base + "/link", withDestinationPath: disk.base)
            folder = disk.base + "/link/trees/exportar"
        case .roomIsLink:
            try files.moveItem(atPath: room, toPath: disk.base + "/elsewhere")
            try files.createSymbolicLink(atPath: room, withDestinationPath: disk.base + "/elsewhere")
        case .notJSON: text = "{"
        case .newer: version = 2
        case .large: text = String(repeating: " ", count: 1 << 20)
        case .noRoom: folder = disk.base + "/trees/outra"
        case .noDisk: folder = "/Volumes/nexo-none/exportar"
        }
        try site.journal.write(name, Data((text ?? """
        {"version":\(version),"folder":"\(folder)","number":\(number),"phase":"leaving"}
        """).utf8))
        let before = try disk.contents(disk.base + "/trees"), stranded = await site.maker().recover()
        #expect(try disk.contents(disk.base + "/trees") == before && !isPresent(site.place))
        let expected: [StrandedFolder] = switch forgery {
        case .otherNumber, .roomIsLink: [StrandedFolder(folder: folder, place: room + "/exportar")]
        // The disk may be back in another day.
        case .otherName, .linkAbove, .noRoom, .noDisk: [StrandedFolder(folder: folder, place: nil)]
        case .relative, .dots, .notJSON, .large, .newer: []
        }
        #expect(stranded == expected)
        let isBroken = [.relative, .dots, .notJSON, .large].contains(forgery)
        #expect(site.journal.names() == [name + (isBroken ? ".corrupted" : "")])
    }

    @Test func `a record of a worktree on its way out is not one that was left`() async throws {
        let site = try await RemovalSite(), reached = Flag(), released = Flag()
        let maker = site.maker(site.moves { step in
            guard step == .beforeTrash else { return }
            reached.set()
            while !released.isSet { usleep(10_000) }
        }), found = try #require(await site.look().found), (place, claim) = (site.place, site.claim)
        let removing = Task { await maker.remove(found, place, claim) { _ in nil } }
        try #require(await waitUntil { reached.isSet })
        #expect(await maker.recover().isEmpty)
        #expect(try site.whole() == [.waiting])
        released.set()
        #expect(await removing.value.outcome == .removed(branch: "feat/exportar"))
    }
}
