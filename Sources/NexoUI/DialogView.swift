import AppKit
import NexoProtocol

/// A modal confirmation dialog. Covers the whole canvas, and nothing behind it gets clicks or keys.
final class DialogView: NSView {
    /// Non-nil when the question is about a specific terminal.
    let terminal: TerminalID?
    let card: DialogCard
    let title: TextLabel
    let text: TextLabel
    let secondary: TextLabel
    let cancelButton: ActionButton
    let confirmButton: ActionButton
    let closeButton: IconButton
    private var tokens: Tokens
    private let onCancel: () -> Void

    init(
        terminal: TerminalID?, title titleText: String, text primaryText: String, secondary secondaryText: String,
        cancelLabel: String, confirmLabel: String, theme: Theme,
        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void
    ) {
        self.terminal = terminal
        self.onCancel = onCancel
        tokens = .of(theme)
        card = DialogCard(theme: theme)
        title = TextLabel(titleText, font: Fonts.dialogTitle, color: tokens.text.ns)
        text = TextLabel(primaryText, font: Fonts.dialogText, color: tokens.text.ns, lines: Metrics.Dialog.textLines)
        secondary = TextLabel(secondaryText, font: Fonts.secondaryText, color: tokens.secondary.ns)
        cancelButton = ActionButton(cancelLabel, style: .normal, theme: theme)
        confirmButton = ActionButton(confirmLabel, style: .destructive, theme: theme)
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: cancelLabel, theme: theme)
        super.init(frame: .zero)
        for view in [title, text, secondary, cancelButton, confirmButton, closeButton] { card.addSubview(view) }
        addSubview(card)
        cancelButton.onClick = onCancel
        closeButton.onClick = onCancel
        confirmButton.onClick = onConfirm
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityModal(true)
        setAccessibilityLabel(title.text)
        // It does the same as the cancel button, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    convenience init(
        terminal: TerminalID, program: String?, folder: String, home: String, theme: Theme,
        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void
    ) {
        self.init(
            terminal: terminal,
            title: "Fechar este terminal?",
            text: Self.describe(program: program, folder: folder, home: home),
            secondary: "Fechar interrompe a tarefa.",
            cancelLabel: "Cancelar",
            confirmLabel: "Fechar terminal",
            theme: theme,
            onCancel: onCancel,
            onConfirm: onConfirm
        )
    }

    static func otherVersion(
        terminals: [HelloResponse.Summary], home: String, theme: Theme,
        onCancel: @escaping () -> Void, onConfirm: @escaping () -> Void
    ) -> DialogView {
        DialogView(
            terminal: nil,
            title: "Os terminais abertos são de outra versão do Nexo",
            text: describeOtherVersion(terminals, home: home),
            secondary: "Os terminais abertos serão fechados.",
            cancelLabel: "Sair",
            confirmLabel: "Encerrar e continuar",
            theme: theme,
            onCancel: onCancel,
            onConfirm: onConfirm
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The folder is only the last component, or `~`.
    static func describe(program: String?, folder: String, home: String) -> String {
        let label = program.flatMap { $0.isEmpty ? nil : $0 } ?? "Um programa"
        return "\(label) está em execução em \(folderName(folder, home: home))."
    }

    static func describeOtherVersion(_ terminals: [HelloResponse.Summary], home: String) -> String {
        let maxListed = 3
        let maxItemLength = 18
        let running = terminals.filter { $0.program != nil }
        guard !running.isEmpty else { return "Nenhum programa está rodando." }
        let items = running.prefix(maxListed).map { summary -> String in
            let rawProgram = summary.program ?? ""
            let program = rawProgram.isEmpty ? "um programa" : truncateMiddle(rawProgram, to: maxItemLength)
            let folder = truncateMiddle(folderName(summary.folder, home: home), to: maxItemLength)
            return "\(program) em \(folder)"
        }
        let extra = running.count - items.count
        if extra > 0 {
            return "Encerrar vai parar: \(items.joined(separator: ", ")) e mais \(extra)."
        }
        switch items.count {
        case 1: return "Encerrar vai parar: \(items[0])."
        case 2: return "Encerrar vai parar: \(items[0]) e \(items[1])."
        default: return "Encerrar vai parar: \(items[0]), \(items[1]) e \(items[2])."
        }
    }

    private static func folderName(_ folder: String, home: String) -> String {
        if folder == home { return "~" }
        let last = CleanName.withoutControls(URL(filePath: folder).lastPathComponent)
        return last.isEmpty ? "/" : last
    }

    func update(text updated: String) {
        text.text = updated
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        text.color = tokens.text.ns
        secondary.color = tokens.secondary.ns
        cancelButton.apply(theme)
        confirmButton.apply(theme)
        closeButton.apply(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        let minCardWidth = title.naturalWidth + D.margin + D.closeInset + D.titleGap
        let maxCardWidth = max(D.size.width, bounds.width - D.margin * 2)
        let cardWidth = min(max(D.size.width, minCardWidth), maxCardWidth).rounded()
        let contentWidth = cardWidth - D.margin * 2

        let highlight = Metrics.TerminalFrame.highlight
        let closeCenter = CGPoint(
            x: cardWidth - D.closeInset + D.close / 2, y: D.closeY + D.close / 2
        )
        closeButton.frame = CGRect(
            x: closeCenter.x - highlight.width / 2, y: closeCenter.y - highlight.height / 2,
            width: highlight.width, height: highlight.height
        )
        title.frame = CGRect(
            x: D.margin, y: D.titleY, width: closeButton.frame.minX - D.margin, height: title.height(forWidth: contentWidth)
        )
        text.frame = CGRect(x: D.margin, y: D.textY, width: contentWidth, height: text.height(forWidth: contentWidth))
        // A long name takes more lines and pushes the text below.
        secondary.frame = CGRect(
            x: D.margin, y: max(D.secondaryY, text.frame.maxY + D.textSpacing),
            width: contentWidth, height: secondary.height(forWidth: contentWidth)
        )

        let confirmWidth = max(D.closeWidth, confirmButton.label.naturalWidth + D.buttonPadding * 2)
        let cancelWidth = max(D.cancelWidth, cancelButton.label.naturalWidth + D.buttonPadding * 2)
        let cardHeight = max(D.size.height, secondary.frame.maxY + D.buttonsGap + D.buttonHeight + D.buttonsBottom)
        card.frame = CGRect(
            x: ((bounds.width - cardWidth) / 2).rounded(), y: ((bounds.height - cardHeight) / 2).rounded(),
            width: cardWidth, height: cardHeight
        )
        let buttonsTop = cardHeight - D.buttonsBottom - D.buttonHeight
        confirmButton.frame = CGRect(
            x: cardWidth - D.margin - confirmWidth, y: buttonsTop,
            width: confirmWidth, height: D.buttonHeight
        )
        cancelButton.frame = CGRect(
            x: confirmButton.frame.minX - D.buttonSpacing - cancelWidth, y: buttonsTop,
            width: cancelWidth, height: D.buttonHeight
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
