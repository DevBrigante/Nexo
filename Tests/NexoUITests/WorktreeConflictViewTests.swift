import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

private typealias Stage = IntegrationStage

private let target = "  const status = loja.filtro ?? ''"
private let source = "  const status = params.get('status') ?? ''"
private let listText = ConflictText(segments: [
    .common(["function Lista() {", "  const [params] = useSearchParams()"]),
    .conflict(target: [target], source: [source]),
    .common(["  return <Pedidos status={status} />", "}"]),
])
private let list = ConflictFile(path: "src/pedidos/Lista.tsx", kind: .contents)
/// Both look the same on the screen, and are not the same file.
private let odd = ConflictFile(path: "src/caf?.ts", rawPath: Data("src/caf".utf8) + [0xE9] + Data(".ts".utf8), kind: .addedInBoth)
private let otherOdd = ConflictFile(path: "src/caf?.ts", rawPath: Data("src/caf".utf8) + [0xE8] + Data(".ts".utf8), kind: .addedInBoth)
private let oddText = ConflictText(segments: [.conflict(target: ["a"], source: ["b"])])
private let reports: [Data: ConflictReport] = [
    list.pathBytes: .text(listText), odd.pathBytes: .text(oddText), otherOdd.pathBytes: .text(oddText),
]
private let commit = String(repeating: "f6", count: 20)
private let merged = IntegrationOutcome.merged(MergeResult(
    sourceBranch: "feat/filtros", targetBranch: "main", commit: commit, wasFastForward: false
))
private let request = WorktreeCompareRequest(
    project: "/private/tmp", sourcePath: "/wt/filtros", sourceBranch: "feat/filtros", targetBranch: "main"
)
private let timeout = Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: commit)
private let filters = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commit)

private func makeDiff(_ files: [DiffFile]) -> WorktreeDiff {
    WorktreeDiff(
        header: WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main", sourceCommit: commit, targetCommit: commit,
            mergeBase: commit, sourceStatus: .clean
        ), addedLines: 1, removedLines: 1, totalFiles: files.count, files: files
    )
}

private func makeState(
    _ conflicts: [ConflictFile], others: [DiffFile] = [], source: String = "feat/filtros", target: String = "main"
) -> WorktreeConflictState {
    let request = WorktreeCompareRequest(project: "/p", sourcePath: "/w", sourceBranch: source, targetBranch: target)
    return WorktreeConflictState(request, conflicts: conflicts, diff: makeDiff(others))
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var conflict: WorktreeConflictView? { canvas.modal as? WorktreeConflictView }

    func tab(_ times: Int = 1) { for _ in 0..<times { key("\t", code: 48) } }
    func space() { key(" ", code: 49) }
    func arrow(_ direction: Direction) {
        key(direction.key, [.function, .numericPad], code: direction == .up ? 126 : 125)
    }
}

@MainActor
private extension WorktreeConflictView {
    var texts: [String] { lines.rows.map(\.text) }
    /// Everything in the card that shows it has the keyboard.
    var outlines: Int {
        [targetButton, sourceButton, reviewButton, backButton, confirmButton].count(where: hasKeyboard)
            + (model.showsFocus ? 1 : 0)
    }
}

@MainActor
private extension IntegrationStage {
    /// The service finds these files in conflict, and the first one is on the screen.
    func resolve(_ files: [ConflictFile] = [list]) async throws -> WorktreeConflictView {
        await relay.set(reports)
        try await integrate()
        try await relay.answer(.conflicts(files))
        try #require(await waitUntil { self.scene.conflict?.state.text != nil })
        return try #require(scene.conflict)
    }

    /// Clicks both buttons that end it, and comes back when the service has the choices.
    func finish(_ view: WorktreeConflictView) async throws {
        let before = await relay.resolved.count
        scene.click(view.confirmButton)
        scene.click(try await scene.dialog("Integrar em main?").confirmButton)
        try #require(await waitUntil { await self.relay.resolved.count == before + 1 })
    }

