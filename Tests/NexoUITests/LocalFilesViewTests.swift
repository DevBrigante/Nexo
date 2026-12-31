import AppKit
import Foundation
@testable import NexoProtocol
@testable import NexoUI
import NexoTestSupport
import Testing

private func file(_ path: String, _ size: Int = 1) -> LocalFile { LocalFile(id: UUID(), path: path, size: size) }

private func state(_ files: [LocalFile], hasProtected: Bool = true, hasIgnored: Bool = true) -> LocalFilesState {
    LocalFilesState(source: "main", target: "feat/exportar", content: .files(LocalFilesPreview(
        ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "feat/exportar", files: files, hasProtected: hasProtected,
        hasIgnored: hasIgnored
    )))
}

/// What the list says, before anything is drawn.
@Suite struct LocalFilesStateTests {
    @Test func `the count is of the files that may go`() {
        let files = [file("a"), file("b"), file("filme.mov", LocalFilesPreview.fileLimit + 1)]
        var state = state(files)
        #expect(state.picked.isEmpty && state.footer == .count("0 de 2 arquivos selecionados") && state.isReady)
        for file in files { state.toggle(file.id) }
        #expect(state.picked == [files[0].id, files[1].id] && state.footer == .count("2 de 2 arquivos selecionados"))
        #expect(state.spoken(files[2]) == "filme.mov, Maior que 50 MB" && state.spoken(files[0]) == "a, marcado")
        state.toggle(files[0].id)
        // One of another list changes nothing.
        state.toggle(UUID())
        #expect(state.picked == [files[1].id] && state.spoken(files[0]) == "a, desmarcado")
    }

    @Test func `more than the service takes cannot be asked for`() {
        let limit = LocalFilesProblem.selectionTooLarge.text
        #expect(limit == "Escolha até 500 arquivos e 500 MB no total.")
        let big = (0..<11).map { file("\($0)", LocalFilesPreview.fileLimit) }
        var heavy = state(big)
        for file in big.dropLast() { heavy.toggle(file.id) }
        #expect(heavy.isReady && heavy.footer == .count("10 de 11 arquivos selecionados"))
        heavy.toggle(big[10].id)
        #expect(!heavy.isReady && heavy.footer == .warning(limit))

        let small = (0...LocalFilesPreview.selectionLimit).map { file("\($0)") }
        var many = state(small)
        many.picked = Set(small.dropLast().map(\.id))
        #expect(many.isReady)
        many.toggle(small[small.count - 1].id)
        #expect(!many.isReady && many.footer == .warning(limit))
    }

    @Test func `what was left out is told without names, and only when there was something`() {
        let texts = ["Credenciais, variáveis de ambiente e caches", "Outros arquivos ignorados pelo Git"]
        #expect(state([]).excluded == texts && state([]).message == "Não há alterações disponíveis para copiar.")
        #expect(state([], hasProtected: false).excluded == [texts[1]] && state([], hasIgnored: false).excluded == [texts[0]])
        #expect(state([], hasProtected: false, hasIgnored: false).excluded.isEmpty)
        #expect(state([]).isReady && state([]).footer == nil)
    }

    @Test func `the cause stays until something is chosen`() {
        let files = [file("a")]
        var state = state(files)
        state.notice = LocalFilesProblem.reviewRequired.text
        #expect(state.footer == .warning("A seleção precisa ser revista. Confira os arquivos novamente."))
        state.toggle(files[0].id)
        #expect(state.footer == .count("1 de 1 arquivo selecionado"))
    }

    @Test func `a name goes on the screen without what would hide or turn its letters`() {
        #expect(LocalFilesState.name(of: file("a\u{202E}b\n\u{1B}c.swift")) == CleanName.withoutControls("a\u{202E}b\n\u{1B}c.swift"))
        #expect(!LocalFilesState.name(of: file("a\u{202E}b\nc")).unicodeScalars.contains { ["\u{202E}", "\n"].contains($0) })
    }

