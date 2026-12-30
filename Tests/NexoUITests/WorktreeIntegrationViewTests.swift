import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let sourceCommit = String(repeating: "a1", count: 20)
private let targetCommit = String(repeating: "b2", count: 20)
/// Of the second comparison of the same branches.
private let newerSourceCommit = String(repeating: "c3", count: 20)
private let newerTargetCommit = String(repeating: "d4", count: 20)
/// What the list says may be older than the comparison, and nothing is integrated by it.
private let listedCommit = String(repeating: "e5", count: 20)
private let home = "/private/tmp"
private let mainTree = Worktree(path: home, branch: "main", commit: listedCommit, isMain: true, isCurrent: true)
private let filters = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: listedCommit)
private let timeout = Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: listedCommit)
private let otherHome = "/private/tmp/other"
private let billing = Worktree(path: "/wt/cobranca", branch: "feat/cobranca", commit: listedCommit)
private let header = WorktreeDiffHeader(
    sourceBranch: "feat/filtros", targetBranch: "main", sourceCommit: sourceCommit, targetCommit: targetCommit,
    mergeBase: targetCommit, sourceStatus: .clean
)
private let binary = DiffFile(path: "logo.png", change: .modified, kind: .binary, oldBytes: 32_768, newBytes: 41_984)
private let diff = WorktreeDiff(
    header: header, addedLines: 24, removedLines: 8, totalFiles: 2,
    files: [DiffFile(path: "src/pedidos/Lista.tsx", change: .modified, kind: .text, addedLines: 24, removedLines: 8), binary]
)
private let request = WorktreeCompareRequest(
    project: home, sourcePath: filters.path, sourceBranch: "feat/filtros", targetBranch: "main"
)
private let timeoutRequest = WorktreeCompareRequest(
    project: home, sourcePath: timeout.path, sourceBranch: "fix/timeout", targetBranch: "main"
)
private let plan = makePlan(source: sourceCommit, target: targetCommit)

private func makePlan(source: String, target: String) -> WorktreeIntegrationPlan {
    WorktreeIntegrationPlan(
        project: home, sourcePath: filters.path, sourceBranch: "feat/filtros", targetBranch: "main",
        expectedSourceCommit: source, expectedTargetCommit: target
    )
}

private func changes(_ status: WorktreeDiffHeader.SourceStatus) -> WorktreeDiff {
    var changed = diff
    changed.header.sourceStatus = status
    return changed
}
private let merged = IntegrationOutcome.merged(MergeResult(
    sourceBranch: "feat/filtros", targetBranch: "main", commit: sourceCommit, wasFastForward: true
))

