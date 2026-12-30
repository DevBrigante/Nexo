import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// What the comparison modal shows.
struct WorktreeCompareState: Equatable {
    enum Content: Equatable {
        case loading
        case identical(WorktreeDiffHeader)
        case diff(WorktreeDiff, selectedIndex: Int)
        case problem(WorktreeCompareProblem)
    }

    var sourceBranch: String
    var targetBranch: String
    var content: Content
    /// File indices where revealing failed because neither the file nor its worktree folder exists anymore.
    var unavailableRevealIndices: Set<Int> = []
    /// The service is integrating what this shows, and the modal waits for its answer.
    var isIntegrating = false
    /// The service still has an integration of this project, maybe of another comparison.
    var isUnanswered = false

    var diff: WorktreeDiff? {
        if case .diff(let diff, _) = content { diff } else { nil }
    }

    var selectedIndex: Int {
        if case .diff(_, let index) = content { index } else { 0 }
    }

    var selectedFile: DiffFile? {
        guard case .diff(let diff, let index) = content, diff.files.indices.contains(index) else { return nil }
        return diff.files[index]
    }

    /// Single-file binary diff uses the centered layout without the left file list.
    var isSingleBinary: Bool {
        guard let diff, diff.files.count == 1, diff.files[0].kind == .binary else { return false }
        return true
    }

    /// Whether the left `Arquivos` column is displayed.
    var showsFileList: Bool {
        guard let diff, !diff.files.isEmpty else { return false }
        return !isSingleBinary
    }

    /// Whether the inline "Ver arquivo" button is rendered in the multi-file detail pane.
    var showsInlineReveal: Bool {
        guard showsFileList, let file = selectedFile else { return false }
        return (file.kind == .binary || file.kind == .tooLarge) && file.change != .deleted
    }

    /// Whether the problem can be retried directly from the modal.
    var canRetry: Bool {
        guard case .problem(let problem) = content else { return false }
        return problem == .timedOut || problem == .failed
    }

    /// The commits to integrate are the ones of the diff. A single binary file has "Ver arquivo" in the place of the button.
    /// When nobody could tell whether there are changes without a commit, the service looks again.
    var canIntegrate: Bool {
        guard let diff, diff.totalFiles > 0, diff.header.sourceStatus != .dirty else { return false }
        return !isSingleBinary && !isIntegrating && !isUnanswered
    }

    /// Single availability rule for "Ver arquivo" in both single-binary and multi-file layouts.
    func canRevealFile(at index: Int) -> Bool {
        guard let diff, diff.files.indices.contains(index) else { return false }
        guard !unavailableRevealIndices.contains(index) else { return false }
        let file = diff.files[index]
        guard (file.kind == .binary || file.kind == .tooLarge),
              file.change != .deleted,
              file.rawPath == nil else { return false }
        return Self.isSafeRelativePath(file.path)
    }

    /// Whether the selected file can be revealed in Finder (never opened).
    var canRevealSelectedFile: Bool {
        canRevealFile(at: selectedIndex)
    }

    static func isSafeRelativePath(_ relativePath: String) -> Bool {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.utf8.contains(0) else { return false }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }
}

/// Modal card for the comparison of a worktree: loading, diff, identical, binary, and error states. A diff can be integrated.
final class WorktreeCompareView: ComparisonCardView {
    enum Action: Equatable {
        case close
        case retry
        case integrate
        case selectFile(Int)
        case revealFile(Int)
    }

    @Observable
    @MainActor
    final class Model {
        fileprivate(set) var state: WorktreeCompareState
        fileprivate(set) var theme: Theme
        fileprivate(set) var showsFocusRing = false
        fileprivate(set) var isFilesFocused = false
        fileprivate(set) var isInlineRevealFocused = false
        fileprivate(set) var scrollCount = 0
        fileprivate(set) var shape = Metrics.Diff.Shape.regular
        fileprivate(set) var margin = Metrics.Modal.regular.margin
        var onAction: (Action) -> Void

        init(state: WorktreeCompareState, theme: Theme, onAction: @escaping (Action) -> Void) {
            self.state = state
            self.theme = theme
            self.onAction = onAction
        }

        func hideFocusRing() {
            showsFocusRing = false
        }
    }

