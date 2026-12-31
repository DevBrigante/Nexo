import AppKit
import NexoCanvas
import NexoProtocol

/// A Markdown file in a card of its own, with room to write and what the disk says of it.
final class MarkdownEditorView: WorktreeCardView {
    enum Answer: Equatable {
        case close, rename, openOther
        case act(MarkdownState.Action)
    }

    var onWrite: ((String, [Note.Edit]) -> Void)?
    var onFull: (() -> Void)?
    var onOpenLink: ((URL) -> Void)?
    let path: TextLabel
    let paper: NotePaper
    let status: TextLabel
    let bar: ProgressBarView
    let renameButton: ActionButton
    let openButton: ActionButton
    private(set) var state = MarkdownState()
    private let id: UUID
    private let onAnswer: (Answer) -> Void
    /// The paper of a note, the same in both themes.
    private let face: SurfaceView

    init(_ id: UUID, clipboard: any Clipboard, theme: Theme, onAnswer: @escaping (Answer) -> Void) {
        let tokens = Tokens.of(theme)
        self.id = id
        self.onAnswer = onAnswer
        path = TextLabel(font: Fonts.caption, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        face = SurfaceView(.note, radius: Metrics.MarkdownEditor.radius, theme: theme)
        paper = NotePaper(look: .editor, theme: theme)
        status = TextLabel(font: Fonts.body, color: tokens.secondary.ns)
        bar = ProgressBarView(label: "", progress: Metrics.MarkdownEditor.barProgress, theme: theme)
        renameButton = ActionButton("Renomear…", style: .normal, theme: theme)
        openButton = ActionButton("Abrir outra…", style: .normal, theme: theme)
        super.init(title: "", back: "Voltar ao canvas", confirm: "", theme: theme) { onAnswer(.close) }
        // The status says it.
        bar.setAccessibilityElement(false)
        // It is the only way out while the other button is not there.
        closeButton.setAccessibilityElement(true)
        for view in [path, face, paper, status, bar, renameButton, openButton] { card.addSubview(view) }
        renameButton.onClick = { onAnswer(.rename) }
        openButton.onClick = { onAnswer(.openOther) }
        confirmButton.onClick = { [weak self] in
            if let action = self?.state.status.action { onAnswer(.act(action)) }
        }
        let text = paper.text
        text.clipboard = clipboard
        text.accepts = { [weak self] in self?.state.note.text?.accepts($0) ?? false }
        text.onWrite = { [weak self] in self?.onWrite?($0, $1) }
        text.onFull = { [weak self] in self?.onFull?() }
        text.onOpenLink = { [weak self] in self?.onOpenLink?($0) }
        text.onLeave = { onAnswer(.close) }
        text.setAccessibilityLabel("Texto da nota")
    }

    func show(_ state: MarkdownState, name: String, path: String, isHeld: Bool) {
        self.state = state
        let status = state.status, hadKeyboard = stops.contains(where: hasKeyboard)
        title.text = CleanName.clean(name)
        setAccessibilityLabel(title.text)
        self.path.text = CleanName.clean(path)
        paper.show(state, id: id)
        paper.isHeld = isHeld
        self.status.text = status.text
        showTone()
        bar.isHidden = !state.isSaving && !(state.note.isEdited && status.tone == .waiting && state.note.conflict == nil)
        confirmButton.label.text = status.action?.title ?? ""
        confirmButton.setAccessibilityLabel(confirmButton.label.text)
        for button in [backButton, confirmButton] { button.isHidden = status.action == nil }
        for button in [renameButton, openButton] { button.isHidden = status.action != nil }
        renameButton.isEnabled = state.note.text != nil && state.note.trouble == nil
        needsLayout = true
        // The button that had it left.
        if hadKeyboard, !stops.contains(where: hasKeyboard) { takeKeyboard() }
    }

    private func showTone() {
        status.color = switch state.status.tone {
        case .saved: tokens.success.ns
        case .waiting: tokens.secondary.ns
        case .warning: tokens.warning.ns
        case .error: tokens.error.ns
        }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        path.color = tokens.secondary.ns
        paper.apply(theme)
        bar.apply(theme)
        renameButton.apply(theme)
        openButton.apply(theme)
        face.theme = theme
        showTone()
    }

    override func showLetters() {
        for button in [renameButton, openButton] { showLetters(of: button) }
    }

    override func layout() {
        super.layout()
        typealias E = Metrics.MarkdownEditor
        measureWindow()
        let measures = measures, cardWidth = min(E.size.width, roomWidth)
        // The text gives way in a small window, and not what is around it.
        let size = CGSize(width: cardWidth, height: min(E.size.height, roomHeight(forWidth: cardWidth)))
        placeCard(size)
        let x = measures.margin, width = size.width - x * 2
        let pathHeight = Fonts.naturalLineHeight(of: path.font).rounded(.up)
        let pathTop = measures.margin + measures.titleHeight + E.pathGap
        path.place(x: x, midY: pathTop + pathHeight / 2, width: width)
        let buttonsTop = size.height - measures.margin - measures.buttonHeight
        let statusHeight = Fonts.naturalLineHeight(of: status.font).rounded(.up)
        let statusMiddle = buttonsTop - measures.bodyGap - statusHeight / 2
        let paperTop = pathTop + pathHeight + E.paperGap
        face.frame = CGRect(
            x: x, y: paperTop, width: width, height: max(0, statusMiddle - statusHeight / 2 - E.paperGap - paperTop)
        )
        paper.frame = face.frame
        let barX = size.width - x - E.bar.width
        bar.frame = CGRect(origin: CGPoint(x: barX, y: statusMiddle - E.bar.height / 2), size: E.bar)
        status.place(x: x, midY: statusMiddle, width: (bar.isHidden ? size.width - x : barX - E.barGap) - x)
        placeButtons([renameButton, openButton], y: buttonsTop)
        placeButtons([confirmButton], y: buttonsTop)
        backButton.frame = CGRect(x: x, y: buttonsTop, width: self.width(of: backButton), height: measures.buttonHeight)
    }

    // MARK: Keyboard

    override var stops: [NSView] {
        // In the text Tab writes one, and ⌃Tab leaves it.
        [paper.text] + [renameButton, openButton, backButton, confirmButton].filter { !$0.isHidden }
    }

    override func takeKeyboard() { window?.makeFirstResponder(paper.text) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isTab = ["\t", "\u{19}"].contains(event.charactersIgnoringModifiers)
        if isTab, modifiers.contains(.control), modifiers.isSubset(of: [.control, .shift]) {
            moveFocus(by: modifiers.contains(.shift) ? -1 : 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

}
