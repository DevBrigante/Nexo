import AppKit

/// Covers the whole canvas, and nothing behind it gets clicks or keys.
class ModalView: NSView {
    private(set) var tokens: Tokens
    /// False when `CanvasView` draws the backdrop below a highlighted terminal so the dialog card sits above both.
    var drawsOverlay = true { didSet { needsDisplay = true } }
    /// Where the person types.
    var textFields: [NSTextField] { [] }

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityModal(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    /// It has just come to the window.
    func takeKeyboard() {}

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}

    override func draw(_ dirtyRect: NSRect) {
        guard drawsOverlay else { return }
        tokens.dialogOverlay.ns.setFill()
        bounds.fill()
    }
}

/// A card with a title, an X and two buttons. The first one gives up, and so do the X and Esc.
class CardModalView: ModalView {
    let card: DialogCard
    let title: TextLabel
    let backButton: ActionButton
    let confirmButton: ActionButton
    let closeButton: IconButton
    private let onBack: () -> Void

    init(
        title text: String, back: String, confirm: String, style: ActionButton.Style = .primary, theme: Theme,
        onBack: @escaping () -> Void
    ) {
        let tokens = Tokens.of(theme)
        self.onBack = onBack
        card = DialogCard(theme: theme, isPlain: true, hasHeader: true)
        title = TextLabel(text, font: Fonts.formTitle, color: tokens.text.ns)
        backButton = ActionButton(back, style: .normal, theme: theme)
        confirmButton = ActionButton(confirm, style: style, theme: theme)
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: back, theme: theme)
        super.init(theme: theme)
        setAccessibilityLabel(text)
        for button in [backButton, confirmButton] { button.label.font = Fonts.panelButton }
        for view in [title, backButton, confirmButton, closeButton] { card.addSubview(view) }
        addSubview(card)
        backButton.onClick = onBack
        closeButton.onClick = onBack
        // It does the same as the first button, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        backButton.apply(theme)
        confirmButton.apply(theme)
        closeButton.apply(theme)
    }

    func placeCard(_ size: CGSize, aboveMiddle: CGFloat, titleX: CGFloat) {
        typealias D = Metrics.Dialog
        let y = ((bounds.height - size.height) / 2 - aboveMiddle).rounded()
        card.frame = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(), y: max(0, min(y, bounds.height - size.height)),
            width: size.width, height: size.height
        )
        let highlight = Metrics.TerminalFrame.highlight
        let center = CGPoint(x: size.width - D.closeInset + D.close / 2, y: D.closeY + D.close / 2)
        closeButton.frame = CGRect(
            x: center.x - highlight.width / 2, y: center.y - highlight.height / 2,
            width: highlight.width, height: highlight.height
        )
        // In a small window the card gets to the buttons of the window, and starts beside them where the bar of the project does.
        typealias B = Metrics.WorkspaceBar
        let isBesideButtons = card.frame.minY + D.titleY < B.y + B.size.height
        let x = isBesideButtons ? max(titleX, B.x - card.frame.minX) : titleX
        title.frame = CGRect(x: x, y: D.titleY, width: closeButton.frame.minX - x, height: title.lineHeight)
    }

    // MARK: Keyboard

    /// In the order of the Tab key.
    var stops: [NSView] { [backButton, confirmButton] }

    /// The editor of a text field has the keyboard in its place.
    func hasKeyboard(_ view: NSView) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder === view || (view as? NSTextField)?.currentEditor() === responder
    }

    func setConfirm(isEnabled: Bool) {
        let hadKeyboard = hasKeyboard(confirmButton)
        confirmButton.isEnabled = isEnabled
        confirmButton.label.font = isEnabled ? Fonts.panelButton : Fonts.unavailableButton
        if hadKeyboard, !isEnabled { leaveConfirm() }
    }

    /// The button cannot be pressed any more, and had the keyboard.
    func leaveConfirm() { moveFocus(by: 1) }

    func moveFocus(by step: Int) {
        let stops = stops.filter(\.acceptsFirstResponder)
        guard !stops.isEmpty else { return }
        let start = step > 0 ? -1 : 0
        let next = (stops.firstIndex(where: hasKeyboard) ?? start) + step
        window?.makeFirstResponder(stops[(next + stops.count) % stops.count])
    }

    /// What whoever has the keyboard did not want.
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": onBack()
        case "\t": moveFocus(by: 1)
        // Shift+Tab.
        case "\u{19}": moveFocus(by: -1)
        default: break
        }
    }
}
