import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

private let commit = String(repeating: "0a", count: 20)
private let home = "/private/tmp"
private let main = Worktree(path: home, branch: "main", commit: commit, isMain: true, isCurrent: true)
private let filters = worktree("filtros"), export = worktree("exportar"), timeout = worktree("timeout")

private func worktree(_ name: String) -> Worktree {
    Worktree(path: "/wt/" + name, branch: "feat/" + name, commit: commit, identity: name + "@1")
}

private let merged = IntegrationOutcome.merged(MergeResult(
    sourceBranch: "feat/filtros", targetBranch: "main", commit: commit, wasFastForward: true
))
private let request = WorktreeCompareRequest(
    project: home, sourcePath: filters.path, sourceBranch: "feat/filtros", targetBranch: "main"
)

/// What changes a repository, and ends while the person is doing something else.
private enum Change: CaseIterable {
    case create, remove, integrate

    var failure: String {
        switch self {
        case .create: "A worktree não foi criada"
        case .remove: "A pasta não foi removida"
        case .integrate: "A integração não foi feita"
        }
    }
}

/// Stands between a window and the service. It keeps the changes until the test says how each one ends. To whoever asks to
/// quit, it says that a program is running.
private final class Desk: Sendable {
    struct State {
        var worktrees = [main, filters, export, timeout]
        /// Nobody hears what the service found in a worktree while this is true.
        var holdsLooks = false
        fileprivate(set) var looks = 0
        fileprivate var waiting: [Change: (n: Int, channel: Channel)] = [:]
    }

    let state = Mutex(State())
    var looks: Int { state.withLock { $0.looks } }
    func change(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    func has(_ change: Change) -> Bool { state.withLock { $0.waiting[change] != nil } }

    func service() -> TestService {
        TestService(
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] _ in .repository(state.withLock { $0.worktrees }, .complete) }
        )
    }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body), takes(call, near) { continue }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    private func takes(_ call: Message.Call, _ channel: Channel) -> Bool {
        func keep(_ change: Change) { state.withLock { $0.waiting[change] = (call.n, channel) } }
        switch call.request {
        case .createWorktree: keep(.create)
        case .removeWorktree: keep(.remove)
        case .startIntegration: keep(.integrate)
        case .checkWorktree: send(WorktreeCheck(problem: nil), call.n, channel)
        case .branches: send(BranchReport.branches([Branch(name: "main", isInUse: true, worktree: home)], isTruncated: false), call.n, channel)
        case .inspectRemoval(let folder, _, _):
            change { $0.looks += 1 }
            Task {
                while state.withLock({ $0.holdsLooks }) { try? await Task.sleep(for: .milliseconds(5)) }
                let branch = "feat/" + folder.dropFirst("/wt/".count)
                send(RemovalReport.clean(RemovalPreview(ticket: UUID(), branch: branch, ignored: [])), call.n, channel)
            }
        case .compareWorktree(let request):
            let header = WorktreeDiffHeader(
                sourceBranch: request.sourceBranch, targetBranch: request.targetBranch, sourceCommit: commit,
                targetCommit: String(repeating: "1b", count: 20), mergeBase: commit, sourceStatus: .clean
            )
            let file = DiffFile(path: "a.txt", change: .modified, kind: .text, addedLines: 1, removedLines: 0)
            let diff = WorktreeDiff(header: header, addedLines: 1, removedLines: 0, totalFiles: 1, files: [file])
            send(WorktreeCompareReport.diff(diff), call.n, channel)
        case .worktreeDiffSummary: send(WorktreeDiffSummaryReport.unavailable, call.n, channel)
        case .quit: send(QuitResult.busy([RunningProgram(id: TerminalID(), program: "npm", folder: home)]), call.n, channel)
        default: return false
        }
        return true
    }

    func end(_ change: Change, _ answer: some Encodable) throws {
        let (n, channel) = try #require(state.withLock { $0.waiting.removeValue(forKey: change) })
        send(answer, n, channel)
    }

    private func send(_ answer: some Encodable, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(Result<_, NexoError>.success(answer), n: n) { channel.send(frame) }
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var folders: [String] { controller.document.areas.map(\.folder) }

    /// Comes back when the window has dealt with everything the service said until now.
    func settle() async throws {
        _ = try await controller.connection.client?.request(.clock, as: Int.self)
        for _ in 1...5 { await Task.yield() }
    }
}

