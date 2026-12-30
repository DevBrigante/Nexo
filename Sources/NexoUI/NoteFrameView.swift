import AppKit
import NexoCanvas
import NexoProtocol

/// A note on the canvas: what it is on top, what the person wrote inside. It only shows and tells. `NoteFlow` keeps the text.
final class NoteFrameView: ElementFrameView {
    static let element = CanvasElement(kind: .other("note"), minimumSize: Metrics.Note.minimum)
    static let type = ElementType(
        element: element,
        tool: ElementTool(icon: .note, label: "Nota", help: "Clique e arraste no canvas para desenhar a área de uma nota")
    ) { NoteFrameView($0, $1) }

    enum Action: Equatable {
        case write(String, [Note.Edit] = [])
        case setDone(Bool, line: Int)
        /// The marks as they were, when what was written is taken back.
        case restoreDone(Set<Int>)
        case show(Note.Kind)
        case showOptions(fromKeyboard: Bool)
        /// The person clicked the time of the reminder.
        case changeReminder
        case open(URL)
        /// What they wanted to write is more than fits.
        case full
    }

    var onAction: ((Action) -> Void)?
    let paper: NotePaper
    let name: TextLabel
    let dotsButton: NoteButton
    let tools: NoteTools
    private var tokens: Tokens
    private(set) var note: Note
    private(set) var problem: NoteBook.Problem?
    /// The one this note is of. Another project may have a note with the same id.
    var project: UUID?
    private lazy var face = FaceView { [unowned self] in drawFace() }

    var text: NoteTextView { paper.text }

    /// The app is leaving, and nothing else is written.
    var isHeld: Bool {
        get { paper.isHeld }
        set { paper.isHeld = newValue }
    }

    init(_ node: CanvasNode, _ theme: Theme) {
        note = Note(id: node.id)
        tokens = .of(theme)
        paper = NotePaper(theme: theme)
        name = TextLabel(font: Fonts.noteKind, color: tokens.noteText.ns)
        dotsButton = NoteButton(.dots, size: Metrics.Note.icon, label: "Opções da nota", theme: theme)
        tools = NoteTools(theme: theme)
        super.init(
            Self.element, id: node.id, content: paper, headerHeight: Metrics.Note.header, radius: Metrics.Note.radius,
            theme: theme
        )
        for view in [face, paper, name, dotsButton] { addSubview(view) }
        applyShadow(tokens, Metrics.Note.shadow)
        dotsButton.onClick = { [weak self] in self?.onAction?(.showOptions(fromKeyboard: false)) }
        tools.onPick = { [weak self] in self?.onAction?(.show($0)) }
        paper.onSetDone = { [weak self] in self?.setDone($0, line: $1) }
        paper.onAddLine = { [weak self] in
            // The canvas gives the keyboard, as with a click in the text.
            self?.onClick?()
            self?.text.addLine()
        }
        paper.onReminder = { [weak self] in self?.onAction?(.changeReminder) }
        listenToText()
        showNote()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func listenToText() {
        text.onClick = { [weak self] in self?.onClick?() }
        text.onLeave = { [weak self] in self?.onLeave?() }
        text.onFocusChange = { [weak self] in
            self?.isFocused = $0
            self?.paper.placeBoxes()
            if $0 { self?.onTakeKeyboard?() }
        }
        text.onTyping = { [weak self] in self?.onTyping?() }
        text.onSelect = { [weak self] in self?.paper.placeBoxes() }
        text.accepts = { [weak self] in self?.note.accepts($0) ?? false }
        text.onWrite = { [weak self] in self?.onAction?(.write($0, $1)) }
        text.onFull = { [weak self] in self?.onAction?(.full) }
        text.onOpenLink = { [weak self] in self?.onAction?(.open($0)) }
        text.onToggleTask = { [weak self] line in
            guard let self, note.isTask(line) else { return }
            setDone(!note.done.contains(line), line: line)
        }
        text.onLoseMarks = { [weak self] in
            if let self, !note.done.isEmpty { undoMarks(note.done) }
        }
    }

    /// `problem` is why there is no text to show.
    func show(_ note: Note, problem: NoteBook.Problem? = nil, now: WallTime) {
        self.note = note
        self.problem = problem
        paper.reminder.text = note.reminder.map { ReminderText.label($0, now: now) } ?? ""
        showNote()
    }

    private func showNote() {
        paper.show(note, problem: problem)
        name.text = isUntitled ? "Sem título" : note.kind.name
        name.font = isUntitled ? Fonts.noteUntitled : Fonts.noteKind
        dotsButton.isHidden = !hasOptions
        tools.kind = note.kind
        updateAccessibility()
        needsLayout = true
        face.needsDisplay = true
    }

    /// Nothing can be done to a file that this version cannot read.
    var hasOptions: Bool { problem == nil || problem == .damaged }

    private var isUntitled: Bool { problem == nil && note.kind == .text && note.isBlank }

    // MARK: Marks

    private func setDone(_ isDone: Bool, line: Int) {
        undoMarks(note.done)
        onAction?(.setDone(isDone, line: line))
    }

    /// ⌘Z in the text also brings these back.
    private func undoMarks(_ marks: Set<Int>) {
        text.undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated {
                view.undoMarks(view.note.done)
                view.onAction?(.restoreDone(marks))
            }
        }
    }

