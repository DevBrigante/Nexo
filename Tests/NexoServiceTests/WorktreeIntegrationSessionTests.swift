import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import Testing

/// What the windows, the terminals and the end of the service do to an integration.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeIntegrationSessionTests {
    private func core(
        _ pair: Pair, _ git: GitCommand? = nil, _ factory: Factory = Factory(), timing: ServiceCore.Timing = .init(),
        onFinish: @escaping @Sendable () -> Void = {}
    ) -> ServiceCore {
        let git = git ?? pair.disk.git, maker = WorktreeMaker(git: git, limits: patient)
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .milliseconds(100), timing: timing, onFinish: onFinish,
            power: FakePower(), opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { folder, _ in .ready(path: folder, git: .none) }, maker: maker,
            integrator: WorktreeIntegrator(git: git, maker: maker, limits: patientIntegration)
        )
    }

    /// Holds the first command that has `part` until `release` is there.
    private func holding(_ disk: Disk, _ part: String) throws -> (git: GitCommand, note: String, release: String) {
        let note = disk.base + "/note", release = disk.base + "/release"
        return (try disk.git(at: part, "touch '\(note)'; while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done"), note, release)
    }

    @Test func `a program in a terminal of the target is a reason to wait, and one in the source is not`() async throws {
        let pair = try await Pair(), factory = Factory()
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), (client, _) = try window(core(pair, nil, factory))
        for folder in [pair.project + "/src", pair.source] {
            _ = try await client.request(
                .open(id: TerminalID(), project: UUID(), folder: folder, expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
            )
        }
        let (target, source) = (factory.created[0], factory.created[1]), vim = Foreground.program(name: "vim", agent: nil)
        source.inForeground = vim
        target.inForeground = vim
        #expect(try await client.integrate(plan) == .problem(.targetTerminalRunning))
        target.inForeground = .shell
        // Suspended, or in the background.
        target.job = vim
        #expect(try await client.integrate(plan) == .problem(.targetTerminalRunning))
        target.job = .shell
        // One that went there on its own counts too.
        source.folder = pair.project
        #expect(try await client.integrate(plan) == .problem(.targetTerminalRunning))
        source.folder = pair.source
        #expect(!isPresent(pair.project + "/f.txt"))
        try await pair.expectMerged(try await client.integrate(plan), isFast: true)
    }

    @Test func `the terminals and the other requests go on meanwhile`() async throws {
        let pair = try await Pair(), factory = Factory(), (git, note, release) = try holding(pair.disk, "rev-list --objects")
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), (client, _) = try window(core(pair, git, factory)), id = try await open(client).id
        let merging = Task { try await client.integrate(plan) }
        try #require(await waitUntil { isPresent(note) })
        client.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { factory.created[0].typed == "echo ok" })
        #expect(try await client.integrate(plan) == .problem(.gitBusy))
        try Data().write(to: URL(filePath: release))
        try await pair.expectMerged(try await merging.value, isFast: true)
    }

    @Test func `a window sees what is in conflict, chooses, and finishes`() async throws {
        let pair = try await Pair(base: "echo a > f; echo a > g", source: "echo s > f; rm g", target: "echo m > f; echo m > g")
        let plan = try await pair.plan(), factory = Factory(), (client, _) = try window(core(pair, nil, factory))
        #expect(try await client.integrate(plan) == .conflicts([
            ConflictFile(path: "f", kind: .contents), ConflictFile(path: "g", kind: .deletedInSource),
        ]))
        #expect(try await client.readConflict(ConflictQuery(plan: plan, path: Data("f".utf8)))
            == .text(ConflictText(segments: [.conflict(target: ["m"], source: ["s"])])))
        let f = ConflictChoice(path: Data("f".utf8), side: .source), g = ConflictChoice(path: Data("g".utf8), side: .source)
        #expect(try await client.finishIntegration(ResolvedIntegration(plan: plan, choices: [f])) == .problem(.failed))
        // The terminals count here too.
        _ = try await client.request(
            .open(id: TerminalID(), project: UUID(), folder: pair.project, expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
        )
        factory.created[0].inForeground = .program(name: "vim", agent: nil)
        #expect(try await client.finishIntegration(ResolvedIntegration(plan: plan, choices: [f, g])) == .problem(.targetTerminalRunning))
        factory.created[0].inForeground = .shell
        try await pair.expectMerged(try await client.finishIntegration(ResolvedIntegration(plan: plan, choices: [f, g])), isFast: false)
        #expect(pair.text(pair.project + "/f") == "s\n" && !isPresent(pair.project + "/g"))
    }

    @Test func `a file with thousands of conflicts gets to the window, and one that leaves stops looking`() async throws {
        let pair = try await Pair(
            base: "seq 10000 > f", source: "seq 10000 | awk '{print ($1%5 == 0) ? \"\\\"s\"$1 : $1}' > f",
            target: "seq 10000 | awk '{print ($1%5 == 0) ? \"\\\"m\"$1 : $1}' > f"
        )
        let plan = try await pair.plan(), finished = Flag(), query = ConflictQuery(plan: plan, path: Data("f".utf8))
        let (git, note, _) = try holding(pair.disk, "cat-file --batch"), (client, _) = try window(core(pair))
        guard case .text(let text) = try await client.readConflict(query) else { throw NexoError.invalidResponse }
        #expect(text.segments.count == 4000)
        let (other, serving) = try windowToClose(core(pair, git) { finished.set() })
        let reading = Task { try await other.readConflict(query) }
        try #require(await waitUntil { isPresent(note) })
        other.close()
        await serving.value
        _ = try? await reading.value
        #expect(await waitUntil { finished.isSet })
    }

    @Test(arguments: [false, true])
    func `a window that leaves cancels it only before it writes, and the service stays until it is over`(isLate: Bool) async throws {
        let pair = try await Pair(), finished = Flag(), disk = pair.disk
        let (git, note, release) = try holding(disk, isLate ? Disk.merging : "rev-list --objects")
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), before = try pair.everything()
        let (client, serving) = try windowToClose(core(pair, git) { finished.set() })
        let merging = Task { try await client.integrate(plan) }
        try #require(await waitUntil { isPresent(note) })
        client.close()
        await serving.value
        _ = try? await merging.value
        if isLate {
            // Several times what an empty service waits.
            try await Task.sleep(for: .milliseconds(600))
            #expect(!finished.isSet)
            try Data().write(to: URL(filePath: release))
        }
        // The one that was cancelled ends without `release`.
        #expect(await waitUntil { finished.isSet })
        if isLate {
            #expect(try await pair.commit(of: "main") == plan.expectedSourceCommit)
            #expect(try disk.files(pair.project) == disk.files(pair.source))
            #expect(try await disk.run(pair.project, "status", "--porcelain").isEmpty)
        } else {
            #expect(try pair.everything() == before)
        }
    }

    @Test(arguments: [false, true])
    func `ending the service waits for one that is writing, however long, and cancels the others`(isLate: Bool) async throws {
        let pair = try await Pair(), finished = Flag()
        let (git, note, release) = try holding(pair.disk, isLate ? Disk.merging : "rev-list --objects")
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), before = try pair.everything()
        let (client, _) = try window(core(pair, git, timing: .init(endLimit: .milliseconds(500))) { finished.set() })
        let merging = Task { try await client.integrate(plan) }
        try #require(await waitUntil { isPresent(note) })
        #expect(try await client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        if isLate {
            // Longer than the service waits for anything else.
            try await Task.sleep(for: .milliseconds(1200))
            #expect(!finished.isSet)
            try Data().write(to: URL(filePath: release))
            // The window still hears how it went.
            try await pair.expectMerged(try await merging.value, isFast: true)
        }
        #expect(await waitUntil { finished.isSet })
        if !isLate {
            #expect(try await merging.value == .problem(.cancelled))
            #expect(try pair.everything() == before)
        }
        client.close()
    }
}