    let model: Model
    let code: CodeLinesView
    let revealButton: ActionButton
    let integrateButton: ActionButton
    private let hosting: NSHostingView<WorktreeCompareBodyView>
    private let onAction: (Action) -> Void
    /// To VoiceOver.
    var onAnnounce: (String) -> Void = { _ in }

    var state: WorktreeCompareState { model.state }

    init(state: WorktreeCompareState, theme: Theme, onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        let box = Model(state: state, theme: theme) { _ in }
        model = box
        code = CodeLinesView(look: CodeLinesView.changesLook, theme: theme)
        hosting = NSHostingView(rootView: WorktreeCompareBodyView(model: box, code: code))
        revealButton = ActionButton("Ver arquivo", style: .normal, theme: theme)
        integrateButton = ActionButton("Integrar em \(state.targetBranch)", style: .primary, theme: theme)
        integrateButton.setAccessibilityLabel("Integrar em \(state.targetBranch)")
        super.init(title: "Comparar alterações", back: "Fechar", confirm: "Tentar de novo", theme: theme) {
            onAction(.close)
        }
        box.onAction = { [weak self] action in
            self?.clearButtonFocus()
            onAction(action)
        }
        for view in [hosting, revealButton, integrateButton] { card.addSubview(view) }
        confirmButton.onClick = { onAction(.retry) }
        integrateButton.onClick = { onAction(.integrate) }
        revealButton.onClick = { [weak self] in
            guard let self else { return }
            onAction(.revealFile(self.state.selectedIndex))
        }
        showColors()
        show(state)
    }

    func show(_ state: WorktreeCompareState) {
        let hadFiles = model.state.showsFileList
        model.state = state
        code.show(changesOf: state.selectedFile)
        confirmButton.isHidden = !state.canRetry
        setConfirm(isEnabled: state.canRetry)
        let showsFooterReveal = state.isSingleBinary
        revealButton.isHidden = !showsFooterReveal
        revealButton.isEnabled = showsFooterReveal && state.canRevealSelectedFile
        integrateButton.isHidden = showsFooterReveal || state.canRetry
        integrateButton.isEnabled = state.canIntegrate
        backButton.isEnabled = !state.isIntegrating
        closeButton.isEnabled = !state.isIntegrating
        show(state.showsFileList ? state.diff.map { DestinationNote(status: $0.header.sourceStatus, target: state.targetBranch) } : nil)
        if hadFiles && !state.showsFileList {
            model.isFilesFocused = false
        }
        if model.isInlineRevealFocused, !(state.showsInlineReveal && state.canRevealSelectedFile) {
            model.isInlineRevealFocused = false
            if state.showsFileList { model.isFilesFocused = model.showsFocusRing }
        }
        if [revealButton, integrateButton, backButton].contains(where: { hasKeyboard($0) && !$0.acceptsFirstResponder }) {
            takeKeyboard()
        }
        needsLayout = true
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        model.theme = theme
        code.apply(theme)
        revealButton.apply(theme)
        integrateButton.apply(theme)
        showColors()
    }

    private func showColors() { showNoteColor() }

    override func showLetters() {
        for button in [revealButton, integrateButton] { showLetters(of: button) }
    }

    /// Without changes to show, and with nothing on the way.
    private var problem: WorktreeCompareProblem? {
        if case .problem(let problem) = state.content { problem } else { nil }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias D = Metrics.Diff
        measureWindow()
        if model.shape != shape { model.shape = shape }
        if model.margin != measures.margin { model.margin = measures.margin }
        let name = WorktreePresentation.fittingBranch(
            state.targetBranch, between: "Integrar em ", and: "", width: D.actionWidth - measures.buttonPadding * 2,
            font: integrateButton.label.font
        )
        if integrateButton.label.text != name { integrateButton.label.text = name }
        // Only one of them is there at a time.
        let action = [revealButton, confirmButton].first { !$0.isHidden } ?? integrateButton
        let columns = problem.map { placeProblem($0, buttons: [backButton, action]) } ?? placeComparison([backButton, action])
        hosting.frame = body(of: columns)
    }