    // MARK: Of the canvas

    override var spokenName: String {
        if problem == .notReadYet { return "Nota sendo aberta" }
        guard problem == nil else { return "Nota que não pôde ser lida" }
        let title = note.shownTitle, progress = note.progress
        let count = note.kind == .tasks && progress.total > 0 ? "\(progress.done) de \(progress.total) concluídas" : nil
        let time = note.reminder == nil ? nil : paper.reminder.text
        return [note.kind.name, title.isEmpty ? "sem título" : title, count, time].compactMap(\.self).joined(separator: ", ")
    }

    override func searchItem(in place: String?) -> SearchItem? {
        let title = note.shownTitle
        return SearchItem(
            target: .element(elementID), kind: .element, icon: .symbol(note.kind.icon),
            title: problem != nil ? spokenName : title.isEmpty ? "Nota sem título" : title,
            subtitleLeading: place, subtitleTrailing: "",
            // Each letter typed goes through all of this, in every note.
            searchableContext: note.isBlank ? nil : String(note.text.prefix(4000)), action: .element(elementID)
        )
    }

    override func updateAccessibility() {
        super.updateAccessibility()
        text.setAccessibilityLabel(spokenName)
    }

    /// While a word is being composed the key is of whoever composes it.
    override var takesEsc: Bool { text.hasMarkedText() }
    override var toolsBelow: NSView? { problem == nil ? tools : nil }

    override func contentCursor(at point: CGPoint) -> NSCursor? {
        paper.isText(at: convert(point, to: paper)) ? nil : .arrow
    }

    override func takeKeyboard() { window?.makeFirstResponder(text) }
    private var buttons: [Clickable] { [dotsButton] + paper.buttons }
    override func updateHover() { buttons.forEach { $0.updateHover() } }
    override func findPointer() { buttons.forEach { $0.findPointer() } }
    override func scroll(by delta: CGSize, at point: CGPoint) { paper.scroll(by: delta.height) }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        tokens = .of(theme)
        name.color = tokens.noteText.ns
        dotsButton.apply(theme)
        tools.apply(theme)
        paper.apply(theme)
        applyShadow(tokens, Metrics.Note.shadow)
        face.needsDisplay = true
    }

    // MARK: Drawing

    override func layout() {
        super.layout()
        typealias N = Metrics.Note
        face.frame = bounds
        paper.frame = CGRect(x: 0, y: N.header, width: bounds.width, height: max(0, bounds.height - N.header))
        let highlight = Metrics.TerminalFrame.highlight
        dotsButton.frame = CGRect(
            x: bounds.width - N.dotsInset + (N.icon - highlight.width) / 2, y: (N.header - highlight.height) / 2,
            width: highlight.width, height: highlight.height
        )
        name.place(x: N.nameX, midY: N.header / 2, width: max(0, dotsButton.frame.minX - N.nameX))
    }

    private func drawFace() {
        typealias N = Metrics.Note
        let shape = NSBezierPath(roundedRect: bounds, xRadius: N.radius, yRadius: N.radius)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        tokens.notePaper.ns.setFill()
        bounds.fill()
        tokens.noteHeader.ns.setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: N.header).fill()
        NSGraphicsContext.restoreGraphicsState()
        tokens.noteBorder.ns.setStroke()
        let inset = Metrics.border / 2
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: N.radius - inset, yRadius: N.radius - inset
        ).stroke()
        note.kind.icon.draw(
            in: CGRect(x: N.iconX, y: (N.header - N.icon) / 2, width: N.icon, height: N.icon), color: tokens.noteAccent.ns
        )
    }
}

extension Note {
    /// The title for everywhere that is not the note itself: the card and the form of a reminder, the search, VoiceOver and the
    /// notifications of the Mac.
    var shownTitle: String { CleanName.clean(title).trimmingCharacters(in: .whitespaces) }
}

extension Note.Kind {
    var name: String {
        switch self {
        case .text: "Nota"
        case .tasks: "Tarefas"
        case .reminder: "Lembrete"
        }
    }

    var icon: Icon {
        switch self {
        case .text: .note
        case .tasks: .tasks
        case .reminder: .bell
        }
    }
}

/// An icon in the color of the note.
final class NoteButton: Clickable {
    private let icon: Icon
    private let size: CGFloat
    private var tokens: Tokens

    init(_ icon: Icon, size: CGFloat, label: String, theme: Theme) {
        self.icon = icon
        self.size = size
        tokens = .of(theme)
        super.init(label: label)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            tokens.closeHighlight.ns.setFill()
            let radius = Metrics.TerminalFrame.highlightRadius
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let margin = (bounds.width - size) / 2
        icon.draw(in: bounds.insetBy(dx: margin, dy: margin), color: tokens.noteAccent.ns)
    }
}
