import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

private let commit = String(repeating: "0a", count: 20)
/// The same as `Scene.home`, away from the main thread.
private let home = "/private/tmp"
private let main = Worktree(path: home, branch: "main", commit: commit, isMain: true, isCurrent: true)

private func worktree(_ name: String, _ creation: Worktree.Creation = .done) -> Worktree {
    Worktree(path: "/wt/" + name, branch: "feat/" + name, commit: commit, identity: name + "@1", creation: creation)
}

private func preview(_ ignored: [String] = []) -> RemovalPreview {
    RemovalPreview(ticket: UUID(), branch: "feat/exportar", ignored: ignored)
}

/// A repository that is not on any disk. It answers what is about taking its worktrees away, and the service answers the rest.
private final class FakeRemovals: Sendable {
    struct Look: Equatable {
        var folder: String
        var claim: WorktreeClaim
        var projects: [String]
    }

    struct State {
        var worktrees = [main, worktree("exportar"), worktree("timeout")]
        /// What each look finds, in order. The last one stays.
        var reports: [RemovalReport] = [.clean(preview())]
        /// How the removal ends. `nil` when nobody gets to know.
        var outcome: RemovalOutcome? = .removed(branch: "feat/exportar")
        var stranded: [StrandedFolder] = []
        var holdsLooking = false
        var holdsRemoving = false
        var holdsDismissing = false
        /// The service answers with an error that says nothing of the folder.
        var failsToRemove = false
        var refusesToDismiss = false
        /// What the service answers when it is asked for a worktree. Without it, that it could not.
        var makes: Worktree?
        /// No window gets to the service.
        var isOffline = false
        fileprivate(set) var looks: [Look] = []
        fileprivate(set) var answeredLooks = 0
        fileprivate(set) var tickets: [UUID] = []
        fileprivate(set) var dismissed: [UUID] = []
        fileprivate(set) var made = 0
        fileprivate(set) var readings = 0
        fileprivate var lists: Set<Int> = []
    }

    let state = Mutex(State())
    var looks: [Look] { state.withLock { $0.looks } }
    var answeredLooks: Int { state.withLock { $0.answeredLooks } }
    var tickets: [UUID] { state.withLock { $0.tickets } }
    var dismissed: [UUID] { state.withLock { $0.dismissed } }
    var readings: Int { state.withLock { $0.readings } }
    func change(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func service() -> TestService {
        TestService(
            git: LocalGit(timeout: .seconds(30)) { [self] folder in
                state.withLock { $0.worktrees.first { $0.path == folder }?.branch }
            },
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] _ in
                state.withLock {
                    $0.readings += 1
                    return .repository($0.worktrees, .complete)
                }
            }
        )
    }

    /// Stands between a window and the service.
    func connect(to service: TestService) throws -> Channel {
        if state.withLock({ $0.isOffline }) { throw NexoError.serviceUnavailable }
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body), answers(call, near) { continue }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(withStranded(frame)) }
            near.close()
        }
        return windowSide
    }

    private func answers(_ call: Message.Call, _ channel: Channel) -> Bool {
        switch call.request {
        case .inspectRemoval(let folder, let claim, let projects):
            change { $0.looks.append(Look(folder: folder, claim: claim, projects: projects)) }
            Task {
                await wait(while: \.holdsLooking)
                let report = state.withLock { state in
                    state.answeredLooks += 1
                    return state.reports.count > 1 ? state.reports.removeFirst() : state.reports[0]
                }
                send(.success(report), call.n, channel)
            }
        case .removeWorktree(let ticket):
            change { $0.tickets.append(ticket) }
            Task {
                await wait(while: \.holdsRemoving)
                if state.withLock({ $0.failsToRemove }) {
                    return send(Result<Done, NexoError>.failure(.serviceUnavailable), call.n, channel)
                }
                let outcome = state.withLock { state in
                    if case .removed(let branch) = state.outcome { state.worktrees.removeAll { $0.branch == branch } }
                    return state.outcome
                }
                if let outcome { send(.success(outcome), call.n, channel) } else { channel.close() }
            }
        case .dismissStranded(let id):
            change { $0.dismissed.append(id) }
            Task {
                await wait(while: \.holdsDismissing)
                let isRefused = state.withLock { state in
                    if !state.refusesToDismiss { state.stranded.removeAll { $0.id == id } }
                    return state.refusesToDismiss
                }
                send(isRefused ? .failure(.storageFailed) : .success(Done()), call.n, channel)
            }
        case .branches:
            let branches = state.withLock { state in
                let used = state.worktrees.compactMap { worktree in
                    worktree.branch.map { Branch(name: $0, isInUse: true, worktree: worktree.path) }
                }
                return used + ["feat/exportar", "feat/livre"].filter { name in !used.contains { $0.name == name } }
                    .map { Branch(name: $0) }
            }
            send(.success(BranchReport.branches(branches, isTruncated: false)), call.n, channel)
        case .checkWorktree: send(.success(WorktreeCheck(problem: nil)), call.n, channel)
        case .createWorktree:
            let made = state.withLock { state in
                state.made += 1
                if let made = state.makes { state.worktrees.append(made) }
                return state.makes
            }
            if let made {
                send(.success(WorktreeOutcome.created(made)), call.n, channel)
            } else {
                send(Result<Done, NexoError>.failure(.serviceUnavailable), call.n, channel)
            }
        case .list:
            change { $0.lists.insert(call.n) }
            return false
        default: return false
        }
        return true
    }

    private func wait(while isHeld: (State) -> Bool) async {
        while state.withLock({ isHeld($0) }) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func send<Answer: Encodable>(_ result: Result<Answer, NexoError>, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(result, n: n) { channel.send(frame) }
    }

    /// The service of the test has no folder halfway, and this puts them in its answer to `list`.
    private func withStranded(_ frame: Frame) -> Frame {
        guard frame.kind == .control, let n = try? Message.readNumber(frame.body) else { return frame }
        let stranded = state.withLock { $0.lists.remove(n) == nil ? [] : $0.stranded }
        guard !stranded.isEmpty, var answer = try? JSONSerialization.jsonObject(with: frame.body) as? [String: Any],
              var body = answer["body"] as? [String: Any], var session = body["ok"] as? [String: Any],
              let folders = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(stranded)) else { return frame }
        session["stranded"] = folders
        body["ok"] = session
        answer["body"] = body
        guard let changed = try? JSONSerialization.data(withJSONObject: answer) else { return frame }
        return Frame(kind: .control, body: changed)
    }
}

/// About the selected worktree.
@MainActor
private extension WorktreePanelModel {
    var isChecking: Bool { selectedWithMenu.map { isChecking($0) } ?? false }
    var canRemoveSelected: Bool { selectedWithMenu.map { canRemove($0) } ?? false }