    /// A card for what went wrong, as tall as what it says.
    private func placeProblem(_ problem: WorktreeCompareProblem, buttons: [ActionButton]) -> CGRect {
        typealias D = Metrics.Diff
        let width = min(D.problemWidth, room.width), textWidth = width - measures.margin * 2
        let text = CenteredText.label(Self.problemCopy(for: problem).subtitle, color: .noFill)
        let lines = D.problemTop + D.smallStateIcon + D.smallStateIconToTitle + D.smallStateTitleHeight
            + D.smallStateTitleToSubtitle + CenteredText.height(of: text, width: textWidth)
        let buttonsTop = shape.columnsTop + lines + D.problemToButtons
        placeCard(CGSize(width: width, height: buttonsTop + measures.buttonHeight + measures.margin))
        placeButtons(buttons, y: buttonsTop)
        return CGRect(x: measures.margin, y: shape.columnsTop, width: textWidth, height: lines)
    }

    // MARK: Keyboard

    enum FocusStop: Equatable {
        case files
        case inlineReveal
        case back
        case reveal
        case integrate
        case confirm
    }

    override var acceptsFirstResponder: Bool { true }

    var focusOrder: [FocusStop] {
        var result: [FocusStop] = []
        if state.showsFileList { result.append(.files) }
        if state.showsInlineReveal, state.canRevealSelectedFile { result.append(.inlineReveal) }
        if backButton.acceptsFirstResponder { result.append(.back) }
        if !revealButton.isHidden, revealButton.acceptsFirstResponder { result.append(.reveal) }
        if !integrateButton.isHidden, integrateButton.acceptsFirstResponder { result.append(.integrate) }
        if !confirmButton.isHidden, confirmButton.acceptsFirstResponder { result.append(.confirm) }
        return result
    }

    override var stops: [NSView] {
        var result: [NSView] = []
        if state.showsFileList { result.append(self) }
        result.append(backButton)
        if !revealButton.isHidden, revealButton.isEnabled { result.append(revealButton) }
        if !integrateButton.isHidden, integrateButton.isEnabled { result.append(integrateButton) }
        if !confirmButton.isHidden, confirmButton.isEnabled { result.append(confirmButton) }
        return result
    }

    override func takeKeyboard() {
        model.showsFocusRing = false
        model.isFilesFocused = false
        model.isInlineRevealFocused = false
        window?.makeFirstResponder(self)
    }

    /// Back from the question about an integration, to the button that asked for it.
    func returnToIntegrate() {
        guard integrateButton.acceptsFirstResponder else { return }
        model.isFilesFocused = false
        model.isInlineRevealFocused = false
        window?.makeFirstResponder(integrateButton)
    }

    override func leaveConfirm() { takeKeyboard() }

    private var currentFocusStop: FocusStop? {
        if hasKeyboard(backButton) { return .back }
        if hasKeyboard(revealButton) { return .reveal }
        if hasKeyboard(integrateButton) { return .integrate }
        if hasKeyboard(confirmButton) { return .confirm }
        if model.isInlineRevealFocused { return .inlineReveal }
        if state.showsFileList, hasKeyboard(self) { return .files }
        return nil
    }

    override func moveFocus(by step: Int) {
        let order = focusOrder
        guard !order.isEmpty else { return }
        let nextIndex: Int
        if let current = currentFocusStop, let index = order.firstIndex(of: current) {
            nextIndex = (index + step + order.count) % order.count
        } else {
            nextIndex = step > 0 ? 0 : order.count - 1
        }
        let target = order[nextIndex]
        model.showsFocusRing = true
        model.isFilesFocused = target == .files
        model.isInlineRevealFocused = target == .inlineReveal
        switch target {
        case .files, .inlineReveal: window?.makeFirstResponder(self)
        case .back: window?.makeFirstResponder(backButton)
        case .reveal: window?.makeFirstResponder(revealButton)
        case .integrate: window?.makeFirstResponder(integrateButton)
        case .confirm: window?.makeFirstResponder(confirmButton)
        }
    }

    override func mouseDown(with event: NSEvent) {
        clearButtonFocus()
        super.mouseDown(with: event)
    }

