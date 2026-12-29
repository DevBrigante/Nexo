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
final class WorktreeCompareView: CardModalView {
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
    let revealButton: ActionButton
    let integrateButton: ActionButton
    private let bottomLine = LineView()
    private let hosting: NSHostingView<WorktreeCompareBodyView>
    private let onAction: (Action) -> Void
    /// To VoiceOver.
    var onAnnounce: (String) -> Void = { _ in }

    var state: WorktreeCompareState { model.state }

    init(state: WorktreeCompareState, theme: Theme, onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        let box = Model(state: state, theme: theme) { _ in }
        model = box
        hosting = NSHostingView(rootView: WorktreeCompareBodyView(model: box))
        revealButton = ActionButton("Ver arquivo", style: .normal, theme: theme)
        revealButton.label.font = Fonts.panelButton
        // With the wider of its two fonts, so that the name stays the same when the button becomes available.
        integrateButton = ActionButton(WorktreePresentation.fittingBranch(
            state.targetBranch, between: "Integrar em ", and: "",
            width: Metrics.Diff.actionWidth - Metrics.Dialog.buttonPadding * 2, font: Fonts.unavailableButton
        ), style: .primary, theme: theme)
        integrateButton.setAccessibilityLabel("Integrar em \(state.targetBranch)")
        super.init(title: "Comparar alterações", back: "Fechar", confirm: "Tentar de novo", theme: theme) {
            onAction(.close)
        }
        box.onAction = { [weak self] action in
            self?.clearButtonFocus()
            onAction(action)
        }
        for view in [hosting, bottomLine, revealButton, integrateButton] { card.addSubview(view) }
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
        confirmButton.isHidden = !state.canRetry
        setConfirm(isEnabled: state.canRetry)
        let showsFooterReveal = state.isSingleBinary
        revealButton.isHidden = !showsFooterReveal
        revealButton.isEnabled = showsFooterReveal && state.canRevealSelectedFile
        integrateButton.isHidden = showsFooterReveal || state.canRetry
        integrateButton.isEnabled = state.canIntegrate
        backButton.isEnabled = !state.isIntegrating
        closeButton.isEnabled = !state.isIntegrating
        for button in [revealButton, integrateButton, backButton] {
            button.label.font = button.isEnabled ? Fonts.panelButton : Fonts.unavailableButton
        }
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
        revealButton.apply(theme)
        integrateButton.apply(theme)
        showColors()
    }

    private func showColors() {
        bottomLine.color = tokens.frameBorder.ns
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias D = Metrics.Diff
        typealias M = Metrics.Dialog
        let width = min(D.size.width, max(0, bounds.width - D.margin * 2))
        let height = min(D.size.height, max(0, bounds.height - D.margin * 2))
        placeCard(CGSize(width: width, height: height), aboveMiddle: D.aboveMiddle, titleX: D.titleX)

        let bodyTop = M.header + Metrics.border
        let lineY = max(bodyTop, height - D.bottomDividerFromBottom)
        hosting.frame = CGRect(x: 0, y: bodyTop, width: width, height: max(0, lineY - bodyTop))
        bottomLine.frame = CGRect(
            x: D.sectionLineX, y: lineY, width: max(0, width - D.sectionLineX - D.sectionLineRight), height: Metrics.border
        )

        let buttonY = height - D.buttonsBottom - M.buttonHeight
        let rightX = width - D.buttonsRight - D.actionWidth
        // Only one of them is there at a time.
        for rightButton in [revealButton, integrateButton, confirmButton] {
            rightButton.frame = CGRect(x: rightX, y: buttonY, width: D.actionWidth, height: M.buttonHeight)
        }
        backButton.frame = CGRect(
            x: rightX - D.buttonSpacing - D.closeWidth, y: buttonY, width: D.closeWidth, height: M.buttonHeight
        )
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
            break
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

/// SwiftUI supplies the available width. TextLabel places the baseline inside the design's line box.
private struct DiffLabel: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: ColorValue
    let height: CGFloat
    var centered = false
    var truncation: NSLineBreakMode = .byTruncatingMiddle

    final class Box: NSView {
        let label: TextLabel

        init(_ label: TextLabel) {
            self.label = label
            super.init(frame: .zero)
            addSubview(label)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            label.place(x: 0, midY: bounds.midY, width: bounds.width, isExact: true)
        }
    }

    func makeNSView(context: Context) -> Box {
        Box(TextLabel(text, font: font, color: color.ns, centered: centered, truncation: truncation))
    }

    func updateNSView(_ box: Box, context: Context) {
        box.label.text = text
        box.label.color = color.ns
        box.needsLayout = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView box: Box, context: Context) -> CGSize? {
        let width = box.label.naturalWidth
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }
}

/// `DestinationNote` in the width there is, in one line or two.
private struct DestinationNoteLabel: NSViewRepresentable {
    let note: DestinationNote
    let color: ColorValue

