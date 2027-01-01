import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// What a window may do to remove a worktree, and what the terminals have to say about it. With the Git of this Mac, fake
/// shells and a folder in the place of the Trash.
///
/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(2))) final class WorktreeRemovalSessionTests {
    private let store = StoreFolder()

    deinit { store.cleanUp() }

    /// Closed, whoever comes waits until it opens.
    private final class Gate: Sendable {
        private let isClosed = Mutex(false), waiting = Mutex(0)
        var arrivals: Int { waiting.withLock { $0 } }
        func close() { isClosed.withLock { $0 = true } }
        func open() { isClosed.withLock { $0 = false } }
        /// Blocks the thread of who moves the folders.
        func pass() {
            guard isClosed.withLock({ $0 }) else { return }
            waiting.withLock { $0 += 1 }
            while isClosed.withLock({ $0 }) { usleep(5000) }
        }
        func passSoon() async {
            guard isClosed.withLock({ $0 }) else { return }
            waiting.withLock { $0 += 1 }
            while isClosed.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// One life of the service.
    private struct Life {
        let core: ServiceCore
        let client: NexoClient
        let shells: Factory
        let site: RemovalSite
        /// Where the Trash waits, and where whoever asks for a folder does.
        let trash = Gate(), folders = Gate()
        /// Right before the last thing that brings a worktree back.
        let pointer = Gate()

        init(
            _ site: RemovalSite, store: URL? = nil, timing: ServiceCore.Timing = .init(listLimit: .seconds(60)), opens: Bool = true,
            refusesTrash: Bool = false, git: GitCommand? = nil, chats: ChatDesk? = nil, pause: @escaping @Sendable () -> Void = {},
            onFinish: @escaping @Sendable () -> Void = {},
            step: @escaping @Sendable (RemovalSite.Step, Factory) -> Void = { _, _ in }
        ) throws {
            let shells = Factory(), reader = WorktreeReader(git: nil, timeout: .seconds(30)), (trash, folders) = (trash, folders)
            let pointer = pointer
            let inspector = FolderInspector(git: nil, presenceTimeout: .seconds(60))
            let moves = site.moves({
                step($0, shells)
                if $0 == .beforeTrash { trash.pass() }
                if $0 == .beforePointerBack { pointer.pass() }
            }, refusesTrash: refusesTrash)
            core = ServiceCore(
                shell: { UserShell(path: "/bin/zsh", environment: [:]) }, store: store.map { TerminalStore(folder: $0, pause: pause) },
                idleTimeout: .milliseconds(100), timing: timing, onFinish: onFinish, git: LocalGit(timeout: .seconds(30)),
                power: FakePower(),
                opener: { _, folder, _, queue throws(NexoError) in
                    if !opens { throw .shellFailedToOpen }
                    return shells.create(queue, folder: folder)
                },
                inspectFolder: { folder, check in
                    let report = await inspector.inspect(folder, check)
                    await folders.passSoon()
                    return report
                },
                lookInto: { await inspector.look(into: $0) }, checkWorktree: { await reader.isStill($0, $1) },
                findPlace: { await reader.place(of: $0, in: $1) }, maker: site.maker(moves, git: git), chats: chats
            )
            (client, _) = try window(core)
            (self.shells, self.site) = (shells, site)
        }

        func open(_ folder: String, _ claim: WorktreeClaim? = nil, project: UUID = UUID()) async throws -> TerminalID {
            let id = TerminalID()
            _ = try await client.request(.open(
                id: id, project: project, folder: folder, expectedBranch: nil, worktree: claim, grid: defaultGrid
            ), as: TerminalState.self)
            return id
        }

        func look(_ client: NexoClient? = nil, projects: [String] = []) async throws -> RemovalReport {
            let request = Request.inspectRemoval(folder: site.place, worktree: site.claim, projects: projects)
            return try await (client ?? self.client).request(request, as: RemovalReport.self)
        }

        func ticket(_ client: NexoClient? = nil) async throws -> UUID {
            guard case .clean(let preview) = try await look(client) else { throw NexoError.invalidResponse }
            return preview.ticket
        }

        func remove(_ ticket: UUID, _ client: NexoClient? = nil) async throws -> RemovalOutcome {
            try await (client ?? self.client).request(.removeWorktree(ticket: ticket), as: RemovalOutcome.self)
        }

        func list() async throws -> Session { try await client.request(.list, as: Session.self) }
    }

    private let removed = RemovalOutcome.removed(branch: "feat/exportar")
    private func blocked(_ problem: RemovalProblem) -> RemovalReport { .blocked(problem, branch: "feat/exportar") }

    // MARK: The ticket

    @Test func `a ticket is good once, and only for the window that asked`() async throws {
        let site = try await RemovalSite(), life = try Life(site), (other, _) = try window(life.core)
        guard case .clean(let preview) = try await life.look() else { throw NexoError.invalidResponse }
        #expect(preview.branch == "feat/exportar" && preview.ignored == [".env", "node_modules/", "src/ação 1.log"])
        #expect(try await life.remove(preview.ticket, other) == .expired)
        #expect(try await life.remove(UUID()) == .expired)
        // That one took the place of the good one.
        #expect(try await life.remove(preview.ticket) == .expired)
        let old = try await life.ticket(), ticket = try await life.ticket()
        #expect(try await life.remove(old) == .expired)
        #expect(try await life.remove(ticket) == .expired)
        // The person was told no after this one.
        let early = try await life.ticket()
        _ = try site.disk.folder("trees/exportar/new")
        try Data().write(to: URL(filePath: site.place + "/new/file"))
        #expect(try await life.look() == blocked(.changes(files: 0, untracked: 1)))
        try FileManager.default.removeItem(atPath: site.place + "/new")
        #expect(try await life.remove(early) == .expired)
        try await site.expectUntouched()

        let last = try await life.ticket()
        #expect(try await life.remove(last) == removed)
        #expect(try await life.remove(last) == .expired)
        #expect(try site.whole() == [.trash])
        #expect(try await life.look() == .blocked(.gone, branch: nil))
    }

    @Test func `a ticket that is too old is good for nothing`() async throws {
        let site = try await RemovalSite(), life = try Life(site, timing: .init(ticketLimit: .zero))
        #expect(try await life.remove(try await life.ticket()) == .expired)
        try await site.expectUntouched()
        #expect(ServiceCore.Timing().ticketLimit == .seconds(60))
    }

    @Test func `with something new since the question, the window gets it with another ticket`() async throws {
        let site = try await RemovalSite(), life = try Life(site), ticket = try await life.ticket()
        try Data().write(to: URL(filePath: site.place + "/new.log"))
        guard case .changed(.clean(let preview)) = try await life.remove(ticket) else { throw NexoError.invalidResponse }
        #expect(preview.ticket != ticket && preview.ignored == [".env", "new.log", "node_modules/", "src/ação 1.log"])
        try Data().write(to: URL(filePath: site.place + "/new"))
        #expect(try await life.remove(preview.ticket) == .changed(blocked(.changes(files: 0, untracked: 1))))
        try FileManager.default.removeItem(atPath: site.place + "/new")
        #expect(try await life.remove(try await life.ticket()) == removed)
    }

    /// A name could hide what it is, or show its letters in another order.
    @Test func `the window gets the names without what is not to be seen`() async throws {
        let site = try await RemovalSite(), life = try Life(site)
        for name in ["a\u{202E}gol.log", "two\nlines\u{1B}[31m.log"] { try Data().write(to: URL(filePath: site.place + "/" + name)) }
        guard case .clean(let preview) = try await life.look() else { throw NexoError.invalidResponse }
        #expect(Set(preview.ignored).isSuperset(of: ["agol.log", "twolines[31m.log"]) && preview.ignored.count == 5)
        #expect(try await life.remove(preview.ticket) == removed)
    }

    // MARK: Terminals

    @Test func `a kept terminal blocks removal even with an earlier ticket and after a restart`() async throws {
        let site = try await RemovalSite(), first = try Life(site, store: store.url)
        let ticket = try await first.ticket(), project = UUID()
        let id = try await first.open(site.place, site.claim, project: project)
        let hold = Request.listKeeping(projects: [], terminals: [project: [id]])
        _ = try await first.client.request(hold, as: Session.self)
        #expect(try await first.remove(ticket) == .changed(blocked(.terminals(1))))
        #expect(!first.shells.created[0].terminated)
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        let second = try Life(site, store: store.url)
        #expect(try await second.client.request(hold, as: Session.self).terminals.map(\.id) == [id])
        #expect(try await second.look() == blocked(.terminals(1)))
        #expect(second.shells.created.isEmpty)
        #expect(try await second.list().terminals.map(\.id) == [id])
        try await site.expectUntouched()
    }

    @Test func `every terminal that has to do with the worktree is counted once, and no other is`() async throws {
        let site = try await RemovalSite(), life = try Life(site), outside = try site.disk.folder("fora")
        let (other, _) = try window(life.core)
        _ = try site.disk.folder("trees/exportar-2")
        _ = try await life.open(outside)
        _ = try await life.open(site.project)
        _ = try await life.open(site.disk.base + "/trees/exportar-2")
        _ = try await life.ticket()
        // Still, in a folder inside, of another project and without the area.
        let first = try await life.open(site.place + "/src")
        #expect(try await life.look() == blocked(.terminals(1)))
        #expect(try await life.look(other) == blocked(.terminals(1)))
        // Opened there, and its shell went away.
        let second = try await life.open(site.place, site.claim)
        try #require(life.shells.created.last).folder = outside
        // Opened outside, and its shell went in.
        life.shells.created[0].folder = site.place
        #expect(try await life.look() == blocked(.terminals(3)))
        // Only a program of it is there.
        life.shells.created[0].folder = outside
        life.shells.created[0].programFolders = [site.place + "/src"]
        #expect(try await life.look() == blocked(.terminals(3)))
        life.shells.created[0].programFolders = []
        for id in [first, second] {
            #expect(try await life.look() != blocked(.terminals(0)))
            _ = try await life.client.request(.close(id, evenIfRunning: true), as: CloseResult.self)
        }
        #expect(try await life.remove(try await life.ticket()) == removed)
        #expect(life.shells.created[0].terminated == false)
    }

    @Test func `a terminal in a folder whose name starts with a mark counts`() async throws {
        let site = try await RemovalSite(), life = try Life(site), folder = try site.disk.folder("trees/exportar/\u{301}sub")
        _ = try await life.open(folder)
        #expect(try await life.look() == blocked(.terminals(1)))
        #expect(try await life.look(projects: [folder]) == blocked(.projectWorktree))
    }

    @Test func `a doubt about any program is a reason to stay`() async throws {
        let site = try await RemovalSite(), life = try Life(site), outside = try site.disk.folder("fora")
        _ = try await life.open(outside)
        let ticket = try await life.ticket(), shell = life.shells.created[0]
        shell.programFolders = nil
        #expect(try await life.look() == blocked(.terminalsUnknown))
        shell.programFolders = []
        let next = try await life.ticket()
        shell.programFolders = nil
        #expect(try await life.remove(ticket) == .expired)
        shell.programFolders = []
        let last = try await life.ticket()
        #expect(next != last)
        shell.programFolders = nil
        #expect(try await life.remove(last) == .changed(blocked(.terminalsUnknown)))
        try await site.expectUntouched()
    }

    /// One of the worktree, and one of a project that is a folder in it.
    @Test(arguments: [true, false])
    func `a chat that works holds the worktree, and one with nothing to do lets it go`(isOfWorktree: Bool) async throws {
        let site = try await RemovalSite(), identity = try #require(site.claim.identity)
        let scene = try ChatScene(worktrees: .repository([
            Worktree(path: site.place, branch: "feat/exportar", commit: site.commit, identity: identity),
        ], .complete))
        if !isOfWorktree { try scene.register(site.place + "/src") }
        let life = try Life(site, chats: scene.desk)
        let chat = try await scene.chat(place: .project(scene.project, worktree: isOfWorktree ? identity : nil))
        let early = try await life.ticket()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await life.look() == blocked(.chats(1)))
        #expect(try await life.remove(early) == .expired)
        cli.complete()
        #expect(await scene.until { scene.desk.live.isEmpty })
        // Between the look and the answer of the person.
        let ticket = try await life.ticket()
        let (_, again) = try await scene.send("More", to: chat)
        again.accept()
        #expect(try await life.remove(ticket) == .changed(blocked(.chats(1))))
        #expect(!again.hasEnded)
        try await site.expectUntouched()
        again.complete()
        #expect(await scene.until { scene.desk.live.isEmpty })
        #expect(try await life.remove(try await life.ticket()) == removed)
        #expect(again.hasEnded)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Gone"))) == .refused(.placeUnavailable))
    }

    /// The shell got the signal, and is still there.
    @Test func `a terminal that was closed and is still ending holds the worktree for a moment`() async throws {
        let site = try await RemovalSite(), life = try Life(site), id = try await life.open(site.place, site.claim)
        life.shells.created[0].ignoresHangUp = true
        _ = try await life.client.request(.close(id, evenIfRunning: true), as: CloseResult.self)
        #expect(try await life.look() == blocked(.terminalsUnknown))
        life.shells.created[0].ignoresHangUp = false
        _ = try await life.ticket()
    }

    /// With `exit`, and something that the person left on in it.
    @Test(arguments: ["inside", "outside", "opened there", "unknown", "over"])
    func `what a shell that is over left on holds the worktree until it ends`(what: String) async throws {
        let site = try await RemovalSite(), life = try Life(site), outside = try site.disk.folder("fora")
        let id = try await life.open(what == "opened there" ? site.place : outside, what == "opened there" ? site.claim : nil)
        let shell = life.shells.created[0]
        life.client.sendInput(id, Data("exit".utf8))
        try #require(await waitUntil { shell.typed == "exit" })
        shell.inBackground = what != "over"
        shell.folder = outside
        shell.programFolders = what == "unknown" ? nil : [what == "inside" ? site.place + "/src" : outside]
        shell.exit()
        try #require(await waitUntil { (try? await life.list().terminals.isEmpty) == true })
        // More than the service keeps what is of a terminal that ended.
        if ["outside", "over"].contains(what) {
            _ = try await life.ticket()
        } else {
            #expect(try await life.look() == blocked(.terminalsUnknown))
            shell.inBackground = false
            _ = try await life.ticket()
        }
    }

    /// The terminal stays with its text, and is not of the worktree.
    @Test func `what a restored shell left on counts too when it ends before anyone types`() async throws {
        let site = try await RemovalSite(), first = try Life(site, store: store.url)
        _ = try await first.open(try site.disk.folder("fora"))
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        let second = try Life(site, store: store.url)
        #expect(try await second.list().terminals.map(\.situation) == [.live])
        let shell = second.shells.created[0]
        shell.inBackground = true
        shell.programFolders = [site.place + "/src"]
        shell.exit()
        try #require(await waitUntil { (try? await second.list().terminals.map(\.situation)) == [.shellFailed] })
        #expect(try await second.look() == blocked(.terminalsUnknown))
        shell.inBackground = false
        _ = try await second.ticket()
    }

    /// As one that a service before this one left on, or of another app.
    @Test func `a program in no terminal holds the worktree while it is there`() async throws {
        let site = try await RemovalSite(), life = try Life(site), ticket = try await life.ticket()
        // The shell ends, and nobody has the program anymore.
        let script = "cd '\(site.place)/src' && { /bin/sleep 60 >/dev/null 2>&1 & echo $!; }"
        let program = try #require(pid_t(try await runToEnd("/bin/sh", ["-c", script]).output.filter(\.isNumber)))
        defer { kill(program, SIGKILL) }
        #expect(try await life.look() == blocked(.inUse))
        #expect(try await life.remove(ticket) == .expired)
        kill(program, SIGKILL)
        #expect(await waitUntil { (try? await life.look()) != blocked(.inUse) })
        #expect(try await life.remove(try await life.ticket()) == removed)
    }

    // MARK: The window

    @Test func `the folder of any project of the window stays, and what is above it too`() async throws {
        let site = try await RemovalSite(), life = try Life(site), link = site.disk.base + "/atalho"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: site.place)
        for project in [site.place, site.place + "/src", link + "/src", site.place + "/gone"] {
            #expect(try await life.look(projects: [site.project, project]) == blocked(.projectWorktree))
        }
        guard case .clean(let preview) = try await life.look(projects: [site.project, site.disk.base, site.place + "-2"]) else {
            throw NexoError.invalidResponse
        }
        #expect(try await life.remove(preview.ticket) == removed)
    }

    /// When the ticket of the first question is used. Its answer comes alone, before the last one.
    enum OldTicket: CaseIterable { case never, betweenAnswers, afterBoth }

    @Test(arguments: OldTicket.allCases)
    func `with two questions at the same time, only the ticket of the last one is good`(old use: OldTicket) async throws {
        let site = try await RemovalSite(), names = ["first", "second"].map { site.disk.base + "/" + $0 }
        // Git takes its time with each.
        let life = try Life(site, git: site.disk.git(at: "status", names.map { name in """
            if /bin/mkdir '\(name)' 2>/dev/null; then
            while [ ! -e '\(name)/release' ]; do /bin/sleep 0.05; done; git "$@"; exit $?
            fi
            """ }.joined(separator: "\n")))
        func release(_ name: String) throws { try Data().write(to: URL(filePath: name + "/release")) }
        let asking = Task { try await life.ticket() }
        try #require(await waitUntil { isPresent(names[0]) })
        let last = Task { try await life.ticket() }
        // Behind the second question, which the service has by then.
        _ = try await life.client.request(.clock, as: Int.self)
        try release(names[0])
        let old = try await asking.value
        try #require(await waitUntil { isPresent(names[1]) })
        if use == .betweenAnswers {
            #expect(try await life.remove(old) == .expired)
            #expect(try site.whole() == [.home] && site.journal.names().isEmpty)
        }
        try release(names[1])
        let new = try await last.value
        #expect(old != new)
        if use == .afterBoth { #expect(try await life.remove(old) == .expired) }
        // Using the other one takes this one away too.
        #expect(try await life.remove(new) == (use == .never ? removed : .expired))
        if use != .never { try await site.expectUntouched() }
    }

    @Test(arguments: [true, false])
    func `a terminal that only shows its text also counts`(isOfArea: Bool) async throws {
        let site = try await RemovalSite(), first = try Life(site, store: store.url)
        _ = try await first.open(site.place, isOfArea ? site.claim : nil)
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        let second = try Life(site, store: store.url, opens: false)
        // Before the window asks for the list too.
        #expect(try await second.look() == blocked(.terminals(1)))
        #expect(try await second.list().terminals.map(\.situation) == [.shellFailed])
        #expect(try await second.look() == blocked(.terminals(1)))
    }

    @Test(arguments: [true, false])
    func `with a session that could not be read, nobody knows whose the worktree is`(isNewer: Bool) async throws {
        let site = try await RemovalSite()
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: true)
        try Data(#"{"version":99,"terminals":[]}"#.utf8).write(to: store.list)
        if !isNewer { try #require(chmod(store.list.path, 0) == 0) }
        defer { chmod(store.list.path, 0o600) }
        #expect(try await Life(site, store: store.url).look() == blocked(.terminalsUnknown))
    }

    // MARK: At the same time

    /// Its folder was found before the removal, and the shell comes after.
    @Test func `a shell on its way when the removal starts is waited for, and holds the worktree`() async throws {
        let site = try await RemovalSite(), life = try Life(site), ticket = try await life.ticket()
        life.folders.close()
        let opening = Task { try await life.open(site.place, site.claim) }
        try #require(await waitUntil { life.folders.arrivals == 1 })
        let removing = Task { try await life.remove(ticket) }
        try #require(await waitUntil { await life.core.waitsForOpenings == 1 })
        #expect(try site.whole() == [.home] && site.journal.names().isEmpty)
        life.folders.open()
        _ = try await opening.value
        #expect(try await removing.value == .changed(blocked(.terminals(1))))
        #expect(life.shells.created.map(\.folder) == [site.place])
        try await site.expectUntouched()
    }

    @Test func `a shell that never comes does not hold the answer forever`() async throws {
        let site = try await RemovalSite(), life = try Life(site, timing: .init(openingLimit: .milliseconds(200)))
        life.folders.close()
        defer { life.folders.open() }
        let opening = Task { try await life.open(site.disk.base) }
        try #require(await waitUntil { life.folders.arrivals == 1 })
        #expect(try await life.look() == blocked(.terminalsUnknown))
        life.folders.open()
        _ = try await opening.value
    }

    /// By its own area, by the panel of macOS and by the list of the last session.
    @Test func `while the worktree leaves, no shell opens in it, and the others go on`() async throws {
        let site = try await RemovalSite(), life = try Life(site), outside = try site.disk.folder("fora")
        let (other, _) = try window(life.core)
        let link = site.disk.base + "/atalho"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: site.disk.base + "/trees")
        let id = try await life.open(outside), ticket = try await life.ticket()
        life.trash.close()
        let removing = Task { try await life.remove(ticket) }
        try #require(await waitUntil { life.trash.arrivals == 1 })
        #expect(try site.whole() == [.waiting])
        // Not where it waits either.
        await #expect(throws: NexoError.invalidFolder) { try await life.open(try #require(try site.waiting()) + "/src") }
        // Somebody makes the folder again, so that only the removal tells.
        _ = try site.disk.folder("trees/exportar/src")
        for folder in [site.place, site.place + "/src", link + "/exportar/src"] {
            await #expect(throws: NexoError.invalidFolder) { try await life.open(folder) }
        }
        #expect(life.shells.created.count == 1)
        other.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { life.shells.created[0].typed == "echo ok" })
        _ = try await life.open(site.project)
        // The repository makes no other one meanwhile, and nobody else makes one there.
        func make(_ project: String, _ folder: String) async throws -> WorktreeOutcome {
            let plan = WorktreePlan(project: project, start: .new(branch: "nova", from: .branch("main")), folder: folder)
            return try await other.request(.createWorktree(plan), as: WorktreeOutcome.self)
        }
        #expect(try await make(site.project, site.disk.base + "/nova") == .failed(.gitBusy, leavesWorktree: false))
        let second = try await site.disk.project("second")
        #expect(try await make(second, site.place + "/nova") == .failed(.folderOccupied, leavesWorktree: false))
        try FileManager.default.removeItem(atPath: site.place)
        life.trash.open()
        #expect(try await removing.value == removed)
        guard case .created = try await make(site.project, site.place) else { throw NexoError.invalidResponse }
        _ = try await life.open(site.place)
    }

    /// The terminal belongs to a folder that is there again, and only the removal says no.
    @Test func `neither the list nor the person gets a shell in a worktree that is leaving`() async throws {
        let site = try await RemovalSite(), outside = site.disk.base + "/fora", first = try Life(site, store: store.url)
        _ = try site.disk.folder("fora")
        let id = try await first.open(outside)
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        try FileManager.default.removeItem(atPath: outside)

        let second = try Life(site, store: store.url, refusesTrash: true)
        #expect(try await second.list().terminals.map(\.situation) == [.folderMissing])
        let ticket = try await second.ticket()
        second.trash.close()
        let removing = Task { try await second.remove(ticket) }
        try #require(await waitUntil { second.trash.arrivals == 1 })
        // Where the terminal waits now leads to the worktree.
        _ = try site.disk.folder("trees/exportar")
        try FileManager.default.createSymbolicLink(atPath: outside, withDestinationPath: site.place)
        #expect(try await second.list().terminals.map(\.situation) == [.folderMissing])
        for isChosen in [false, true] {
            await #expect(throws: NexoError.invalidFolder) {
                try await second.client.request(.reopen(id, folder: site.place, isChosen: isChosen), as: TerminalState.self)
            }
        }
        #expect(second.shells.created.isEmpty)
        try FileManager.default.removeItem(atPath: site.place)
        second.trash.open()
        #expect(try await removing.value == .refused)
        try await site.expectUntouched()
        #expect(try await second.list().terminals.map(\.situation) == [.live])
    }

    @Test func `a shell that goes in at the last moment brings the worktree back`() async throws {
        let site = try await RemovalSite(), trees = site.disk.base + "/trees", outside = try site.disk.folder("fora")
        let life = try Life(site, step: { step, shells in
            guard step == .afterLeaving else { return }
            let room = (try? FileManager.default.contentsOfDirectory(atPath: trees))?.first { $0.hasPrefix(".nexo-removing-") } ?? ""
            // macOS tells the folder of a process by where it is now.
            shells.created[0].programFolders = [trees + "/" + room + "/exportar/src"]
        })
        _ = try await life.open(outside)
        guard case .changed = try await life.remove(try await life.ticket()) else { throw NexoError.invalidResponse }
        try await site.expectUntouched()
    }

    @Test func `a window that leaves does not stop it, and the service waits for it`() async throws {
        let site = try await RemovalSite(), finished = Flag(), life = try Life(site, onFinish: { finished.set() })
        let ticket = try await life.ticket()
        life.trash.close()
        let removing = Task { try? await life.remove(ticket) }
        try #require(await waitUntil { life.trash.arrivals == 1 })
        life.client.close()
        _ = await removing.value
        // Several times what an empty service waits.
        try await Task.sleep(for: .milliseconds(600))
        #expect(!finished.isSet)
        life.trash.open()
        #expect(await waitUntil { finished.isSet })
        #expect(try site.whole() == [.trash] && site.journal.names().isEmpty)
    }

    // MARK: The next service

    @Test func `the list puts back what the last service left, and tells every time what it could not`() async throws {
        let site = try await RemovalSite()
        try site.leaveHalfway()
        let place = try #require(try site.waiting())
        _ = try site.disk.folder("trees/exportar")
        let life = try Life(site), stranded = try site.stranded(at: place)
        for _ in 0..<2 { #expect(try await life.list().stranded == stranded) }
        try FileManager.default.removeItem(atPath: site.place)
        #expect(try await life.list().stranded.isEmpty)
        try await site.expectUntouched()
    }

    @Test(arguments: [false, true])
    func `the person dismisses one that nobody can find, and the next service does not tell it either`(mayBeInTrash: Bool) async throws {
        let site = try await RemovalSite(), away = site.disk.base + "/away"
        try site.leaveHalfway(isPacked: true) { departure in
            departure.isGoingToTrash = mayBeInTrash
            try #require(RemovalJournal(files: site.journal).write(departure))
        }
        // Nobody looked while it was still waiting.
        try FileManager.default.moveItem(atPath: try #require(try site.waiting()), toPath: away)
        let life = try Life(site), (other, _) = try window(life.core)
        for client in [life.client, other] {
            #expect(try await client.request(.list, as: Session.self).stranded == site.stranded(at: nil, mayBeInTrash: mayBeInTrash))
        }
        // The window hears whether the disk forgot it.
        let id = try site.journaled(), folder = site.service + "/removals"
        try #require(chmod(folder, 0o500) == 0)
        defer { chmod(folder, 0o700) }
        await #expect(throws: NexoError.storageFailed) { try await other.request(.dismissStranded(id), as: Done.self) }
        #expect(try await life.list().stranded == site.stranded(at: nil, mayBeInTrash: mayBeInTrash))
        try #require(chmod(folder, 0o700) == 0)
        _ = try await other.request(.dismissStranded(id), as: Done.self)
        #expect(try await life.list().stranded.isEmpty)
        #expect(try await Life(site).list().stranded.isEmpty)
        #expect(try RemovalSite.ownEntries(away) == site.files)
    }

    /// The window shows, and gives to the Finder, the path without what hides letters.
    @Test func `the path told for one that waits never leads to a folder that is not of Nexo`() async throws {
        let site = try await RemovalSite(), disk = site.disk, place = disk.base + "/tre\u{7}es/expor\u{7}tar"
        _ = try disk.folder("tre\u{7}es")
        try await disk.run(site.project, "worktree", "move", site.place, place)
        // Where the paths lead without the characters.
        _ = try disk.folder("trees/exportar")
        let record = try #require(WorktreeRecords.record(of: place)), mark = try #require(FileMark(place))
        let departure = Departure(id: UUID(), folder: place, record: record, moves: FolderMoves())
        try #require(departure.prepare(mark) && RemovalJournal(files: site.journal).write(departure) && departure.leave())
        mkdir(place, 0o700)
        let told = try #require(try await Life(site).list().stranded.first), shown = try #require(told.place)
        #expect(shown != told.folder && isPresent(departure.place) && isPresent(told.folder))
        #expect(shown == disk.base + "/trees/.nexo-removing-\(departure.id.uuidString.lowercased())/exportar" && !isPresent(shown))
    }

    @Test func `a terminal whose worktree is on its way back gets its shell in the first list`() async throws {
        let site = try await RemovalSite(), first = try Life(site, store: store.url)
        _ = try await first.open(site.place, site.claim)
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        try site.leaveHalfway()
        // A disk that takes its time.
        let second = try Life(site, store: store.url, step: { step, _ in if step == .beforeLeaving { usleep(300_000) } })
        #expect(try await second.list().terminals.map(\.situation) == [.live])
        #expect(second.shells.created.map(\.folder) == [site.place])
    }

    /// The worktree is already in its place, and only the service knows that it is not ready.
    @Test(arguments: [true, false])
    func `while a worktree comes back nobody takes its place, and what is of other folders goes on`(isOfGit: Bool) async throws {
        let site = try await RemovalSite(), outside = try site.disk.folder("fora"), link = site.disk.base + "/atalho"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: site.disk.base + "/trees")
        let second = try await site.disk.project("second")
        try site.leaveHalfway(isPacked: true)
        let id = try site.journaled(), room = try #require(try site.rooms().first)
        // In the end Git may not take it.
        let life = try Life(site, git: isOfGit ? nil : try site.disk.git(at: "status --porcelain", "exit 1"))
        life.pointer.close()
        let first = Task { try await life.list() }
        try #require(await waitUntil { life.pointer.arrivals == 1 })
        #expect(isPresent(site.place + "/src"))
        // The list does not wait for it to the end, and what is closed stays closed.
        #expect(try await first.value.stranded.isEmpty)
        for folder in [site.place, site.place + "/src", link + "/exportar/src", site.disk.base + "/trees/" + room] {
            await #expect(throws: NexoError.invalidFolder) { try await life.open(folder) }
        }
        func make(_ folder: String) async throws -> WorktreeOutcome {
            let plan = WorktreePlan(project: second, start: .new(branch: "nova", from: .branch("main")), folder: folder)
            return try await life.client.request(.createWorktree(plan), as: WorktreeOutcome.self)
        }
        for folder in [site.place + "/nova", site.disk.base + "/trees/" + room + "/nova"] {
            #expect(try await make(folder) == .failed(.folderOccupied, leavesWorktree: false))
        }
        await #expect(throws: NexoError.storageFailed) { try await life.client.request(.dismissStranded(id), as: Done.self) }
        #expect(!site.journal.names().isEmpty)
        let start = ContinuousClock.now
        for folder in [outside, site.project] { _ = try await life.open(folder) }
        #expect(ContinuousClock.now - start < .seconds(2))
        guard case .created = try await make(site.disk.base + "/trees/nova") else { throw NexoError.invalidResponse }

        life.pointer.open()
        #expect(try await life.list().stranded == (isOfGit ? [] : site.stranded(at: site.place)))
        _ = try await life.open(site.place)
        if isOfGit { return try await site.expectUntouched() }
        _ = try await life.client.request(.dismissStranded(id), as: Done.self)
        #expect(try await life.list().stranded.isEmpty && site.journal.names().isEmpty)
        #expect(try site.whole() == [.home])
    }

    /// The first one takes long, and the others are as halfway as it is.
    @Test func `everything that was left is closed until its own turn`() async throws {
        let site = try await RemovalSite(), disk = site.disk, other = disk.base + "/trees/outra"
        let second = try await disk.project("second"), last = UUID(uuid: (255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        try await disk.run(site.project, "worktree", "add", "-b", "outra", other)
        try site.leaveHalfway(isPacked: true, as: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)))
        try site.leaveHalfway(at: other, as: last)
        let life = try Life(site), room = disk.base + "/trees/.nexo-removing-" + last.uuidString.lowercased()
        life.pointer.close()
        // Before anybody asks for the list.
        _ = try disk.folder("trees/outra/src")
        for folder in [other, other + "/src", room + "/outra"] {
            await #expect(throws: NexoError.invalidFolder) { try await life.open(folder) }
        }
        let listing = Task { try await life.list() }
        try #require(await waitUntil { life.pointer.arrivals == 1 })
        for folder in [other, other + "/src", room + "/outra"] {
            await #expect(throws: NexoError.invalidFolder) { try await life.open(folder) }
        }
        let plan = WorktreePlan(project: second, start: .new(branch: "nova", from: .branch("main")), folder: other + "/nova")
        #expect(try await life.client.request(.createWorktree(plan), as: WorktreeOutcome.self) == .failed(.folderOccupied, leavesWorktree: false))
        await #expect(throws: NexoError.storageFailed) { try await life.client.request(.dismissStranded(last), as: Done.self) }
        #expect(try await listing.value.stranded.isEmpty && life.shells.created.isEmpty)

        try FileManager.default.removeItem(atPath: other)
        life.pointer.open()
        #expect(try await life.list().stranded.isEmpty)
        for folder in [other, site.place] { _ = try await life.open(folder) }
        try await site.expectUntouched()
    }

    enum Way: CaseIterable { case open, reopen, list }

    /// Its place was free when the shell was asked for.
    @Test(arguments: Way.allCases)
    func `a shell on its way does not start in a worktree that is coming back`(way: Way) async throws {
        let site = try await RemovalSite(), disk = site.disk, first = try Life(site, store: store.url), outside = try disk.folder("fora")
        let id = try await first.open(way == .list ? site.place : outside)
        try #require(try await first.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        if way == .reopen { try FileManager.default.removeItem(atPath: outside) }
        // The person put it back, and Git takes it for a worktree only the second time.
        try site.leaveHalfway(isPacked: true)
        try FileManager.default.moveItem(atPath: try #require(try site.waiting()), toPath: site.place)
        let (no, asked) = (disk.base + "/no", disk.base + "/asked")
        let life = try Life(site, store: way == .open ? nil : store.url, git: disk.git(at: "status --porcelain", """
            if /bin/mkdir '\(no)' 2>/dev/null; then exit 1; fi
            if /bin/mkdir '\(asked)' 2>/dev/null; then while [ ! -e '\(asked)/release' ]; do /bin/sleep 0.05; done; fi; git "$@"; exit $?
            """))
        if way == .list { life.folders.close() }
        let listing = Task { try await life.list() }
        if way != .list {
            #expect(try await listing.value.stranded == site.stranded(at: site.place))
            life.folders.close()
        }
        let opening = Task { () -> NexoError? in
            do {
                switch way {
                case .open: _ = try await life.open(site.place)
                case .reopen:
                    _ = try await life.client.request(.reopen(id, folder: site.place, isChosen: true), as: TerminalState.self)
                case .list: _ = try await listing.value
                }
                return nil
            } catch { return error as? NexoError }
        }
        try #require(await waitUntil { life.folders.arrivals == 1 })
        let next = Task { try await life.list() }
        try #require(await waitUntil { isPresent(asked) })
        life.folders.open()
        #expect(await opening.value == (way == .list ? nil : .invalidFolder))
        #expect(life.shells.created.isEmpty)

        try Data().write(to: URL(filePath: asked + "/release"))
        _ = try await next.value
        #expect(try await life.list().stranded.isEmpty)
        if way == .open { _ = try await life.open(site.place) }
        if way == .reopen { _ = try await life.client.request(.reopen(id, folder: site.place, isChosen: true), as: TerminalState.self) }
        #expect(life.shells.created.map(\.folder) == [site.place])
    }

    @Test func `the service puts it back also without any window`() async throws {
        let site = try await RemovalSite()
        try site.leaveHalfway()
        let life = try Life(site)
        await life.core.start()
        #expect(await waitUntil { site.journal.names().isEmpty })
        try await site.expectUntouched()
    }
}
