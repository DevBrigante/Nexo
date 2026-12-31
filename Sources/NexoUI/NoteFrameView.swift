import AppKit
import NexoCanvas
import NexoProtocol

/// A note on the canvas: what it is on top, what the person wrote inside. It only shows and tells. `NoteFlow` keeps the text.
final class NoteFrameView: PaperFrameView {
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
        /// The person deleted the note from the canvas with Delete.
        case delete
        /// The person clicked the time of the reminder.
        case changeReminder
        case open(URL)
        /// What they wanted to write is more than fits.
        case full
    }

    var onAction: ((Action) -> Void)?
    let tools: NoteTools
    private(set) var note: Note
    private(set) var problem: NoteBook.Problem?

    init(_ node: CanvasNode, _ theme: Theme) {
        note = Note(id: node.id)
        tools = NoteTools(theme: theme)
        super.init(Self.element, id: node.id, paper: NotePaper(theme: theme), theme: theme)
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
        tools.kind = note.kind
        changed()
    }

    /// Nothing can be done to a file that this version cannot read.
    override var hasOptions: Bool { problem == nil || problem == .damaged }
    override func showOptions(fromKeyboard: Bool) { onAction?(.showOptions(fromKeyboard: fromKeyboard)) }
    override var icon: Icon { note.kind.icon }
    override var mark: DeskIcon { note.kind.mark }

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

    override var toolsBelow: NSView? { problem == nil ? tools : nil }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        tools.apply(theme)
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

    /// On the note itself, and in what is about it.
    var mark: DeskIcon {
        switch self {
        case .text: .note
        case .tasks: .tasks
        case .reminder: .bell
        }
    }
}