    private func clearButtonFocus() {
        model.hideFocusRing()
        model.isFilesFocused = false
        model.isInlineRevealFocused = false
        if [backButton, revealButton, integrateButton, confirmButton].contains(where: { hasKeyboard($0) }) {
            window?.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let chars = event.charactersIgnoringModifiers else { return }
        if event.isARepeat, ["\u{1B}", "\r", "\u{03}", " "].contains(chars) { return }
        let buttons: [ActionButton] = [backButton, revealButton, integrateButton, confirmButton]
        switch chars {
        case Direction.down.key:
            moveSelection(by: 1)
        case Direction.up.key:
            moveSelection(by: -1)
        case "\r", "\u{03}", " ":
            if model.isInlineRevealFocused, state.showsInlineReveal, state.canRevealSelectedFile {
                onAction(.revealFile(state.selectedIndex))
            } else if let button = buttons.first(where: { hasKeyboard($0) }), button.isEnabled {
                button.onClick?()
            }
        case "\t":
            moveFocus(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        case "\u{19}":
            moveFocus(by: -1)
        case "\u{1B}":
            onAction(.close)
        default:
            if currentFocusStop == .files { code.scroll(with: chars) }
        }
    }

    /// The arrows are for the list, whatever had the keyboard. The outline goes there with it.
    private func focusFiles() {
        if !hasKeyboard(self) {
            window?.makeFirstResponder(self)
            model.showsFocusRing = true
        }
        model.isInlineRevealFocused = false
        model.isFilesFocused = model.showsFocusRing
    }

    private func moveSelection(by delta: Int) {
        guard case .diff(let diff, let index) = state.content, state.showsFileList, !diff.files.isEmpty else { return }
        focusFiles()
        let next = min(max(index + delta, 0), diff.files.count - 1)
        guard next != index else { return }
        model.scrollCount += 1
        onAction(.selectFile(next))
        onAnnounce(WorktreePresentation.spokenFile(diff.files[next]))
    }

    /// User-facing copy for comparison problems, matching `WorktreeProblems` phrasing.
    static func problemCopy(for problem: WorktreeCompareProblem) -> (title: String, subtitle: String) {
        switch problem {
        case .notRepository:
            ("Repositório indisponível", "Esta pasta não faz parte de um repositório Git.")
        case .sourceMissing:
            ("Worktree não encontrada", "A pasta da worktree não está acessível neste Mac.")
        case .branchMissing:
            ("Branch não encontrada", "A branch de origem ou de destino não existe mais neste repositório.")
        case .sameBranch:
            ("Mesma branch", "Escolha uma worktree diferente da branch de destino para comparar.")
        case .detachedHead:
            ("Sem branch ativa", "Esta worktree está em HEAD destacado e não pode ser comparada.")
        case .unrelatedHistories:
            ("Históricos sem ancestral comum", "As duas branches não compartilham um commit de origem.")
        case .needsPrograms:
            ("Programas do repositório desativados", "Este repositório exige filtros ou drivers externos. Compare pelo terminal.")
        case .conditionalSettings:
            ("Configuração condicional", "A configuração do repositório varia conforme a pasta. Compare pelo terminal.")
        case .partialClone:
            ("Clone parcial", "Faltam objetos do repositório neste Mac. Compare pelo terminal.")
        case .noAccess:
            ("Sem acesso à pasta", "O macOS recusou a leitura dos arquivos deste repositório.")
        case .timedOut:
            ("A comparação demorou demais", "Tente novamente ou confira o repositório no terminal.")
        case .failed:
            ("Não foi possível comparar", "Não foi possível ler as alterações da worktree agora.")
        }
    }
}

private struct WorktreeCompareBodyView: View {
    private typealias D = Metrics.Diff
    let model: WorktreeCompareView.Model
    let code: CodeLinesView

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var state: WorktreeCompareState { model.state }

    var body: some View {
        ComparisonBody(
            source: state.sourceBranch, target: state.targetBranch,
            summary: state.showsFileList ? state.diff.map { summary(of: $0) } : nil, shape: model.shape,
            margin: model.margin, tokens: tokens
        ) { contentArea }
    }

    private func summary(of diff: WorktreeDiff) -> ComparisonSummary {
        ComparisonSummary(
            pieces: [
                .init(text: "+\(diff.addedLines)", font: Fonts.worktreeCounts, color: tokens.success),
                .init(
                    text: "\(WorktreePresentation.minusSign)\(diff.removedLines)", font: Fonts.worktreeCounts, color: tokens.error
                ),
                .init(text: WorktreePresentation.modalFiles(diff.totalFiles), font: Fonts.body, color: tokens.secondary),
            ],
            spoken: WorktreePresentation.spokenModalSummary(
                added: diff.addedLines, removed: diff.removedLines, files: diff.totalFiles
            )
        )
    }

    @ViewBuilder
    private var contentArea: some View {
        switch state.content {
        case .loading:
            CenteredState(
                mark: .icon(.clock),
                title: "Comparando com \(state.targetBranch)…",
                subtitle: "Lendo as alterações da worktree.", room: .card(model.shape), tokens: tokens
            ) {
                IndeterminateBar(tokens: tokens, maxWidth: D.progressWidth)
                    .padding(.top, D.stateSubtitleToBar)
            }
        case .identical(let header):
            CenteredState(
                mark: .icon(.check),
                title: "A mesma versão nas duas branches",
                subtitle: "Não há alterações para integrar.", room: .card(model.shape), tokens: tokens
            ) {
                sourceStatusNote(header.sourceStatus)
            }
        case .diff(let diff, let selectedIndex):
            if state.isSingleBinary, let file = diff.files.first {
                if model.shape == .compact {
                    binaryState(file, of: diff, isInWell: true)
                        .padding(.horizontal, D.codeTextInset)
                        .surface(.field, radius: D.codeRadius, theme: tokens.theme)
                } else {
                    binaryState(file, of: diff, isInWell: false)
                }
            } else {
                splitDiff(diff, selectedIndex: selectedIndex)
            }
        case .problem(let problem):
            let copy = WorktreeCompareView.problemCopy(for: problem)
            CenteredState(mark: .warning, title: copy.title, subtitle: copy.subtitle, room: .smallCard, tokens: tokens) {
                EmptyView()
            }
        }
    }

    private func binaryState(_ file: DiffFile, of diff: WorktreeDiff, isInWell: Bool) -> some View {
        CenteredState(
            mark: .file,
            title: WorktreePresentation.binaryTitle(path: file.path, oldBytes: file.oldBytes, newBytes: file.newBytes),
            subtitle: "A comparação em texto não está disponível.", room: isInWell ? .pane : .card(model.shape), tokens: tokens
        ) {
            sourceStatusNote(diff.header.sourceStatus)
        }
    }

    @ViewBuilder
    private func sourceStatusNote(_ status: WorktreeDiffHeader.SourceStatus) -> some View {
        switch status {
        case .clean:
            EmptyView()
        case .dirty:
            statusNote("Alterações sem commit na worktree não aparecem na comparação.")
        case .unknown:
            statusNote("Não foi possível conferir alterações sem commit.")
        }
    }

    private func statusNote(_ text: String) -> some View {
        Text(text)
            .font(Fonts.worktreeLabel(.regular).swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
            .multilineTextAlignment(.center)
            .padding(.top, D.stateSubtitleToNote)
    }

    private func splitDiff(_ diff: WorktreeDiff, selectedIndex: Int) -> some View {
        ComparisonColumns(shape: model.shape, tokens: tokens) {
            FileColumn(
                rows: diff.files.map { FileColumn.Row(path: $0.path, spoken: WorktreePresentation.spokenFile($0)) },
                total: diff.totalFiles, selectedIndex: selectedIndex,
                showsFocus: model.showsFocusRing && model.isFilesFocused, scrollCount: model.scrollCount,
                shape: model.shape, tokens: tokens
            ) { index in
                model.hideFocusRing()
                model.onAction(.selectFile(index))
            }
        } detail: {
            DiffPane(
                file: diff.files.indices.contains(selectedIndex) ? diff.files[selectedIndex] : nil, code: code,
                reveal: DiffPane.Reveal(
                    isAvailable: state.canRevealFile(at: selectedIndex),
                    showsFocus: model.showsFocusRing && model.isInlineRevealFocused
                ) {
                    model.hideFocusRing()
                    model.onAction(.revealFile(selectedIndex))
                },
                shape: model.shape, tokens: tokens
            )
        }
    }
}
