import AppKit
import NexoCanvas
import NexoProtocol

/// What is inside a note: the text, the boxes of the tasks beside it, and what goes at the bottom.
final class NotePaper: NSView {
    var onSetDone: ((_ isDone: Bool, _ line: Int) -> Void)?
    /// The person clicked the time of the reminder.
    var onReminder: (() -> Void)?
    /// They want to write another task.
    var onAddLine: (() -> Void)?

    let text: NoteTextView
    let scrollView = NSScrollView()
    /// Why the text does not show.
    let message: TextLabel
    let reminder: NoteLineButton
    let addButton: NoteLineButton
    let count: TextLabel
    /// Of the lines in view.
    private(set) var boxes: [TaskBox] = []
    /// In an empty note, what to do with it. Before the disk answers, that it is on its way.
    let placeholder: TextLabel
    private static let hint = "Escreva uma nota…"
    private let line = LineView()
    private let look: NoteTextView.Look
    /// Owns the text view. See `NoteTextView.init`.
    private let storage = NSTextStorage()
    private var theme: Theme
    private var note: Note?
    /// There is a text to see, and the person may change it.
    private var isReadable = true, mayWrite = true
    var isHeld = false { didSet { text.isEditable = isReadable && mayWrite && !isHeld } }
    private var isList: Bool { note?.kind == .tasks && isReadable }