/// What happens when making, removing and integrating meet in the same window.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeResultsTests {
    private let desk = Desk()

    private func start() async throws -> Scene {
        let service = desk.service(), desk = desk
        let scene = Scene(
            service: service, noticeDuration: .seconds(60), projects: [Workspace(id: Scene.project, folder: home)]
        ) { try desk.connect(to: service) }
        scene.controller.environment.typingPause = .zero
        await scene.controller.start()
        try #require(await waitUntil { !scene.project.worktrees.isReading })
        return scene
    }

    /// Asks for it, and comes back when the service has it and nothing is over the canvas.
    private func ask(for change: Change, in scene: Scene, branch: String = "feat/nova") async throws {
        switch change {
        case .create:
            scene.project.creator.open()
            let form = try #require(scene.canvas.modal as? WorktreeFormView)
            form.branch.onChange?(branch)
            try #require(await waitUntil { form.confirmButton.isEnabled })
            scene.click(form.confirmButton)
        case .remove:
            scene.project.remover.inspect(export)
            scene.click(try await scene.dialog("Remover feat/exportar?").confirmButton)
        case .integrate:
            scene.click(try await compare(filters, in: scene).integrateButton)
            try #require(await waitUntil { desk.has(.integrate) })
            // Another one takes its place, and may leave.
            _ = try await compare(timeout, in: scene)
            scene.esc()
        }
        try #require(await waitUntil { desk.has(change) })
        try #require(scene.canvas.modal == nil)
    }

    private func compare(_ worktree: Worktree, in scene: Scene) async throws -> WorktreeCompareView {
        scene.project.comparer.open(for: worktree, targetBranch: "main")
        let modal = try #require(scene.canvas.modal as? WorktreeCompareView)
        try #require(await waitUntil { modal.state.diff != nil })
        return modal
    }

    /// Comes back when the window knows of it, and had the time to say it.
    private func fail(_ change: Change, in scene: Scene) async throws {
        let project = scene.project
        switch change {
        case .create: try desk.end(change, WorktreeOutcome.failed(.tooSlow, leavesWorktree: false))
        case .remove: try desk.end(change, RemovalOutcome.refused)
        case .integrate: try desk.end(change, IntegrationOutcome.problem(.targetDirty))
        }
        try #require(await waitUntil {
            switch change {
            case .create: !project.creator.isMaking
            case .remove: !project.remover.isRemoving
            case .integrate: !project.comparer.isUnanswered
            }
        })
        try await scene.settle()
    }

    /// Hears of it and goes back to the canvas.
    private func hear(_ change: Change, in scene: Scene) async throws {
        scene.click(try await scene.dialog(change.failure).cancelButton)
        // What was filled in comes back.
        guard change == .create else { return }
        #expect(scene.canvas.modal is WorktreeFormView)
        scene.esc()
    }

    // MARK: One at a time

    enum Cover: CaseIterable { case panel, folderPicker, tool, leaving }

    @Test(arguments: Cover.allCases, [
        [.create, .remove, .integrate], [.integrate, .remove, .create], [.remove, .integrate, .create],
    ] as [[Change]])
    private func `results of every kind wait, and are told one at a time in the order they came`(
        cover: Cover, order: [Change]
    ) async throws {
        let scene = try await start()
        for change in Change.allCases { try await ask(for: change, in: scene) }
        var quitting: Task<Bool, Never>?
        switch cover {
        case .panel: scene.click(scene.canvas.worktreeBar)
        case .folderPicker: scene.window.folderPanel = NSWindow()
        case .tool: scene.pickTool()
        case .leaving:
            quitting = scene.startQuitting()
            _ = try await scene.dialog("Encerrar o Nexo?")
        }
        let before = scene.canvas.modal
        for change in order { try await fail(change, in: scene) }
        #expect(scene.canvas.modal === before && scene.canvas.isToolActive == (cover == .tool))
        #expect((scene.canvas.worktreePanel != nil) == (cover == .panel))

        if cover == .folderPicker {
            scene.window.folderPanel = nil
            NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: scene.window)
        } else {
            scene.esc()
        }
        if let quitting { #expect(await quitting.value == false) }
        for change in order { try await hear(change, in: scene) }
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
    }

    @Test func `a failure waits for the notice of what ended well, and another of its kind does not take its place`() async throws {
        let scene = try await start()
        try await ask(for: .integrate, in: scene)
        try desk.end(.integrate, merged)
        try #require(await waitUntil { scene.canvas.notice?.notice == .merged(request) })
        for branch in ["feat/a", "feat/b"] {
            try await ask(for: .create, in: scene, branch: branch)
            try await fail(.create, in: scene)
            #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .merged(request))
        }
        // As it does by itself after a while.
        scene.controller.notices.dismissTemporary()
        for branch in ["feat/a", "feat/b"] {
            scene.click(try await scene.dialog(Change.create.failure).cancelButton)
            #expect((scene.canvas.modal as? WorktreeFormView)?.state.name == branch)
            scene.esc()
        }
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
    }

    @Test func `the notices of two that ended well come one after the other`() async throws {
        let scene = try await start()
        for change in [Change.remove, .integrate] { try await ask(for: change, in: scene) }
        try desk.end(.integrate, merged)
        try #require(await waitUntil { scene.canvas.notice?.notice == .merged(request) })
        try desk.end(.remove, RemovalOutcome.removed(branch: "feat/exportar"))
        try #require(await waitUntil { !scene.project.remover.isRemoving })
        try await scene.settle()
        #expect(scene.canvas.notice?.notice == .merged(request))
        scene.controller.notices.dismissTemporary()
        #expect(await waitUntil { scene.canvas.notice?.notice == .areaRemoved(branch: "feat/exportar") })
    }

    /// The person is still looking at what they asked for.
    @Test func `the question about a removal does not wait for a notice, and an earlier failure comes first`() async throws {
        let scene = try await start()
        try await ask(for: .integrate, in: scene)
        try await ask(for: .create, in: scene)
        try desk.end(.integrate, merged)
        try #require(await waitUntil { scene.canvas.notice?.notice == .merged(request) })
        scene.project.remover.inspect(export)
        scene.click(try await scene.dialog("Remover feat/exportar?").cancelButton)
        #expect(scene.canvas.notice?.notice == .merged(request))

        try await fail(.create, in: scene)
        scene.project.remover.inspect(export)
        try #require(await waitUntil { scene.project.remover.checked == nil })
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
        scene.controller.notices.dismissTemporary()
        try await hear(.create, in: scene)
        _ = try await scene.dialog("Remover feat/exportar?")
    }

    @Test func `a removal that is looked at again holds nobody, and still asks`() async throws {
        let scene = try await start()
        for change in [Change.remove, .create] { try await ask(for: change, in: scene) }
        scene.pickTool()
        let report = RemovalReport.clean(RemovalPreview(ticket: UUID(), branch: "feat/exportar", ignored: []))
        try desk.end(.remove, RemovalOutcome.changed(report))
        try #require(await waitUntil { !scene.project.remover.isRemoving })
        try await fail(.create, in: scene)
        let looks = desk.looks
        desk.change { $0.holdsLooks = true }
        scene.esc()
        let dialog = try await scene.dialog(Change.create.failure)
        #expect(desk.looks == looks + 1)
        desk.change { $0.holdsLooks = false }
        try #require(await waitUntil { !scene.project.remover.isRemoving })
        #expect(scene.canvas.dialog === dialog)
        try await hear(.create, in: scene)
        _ = try await scene.dialog("Remover feat/exportar?")
    }

    // MARK: The same worktree

    @Test func `a worktree that is leaving is not compared, and the others are`() async throws {
        let scene = try await start(), project = scene.project
        #expect(project.canCompare(export))
        try await ask(for: .remove, in: scene)
        #expect(!project.canCompare(export) && project.canCompare(filters))
        project.comparer.open(for: export, targetBranch: "main")
        #expect(scene.canvas.modal == nil)
        try await fail(.remove, in: scene)
        try await hear(.remove, in: scene)
        #expect(project.canCompare(export))
    }

    @Test func `a worktree that is being integrated does not leave before its answer`() async throws {
        let scene = try await start(), project = scene.project
        #expect(project.canRemove(filters))
        try await ask(for: .integrate, in: scene)
        #expect(!project.canRemove(filters) && project.canRemove(export))
        project.remover.inspect(filters)
        #expect(project.remover.checked == nil && desk.looks == 0)
        try await fail(.integrate, in: scene)
        try await hear(.integrate, in: scene)
        #expect(project.canRemove(filters))
    }

    @Test func `the notice of an integration leaves with its worktree`() async throws {
        let scene = try await start()
        scene.project.choose(filters)
        try await ask(for: .integrate, in: scene)
        try desk.end(.integrate, merged)
        try #require(await waitUntil { scene.canvas.notice?.notice == .merged(request) })
        scene.project.remover.inspect(filters)
        scene.click(try await scene.dialog("Remover feat/filtros?").confirmButton)
        try #require(await waitUntil { desk.has(.remove) })
        desk.change { $0.worktrees.removeAll { $0.path == filters.path } }
        try desk.end(.remove, RemovalOutcome.removed(branch: "feat/filtros"))
        #expect(await waitUntil { scene.canvas.notice?.notice == .areaRemoved(branch: "feat/filtros") })
        #expect(scene.folders.isEmpty && !scene.controller.notices.has(.merged(request)))
    }
}
