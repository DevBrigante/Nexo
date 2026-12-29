import Foundation
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

/// What makes, fills, removes, puts back and integrates worktrees, each against the others and against the end of the service.
///
/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeChangesTests {
    enum Change: String, CaseIterable, Sendable { case create, copy, remove, integrate, recover }

    /// A project with a worktree to remove, one to integrate and one with a file that is not in Git yet. Everything is asked
    /// from one of the worktrees, and not from the project.
    private struct Site {
        let removal: RemovalSite
        let asker: String
        let merge: WorktreeIntegrationPlan
        var disk: Disk { removal.disk }
        var claim: WorktreeClaim { WorktreeClaim(project: asker, identity: removal.claim.identity) }
        private var note: String { disk.base + "/note" }
        private var release: String { disk.base + "/release" }

        init() async throws {
            removal = try await RemovalSite()
            let disk = removal.disk, project = removal.project, source = disk.base + "/source"
            asker = disk.base + "/asker"
            try await disk.run(project, "config", "user.name", "Ana")
            try await disk.run(project, "config", "user.email", "ana")
            try await disk.run(project, "worktree", "add", "-b", "asker", asker)
            try "local".write(toFile: asker + "/local.txt", atomically: true, encoding: .utf8)
            try await disk.run(project, "worktree", "add", "-b", "feat/a", source)
            try "f".write(toFile: source + "/f.txt", atomically: true, encoding: .utf8)
            try await disk.run(source, "add", "-A")
            try await disk.run(source, "commit", "-m", "f")
            merge = WorktreeIntegrationPlan(
                project: asker, sourcePath: source, sourceBranch: "feat/a", targetBranch: "main",
                expectedSourceCommit: try await disk.run(project, "rev-parse", "feat/a"),
                expectedTargetCommit: try await disk.run(project, "rev-parse", "main")
            )
        }

        func plan(_ name: String) -> WorktreePlan {
            WorktreePlan(project: asker, start: .new(branch: name, from: .branch("asker")), folder: disk.base + "/trees/" + name)
        }

        /// These stop in the middle of what `change` writes, until `letGo`.
        func service(holding change: Change) throws -> (maker: WorktreeMaker, integrator: WorktreeIntegrator) {
            let (note, release) = (note, release), hasStopped = Mutex(false)
            let wait: @Sendable () -> Void = {
                guard !hasStopped.withLock({ was in defer { was = true }; return was }) else { return }
                _ = FileManager.default.createFile(atPath: note, contents: nil)
                while !isPresent(release) { usleep(5000) }
            }
            let part: String? = switch change {
            case .create: "worktree add"
            case .integrate: Disk.merging
            case .copy, .remove, .recover: nil
            }
            // One that does not end when it is asked to.
            let script = "trap '' INT; touch '\(note)'; while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done"
            let git = try part.map { try disk.git(at: $0, script) } ?? disk.git
            let maker = WorktreeMaker(
                git: git, limits: patient, journal: removal.journal,
                moves: removal.moves { step in
                    // For the folders, one that comes back is the first to leave.
                    if (change, step) == (.remove, .beforeTrash) || (change, step) == (.recover, .beforeLeaving) { wait() }
                },
                writes: LocalWrites(write: { file, bytes, count in
                    if change == .copy { wait() }
                    return Darwin.write(file, bytes, count)
                }), programs: { [] }
            )
            return (maker, WorktreeIntegrator(git: git, maker: maker, limits: patientIntegration))
        }

        func arrival() async throws { try #require(await waitUntil { isPresent(note) }) }
        func letGo() throws { try #require(FileManager.default.createFile(atPath: release, contents: nil)) }

        func survey(_ plan: WorktreePlan) async throws -> LocalSurvey {
            let maker = WorktreeMaker(git: disk.git, limits: patient)
            return try #require(await maker.inspectLocalFiles(plan, 1, GitCommand.Stop()).survey)
        }

        func found() async throws -> WorktreeRemoval.Found {
            guard case .found(let found) = await removal.look() else { throw NexoError.invalidResponse }
            return found
        }
    }

    /// What each one answers, in the same words.
    private enum Answer: Equatable {
        case done, busy, ending
        case other(String)
    }

    /// Everything it takes to ask, found beforehand.
    private struct Asking {
        let site: Site
        let maker: WorktreeMaker
        let integrator: WorktreeIntegrator
        let found: WorktreeRemoval.Found
        let survey: LocalSurvey
        let name: String

        init(_ site: Site, _ maker: WorktreeMaker, _ integrator: WorktreeIntegrator, name: String) async throws {
            (self.site, self.maker, self.integrator, self.name) = (site, maker, integrator, name)
            found = try await site.found()
            survey = try await site.survey(site.plan(name + "-files"))
        }

        func ask(_ change: Change) async -> Answer {
            switch change {
            case .create: return Self.answer(await maker.create(site.plan(name)))
            case .copy:
                return Self.answer(await maker.createWithFiles(survey.plan, survey, survey.preview.files.map(\.id)).outcome)
            case .remove:
                return switch await maker.remove(found, site.removal.place, site.claim, { _ in nil }) {
                case .ended(.removed(branch: "feat/exportar")): .done
                case .changed(.blocked(.git(.gitBusy), branch: _)): .busy
                case .changed(.blocked(.git(.interrupted), branch: _)): .ending
                case let answer: .other("\(answer)")
                }
            case .integrate:
                return switch await integrator.integrate(site.merge) {
                case .merged: .done
                case .problem(.gitBusy): .busy
                case .problem(.cancelled): .ending
                case let answer: .other("\(answer)")
                }
            case .recover: return await maker.recover().isEmpty ? .done : .other("stranded")
            }
        }

        private static func answer(_ outcome: WorktreeOutcome?) -> Answer {
            switch outcome {
            case .created: .done
            case .failed(.gitBusy, leavesWorktree: false): .busy
            case .failed(.interrupted, leavesWorktree: false): .ending
            case let answer: .other("\(String(describing: answer))")
            }
        }
    }

    @Test(arguments: [Change.create, .copy, .remove, .integrate])
    func `one change of a repository keeps every other one out, whichever worktree it is asked from`(change: Change) async throws {
        let site = try await Site(), (maker, integrator) = try site.service(holding: change)
        let asking = try await Asking(site, maker, integrator, name: "first")
        let others = try await Asking(site, maker, integrator, name: "second")
        let first = Task { await asking.ask(change) }
        try await site.arrival()
        #expect(maker.isWriting)
        for other in [Change.create, .copy, .remove, .integrate] { #expect(await others.ask(other) == .busy, "\(other)") }
        #expect(!isPresent(site.plan("second").folder) && !isPresent(site.plan("second-files").folder))
        try site.letGo()
        #expect(await first.value == .done)
        #expect(!maker.isWriting && !maker.isWorking)
        // The repository is free again.
        #expect(await others.ask(.create) == .done)
    }

    @Test func `nothing starts to write once the service is ending`() async throws {
        let site = try await Site(), maker = site.removal.maker()
        let integrator = WorktreeIntegrator(git: site.disk.git, maker: maker, limits: patientIntegration)
        let asking = try await Asking(site, maker, integrator, name: "late")
        maker.stop()
        for change in [Change.create, .copy, .remove, .integrate] { #expect(await asking.ask(change) == .ending, "\(change)") }
        #expect(!maker.isWriting && !maker.isWorking)
        try await site.removal.expectUntouched()
        #expect(try await site.disk.run(site.removal.project, "rev-parse", "main") == site.merge.expectedTargetCommit)
        #expect(!isPresent(site.plan("late").folder) && !isPresent(site.plan("late-files").folder))

        try site.removal.leaveHalfway()
        #expect(await maker.recover().isEmpty)
        #expect(try site.removal.whole() == [.waiting])
        // The next service does it.
        #expect(await site.removal.maker().recover().isEmpty)
        try await site.removal.expectUntouched()
    }

    @Test(arguments: Change.allCases)
    func `ending the service waits for whatever is being written, and the window hears of it`(change: Change) async throws {
        let site = try await Site(), (maker, integrator) = try site.service(holding: change)
        if change == .recover { try site.removal.leaveHalfway() }
        let finished = Flag(), wasWorking = Flag()
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .seconds(60),
            timing: .init(endLimit: .milliseconds(100), listLimit: .seconds(60)),
            onFinish: {
                if maker.isWorking { wasWorking.set() }
                finished.set()
            },
            power: FakePower(), opener: { _, _, _, _ throws(NexoError) in throw .shellFailedToOpen }, maker: maker,
            integrator: integrator
        )
        let (client, _) = try window(core)
        defer { client.close() }
        let answer: Task<String, any Error>
        switch change {
        case .create:
            answer = Task { "\(try await client.request(.createWorktree(site.plan("new")), as: WorktreeOutcome.self))" }
        case .copy:
            let plan = site.plan("new")
            guard case .ready(let list) = try await client.inspectLocalFiles(plan) else { throw NexoError.invalidResponse }
            answer = Task {
                "\(try await client.createWorktreeWithFiles(plan, ticket: list.ticket, fileIDs: list.files.map(\.id)).phase as Any)"
            }
        case .remove:
            let look = Request.inspectRemoval(folder: site.removal.place, worktree: site.claim, projects: [])
            guard case .clean(let preview) = try await client.request(look, as: RemovalReport.self) else { throw NexoError.invalidResponse }
            answer = Task { "\(try await client.request(.removeWorktree(ticket: preview.ticket), as: RemovalOutcome.self))" }
        case .integrate: answer = Task { "\(try await client.integrate(site.merge))" }
        case .recover:
            answer = Task {
                _ = try? await client.request(.list, as: Session.self)
                return ""
            }
        }
        try await site.arrival()
        #expect(maker.isWriting)
        #expect(try await client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        // Several times what the service waits for anything else.
        try await Task.sleep(for: .milliseconds(600))
        #expect(!finished.isSet)
        // This one is ended by force.
        if change != .create { try site.letGo() }
        #expect(await waitUntil { finished.isSet })
        #expect(!wasWorking.isSet)
        let text = try await answer.value
        switch change {
        case .create: #expect(text.contains("interrupted"))
        case .copy: #expect(text.contains("copying"))
        case .remove:
            #expect(text.contains("feat/exportar") && isPresent(site.removal.trashed) && site.removal.journal.names().isEmpty)
        case .integrate: #expect(text.contains("merged") && isPresent(site.removal.project + "/f.txt"))
        case .recover:
            _ = await site.removal.maker().recover()
            try await site.removal.expectUntouched()
        }
    }
}