    init(look: NoteTextView.Look = NoteTextView.Look(), theme: Theme) {
        typealias N = Metrics.Note
        let tokens = Tokens.of(theme)
        self.theme = theme
        self.look = look
        text = NoteTextView(storage: storage, look: look, theme: theme)
        message = TextLabel(font: Fonts.noteText, color: tokens.noteText.ns, lines: 5)
        reminder = NoteLineButton(.clock, theme: theme)
        addButton = NoteLineButton(.plus, theme: theme)
        count = TextLabel(font: Fonts.noteBar, color: tokens.noteAccent.ns)
        placeholder = TextLabel(Self.hint, font: Fonts.noteText, color: tokens.noteFaint.ns)
        super.init(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = text
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        for view in [scrollView, placeholder, message, line, reminder, addButton, count] { addSubview(view) }
        // The text says it.
        placeholder.setAccessibilityElement(false)
        addButton.text = "Adicionar item"
        addButton.onClick = { [weak self] in self?.onAddLine?() }
        reminder.onClick = { [weak self] in self?.onReminder?() }
        line.color = tokens.noteLine.ns
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ note: Note, problem: NoteBook.Problem?) {
        let reason = switch problem {
        case .damaged: "O arquivo desta nota está danificado. Ele foi guardado como estava."
        case .unreadable: "O Mac não deixou ler esta nota. Nada foi apagado."
        case .newerVersion: "Esta nota é de uma versão mais nova do Nexo. Nada foi alterado."
        case .notReadYet, nil: ""
        }
        show(note, reason: reason, isOpening: problem == .notReadYet)
    }

    /// `reason` is why there is no text to see.
    func show(_ note: Note, reason: String = "", isOpening: Bool = false, mayWrite: Bool = true) {
        self.note = note
        self.mayWrite = mayWrite
        isReadable = reason.isEmpty && !isOpening
        message.text = reason
        message.isHidden = reason.isEmpty
        text.isEditable = isReadable && mayWrite && !isHeld
        text.show(note.text)
        text.show(isList: note.kind == .tasks, done: note.done)
        placeholder.text = isOpening ? "Abrindo a nota…" : Self.hint
        placeholder.isHidden = !isOpening && !(isReadable && mayWrite && text.string.isEmpty)
        let progress = note.progress
        count.text = progress.total > 0 ? "\(progress.done) / \(progress.total)" : ""
        count.accessibleText = progress.total > 0 ? "\(progress.done) de \(progress.total) concluídas" : nil
        needsLayout = true
        placeBoxes()
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        let tokens = Tokens.of(theme)
        text.apply(theme)
        message.color = tokens.noteText.ns
        count.color = tokens.noteAccent.ns
        placeholder.color = tokens.noteFaint.ns
        line.color = tokens.noteLine.ns
        [reminder, addButton].forEach { $0.apply(theme) }
        boxes.forEach { $0.apply(theme) }
    }

    var buttons: [Clickable] { boxes + [reminder, addButton] }

    /// Where the text sets the cursor by itself.
    func isText(at point: CGPoint) -> Bool { isReadable && scrollView.frame.contains(point) }

    // MARK: Scroll

    func scroll(by height: CGFloat) {
        let clip = scrollView.contentView
        var area = clip.bounds
        area.origin.y -= height
        clip.scroll(to: clip.constrainBoundsRect(area).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    @objc private func scrolled() { placeBoxes() }

    // MARK: Layout

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias N = Metrics.Note
        var bottom = bounds.height
        let showsList = isList && bottom - N.bar >= N.minText
        if showsList { bottom -= N.bar }
        for view in [addButton, count] { view.isHidden = !showsList }
        let end = bounds.width - N.textX, listMiddle = bottom + N.bar / 2
        // It starts at the same place while it fits there, so that it does not move as the tasks get done.
        let countWidth = count.naturalWidth, countX = min(bounds.width - N.countInset, end - countWidth)
        count.place(x: countX, midY: listMiddle, width: countWidth)
        addButton.place(midY: listMiddle, end: countX)

        let showsReminder = note?.reminder != nil && isReadable && bottom - N.bar >= N.minText
        if showsReminder { bottom -= N.bar }
        reminder.isHidden = !showsReminder
        reminder.place(midY: bottom + N.bar / 2, end: end)
        // One line, above all that is at the bottom.
        line.isHidden = !showsList && !showsReminder
        line.frame = CGRect(x: N.textX, y: bottom, width: max(0, bounds.width - N.textX * 2), height: Metrics.border)

        scrollView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bottom)
        // A click under the last line is for the text too.
        text.minSize = CGSize(width: 0, height: bottom)
        text.setFrameSize(CGSize(width: bounds.width, height: max(bottom, text.frame.height)))
        text.sizeToFit()
        let width = max(0, bounds.width - look.textX * 2), hintX = look.textX + N.placeholderX - N.textX
        placeholder.place(
            x: hintX, midY: look.textTop + N.placeholderMiddle - N.textTop, width: max(0, bounds.width - look.textX - hintX),
            isExact: true
        )
        message.frame = CGRect(x: look.textX, y: look.textTop, width: width, height: message.height(forWidth: width))
        placeBoxes()
    }

    /// One beside each task in view, and beside the empty line where the next one is about to be written.
    func placeBoxes() {
        // Who changes the text places them again when it is done.
        guard text.hasLinesOfText else { return }
        typealias N = Metrics.Note
        let rows = !isList ? [] : text.visibleRows().filter { row in
            row.line > 0 && (!text.isBlank(row.line) || (row.line == text.currentLine && window?.firstResponder === text))
        }
        while boxes.count > rows.count { boxes.removeLast().removeFromSuperview() }
        while boxes.count < rows.count {
            let box = TaskBox(theme: theme)
            text.addSubview(box)
            boxes.append(box)
        }
        let half = Fonts.naturalLineHeight(of: Fonts.noteText) / 2
        for (box, row) in zip(boxes, rows) {
            let isBlank = text.isBlank(row.line), isDone = note?.done.contains(row.line) == true
            box.show(isDone: isDone, isEnabled: !isBlank, name: isBlank ? "Nova tarefa" : text.text(of: row.line))
            box.onClick = { [weak self] in self?.onSetDone?(!isDone, row.line) }
            let size = N.boxTarget
            box.frame = CGRect(
                x: N.boxMiddle - size.width / 2, y: row.row.minY + half - size.height / 2, width: size.width, height: size.height
            )
        }
    }
}

/// The box of a task. What it is about is beside it.
final class TaskBox: Clickable {
    private(set) var isDone = false
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(label: "")
        setAccessibilityRole(.checkBox)
    }

    func show(isDone: Bool, isEnabled: Bool, name: String) {
        self.isEnabled = isEnabled
        self.isDone = isDone
        setAccessibilityLabel(CleanName.clean(name))
        setAccessibilityValue(NSNumber(value: isDone))
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        typealias N = Metrics.Note
        let area = CGRect(x: (bounds.width - N.box) / 2, y: (bounds.height - N.box) / 2, width: N.box, height: N.box)
        if isDone {
            context.addPath(Surface.path(area, radius: N.boxRadius))
            context.setFillColor(tokens.noteAccent.ns.cgColor)
            context.fillPath()
            let margin = (N.box - N.check) / 2
            DeskIcon.check.draw(in: area.insetBy(dx: margin, dy: margin), color: tokens.noteCheck.ns, context: context)
        } else {
            let half = N.boxBorder / 2
            context.addPath(Surface.path(area.insetBy(dx: half, dy: half), radius: N.boxRadius - half))
            // The one of a task that is still to be written is there, and does nothing.
            context.setStrokeColor(tokens.noteBox.ns(isEnabled ? 1 : Surface.disabledOpacity).cgColor)
            context.setLineWidth(N.boxBorder)
            context.strokePath()
        }
    }
}