    final class Box: NSView {
        var note: DestinationNote { didSet { needsLayout = true } }
        let lines: [TextLabel]

        init(_ note: DestinationNote, color: NSColor) {
            self.note = note
            lines = (0..<2).map { _ in TextLabel(font: Fonts.secondaryText, color: color) }
            super.init(frame: .zero)
            lines.forEach(addSubview)
            // The first one says it all.
            lines[1].setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            let height = Metrics.Diff.noteHeight, texts = note.lines(width: bounds.width, font: Fonts.secondaryText)
            lines[0].accessibleText = note.whole
            for (index, label) in lines.enumerated() {
                label.isHidden = index >= texts.count
                label.text = index < texts.count ? texts[index] : ""
                label.place(x: 0, midY: height / 2 + height * CGFloat(index), width: bounds.width, isExact: true)
            }
        }
    }

    func makeNSView(context: Context) -> Box { Box(note, color: color.ns) }

    func updateNSView(_ box: Box, context: Context) {
        box.note = note
        box.lines.forEach { $0.color = color.ns }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView box: Box, context: Context) -> CGSize? {
        // Without a width to fit in, all of it in one line.
        let whole = TextLabel(note.whole, font: Fonts.secondaryText, color: color.ns).naturalWidth
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? whole
        return CGSize(width: width, height: Metrics.Diff.noteHeight * CGFloat(box.lines.count))
    }
}

private struct WorktreeCompareBodyView: View {
    private typealias D = Metrics.Diff
    let model: WorktreeCompareView.Model

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var state: WorktreeCompareState { model.state }

    var body: some View {
        VStack(spacing: 0) {
            branchHeader
            PanelDivider(color: tokens.frameBorder)
                .padding(.leading, D.sectionLineX)
                .padding(.trailing, D.sectionLineRight)
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tokens.dialogBackground.swiftUI)
    }

    private var branchHeader: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                DiffLabel(text: state.sourceBranch, font: Fonts.diffBranches, color: tokens.text, height: D.branchArrow)
                SwiftUIIcon(icon: .arrow, size: D.branchArrow, color: tokens.secondary)
                    .padding(.leading, D.branchArrowGap)
                    .padding(.trailing, D.targetGap)
                DiffLabel(text: state.targetBranch, font: Fonts.diffBranches, color: tokens.text, height: D.branchArrow)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(state.sourceBranch) para \(state.targetBranch)")

            Spacer(minLength: D.summaryGap)

