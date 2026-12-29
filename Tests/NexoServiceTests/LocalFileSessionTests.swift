import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalFileSessionTests {
    private func preview(_ plan: WorktreePlan, _ client: NexoClient) async throws -> LocalFilesPreview {
        guard case .ready(let preview) = try await client.inspectLocalFiles(plan) else { throw NexoError.invalidResponse }
        return preview
    }

    @Test func aCountUsesOnlyTheSourceAndDoesNotReplaceATicket() async throws {
        let site = try await LocalSite(), source = site.disk.base + "/other"
        try await site.disk.run(site.project, "worktree", "add", "-b", "feat/á", source)
        try site.put("first")
        try site.put("second")
        let core = ServiceCore(power: FakePower(), maker: site.maker())
        let (client, _) = try window(core)
        defer { client.close() }
        let saved = try await preview(site.plan, client)
        let index = try #require(WorktreeRecords.record(of: source)).appending("/index")
        let before = try Data(contentsOf: URL(filePath: index))
        for name in [".env", "large"] { try Data().write(to: URL(filePath: source + "/" + name)) }
        let file = try FileHandle(forWritingTo: URL(filePath: source + "/large"))
        try file.truncate(atOffset: (50 << 20) + 1)
        try file.close()
        #expect(try await client.countLocalFiles(project: site.project, branch: "feat/á") == .ready(.init(folder: source, available: 0)))
        try Data("changed".utf8).write(to: URL(filePath: source + "/a.txt"))
        #expect(try await client.countLocalFiles(project: site.project, branch: "feat/á") == .ready(.init(folder: source, available: 1)))
        #expect(try Data(contentsOf: URL(filePath: index)) == before)
        #expect(!isPresent(site.plan.folder))
        let result = try await client.createWorktreeWithFiles(site.plan, ticket: saved.ticket, fileIDs: saved.files.map(\.id))
        guard case .created = result.outcome else { throw NexoError.invalidResponse }
    }

    private func blockedGit(_ site: LocalSite, _ flag: String) throws -> GitCommand {
        try site.disk.git(at: "worktree list", """
        if test ! -f '\(flag)'; then
            echo $$ > '\(flag)'
            exec /bin/sleep 120
        fi
        """)
    }

    private func started(_ flag: String) async throws -> Int32 {
        try #require(await waitUntil { (try? String(contentsOfFile: flag, encoding: .utf8).isEmpty) == false })
        return try #require(Int32(try String(contentsOfFile: flag, encoding: .utf8).trimmingCharacters(in: .newlines)))
    }

    @Test func countingStopsGitAtItsDeadline() async throws {
        let site = try await LocalSite(), flag = site.disk.base + "/counting"
        var limits = patient
        limits.contents = .seconds(3)
        let maker = try WorktreeMaker(git: blockedGit(site, flag), limits: limits)
        let answer = await maker.countLocalFiles(project: site.project, branch: "main", stop: .init())
        #expect(answer == .git(.tooSlow))
        let pid = try await started(flag)
        #expect(await waitUntil { kill(pid, 0) != 0 && errno == ESRCH })
    }

    @Test func aBlockedCountNeverReservesTheRepository() async throws {
        let site = try await LocalSite(), flag = site.disk.base + "/counting"
        let maker = try site.maker(blockedGit(site, flag)), stop = GitCommand.Stop()
        async let count = maker.countLocalFiles(project: site.project, branch: "main", stop: stop)
        defer { stop.ask() }
        let pid = try await started(flag)
        #expect(!maker.isWorking && !maker.isWriting)
        guard case .created = await maker.create(site.plan) else { throw NexoError.invalidResponse }
        #expect(kill(pid, 0) == 0)
        stop.ask()
        let answer = await count
        #expect(answer == .git(.interrupted))
    }

    @Test func aFullCountQueueStillAdmitsListsAndReplacesSupersededBranches() async throws {
        let site = try await LocalSite(), flag = site.disk.base + "/counting"
        let maker = try site.maker(blockedGit(site, flag)), core = ServiceCore(power: FakePower(), maker: maker)
        let (first, _) = try window(core), (second, _) = try window(core), (third, _) = try window(core)
        defer { first.close(); second.close(); third.close() }
        let counting = Task { try await first.countLocalFiles(project: site.project, branch: "main") }
        let pid = try await started(flag)
        var queued = Task { try await second.countLocalFiles(project: site.project, branch: "other") }
        try #require(await waitUntil { maker.pendingCounts == 2 })
        for index in 1...20 {
            let branch = index == 20 ? "main" : "other-\(index)"
            let next = Task { try await second.countLocalFiles(project: site.project, branch: branch) }
            #expect(try await queued.value == .git(.interrupted))
            queued = next
        }
        #expect(maker.pendingCounts == 2)
        #expect(try await third.countLocalFiles(project: site.project, branch: "main") == .git(.gitBusy))
        _ = try await preview(site.plan, third)
        #expect(kill(pid, 0) == 0)
        // The list itself cancels the count in its window, even without a cancellation from the client.
        _ = try await preview(site.plan, first)
        #expect(try await counting.value == .git(.interrupted))
        #expect(await waitUntil { kill(pid, 0) != 0 && errno == ESRCH })
        #expect(try await queued.value == .ready(.init(folder: site.project, available: 0)))
    }

    @Test func aCountHeardBeforeTheListIsCancelledStillAnswers() async throws {
        let site = try await LocalSite(), flag = site.disk.base + "/listing"
        let core = try ServiceCore(power: FakePower(), maker: site.maker(blockedGit(site, flag)))
        let (client, _) = try window(core)
        defer { client.close() }
        let list = Task { try await client.inspectLocalFiles(site.plan) }
        let pid = try await started(flag)
        #expect(
            try await client.countLocalFiles(project: site.project, branch: "main")
                == .ready(.init(folder: site.project, available: 0))
        )
        #expect(kill(pid, 0) == 0)
        list.cancel()
        await #expect(throws: CancellationError.self) { try await list.value }
        #expect(await waitUntil { kill(pid, 0) != 0 && errno == ESRCH })
    }

    @Test func invalidOrUnavailableSourcesCannotBeCounted() async throws {
        let site = try await LocalSite(), maker = site.maker()
        for (project, branch) in [
            ("relative", "main"), (site.project + "\0", "main"), (site.project, "main\n"), (site.project, ""),
            (site.project, "-a"), (site.project, "missing"), (site.project, String(repeating: "x", count: 256)),
        ] {
            #expect(await maker.countLocalFiles(project: project, branch: branch, stop: .init()) == .blocked(.unavailable))
        }
        try site.put(".git/MERGE_HEAD")
        #expect(await maker.countLocalFiles(project: site.project, branch: "main", stop: .init()) == .blocked(.operationUnderway))
    }

    @Test func aTicketIsSingleUseAndBoundToOneWindowAndOnePlan() async throws {
        let site = try await LocalSite(), core = ServiceCore(power: FakePower(), maker: site.maker())
        try site.put("file")
        let (client, _) = try window(core), (other, _) = try window(core)
        defer { client.close(); other.close() }
        let plan = site.plan
        var changed = plan
        changed.start = .new(branch: "changed", from: .branch("main"))
        let first = try await preview(plan, client)
        let ids = first.files.map(\.id)
        #expect(try await other.createWorktreeWithFiles(plan, ticket: first.ticket, fileIDs: ids) == .refused(.reviewRequired))
        #expect(try await client.createWorktreeWithFiles(changed, ticket: first.ticket, fileIDs: ids) == .refused(.reviewRequired))
        #expect(try await client.createWorktreeWithFiles(plan, ticket: first.ticket, fileIDs: ids) == .refused(.reviewRequired))
        for kind in ["empty", "duplicates", "unknown", "old"] {
            let next = try await preview(plan, client)
            let current = next.files.map(\.id)
            let invalid: [UUID] = switch kind {
            case "empty": []
            case "duplicates": current + current
            case "unknown": [UUID()]
            default: ids
            }
            #expect(try await client.createWorktreeWithFiles(plan, ticket: next.ticket, fileIDs: invalid) == .refused(.reviewRequired))
        }
        let old = try await preview(plan, client)
        _ = try await preview(plan, client)
        #expect(try await client.createWorktreeWithFiles(plan, ticket: old.ticket, fileIDs: old.files.map(\.id)) == .refused(.reviewRequired))
        #expect(!isPresent(plan.folder))
        let last = try await preview(plan, client)
        let result = try await client.createWorktreeWithFiles(plan, ticket: last.ticket, fileIDs: last.files.map(\.id))
        guard case .created = result.outcome else { throw NexoError.invalidResponse }
        #expect(try await client.createWorktreeWithFiles(plan, ticket: last.ticket, fileIDs: last.files.map(\.id)) == .refused(.reviewRequired))
    }

    @Test func expiryAndOldClients() async throws {
        let site = try await LocalSite(), plan = site.plan
        try site.put("file")
        let core = ServiceCore(timing: .init(localFilesLimit: .zero), power: FakePower(), maker: site.maker())
        let (client, _) = try window(core)
        defer { client.close() }
        #expect(ServiceCore.Timing().localFilesLimit == .seconds(600))
        let early = try await preview(plan, client)
        #expect(try await client.createWorktreeWithFiles(plan, ticket: early.ticket, fileIDs: early.files.map(\.id)) == .refused(.reviewRequired))
        #expect(try await client.hello(as: 24).version == protocolVersion)
        await #expect(throws: NexoError.versionMismatch) {
            _ = try await client.countLocalFiles(project: site.project, branch: "main")
        }
        #expect(try await client.hello(as: 19).version == protocolVersion)
        await #expect(throws: NexoError.versionMismatch) { _ = try await client.inspectLocalFiles(plan) }
        #expect(!isPresent(plan.folder))
    }

    @Test func aListDoesNotEndWithTheTimeOfARemoval() async throws {
        let site = try await LocalSite(), plan = site.plan
        try site.put("file")
        let core = ServiceCore(timing: .init(ticketLimit: .zero), power: FakePower(), maker: site.maker())
        let (client, _) = try window(core)
        defer { client.close() }
        let list = try await preview(plan, client)
        let result = try await client.createWorktreeWithFiles(plan, ticket: list.ticket, fileIDs: list.files.map(\.id))
        guard case .created = result.outcome else { throw NexoError.invalidResponse }
    }

    @Test func threeListsAreKeptAndAWindowThatClosesLetsGoOfItsOwn() async throws {
        let site = try await LocalSite(), core = ServiceCore(power: FakePower(), maker: site.maker())
        try site.put("file")
        let clients = try (0..<4).map { _ in try window(core).0 }
        defer { for client in clients { client.close() } }
        for client in clients.prefix(3) { _ = try await preview(site.plan, client) }
        // A window that asks again takes the place of its own list.
        let kept = try await preview(site.plan, clients[2])
        #expect(try await clients[3].inspectLocalFiles(site.plan) == .git(.gitBusy))
        clients[0].close()
        #expect(try await waitUntil {
            guard case .ready = try await clients[3].inspectLocalFiles(site.plan) else { return false }
            return true
        })
        let result = try await clients[2].createWorktreeWithFiles(site.plan, ticket: kept.ticket, fileIDs: kept.files.map(\.id))
        guard case .created = result.outcome else { throw NexoError.invalidResponse }
    }

    @Test func listsPastTheirTimeLeaveRoomForOthers() async throws {
        let site = try await LocalSite()
        let core = ServiceCore(timing: .init(localFilesLimit: .zero), power: FakePower(), maker: site.maker())
        let clients = try (0..<5).map { _ in try window(core).0 }
        defer { for client in clients { client.close() } }
        for client in clients { _ = try await preview(site.plan, client) }
    }

    @Test func aCancelledInspectionFreesItsSlotBeforeTheWorkerReturns() async throws {
        let site = try await LocalSite(), queue = DispatchQueue(label: "test.inspections")
        let inspections = LocalInspections(queue: queue)
        let first = GitCommand.Stop(), second = GitCommand.Stop()
        @Sendable func inspect(_ number: Int, _ stop: GitCommand.Stop) async -> LocalInspections.Answer {
            await inspections.read(site.plan, number, stop, git: site.disk.git, limits: patient)
        }
        queue.suspend()
        var suspended = true
        defer { if suspended { queue.resume() } }
        let a = Task { await inspect(1, first) }, b = Task { await inspect(2, second) }
        try #require(await waitUntil { inspections.count == 2 })
        let denied = await inspect(3, GitCommand.Stop())
        let frame = try #require(denied.frame)
        #expect(try Message.readResponse(frame.body, as: LocalFilesReport.self) == .git(.gitBusy))
        second.ask()
        #expect(inspections.count == 1)
        let replacement = Task { await inspect(4, GitCommand.Stop()) }
        try #require(await waitUntil { inspections.count == 2 })
        let cancelled = await b.value
        let reply = try #require(cancelled.frame)
        #expect(try Message.readResponse(reply.body, as: LocalFilesReport.self) == .git(.interrupted))
        suspended = false
        queue.resume()
        #expect(await a.value.survey != nil)
        #expect(await replacement.value.survey != nil)
    }

    @Test(arguments: ["list", "count", "disconnect"])
    func cancellingInspectionStopsGitWhileOtherRequestsAndShellTrafficContinue(_ action: String) async throws {
        let site = try await LocalSite(), flag = site.disk.base + "/started"
        let git = try site.disk.git(at: "ls-files -v", """
        if test ! -f '\(flag)'; then
            echo $$ > '\(flag)'
            exec /bin/sleep 120
        fi
        """)
        let shells = Factory()
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in shells.create(queue, folder: folder) }, maker: site.maker(git)
        )
        let (client, inbox) = try window(core), (other, _) = try window(core)
        defer { client.close(); other.close() }
        let terminal = try await open(client)
        let reading = Task {
            if action == "list" { _ = try await client.inspectLocalFiles(site.plan) }
            else { _ = try await client.countLocalFiles(project: site.project, branch: "main") }
        }
        let pid = try await started(flag)
        _ = try await other.request(.clock, as: Int.self)
        client.sendInput(terminal.id, Data("ping".utf8))
        let shell = try #require(shells.created.first)
        #expect(await waitUntil { shell.typed == "ping" })
        shell.emit("pong")
        #expect(await waitUntil { await inbox.text[terminal.id]?.contains("pong") == true })
        if action == "disconnect" {
            client.close()
            await #expect(throws: NexoError.channelClosed) { try await reading.value }
        } else {
            reading.cancel()
            await #expect(throws: CancellationError.self) { try await reading.value }
        }
        #expect(await waitUntil { kill(pid, 0) != 0 && errno == ESRCH })
        _ = try await preview(site.plan, other)
        #expect(!isPresent(site.plan.folder))
    }

    @Test func shutdownDuringCopyLeavesTheIncompleteWorktreeLocked() async throws {
        let site = try await LocalSite(), reached = Flag(), resume = DispatchSemaphore(value: 0)
        try site.put("a.txt", "first")
        try site.put("later", "second")
        let writes = LocalWrites(write: { fd, bytes, count in
            if bytes.load(as: UInt8.self) == UInt8(ascii: "s") {
                reached.set()
                _ = resume.wait(timeout: .now() + 60)
            }
            return Darwin.write(fd, bytes, count)
        })
        let core = ServiceCore(power: FakePower(), maker: site.maker(writes: writes))
        let (client, _) = try window(core)
        defer { resume.signal(); client.close() }
        let files = try await preview(site.plan, client)
        let copying = Task {
            try await client.createWorktreeWithFiles(site.plan, ticket: files.ticket, fileIDs: files.files.map(\.id))
        }
        try #require(await waitUntil { reached.isSet })
        _ = try await client.request(.shutdownService, as: Done.self)
        resume.signal()
        let result = try await copying.value
        #expect(result.phase == .copying && result.outcome == .failed(.interrupted, leavesWorktree: true))
        #expect(try String(contentsOfFile: site.plan.folder + "/a.txt", encoding: .utf8) == "first")
        #expect(!isPresent(site.plan.folder + "/later"))
        #expect(await site.maker().isUnfinished(site.plan.folder))
        #expect(await site.disk.worktrees(site.project).last?.creation == .unfinished)
    }

    private static let canListen: Bool = {
        let address = ServiceAddress(base: TestFolder.newForSocket())
        defer { try? FileManager.default.removeItem(at: address.base) }
        return !address.refusesSocket
    }()

    @Test(.enabled(if: canListen, "the system refused the Unix socket"))
    func aRealUnixSocketCarriesAnInspectionAndCreation() async throws {
        let site = try await LocalSite(), address = ServiceAddress(base: TestFolder.newForSocket())
        defer { try? FileManager.default.removeItem(at: address.base) }
        try site.put("file")
        try address.prepareFolder()
        let listener = try address.startListening()
        defer { close(listener) }
        let client = NexoClient(channel: Channel(descriptor: try address.connect(), inputLimit: Frame.serviceToWindowLimit)) { _ in }
        defer { client.close() }
        let fd = accept(listener, nil, nil)
        try #require(fd >= 0)
        let core = ServiceCore(power: FakePower(), maker: site.maker())
        Task { await core.serve(Channel(descriptor: fd, inputLimit: Frame.windowToServiceLimit)) }
        let count = try await client.countLocalFiles(project: site.project, branch: "main")
        #expect(count == .ready(.init(folder: site.project, available: 1)))
        let files = try await preview(site.plan, client)
        #expect(files.sourceFolder == site.project)
        let result = try await client.createWorktreeWithFiles(site.plan, ticket: files.ticket, fileIDs: files.files.map(\.id))
        guard case .created = result.outcome else { throw NexoError.invalidResponse }
        #expect(isPresent(site.plan.folder + "/file"))
    }
}