    func removeSelected() {
        if let worktree = selectedWithMenu { remove(worktree) }
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var remover: WorktreeRemover { project.remover }
    var panel: WorktreePanelModel? { canvas.worktreePanel?.model }
    var question: RemovalQuestionView? { canvas.modal as? RemovalQuestionView }
    /// The same, when it has the files that Git ignores.
    var listed: RemovalQuestionView? { question.flatMap { $0.list.superview == nil ? nil : $0 } }
    var folders: [String] { controller.document.areas.map(\.folder) }
    var activeFolder: String? {
        controller.document.areas.first { $0.id == controller.document.activeArea }?.folder
    }

    func settle() async throws {
        try #require(await waitUntil { !self.project.worktrees.isReading })
        // Behind whatever is still on its way, in both directions.
        _ = try await controller.connection.client?.request(.clock, as: Int.self)
        await project.finishTelling()
    }

    func press(_ key: Int) { self.key(String(UnicodeScalar(key)!), [.function, .numericPad]) }
    func pressReturn(isRepeat: Bool = false) { key("\r", code: 36, isRepeat: isRepeat) }

    /// Opens the panel with this worktree selected.
    func openPanel(on name: String = "exportar") async throws -> WorktreePanelModel {
        if panel == nil { click(canvas.worktreeBar) }
        let panel = try #require(self.panel)
        try await settle()
        // The arrows skip what cannot be chosen.
        let index = try #require(panel.enabledWorktrees.firstIndex { $0.path == "/wt/" + name })
        let start = try #require(panel.enabledWorktrees.firstIndex { $0.path == panel.selectedPath })
        panel.moveSelection(delta: index - start)
        try #require(panel.selectedPath == "/wt/" + name)
        return panel
    }

    /// Until the service has looked at the worktree and the window said what it found.
    func ask() async throws {
        try await openPanel().removeSelected()
        try #require(await waitUntil { self.canvas.modal != nil })
        window.layoutIfNeeded()
    }

    /// Says yes to what the service found.
    func confirm() throws {
        click(try #require(question).confirmButton)
    }

    /// The service stops, and no other comes.
    func loseService(_ removals: FakeRemovals) async throws {
        removals.change { $0.isOffline = true }
        service.crash()
        try #require(await waitUntil { self.controller.connection.client == nil && self.canvas.notice?.button != nil })
    }
}

/// How a worktree is taken away, from the panel to the area that leaves the canvas.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeRemovalScreensTests {
    private let removals = FakeRemovals()

    private func start(_ projects: [Workspace] = [Workspace(id: Scene.project, folder: home)]) async throws -> Scene {
        let service = removals.service(), removals = removals
        let scene = Scene(service: service, noticeDuration: .seconds(60), projects: projects) { try removals.connect(to: service) }
        scene.controller.environment.typingPause = .zero
        await scene.controller.start()
        try await scene.settle()
        return scene
    }

    // MARK: From the panel to the canvas

    @Test func `a worktree goes from the panel to the Trash, and its area leaves the canvas`() async throws {
        removals.change {
            $0.holdsLooking = true
            $0.holdsRemoving = true
        }
        let scene = try await start([Workspace(id: Scene.project, folder: home), Workspace(id: UUID(), folder: "/wt/outro")])
        scene.project.choose(worktree("timeout"))
        scene.project.choose(worktree("exportar"))
        let before = scene.controller.document, camera = scene.canvas.camera
        let panel = try await scene.openPanel()
        #expect(panel.focusOrder == [.list, .actions, .create, .close] && panel.canRemoveSelected)
        scene.key("\t", code: 48)
        #expect(panel.focus == .actions && panel.showsFocusRing && panel.selectedPath == "/wt/exportar")
        #expect(scene.announcements.last == "Ações de feat/exportar, botão")
        _ = try await scene.menuButton(of: "/wt/exportar")
        var canRemove: [Bool] = []
        scene.whenMenuOpens {
            canRemove.append($0.items[3].isEnabled)
            $0.performActionForItem(at: 3)
        }
        scene.pressReturn()

        #expect(panel.isChecking && scene.canvas.worktreePanel != nil && scene.canvas.modal == nil)
        #expect(scene.announcements.last == "Conferindo feat/exportar…")
        // The keyboard stays where it was, and asking again does nothing.
        #expect(panel.focus == .actions && panel.focusOrder.contains(.actions))
        scene.pressReturn()
        #expect(canRemove == [true, false])
        try #require(await waitUntil { !removals.looks.isEmpty })
        let looked = FakeRemovals.Look(
            folder: "/wt/exportar", claim: WorktreeClaim(project: home, identity: "exportar@1"), projects: [home, "/wt/outro"]
        )
        removals.change { $0.holdsLooking = false }
        try #require(await waitUntil { scene.question != nil })
        #expect(removals.looks == [looked] && scene.canvas.worktreePanel == nil && removals.tickets.isEmpty)

        let question = try #require(scene.question)
        #expect(question.title.text == "Remover esta worktree?" && scene.listed == nil)
        #expect([question.branch, question.folder, question.secondary].map(\.text) == [
            "feat/exportar", "/wt/exportar",
            "A pasta está sem alterações pendentes e sem terminais ativos.\nSó a pasta será removida. A branch fica no Git.",
        ])
        #expect(question.accessibilityLabel() == "Remover esta worktree? feat/exportar")
        #expect([question.backButton, question.confirmButton].map(\.label.text) == ["Voltar", "Remover worktree"])
        scene.window.layoutIfNeeded()
        #expect(question.card.frame == CGRect(x: 290, y: 245, width: 540, height: 291))
        #expect([question.branch, question.folder, question.secondary].map(\.frame.minY) == [78, 104, 145])
        #expect(question.secondary.linePitch == 27 && question.confirmButton.style == .destructive)
        #expect(question.backButton.frame == CGRect(x: 196, y: 230, width: 116, height: 42))
        #expect(question.confirmButton.frame == CGRect(x: 324, y: 230, width: 188, height: 42))
        #expect(scene.window.firstResponder === question.backButton)
        scene.pressReturn()
        #expect(scene.question === question && removals.tickets.isEmpty)
        scene.click(question.confirmButton)
        try #require(await waitUntil { !removals.tickets.isEmpty })
        #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .removing("feat/exportar"))
        #expect(scene.canvas.notice?.text.text == "Removendo feat/exportar…" && scene.canvas.notice?.button == nil)
        // Until the service says so, everything is as it was.
        #expect(scene.controller.document == before && scene.remover.state == .underway)