    @Test func `the choice of a draft is for its plan, and the service takes it once`() throws {
        var draft = WorktreeDraft(project: "/casa/nexo", home: "/casa", base: .branch("main"))
        draft.rename(to: "feat/a")
        let files = [file("a"), file("b"), file("c")]
        guard case .files(let preview) = state(files).content else { throw NexoError.invalidResponse }
        let list = LocalFilesChoice.List(plan: try #require(draft.newPlan), preview: preview)
        #expect(!draft.needsFilesReview)
        draft.files = LocalFilesChoice(list, picked: [files[2].id, files[0].id])
        // As they are listed, whatever the order they were chosen in.
        #expect(draft.files?.ids == [files[0].id, files[2].id] && !draft.needsFilesReview)
        draft.rename(to: "feat/b")
        #expect(draft.needsFilesReview)
        draft.rename(to: "feat/a")
        #expect(!draft.needsFilesReview)
        draft.base = .branch("outra")
        #expect(draft.needsFilesReview)
        draft.base = .branch("main")
        draft.files?.forget()
        #expect(draft.needsFilesReview && draft.files?.ids.isEmpty == true)
    }

    // MARK: What went wrong

    @Test(arguments: [
        (.checking, .other, .reviewRequired, "A seleção precisa ser revista. Confira os arquivos novamente."),
        (.checking, .other, .operationUnderway, "Conclua a operação do Git e resolva os conflitos antes de copiar."),
        (.checking, .other, .fileTooLarge, "Escolha até 500 arquivos e 500 MB no total."),
        (.checking, .tooSlow, nil, "A leitura demorou demais. Tente novamente."),
        (.checking, .denied, nil, "Não foi possível iniciar a cópia. Revise a seleção."),
        (.checking, .folderInvalid, nil, "Escolha uma pasta vazia ou um caminho novo."),
        // These are told as of a worktree without files.
        (.checking, .gitBusy, nil, nil), (.checking, .branchExists, nil, nil), (.checking, .folderOccupied, nil, nil),
        (.creating, .denied, nil, nil),
    ] as [(LocalFilesOutcome.Phase, WorktreeProblem, LocalFilesProblem?, String?)])
    func `when nothing was written the person chooses again`(
        phase: LocalFilesOutcome.Phase, problem: WorktreeProblem, files: LocalFilesProblem?, text: String?
    ) {
        let answer = LocalFilesOutcome(.failed(problem, leavesWorktree: false), phase: phase, problem: files)
        #expect(CopyFailure(answer) == text.map(CopyFailure.refused))
    }

    @MainActor
    @Test func `when something was written the question says what is known of it`() {
        func content(
            _ phase: LocalFilesOutcome.Phase, _ problem: WorktreeProblem, _ files: LocalFilesProblem? = nil
        ) -> DialogContent? {
            CopyFailure(LocalFilesOutcome(.failed(problem, leavesWorktree: true), phase: phase, problem: files))?.question
        }
        let check = "Confira a pasta parcial antes de tentar novamente."
        for (content, secondary) in [
            (content(.copying, .other), check), (content(.creating, .other), check),
            (content(.copying, .other, .reviewRequired), "A seleção precisa ser revista. " + check),
            (content(.copying, .other, .unsafeIndex), "Não foi possível conferir os arquivos com segurança. " + check),
            (content(.copying, .tooSlow), "A cópia demorou demais. " + check),
            (content(.copying, .denied), "O macOS recusou a alteração da pasta de destino. " + check),
        ] {
            #expect(content?.title == "Cópia interrompida" && content?.text == "A cópia não terminou. A origem foi preservada.")
            #expect(content?.secondary == secondary && content?.buttons.map(\.title) == ["Voltar", "Rever arquivos"])
        }
        #expect(content(.unlocking, .other)?.text == "Não foi possível concluir a criação.")
        #expect(CopyFailure.unknown.question?.buttons.map(\.title) == ["Voltar"])
        // A full disk has a question of its own, with or without files.
        #expect(content(.copying, .noSpace) == nil && content(.creating, .noSpace) == nil)
        let made = Worktree(path: "/a", branch: "a", commit: String(repeating: "0a", count: 20))
        #expect(CopyFailure(LocalFilesOutcome(.created(made), phase: .unlocking)) == nil)
    }
}

/// The list on the screen, without a service.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LocalFilesViewTests {
    private final class Heard {
        var actions: [LocalFilesView.Action] = []
        var texts: [String] = []
    }

    /// Does what `WorktreeCreator` does with a toggle, and nothing else.
    private func show(_ state: LocalFilesState, in scene: Scene) -> (LocalFilesView, Heard) {
        let heard = Heard()
        weak var shown: LocalFilesView?
        let view = LocalFilesView(theme: .light) { action in
            heard.actions.append(action)
            guard case .toggle(let id) = action, let shown else { return }
            var state = shown.state
            state.toggle(id)
            shown.show(state)
        }
        shown = view
        view.onAnnounce = { heard.texts.append($0) }
        view.show(state)
        scene.canvas.show(dialog: view)
        scene.window.layoutIfNeeded()
        return (view, heard)
    }