            if state.showsFileList, let diff = state.diff {
                DiffLabel(
                    text: WorktreePresentation.modalSummary(
                        added: diff.addedLines, removed: diff.removedLines, files: diff.totalFiles
                    ),
                    font: Fonts.diffSummary, color: tokens.success, height: D.branchArrow
                )
                .frame(minWidth: D.summaryWidth, alignment: .leading)
                .fixedSize()
                .accessibilityLabel(WorktreePresentation.spokenModalSummary(
                    added: diff.addedLines, removed: diff.removedLines, files: diff.totalFiles
                ))
            }
        }
        .padding(.leading, D.branchX)
        .padding(.trailing, D.summaryRight)
        .padding(.top, D.branchMidY - Metrics.Dialog.header - Metrics.border - D.branchArrow / 2)
        .frame(height: D.branchBarHeight, alignment: .top)
    }

    @ViewBuilder
    private var contentArea: some View {
        switch state.content {
        case .loading:
            centeredState(
                icon: .clock,
                title: "Comparando com \(state.targetBranch)…",
                subtitle: "Lendo as alterações da worktree."
            ) {
                IndeterminateBar(tokens: tokens, maxWidth: D.progressWidth)
                    .offset(x: D.progressOffset)
                    .padding(.top, D.stateSubtitleToBar)
            }
        case .identical(let header):
            centeredState(
                icon: .check,
                title: "A mesma versão nas duas branches",
                subtitle: "Não há alterações para integrar."
            ) {
                sourceStatusNote(header.sourceStatus)
            }
        case .diff(let diff, let selectedIndex):
            if state.isSingleBinary, let file = diff.files.first {
                centeredState(
                    icon: .folder,
                    title: WorktreePresentation.binaryTitle(
                        path: file.path, oldBytes: file.oldBytes, newBytes: file.newBytes
                    ),
                    subtitle: "A comparação em texto não está disponível."
                ) {
                    sourceStatusNote(diff.header.sourceStatus)
                }
            } else {
                splitDiff(diff, selectedIndex: selectedIndex)
            }
        case .problem(let problem):
            let copy = WorktreeCompareView.problemCopy(for: problem)
            centeredState(icon: .folder, title: copy.title, subtitle: copy.subtitle) {
                EmptyView()
            }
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
            .font(Fonts.secondaryText.swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
            .multilineTextAlignment(.center)
            .padding(.top, D.stateSubtitleToNote)
    }

    private func centeredState<Extra: View>(
        icon: Icon, title: String, subtitle: String, @ViewBuilder extra: @escaping () -> Extra
    ) -> some View {
        GeometryReader { proxy in
            let fullHeight = D.size.height - D.bottomDividerFromBottom - D.topDividerY - Metrics.border
            let top = max(0, D.stateTop - (fullHeight - proxy.size.height) / 2)
            VStack(spacing: 0) {
                SwiftUIIcon(icon: icon, size: D.stateIcon, color: tokens.secondary)
                    .offset(x: D.stateIconOffset)
                DiffLabel(
                    text: title, font: Fonts.diffStateTitle, color: tokens.text,
                    height: D.stateTitleHeight, centered: true
                )
                .padding(.top, D.stateIconToTitle)
                DiffLabel(
                    text: subtitle, font: Fonts.secondaryText, color: tokens.secondary,
                    height: D.stateSubtitleHeight, centered: true
                )
                .padding(.top, D.stateTitleToSubtitle)
                extra()
            }
            .frame(maxWidth: .infinity)
            .padding(.leading, D.sectionLineX)
            .padding(.trailing, D.sectionLineRight)
            .padding(.top, top)
        }
    }

    private func splitDiff(_ diff: WorktreeDiff, selectedIndex: Int) -> some View {
        GeometryReader { proxy in
            let sidebarWidth = min(D.sidebarWidth, max(D.minSidebarWidth, proxy.size.width * D.sidebarMaxRatio))
            HStack(spacing: 0) {
                fileSidebar(diff, selectedIndex: selectedIndex)
                    .frame(width: sidebarWidth)
                PanelDivider(color: tokens.frameBorder, vertical: true)
                    .padding(.bottom, D.sidebarLineBottom)
                fileDetail(diff, selectedIndex: selectedIndex)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func fileSidebar(_ diff: WorktreeDiff, selectedIndex: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Arquivos")
                .font(Fonts.sectionHeader.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .padding(.leading, D.filesTitleLeading)
                .padding(.top, D.filesTitleTop)
                .padding(.bottom, D.filesTitleBottom)
                .accessibilityAddTraits(.isHeader)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: D.fileRowSpacing) {
                        ForEach(Array(diff.files.enumerated()), id: \.offset) { index, file in
                            let isSelected = index == selectedIndex
                            Button {
                                model.hideFocusRing()
                                model.onAction(.selectFile(index))
                            } label: {
                                Text(file.path)
                                    .font(Fonts.diffFile.swiftUI)
                                    .foregroundStyle((isSelected ? tokens.blue : tokens.text).swiftUI)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, D.fileRowTextInset)
                                    .frame(maxWidth: .infinity, minHeight: D.fileRowHeight, maxHeight: D.fileRowHeight, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: D.fileRowRadius)
                                            .fill((isSelected ? tokens.diffActiveRow : tokens.dialogBackground).swiftUI)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.clickable)
                            .focusOutline(
                                isSelected && model.showsFocusRing && model.isFilesFocused,
                                radius: D.fileRowRadius, tokens: tokens
                            )
                            .accessibilityLabel(WorktreePresentation.spokenFile(file))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(index)
                        }
                        if diff.files.count < diff.totalFiles {
                            Text("Mostrando \(diff.files.count) de \(diff.totalFiles) arquivos.")
                                .font(Fonts.rowSubtitle.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .padding(.horizontal, D.fileRowTextInset)
                                .padding(.top, D.truncationTop)
                        }
                    }
                    .padding(.leading, D.fileRowLeading)
                    .padding(.trailing, D.fileRowTrailing)
                    .padding(.bottom, D.filesBottomPadding)
                }
                .scrollIndicators(.automatic)
                .onChange(of: model.scrollCount) { _, _ in
                    proxy.scrollTo(selectedIndex)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func fileDetail(_ diff: WorktreeDiff, selectedIndex: Int) -> some View {
        let file = diff.files.indices.contains(selectedIndex) ? diff.files[selectedIndex] : nil
        return VStack(alignment: .leading, spacing: 0) {
            if let file {
                if file.kind == .binary || file.kind == .tooLarge {
                    let subtitle = file.kind == .binary
                        ? "A comparação em texto não está disponível."
                        : "Arquivo grande demais para exibir na tela."
                    centeredState(
                        icon: .folder,
                        title: WorktreePresentation.binaryTitle(
                            path: file.path, oldBytes: file.oldBytes, newBytes: file.newBytes
                        ),
                        subtitle: subtitle
                    ) {
                        if file.change != .deleted {
                            let canReveal = state.canRevealFile(at: selectedIndex)
                            SwiftUIButton(
                                title: "Ver arquivo",
                                style: canReveal ? .normal : .unavailable,
                                tokens: tokens,
                                width: D.actionWidth
                            ) {
                                model.hideFocusRing()
                                model.onAction(.revealFile(selectedIndex))
                            }
                            .focusOutline(
                                canReveal && model.showsFocusRing && model.isInlineRevealFocused,
                                radius: Metrics.Dialog.buttonRadius, tokens: tokens
                            )
                            .padding(.top, D.stateSubtitleToAction)
                        }
                    }
                } else {
                    Text(file.path)
                        .font(Fonts.diffCode.swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(height: D.contentHeaderHeight)
                        .padding(.leading, D.contentLeading + D.contentHeaderLeading)
                        .padding(.trailing, D.contentTrailing)
                        .padding(.top, D.contentHeaderTop)
                        .padding(.bottom, D.contentHeaderBottom)
                        .accessibilityLabel(file.path)

                    GeometryReader { proxy in
                        diffLinesView(for: file, width: max(0, proxy.size.width - D.contentLeading - D.contentTrailing))
                    }
                }
            }
            noteLine(for: diff)
        }
    }

    /// Every line is at least as wide as what is in view, which is `width`.
    private func diffLinesView(for file: DiffFile, width: CGFloat) -> some View {
        let rows = Self.rows(for: file)
        return ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if rows.isEmpty {
                    let emptyText: String = if file.isTruncated {
                        "Conteúdo truncado por limite de tamanho."
                    } else if file.change == .added {
                        "Arquivo vazio adicionado."
                    } else if file.change == .deleted {
                        "Arquivo vazio removido."
                    } else {
                        "Alteração apenas de permissão ou metadados."
                    }
                    Text(emptyText)
                        .font(Fonts.secondaryText.swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                        .padding(.horizontal, D.codeTextInset)
                        .padding(.top, D.truncationTop)
                } else {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Text(row.text)
                            .font(Fonts.diffCode.swiftUI)
                            .foregroundStyle(row.foreground(tokens).swiftUI)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .offset(y: D.codeTextOffset)
                            .padding(.horizontal, D.codeTextInset)
                            .frame(
                                minWidth: width, maxWidth: .infinity,
                                minHeight: D.codeLineHeight, maxHeight: D.codeLineHeight, alignment: .leading
                            )
                            .background(row.background(tokens).swiftUI)
                    }
                    if file.isTruncated {
                        Text("Alterações truncadas por limite de tamanho.")
                            .font(Fonts.rowSubtitle.swiftUI)
                            .foregroundStyle(tokens.secondary.swiftUI)
                            .padding(.horizontal, D.codeTextInset)
                            .padding(.vertical, D.truncationTop)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        // With two directions to scroll, a short file would be in the middle.
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .padding(.leading, D.contentLeading)
        .padding(.trailing, D.contentTrailing)
    }

    private func noteLine(for diff: WorktreeDiff) -> some View {
        let note = DestinationNote(status: diff.header.sourceStatus, target: state.targetBranch)
        // The second line has its place below the first, which never moves.
        return DestinationNoteLabel(note: note, color: tokens.secondary)
            .padding(.leading, D.contentLeading + D.contentHeaderLeading)
            .padding(.trailing, D.contentTrailing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, D.noteToDivider - D.noteHeight / 2 - D.noteHeight)
            .accessibilityLabel(note.whole)
    }

    private struct LineRow {
        enum Style { case hunk, context, added, removed, note }
        let style: Style
        let text: String

        func foreground(_ tokens: Tokens) -> ColorValue {
            switch style {
            case .hunk, .context: tokens.text
            case .added: tokens.success
            case .removed: tokens.error
            case .note: tokens.secondary
            }
        }

        func background(_ tokens: Tokens) -> ColorValue {
            switch style {
            case .hunk, .context, .note: tokens.diffContextBackground
            case .added: tokens.diffAddedBackground
            case .removed: tokens.diffRemovedBackground
            }
        }
    }

    private static func rows(for file: DiffFile) -> [LineRow] {
        var result: [LineRow] = []
        for hunk in file.hunks {
            result.append(LineRow(style: .hunk, text: hunk.header))
            for line in hunk.lines {
                let style: LineRow.Style = switch line.kind {
                case .context: .context
                case .added: .added
                case .removed: .removed
                case .note: .note
                }
                result.append(LineRow(style: style, text: line.text))
            }
        }
        return result
    }
}
