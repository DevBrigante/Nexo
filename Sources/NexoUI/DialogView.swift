import AppKit
import NexoProtocol

/// A question with two or three answers. Covers the whole canvas, and nothing behind it gets clicks or keys.
final class DialogView: NSView {
    let terminal: TerminalID?
    let card: DialogCard
    let title: TextLabel
    let text: TextLabel
    let secondary: TextLabel
    let note: TextLabel?
    let buttons: [ActionButton]
    let closeButton: IconButton
    private let shape: Metrics.Dialog.Shape
    private let widths: [CGFloat]
    private var tokens: Tokens
    private let onAnswer: (Int) -> Void

    init(_ content: DialogContent, theme: Theme, onAnswer: @escaping (Int) -> Void) {
        shape = content.layout.shape
        terminal = content.terminal
        self.onAnswer = onAnswer
        let tokens = Tokens.of(theme)
        self.tokens = tokens
        card = DialogCard(theme: theme)
        title = TextLabel(content.title, font: Fonts.dialogTitle, color: tokens.text.ns)
        text = TextLabel(content.text, font: content.layout.textFont, color: tokens.text.ns, lines: content.textLines)
        func small(_ text: String) -> TextLabel {
            TextLabel(text, font: Fonts.secondaryText, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines)
        }
        secondary = small(content.secondary)
        note = content.note.map(small)
        buttons = content.buttons.map { ActionButton($0.title, style: $0.style, theme: theme) }
        widths = zip(content.buttons, buttons).map { content, button in
            let fitted = button.label.naturalWidth + Metrics.Dialog.buttonPadding * 2
            return max(content.width ?? Metrics.Dialog.minButtonWidth, fitted)
        }
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: content.buttons[0].title, theme: theme)
        super.init(frame: .zero)
        for view in [title, text, secondary] + [note].compactMap(\.self) + buttons + [closeButton] { card.addSubview(view) }
        addSubview(card)
        for (index, button) in buttons.enumerated() { button.onClick = { onAnswer(index) } }
        closeButton.onClick = { onAnswer(0) }
        secondary.setAccessibilityElement(!content.secondary.isEmpty)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityModal(true)
        setAccessibilityLabel(title.text)
        // It does the same as the first button, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        text.color = tokens.text.ns
        secondary.color = tokens.secondary.ns
        note?.color = tokens.secondary.ns
        buttons.forEach { $0.apply(theme) }
        closeButton.apply(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        // A long title, or a third button, makes it wider. More text makes it taller.
        let lastSpacing = shape.lastButtonSpacing ?? shape.buttonSpacing
        let buttonsWidth = widths.reduce(shape.buttonSpacing * CGFloat(widths.count - 2) + lastSpacing, +)
        var size = shape.size
        size.width = max(size.width, D.margin + title.naturalWidth + D.titleToEdge, buttonsWidth + D.margin + shape.buttonsRight)
        // In a small window the title gives way, and not the X.
        size.width = min(size.width, max(shape.size.width, bounds.width - D.margin * 2))
        let width = size.width - D.margin * 2

        let naturalTextHeight = text.height(forWidth: width)
        let secondaryHeight = secondary.height(forWidth: width)
        let noteHeight = note?.height(forWidth: width) ?? 0
        let bottomChrome = D.textToButtons + D.buttonHeight + shape.buttonsBottom
        let belowText = shape.lineSpacing + secondaryHeight
            + (note != nil ? shape.lineSpacing + noteHeight : 0) + bottomChrome
        let maxHeight = max(0, bounds.height - D.margin * 2)
        let availableText = maxHeight - shape.textY - belowText
        let maxTextHeight = max(text.lineHeight, (availableText / text.lineHeight).rounded(.down) * text.lineHeight)
        text.frame = CGRect(x: D.margin, y: shape.textY, width: width, height: min(naturalTextHeight, maxTextHeight))
        // A long name takes more lines and pushes the text below.
        secondary.frame = CGRect(
            x: D.margin, y: max(shape.secondaryY, text.frame.maxY + shape.lineSpacing),
            width: width, height: secondaryHeight
        )
        note?.frame = CGRect(
            x: D.margin, y: secondary.frame.maxY + shape.lineSpacing, width: width, height: noteHeight
        )
        let textEnd = (note ?? secondary).frame.maxY
        size.height = max(size.height, textEnd + bottomChrome)
        let centeredY = ((bounds.height - size.height) / 2 - shape.aboveMiddle).rounded()
        let cardY = min(max(D.margin, centeredY), max(D.margin, bounds.height - D.margin - size.height))
        card.frame = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: cardY,
            width: size.width, height: size.height
        )

        let highlight = Metrics.TerminalFrame.highlight
        let closeCenter = CGPoint(x: size.width - D.closeInset + D.close / 2, y: D.closeY + D.close / 2)
        closeButton.frame = CGRect(
            x: closeCenter.x - highlight.width / 2, y: closeCenter.y - highlight.height / 2,
            width: highlight.width, height: highlight.height
        )
        title.frame = CGRect(
            x: shape.titleX, y: D.titleY, width: closeButton.frame.minX - shape.titleX, height: title.height(forWidth: width)
        )
        var x = size.width - shape.buttonsRight - buttonsWidth
        for (index, (button, width)) in zip(buttons, widths).enumerated() {
            button.frame = CGRect(
                x: x, y: size.height - shape.buttonsBottom - D.buttonHeight, width: width, height: D.buttonHeight
            )
            x += width + (index == buttons.count - 2 ? lastSpacing : shape.buttonSpacing)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        tokens.dialogOverlay.ns.setFill()
        bounds.fill()
    }

    // MARK: Keyboard and mouse

    /// The keyboard starts at the button that changes nothing.
    func takeKeyboard() { window?.makeFirstResponder(buttons[0]) }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}

    /// What the button in focus did not want, and it only wants Space. Return does not confirm: someone typing in the
    /// terminal could close it by accident.
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": onAnswer(0)
        case "\t": moveFocus(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        // Shift+Tab.
        case "\u{19}": moveFocus(by: -1)
        default: break
        }
    }

    private func moveFocus(by step: Int) {
        let current = buttons.firstIndex { window?.firstResponder === $0 } ?? 0
        window?.makeFirstResponder(buttons[(current + step + buttons.count) % buttons.count])
    }
}

/// The dialog rectangle, with the header separated by a line.
final class DialogCard: NSView {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Dialog.shadow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        applyShadow(tokens, Metrics.Dialog.shadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(bounds, radius: Metrics.Dialog.radius, background: tokens.dialogBackground.ns, border: tokens.dialogBorder.ns)
        tokens.frameBorder.ns.setFill()
        CGRect(x: 0, y: Metrics.Dialog.header, width: bounds.width, height: Metrics.border).fill()
    }
}