    @Test func `the arrows go through the files, and Space chooses`() {
        let scene = Scene(), files = [file("a"), file("b", LocalFilesPreview.fileLimit + 1), file("c")]
        let (view, heard) = show(state(files), in: scene)
        func press(_ key: Int) { scene.key(String(UnicodeScalar(key)!), [.function, .numericPad]) }
        #expect(scene.window.firstResponder === view && view.model.hasKeyboard && view.model.focused == files[0].id)
        press(NSUpArrowFunctionKey)
        #expect(heard.texts.isEmpty)
        press(NSDownArrowFunctionKey)
        #expect(view.model.focused == files[1].id && heard.texts == ["b, Maior que 50 MB"])
        scene.key(" ")
        #expect(view.state.picked.isEmpty && heard.actions.isEmpty)
        for _ in 0..<3 { press(NSDownArrowFunctionKey) }
        #expect(view.model.focused == files[2].id && heard.texts.last == "c, desmarcado" && heard.texts.count == 2)
        scene.key(" ")
        #expect(view.state.picked == [files[2].id] && heard.texts.last == "c, marcado. 1 de 2 arquivos selecionados")

        for next in [view.backButton, view.confirmButton, view] as [NSView] {
            scene.key("\t", code: 48)
            #expect(scene.window.firstResponder === next && view.model.hasKeyboard == (next === view))
        }
        // The arrows are of the list, and not of its buttons.
        scene.window.makeFirstResponder(view.backButton)
        press(NSUpArrowFunctionKey)
        #expect(view.model.focused == files[2].id)
        scene.esc()
        #expect(heard.actions == [.toggle(files[2].id), .back])
    }

