import AppKit
import NexoProtocol

/// What a dialog says. There is always a first line, which stands out.
struct DialogContent {
    let title: String
    let lines: [String]
    let cancel: String
    let confirm: String
    let confirmStyle: ActionButton.Style
    let shape: Metrics.Dialog.Shape
    /// Of the first line.
    let textFont: NSFont
}

/// A question with two answers. Covers the whole canvas, and nothing behind it gets clicks or keys.
final class DialogView: NSView {
    /// The one it asks about, if any.
    let terminal: TerminalID?
    let card: DialogCard
    let title: TextLabel
    let lines: [TextLabel]
    let cancelButton: ActionButton
    let confirmButton: ActionButton
    let closeButton: IconButton
    private let shape: Metrics.Dialog.Shape
    private var tokens: Tokens
    private let onCancel: () -> Void

    var text: TextLabel { lines[0] }
    /// The line below the first one, in a dialog that has it.
    var secondary: TextLabel { lines[1] }

    init(
        _ content: DialogContent, about terminal: TerminalID? = nil, theme: Theme,
        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void
    ) {
        self.terminal = terminal
        self.onCancel = onCancel
        shape = content.shape
        let tokens = Tokens.of(theme)
        self.tokens = tokens
        card = DialogCard(theme: theme)
        title = TextLabel(content.title, font: Fonts.dialogTitle, color: tokens.text.ns)
        lines = content.lines.enumerated().map { index, line in
            index == 0
                ? TextLabel(line, font: content.textFont, color: tokens.text.ns, lines: Metrics.Dialog.textLines)
                : TextLabel(line, font: Fonts.secondaryText, color: tokens.secondary.ns, lines: Metrics.Dialog.secondaryLines)
        }
        cancelButton = ActionButton(content.cancel, style: .normal, theme: theme)
        confirmButton = ActionButton(content.confirm, style: content.confirmStyle, theme: theme)
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: content.cancel, theme: theme)
        super.init(frame: .zero)
        for view in [title] + lines + [cancelButton, confirmButton, closeButton] { card.addSubview(view) }
        addSubview(card)
        cancelButton.onClick = onCancel
        closeButton.onClick = onCancel
        confirmButton.onClick = onConfirm
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityModal(true)
        setAccessibilityLabel(title.text)
        // It does the same as the button that changes nothing, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    /// The question before closing a busy terminal.
    convenience init(
        terminal: TerminalID, program: String?, folder: String, home: String, theme: Theme,
        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void
    ) {
        let content = DialogContent(
            title: "Fechar este terminal?",
            lines: [Self.describe(program: program, folder: folder, home: home), "Fechar interrompe a tarefa."],
            cancel: "Cancelar", confirm: "Fechar terminal", confirmStyle: .destructive, shape: .closeTerminal,
            textFont: Fonts.dialogText
        )
        self.init(content, about: terminal, theme: theme, onCancel: onCancel, onConfirm: onConfirm)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The folder is only the last component, or `~`.
    static func describe(program: String?, folder: String, home: String) -> String {
        let name = folder == home ? "~" : CleanName.withoutControls(URL(filePath: folder).lastPathComponent)
        return "\(program ?? "Um programa") está em execução em \(name)."
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        for (index, line) in lines.enumerated() { line.color = (index == 0 ? tokens.text : tokens.secondary).ns }
        cancelButton.apply(theme)
        confirmButton.apply(theme)
        closeButton.apply(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        let size = shape.size
        card.frame = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: ((bounds.height - size.height) / 2 - shape.aboveMiddle).rounded(),
            width: size.width, height: size.height
        )
        let width = size.width - D.margin * 2
        let highlight = Metrics.TerminalFrame.highlight
        let closeCenter = CGPoint(
            x: size.width - D.closeInset + D.close / 2, y: D.closeY + D.close / 2
        )
        closeButton.frame = CGRect(
            x: closeCenter.x - highlight.width / 2, y: closeCenter.y - highlight.height / 2,
            width: highlight.width, height: highlight.height
        )
        title.frame = CGRect(
            x: shape.titleX, y: D.titleY, width: closeButton.frame.minX - shape.titleX, height: title.height(forWidth: width)
        )
        var y = shape.textY
        for (index, line) in lines.enumerated() {
            // A long name takes more lines and pushes the text below.
            if index == 1 { y = max(y, shape.secondaryY) }
            line.frame = CGRect(x: D.margin, y: y, width: width, height: line.height(forWidth: width))
            y = line.frame.maxY + shape.lineSpacing
        }
        let buttonsTop = size.height - shape.buttonsBottom - D.buttonHeight
        confirmButton.frame = CGRect(
            x: size.width - shape.buttonsRight - shape.confirmWidth, y: buttonsTop,
            width: shape.confirmWidth, height: D.buttonHeight
        )
        cancelButton.frame = CGRect(
            x: confirmButton.frame.minX - shape.buttonSpacing - shape.cancelWidth, y: buttonsTop,
            width: shape.cancelWidth, height: D.buttonHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        tokens.dialogOverlay.ns.setFill()
        bounds.fill()
    }

    // MARK: Keyboard and mouse

    /// The keyboard starts at the button that changes nothing.
    func takeKeyboard() { window?.makeFirstResponder(cancelButton) }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}

    /// What the button in focus did not want, and it only wants Space. Return does not confirm: someone typing in the
    /// terminal could close it by accident.
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": onCancel()
        // With only two buttons, Tab and Shift+Tab, which comes as 0x19, go to the same one.
        case "\t", "\u{19}": window?.makeFirstResponder(window?.firstResponder === cancelButton ? confirmButton : cancelButton)
        default: break
        }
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
        tokens.dialogBorder.ns.setFill()
        CGRect(x: 0, y: Metrics.Dialog.header, width: bounds.width, height: Metrics.border).fill()
    }
}