    func choose(_ button: ActionButton, in view: WorktreeConflictView) async throws {
        try #require(await waitUntil { view.state.text != nil })
        scene.click(button)
        try #require(view.state.selectedChoice != nil)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeConflictViewTests {
    init() { Fonts.register() }

    // MARK: What it says

    @Test func `the counter is about the selected file, and the files are told apart by their bytes`() {
        var state = makeState([odd], others: [DiffFile(path: "logo.png", change: .modified, kind: .binary)])
        #expect(state.counter == ("1 conflito pendente", false) && !state.canProceed)
        state.choices[odd.pathBytes] = .target
        #expect(state.counter == ("1 de 1 resolvido", true) && state.canProceed)
        // There is nothing to choose in this one.
        state.selectedIndex = 1
        #expect(state.counter == ("1 de 1 resolvido", true) && !state.canChoose && !state.canReview)

        state = makeState([odd, otherOdd, list], others: [
            DiffFile(path: "logo.png", change: .modified, kind: .binary),
            DiffFile(path: odd.path, rawPath: odd.rawPath, change: .modified, kind: .text),
            DiffFile(path: list.path, change: .modified, kind: .text),
        ])
        // The ones in conflict come first, and none comes twice.
        #expect(state.files.map(\.path) == [odd.path, otherOdd.path, list.path, "logo.png"])
        #expect(state.counter == ("3 conflitos pendentes", false))
        state.choices[odd.pathBytes] = .source
        #expect(state.counter == ("1 de 3 resolvidos", true))
        #expect(state.spokenFile(at: 0) == "src/caf?.ts, resolvido" && state.spokenFile(at: 1) == "src/caf?.ts, conflito pendente")
        for index in 1...3 {
            state.selectedIndex = index
            #expect(state.counter == ("2 conflitos pendentes", false), "\(index)")
        }
        state.choices[otherOdd.pathBytes] = .source
        #expect(state.counter == ("1 conflito pendente", false) && !state.canProceed)
        state.choices[list.pathBytes] = .target
        #expect(state.counter == ("3 de 3 resolvidos", true) && state.canProceed)
        state.isIntegrating = true
        #expect(!state.canProceed && !state.canReview)
        state.isIntegrating = false
        state.isUnanswered = true
        #expect(!state.canProceed && state.selectedChoice == nil)
    }

    @Test func `each place shows both versions, and a choice shows the whole file`() {
        func versions(_ text: ConflictText, _ kind: ConflictFile.Kind = .contents) -> [String] {
            ConflictPage(text, of: kind, target: "main", source: "feat/filtros").rows.map { "\($0.style) \($0.text)" }
        }
        func result(_ text: ConflictText, _ side: ConflictChoice.Side, _ kind: ConflictFile.Kind = .contents) -> [String] {
            ConflictPage(text, of: kind, choosing: side).rows.map { "\($0.style) \($0.text)" }
        }
        #expect(versions(listText) == [
            "context main", "removed \(target)", "context ", "context feat/filtros", "added \(source)",
        ])
        #expect(result(listText, .source) == [
            "kept function Lista() {", "kept   const [params] = useSearchParams()", "chosen \(source)",
            "kept   return <Pedidos status={status} />", "kept }",
        ])
        #expect(ConflictPage(listText, of: .contents, choosing: .source).firstConflict == 2)

        // The end is only about the last place, and only when it tells one version from the other or is part of it.
        let note = "\\ No newline at end of file"
        var text = ConflictText(segments: [
            .conflict(target: ["a"], source: []), .common(["b"]), .conflict(target: ["c"], source: ["d", "e"]),
        ], targetEndsWithoutNewline: true)
        #expect(versions(text) == [
            "context main", "removed a", "context ", "context feat/filtros", "context ",
            "context main", "removed c", "note \(note)", "context ", "context feat/filtros", "added d", "added e",
        ])
        #expect(result(text, .target) == ["chosen a", "kept b", "chosen c", "keptNote \(note)"])
        #expect(result(text, .source) == ["kept b", "chosen d", "chosen e"])
        #expect(ConflictPage(text, of: .contents, choosing: .source).firstConflict == 0)
        text.segments.append(.common(["f"]))
        text.sourceEndsWithoutNewline = true
        #expect(!versions(text).contains("note \(note)") && result(text, .source).last == "keptNote \(note)")

        for (kind, side, other) in [
            (.deletedInTarget, .target, .source), (.deletedInSource, .source, .target),
        ] as [(ConflictFile.Kind, ConflictChoice.Side, ConflictChoice.Side)] {
            let isTarget = side == .target
            let text = ConflictText(segments: [.conflict(target: isTarget ? [] : ["x"], source: isTarget ? ["x"] : [])])
            #expect(versions(text, kind) == [
                "context main", isTarget ? "note Arquivo removido" : "removed x", "context ",
                "context feat/filtros", isTarget ? "added x" : "note Arquivo removido",
            ])
            #expect(result(text, side, kind) == ["keptNote O arquivo será removido."])
            #expect(result(text, other, kind) == ["chosen x"])
        }
    }

    @Test func `a line that is too long is cut on the screen, which says so`() {
        let limit = ConflictPage.maxLineLength, whole = String(repeating: "é", count: limit)
        let text = ConflictText(segments: [.conflict(target: [whole], source: [whole + "é"])])
        let versions = ConflictPage(text, of: .contents, target: "main", source: "feat/filtros")
        #expect(versions.rows[1].text == whole && versions.rows[4].text == whole + "…")
        #expect(versions.rows.last?.text == "Alterações truncadas por limite de tamanho." && versions.rows.last?.style == .note)
        #expect(ConflictPage(text, of: .contents, choosing: .target).rows.map(\.text) == [whole])
        #expect(ConflictPage(text, of: .contents, choosing: .source).rows.map(\.style) == [.chosen, .keptNote])
    }

    // MARK: Resolving

    @Test func `the comparison turns into the conflict, and the keyboard goes through all of it`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        #expect(view.title.text == "Resolver conflito" && scene.announcements.contains("Resolver conflito. 1 conflito pendente"))
        #expect(view.state.files.map(\.path) == [list.path, "logo.png"])
        #expect(view.texts == ["main", target, "", "feat/filtros", source])
        #expect(!view.confirmButton.isEnabled && view.reviewButton.isHidden && view.path.text == list.path)
        #expect(view.hasKeyboard(view) && view.outlines == 0)

        scene.tab()
        #expect(view.hasKeyboard(view.targetButton) && view.outlines == 1)
        scene.tab()
        #expect(view.hasKeyboard(view.sourceButton) && view.outlines == 1)
        // A key that is held chooses nothing.
        scene.key(" ", code: 49, isRepeat: true)
        scene.key("\r", code: 36, isRepeat: true)
        #expect(view.state.choices.isEmpty)
        scene.space()
        #expect(view.state.choices == [list.pathBytes: .source] && scene.announcements.last == "1 de 1 resolvido")
        #expect(view.texts[2] == source && view.lines.rows.count == 5 && view.targetButton.isHidden && view.sourceButton.isHidden)
        #expect(view.hasKeyboard(view.reviewButton) && view.outlines == 1)

        // Back to the versions, and the other one.
        scene.space()
        #expect(view.state.choices.isEmpty && scene.announcements.last == "1 conflito pendente" && !view.confirmButton.isEnabled)
        #expect(view.hasKeyboard(view.targetButton) && view.outlines == 1)
        scene.key("\r", code: 36)
        #expect(view.state.choices == [list.pathBytes: .target] && view.texts[2] == target)

        scene.tab(2)
        #expect(view.hasKeyboard(view.confirmButton))
        scene.space()
        _ = try await scene.dialog("Integrar em main?")
        scene.esc()
        #expect(scene.conflict === view && view.state.choices == [list.pathBytes: .target])
        #expect(view.hasKeyboard(view.confirmButton) && view.outlines == 1)
        scene.space()
        _ = try await scene.dialog("Integrar em main?")
        scene.tab()
        scene.space()
        try #require(await waitUntil { await stage.relay.resolved.count == 1 })
        let resolved = try #require(await stage.relay.resolved.first), plans = await stage.relay.plans
        #expect(resolved.choices == [ConflictChoice(path: list.pathBytes, side: .target)] && [resolved.plan] == plans)

        try await stage.answer(merged)
        #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .merged(request))
        #expect(scene.project.comparer.resolver == nil)
        #expect(await stage.relay.queries == [ConflictQuery(plan: resolved.plan, path: list.pathBytes)])
    }

    @Test func `the arrows go through the files, and one without a conflict has nothing to choose`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve([odd, otherOdd])
        // Nothing happens with the keyboard on the files.
        scene.space()
        #expect(view.state.choices.isEmpty)
        scene.tab()
        scene.space()
        #expect(view.state.choices == [odd.pathBytes: .target])
        // The outline goes to the files with the keyboard.
        scene.arrow(.down)
        #expect(view.state.selectedIndex == 1 && view.hasKeyboard(view) && view.outlines == 1)
        #expect(scene.announcements.last == "src/caf?.ts, conflito pendente")
        #expect(!view.targetButton.isEnabled && view.lines.rows.isEmpty)
        try #require(await waitUntil { view.targetButton.isEnabled })
        scene.arrow(.down)
        #expect(view.state.selectedFile?.path == list.path && view.state.selectedConflict == nil)
        #expect(view.state.counter == ("1 conflito pendente", false))
        let hidden: [NSView] = [
            view.path, view.lines, view.instruction, view.targetButton, view.sourceButton, view.reviewButton,
        ]
        #expect(hidden.allSatisfy(\.isHidden) && view.stops == [view, view.backButton])

        scene.arrow(.up)
        try await stage.choose(view.sourceButton, in: view)
        #expect(view.state.choices == [odd.pathBytes: .target, otherOdd.pathBytes: .source] && view.confirmButton.isEnabled)
        // It stays on what was chosen, and the first one is as it was left.
        #expect(view.state.selectedIndex == 1 && view.texts == ["b"])
        scene.arrow(.up)
        try #require(await waitUntil { view.state.text != nil })
        #expect(view.texts == ["a"] && !view.reviewButton.isHidden)

        try await stage.finish(view)
        #expect(await stage.relay.resolved.map(\.choices) == [[
            ConflictChoice(path: odd.pathBytes, side: .target), ConflictChoice(path: otherOdd.pathBytes, side: .source),
        ]])
    }

    @Test func `nothing interrupts the end, and nothing is asked twice`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.sourceButton, in: view)
        try await stage.finish(view)
        #expect(scene.conflict === view && scene.announcements.last == "Integrando em main…")
        for button in [view.confirmButton, view.reviewButton, view.backButton, view.closeButton] as [Clickable] {
            scene.click(button)
            #expect(!button.accessibilityPerformPress())
        }
        view.confirmButton.onClick?()
        view.backButton.onClick?()
        view.reviewButton.onClick?()
        scene.esc()
        #expect(scene.conflict === view && view.state.choices.count == 1 && view.hasKeyboard(view))
        try await stage.answer(merged)
        #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .merged(request))
        #expect(await stage.relay.resolved.count == 1)
    }

    // MARK: Giving up

    @Test func `every way out asks first, and going back has the choices`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve([odd, otherOdd])
        try await stage.choose(view.targetButton, in: view)
        let ways: [() -> Void] = [
            { scene.click(view.backButton) }, { scene.click(view.closeButton) }, { scene.esc() },
        ]
        for leave in ways {
            leave()
            let dialog = try await scene.dialog("Abortar integração?")
            #expect(dialog.titles == ["Voltar", "Abortar integração"] && dialog.lines.map(\.text) == [
                "A resolução em andamento será descartada.", "Os commits das duas branches serão mantidos.",
            ])
            scene.click(dialog.cancelButton)
            #expect(scene.conflict === view && view.state.choices == [odd.pathBytes: .target] && view.texts == ["a"])
        }
        scene.esc()
        scene.click(try await scene.dialog("Abortar integração?").confirmButton)
        try await stage.settle()
        #expect(scene.canvas.modal == nil && scene.project.comparer.resolver == nil && scene.canvas.notice == nil)
        #expect(await stage.relay.resolved.isEmpty)
        // The next one starts from nothing.
        try await stage.integrate(in: try await stage.compare(filters))
        try await stage.relay.answer(.conflicts([odd]))
        try #require(await waitUntil { scene.conflict != nil })
        #expect(scene.conflict !== view && scene.conflict?.state.choices.isEmpty == true)
    }

    @Test(arguments: [true, false])
    func `another project throws the choices away, also behind a question`(isAsking: Bool) async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        if isAsking {
            scene.click(view.confirmButton)
            _ = try await scene.dialog("Integrar em main?")
        }
        await scene.controller.enter(stage.other.id)
        #expect(scene.canvas.modal == nil)
        await scene.controller.enter(Scene.project)
        try await stage.settle()
        #expect(scene.canvas.modal == nil && scene.project.comparer.resolver == nil)
        #expect(await stage.relay.resolved.isEmpty)
    }

    enum Moment: CaseIterable { case choosing, asking, integrating }

    @Test(arguments: Moment.allCases)
    func `whoever decides to stay finds the choices`(moment: Moment) async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        switch moment {
        case .choosing: break
        case .asking:
            scene.esc()
            _ = try await scene.dialog("Abortar integração?")
        case .integrating: try await stage.finish(view)
        }
        let quitting = scene.startQuitting()
        _ = try await scene.dialog("Encerrar o Nexo?")
        scene.esc()
        #expect(await quitting.value == false)
        try #require(await waitUntil { scene.conflict != nil })
        #expect(scene.conflict === view && view.state.choices == [list.pathBytes: .target])
        guard moment == .integrating else { return #expect(view.confirmButton.isEnabled) }
        #expect(!view.confirmButton.isEnabled)
        try await stage.answer(merged)
        #expect(scene.canvas.modal == nil && scene.canvas.notice?.notice == .merged(request))
    }

    @Test(arguments: [merged, .problem(.targetDirty)])
    func `an answer behind the question about leaving waits for it`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        let quitting = scene.startQuitting(), leaving = try await scene.dialog("Encerrar o Nexo?")
        try await stage.answer(outcome)
        #expect(scene.canvas.dialog === leaving && scene.canvas.notice == nil)
        scene.esc()
        #expect(await quitting.value == false)
        if outcome == merged {
            try #require(await waitUntil { scene.canvas.notice != nil })
            #expect(scene.canvas.modal == nil)
        } else {
            scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
            #expect(scene.conflict === view && view.confirmButton.isEnabled && view.state.choices.count == 1)
        }
    }

    // MARK: Refusals

    @Test func `choosing during an update defers it and later restores the conflict intact`() async throws {
        let engine = TestUpdater()
        defer { engine.clean() }
        engine.history.automatic = false
        engine.pause = .download
        let instant = ContinuousClock.now
        engine.flow.now = { instant }
        let stage = try await Stage(updates: engine.flow), scene = stage.scene, view = try await stage.resolve()
        engine.flow.runMenu()
        scene.click(try await scene.dialog("Nexo 1.2 disponível").confirmButton)
        try #require(await waitUntil { scene.conflict === view && engine.paused })
        try await stage.choose(view.sourceButton, in: view)
        engine.resume()
        try #require(await waitUntil { engine.flow.state.notice == .ready("1.2") })
        engine.flow.runMenu()
        let dialog = try await scene.dialog("Encerrar tudo e atualizar?")
        #expect(dialog.warning?.text == "Também se perdem as escolhas nos conflitos de feat/filtros.")
        #expect(dialog.programItems.map(\.name) == ["npm"])
        scene.tab()
        #expect(scene.window.firstResponder === dialog.confirmButton)
        scene.esc()
        try #require(await waitUntil { scene.conflict === view })
        #expect(view.state.choices == [list.pathBytes: .source])
        #expect(engine.installed.isEmpty)
    }

    @Test func `a refusal goes back to the choices`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.sourceButton, in: view)
        for (outcome, title, text) in [
            (.problem(.targetDirty), "A integração não foi feita", "O destino tem alterações sem commit."),
            (.problem(.unsupportedConflict), "A integração não foi feita", "Este conflito não pode ser resolvido aqui."),
            // Each of them had a choice, and the answer makes no sense.
            (.conflicts([list]), "A integração não foi feita", "O Git não concluiu a integração."),
            (.headChanged(branch: "main", currentCommit: commit), "A branch main mudou", "Outro commit entrou após a última comparação."),
        ] as [(IntegrationOutcome, String, String)] {
            try await stage.finish(view)
            try await stage.relay.answer(outcome)
            let dialog = try await scene.dialog(title)
            #expect(dialog.lines.first?.text == text)
            scene.click(dialog.cancelButton)
            #expect(scene.conflict === view && view.state.choices == [list.pathBytes: .source] && view.confirmButton.isEnabled)
            #expect(view.texts[2] == source && view.reviewButton.isEnabled && view.backButton.isEnabled)
        }
        #expect(await stage.relay.resolved.count == 4)
    }

    @Test func `comparing again throws the choices away`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.sourceButton, in: view)
        try await stage.finish(view)
        try await stage.relay.answer(.sourceChanged(branch: "feat/filtros", currentCommit: commit))
        let dialog = try await scene.dialog("A branch feat/filtros mudou")
        #expect(dialog.titles == ["Voltar", "Comparar de novo"])
        scene.click(dialog.confirmButton)
        let again = try #require(scene.canvas.modal as? WorktreeCompareView)
        #expect(scene.project.comparer.resolver == nil)
        try #require(await waitUntil { again.state.diff != nil })
        #expect(stage.comparisons.all == [request, request] && again.integrateButton.isEnabled)
        scene.esc()
        try await stage.settle()
        #expect(scene.canvas.modal == nil)
    }

    @Test func `a silent service gives the choices back, and another end waits for its answer`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.sourceButton, in: view)
        scene.controller.environment.integrationLimit = .milliseconds(200)
        try await stage.finish(view)
        scene.click(try await scene.dialog("Confira a integração").cancelButton)
        #expect(scene.conflict === view && view.backButton.isEnabled && view.state.choices.count == 1)
        #expect(!view.confirmButton.isEnabled)
        try await stage.answer(merged)
        #expect(scene.conflict === view && view.confirmButton.isEnabled && scene.canvas.notice == nil)
    }

    // MARK: Late answers

    @Test func `conflicts that come after the comparison left wait for the canvas`() async throws {
        let stage = try await Stage(), scene = stage.scene
        await stage.relay.set(reports)
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        try await stage.answer(.conflicts([list]))
        #expect(scene.canvas.modal === second)
        await scene.controller.enter(stage.other.id)
        try await stage.settle()
        #expect(scene.canvas.modal == nil)
        await scene.controller.enter(Scene.project)
        try #require(await waitUntil { scene.conflict?.state.text != nil })
        let view = try #require(scene.conflict)
        #expect(view.state.sourceBranch == "feat/filtros" && scene.announcements.contains("Resolver conflito. 1 conflito pendente"))
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        try await stage.answer(merged)
        #expect(scene.canvas.notice?.notice == .merged(request))
    }

    @Test(arguments: [merged, .problem(.targetDirty)])
    func `the end that finds another project waits for its own`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        await scene.controller.enter(stage.other.id)
        try await stage.answer(outcome)
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        if outcome == merged {
            try #require(await waitUntil { scene.canvas.notice != nil })
            #expect(scene.canvas.notice?.notice == .merged(request))
        } else {
            scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
        }
        // The choices left with the project.
        try await stage.settle()
        #expect(scene.canvas.modal == nil && scene.project.comparer.resolver == nil)
    }

    @Test(arguments: [merged, .problem(.targetDirty)])
    func `the end does not cover the panel of a folder`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        scene.window.folderPanel = NSWindow()
        try await stage.answer(outcome)
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        scene.window.folderPanel = nil
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: scene.window)
        if outcome == merged {
            try #require(await waitUntil { scene.canvas.notice != nil })
        } else {
            scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
            #expect(scene.conflict === view && view.state.choices.count == 1)
        }
    }

    @Test func `the end waits for the tool to be put away`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        // The project comes back without the conflict, and with the tool on.
        await scene.controller.enter(stage.other.id)
        await scene.controller.enter(Scene.project)
        scene.pickTool()
        try await stage.answer(merged)
        #expect(scene.canvas.isToolActive && scene.canvas.notice == nil)
        scene.esc()
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(request) && scene.canvas.modal == nil)
    }

    @Test(arguments: [true, false])
    func `a refusal of the end waits for the notice of what came before it`(isLeaving: Bool) async throws {
        let stage = try await Stage(), scene = stage.scene
        await stage.relay.set(reports)
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        try await stage.answer(merged)
        // It turns into the conflict at once, and the success goes on waiting for the canvas.
        try await stage.integrate(in: second)
        try await stage.answer(.conflicts([list]))
        let view = try #require(scene.conflict)
        #expect(view.state.sourceBranch == "fix/timeout" && scene.canvas.notice == nil)
        try await stage.choose(view.targetButton, in: view)
        try await stage.finish(view)
        try await stage.answer(.problem(.targetDirty))
        #expect(scene.canvas.notice?.notice == .merged(request) && scene.canvas.modal == nil)
        guard !isLeaving else {
            // Another project throws the choices away, although they are not on the screen.
            await scene.controller.enter(stage.other.id)
            await scene.controller.enter(Scene.project)
            scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
            try await stage.settle()
            return #expect(scene.canvas.modal == nil && scene.project.comparer.resolver == nil)
        }
        // As it does by itself after a while.
        scene.controller.notices.dismissTemporary()
        scene.click(try await scene.dialog("A integração não foi feita").cancelButton)
        #expect(scene.conflict === view && view.state.choices.count == 1 && scene.canvas.notice == nil)
    }

    // MARK: Files

    @Test func `only the selected file is read, one at a time, and a late answer is not shown`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve([odd, otherOdd, list])
        await stage.relay.holdFiles()
        scene.arrow(.down)
        try #require(await waitUntil { await stage.relay.queries.count == 2 })
        scene.arrow(.down)
        #expect(view.state.selectedIndex == 2 && view.lines.rows.isEmpty && !view.targetButton.isEnabled)
        // Nobody chooses what is not on the screen.
        view.targetButton.onClick?()
        #expect(view.state.choices.isEmpty)
        try await stage.settle()
        #expect(await stage.relay.queries.count == 2)

        // The answer of the second one lets the third one be asked for.
        await stage.relay.answerFiles()
        try #require(await waitUntil { await stage.relay.queries.count == 3 })
        #expect(view.state.text == nil && view.lines.rows.isEmpty)
        await stage.relay.answerFiles(isLast: true)
        try #require(await waitUntil { view.state.text != nil })
        #expect(view.state.text == listText && view.texts[1] == target)
        #expect(await stage.relay.queries.map(\.path) == [odd.pathBytes, otherOdd.pathBytes, list.pathBytes])
    }

    @Test func `a file that cannot be read says why, and going back keeps the choices`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve([odd, list])
        try await stage.choose(view.targetButton, in: view)
        await stage.relay.set([list.pathBytes: .problem(.timedOut)])
        scene.arrow(.down)
        let dialog = try await scene.dialog("A integração não foi feita")
        #expect(dialog.lines.first?.text == "O Git demorou demais para responder.")
        scene.click(dialog.cancelButton)
        try await stage.settle()
        // It does not try again by itself.
        #expect(scene.conflict === view && view.lines.rows.isEmpty && !view.targetButton.isEnabled)
        #expect(await stage.relay.queries.count == 2)
        #expect(view.state.choices == [odd.pathBytes: .target])

        await stage.relay.set(reports)
        scene.arrow(.up)
        try #require(await waitUntil { view.state.text == oddText })
        scene.arrow(.down)
        try #require(await waitUntil { view.state.text == listText })

        await stage.relay.set([odd.pathBytes: .headChanged(branch: "main", currentCommit: commit)])
        scene.arrow(.up)
        scene.click(try await scene.dialog("A branch main mudou").confirmButton)
        #expect(scene.canvas.modal is WorktreeCompareView && scene.project.comparer.resolver == nil)
    }

    @Test func `the largest file makes only the lines in view, and opens where the first choice is`() throws {
        let scene = Scene(), half = ConflictLimits.versionLines
        let common = (1...half).map { "linha \($0)" }
        let text = ConflictText(segments: [
            .common(Array(common[..<(half / 2)])), .conflict(target: ["alvo"], source: ["origem"]),
            .common(Array(common[(half / 2)...])), .conflict(target: common, source: ["fim"]),
        ])
        var state = makeState([list])
        state.text = text
        state.choices[list.pathBytes] = .target
        let view = WorktreeConflictView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        scene.window.layoutIfNeeded()
        let table = view.lines.table
        #expect(table.numberOfRows == half * 2 + 1)
        let shown = table.rows(in: table.visibleRect)
        #expect(shown.contains(half / 2) && shown.length < 20)
        var made = 0
        table.enumerateAvailableRowViews { _, _ in made += 1 }
        #expect(made < 200)

        // The versions start at the top, and so does a result whose choice is already in view.
        state.choices = [:]
        view.show(state)
        scene.window.layoutIfNeeded()
        #expect(table.rows(in: table.visibleRect).location == 0 && view.texts.first == "main")
        state.text = listText
        state.choices[list.pathBytes] = .target
        view.show(state)
        scene.window.layoutIfNeeded()
        #expect(table.rows(in: table.visibleRect).location == 0)
    }

    @Test func `a line wider than the card scrolls to its end`() throws {
        let scene = Scene(), long = String(repeating: "W", count: 400)
        var state = makeState([list])
        state.text = ConflictText(segments: [.conflict(target: [long], source: ["curta"])])
        let view = WorktreeConflictView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        scene.window.layoutIfNeeded()
        let table = view.lines.table
        let line = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? CodeLine)
        // One that was only made now waits for the next layout, as it does before it is drawn.
        line.layoutSubtreeIfNeeded()
        let widths = "\(line.label.naturalWidth) in \(line.label.frame.width), line \(line.frame.width), table \(table.frame.width)"
        #expect(line.label.text == long && line.label.naturalWidth <= line.label.frame.width, "\(widths)")
        #expect(table.frame.width > view.lines.contentSize.width)
        // The colors go up to the end of the pane in the short ones too.
        let short = try #require(table.view(atColumn: 0, row: 4, makeIfNecessary: true))
        #expect(short.frame.width == line.frame.width)
    }

    @Test func `what a choice gives is in view, however far to the side its versions were`() throws {
        let scene = Scene(), long = String(repeating: "W", count: 400)
        var state = makeState([list])
        state.text = ConflictText(segments: [.conflict(target: ["curta"], source: [long])])
        let view = WorktreeConflictView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        let lines = view.lines
        for choice in [.target, nil, .target] as [ConflictChoice.Side?] {
            state.choices[list.pathBytes] = choice
            view.show(state)
            scene.window.layoutIfNeeded()
            // Read before the width of the table, which would make it take a new one.
            let place = lines.contentView.bounds.origin
            #expect(place == .zero && lines.table.visibleRect.origin == .zero)
            #expect(lines.table.rows(in: lines.table.visibleRect).contains(0))
            guard choice == nil else { continue }
            let end = lines.table.frame.width - lines.contentSize.width
            try #require(end > 0)
            lines.contentView.scroll(to: CGPoint(x: end, y: 0))
            lines.reflectScrolledClipView(lines.contentView)
            try #require(lines.contentView.bounds.origin.x == end)
        }
    }

    @Test func `the keyboard scrolls what is on the screen, of a file in conflict or of another`() throws {
        let scene = Scene(), long = Array(repeating: String(repeating: "W", count: 400), count: 80)
        let other = DiffFile(path: "other.txt", change: .modified, kind: .text, hunks: [
            DiffHunk(header: "@@ -1 +1 @@", lines: long.map { DiffLine(kind: .added, text: "+" + $0) }),
        ])
        var state = makeState([list], others: [other])
        state.text = ConflictText(segments: [.conflict(target: long, source: ["curta"])])
        let view = WorktreeConflictView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        func press(_ key: Int) {
            scene.window.layoutIfNeeded()
            scene.key(String(UnicodeScalar(key)!), [.function, .numericPad])
        }
        for key in [NSPageDownFunctionKey, NSRightArrowFunctionKey] { press(key) }
        #expect(view.lines.contentView.bounds.origin == CGPoint(
            x: Metrics.Diff.codeStep, y: view.lines.contentSize.height - Metrics.Diff.codeLineHeight
        ))
        #expect(view.changes.contentView.bounds.origin == .zero)

        state.selectedIndex = 1
        view.show(state)
        // SwiftUI may still be giving it a place.
        view.changes.frame.size = CGSize(width: 300, height: 200)
        view.changes.fit()
        scene.key(String(UnicodeScalar(NSPageDownFunctionKey)!), [.function, .numericPad])
        #expect(view.changes.contentView.bounds.minY > 0 && view.lines.isHidden)
    }

    // MARK: Sizes

    @Test func `long names leave the words in sight, and everything fits in the smallest window`() throws {
        let long = "release/" + String(repeating: "pedidos-", count: 12) + "fim"
        for (source, target) in [("feat/filtros", "main"), (long, "main"), ("feat/filtros", long), (long, long)] {
            var state = makeState([list], source: source, target: target)
            state.text = listText
            for (size, theme, isResolved) in [
                (Metrics.window, Theme.light, false), (Metrics.minWindow, .light, false), (Metrics.minWindow, .dark, true),
            ] {
                state.choices = isResolved ? [list.pathBytes: .target] : [:]
                let view = WorktreeConflictView(state: state, theme: theme) { _ in }
                view.frame = CGRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                #expect(view.bounds.contains(view.card.frame))
                let buttons = [view.targetButton, view.sourceButton, view.reviewButton, view.backButton, view.confirmButton]
                    .filter { !$0.isHidden }
                let parts = buttons as [NSView] + [view.path, view.lines] + (isResolved ? [] : [view.instruction])
                for (index, part) in parts.enumerated() {
                    #expect(view.card.bounds.contains(part.frame) && !part.frame.isEmpty, "\(part) in \(size)")
                    for other in parts[(index + 1)...] { #expect(!part.frame.intersects(other.frame), "\(part) and \(other)") }
                }
                for button in buttons {
                    #expect(button.label.naturalWidth <= button.frame.width - view.measures.buttonPadding * 2, "\(button.label.text)")
                }
                guard !isResolved else { continue }
                for (button, name) in [(view.targetButton, target), (view.sourceButton, source)] {
                    #expect(button.label.text.hasPrefix("Usar ") && button.accessibilityLabel() == "Usar " + name)
                    guard name == long else {
                        #expect(button.label.text == "Usar " + name)
                        continue
                    }
                    let ends = button.label.text.dropFirst(5).split(separator: "…", omittingEmptySubsequences: false)
                    #expect(ends.count == 2 && ends.allSatisfy { !$0.isEmpty } && long.hasPrefix(ends[0]) && long.hasSuffix(ends[1]))
                }
            }
            let dialog = DialogView(.resolved(source: source, target: target), theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
            dialog.layoutSubtreeIfNeeded()
            #expect(dialog.title.text.hasPrefix("Integrar em ") && dialog.title.text.hasSuffix("?"))
            #expect(dialog.accessibilityLabel() == "Integrar em \(target)?")
            #expect(dialog.text.text.contains(" → ") && dialog.text.accessibilityValue() as? String == "\(source) para \(target)")
            for label in [dialog.title, dialog.text] { #expect(label.naturalWidth <= label.frame.width, "\(label.text)") }
        }
    }

    @Test func `a card that would start beside the buttons of the window stays below them, and scrolls what does not fit`() throws {
        let scene = Scene()
        let cards: [CardModalView] = [
            WorktreeCompareView(state: WorktreeCompareState(sourceBranch: "a", targetBranch: "main", content: .loading), theme: .light) { _ in },
            WorktreeConflictView(state: makeState([list]), theme: .light) { _ in },
        ]
        // Where the card starts, from the top of the window, and how tall it is.
        for (size, top, height) in [
            (Metrics.window, 70, 640), (Metrics.minWindow, 48, 420), (CGSize(width: 1120, height: 480), 48, 420),
            // There is room for all of it below them.
            (CGSize(width: 640, height: 900), 130, 640), (CGSize(width: 800, height: 600), 48, 528),
        ] as [(CGSize, CGFloat, CGFloat)] {
            scene.window.setContentSize(size)
            for card in cards {
                scene.canvas.show(dialog: card)
                scene.window.layoutIfNeeded()
                let place = card.card.frame
                #expect(place.minY == top && place.height == height, "\(size): \(place)")
                #expect(place.minX < Metrics.Modal.besideWindowButtons && place.maxY <= size.height - card.measures.windowMargin)
                // The title has nothing to go around, and the buttons of the card are in it.
                #expect(card.title.frame.minX == card.measures.margin, "\(size)")
                #expect(card.title.naturalWidth <= card.title.frame.width && card.title.frame.maxX <= card.closeButton.frame.minX)
                #expect(card.card.bounds.contains(card.backButton.frame), "\(size)")
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    let button = try #require(scene.window.standardWindowButton(kind))
                    #expect(!button.convert(button.bounds, to: nil).intersects(card.card.convert(card.card.bounds, to: nil)), "\(size)")
                }
            }
        }
    }

    @Test func `a narrower card stays in the middle, however low the window is`() {
        typealias M = Metrics.Modal
        // In a window of 640, a card of up to 484 starts where the buttons of the window end.
        #expect(M.cardTop(width: 484, inWindow: 640) == 0 && M.cardTop(width: 485, inWindow: 640) == M.belowWindowButtons)
        #expect(M.cardTop(width: 1000, inWindow: 1120) == 48 && M.cardTop(width: 558, inWindow: 1120) == 0)
        let files = LocalFilesView(theme: .light) { _ in }, branches = BranchListView(theme: .light) { _ in }
        let removal = RemovalQuestionView(branch: "feat/a", folder: "~/a", files: [".env"], theme: .light) { _ in }
        for (view, width, isWide) in [(files, 523, true), (branches, 443, false), (removal, 491, true)] as [(WorktreeCardView, CGFloat, Bool)] {
            view.frame = CGRect(origin: .zero, size: Metrics.minWindow)
            view.layoutSubtreeIfNeeded()
            #expect(view.roomHeight(forWidth: width) == (isWide ? 420 : 456), "\(width)")
            let place = view.card.frame
            #expect(place.width == width && place.minY >= (isWide ? 48 : 12) && place.maxY <= 468, "\(place)")
            if !isWide { #expect(abs(place.midY - 240) <= 0.5, "\(place)") }
        }
    }

    @Test func `the card of two versions stays below the buttons of the window, with its title in line with the rest`() {
        let scene = Scene(), card = MarkdownCompareView(.changed, name: "notas.md", theme: .light) { _ in }
        for (size, isLow) in [(Metrics.minWindow, true), (Metrics.window, false)] {
            scene.window.setContentSize(size)
            scene.canvas.show(dialog: card)
            scene.window.layoutIfNeeded()
            let measures = Metrics.Modal.of(windowHeight: size.height)
            #expect(card.title.frame.minX == measures.margin, "\(size)")
            if isLow { #expect(card.card.frame.minY == Metrics.Modal.belowWindowButtons, "\(size)") }
            #expect(card.title.frame.maxX <= card.closeButton.frame.minX)
        }
    }

    @Test func `the theme changes with the window, also while a question is in its place`() async throws {
        let stage = try await Stage(), scene = stage.scene, view = try await stage.resolve()
        scene.esc()
        let dialog = try await scene.dialog("Abortar integração?")
        scene.window.appearance = NSAppearance(named: .darkAqua)
        try #require(await waitUntil { scene.canvas.theme == .dark })
        scene.click(dialog.cancelButton)
        let tokens = Tokens.of(.dark)
        #expect(view.model.theme == .dark && view.path.color == tokens.secondary.ns && view.instruction.color == tokens.secondary.ns)
        let line = try #require(view.lines.table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? CodeLine)
        #expect(line.label.color == tokens.text.ns && line.sign.color == tokens.error.ns)
    }
}
