import AppKit
import NexoCanvas

/// What the dots of a note open, around them. A click outside closes it.
final class NoteOptionsView: ModalView {
    enum Option: Equatable {
        case convert(to: Note.Kind)
        case addReminder, removeReminder, delete

        var title: String {
            switch self {
            case .convert(to: .tasks): "Converter em tarefas"
            case .convert: "Converter em texto"
            case .addReminder: "Adicionar lembrete"
            case .removeReminder: "Remover lembrete"
            case .delete: "Excluir nota"
            }
        }

        fileprivate var icon: Icon {
            switch self {
            case .convert(let kind): kind.icon
            case .addReminder, .removeReminder: .bell
            case .delete: .close
            }
        }

        /// Only what does something to this note. One that cannot be read may only leave.
        static func all(for note: Note?) -> [Option] {
            guard let note else { return [.delete] }
            return [
                .convert(to: note.kind == .tasks ? .text : .tasks), note.reminder == nil ? .addReminder : .removeReminder, .delete,
            ]
        }
    }

    let card: DialogCard
    let title: TextLabel
    let rows: [NoteOptionRow]
    /// Where the dots are, in points of this view.
    private let anchor: () -> CGPoint
    private let onAnswer: (Option?) -> Void

    init(_ options: [Option], theme: Theme, anchor: @escaping () -> CGPoint, onAnswer: @escaping (Option?) -> Void) {
        self.anchor = anchor
        self.onAnswer = onAnswer
        card = DialogCard(theme: theme)
        title = TextLabel("Opções da nota", font: Fonts.formTitle, color: Tokens.of(theme).text.ns)
        rows = options.map { NoteOptionRow($0, theme: theme) }
        super.init(theme: theme)
        setAccessibilityLabel(title.text)
        card.addSubview(title)
        for row in rows {
            row.onClick = { onAnswer(row.option) }
            card.addSubview(row)
        }
        addSubview(card)
    }

    /// It is a menu, and the canvas is still what the person is looking at.
    override var drawsOverlay: Bool {
        get { false }
        set {}
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        rows.forEach { $0.apply(theme) }
    }

    override func layout() {
        super.layout()
        typealias O = Metrics.NoteOptions
        let size = CGSize(width: O.width, height: O.firstMiddle + CGFloat(rows.count - 1) * O.step + O.bottom)
        let middle = anchor()
        func start(_ middle: CGFloat, _ length: CGFloat, in whole: CGFloat) -> CGFloat {
            max(0, min(max(O.margin, middle - length / 2), whole - O.margin - length)).rounded()
        }
        card.frame = CGRect(
            origin: CGPoint(x: start(middle.x, size.width, in: bounds.width), y: start(middle.y, size.height, in: bounds.height)),
            size: size
        )
        title.frame = CGRect(
            x: O.titleX, y: Metrics.Dialog.titleY, width: size.width - O.titleX * 2, height: title.lineHeight
        )
        for (i, row) in rows.enumerated() {
            row.frame = CGRect(
                x: O.rowInset, y: O.firstMiddle + CGFloat(i) * O.step - O.rowHeight / 2, width: size.width - O.rowInset * 2,
                height: O.rowHeight
            )
        }
    }

    // MARK: Keyboard and mouse

    override func takeKeyboard() { window?.makeFirstResponder(rows.first) }

    override func mouseDown(with event: NSEvent) {
        if !card.frame.contains(convert(event.locationInWindow, from: nil)) { onAnswer(nil) }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return }
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": if !event.isARepeat { onAnswer(nil) }
        case "\t", Direction.down.key: move(by: 1)
        case "\u{19}", Direction.up.key: move(by: -1)
        // Held down, it may be the one that opened this.
        case "\r", "\u{03}", " ": if !event.isARepeat { rows.first { window?.firstResponder === $0 }?.onClick?() }
        default: break
        }
    }

    private func move(by step: Int) {
        let current = rows.firstIndex { window?.firstResponder === $0 } ?? (step > 0 ? -1 : 0)
        window?.makeFirstResponder(rows[(current + step + rows.count) % rows.count])
    }
}

final class NoteOptionRow: Clickable {
    let option: NoteOptionsView.Option
    private let label: TextLabel
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(_ option: NoteOptionsView.Option, theme: Theme) {
        self.option = option
        tokens = .of(theme)
        label = TextLabel(option.title, font: Fonts.noteOption, color: tokens.text.ns)
        focusOutline = FocusOutline(color: tokens.blue.ns, radius: Metrics.NoteOptions.rowRadius)
        super.init(label: option.title)
        setAccessibilityRole(.menuItem)
        label.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [focusOutline, face, label] { addSubview(view) }
        showColors()
    }

    private var isDelete: Bool { option == .delete }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.blue.ns
        showColors()
    }

    private func showColors() {
        label.color = (isDelete ? tokens.error : tokens.text).ns
        face.needsDisplay = true
    }

    override func hoverChanged() { face.needsDisplay = true }

    override func layout() {
        super.layout()
        typealias O = Metrics.NoteOptions
        focusOutline.surround(bounds)
        face.frame = bounds
        let x = O.textX - O.rowInset
        label.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x - O.rowInset))
    }

    private func drawFace() {
        typealias O = Metrics.NoteOptions
        // Whole, so that the ring does not show through.
        tokens.dialogBackground.ns.setFill()
        let shape = NSBezierPath(roundedRect: bounds, xRadius: O.rowRadius, yRadius: O.rowRadius)
        shape.fill()
        if isHovered {
            tokens.closeHighlight.ns.setFill()
            shape.fill()
        }
        option.icon.draw(
            in: CGRect(x: O.iconX - O.rowInset, y: (bounds.height - O.icon) / 2, width: O.icon, height: O.icon),
            color: (isDelete ? tokens.error : tokens.frameIcons).ns
        )
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }
}
