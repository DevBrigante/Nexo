import AppKit
import NexoCanvas

/// What the dots of a note open, around them. A click outside closes it.
final class NoteOptionsView: ModalView {
    enum Option: Equatable {
        case convert(to: Note.Kind)
        case addReminder, removeReminder, delete
        case saveCopy, openMarkdown
        /// Of a file.
        case review, rename, takeOff

        var title: String {
            switch self {
            case .convert(to: .tasks): "Converter em tarefas"
            case .convert: "Converter em texto"
            case .addReminder: "Adicionar lembrete"
            case .removeReminder: "Remover lembrete"
            case .delete: "Excluir nota"
            case .saveCopy: "Salvar como Markdown…"
            case .openMarkdown: "Abrir Markdown…"
            case .review: "Abrir em foco"
            case .rename: "Renomear…"
            case .takeOff: "Remover do canvas"
            }
        }

        fileprivate var icon: DeskIcon {
            switch self {
            case .convert(let kind): kind.mark
            case .addReminder, .removeReminder: .ringing
            case .delete: .close
            case .takeOff: .trash
            case .saveCopy: .save
            case .openMarkdown: .note
            case .rename: .pencil
            case .review: .fit
            }
        }

        /// Only what does something to this note. One that cannot be read may only leave.
        static func all(for note: Note?, withFiles: Bool = false) -> [Option] {
            guard let note else { return [.delete] }
            return [.convert(to: note.kind == .tasks ? .text : .tasks), note.reminder == nil ? .addReminder : .removeReminder]
                + (withFiles ? [.saveCopy, .openMarkdown] : []) + [.delete]
        }

        /// `nil` while nobody knows what the person had written in it.
        static func all(forFile state: MarkdownState?) -> [Option] {
            guard let state else { return [.openMarkdown, .takeOff] }
            let hasFile = state.note.text != nil && state.note.trouble == nil
            return [.review] + (hasFile ? [.rename] : []) + [.openMarkdown, .takeOff]
        }
    }

    let card: DialogCard
    let title: TextLabel
    let closeButton: IconButton
    let rows: [NoteOptionRow]
    /// Where the dots are, in points of this view.
    private let anchor: () -> CGPoint
    /// The first row gets the keyboard at once, and its ring. Without this, only after Tab or an arrow.
    private let isFromKeyboard: Bool
    private let onAnswer: (Option?) -> Void

    init(
        _ options: [Option], isFromKeyboard: Bool, theme: Theme, anchor: @escaping () -> CGPoint,
        onAnswer: @escaping (Option?) -> Void
    ) {
        self.anchor = anchor
        self.isFromKeyboard = isFromKeyboard
        self.onAnswer = onAnswer
        // Its rows paint themselves whole.
        card = DialogCard(theme: theme, isPlain: true)
        title = TextLabel("Opções da nota", font: Fonts.menuTitle, color: Tokens.of(theme).text.ns)
        closeButton = IconButton(.close, size: Metrics.Modal.close, label: "Fechar", theme: theme)
        rows = options.map { NoteOptionRow($0, theme: theme) }
        super.init(theme: theme)
        setAccessibilityLabel(title.text)
        card.addSubview(title)
        card.addSubview(closeButton)
        closeButton.onClick = { onAnswer(nil) }
        for row in rows {
            row.onClick = { [option = row.option] in onAnswer(option) }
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
        closeButton.apply(theme)
        rows.forEach { $0.apply(theme) }
    }

    override func layout() {
        super.layout()
        typealias O = Metrics.NoteOptions
        typealias M = Metrics.Menu
        typealias C = Metrics.Modal
        card.radius = Metrics.Radius.dialog
        let size = CGSize(width: O.width, height: O.header + CGFloat(rows.count) * M.row + M.padding)
        let middle = anchor()
        func start(_ middle: CGFloat, _ length: CGFloat, in whole: CGFloat) -> CGFloat {
            max(0, min(max(O.margin, middle - length / 2), whole - O.margin - length)).rounded()
        }
        card.frame = CGRect(
            origin: CGPoint(x: start(middle.x, size.width, in: bounds.width), y: start(middle.y, size.height, in: bounds.height)),
            size: size
        )
        closeButton.frame = CGRect(
            x: size.width - C.closeInset - (C.close + C.closeHit) / 2, y: O.titleMiddle - C.closeHit / 2, width: C.closeHit,
            height: C.closeHit
        )
        title.place(x: O.titleX, midY: O.titleMiddle, width: closeButton.frame.minX - O.titleX)
        for (i, row) in rows.enumerated() {
            row.frame = CGRect(x: M.padding, y: O.header + CGFloat(i) * M.row, width: size.width - M.padding * 2, height: M.row)
        }
        arrive(card)
    }

    // MARK: Keyboard and mouse

    override var acceptsFirstResponder: Bool { true }
    override func takeKeyboard() { window?.makeFirstResponder(isFromKeyboard ? rows.first : self) }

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

/// A row of a menu: the pointer and the keyboard mark it the same way, and the ring of the keyboard is inside its place.
final class NoteOptionRow: Clickable {
    let option: NoteOptionsView.Option
    private let label: TextLabel
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(_ option: NoteOptionsView.Option, theme: Theme) {
        self.option = option
        tokens = .of(theme)
        label = TextLabel(option.title, font: Fonts.control, color: tokens.text.ns)
        focusOutline = FocusOutline(color: tokens.accent.ns)
        super.init(label: option.title)
        setAccessibilityRole(.menuItem)
        label.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [focusOutline, face, label] { addSubview(view) }
        showColors()
    }

    private var isDelete: Bool { option == .delete }
    private var hasKeyboard: Bool { !focusOutline.isHidden }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        showColors()
    }

    private func showColors() {
        label.color = (isDelete ? tokens.error : tokens.text).ns
        face.needsDisplay = true
    }

    override func hoverChanged() { face.needsDisplay = true }
    override func pressChanged() { face.needsDisplay = true }

    override func layout() {
        super.layout()
        typealias M = Metrics.Menu
        focusOutline.frame = bounds
        face.frame = bounds
        let x = M.rowPadding + M.icon + M.iconGap
        label.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x - M.rowPadding))
    }

    private func drawFace() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        typealias M = Metrics.Menu
        let shape = bounds.insetBy(dx: Metrics.focus, dy: Metrics.focus), radius = shape.height / 2
        // Whole, so that the ring does not show through.
        context.addPath(Surface.path(shape, radius: radius))
        context.setFillColor(tokens.dialogBackground.ns.cgColor)
        context.fillPath()
        let isMarked = isHovered || hasKeyboard
        if isMarked {
            let state: Surface.State = look == .pressed ? .pressed : .normal
            Surface.of(.subtle, tokens.theme, state: state, options: .current).draw(in: shape, radius: radius, context: context)
        }
        option.icon.draw(
            in: CGRect(x: M.rowPadding, y: (bounds.height - M.icon) / 2, width: M.icon, height: M.icon),
            color: (isDelete ? tokens.error : isMarked ? tokens.blue : tokens.secondary).ns, context: context
        )
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        face.needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        face.needsDisplay = true
        return super.resignFirstResponder()
    }
}