/// Stands between a window and the service, and answers the integrations only when the test says so. To whoever asks to
/// quit, it says that a program is running.
actor IntegrationRelay {
    private(set) var plans: [WorktreeIntegrationPlan] = []
    /// The files in conflict that were read, and the integrations that ended with a choice for each.
    private(set) var queries: [ConflictQuery] = []
    private(set) var resolved: [ResolvedIntegration] = []
    private var waiting: [(n: Int, channel: Channel)] = []
    private var reports: [Data: ConflictReport] = [:]
    /// `nil` while the files are answered at once.
    private var unread: [(n: Int, channel: Channel, path: Data)]?

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                guard frame.kind == .control, let call = try? Message.readCall(frame.body) else {
                    far.send(frame)
                    continue
                }
                switch call.request {
                case .startIntegration(let plan)?:
                    plans.append(plan)
                    waiting.append((n: call.n, channel: near))
                case .finishIntegration(let integration)?:
                    resolved.append(integration)
                    waiting.append((n: call.n, channel: near))
                case .readConflict(let query)?:
                    queries.append(query)
                    if unread == nil {
                        send(query.path, n: call.n, to: near)
                    } else {
                        unread?.append((n: call.n, channel: near, path: query.path))
                    }
                case .quit?:
                    let busy = QuitResult.busy([RunningProgram(id: TerminalID(), program: "npm", folder: home)])
                    if let answer = try? Message.encode(Result<QuitResult, NexoError>.success(busy), n: call.n) { near.send(answer) }
                default: far.send(frame)
                }
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    func answer(_ outcome: IntegrationOutcome) throws {
        let (n, channel) = waiting.removeFirst()
        channel.send(try Message.encode(Result<IntegrationOutcome, NexoError>.success(outcome), n: n))
    }

    private func send(_ path: Data, n: Int, to channel: Channel) {
        let report = reports[path] ?? .problem(.failed)
        if let answer = try? Message.encode(Result<ConflictReport, NexoError>.success(report), n: n) { channel.send(answer) }
    }

    /// What each file in conflict answers from now on.
    func set(_ reports: [Data: ConflictReport]) { self.reports = reports }

    /// The files wait for `answerFiles`.
    func holdFiles() { unread = [] }

    /// Every one that waits, with what it has now. The next ones wait too, unless `isLast`.
    func answerFiles(isLast: Bool = false) {
        let ready = unread ?? []
        unread = isLast ? nil : []
        for file in ready { send(file.path, n: file.n, to: file.channel) }
    }

    /// The service dies with the integration halfway.
    func lose() {
        waiting.forEach { $0.channel.close() }
        waiting = []
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var compareModal: WorktreeCompareView? { canvas.modal as? WorktreeCompareView }
}

/// A window with the comparison of `feat/filtros` open.
@MainActor
final class IntegrationStage {
    let relay = IntegrationRelay()
    /// The folders whose worktrees were read, and the comparisons that were made.
    let readings = Record<String>(), comparisons = Record<WorktreeCompareRequest>()
    let other = Workspace(id: UUID(), folder: otherHome)
    let scene: Scene
    private(set) var modal: WorktreeCompareView!

    init(updates: UpdateFlow? = nil) async throws {
        let service = TestService(
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [readings] folder in
                readings.add(folder)
                if folder == home { return .repository([mainTree, filters, timeout], .complete) }
                let main = Worktree(path: otherHome, branch: "main", commit: listedCommit, isMain: true, isCurrent: true)
                return folder == otherHome ? .repository([main, billing], .complete) : .noRepository
            },
            comparer: WorktreeComparer(
                compare: { [comparisons] request in
                    comparisons.add(request)
                    guard comparisons.all.count(where: { $0 == request }) > 1 else { return .diff(diff) }
                    var newer = diff
                    newer.header.sourceCommit = newerSourceCommit
                    newer.header.targetCommit = newerTargetCommit
                    return .diff(newer)
                },
                summary: { _ in .unavailable }
            )
        )
        scene = Scene(
            service: service, noticeDuration: .seconds(60),
            projects: [Workspace(id: Scene.project, folder: home), other],
            updates: updates, connect: { [relay] in try await relay.connect(to: service) }
        )
        await scene.controller.start()
        try #require(await waitUntil { !self.scene.project.worktrees.isReading })
        modal = try await compare(filters)
    }

    func compare(_ worktree: Worktree) async throws -> WorktreeCompareView {
        scene.project.comparer.open(for: worktree, targetBranch: "main")
        let modal = try #require(scene.compareModal)
        try #require(await waitUntil { modal.state.diff != nil })
        return modal
    }

    /// Clicks the button, and comes back when the service has the request.
    func integrate(in other: WorktreeCompareView? = nil) async throws {
        let before = await relay.plans.count
        scene.click((other ?? modal).integrateButton)
        try #require(await waitUntil { await self.relay.plans.count == before + 1 })
    }

    /// The comparison leaves before the answer, with nothing in its place.
    func integrateAndLeave() async throws {
        try await integrate(in: try await compare(filters))
        _ = try await compare(timeout)
        scene.esc()
        try #require(scene.canvas.modal == nil)
    }

    /// Comes back when the window knows of it, and had the time to say it.
    func answer(_ outcome: IntegrationOutcome) async throws {
        try await relay.answer(outcome)
        try #require(await waitUntil { !self.scene.project.comparer.isUnanswered })
        try await settle()
    }

    /// Comes back when the window has dealt with everything the service said until now.
    func settle() async throws {
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        await scene.project.finishTelling()
    }

    /// The question that takes the place of the comparison.
    func question(after outcome: IntegrationOutcome) async throws -> DialogView {
        try await relay.answer(outcome)
        try #require(await waitUntil { self.scene.canvas.dialog != nil })
        return try #require(scene.canvas.dialog)
    }
}

