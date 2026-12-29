import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoStorage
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
    let files: [String: String]
    let commit: String

    var trash: String { disk.base + "/trash" }
    var trashed: String { trash + "/exportar" }
    var journal: PrivateFolder { PrivateFolder(URL(filePath: disk.base + "/service")).subfolder("removals") }

    init() async throws {
        disk = try Disk()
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
        files = try disk.files(place)
        commit = try await disk.run(place, "rev-parse", "HEAD")
    }

    static func identity(of place: String, _ disk: Disk, _ project: String) async throws -> String {
        try #require(await disk.worktrees(project).first { $0.path == place }?.identity)
    }

    /// The moves of the app, with the Trash of the test. `step` hears of each one before and after it.
    func moves(_ step: @escaping @Sendable (Step) -> Void = { _ in }, refusesTrash: Bool = false) -> FolderMoves {
        let real = FolderMoves(), trash = trash, moved = Mutex(0)
        return FolderMoves(
            rename: { from, to, name in
                let isFirst = moved.withLock { $0 += 1; return $0 == 1 }
                step(isFirst ? .beforeLeaving : .beforeComingBack)
                let answer = real.rename(from, to, name)
                step(isFirst ? .afterLeaving : .afterComingBack)
                return answer
            },
            trash: { path in
                step(.beforeTrash)
                if refusesTrash { throw NexoError.storageFailed }
                try FileManager.default.moveItem(atPath: path, toPath: trash + "/" + (path as NSString).lastPathComponent)
                step(.afterTrash)
            }
        )
    }

    enum Step: CaseIterable, Sendable {
        case beforeLeaving, afterLeaving, beforeTrash, afterTrash, beforeGit, afterGit, beforeComingBack, afterComingBack
    }

    func maker(_ moves: FolderMoves? = nil, git: GitCommand? = nil) -> WorktreeMaker {
        WorktreeMaker(git: git ?? disk.git, limits: patient, journal: journal, moves: moves ?? self.moves())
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
            if let path, isPresent(path), try disk.files(path) == files { places.append(place) }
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

extension WorktreeRemoval.Look {
    var problem: RemovalProblem? { if case .blocked(let problem, _) = self { problem } else { nil } }
    var found: WorktreeRemoval.Found? { if case .found(let found) = self { found } else { nil } }
}

extension WorktreeMaker.Removal {
    var outcome: RemovalOutcome? { if case .ended(let outcome) = self { outcome } else { nil } }
    var look: WorktreeRemoval.Look? { if case .changed(let look) = self { look } else { nil } }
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

    @Test func `what a link inside it leads to stays, and so does a commit that only this worktree remembered`() async throws {
        let site = try await RemovalSite(), disk = site.disk, outside = try disk.folder("outside")
        try "x".write(toFile: outside + "/file", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: site.place + "/node_modules/out", withDestinationPath: outside)
        try await disk.run(site.place, "commit", "--allow-empty", "-m", "lost")
        try await disk.run(site.place, "reset", "--hard", "HEAD~1")
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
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

    // MARK: What is not

    enum Reason: String, CaseIterable, Sendable {
        case staged, unstaged, deleted, untracked, hiddenUntracked, both, stashConflict
        case merge, mergeConflict, rebase, cherryPick, bisect, assumeUnchanged, skipWorktree, sparse, submodule
        case cleanFilter, processFilter, includeIf, partial, locked, unfinished, detached, unborn, indexLock
        case repository, bareRepository, worktree, gone, replaced, link, main, projectInside, unknownIdentity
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
        /// Git stops halfway, and says that it failed.
        func stop(_ arguments: String...) async throws {
            let answer = try await runToEnd(
                disk.git.executable, ["-C", place, "-c", "user.name=Test", "-c", "user.email=test"] + arguments,
                environment: ["HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
            )
            try #require(answer.code != 0)
        }
        var claim = site.claim, folder = place, expected: RemovalProblem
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
            try await stop("stash", "pop")
            expected = .changes(files: 1, untracked: 0)
        case .merge:
            try await disk.run(site.project, "commit", "--allow-empty", "-m", "other")
            try await disk.run(place, "commit", "--allow-empty", "-m", "own")
            try await disk.run(place, "merge", "--no-commit", "--no-ff", "main")
            expected = .operationUnderway
        case .mergeConflict, .rebase, .cherryPick:
            try await commit(site.project, "theirs")
            try await commit(place, "own")
            try await stop(reason == .rebase ? "rebase" : reason == .cherryPick ? "cherry-pick" : "merge", "main")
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
        case .submodule:
            try await disk.run(place, "update-index", "--add", "--cacheinfo", "160000,\(site.commit),module")
            try await disk.run(place, "commit", "-m", "module")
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
            try Data().write(to: URL(filePath: try #require(WorktreeRecords.record(of: place)) + "/index.lock"))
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
        let isBack = [.beforeComingBack, .afterComingBack].contains(step)
        let moves = site.moves({ if $0 == step { reached.set(); while true { sleep(1000) } } }, refusesTrash: isBack)
        let first = site.maker(moves, git: git), found = try #require(await site.look().found)
        let (place, claim) = (site.place, site.claim)
        let removing = Task { await first.remove(found, place, claim) { _ in nil } }
        try #require(await waitUntil { reached.isSet || isPresent(note) })

        let isGone = [.afterTrash, .beforeGit, .afterGit].contains(step)
        let expected: RemovalSite.Place = switch step {
        case .beforeLeaving, .afterComingBack: .home
        case .afterLeaving, .beforeTrash, .beforeComingBack: .waiting
        case .afterTrash, .beforeGit, .afterGit: .trash
        }
        #expect(try site.whole() == [expected])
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
        let moves = leaves ? site.moves(refusesTrash: true) : FolderMoves(rename: { _, _, _ in EPERM }, trash: { _ in
            try Data().write(to: URL(filePath: trash + "/never"))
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

    @Test func `another folder that comes to the place in the last moment goes back too`() async throws {
        let site = try await RemovalSite(), place = site.place, away = site.disk.base + "/away"
        let removal = try await site.remove(site.maker(site.moves { step in
            guard step == .beforeLeaving else { return }
            rename(place, away)
            mkdir(place, 0o700)
            try? Data("theirs".utf8).write(to: URL(filePath: place + "/file"))
        }))
        #expect(removal.look?.problem == .gone)
        #expect(FileManager.default.contents(atPath: place + "/file") == Data("theirs".utf8))
        #expect(try site.disk.files(away) == site.files)
        #expect(try site.rooms().isEmpty && site.journal.names().isEmpty && !isPresent(site.trashed))
    }

    @Test func `with something else in its place it waits, whole, and every service says where until it can go back`() async throws {
        let site = try await RemovalSite(), place = site.place
        let outcome = try await site.remove(site.maker(site.moves({ step in
            guard step == .beforeTrash else { return }
            mkdir(place, 0o700)
            try? Data("theirs".utf8).write(to: URL(filePath: place + "/file"))
        }, refusesTrash: true))).outcome
        let stranded = StrandedFolder(folder: place, place: try #require(try site.waiting()))
        #expect(outcome == .stranded(stranded))
        for _ in 0..<2 { #expect(await site.maker().recover() == [stranded]) }
        #expect(try site.disk.files(stranded.place) == site.files && site.disk.files(place).count == 1)

        try FileManager.default.removeItem(atPath: place)
        #expect(await site.maker().recover().isEmpty)
        try await site.expectUntouched()
    }

    @Test func `a worktree that the person takes from where it waits is no longer told`() async throws {
        let site = try await RemovalSite(), place = site.place
        _ = try await site.remove(site.maker(site.moves({ if $0 == .beforeTrash { mkdir(place, 0o700) } }, refusesTrash: true)))
        let waiting = try #require(try site.waiting()), taken = site.disk.base + "/taken"
        try FileManager.default.moveItem(atPath: waiting, toPath: taken)
        #expect(await site.maker().recover().isEmpty)
        #expect(try site.disk.files(taken) == site.files && site.rooms().isEmpty && site.journal.names().isEmpty)
    }

    /// The person may take it out of the Trash at any time. Without any care, Git would delete it with the ignored files.
    @Test(arguments: ["back", "fails", "nothing", "another", "moved", "deleted"])
    func `after the Trash, what goes wrong with Git deletes nothing`(what: String) async throws {
        let site = try await RemovalSite(), real = site.disk.git.executable
        try await site.disk.run(site.project, "worktree", "add", "-b", "outra", site.disk.base + "/trees/outra")
        let step = switch what {
        case "back": "/bin/mv '\(site.trashed)' '\(site.place)'"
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
        {"version":\(version),"folder":"\(folder)","number":\(number)}
        """).utf8))
        let before = try disk.contents(disk.base + "/trees"), stranded = await site.maker().recover()
        #expect(try disk.contents(disk.base + "/trees") == before && !isPresent(site.place))
        // Only these two still say where it is.
        let isStranded = [.otherNumber, .roomIsLink].contains(forgery)
        #expect(stranded == (isStranded ? [StrandedFolder(folder: folder, place: room + "/exportar")] : []))
        // The disk may be back in another day.
        #expect(site.journal.names().isEmpty == [.otherName, .noRoom].contains(forgery))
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