    @Test func `the ring shows only after Tab, and a click takes it away`() {
        let scene = Scene(), files = [file("a"), file("b")]
        let (view, _) = show(state(files), in: scene)
        #expect(view.model.hasKeyboard && view.model.focused == files[0].id)
        #expect(!view.model.showsRing && !view.model.isMarked(files[0].id))
        // The arrows mark the row as in the panels, or nobody would see where Space goes.
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad])
        #expect(!view.model.showsRing && view.model.isMarked(files[1].id) && !view.model.isMarked(files[0].id))
        for _ in 0..<3 { scene.key("\t", code: 48) }
        #expect(scene.window.firstResponder === view && view.model.showsRing && !view.model.isMarked(files[1].id))
        view.model.onToggle(files[0].id)
        #expect(view.model.hasKeyboard && !view.model.showsRing && !view.model.isMarked(files[0].id))
        #expect(view.state.picked == [files[0].id])
    }

    @Test func `held down, the arrows and Tab go on, and Return asks only once`() throws {
        let scene = Scene(), files = [file("a"), file("b"), file("c")]
        var (view, heard) = show(state(files), in: scene)
        for _ in 0..<2 {
            scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], isRepeat: true)
        }
        #expect(view.model.focused == files[2].id)
        for next in [view.backButton, view.confirmButton, view] as [NSView] {
            scene.key("\t", code: 48, isRepeat: true)
            #expect(scene.window.firstResponder === next)
        }
        let failed = LocalFilesState(source: "main", target: "a", content: .failed("a", canRetry: true))
        (view, heard) = show(failed, in: scene)
        for key in ["\r", "\u{03}", " "] {
            for isRepeat in [true, false] {
                view.keyDown(with: try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: scene.window.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: 0
                )))
            }
        }
        #expect(heard.actions == [.retry, .retry, .retry])
    }

    @Test(arguments: [
        .files(LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "a", files: [], hasProtected: true, hasIgnored: true
        )),
        .loading, .failed("a", canRetry: false),
    ] as [LocalFilesState.Content])
    func `Tab skips a list with nothing to choose`(content: LocalFilesState.Content) {
        let scene = Scene()
        let (view, heard) = show(LocalFilesState(source: "main", target: "a", content: content), in: scene)
        #expect(scene.window.firstResponder === view)
        let buttons = [view.backButton, view.confirmButton].filter(\.isEnabled)
        for next in buttons + buttons {
            scene.key("\t", code: 48)
            #expect(scene.window.firstResponder === next)
        }
        // Also backwards, and from where it opened.
        scene.window.makeFirstResponder(view)
        for next in (buttons + buttons).reversed() {
            scene.key("\u{19}", code: 48)
            #expect(scene.window.firstResponder === next)
        }
        scene.esc()
        scene.window.makeFirstResponder(view)
        scene.esc()
        #expect(heard.actions == [.back, .back])

        // With "Tentar de novo", or with files, there is something to get to.
        view.show(LocalFilesState(source: "main", target: "a", content: .failed("a", canRetry: true)))
        scene.window.makeFirstResponder(view.backButton)
        scene.key("\u{19}", code: 48)
        #expect(scene.window.firstResponder === view && view.model.showsRing)
    }

    @Test(arguments: Theme.allCases)
    func `the ring stays apart from a box that is as blue as it is`(theme: Theme) async throws {
        let scene = Scene(), (view, _) = show(state([file("a"), file("b")]), in: scene), blue = Tokens.of(theme).accent
        view.apply(theme)
        scene.key(" ")
        for _ in 0..<3 { scene.key("\t", code: 48) }
        #expect(view.model.showsRing && view.state.picked == [view.state.files[0].id])
        scene.window.layoutIfNeeded()
        typealias L = Metrics.LocalFiles
        let side = Metrics.CheckBox.rowSide
        let box = scene.canvas.convert(CGRect(x: L.boxX, y: (L.row - side) / 2, width: side, height: side), from: view.hosting)
        // Going away from the left side of the box: the gap, the ring and the card.
        func isBlue(_ distance: Int) throws -> Bool {
            try scene.screenshot().color(Int(box.minX) - distance, Int(box.midY)).isClose(blue)
        }
        try #require(await waitUntil { (try? isBlue(2)) == true })
        #expect(try !isBlue(1) && isBlue(3) && !isBlue(4))
    }

    @Test func `a folder that is gone opens nothing in its place`() async throws {
        let folder = TestFolder.new()
        var opened: [URL] = []
        await WindowEnvironment.reveal(folder.path) { opened.append($0) }
        #expect(opened.isEmpty)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await WindowEnvironment.reveal(folder.path) { opened.append($0) }
        #expect(opened.map(\.path) == [folder.path])
    }

    @Test func `a button that goes away gives the keyboard to the list`() {
        let scene = Scene(), (view, _) = show(state([file("a")]), in: scene)
        scene.window.makeFirstResponder(view.confirmButton)
        view.show(LocalFilesState(source: "main", target: "a", content: .loading))
        #expect(!view.confirmButton.isEnabled && scene.window.firstResponder === view)
        #expect(view.model.focused == nil && view.excludedTitle.isHidden && view.line.isHidden && view.footer.isHidden)
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `everything fits, and the files keep some room`(size: CGSize) {
        let scene = Scene()
        scene.window.setContentSize(size)
        let files = (0..<40).map { file("Sources/\($0).swift") }
        for state in [state(files), state(files, hasProtected: false, hasIgnored: false), state(files, hasProtected: false)] {
            let (view, _) = show(state, in: scene)
            #expect(scene.canvas.bounds.insetBy(dx: 0, dy: 8).contains(view.card.frame))
            let shown = [view.title, view.route, view.hosting, view.excludedTitle, view.footer, view.confirmButton] as [NSView]
            let parts = shown.filter { !$0.isHidden }
            for (above, below) in zip(parts, parts.dropFirst()) {
                #expect(above.frame.maxY <= below.frame.minY, "\(above.frame), \(below.frame)")
            }
            #expect(parts.allSatisfy { view.card.bounds.contains($0.frame) })
            for label in view.excluded where !label.isHidden {
                #expect(label.frame.minY >= view.excludedTitle.frame.maxY && label.frame.maxY <= view.footer.frame.minY)
            }
            // At least one whole file.
            #expect(view.hosting.frame.height >= Metrics.LocalFiles.row, "\(view.hosting.frame)")
        }
    }

    @Test func `in a low window the cards are narrower`() {
        let files = LocalFilesView(theme: .light) { _ in }, branches = BranchListView(theme: .light) { _ in }
        let removal = RemovalQuestionView(branch: "feat/a", folder: "~/a", files: [".env"], theme: .light) { _ in }
        for (view, low, regular) in [
            (files, 523, 575), (branches, 443, 487), (removal, 491, 540),
        ] as [(WorktreeCardView, CGFloat, CGFloat)] {
            for (size, width) in [(Metrics.minWindow, low), (Metrics.window, regular)] {
                view.frame = CGRect(origin: .zero, size: size)
                view.layoutSubtreeIfNeeded()
                #expect(view.card.frame.width == width && view.bounds.contains(view.card.frame))
            }
        }
    }

    @Test func `long names of both branches leave something of each`() {
        let scene = Scene(), long = "feat/" + String(repeating: "exportar-", count: 20)
        var state = state([file("a")])
        state.source = long
        state.target = long
        let (view, _) = show(state, in: scene)
        let sides = view.route.text.components(separatedBy: "   →   ")
        #expect(sides.count == 2 && sides.allSatisfy { $0.hasPrefix("feat/") && $0.contains("…") })
        #expect(view.route.naturalWidth <= Metrics.LocalFiles.width)
        #expect(view.route.accessibilityValue() as? String == "De \(long) para \(long)")
    }

    @Test(arguments: Theme.allCases)
    func `the count and the cause have the colors of the theme`(theme: Theme) {
        let scene = Scene(), tokens = Tokens.of(theme)
        var (view, _) = show(state([file("a")]), in: scene)
        view.apply(theme)
        #expect(view.footer.color == tokens.blue.ns && view.route.color == tokens.secondary.ns)
        #expect(view.excludedTitle.color == tokens.text.ns && view.model.theme == theme)
        var refused = view.state
        refused.notice = "a"
        (view, _) = show(refused, in: scene)
        view.apply(theme)
        #expect(view.footer.color == tokens.warning.ns)
    }
}
