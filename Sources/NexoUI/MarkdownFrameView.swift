import AppKit
import NexoCanvas
import NexoProtocol

/// A Markdown file on the canvas, with its letters as they are. It only shows and tells: `MarkdownFlow` has the file.
final class MarkdownFrameView: PaperFrameView {
    static let element = CanvasElement(kind: .other("markdown"), minimumSize: Metrics.Note.minimum)
    /// Without a tool: the person opens a file, and does not draw one.
    static let type = ElementType(element: element) { MarkdownFrameView($0, $1) }

    enum Action: Equatable {
        case write(String, [Note.Edit] = [])
        case showOptions(fromKeyboard: Bool)
        /// The person removed the Markdown frame from the canvas with Delete, keeping the file.
        case takeOff
        case open(URL)
        /// What they wanted to write is more than fits.
        case full
    }

    var onAction: ((Action) -> Void)?
    /// The one the layout has.
    let file: FileReference?
    private(set) var state = MarkdownState()
    private var fileName: String

    init(_ node: CanvasNode, _ theme: Theme) {
        file = node.file
        fileName = node.file?.name ?? ""
        super.init(Self.element, id: node.id, paper: NotePaper(look: .file, theme: theme), theme: theme)
        name.font = Fonts.noteUntitled
        text.accepts = { [weak self] in self?.state.note.text?.accepts($0) ?? false }
        text.onWrite = { [weak self] in self?.onAction?(.write($0, $1)) }
        text.onFull = { [weak self] in self?.onAction?(.full) }
        text.onOpenLink = { [weak self] in self?.onAction?(.open($0)) }
        show(state, name: fileName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: MarkdownState, name fileName: String) {
        self.state = state
        self.fileName = CleanName.clean(fileName)
        name.text = self.fileName
        paper.show(state, id: elementID)
        changed()
    }

    override func showOptions(fromKeyboard: Bool) { onAction?(.showOptions(fromKeyboard: fromKeyboard)) }

    override var spokenName: String {
        let isUnreadable = state.note.text == nil && state.note.trouble != nil
        return "Nota \(fileName)" + (isUnreadable ? ", não pôde ser lida" : "")
    }

    override func searchItem(in place: String?) -> SearchItem? {
        SearchItem(
            target: .element(elementID), kind: .element, icon: .symbol(icon), title: fileName, subtitleLeading: place,
            subtitleTrailing: "", searchableContext: state.note.text.map { String($0.text.prefix(4000)) },
            action: .element(elementID)
        )
    }
}

extension NotePaper {
    func show(_ state: MarkdownState, id: UUID) {
        let text = state.note.text
        show(
            Note(id: id, text: text?.text ?? ""), reason: text == nil ? state.reason : "",
            isOpening: text == nil && state.reason.isEmpty, mayWrite: state.note.mayWrite
        )
    }
}
