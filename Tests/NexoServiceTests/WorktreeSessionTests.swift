import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// The terminals opened in a worktree, when another one, or nothing, is in its folder in the next service. With the Git of
/// this Mac and fake shells.
///
/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(2))) final class WorktreeSessionTests {
    private let store = StoreFolder()
    private let disk: Disk

    init() throws { disk = try Disk() }

    deinit { store.cleanUp() }

    /// While `isOn`, no shell opens.
    private final class Refusal: Sendable {
        private let state = Mutex(false)
        var isOn: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    /// One life of the service.
    private struct Life {
        let core: ServiceCore
        let client: NexoClient
        let inbox: Inbox
        let shells: Factory
        let refusal: Refusal
        let inspectedGit: Flag

        func open(_ folder: String, _ claim: WorktreeClaim? = nil) async throws -> TerminalID {
            let id = TerminalID()
            _ = try await client.request(.open(
                id: id, project: UUID(), folder: folder, expectedBranch: nil, worktree: claim, grid: defaultGrid
            ), as: TerminalState.self)
            return id
        }

        func attach(_ id: TerminalID) async throws { _ = try await client.request(.attach(id), as: TerminalState.self) }

        /// Every folder that is back gets its shells first.
        func list() async throws -> [TerminalState] { try await client.request(.list, as: Session.self).terminals }

        func quit() async throws {
            try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        }
    }

    /// Nothing here depends on how fast this Mac is. `check` stands for the disk.
    private func start(check: WorktreeChecking? = nil) throws -> Life {
        let shells = Factory(), refusal = Refusal(), inspectedGit = Flag()
        let reader = WorktreeReader(git: nil, timeout: .seconds(30))
        let inspector = FolderInspector(git: disk.git, presenceTimeout: .seconds(60), gitPatience: .seconds(60))
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, store: TerminalStore(folder: store.url),
            timing: .init(listLimit: .seconds(60)), git: LocalGit(timeout: .seconds(30)), power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in
                if refusal.isOn { throw .shellFailedToOpen }
                return shells.create(queue, folder: folder)
            },
            inspectFolder: { folder, check in
                if check != .presence { inspectedGit.set() }
                return await inspector.inspect(folder, check)
            },
            lookInto: { await inspector.look(into: $0) },
            checkWorktree: check ?? { await reader.isStill($0, $1) }, findPlace: { await reader.place(of: $0, in: $1) },
            maker: WorktreeMaker(git: disk.git, limits: patient)
        )
        let (client, inbox) = try window(core)
        return Life(
            core: core, client: client, inbox: inbox, shells: shells, refusal: refusal, inspectedGit: inspectedGit
        )
    }

    /// What the window has of this worktree.
    private func claim(_ folder: String, from project: String) async throws -> WorktreeClaim {
        let report = await WorktreeReader(git: disk.git, timeout: .seconds(30)).read(project)
        guard case .repository(let worktrees, _) = report else { throw NexoError.invalidResponse }
        let identity = try #require(worktrees.first { $0.path == folder }?.identity)
        return WorktreeClaim(project: project, identity: identity)
    }

    /// A project, and a worktree of it out of its folder.
    private func project(_ name: String = "exportar") async throws -> (folder: String, place: String, claim: WorktreeClaim) {
        let (folder, _) = try await disk.repository("app"), place = disk.base + "/" + name
        try await disk.run(folder, "worktree", "add", "-b", "feat/" + name, place)
        return (folder, place, try await claim(place, from: folder))
    }

    private func move(_ old: String, to new: String) throws { try FileManager.default.moveItem(atPath: old, toPath: new) }

    @Test(arguments: [WorktreeCreation.lockReason, WorktreeCreation.copyLockReason])
    func openingWithoutAClaimAfterInterruptedCreation(reason: String) async throws {
        let (folder, place, _) = try await project()
        try await disk.run(folder, "worktree", "lock", "--reason", reason, place)
        let life = try start()
        defer { life.client.close() }
        if reason == WorktreeCreation.copyLockReason {
            await #expect(throws: NexoError.invalidFolder) { _ = try await life.open(place) }
        } else {
            _ = try await life.open(place)
            #expect(life.shells.created.count == 1)
        }
    }

    enum Change: CaseIterable { case another, nothing, plainFolder, otherRepository }

    @Test(arguments: Change.allCases)
    func `a terminal gets a shell only in its own worktree, and waits until it is back`(what: Change) async throws {
        let (folder, place, claim) = try await project(), inside = try disk.folder("exportar/api")
        let outside = try disk.folder("avulsa"), away = disk.base + "/longe"
        let first = try start(), top = try await first.open(place, claim)
        for path in [inside, outside] {
            _ = try await first.open(place, claim)
            let shell = try #require(first.shells.created.last)
            shell.folder = path
        }
        try await first.attach(top)
        first.shells.created[0].emit("from before\r\n")
        try #require(await waitUntil { await first.inbox.text[top]?.contains("from before") == true })
        try await first.quit()

        try await disk.run(folder, "worktree", "move", place, away)
        switch what {
        case .another: try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)
        case .nothing: break
        case .plainFolder: _ = try disk.folder("exportar")
        case .otherRepository: _ = try await disk.repository("exportar")
        }
        if what != .nothing { _ = try disk.folder("exportar/api") }

        let second = try start()
        for _ in 0..<2 {
            let states = try await second.list()
            #expect(states.map(\.situation) == [.folderMissing, .folderMissing, .live])
            #expect(states.map(\.folder) == [place, inside, outside])
        }
        // The history of a large repository would hold the shells.
        #expect(!second.inspectedGit.isSet)
        // The one that had left the worktree has nothing to do with it.
        #expect(second.shells.created.map(\.folder) == [outside])
        try await second.attach(top)
        #expect(await waitUntil { await second.inbox.text[top]?.contains("from before") == true })
        #expect(await second.inbox.text[top]?.contains("Sessão restaurada") == false)

        switch what {
        case .another: try await disk.run(folder, "worktree", "remove", place)
        case .nothing: break
        case .plainFolder, .otherRepository: try FileManager.default.removeItem(atPath: place)
        }
        try await disk.run(folder, "worktree", "move", away, place)
        #expect(try await second.list().map(\.situation) == [.live, .live, .live])
        #expect(Set(second.shells.created.map(\.folder)) == [place, inside, outside])
        #expect(await waitUntil { await second.inbox.text[top]?.contains("Sessão restaurada") == true })
    }

    /// How macOS may write the folder that Git has as `Projetos/exportar`.
    enum Spelling: CaseIterable {
        case letters, link

        /// Only a disk that ignores case has the first one.
        static let onThisDisk = allCases.filter { $0 == .link || FileManager.default.fileExists(atPath: "/PRIVATE/TMP") }
        var folder: String { self == .letters ? "projetos" : "atalho" }
    }

    @Test(arguments: Spelling.onThisDisk)
    func `a folder that macOS writes in another way is still the one of the worktree`(spelling: Spelling) async throws {
        let (folder, _) = try await disk.repository("app"), place = try disk.folder("Projetos") + "/exportar"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", place)
        _ = try disk.folder("Projetos/exportar/api")
        if spelling == .link {
            let link = disk.base + "/atalho"
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: disk.base + "/Projetos")
        }
        let shown = disk.base + "/" + spelling.folder + "/exportar", away = disk.base + "/longe"
        let first = try start(), claim = try await claim(place, from: folder)
        for path in [shown, shown + "/api"] {
            _ = try await first.open(place, claim)
            let shell = try #require(first.shells.created.last)
            shell.folder = path
        }
        try await first.quit()
        try await disk.run(folder, "worktree", "move", place, away)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)
        _ = try disk.folder("Projetos/exportar/api")

        let second = try start(), states = try await second.list()
        #expect(states.map(\.situation) == [.folderMissing, .folderMissing] && second.shells.created.isEmpty)
        #expect(states.map(\.folder) == [shown, shown + "/api"])
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "move", away, place)
        #expect(try await second.list().map(\.situation) == [.live, .live])
    }

    @Test func `a folder is found in another by the disk, and by its name when it is gone`() throws {
        let place = try disk.folder("Projetos"), link = disk.base + "/atalho"
        _ = try disk.folder("Projetos/loja/api")
        _ = try disk.folder("Projetos/loja-2")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: place)
        for (path, folder, rest) in [
            ("/loja", "/loja", ""), ("/loja/api", "/loja", "/api"), ("/loja-2", "/loja", nil), ("", "/loja", nil),
            ("/gone/api", "/gone", "/api"), ("/gone-2", "/gone", nil), ("/gone", "/loja", nil), ("/loja", "/gone", nil),
        ] as [(String, String, String?)] {
            #expect(FolderPlace.rest(of: place + path, in: place + folder) == rest, "\(path) in \(folder)")
            #expect(FolderPlace.rest(of: link + path, in: place + folder) == rest, "\(path) through a link, in \(folder)")
            #expect(FolderPlace.rest(of: place + path, in: link + folder) == rest, "\(path) in \(folder), through a link")
        }
        #expect(FolderPlace.rest(of: place, in: "/") == place && FolderPlace.rest(of: "/", in: place) == nil)
        #expect(["/a/", "/a//", "/a", "/"].map(FolderPlace.normal) == ["/a", "/a", "/a", "/"])
    }

    @Test func `the main worktree is told from another repository, also after the project moves`() async throws {
        let (main, place, _) = try await project(), old = disk.base + "/app-antigo"
        let first = try start()
        _ = try await first.open(main, try await claim(main, from: place))
        try await first.quit()

        try move(main, to: old)
        _ = try await disk.repository("app")
        let second = try start()
        #expect(try await second.list().map(\.situation) == [.folderMissing])
        #expect(second.shells.created.isEmpty)
        try FileManager.default.removeItem(atPath: main)
        try move(old, to: main)
        #expect(try await second.list().map(\.situation) == [.live])
        try await second.quit()

        try await disk.run(main, "worktree", "move", place, disk.base + "/novo")
        #expect(try await start().list().map(\.situation) == [.live])
    }

    @Test func `when nobody can tell, the terminal waits as for a folder that does not answer`() async throws {
        let (_, place, claim) = try await project(), first = try start()
        _ = try await first.open(place, claim)
        try await first.quit()

        let answers = Flag(), second = try start(check: { _, _ in answers.isSet })
        #expect(try await second.list().map(\.situation) == [.folderMissing])
        #expect(second.shells.created.isEmpty)
        answers.set()
        #expect(try await second.list().map(\.situation) == [.live])
    }

    @Test func `a check that takes long holds only the terminals of that worktree`() async throws {
        let (folder, place, claim) = try await project(), other = disk.base + "/busca", first = try start()
        try await disk.run(folder, "worktree", "add", "-b", "feat/busca", other)
        _ = try await first.open(place, claim)
        _ = try await first.open(other, try await self.claim(other, from: folder))
        try await first.quit()

        let answers = Flag(), second = try start(check: { folder, _ in
            while folder == place, !answers.isSet { try? await Task.sleep(for: .milliseconds(5)) }
            return true
        })
        defer { answers.set() }
        let listing = Task { try await second.list() }
        #expect(await waitUntil { second.shells.created.map(\.folder) == [other] })
        answers.set()
        #expect(try await listing.value.map(\.situation) == [.live, .live])
        #expect(second.shells.created.map(\.folder) == [other, place])
    }

    @Test func `an answer that comes after the person chose another folder changes nothing`() async throws {
        let (_, place, claim) = try await project(), chosen = try disk.folder("avulsa")
        let first = try start(), id = try await first.open(place, claim)
        try await first.quit()

        let answers = Flag(), asked = Mutex(0), second = try start(check: { folder, _ in
            guard folder == place else { return false }
            asked.withLock { $0 += 1 }
            while !answers.isSet { try? await Task.sleep(for: .milliseconds(5)) }
            return true
        })
        defer { answers.set() }
        let listing = Task { try await second.list() }
        try #require(await waitUntil { asked.withLock { $0 } == 1 })
        let late = Task { try await second.client.request(.reopen(id, folder: place), as: TerminalState.self) }
        try #require(await waitUntil { asked.withLock { $0 } == 2 })
        _ = try await second.client.request(.reopen(id, folder: chosen, isChosen: true), as: TerminalState.self)
        // Nobody typed in it, so the terminal is there without a shell.
        try #require(second.shells.created.first).exit()
        try #require(await waitUntil { await second.inbox.states(id).last?.situation == .shellFailed })

        answers.set()
        await #expect(throws: NexoError.shellFailedToOpen) { try await late.value }
        let states = try await listing.value
        #expect(states.map(\.situation) == [.shellFailed] && states.map(\.folder) == [chosen])
        #expect(second.shells.created.map(\.folder) == [chosen])
    }

    @Test func `where macOS does not let Nexo in, the shell is what failed, and trying again opens it`() async throws {
        // `Disk` gives this one its permissions back.
        let (folder, place, claim) = try await project("closed"), first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        try #require(chmod(place, 0) == 0)

        let second = try start()
        #expect(try await second.list().map(\.situation) == [.shellFailed])
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await second.client.request(.reopen(id, folder: place), as: TerminalState.self)
        }
        // Not even for the person, and it is still of that worktree.
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await second.client.request(.reopen(id, folder: place, isChosen: true), as: TerminalState.self)
        }
        #expect(second.shells.created.isEmpty)
        try #require(chmod(place, 0o700) == 0)
        let away = disk.base + "/longe"
        try await disk.run(folder, "worktree", "move", place, away)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)
        await #expect(throws: NexoError.invalidFolder) {
            try await second.client.request(.reopen(id, folder: place), as: TerminalState.self)
        }
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "move", away, place)
        #expect(try await second.client.request(.reopen(id, folder: place), as: TerminalState.self).situation == .live)
    }

    @Test(arguments: [false, true])
    func `a chosen folder where the shell does not open leaves the terminal in its worktree`(isElsewhere: Bool) async throws {
        let (folder, place, claim) = try await project(), first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)
        let chosen = isElsewhere ? try disk.folder("avulsa") : place

        let second = try start()
        _ = try await second.list()
        second.refusal.isOn = true
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await second.client.request(.reopen(id, folder: chosen, isChosen: true), as: TerminalState.self)
        }
        second.refusal.isOn = false
        let state = try #require(try await second.list().first)
        #expect(state.situation == (isElsewhere ? .folderMissing : .shellFailed) && state.folder == place)
        #expect(second.shells.created.isEmpty)
        try await second.quit()

        let third = try start()
        #expect(try await third.list().map(\.situation) == [.folderMissing])
        _ = try await third.client.request(.reopen(id, folder: chosen, isChosen: true), as: TerminalState.self)
        #expect(third.shells.created.map(\.folder) == [chosen])
    }

    @Test func `with Nexo open, the shell that was there stays, and the next one waits for the worktree`() async throws {
        let (folder, place, claim) = try await project(), away = disk.base + "/longe"
        let first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        let second = try start()
        #expect(try await second.list().map(\.situation) == [.live])

        try await disk.run(folder, "worktree", "move", place, away)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)
        #expect(try await second.list().map(\.situation) == [.live])
        #expect(second.shells.created.count == 1 && !second.shells.created[0].terminated)

        // Nobody typed in it, so the terminal stays without a shell.
        second.shells.created[0].exit()
        #expect(await waitUntil { await second.inbox.states(id).last?.situation == .shellFailed })
        await #expect(throws: NexoError.invalidFolder) {
            try await second.client.request(.reopen(id, folder: place), as: TerminalState.self)
        }
        #expect(await waitUntil { await second.inbox.states(id).last?.situation == .folderMissing })
        #expect(second.shells.created.count == 1)

        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "move", away, place)
        #expect(try await second.list().map(\.situation) == [.live])
        #expect(second.shells.created.map(\.folder) == [place, place])
    }

    @Test func `the person may choose the folder even with another worktree in it, and it stays chosen`() async throws {
        let (folder, place, claim) = try await project(), first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)

        let second = try start()
        #expect(try await second.list().map(\.situation) == [.folderMissing])
        let state = try await second.client.request(.reopen(id, folder: place, isChosen: true), as: TerminalState.self)
        #expect(state.situation == .live && state.folder == place)
        try await second.quit()
        #expect(try await start().list().map(\.situation) == [.live])
    }

    @Test func `a terminal goes with its worktree to the folder the person shows`() async throws {
        let (folder, place, claim) = try await project(), moved = disk.base + "/novo"
        let first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        try await disk.run(folder, "worktree", "move", place, moved)

        let second = try start()
        #expect(try await second.list().map(\.situation) == [.folderMissing])
        _ = try await second.client.request(.reopen(id, folder: moved, isChosen: true), as: TerminalState.self)
        #expect(second.shells.created.map(\.folder) == [moved])
        try await second.quit()

        // It is still of that worktree, and not of whatever comes to the new folder.
        try await disk.run(folder, "worktree", "remove", moved)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", moved)
        #expect(try await start().list().map(\.situation) == [.folderMissing])
    }

    enum Ending: CaseIterable { case close, quit, otherBuild }

    @Test(arguments: Ending.allCases)
    func `a terminal that waits for its worktree has nothing to ask about, and a job behind another shell does`(
        ending: Ending
    ) async throws {
        let (folder, place, claim) = try await project(), first = try start()
        let waiting = try await first.open(place, claim), busy = try await first.open(folder)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)

        let second = try start(), client = second.client
        #expect(try await second.list().map(\.situation) == [.folderMissing, .live])
        let shell = try #require(second.shells.created.first)
        shell.job = .program(name: "sleep", agent: nil)
        shell.jobGroups = [700]
        // A shell that is there stays, with what it has behind it.
        let state = try await client.request(.reopen(busy, folder: folder), as: TerminalState.self)
        #expect(state.situation == .live && state.pid == shell.pid)
        #expect(second.shells.created.count == 1 && !shell.terminated)

        switch ending {
        case .close:
            #expect(try await client.request(.close(waiting, evenIfRunning: false), as: CloseResult.self) == .closed)
            let answer = try await client.request(.close(busy, evenIfRunning: false), as: CloseResult.self)
            #expect(answer == .busy(program: "sleep", folder: folder))
            return
        case .quit:
            let answer = try await client.request(.quit(confirmed: []), as: QuitResult.self)
            #expect(answer == .busy([RunningProgram(id: busy, program: "sleep", folder: folder)]))
            #expect(try await client.request(.quit(confirmed: [busy]), as: QuitResult.self) == .ended)
        case .otherBuild:
            let snapshot = await second.core.replacementSnapshot()
            #expect(await second.core.endForReplacement(authorizedBy: { [snapshot] }) == .ended)
        }
        #expect(shell.terminated)
        // It went to the disk still waiting for the same worktree.
        #expect(try await start().list().map(\.situation) == [.folderMissing, .live])
    }

    /// The person showed only where the project is.
    @Test(arguments: [false, true])
    func `with the project in another place, a terminal gets a shell there only in its own worktree`(isSame: Bool) async throws {
        let (folder, _) = try await disk.repository("app"), old = folder + "/trees/exportar", away = disk.base + "/longe"
        try await disk.run(folder, "worktree", "add", "-b", "feat/exportar", old)
        let first = try start(), id = try await first.open(old, try await claim(old, from: folder))
        try await first.quit()

        let moved = disk.base + "/novo", place = moved + "/trees/exportar"
        if !isSame { try await disk.run(folder, "worktree", "move", old, away) }
        try move(folder, to: moved)
        if isSame {
            try await disk.run(moved, "worktree", "repair", place)
        } else {
            try await disk.run(moved, "worktree", "add", "-b", "feat/outra", place)
        }

        let second = try start()
        #expect(try await second.list().map(\.situation) == [.folderMissing])
        for path in [place, place + "/"] {
            let request = Request.reopen(id, folder: path)
            if isSame {
                let state = try await second.client.request(request, as: TerminalState.self)
                #expect(state.situation == .live && state.folder == place)
            } else {
                await #expect(throws: NexoError.invalidFolder) {
                    try await second.client.request(request, as: TerminalState.self)
                }
                let state = try #require(try await second.list().first)
                #expect(state.situation == .folderMissing && state.folder == old)
            }
        }
        #expect(second.shells.created.map(\.folder) == (isSame ? [place] : []))
        guard isSame else { return }

        // It went along, and is still told from the next one.
        try await second.quit()
        try await disk.run(moved, "worktree", "remove", place)
        try await disk.run(moved, "worktree", "add", "-b", "feat/outra", place)
        #expect(try await start().list().map(\.situation) == [.folderMissing])
    }

    @Test func `a worktree made in the folder of one that left gets only its own terminals`() async throws {
        let (folder, place, claim) = try await project(), first = try start()
        _ = try await first.open(place, claim)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", "--force", place)
        try await disk.run(folder, "branch", "-D", "feat/exportar")

        let second = try start()
        let plan = WorktreePlan(project: folder, start: .new(branch: "feat/exportar", from: .branch("main")), folder: place)
        guard case .created(let made) = try await second.client.request(.createWorktree(plan), as: WorktreeOutcome.self)
        else { throw NexoError.invalidResponse }
        #expect(try await second.list().map(\.situation) == [.folderMissing] && second.shells.created.isEmpty)
        _ = try await second.open(place, WorktreeClaim(project: folder, identity: made.identity))
        try await second.quit()

        let third = try start()
        #expect(try await third.list().map(\.situation) == [.folderMissing, .live] && third.shells.created.count == 1)
        try await third.quit()
    }

    @Test func `a slash at the end does not make it another folder`() async throws {
        let (folder, place, claim) = try await project(), first = try start(), id = try await first.open(place, claim)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)

        let second = try start()
        _ = try await second.list()
        await #expect(throws: NexoError.invalidFolder) {
            try await second.client.request(.reopen(id, folder: place + "/"), as: TerminalState.self)
        }
        #expect(second.shells.created.isEmpty)
        let request = Request.reopen(id, folder: place + "/", isChosen: true)
        #expect(try await second.client.request(request, as: TerminalState.self).folder == place)
    }

    @Test func `without the identity of a worktree only the folder counts, as in the records of before`() async throws {
        let (folder, place, claim) = try await project(), plain = try disk.folder("avulsa"), first = try start()
        _ = try await first.open(place, claim)
        _ = try await first.open(place, WorktreeClaim(project: folder, identity: nil))
        _ = try await first.open(place)
        _ = try await first.open(plain)
        try await first.quit()
        try await disk.run(folder, "worktree", "remove", place)
        try await disk.run(folder, "worktree", "add", "-b", "feat/outra", place)

        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.list)) as? [String: Any])
        var records = try #require(json["terminals"] as? [[String: Any]])
        #expect(records.map { $0["origin"] != nil } == [true, false, false, false])
        records[0]["origin"] = nil
        json["terminals"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: store.list)
        #expect(try await start().list().map(\.situation) == [.live, .live, .live, .live])
    }
}