        let readings = removals.readings
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { scene.folders == ["/wt/timeout"] })
        #expect(scene.activeFolder == nil && scene.canvas.camera == camera && scene.remover.state == .none)
        #expect(scene.canvas.areaViews.map(\.areaID) == before.areas.filter { $0.folder == "/wt/timeout" }.map(\.id))
        let notice = try #require(scene.canvas.notice)
        #expect(notice.text.text == "Área removida. A branch feat/exportar foi mantida." && notice.notice.tone == .success)
        #expect(notice.button?.label.text == "Ver branches")
        #expect(await waitUntil { removals.readings > readings })
        try await scene.settle()
        #expect(scene.layoutFile.read() == .current(scene.controller.document) && scene.folders == ["/wt/timeout"])
        // There is nothing to undo: the folder is not in the canvas.
        let after = scene.controller.document
        scene.project.undoLayout()
        #expect(scene.controller.document == after)
    }

    @Test func `the branch that stayed is selected in the list of the branches, and Esc leads to the canvas`() async throws {
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.canvas.notice?.button?.label.text == "Ver branches" })
        scene.click(try #require(scene.canvas.notice?.button))
        let list = try #require(scene.canvas.modal as? BranchListView)
        #expect(await waitUntil { list.state.selected == "feat/exportar" && list.state.content != .loading })
        try await scene.settle()
        #expect(list.state.selected == "feat/exportar" && removals.state.withLock { $0.made } == 0)
        #expect(scene.canvas.notice?.notice != .areaRemoved(branch: "feat/exportar"))
        scene.esc()
        #expect(scene.canvas.modal == nil)
        // Asked for from the form, it goes back there.
        scene.project.creator.open()
        let form = try #require(scene.canvas.modal as? WorktreeFormView)
        scene.click(form.existingButton)
        scene.esc()
        #expect(scene.canvas.modal is WorktreeFormView)
    }

    @Test func `a terminal that is still open stays on the canvas, and is of the project`() async throws {
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        let area = try #require(scene.canvas.areaViews.first)
        scene.drawArea(scene.canvas.shown(area.areaFrame).insetBy(dx: 60, dy: 60))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let node = try #require(scene.controller.document.nodes.first)
        #expect(node.area != nil)
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.folders.isEmpty })
        let after = try #require(scene.controller.document.nodes.first)
        #expect(after.area == nil && after.id == node.id && after.frame == node.frame && scene.canvas.frameViews.count == 1)
        #expect(scene.service.shells[0].terminated == false)
    }

    enum Gesture: CaseIterable { case move, resize, draw }

    /// The pointer is still down when the area leaves.
    @Test(arguments: Gesture.allCases)
    func `a gesture goes on when the area under it leaves`(gesture: Gesture) async throws {
        removals.change { $0.holdsRemoving = true }
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        let area = scene.canvas.shown(try #require(scene.canvas.areaViews.first).areaFrame)
        scene.drawArea(CGRect(x: area.minX + 30, y: area.minY + 60, width: 300, height: 180))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0], before = frameView.frame
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        let shown = scene.canvas.convert(frameView.bounds, from: frameView)
        let start = switch gesture {
        case .move: CGPoint(x: shown.minX + shown.width / 3, y: shown.minY + 17)
        case .resize: CGPoint(x: shown.maxX, y: shown.maxY)
        case .draw: CGPoint(x: shown.minX + 20, y: shown.maxY + 20)
        }
        if gesture == .draw { scene.pickTool() }
        scene.mouse(.leftMouseDown, start.x, start.y)
        scene.mouse(.leftMouseDragged, start.x + 30, start.y + 20)
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { scene.folders.isEmpty })
        scene.mouse(.leftMouseDragged, start.x + 60, start.y + 40)
        if gesture == .draw { #expect(scene.canvas.preview != nil) }
        scene.mouse(.leftMouseUp, start.x + 60, start.y + 40)

        let scale = scene.canvas.camera.scale, node = try #require(scene.controller.document.nodes.first)
        switch gesture {
        case .move: #expect(frameView.frame.origin != before.origin && frameView.frame.size == before.size)
        case .resize: #expect(frameView.frame.width > before.width && frameView.frame.origin == before.origin)
        case .draw:
            // Each of them has its time on the canvas, whichever comes first.
            #expect(await waitUntil {
                scene.controller.notices.has(.destinationChanged)
                    && scene.controller.notices.temporary == .areaRemoved(branch: "feat/exportar")
            })
            #expect(frameView.frame == before && scene.canvas.preview == nil && !scene.canvas.isToolActive)
            // The next one is of the project.
            scene.drawArea(CGRect(x: start.x, y: start.y, width: 300 * scale, height: 180 * scale))
            #expect(await waitUntil { scene.canvas.frameViews.count == 2 })
            #expect(scene.service.shells.map(\.folder) == ["/wt/exportar", home])
        }
        #expect(node.id == frameView.id.value && node.area == nil && node.frame == frameView.frame)
        #expect(scene.controller.document.nodes.allSatisfy { $0.area == nil } && scene.activeFolder == nil)
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
        #expect(scene.service.shells.allSatisfy { !$0.terminated })
    }

    @Test(arguments: [false, true])
    func `the map and the search that are open lose the area, and the terminal in use stays in use`(isSearch: Bool) async throws {
        removals.change { $0.holdsRemoving = true }
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        let area = scene.canvas.shown(try #require(scene.canvas.areaViews.first).areaFrame)
        scene.drawArea(CGRect(x: area.minX + 30, y: area.minY + 60, width: 300, height: 180))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 && scene.canvas.frameViews[0].isFocused })
        let terminal = scene.canvas.frameViews[0].id.value, key = CanvasController.worktreeKey(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        if isSearch { scene.controller.openSearchPanel() } else { scene.controller.openMapPanel() }
        scene.canvas.searchPanel?.model.query = "exportar"
        let results = { scene.canvas.searchPanel?.model.results.map(\.target) }
        let areas = { scene.canvas.mapPanel?.model.areas.map(\.id) ?? [] }
        if isSearch { #expect(results()?.contains(.worktree(key)) == true) } else { #expect(areas().count == 1 && !areas().contains(nil)) }
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { scene.folders.isEmpty })
        #expect(await waitUntil { isSearch ? results()?.contains(.worktree(key)) == false : areas() == [nil] })
        if isSearch { scene.canvas.searchPanel?.model.query = "" }
        #expect(isSearch
            ? scene.canvas.searchPanel?.model.recentItems.map(\.target).contains(.terminal(terminal)) == true
            : scene.canvas.mapPanel?.model.terminals.map(\.id) == [terminal])
        #expect(scene.activeFolder == nil && scene.project.activeAreaFolder == nil)
        scene.esc()
        #expect(scene.canvas.frameViews.map(\.id.value) == [terminal] && scene.canvas.frameViews[0].isFocused)
    }

    @Test func `the list of the branch that stayed has nothing of a form left halfway, which stays as it was`() async throws {
        removals.change { $0.holdsRemoving = true }
        let scene = try await start(), creator = scene.project.creator
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        creator.open()
        let form = try #require(scene.canvas.modal as? WorktreeFormView)
        // The list of the form says that the branch is in the worktree.
        scene.click(form.existingButton)
        let used = try #require(scene.canvas.modal as? BranchListView)
        #expect(await waitUntil { used.state.rows.first { $0.branch == "feat/exportar" }.map { $0.place != .free } == true })
        scene.esc()
        let again = try #require(scene.canvas.modal as? WorktreeFormView)
        again.branch.onChange?("feat/rascunho")
        again.folder.onChange?("/wt/escolhida")
        scene.esc()
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { scene.canvas.notice?.button?.label.text == "Ver branches" })
        scene.click(try #require(scene.canvas.notice?.button))
        let list = try #require(scene.canvas.modal as? BranchListView)
        #expect(list.state.content == .loading)
        #expect(await waitUntil { list.state.rows.first { $0.branch == "feat/exportar" }?.place == .free })
        #expect(list.state.selected == "feat/exportar" && list.state.footer?.text.contains("escolhida") != true)
        scene.esc()
        #expect(scene.canvas.modal == nil)
        creator.open()
        let last = try #require(scene.canvas.modal as? WorktreeFormView)
        #expect(last.state.name == "feat/rascunho" && last.state.folder == "/wt/escolhida")
        scene.esc()
        // Also when the branch is opened from that list.
        removals.change { $0.makes = worktree("exportar") }
        creator.openList(selecting: "feat/exportar")
        let lone = try #require(scene.canvas.modal as? BranchListView)
        #expect(await waitUntil { lone.state.isReady && lone.state.rows.first { $0.branch == "feat/exportar" }?.place == .free })
        scene.click(lone.confirmButton)
        #expect(await waitUntil { scene.folders == ["/wt/exportar"] && !creator.isMaking })
        creator.open()
        #expect((scene.canvas.modal as? WorktreeFormView)?.state.name == "feat/rascunho")
    }

    @Test func `what cannot leave cannot be asked for`() async throws {
        removals.change { $0.worktrees.append(worktree("parada", .unfinished)) }
        let scene = try await start(), panel = try await scene.openPanel()
        #expect(panel.canRemoveSelected && !scene.project.canRemove(main) && !scene.project.canRemove(worktree("parada", .unfinished)))
        panel.moveSelection(delta: 1)
        panel.moveSelection(delta: 1)
        #expect(panel.selectedPath == home && !panel.canRemoveSelected && !panel.focusOrder.contains(.actions))
        panel.remove(main)
        #expect(removals.looks.isEmpty)
        // One at a time.
        removals.change { $0.holdsRemoving = true }
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.remover.isRemoving })
        let again = try await scene.openPanel(on: "timeout")
        #expect(again.removal == .underway && !again.canRemoveSelected && again.focusOrder.contains(.actions))
        again.removeSelected()
        removals.change { $0.holdsRemoving = false }
        #expect(await waitUntil { again.canRemoveSelected && again.removal == .none })
        #expect(removals.looks.count == 1 && removals.tickets.count == 1)
    }

    // MARK: An answer that nobody waits for

    enum Leaving: CaseIterable { case anotherRow, panelClosed, anotherProject, form }

    @Test(arguments: Leaving.allCases)
    func `whoever goes away while the service looks hears nothing of it`(leaving: Leaving) async throws {
        removals.change { $0.holdsLooking = true }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), remover = scene.remover
        let panel = try await scene.openPanel()
        panel.removeSelected()
        #expect(panel.isChecking && remover.checked?.path == "/wt/exportar")
        try #require(await waitUntil { removals.looks.count == 1 })
        switch leaving {
        case .anotherRow: scene.press(NSDownArrowFunctionKey)
        case .panelClosed: scene.esc()
        case .anotherProject: await scene.controller.enter(other.id)
        case .form: panel.onCreate()
        }
        #expect((remover.checked == nil && remover.state == .none && !panel.isChecking) || leaving != .anotherRow)
        #expect(remover.checked == nil && remover.inspection == nil)
        removals.change { $0.holdsLooking = false }
        try #require(await waitUntil { removals.answeredLooks == 1 })
        try await scene.settle()
        #expect(scene.canvas.dialog == nil && scene.question == nil && removals.tickets.isEmpty)
        if leaving == .anotherRow { #expect(scene.panel === panel && panel.selectedPath == "/wt/timeout") }
    }

    enum Loss: CaseIterable { case panel, project, service }

    /// macOS closes the menu, but a choice may already be on its way.
    @Test(arguments: Loss.allCases)
    func `a menu does nothing without its panel, its project or the service`(loss: Loss) async throws {
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        _ = try await scene.openPanel()
        let menu = try await scene.openMenu(of: "/wt/timeout"), panel = scene.canvas.worktreePanel
        #expect(menu.items.map(\.isEnabled) == [false, false, true, true])
        switch loss {
        case .panel: scene.esc()
        case .project: await scene.controller.enter(other.id)
        case .service:
            try await scene.loseService(removals)
            #expect(!menu.items[3].isEnabled)
        }
        #expect((panel?.window == nil) == (loss != .service))
        menu.performActionForItem(at: 3)
        if loss != .service { menu.performActionForItem(at: 2) }
        #expect(scene.canvas.modal == nil && scene.project.remover.checked == nil && removals.looks.isEmpty)
    }

    @Test func `the row says that the service is looking, and asking for another one leaves the first`() async throws {
        removals.change { $0.holdsLooking = true }
        let scene = try await start(), panel = try await scene.openPanel()
        try await scene.openMenu(of: "/wt/timeout").performActionForItem(at: 3)
        #expect(scene.remover.checked == worktree("timeout") && panel.isChecking(worktree("timeout")))
        #expect(panel.selectedPath == "/wt/exportar" && !panel.isChecking(worktree("exportar")))
        let checking = try await scene.openMenu(of: "/wt/timeout")
        #expect(checking.items.map(\.isEnabled) == [false, false, true, false])
        try #require(await waitUntil { removals.looks.count == 1 })

        try await scene.openMenu(of: "/wt/exportar").performActionForItem(at: 3)
        #expect(scene.remover.checked == worktree("exportar") && !panel.isChecking(worktree("timeout")))
        removals.change { $0.holdsLooking = false }
        _ = try await scene.removalQuestion(of: "feat/exportar")
        #expect(removals.looks.map(\.claim.identity) == ["timeout@1", "exportar@1"])
        #expect(scene.question?.folder.text == "/wt/exportar")
    }

    // MARK: The files that Git ignores

    @Test(arguments: [Metrics.window, Metrics.minWindow], [Theme.light, .dark])
    func `every ignored file is in the question, which fits in the window`(size: CGSize, theme: Theme) async throws {
        let files = ["node_modules/", ".env"] + (1...60).map { "build/" + String(repeating: "pasta/", count: $0 % 30) + "\($0).o" }
        removals.change { $0.reports = [.clean(preview(files))] }
        let scene = try await start()
        scene.window.setContentSize(size)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        try await scene.ask()
        let view = try #require(scene.listed)
        #expect(view.title.text == "Remover esta worktree?")
        #expect(view.branch.text == "feat/exportar" && view.folder.text == "/wt/exportar")
        #expect(view.headingLabel.text == "Arquivos ignorados que vão junto para a Lixeira:")
        #expect(view.names.string == files.joined(separator: "\n") && view.tokens.text == Tokens.of(theme).text)
        #expect(view.backButton.label.text == "Voltar" && view.confirmButton.label.text == "Remover worktree")
        #expect(scene.canvas.bounds.contains(view.card.frame))
        let rows: [NSView] = [
            view.title, view.branch, view.folder, view.secondary, view.headingLabel, view.list, view.confirmButton,
        ]
        for (above, below) in zip(rows, rows.dropFirst()) { #expect(above.frame.maxY <= below.frame.minY) }
        #expect((rows + [view.backButton]).allSatisfy { view.card.bounds.contains($0.frame) })
        #expect(view.backButton.frame.maxX < view.confirmButton.frame.minX)
        #expect(view.names.frame.width == view.list.contentSize.width)
    }

    @Test func `the question without ignored files keeps its compact spacing`() {
        let question = RemovalQuestionView(branch: "feat/exportar", folder: "/wt/exportar", files: [], theme: .dark) { _ in }
        question.frame = CGRect(origin: .zero, size: Metrics.minWindow)
        question.layoutSubtreeIfNeeded()
        #expect(question.card.frame == CGRect(x: 75, y: 99, width: 491, height: 283))
        #expect([question.branch, question.folder, question.secondary].map(\.frame.minY) == [71, 94, 130])
        #expect(question.secondary.linePitch == 24)
        #expect(question.backButton.frame == CGRect(x: 179, y: 226, width: 105, height: 34))
        #expect(question.confirmButton.frame == CGRect(x: 294, y: 226, width: 171, height: 34))
    }

    /// The branch and the folder take the lines they need, and the card grows.
    @Test(arguments: [Metrics.window, Metrics.minWindow], [[], [".env", "node_modules/"]])
    func `a long branch and a long folder are whole in the question`(size: CGSize, files: [String]) {
        let branch = "feat/" + String(repeating: "um-nome-comprido-", count: 5)
        let folder = "~/Projetos/" + String(repeating: "uma-pasta-comprida/", count: 8) + "fim"
        for theme in Theme.allCases {
            let view = RemovalQuestionView(branch: branch, folder: folder, files: files, theme: theme) { _ in }
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            #expect(view.branch.text == branch && view.folder.text == folder)
            for label in [view.branch, view.folder] {
                #expect(label.frame.height > label.lineHeight && label.frame.height >= label.height(forWidth: label.frame.width))
            }
            let short = RemovalQuestionView(branch: "feat/a", folder: "~/a", files: files, theme: theme) { _ in }
            short.frame = view.frame
            short.layoutSubtreeIfNeeded()
            #expect(view.bounds.contains(view.card.frame) && view.card.frame.height > short.card.frame.height)
            let rows: [NSView] = [view.title, view.branch, view.folder, view.secondary]
                + (files.isEmpty ? [] : [view.headingLabel, view.list]) + [view.confirmButton]
            for (above, below) in zip(rows, rows.dropFirst()) { #expect(above.frame.maxY <= below.frame.minY) }
            #expect((rows + [view.backButton]).allSatisfy { view.card.bounds.contains($0.frame) })
            #expect(view.branch.color == Tokens.of(theme).text.ns && view.folder.color == Tokens.of(theme).secondary.ns)
        }
    }

    /// Without it, the question would be about another folder, which may be there too.
    @Test func `what is not seen in a folder has a sign in the question, and the service gets the real one`() async throws {
        let odd = Worktree(path: "/wt/expor\ttar\u{202E}", branch: "feat/exportar", commit: commit, identity: "odd@1")
        removals.change { $0.worktrees = [main, worktree("timeout"), odd] }
        let scene = try await start()
        _ = try await scene.openPanel(on: "timeout")
        try await scene.openMenu(of: odd.path).performActionForItem(at: 3)
        let question = try await scene.removalQuestion(of: "feat/exportar")
        #expect(question.folder.text == "/wt/expor␉tar\u{FFFD}")
        #expect(question.folder.accessibilityValue() as? String == "/wt/expor␉tar\u{FFFD}")
        #expect(removals.looks.map(\.folder) == [odd.path])
    }

    /// No window that small has room for it. The buttons stay, and VoiceOver has all of it.
    @Test func `a folder longer than the window loses its middle, and comes back in a larger one`() {
        let folder = "/" + String(repeating: "pasta/", count: 160) + "fim"
        let view = RemovalQuestionView(branch: "feat/a", folder: folder, files: [".env"], theme: .light) { _ in }
        view.frame = CGRect(origin: .zero, size: Metrics.minWindow)
        view.layoutSubtreeIfNeeded()
        #expect(view.folder.text.contains("…") && view.folder.text.hasSuffix("/fim") && view.folder.text.hasPrefix("/pasta/"))
        #expect(view.folder.accessibilityValue() as? String == folder)
        #expect(view.bounds.contains(view.card.frame) && view.card.bounds.contains(view.confirmButton.frame))
        let short = view.list.frame.height
        #expect(short > 0 && short < Metrics.RemovalList.minListHeight)
        view.frame = CGRect(x: 0, y: 0, width: 1120, height: 1400)
        view.layoutSubtreeIfNeeded()
        #expect(view.folder.text == folder && view.list.frame.height == short)
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `the list is as tall as its names, and scrolls only when they do not fit`(size: CGSize) {
        func question(_ files: [String]) -> RemovalQuestionView {
            let view = RemovalQuestionView(branch: "feat/a", folder: "~/a", files: files, theme: .light) { _ in }
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            return view
        }
        let one = question([".env"]), two = question([".env", "build/"]), many = question((1...40).map { "saida/\($0).o" })
        #expect(one.list.frame.height < two.list.frame.height && two.list.frame.height < many.list.frame.height)
        #expect(many.list.frame.height <= Metrics.RemovalList.listHeight)
        // The card gives back what the list does not take.
        #expect(two.card.frame.height - one.card.frame.height == two.list.frame.height - one.list.frame.height)
        // Around where a path takes one more line, too.
        let paths = (30...75).map { question([String(repeating: "a", count: $0)]) }
        for view in [one, two] + paths {
            #expect(view.names.frame.height <= view.list.contentSize.height && view.list.verticalScrollElasticity == .none)
            #expect(view.names.frame.width == view.list.contentSize.width)
        }
        #expect(paths.last?.list.frame.height ?? 0 > one.list.frame.height)
        #expect(many.names.frame.height > many.list.contentSize.height && many.list.verticalScrollElasticity == .automatic)
    }

    @Test func `the list stays at its top when the window changes its size`() throws {
        let files = (1...38).map { "saida/\($0)" + String(repeating: "-longo", count: $0 % 14) + ".o" }
        let view = RemovalQuestionView(branch: "feat/a", folder: "~/a", files: files, theme: .dark) { _ in }
        for size in [Metrics.window, Metrics.minWindow, Metrics.window, Metrics.minWindow, Metrics.window] {
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            #expect(view.list.contentView.bounds.minY == 0, "\(size)")
        }

        // What says that there is more has the round corners of the list.
        let fade = try #require(view.card.subviews.compactMap { $0 as? FadeView }.first)
        #expect(!fade.isHidden && fade.frame.width == view.list.frame.width && fade.frame.maxY == view.list.frame.maxY)
        let image = try #require(fade.bitmapImageRepForCachingDisplay(in: fade.bounds))
        fade.cacheDisplay(in: fade.bounds, to: image)
        let last = image.pixelsHigh - 1
        func alpha(_ x: Int) -> CGFloat { image.colorAt(x: x, y: last)?.alphaComponent ?? 0 }
        #expect(alpha(1) < 0.1 && alpha(image.pixelsWide - 2) < 0.1 && alpha(image.pixelsWide / 2) > 0.8)
    }

    @Test func `the keyboard goes through the list and the buttons, and only Space confirms`() async throws {
        let files = (1...400).map { "saida/\($0).o" }
        removals.change { $0.reports = [.clean(preview(files))] }
        let scene = try await start()
        try await scene.ask()
        let view = try #require(scene.listed), clip = view.list.contentView
        #expect(scene.window.firstResponder === view.backButton && !view.names.acceptsFirstResponder)
        #expect(clip.bounds.minY == 0)
        // Held since the panel, or pressed again.
        for isRepeat in [true, false] { scene.pressReturn(isRepeat: isRepeat) }
        #expect(scene.canvas.modal === view && removals.tickets.isEmpty)

        scene.press(NSDownArrowFunctionKey)
        #expect(clip.bounds.minY == Metrics.RemovalList.step)
        scene.press(NSPageDownFunctionKey)
        let page = clip.bounds.minY
        #expect(page > Metrics.RemovalList.step * 2)
        scene.press(NSUpArrowFunctionKey)
        #expect(clip.bounds.minY == page - Metrics.RemovalList.step)
        scene.press(NSEndFunctionKey)
        let end = clip.bounds.minY
        #expect(abs(end + view.list.contentSize.height - view.names.frame.height) <= 1 && end > page)
        for key in [NSDownArrowFunctionKey, NSPageDownFunctionKey] {
            scene.press(key)
            #expect(clip.bounds.minY == end)
        }
        scene.press(NSPageUpFunctionKey)
        #expect(clip.bounds.minY < end)
        scene.press(NSHomeFunctionKey)
        scene.press(NSUpArrowFunctionKey)
        #expect(clip.bounds.minY == 0)

        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === view.confirmButton)
        scene.pressReturn()
        #expect(scene.canvas.modal === view && removals.tickets.isEmpty)
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === view.backButton)
        scene.key("\u{19}", .shift, code: 48)
        scene.key(" ", code: 49)
        #expect(await waitUntil { removals.tickets.count == 1 })
        #expect(scene.canvas.modal == nil)
    }

    @Test func `giving up leaves everything as it was`() async throws {
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        let document = scene.controller.document
        for files in [[], [".env"]] {
            removals.change { $0.reports = [.clean(preview(files))] }
            for gesture in 0..<3 {
                try await scene.ask()
                #expect((scene.listed != nil) == !files.isEmpty)
                switch gesture {
                case 0: scene.esc()
                case 1: scene.key(" ", code: 49)
                default: scene.click(try #require(scene.question?.closeButton))
                }
                #expect(scene.canvas.modal == nil && scene.remover.state == .none)
            }
        }
        try await scene.settle()
        #expect(removals.tickets.isEmpty && scene.controller.document == document && scene.canvas.notice == nil)
    }

    // MARK: What does not let it leave

    /// `button` is the one that is not "Voltar".
    struct Refusal: CustomTestStringConvertible, Sendable {
        var problem: RemovalProblem
        var title: String
        var text: String
        var secondary = ""
        var button: String?
        var testDescription: String { "\(problem)" }
    }

    @Test(arguments: [
        Refusal(
            problem: .changes(files: 3, untracked: 0), title: "Preservar alterações",
            text: "feat/exportar tem mudanças sem commit.",
            secondary: "Revise os 3 arquivos antes de remover esta worktree. A pasta será mantida.", button: "Revisar arquivos"
        ),
        Refusal(
            problem: .changes(files: 1, untracked: 0), title: "Preservar alterações",
            text: "feat/exportar tem mudanças sem commit.",
            secondary: "Revise o arquivo antes de remover esta worktree. A pasta será mantida.", button: "Revisar arquivos"
        ),
        Refusal(
            problem: .changes(files: 0, untracked: 2), title: "Arquivos não rastreados",
            text: "Existem dois arquivos fora do controle de versão.",
            secondary: "A remoção fica bloqueada para preservar os arquivos.", button: "Conferir arquivos"
        ),
        Refusal(
            problem: .changes(files: 0, untracked: 1), title: "Arquivos não rastreados",
            text: "Existe um arquivo fora do controle de versão.",
            secondary: "A remoção fica bloqueada para preservar o arquivo.", button: "Conferir arquivos"
        ),
        Refusal(
            problem: .terminals(2), title: "Área em uso", text: "Há dois terminais ativos em feat/exportar.",
            secondary: "A worktree foi mantida e os comandos continuam.", button: "Mostrar área"
        ),
        Refusal(
            problem: .terminals(1), title: "Área em uso", text: "Há um terminal ativo em feat/exportar.",
            secondary: "A worktree foi mantida e os comandos continuam.", button: "Mostrar área"
        ),
        Refusal(
            problem: .git(.gitBusy), title: "Git ocupado", text: "Outra operação está usando este repositório.",
            secondary: "Aguarde a conclusão antes de tentar novamente."
        ),
        Refusal(
            problem: .extraRecord, title: "A pasta não foi removida",
            text: "O Git guarda nesta worktree dados que o Nexo não sabe preservar. Remova pelo terminal."
        ),
    ])
    func `each reason says what to do, and leads there`(refusal: Refusal) async throws {
        removals.change { $0.reports = [.blocked(refusal.problem, branch: "feat/exportar")] }
        let scene = try await start()
        try await scene.ask()
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == refusal.title && dialog.titles == ["Voltar"] + [refusal.button].compactMap(\.self))
        #expect(dialog.lines.map(\.text) == [refusal.text, refusal.secondary].filter { !$0.isEmpty })
        #expect(scene.window.firstResponder === dialog.cancelButton && scene.canvas.worktreePanel == nil)
        scene.pressReturn()
        #expect(scene.canvas.dialog === dialog)

        scene.click(dialog.confirmButton)
        #expect(scene.canvas.modal == nil && removals.tickets.isEmpty)
        #expect(scene.revealedFolders == (refusal.button?.hasSuffix("arquivos") == true ? ["/wt/exportar"] : []))
        #expect(scene.activeFolder == (refusal.button == "Mostrar área" ? "/wt/exportar" : nil))
    }

    /// Every reason there is, with a name longer than any card.
    @Test(arguments: [
        .terminals(12), .terminalsUnknown, .inUse, .changes(files: 1200, untracked: 40), .changes(files: 0, untracked: 1200),
        .operationUnderway, .hiddenFiles, .mainWorktree, .projectWorktree, .locked, .detached, .gone, .linked, .hasSubmodule,
        .extraRecord, .hasRepository, .hasDisk, .tooManyIgnored, .tooManyFiles, .git(.gitBusy), .git(.needsPrograms),
        .git(.conditionalSettings), .git(.filesMissing), .git(.tooSlow), .git(.denied), .git(.other),
    ] as [RemovalProblem])
    func `all of a reason fits in its card, also in the smallest window`(problem: RemovalProblem) async throws {
        let name = "feat/" + String(repeating: "um-nome-comprido-", count: 14)
        let scene = try await start()
        scene.window.setContentSize(Metrics.minWindow)
        for failure in [.blocked(problem, name: name), .refused, .inTrash, .unknown] as [RemovalFailure] {
            let dialog = DialogView(.notRemoved(failure), theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
            scene.canvas.addSubview(dialog)
            defer { dialog.removeFromSuperview() }
            dialog.layoutSubtreeIfNeeded()
            #expect(dialog.bounds.contains(dialog.card.frame))
            let rows: [NSView] = [dialog.title] + dialog.lines
            for (above, below) in zip(rows, rows.dropFirst()) { #expect(above.frame.maxY <= below.frame.minY + 1) }
            for button in dialog.buttons {
                #expect(dialog.card.bounds.contains(button.frame))
                #expect(rows.allSatisfy { $0.frame.maxY < button.frame.minY })
            }
            for line in dialog.lines {
                #expect(line.frame.height + 1 >= line.height(forWidth: line.frame.width))
                #expect(line.frame.maxX <= dialog.card.bounds.maxX)
            }
        }
    }

    // MARK: How it ends

    @Test func `what changed meanwhile is told, and may be confirmed again`() async throws {
        let second = preview([".env"])
        removals.change { $0.outcome = .changed(.clean(second)) }
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        #expect(scene.listed == nil)
        try scene.confirm()
        try #require(await waitUntil { scene.listed != nil })
        #expect(scene.canvas.notice == nil && scene.folders == ["/wt/exportar"] && scene.listed?.names.string == ".env")
        removals.change { $0.outcome = .changed(.blocked(.terminals(1), branch: "feat/exportar")) }
        try scene.confirm()
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "Área em uso" })
        #expect(removals.tickets.last == second.ticket && scene.folders == ["/wt/exportar"])
    }

    @Test func `an answer that came too late asks the service to look again, and no other removal starts meanwhile`() async throws {
        let first = preview(), second = preview()
        removals.change {
            $0.reports = [.clean(first), .clean(second)]
            $0.outcome = .expired
        }
        let scene = try await start()
        try await scene.ask()
        removals.change { $0.holdsLooking = true }
        try scene.confirm()
        try #require(await waitUntil { removals.looks.count == 2 })
        #expect(scene.canvas.notice == nil && scene.remover.state == .underway)
        let panel = try await scene.openPanel(on: "timeout")
        #expect(!panel.canRemoveSelected)
        panel.removeSelected()
        scene.esc()
        removals.change { $0.holdsLooking = false }
        try #require(await waitUntil { removals.answeredLooks == 2 && scene.question != nil })
        #expect(removals.looks.map(\.folder) == ["/wt/exportar", "/wt/exportar"])
        #expect(scene.question?.branch.text == "feat/exportar")
        removals.change { $0.outcome = .removed(branch: "feat/exportar") }
        try scene.confirm()
        #expect(await waitUntil { scene.canvas.notice?.notice == .areaRemoved(branch: "feat/exportar") })
        #expect(removals.tickets == [first.ticket, second.ticket])
    }

    @Test(arguments: [
        (.refused, "A pasta não foi removida", "O macOS recusou a alteração da pasta de destino."),
        (.trashed(branch: "feat/exportar"), "A remoção não terminou",
         "A pasta está na Lixeira, mas o Git não concluiu a remoção."),
    ] as [(RemovalOutcome, String, String)])
    func `a removal that does not end leaves the canvas as it was, and leads to the worktrees`(
        outcome: RemovalOutcome, title: String, text: String
    ) async throws {
        removals.change { $0.outcome = outcome }
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        let document = scene.controller.document, readings = removals.readings
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.canvas.dialog?.title.text == title })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.lines.first?.text == text && dialog.titles == ["Voltar", "Ver worktrees"])
        #expect(scene.controller.document == document && scene.canvas.notice == nil && scene.remover.state == .none)
        #expect(await waitUntil { removals.readings > readings })
        scene.click(dialog.confirmButton)
        #expect(scene.canvas.modal == nil && scene.panel != nil)
    }

    @Test func `an answer that says nothing of the folder is not told as a refusal`() async throws {
        removals.change { $0.failsToRemove = true }
        let scene = try await start(), readings = removals.readings
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "Remoção não confirmada" })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.lines.map(\.text) == [
            "Não foi possível saber se a pasta foi removida.", "Confira as worktrees antes de tentar novamente.",
        ])
        #expect(dialog.titles == ["Voltar", "Ver worktrees"] && scene.canvas.notice == nil && scene.remover.state == .none)
        #expect(await waitUntil { removals.readings > readings } && scene.folders == ["/wt/exportar"])
        scene.click(dialog.confirmButton)
        #expect(scene.canvas.modal == nil && scene.panel != nil)
    }

    @Test func `a question that could not be made at once is asked with what there is when it can`() async throws {
        let old = preview(), new = preview([".env"])
        removals.change {
            $0.reports = [.clean(preview()), .clean(new)]
            $0.outcome = .changed(.clean(old))
            $0.holdsRemoving = true
        }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), remover = scene.remover
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        await scene.controller.enter(other.id)
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { !remover.isRemoving })
        try await scene.settle()
        #expect(scene.canvas.modal == nil && removals.looks.count == 1)
        await scene.controller.enter(Scene.project)
        try #require(await waitUntil { scene.listed != nil })
        #expect(scene.listed?.names.string == ".env" && removals.looks.count == 2)
        removals.change { $0.outcome = .removed(branch: "feat/exportar") }
        try scene.confirm()
        #expect(await waitUntil { removals.tickets.last == new.ticket })
    }

    @Test func `a failure waits for its project to be on the screen`() async throws {
        removals.change {
            $0.outcome = .refused
            $0.holdsRemoving = true
        }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), remover = scene.remover
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        await scene.controller.enter(other.id)
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { !remover.isRemoving })
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "A pasta não foi removida" })
    }

    @Test func `one that ends in another project has no notice there, and its area is gone on the way back`() async throws {
        removals.change { $0.holdsRemoving = true }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), remover = scene.remover
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        await scene.controller.enter(other.id)
        removals.change { $0.holdsRemoving = false }
        try #require(await waitUntil { !remover.isRemoving })
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil && scene.canvas.areaViews.count <= 1)
        await scene.controller.enter(Scene.project)
        try await scene.settle()
        #expect(scene.folders.isEmpty && scene.canvas.modal == nil)
    }

    @Test func `a failure on the way out waits until the person stays`() async throws {
        removals.change {
            $0.outcome = .refused
            $0.holdsRemoving = true
        }
        let scene = try await start(), remover = scene.remover
        scene.drawArea()
        try #require(await waitUntil { scene.service.shells.count == 1 && scene.canvas.frameViews.count == 1 })
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        // The second time, the question about the failure is already there.
        for _ in 0..<2 {
            let quitting = Task { await scene.controller.quit() }
            try #require(await waitUntil { scene.canvas.dialog?.title.text == "Encerrar o Nexo?" })
            removals.change { $0.holdsRemoving = false }
            try #require(await waitUntil { !remover.isRemoving })
            try await scene.settle()
            #expect(scene.canvas.dialog?.title.text == "Encerrar o Nexo?")
            scene.esc()
            #expect(await quitting.value == false)
            #expect(await waitUntil { scene.canvas.dialog?.title.text == "A pasta não foi removida" })
        }
    }

    // MARK: Without the service

    @Test func `without the service only its notice shows, and the panel leaves`() async throws {
        removals.change { $0.holdsLooking = true }
        let scene = try await start(), panel = try await scene.openPanel()
        panel.removeSelected()
        try #require(await waitUntil { removals.looks.count == 1 })
        try await scene.loseService(removals)
        try #require(await waitUntil { scene.remover.checked == nil })
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.modal == nil && scene.remover.state == .none)
        #expect(!scene.project.canRemove(worktree("exportar")))
    }

    /// The service ends after the person said yes, and nobody gets to know how the removal ended.
    private func endHalfway(_ scene: Scene, whileAway: () async throws -> Void = {}) async throws {
        removals.change {
            $0.outcome = nil
            $0.holdsRemoving = true
        }
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { removals.tickets.count == 1 })
        try await whileAway()
        removals.change { $0.holdsRemoving = false }
    }

    private var stopped: StrandedFolder { StrandedFolder(id: UUID(), folder: "/wt/exportar", place: "/wt/.nexo-worktree/exportar") }

    @Test(arguments: [true, false])
    func `a service that ends halfway leaves it to the next one to tell what there is of the removal`(isHalfway: Bool) async throws {
        let scene = try await start(), stopped = stopped
        // Another one of before says nothing of this one, even in the same folder.
        let before = StrandedFolder(id: UUID(), folder: "/wt/exportar", place: "/wt/exportar")
        removals.change { $0.stranded = [before] }
        await scene.controller.connection.refreshTerminals { true }
        scene.project.choose(worktree("exportar"))
        let client = scene.controller.connection.client
        try await endHalfway(scene) { if isHalfway { removals.change { $0.stranded.append(stopped) } } }
        #expect(await waitUntil {
            scene.remover.state == .none && scene.controller.connection.client.map { $0 !== client } == true
        })
        if !isHalfway {
            #expect(await waitUntil { scene.canvas.dialog?.title.text == "Remoção não confirmada" })
            scene.esc()
        }
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.folders == ["/wt/exportar"])
        #expect(scene.canvas.notice?.notice != .removing("feat/exportar"))
        #expect(scene.controller.notices.has(.removalStopped(stopped)) == isHalfway)
        // Only once.
        scene.service.crash()
        try #require(await waitUntil { scene.controller.connection.client == nil })
        await scene.controller.connection.retry()
        #expect(scene.controller.connection.client != nil)
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
    }

    @Test func `a removal that got its answer has nothing else to tell when the service comes back`() async throws {
        removals.change { $0.outcome = .refused }
        let scene = try await start(), client = scene.controller.connection.client
        try await scene.ask()
        try scene.confirm()
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "A pasta não foi removida" })
        scene.esc()
        scene.service.crash()
        try #require(await waitUntil { scene.controller.connection.client.map { $0 !== client } == true })
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
    }

    /// It gave up, and the person asks again.
    @Test func `a removal that nobody answered for waits as long as the service takes to come back`() async throws {
        let scene = try await start()
        try await endHalfway(scene) { removals.change { $0.isOffline = true } }
        try #require(await waitUntil { scene.controller.connection.client == nil && scene.canvas.notice?.button != nil })
        try #require(await waitUntil { scene.remover.state == .none })
        await scene.controller.connection.retry()
        await scene.project.finishTelling()
        #expect(scene.canvas.modal == nil && scene.controller.connection.client == nil)
        removals.change { $0.isOffline = false }
        await scene.controller.connection.retry()
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "Remoção não confirmada" })
    }

    @Test func `a removal that nobody answered for is told in its own project`() async throws {
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), remover = scene.remover
        let client = scene.controller.connection.client
        try await endHalfway(scene) { await scene.controller.enter(other.id) }
        try #require(await waitUntil {
            !remover.isRemoving && scene.controller.connection.client.map { $0 !== client } == true
        })
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
        await scene.controller.enter(Scene.project)
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "Remoção não confirmada" })
    }

    @Test func `leaving while nobody answers for a removal asks nothing about it`() async throws {
        let scene = try await start(), remover = scene.remover
        try await endHalfway(scene) { removals.change { $0.isOffline = true } }
        // Halfway through coming back, what it asks is about the service that does not answer.
        try #require(await waitUntil {
            scene.controller.connection.client == nil && !remover.isRemoving && scene.canvas.notice?.notice == .noService
        })
        #expect(scene.canvas.modal == nil)
        let quitting = Task { await scene.controller.quit() }
        #expect(await quitting.value)
        await scene.project.finishTelling()
        #expect(scene.canvas.modal == nil)
    }

    // MARK: What stopped halfway

    @Test func `a folder that waits is shown, and one that nobody can put back is dismissed`() async throws {
        let waiting = StrandedFolder(id: UUID(), folder: "/wt/exportar", place: "/wt/.nexo-worktree/exportar")
        let lost = StrandedFolder(id: UUID(), folder: "/wt/busca", place: nil)
        let foreign = StrandedFolder(id: UUID(), folder: "/wt/timeout", place: "/wt/timeout")
        let trashed = StrandedFolder(id: UUID(), folder: "/wt/filtros", place: nil, mayBeInTrash: true)
        removals.change { $0.stranded = [waiting, foreign, trashed, lost] }
        let scene = try await start()
        var told: [String] = []
        for (folder, text, button) in [
            (lost, "A remoção de busca parou no meio, e a pasta não foi localizada.", "Dispensar"),
            (trashed, "A remoção de filtros parou no meio. A pasta pode estar na Lixeira.", "Dispensar"),
            (foreign, "A remoção de timeout parou no meio. O Git não reconhece a pasta.", "Dispensar"),
            (waiting, "A remoção de exportar parou no meio. A pasta está inteira.", "Ver pasta"),
        ] {
            try #require(await waitUntil { scene.canvas.notice?.notice == .removalStopped(folder) })
            let notice = try #require(scene.canvas.notice)
            #expect(notice.notice.text == text && notice.button?.label.text == button && notice.notice.tone == .warning)
            told.append(folder.folder)
            scene.click(try #require(notice.button))
        }
        #expect(told.count == 4 && scene.canvas.notice == nil)
        #expect(scene.revealedFolders == ["/wt/.nexo-worktree/exportar"])
        // The one that waits is not over, and only this window does not hear of it again.
        #expect(await waitUntil { Set(removals.dismissed) == [lost.id, trashed.id, foreign.id] })
        await scene.controller.connection.refreshTerminals { true }
        #expect(scene.canvas.notice == nil)
        let next = await scene.reopen { [removals, service = scene.service] in try removals.connect(to: service) }
        #expect(await waitUntil { next.canvas.notice?.notice == .removalStopped(waiting) })
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `a long name gives way to what a notice of a removal says`(size: CGSize) async throws {
        let scene = try await start(), name = String(repeating: "comprido-", count: 20)
        scene.window.setContentSize(size)
        let folder = "/wt/" + name
        for notice in [
            .removing(name), .areaRemoved(branch: name),
            .removalStopped(StrandedFolder(id: UUID(), folder: folder, place: "/wt/.nexo-worktree/a")),
            .removalStopped(StrandedFolder(id: UUID(), folder: folder, place: folder)),
            .removalStopped(StrandedFolder(id: UUID(), folder: folder, place: nil)),
            .removalStopped(StrandedFolder(id: UUID(), folder: folder, place: nil, mayBeInTrash: true)),
        ] as [CanvasNotice] {
            scene.canvas.show(notice: notice)
            scene.window.layoutIfNeeded()
            let view = try #require(scene.canvas.notice)
            #expect(view.notice == notice && scene.canvas.bounds.contains(view.frame))
            #expect(view.text.naturalWidth <= view.text.frame.width && view.text.text.contains("…"))
            #expect(view.text.accessibleText == notice.text)
        }
    }

    @Test func `the notice stays until the service hears of it, or until the folder is back`() async throws {
        let lost = StrandedFolder(id: UUID(), folder: "/wt/busca", place: nil)
        removals.change {
            $0.stranded = [lost]
            $0.refusesToDismiss = true
        }
        let scene = try await start()
        try #require(await waitUntil { scene.canvas.notice != nil })
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.canvas.notice == nil)
        try #require(await waitUntil { removals.dismissed == [lost.id] })
        // Without waiting for the next list, and as many times as the service does not do it.
        #expect(await waitUntil { scene.canvas.notice?.notice == .removalStopped(lost) })
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { removals.dismissed.count == 2 && scene.canvas.notice?.notice == .removalStopped(lost) })
        removals.change { $0.stranded = [] }
        await scene.controller.connection.refreshTerminals { true }
        #expect(scene.canvas.notice == nil)
    }

    @Test func `one dismissed without the service is told by the next, and one dismissed there is not told again`() async throws {
        let lost = StrandedFolder(id: UUID(), folder: "/wt/busca", place: nil), notice = CanvasNotice.removalStopped(lost)
        removals.change { $0.stranded = [lost] }
        let scene = try await start(), connection = scene.controller.connection
        try #require(await waitUntil { scene.canvas.notice?.notice == notice })
        try await scene.loseService(removals)
        connection.dismiss(lost)
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.canvas.notice?.notice != notice && removals.dismissed.isEmpty)
        removals.change { $0.isOffline = false }
        await connection.retry()
        try #require(await waitUntil { scene.canvas.notice?.notice == notice })
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { removals.state.withLock { $0.stranded.isEmpty } })
        try await scene.settle()
        await connection.refreshTerminals { true }
        #expect(scene.canvas.notice?.notice != notice && removals.dismissed == [lost.id])
    }

    @Test func `one dismissed is not told again because its place is another now, unless it waits there`() async throws {
        let id = UUID(), foreign = StrandedFolder(id: id, folder: "/wt/busca", place: "/wt/busca")
        let lost = StrandedFolder(id: id, folder: "/wt/busca", place: nil)
        removals.change {
            $0.stranded = [foreign]
            $0.holdsDismissing = true
        }
        let scene = try await start(), connection = scene.controller.connection
        try #require(await waitUntil { scene.canvas.notice?.notice == .removalStopped(foreign) })
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { removals.dismissed == [id] })
        removals.change { $0.stranded = [lost] }
        await connection.refreshTerminals { true }
        #expect(scene.canvas.notice == nil)
        // The service does not do it, and what it told last is what comes back.
        removals.change {
            $0.refusesToDismiss = true
            $0.holdsDismissing = false
        }
        #expect(await waitUntil { scene.canvas.notice?.notice == .removalStopped(lost) })

        let waiting = StrandedFolder(id: UUID(), folder: "/wt/exportar", place: "/wt/.nexo-worktree/exportar")
        removals.change { $0.stranded = [waiting] }
        await connection.refreshTerminals { true }
        try #require(scene.canvas.notice?.notice == .removalStopped(waiting))
        scene.click(try #require(scene.canvas.notice?.button))
        await connection.refreshTerminals { true }
        #expect(scene.canvas.notice == nil && removals.dismissed == [id])
        // Nobody dismissed this one: the person only saw where it was.
        let gone = StrandedFolder(id: waiting.id, folder: waiting.folder, place: nil)
        removals.change { $0.stranded = [gone] }
        await connection.refreshTerminals { true }
        #expect(scene.canvas.notice?.notice == .removalStopped(gone))
    }

    @Test func `a removal that stops now says where the folder is, and the area stays`() async throws {
        let waiting = StrandedFolder(id: UUID(), folder: "/wt/exportar", place: "/wt/.nexo-worktree/exportar")
        removals.change { $0.outcome = .stranded(waiting) }
        let scene = try await start()
        scene.project.choose(worktree("exportar"))
        try await scene.ask()
        try scene.confirm()
        #expect(await waitUntil { scene.canvas.notice?.notice == .removalStopped(waiting) })
        #expect(scene.canvas.modal == nil && scene.folders == ["/wt/exportar"] && scene.remover.state == .none)
    }
}