private typealias Stage = IntegrationStage

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeIntegrationViewTests {
    init() { Fonts.register() }

    // MARK: The button

    @Test func `only a comparison with changes can be integrated, and the button is where the design has it`() {
        let single = WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 1, files: [binary])
        for (content, isShown, isEnabled) in [
            (.loading, true, false), (.identical(header), true, false), (.problem(.noAccess), true, false),
            // Its place is of another button.
            (.problem(.timedOut), false, false), (.diff(single, selectedIndex: 0), false, false),
            (.diff(diff, selectedIndex: 0), true, true),
            // The comparison does not have those changes. When it could not tell, the service looks again.
            (.diff(changes(.dirty), selectedIndex: 0), true, false), (.diff(changes(.unknown), selectedIndex: 0), true, true),
        ] as [(WorktreeCompareState.Content, Bool, Bool)] {
            let modal = WorktreeCompareView(
                state: WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: "main", content: content), theme: .light
            ) { _ in }
            #expect(modal.integrateButton.isHidden == !isShown && modal.integrateButton.isEnabled == isEnabled, "\(content)")
            let shown = [modal.integrateButton, modal.revealButton, modal.confirmButton].filter { !$0.isHidden }
            #expect(shown.count == 1, "\(content)")
            for theme in Theme.allCases {
                modal.apply(theme)
                let tokens = Tokens.of(theme)
                #expect(modal.integrateButton.label.color == tokens.primaryButtonText.ns)
                #expect(modal.integrateButton.label.alphaValue == (isEnabled ? 1 : Surface.disabledOpacity))
            }
            for size in [Metrics.window, Metrics.minWindow] {
                modal.frame = CGRect(origin: .zero, size: size)
                modal.layout()
                let button = modal.integrateButton.frame, back = modal.backButton.frame
                #expect(modal.card.bounds.contains(button) && modal.card.bounds.contains(back))
                let measures = modal.measures, label = modal.integrateButton.label
                #expect(label.font == measures.buttonFont(.primary) && button.height == (size == Metrics.window ? 42 : 34))
                #expect(button.maxX == modal.card.bounds.width - measures.margin && button.maxY == modal.card.bounds.height - measures.margin)
                // Of the button that is in its place when it is not there.
                guard isShown else { continue }
                #expect(back.maxX + 10 == button.minX && button.width == label.naturalWidth + measures.buttonPadding * 2)
            }
        }
    }

    @Test func `a long target keeps the words of the button, and VoiceOver says all of it`() {
        let target = "release/" + String(repeating: "pedidos-", count: 12) + "fim"
        let modal = WorktreeCompareView(
            state: WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: target, content: .diff(diff, selectedIndex: 0)),
            theme: .light
        ) { _ in }
        modal.frame = CGRect(origin: .zero, size: Metrics.window)
        modal.layout()
        let label = modal.integrateButton.label
        expectShortened(target, in: label.text, after: "Integrar em ", before: "")
        #expect(label.naturalWidth <= Metrics.Diff.actionWidth - modal.measures.buttonPadding * 2)
        #expect(modal.integrateButton.accessibilityLabel() == "Integrar em " + target)
    }

    // MARK: Integrating

    @Test func `it asks once for the commits on the screen, and only the answer closes the comparison`() async throws {
        let stage = try await Stage(), scene = stage.scene, modal = stage.modal!
        let documentBefore = scene.controller.document, readingsBefore = stage.readings.all.count
        try await stage.integrate()
        #expect(scene.announcements.last == "Integrando em main…")
        #expect(!modal.integrateButton.isEnabled && !modal.backButton.isEnabled && !modal.integrateButton.isHidden)

        // Neither another click nor any way to close it does anything until the service answers.
        for button in [modal.integrateButton, modal.backButton, modal.closeButton] as [Clickable] {
            scene.click(button)
            #expect(!button.accessibilityPerformPress())
        }
        modal.integrateButton.onClick?()
        modal.backButton.onClick?()
        scene.esc()
        #expect(scene.compareModal === modal && modal.state.isIntegrating)
        #expect(modal.focusOrder == [.files])

        try await stage.relay.answer(merged)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .merged(request))
        #expect(scene.canvas.notice?.text.text == "feat/filtros integrada em main.")
        #expect(scene.announcements.last == "feat/filtros integrada em main.")
        #expect(await stage.relay.plans == [plan])
        try #require(await waitUntil { stage.readings.all.count > readingsBefore })
        #expect(scene.controller.document == documentBefore)

        // The notice compares the same two branches again.
        scene.click(try #require(scene.canvas.notice?.button))
        let again = try #require(scene.compareModal)
        #expect(scene.canvas.notice == nil && again !== modal)
        try #require(await waitUntil { again.state.diff != nil })
        #expect(stage.comparisons.all == [request, request])
    }

    @Test func `the button is in the order of the Tab key, and Space presses it`() async throws {
        let stage = try await Stage(), scene = stage.scene, modal = stage.modal!
        #expect(modal.focusOrder == [.files, .back, .integrate])
        for _ in 1...2 { scene.key("\t", code: 48) }
        #expect(modal.hasKeyboard(modal.integrateButton))
        scene.key(" ", code: 49, isRepeat: true)
        #expect(!modal.state.isIntegrating)
        scene.key(" ", code: 49)
        #expect(modal.state.isIntegrating)
        // The button that had the keyboard does nothing now, and the terminal behind must not get it.
        #expect(modal.hasKeyboard(modal))
        try #require(await waitUntil { await stage.relay.plans.count == 1 })
        _ = try await stage.question(after: .problem(.sourceDirty))
    }

    @Test func `an arrow takes the keyboard from the button to the list, with the only outline there is`() async throws {
        let stage = try await Stage(), scene = stage.scene, modal = stage.modal!
        func outlines() -> Int {
            let buttons = [modal.backButton, modal.integrateButton].count(where: modal.hasKeyboard)
            return buttons + [modal.model.isFilesFocused, modal.model.isInlineRevealFocused].count {
                $0 && modal.model.showsFocusRing
            }
        }
        // Up from the first file goes nowhere, and still is about the list.
        for (key, code) in [(NSUpArrowFunctionKey, 126), (NSDownArrowFunctionKey, 125)] as [(Int, UInt16)] {
            while !modal.hasKeyboard(modal.integrateButton) { scene.key("\t", code: 48) }
            #expect(outlines() == 1)
            scene.key(String(UnicodeScalar(key)!), [.function, .numericPad], code: code)
            #expect(modal.hasKeyboard(modal) && modal.model.isFilesFocused && outlines() == 1)
            scene.key(" ", code: 49)
            scene.key("\r", code: 36)
            #expect(!modal.state.isIntegrating)
        }
        #expect(modal.state.selectedIndex == 1)

        // The same after a refusal, which leaves the keyboard on the button.
        try await stage.integrate()
        scene.click(try await stage.question(after: .problem(.targetDirty)).cancelButton)
        #expect(modal.hasKeyboard(modal.integrateButton) && outlines() == 1)
        scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
        scene.key(" ", code: 49)
        scene.key("\r", code: 36)
        #expect(modal.state.selectedIndex == 0 && !modal.state.isIntegrating && outlines() == 1)
        try await stage.settle()
        #expect(await stage.relay.plans.count == 1)
    }

    @Test func `the terminals and the areas stay where they are`() async throws {
        let stage = try await Stage(), scene = stage.scene
        scene.esc()
        try await scene.open()
        scene.project.choose(filters)
        // Beside the terminal of the project, in the area of the worktree.
        try await scene.open(at: 545, 120)
        func places() -> [TerminalID: CGRect] {
            Dictionary(uniqueKeysWithValues: scene.canvas.frameViews.map { ($0.id, $0.frame) })
        }
        let document = scene.controller.document, frames = places(), views = scene.canvas.areaViews.map(\.areaID)
        let area = try #require(document.areas.first)
        try #require(area.folder == filters.path && Set(document.nodes.map(\.area)) == [nil, area.id] && frames.count == 2)

        try await stage.integrate(in: try await stage.compare(filters))
        try await stage.relay.answer(merged)
        try #require(await waitUntil { scene.canvas.notice != nil && !scene.project.worktrees.isReading })
        try await stage.settle()
        #expect(scene.controller.document.areas == document.areas && scene.controller.document.nodes == document.nodes)
        #expect(places() == frames && scene.canvas.areaViews.map(\.areaID) == views)
        #expect(scene.service.shells.count == 2 && scene.service.shells.allSatisfy { !$0.terminated })
    }

    // MARK: Refusals

    @Test(arguments: [
        (IntegrationOutcome.headChanged(branch: "main", currentCommit: sourceCommit), "A branch main mudou"),
        (.sourceChanged(branch: "feat/filtros", currentCommit: targetCommit), "A branch feat/filtros mudou"),
    ])
    func `a branch that moved goes back to the comparison, or compares again`(outcome: IntegrationOutcome, title: String) async throws {
        let stage = try await Stage(), scene = stage.scene, modal = stage.modal!
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        try await stage.integrate()
        var dialog = try await stage.question(after: outcome)
        #expect(dialog.title.text == title && dialog.accessibilityLabel() == title)
        #expect(dialog.lines.map(\.text) == ["Outro commit entrou após a última comparação.", "Revise o novo diff antes de integrar."])
        #expect(dialog.titles == ["Voltar", "Comparar de novo"])
        #expect(scene.window.firstResponder === dialog.cancelButton)

        // The theme changed while the comparison was away.
        scene.window.appearance = NSAppearance(named: .darkAqua)
        try #require(await waitUntil { scene.canvas.theme == .dark })
        scene.esc()
        #expect(scene.compareModal === modal && modal.state.selectedIndex == 1 && modal.state.canIntegrate)
        #expect(modal.hasKeyboard(modal.integrateButton) && modal.backButton.isEnabled)
        #expect(modal.title.color == Tokens.of(.dark).text.ns)
        #expect(stage.comparisons.all.count == 1)

        try await stage.integrate()
        dialog = try await stage.question(after: outcome)
        scene.click(dialog.confirmButton)
        #expect(scene.compareModal === modal && !modal.integrateButton.isEnabled)
        #expect(scene.announcements.last == "Comparando com main…")
        try #require(await waitUntil { modal.state.diff != nil })
        #expect(modal.integrateButton.isEnabled && stage.comparisons.all == [request, request])

        // The commits are the ones on the screen now.
        try await stage.integrate()
        #expect(await stage.relay.plans == [plan, plan, makePlan(source: newerSourceCommit, target: newerTargetCommit)])
    }

    @Test func `another refusal only goes back to the comparison`() async throws {
        let stage = try await Stage(), scene = stage.scene, modal = stage.modal!
        try await stage.integrate()
        let dialog = try await stage.question(after: .problem(.targetDirty))
        #expect(dialog.titles == ["Voltar"] && dialog.lines.map(\.text) == [
            "O destino tem alterações sem commit.", "Faça o commit antes de integrar.",
        ])
        scene.click(dialog.cancelButton)
        #expect(scene.compareModal === modal && modal.integrateButton.isEnabled && modal.hasKeyboard(modal.integrateButton))
        // From here on Esc closes it, as before.
        scene.esc()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
        #expect(await stage.relay.plans.count == 1)
    }

    @Test func `without an answer it says neither that it worked nor that it failed`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        await stage.relay.lose()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == "Confira a integração" && dialog.lines.map(\.text) == [
            "Não foi possível confirmar o resultado.", "Confira a branch main antes de tentar de novo.",
        ])
        scene.click(dialog.cancelButton)
        #expect(scene.compareModal === stage.modal)
    }

    @Test(arguments: [true, false])
    func `a silent service holds neither the window nor its own work`(answers: Bool) async throws {
        let stage = try await Stage(), scene = stage.scene
        #expect(scene.controller.environment.integrationLimit == .seconds(660))
        scene.controller.environment.integrationLimit = .milliseconds(200)
        try await stage.integrate()
        let dialog = try await scene.dialog("Confira a integração")
        scene.click(dialog.cancelButton)
        #expect(scene.compareModal === stage.modal && stage.modal.backButton.isEnabled)
        #expect(!stage.modal.integrateButton.isEnabled)
        // The service still has it, and would refuse another one of the same project.
        let again = try await stage.compare(timeout)
        #expect(!again.integrateButton.isEnabled)

        let readingsBefore = stage.readings.all.count
        if answers { try await stage.relay.answer(merged) } else { await stage.relay.lose() }
        try #require(await waitUntil { again.integrateButton.isEnabled })
        #expect(scene.compareModal === again)
        guard answers else { return }
        // Only the list changes: the person was already told to look.
        try #require(await waitUntil { stage.readings.all.count > readingsBefore })
        scene.esc()
        try await stage.settle()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
        #expect(await stage.relay.plans.count == 1)
    }

    // MARK: Late answers

    @Test(arguments: [merged, .problem(.targetDirty), .headChanged(branch: "main", currentCommit: sourceCommit)])
    func `an answer that finds another comparison waits for the canvas`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        try await stage.relay.answer(outcome)
        // In the same turn as the answer.
        try #require(await waitUntil { second.integrateButton.isEnabled })
        #expect(scene.compareModal === second && scene.canvas.notice == nil)
        scene.esc()
        guard outcome != merged else {
            try #require(await waitUntil { scene.canvas.notice != nil })
            return #expect(scene.canvas.notice?.notice == .merged(request) && scene.canvas.modal == nil)
        }
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        scene.click(dialog.confirmButton)
        if case .headChanged = outcome {
            // The comparison it was about is gone, and another one takes its place.
            #expect(scene.compareModal != nil && scene.compareModal !== second)
            #expect(await waitUntil { stage.comparisons.all == [request, timeoutRequest, request] })
        } else {
            #expect(scene.canvas.modal == nil)
        }
        try await stage.settle()
        #expect(scene.canvas.dialog == nil)
    }

    @Test(arguments: [merged, .problem(.targetUnfinished), .problem(.targetDirty)])
    func `an answer that finds another project waits for its own`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        await scene.controller.enter(stage.other.id)
        try #require(scene.project.workspace.id == stage.other.id && scene.canvas.modal == nil)
        try await stage.relay.answer(outcome)
        try await stage.settle()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)

        await scene.controller.enter(Scene.project)
        try #require(scene.project.workspace.id == Scene.project)
        guard outcome == merged else {
            try #require(await waitUntil { scene.canvas.dialog != nil })
            // It is still to be answered when the person leaves again.
            await scene.controller.enter(stage.other.id)
            #expect(scene.canvas.modal == nil)
            await scene.controller.enter(Scene.project)
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.esc()
            // There is no comparison to go back to, and it was told.
            try await stage.settle()
            return #expect(scene.canvas.modal == nil)
        }
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(request))
        // It does not follow the person to the other project.
        await scene.controller.enter(stage.other.id)
        #expect(scene.canvas.notice == nil)
    }

    @Test func `what waits for a project nobody goes back to does not hold the others`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        await scene.controller.enter(stage.other.id)
        // Each project has one of its own.
        let modal = try await stage.compare(billing)
        try await stage.integrate(in: modal)
        try await stage.relay.answer(merged)
        try await stage.settle()
        #expect(scene.compareModal === modal && modal.state.isIntegrating && scene.canvas.notice == nil)
        scene.click(try await stage.question(after: .problem(.targetDirty)).cancelButton)
        #expect(scene.compareModal === modal)
        try await stage.integrate(in: modal)
        try await stage.relay.answer(merged)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(WorktreeCompareRequest(
            project: otherHome, sourcePath: billing.path, sourceBranch: "feat/cobranca", targetBranch: "main"
        )))
    }

    @Test func `a refusal and a success that wait are told in the order they came`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        try await stage.relay.answer(.problem(.targetDirty))
        try #require(await waitUntil { second.integrateButton.isEnabled })
        try await stage.integrate(in: second)
        try await stage.relay.answer(merged)
        let dialog = try await scene.dialog("A integração não foi feita")
        #expect(scene.canvas.notice == nil)
        scene.click(dialog.cancelButton)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(timeoutRequest) && scene.canvas.modal == nil)
    }

    @Test(arguments: [merged, .problem(.targetDirty)])
    func `what comes after a success waits for its notice to leave`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        try await stage.answer(merged)
        try await stage.integrate(in: second)
        try await stage.answer(outcome)
        let texts = [request, timeoutRequest].map { CanvasNotice.merged($0).text }
        // Each one is announced when it comes to the canvas, and only the first did.
        #expect(scene.canvas.notice?.notice == .merged(request) && scene.canvas.modal == nil)
        #expect(scene.announcements.filter(texts.contains) == [texts[0]])

        // As it does by itself after a while.
        scene.controller.notices.dismissTemporary()
        if outcome == merged {
            try #require(await waitUntil { scene.canvas.notice != nil })
            #expect(scene.canvas.notice?.notice == .merged(timeoutRequest))
            #expect(scene.announcements.filter(texts.contains) == texts)
        } else {
            scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
            #expect(scene.compareModal === second && scene.canvas.notice == nil)
        }
    }

    @Test func `a refusal with nothing before it does not wait for the notice of an older success`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        try await stage.answer(merged)
        #expect(scene.canvas.notice?.notice == .merged(request))
        try await stage.integrate(in: try await stage.compare(timeout))
        try await stage.answer(.problem(.targetDirty))
        #expect(scene.canvas.dialog?.title.text == "A integração não foi feita")
        #expect(scene.canvas.notice?.notice == .merged(request))
    }

    // MARK: In the middle of something

    enum Sheet: CaseIterable { case openProject, locateProject, locateFolder, other }

    @Test(arguments: Sheet.allCases)
    func `what arrives while the person chooses a folder waits for the panel to close`(sheet: Sheet) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrateAndLeave()
        scene.window.folderPanel = NSWindow()
        scene.picker.isOpen = true
        let choosing = Task {
            switch sheet {
            case .openProject: await scene.controller.chooseFolder()
            case .locateProject: await scene.controller.locate(Scene.project)
            case .locateFolder: await scene.project.locate("/private/tmp/gone")
            case .other: break
            }
        }
        try #require(await waitUntil { scene.picker.questions.count == (sheet == .other ? 0 : 1) })
        try await stage.answer(.problem(.targetDirty))
        #expect(scene.canvas.modal == nil)

        scene.window.folderPanel = nil
        // macOS tells the window, and here only when nobody else is there to do it.
        if sheet == .other { NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: scene.window) }
        scene.picker.isOpen = false
        await choosing.value
        _ = try await scene.dialog("A integração não foi feita")
    }

    enum Gesture { case move, resize, draw, selectText }
    enum Ending { case release, esc, anotherApp }

    @Test(arguments: [
        (.move, .release), (.move, .esc), (.move, .anotherApp), (.resize, .release), (.resize, .esc), (.resize, .anotherApp),
        (.draw, .release), (.draw, .esc), (.draw, .anotherApp), (.selectText, .release), (.selectText, .anotherApp),
    ] as [(Gesture, Ending)])
    func `what arrives during a gesture waits for its end, and does not cancel it`(gesture: Gesture, ending: Ending) async throws {
        let stage = try await Stage(), scene = stage.scene
        scene.esc()
        let frameView = try await scene.open()
        try await stage.integrateAndLeave()
        let before = frameView.frame, start: CGPoint
        switch gesture {
        case .move: start = scene.header(frameView)
        case .resize: start = scene.corner(.bottomRight, of: frameView)
        case .draw:
            start = CGPoint(x: 100, y: 120)
            scene.pickTool()
        case .selectText: start = scene.center(frameView.surface)
        }
        let end = scene.drag(start, by: 140, 120), during = frameView.frame, changes = gesture == .move || gesture == .resize
        try #require((during != before) == changes)
        try await stage.answer(.problem(.targetDirty))
        #expect(scene.canvas.modal == nil && frameView.frame == during)
        #expect(scene.canvas.isToolActive == (gesture == .draw) && (scene.canvas.preview != nil) == (gesture == .draw))

        switch ending {
        case .release: scene.release(end)
        case .esc:
            scene.esc()
            scene.release(end)
        case .anotherApp: scene.leaveFront()
        }
        _ = try await scene.dialog("A integração não foi feita")
        #expect((frameView.frame != before) == (changes && ending == .release))
        if gesture == .draw, ending == .release { #expect(await waitUntil { scene.canvas.frameViews.count == 2 }) }
    }

    @Test(arguments: [true, false])
    func `what arrives with the tool on, or on the way to another project, waits`(isTool: Bool) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrateAndLeave()
        if isTool { scene.pickTool() } else { scene.canvas.isChangingWorkspace = true }
        try await stage.answer(merged)
        #expect(scene.canvas.notice == nil && scene.canvas.isToolActive == isTool)
        if isTool { scene.esc() } else { scene.canvas.isChangingWorkspace = false }
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(request))
    }

    // MARK: Leaving

    @Test(arguments: [true, false])
    func `a refusal comes back when the person decides to stay`(isShown: Bool) async throws {
        let stage = try await Stage(), scene = stage.scene, title = "A integração não foi feita"
        try await stage.integrate()
        if isShown { _ = try await stage.question(after: .problem(.targetDirty)) }
        let quitting = scene.startQuitting()
        let leaving = try await scene.dialog("Encerrar o Nexo?")
        if !isShown {
            try await stage.relay.answer(.problem(.targetDirty))
            try #require(await waitUntil { !scene.project.comparer.isUnanswered })
        }
        #expect(scene.canvas.dialog === leaving)
        scene.esc()
        #expect(await quitting.value == false)
        scene.click(try await scene.dialog(title).cancelButton)
        // Leaving had already taken the comparison away in the second case.
        #expect(scene.canvas.modal === (isShown ? stage.modal : nil))
        try await stage.settle()
        #expect(scene.canvas.dialog == nil)
    }

    @Test func `once the person decided to leave, nothing else is asked`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        let quitting = scene.startQuitting()
        // The service stays, and still answers.
        scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[1])
        #expect(await quitting.value)
        try await stage.answer(.problem(.unconfirmed))
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
    }

    @Test func `a window that closes says nothing of the integration it leaves behind`() async throws {
        let stage = try await Stage(), scene = stage.scene, comparer = scene.project.comparer
        try await stage.integrate()
        let before = scene.announcements
        scene.controller.shutDown()
        // The closed connection ends the wait.
        try #require(await waitUntil { !comparer.isUnanswered })
        await scene.project.finishTelling()
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil && scene.announcements == before)
    }

    // MARK: Texts

    @Test func `each problem has its text`() throws {
        let nothing = "Nada foi alterado.", terminal = "Integre pelo terminal.", commit = "Faça o commit antes de integrar."
        let texts: [IntegrationProblem: (text: String, secondary: String)] = [
            .notRepository: ("A pasta desta worktree não está disponível.", nothing),
            .sourceMissing: ("A pasta desta worktree não está disponível.", nothing),
            .branchMissing: ("Uma das branches não existe mais.", nothing),
            .sameBranch: ("A origem e o destino são a mesma branch.", nothing),
            .detachedHead: ("Esta worktree não está mais na branch comparada.", nothing),
            .nothingToMerge: ("O destino já tem todas estas alterações.", nothing),
            .unrelatedHistories: ("As duas branches não têm um histórico em comum.", nothing),
            .unsupportedConflict: ("Este conflito não pode ser resolvido aqui.", "Nada foi alterado. Resolva pelo terminal."),
            .wouldOverwrite: ("Um arquivo da pasta de destino seria substituído.", "Mova o arquivo e tente de novo."),
            .sourceDirty: ("Esta worktree tem alterações sem commit.", commit),
            .targetDirty: ("O destino tem alterações sem commit.", commit),
            .targetBusy: ("O destino está no meio de outra operação do Git.", nothing),
            .targetPartial: ("A pasta do destino não tem todos os arquivos.", terminal),
            .targetTerminalRunning: ("Há um programa em execução no destino.", "Encerre o programa e tente de novo."),
            .targetOpenTwice: ("O destino está aberto em mais de uma worktree.", nothing),
            .targetMissing: ("A pasta do destino não está disponível.", nothing),
            .missingIdentity: ("O Git não sabe seu nome e e-mail.", "Configure o Git pelo terminal."),
            .signatureRequired: ("O repositório exige commits assinados.", terminal),
            .needsPrograms: ("Este projeto usa programas do Git, como o LFS.", terminal),
            .conditionalSettings: ("A configuração do repositório muda conforme a pasta.", terminal),
            .partialClone: ("Faltam arquivos do repositório neste Mac.", terminal),
            .unsupportedStorage: ("O formato deste repositório não é aceito aqui.", terminal),
            .filesMissing: ("Faltam arquivos do repositório neste Mac.", terminal),
            .gitTooOld: ("O Git deste Mac é antigo para integrar aqui.", terminal),
            .tooLarge: ("Há arquivos demais para integrar aqui.", terminal),
            .gitBusy: ("Outra operação está usando este repositório.", "Aguarde a conclusão antes de tentar novamente."),
            .noSpace: ("Não há espaço para integrar.", nothing),
            .noAccess: ("O macOS recusou o acesso à pasta.", nothing),
            .timedOut: ("O Git demorou demais para responder.", nothing),
            .cancelled: ("A integração foi cancelada.", nothing),
            .failed: ("O Git não concluiu a integração.", nothing),
            .targetUnfinished: (
                "A pasta do destino pode ter parte das alterações.", "A branch não mudou. Confira a pasta pelo terminal."
            ),
            .unconfirmed: ("Não foi possível confirmar o resultado.", "Confira a branch main antes de tentar de novo."),
        ]
        let titles: [IntegrationProblem: String] = [
            .gitBusy: "Git ocupado", .noSpace: "Espaço insuficiente", .targetUnfinished: "A integração parou no meio",
            .unconfirmed: "Confira a integração",
        ]
        for problem in IntegrationProblem.allCases {
            let content = DialogContent.integrationProblem(problem, target: "main"), expected = try #require(texts[problem])
            #expect(content.title == titles[problem, default: "A integração não foi feita"], "\(problem)")
            #expect(content.text == expected.text && content.secondary == expected.secondary, "\(problem)")
            #expect(content.buttons.map(\.title) == ["Voltar"], "\(problem)")
            try expectWhole(content)
        }
    }

    @Test(arguments: ["pedidos-", "W", "fix/"])
    func `a long branch name leaves every word around it in sight`(part: String) throws {
        // Names have no control characters on the screen, nor more than 255 letters.
        let raw = String(repeating: part, count: 60) + "\u{202E}\nfim", name = WorktreePresentation.cleanBranch(raw)
        let unconfirmed = DialogContent.integrationProblem(.unconfirmed, target: raw)
        try expectWhole(unconfirmed)
        expectShortened(name, in: unconfirmed.secondary, after: "Confira a branch ", before: " antes de tentar de novo.")
        let changed = DialogContent.branchChanged(raw)
        try expectWhole(changed)
        expectShortened(name, in: changed.title, after: "A branch ", before: " mudou")
        // VoiceOver says all of it.
        var dialog = DialogView(changed, theme: .light) { _ in }
        #expect(dialog.accessibilityLabel() == "A branch \(name) mudou")
        #expect(dialog.title.accessibilityValue() as? String == "A branch \(name) mudou")
        dialog = DialogView(unconfirmed, theme: .light) { _ in }
        #expect(dialog.secondary.accessibilityValue() as? String == "Confira a branch \(name) antes de tentar de novo.")

        let long = WorktreeCompareRequest(project: home, sourcePath: filters.path, sourceBranch: raw, targetBranch: raw)
        for size in [Metrics.window, Metrics.minWindow] {
            let notice = NoticeView(.merged(long), theme: .light) {}
            notice.place(in: CGRect(origin: .zero, size: size))
            notice.layout()
            #expect(notice.text.naturalWidth <= notice.text.frame.width && notice.frame.width <= size.width)
            let names = notice.text.text.components(separatedBy: " integrada em ")
            try #require(names.count == 2)
            expectShortened(name, in: names[0], after: "", before: "")
            expectShortened(name, in: names[1], after: "", before: ".")
            #expect(notice.text.accessibilityValue() as? String == "\(name) integrada em \(name).")
        }
    }

    @Test(arguments: [WorktreeDiffHeader.SourceStatus.clean, .dirty, .unknown])
    func `the note below the changes only shortens the branch, and takes a second line before it loses a word`(
        status: WorktreeDiffHeader.SourceStatus
    ) async throws {
        let scene = Scene(), long = "release/" + String(repeating: "pedidos-", count: 12) + "fim"
        func labels(_ view: NSView) -> [TextLabel] {
            view.subviews.flatMap { child in (child as? TextLabel).map { [$0] } ?? labels(child) }
        }
        // In the last one it is beside the buttons, with the least room.
        let narrow = CGSize(width: 820, height: 700)
        for size in [Metrics.window, Metrics.minWindow, narrow] {
            scene.window.setContentSize(size)
            for target in ["main", long] {
                let modal = WorktreeCompareView(
                    state: WorktreeCompareState(
                        sourceBranch: "feat/filtros", targetBranch: target, content: .diff(changes(status), selectedIndex: 0)
                    ), theme: .light
                ) { _ in }
                scene.canvas.show(dialog: modal)
                let end = switch status {
                case .clean: ". A worktree será mantida."
                case .dirty: ". Alterações sem commit não aparecem aqui."
                case .unknown: ""
                }
                let whole = end.isEmpty ? "Não foi possível conferir alterações sem commit." : "O destino é " + target + end
                try #require(await waitUntil {
                    scene.window.layoutIfNeeded()
                    return labels(modal.card).contains { $0.accessibilityValue() as? String == whole && !$0.frame.isEmpty }
                })
                let first = try #require(labels(modal.card).first { $0.accessibilityValue() as? String == whole })
                let lines = labels(try #require(first.superview)).filter { !$0.isHidden }
                #expect(lines.count == (status == .dirty && size == narrow && target == long ? 2 : 1), "\(target), \(size)")
                for line in lines { #expect(line.naturalWidth <= line.frame.width + Metrics.Text.slack, "\(line.text)") }
                let shown = lines.map(\.text).joined(separator: " ")
                if target == long, !end.isEmpty {
                    expectShortened(long, in: shown, after: "O destino é ", before: end)
                } else {
                    #expect(shown == whole)
                }
                // What keeps it from being integrated is a warning, with its icon.
                let tokens = Tokens.of(.light), note = modal.note
                #expect(lines.allSatisfy { $0.color == (status == .dirty ? tokens.warning : tokens.secondary).ns })
                #expect((first.frame.minX > 0) == (status == .dirty))
                // In the middle of the buttons, or above them where there is no room beside them.
                let back = modal.backButton.frame, code = modal.card.convert(modal.code.bounds, from: modal.code)
                #expect(note.frame.minX == modal.measures.margin && note.frame.minY > code.maxY)
                if size == Metrics.minWindow {
                    #expect(note.frame.maxY < back.minY)
                } else {
                    #expect(note.frame.maxX < back.minX && abs(note.frame.midY - back.midY) <= 0.5)
                }
            }
        }
    }

    /// `name` is between these words, cut once in the middle, with something of both ends.
    private func expectShortened(_ name: String, in text: String, after start: String, before end: String) {
        guard text.hasPrefix(start), text.hasSuffix(end), text.count > start.count + end.count else {
            Issue.record("\(text)")
            return
        }
        let ends = text.dropFirst(start.count).dropLast(end.count).split(separator: "…", omittingEmptySubsequences: false)
        #expect(ends.count == 2 && ends.allSatisfy { !$0.isEmpty }, "\(text)")
        #expect(name.hasPrefix(ends[0]) && name.hasSuffix(ends[ends.count - 1]) && text.count < name.count + start.count + end.count)
    }

    /// Nothing is cut or touches the buttons, in a window of any size.
    private func expectWhole(_ content: DialogContent) throws {
        for size in [Metrics.window, Metrics.minWindow] {
            let dialog = DialogView(content, theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: size)
            dialog.layout()
            #expect(dialog.bounds.contains(dialog.card.frame) && dialog.card.frame.width == (size == Metrics.window ? 539 : 490))
            #expect(dialog.title.naturalWidth <= dialog.title.frame.width, "\(content.title)")
            for label in [dialog.text, dialog.secondary] {
                let whole = (label.text as NSString).boundingRect(
                    with: CGSize(width: label.frame.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
                    attributes: [.font: label.font]
                )
                #expect(whole.height.rounded(.up) <= label.frame.height, "\(label.text)")
            }
            #expect(dialog.secondary.frame.minY >= dialog.text.frame.maxY)
            #expect(dialog.secondary.frame.maxY <= dialog.cancelButton.frame.minY)
        }
    }
}