/// An icon and a few words at the bottom of a note, which do something.
final class NoteLineButton: Clickable {
    let label: TextLabel
    private let icon: DeskIcon
    private var tokens: Tokens

    init(_ icon: DeskIcon, theme: Theme) {
        self.icon = icon
        tokens = .of(theme)
        label = TextLabel(font: Fonts.noteBar, color: tokens.noteAccent.ns)
        super.init(label: "")
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    var text: String {
        get { label.text }
        set {
            label.text = newValue
            setAccessibilityLabel(newValue)
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        label.color = tokens.noteAccent.ns
        needsDisplay = true
    }

    /// In the paper, where the icon starts with the text of the note. It ends before `end`.
    func place(midY: CGFloat, end: CGFloat) {
        typealias N = Metrics.Note
        let margin = N.barMargin, height = Metrics.Button.frame, textX = N.barTextX - N.textX + margin
        let width = min(label.naturalWidth, max(0, end - N.barTextX - margin))
        frame = CGRect(x: N.textX - margin, y: midY - height / 2, width: textX + width + margin, height: height)
        label.place(x: textX, midY: height / 2, width: width)
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias N = Metrics.Note
        // The paper is light in both themes.
        if let highlight = Surface.pointer(look, .light) {
            highlight.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        icon.draw(
            in: CGRect(x: N.barMargin, y: (bounds.height - N.barIcon) / 2, width: N.barIcon, height: N.barIcon),
            color: tokens.noteAccent.ns
        )
    }
}

/// Under the note in use, to choose what it is.
final class NoteTools: NSView {
    var onPick: ((Note.Kind) -> Void)?
    var kind = Note.Kind.text { didSet { for button in buttons { button.isActive = button.kind == kind } } }
    let buttons: [NoteKindButton]
    private let face: SurfaceView

    init(theme: Theme) {
        typealias T = Metrics.NoteTools
        face = SurfaceView(.menu, theme: theme)
        buttons = [
            NoteKindButton(.text, title: "Texto", theme: theme), NoteKindButton(.tasks, title: "Tarefas", theme: theme),
            NoteKindButton(.reminder, title: "Lembrete", theme: theme),
        ]
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Ferramentas da nota")
        addSubview(face)
        var x = T.inset
        for button in buttons {
            let width = button.naturalWidth
            button.frame = CGRect(x: x, y: (T.height - T.choice) / 2, width: width, height: T.choice)
            x += width
            button.isActive = button.kind == kind
            button.onClick = { [weak self, kind = button.kind] in self?.onPick?(kind) }
            addSubview(button)
        }
        setFrameSize(CGSize(width: x + T.inset, height: T.height))
        face.frame = bounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        face.theme = theme
        buttons.forEach { $0.apply(theme) }
    }

    override var isFlipped: Bool { true }
}

final class NoteKindButton: Clickable {
    let kind: Note.Kind
    var isActive = false {
        didSet {
            setAccessibilityValue(isActive ? 1 : 0)
            showColors()
        }
    }
    private let label: TextLabel
    private var tokens: Tokens

    init(_ kind: Note.Kind, title: String, theme: Theme) {
        self.kind = kind
        tokens = .of(theme)
        label = TextLabel(title, font: Fonts.control, color: tokens.secondary.ns)
        super.init(label: title)
        setAccessibilitySubrole(.toggle)
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    /// With what it says whole.
    var naturalWidth: CGFloat {
        typealias T = Metrics.NoteTools
        return (T.choicePadding * 2 + T.icon + T.iconGap + label.naturalWidth).rounded(.up)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        showColors()
    }

    private func showColors() {
        label.color = (isActive ? tokens.text : tokens.secondary).ns
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        typealias T = Metrics.NoteTools
        let x = T.choicePadding + T.icon + T.iconGap
        label.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x - T.choicePadding))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        typealias T = Metrics.NoteTools
        if isActive {
            Surface.of(.subtle, tokens.theme, state: look, options: .current).draw(in: bounds, radius: bounds.height / 2, context: context)
        } else if let highlight = Surface.pointer(look, tokens.theme) {
            context.addPath(Surface.path(bounds, radius: bounds.height / 2))
            context.setFillColor(highlight.ns.cgColor)
            context.fillPath()
        }
        kind.mark.draw(
            in: CGRect(x: T.choicePadding, y: (bounds.height - T.icon) / 2, width: T.icon, height: T.icon),
            color: (isActive ? tokens.blue : tokens.secondary).ns, context: context
        )
    }
}
