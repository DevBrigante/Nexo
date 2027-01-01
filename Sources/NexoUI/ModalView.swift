import AppKit

/// Covers the whole canvas, and nothing behind it gets clicks or keys.
class ModalView: NSView {
    private(set) var tokens: Tokens
    /// False when `CanvasView` draws the backdrop below a highlighted terminal so the dialog card sits above both.
    var drawsOverlay = true { didSet { needsDisplay = true } }
    /// Where the person types.
    var textFields: [NSTextField] { [] }
    /// The same, with what has more than one line.
    var textAreas: [NSView] { textFields }
    /// Of the window it is in now.
    var measures: Metrics.Modal { .of(windowHeight: bounds.height) }
    /// Until its card has a place in the window.
    private var isArriving = false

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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isArriving = window != nil
    }

    /// The first time that `card` has a place, everything fades in and the card grows the last bit. Only the layers move:
    /// nothing is drawn again, and nothing goes on after that.
    func arrive(_ card: NSView) {
        guard isArriving, !card.bounds.isEmpty else { return }
        isArriving = false
        let isStill = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = isStill ? Metrics.Motion.reduced : Metrics.Motion.dialog
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = duration
        layer?.add(fade, forKey: "fade")
        guard !isStill, let layer = card.layer else { return }
        let x = card.bounds.width / 2 - card.bounds.width * layer.anchorPoint.x
        let y = card.bounds.height / 2 - card.bounds.height * layer.anchorPoint.y
        let scale = Metrics.Modal.startScale
        let small = CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), scale, scale, 1)
        let growth = CABasicAnimation(keyPath: "transform")
        growth.fromValue = NSValue(caTransform3D: CATransform3DTranslate(small, -x, -y, 0))
        growth.duration = duration
        layer.add(growth, forKey: "growth")
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}

    override func draw(_ dirtyRect: NSRect) {
        guard drawsOverlay else { return }
        tokens.dialogOverlay.ns.setFill()
        bounds.fill()
    }
}

extension ModalView {
    /// Of the X in a card with this width, in line with the title.
    func closeFrame(inWidth width: CGFloat) -> CGRect {
        typealias M = Metrics.Modal
        let measures = measures
        let middle = CGPoint(x: width - M.closeInset - M.close / 2, y: measures.margin + measures.titleHeight / 2)
        return CGRect(x: middle.x - M.closeHit / 2, y: middle.y - M.closeHit / 2, width: M.closeHit, height: M.closeHit)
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
        card = DialogCard(theme: theme, isPlain: true)
        title = TextLabel(text, font: Metrics.Modal.regular.titleFont, color: tokens.text.ns)
        backButton = ActionButton(back, style: .normal, theme: theme)
        confirmButton = ActionButton(confirm, style: style, theme: theme)
        closeButton = IconButton(.close, size: Metrics.Modal.close, label: back, theme: theme)
        super.init(theme: theme)
        setAccessibilityLabel(text)
        showFonts(.regular)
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

    private func showFonts(_ measures: Metrics.Modal) {
        title.font = measures.titleFont
        for button in [backButton, confirmButton] { button.label.font = measures.buttonFont(button.style) }
    }

    /// How far from the top of the window a card of this width has to stay.
    func cardTop(width: CGFloat) -> CGFloat { 0 }

    /// The title and the X go to the places of `measures`, and so do the letters of the two buttons. What is below the title
    /// starts at `measures.header`. Without a `titleX` the title is in line with the rest.
    func placeCard(_ size: CGSize, aboveMiddle: CGFloat = 0, titleX: CGFloat? = nil) {
        typealias M = Metrics.Modal
        let measures = measures
        showFonts(measures)
        card.radius = measures.radius
        let y = ((bounds.height - size.height) / 2 - aboveMiddle).rounded()
        card.frame = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(), y: max(cardTop(width: size.width), min(y, bounds.height - size.height)),
            width: size.width, height: size.height
        )
        closeButton.frame = closeFrame(inWidth: size.width)
        // In a small window a card that does not stay below the buttons of the window gets to them, and its title starts
        // beside them.
        let isBesideButtons = card.frame.minY + measures.margin < M.windowButtons.height
        let left = titleX ?? measures.margin, x = isBesideButtons ? max(left, M.windowButtons.width - card.frame.minX) : left
        title.place(x: x, midY: measures.margin + measures.titleHeight / 2, width: closeButton.frame.minX - x)
        arrive(card)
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
