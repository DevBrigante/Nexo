import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let sourceCommit = String(repeating: "a1", count: 20)
private let targetCommit = String(repeating: "b2", count: 20)
private let home = "/private/tmp"
private let mainTree = Worktree(path: home, branch: "main", commit: targetCommit, isMain: true, isCurrent: true)
private let filters = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sourceCommit)
private let timeout = Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: sourceCommit)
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
private let plan = WorktreeIntegrationPlan(
    project: home, sourcePath: filters.path, sourceBranch: "feat/filtros", targetBranch: "main",
    expectedSourceCommit: sourceCommit, expectedTargetCommit: targetCommit
)
private let merged = IntegrationOutcome.merged(MergeResult(
    sourceBranch: "feat/filtros", targetBranch: "main", commit: sourceCommit, wasFastForward: true
))

/// Stands between a window and the service, and answers the integrations only when the test says so.
private actor IntegrationRelay {
    private(set) var plans: [WorktreeIntegrationPlan] = []
    private var waiting: [(n: Int, channel: Channel)] = []

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body),
                   case .startIntegration(let plan)? = call.request {
                    plans.append(plan)
                    waiting.append((n: call.n, channel: near))
                } else {
                    far.send(frame)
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
private final class Stage {
    let relay = IntegrationRelay()
    /// The folders whose worktrees were read, and the comparisons that were made.
    let readings = Record<String>(), comparisons = Record<WorktreeCompareRequest>()
    let other = Workspace(id: UUID(), folder: "/private/tmp/other")
    let scene: Scene
    private(set) var modal: WorktreeCompareView!

    init() async throws {
        let service = TestService(
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [readings] folder in
                readings.add(folder)
                return folder == home ? .repository([mainTree, filters, timeout], .complete) : .noRepository
            },
            comparer: WorktreeComparer(
                compare: { [comparisons] request in
                    comparisons.add(request)
                    return .diff(diff)
                },
                summary: { _ in .unavailable }
            )
        )
        scene = Scene(
            service: service, noticeDuration: .seconds(60),
            projects: [Workspace(id: Scene.project, folder: home), other],
            connect: { [relay] in try await relay.connect(to: service) }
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
    func integrate() async throws {
        let before = await relay.plans.count
        scene.click(modal.integrateButton)
        try #require(await waitUntil { await self.relay.plans.count == before + 1 })
    }

    /// The question that takes the place of the comparison.
    func question(after outcome: IntegrationOutcome) async throws -> DialogView {
        try await relay.answer(outcome)
        try #require(await waitUntil { self.scene.canvas.dialog != nil })
        return try #require(scene.canvas.dialog)
    }
}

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
        ] as [(WorktreeCompareState.Content, Bool, Bool)] {
            let modal = WorktreeCompareView(
                state: WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: "main", content: content), theme: .light
            ) { _ in }
            #expect(modal.integrateButton.isHidden == !isShown && modal.integrateButton.isEnabled == isEnabled, "\(content)")
            let shown = [modal.integrateButton, modal.revealButton, modal.confirmButton].filter { !$0.isHidden }
            #expect(shown.count == 1, "\(content)")
            #expect(modal.integrateButton.label.font == (isEnabled ? Fonts.panelButton : Fonts.unavailableButton))
            for theme in Theme.allCases {
                modal.apply(theme)
                let tokens = Tokens.of(theme)
                #expect(modal.integrateButton.label.color == (isEnabled ? tokens.primaryButtonText : tokens.secondary).ns)
            }
            for size in [Metrics.window, Metrics.minWindow] {
                modal.frame = CGRect(origin: .zero, size: size)
                modal.layout()
                let button = modal.integrateButton.frame, back = modal.backButton.frame
                #expect(modal.card.bounds.contains(button) && modal.card.bounds.contains(back))
                #expect(button.size == CGSize(width: 183, height: 32) && back.maxX + 13 == button.minX)
                guard size == Metrics.window else { continue }
                #expect(button.offsetBy(dx: modal.card.frame.minX, dy: modal.card.frame.minY).origin == CGPoint(x: 792, y: 607))
            }
        }
    }

    @Test func `a long target keeps the words of the button, and VoiceOver says all of it`() {
        let target = "release/" + String(repeating: "pedidos-", count: 12) + "fim"
        let modal = WorktreeCompareView(
            state: WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: target, content: .diff(diff, selectedIndex: 0)),
            theme: .light
        ) { _ in }
        let label = modal.integrateButton.label
        #expect(label.text.hasPrefix("Integrar em release") && label.text.contains("…") && label.text.hasSuffix("fim"))
        #expect(label.naturalWidth <= Metrics.Diff.actionWidth - Metrics.Dialog.buttonPadding * 2)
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

    // MARK: Late answers

    @Test func `an answer that finds another comparison waits for the canvas`() async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        let second = try await stage.compare(timeout)
        let readingsBefore = stage.readings.all.count
        try await stage.relay.answer(merged)
        // The list is read again in the same turn as the answer.
        try #require(await waitUntil { stage.readings.all.count > readingsBefore })
        #expect(scene.compareModal === second && scene.canvas.notice == nil)
        scene.esc()
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.notice == .merged(request) && scene.canvas.modal == nil)
    }

    @Test(arguments: [merged, .problem(.targetUnfinished), .problem(.targetDirty)])
    func `an answer that finds another project waits for its own`(outcome: IntegrationOutcome) async throws {
        let stage = try await Stage(), scene = stage.scene
        try await stage.integrate()
        await scene.controller.enter(stage.other.id)
        try #require(scene.project.workspace.id == stage.other.id && scene.canvas.modal == nil)
        try await stage.relay.answer(outcome)
        // This comes behind the answer.
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.canvas.modal == nil && scene.canvas.notice == nil)

        await scene.controller.enter(Scene.project)
        try #require(scene.project.workspace.id == Scene.project)
        switch outcome {
        case .merged:
            try #require(await waitUntil { scene.canvas.notice != nil })
            #expect(scene.canvas.notice?.notice == .merged(request))
            // It does not follow the person to the other project.
            await scene.controller.enter(stage.other.id)
            #expect(scene.canvas.notice == nil)
        case .problem(.targetUnfinished):
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.esc()
            // There is no comparison to go back to.
            #expect(scene.canvas.modal == nil)
        default:
            // Everything is as it was, and there is nothing to say.
            _ = try await stage.compare(filters)
            #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        }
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
            .hasConflicts: ("As duas branches mudaram os mesmos trechos.", "Nada foi alterado. Resolva o conflito pelo terminal."),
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
        let name = String(repeating: part, count: 60) + "\u{202E}\nfim"
        try expectWhole(.integrationProblem(.unconfirmed, target: name))
        let changed = DialogContent.branchChanged(name)
        try expectWhole(changed)
        #expect(changed.title.hasPrefix("A branch " + part) && changed.title.hasSuffix("fim mudou") && changed.title.contains("…"))

        let long = WorktreeCompareRequest(project: home, sourcePath: filters.path, sourceBranch: name, targetBranch: name)
        for size in [Metrics.window, Metrics.minWindow] {
            let notice = NoticeView(.merged(long), theme: .light) {}
            notice.place(in: CGRect(origin: .zero, size: size))
            notice.layout()
            #expect(notice.text.naturalWidth <= notice.text.frame.width && notice.frame.width <= size.width)
            #expect(notice.text.text.contains(" integrada em ") && notice.text.text.hasSuffix("."))
        }
    }

    /// Nothing is cut or touches the buttons, in a window of any size.
    private func expectWhole(_ content: DialogContent) throws {
        for size in [Metrics.window, Metrics.minWindow] {
            let dialog = DialogView(content, theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: size)
            dialog.layout()
            #expect(dialog.bounds.contains(dialog.card.frame) && dialog.card.frame.width == 490)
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
