import AppKit
import NexoCanvas
import NexoStorage

/// Asks for the name of a Markdown file: another one for it, or the one of a copy and where it goes. It only shows and reports.
final class MarkdownNameDialog: CardModalView {
    enum Kind: Equatable {
        case rename
        case copy(folder: String)
    }

    struct Answer: Equatable {
        var name: MarkdownName
        /// Of a copy.
        var folder: String?
    }

    /// Where the person wants the copy. `nil` when they gave up.
    var chooseFolder: () async -> String? = { nil }
    /// To VoiceOver.
    var announce: (String) -> Void = { _ in }
    let field: FormField
    let folder: ChoiceField
    let nameProblem: TextLabel
    let folderProblem: TextLabel
    let help: TextLabel
    private let nameLabel: TextLabel
    private let folderLabel: TextLabel
    private let kind: Kind
    private let old: String
    private let describe: (String) -> String
    private let clipboard: any Clipboard
    private let onAnswer: (Answer?) -> Void
    /// Of a copy.
    private(set) var chosenFolder: String?
    /// The disk has not answered yet.
    private var isWaiting = false
    private var isCopy: Bool { kind != .rename }

    /// `describe` is how the person reads a folder.
    init(
        _ kind: Kind, name: String, clipboard: any Clipboard, theme: Theme, describe: @escaping (String) -> String = { $0 },
        onAnswer: @escaping (Answer?) -> Void
    ) {
        let tokens = Tokens.of(theme), secondary = tokens.secondary.ns, isCopy = kind != .rename
        self.kind = kind
        self.clipboard = clipboard
        self.describe = describe
        self.onAnswer = onAnswer
        old = name
        let title = isCopy ? "Nome" : "Nome do arquivo"
        nameLabel = TextLabel(title, font: Fonts.fieldLabel, color: secondary)
        folderLabel = TextLabel("Onde", font: Fonts.fieldLabel, color: secondary)
        field = FormField(label: title, placeholder: "Nome da nota", theme: theme)
        folder = ChoiceField(label: "Onde", theme: theme)
        nameProblem = TextLabel(font: Fonts.fieldLabel, color: tokens.error.ns)
        folderProblem = TextLabel(font: Fonts.fieldLabel, color: tokens.error.ns)
        help = TextLabel(
            isCopy ? "Alterações futuras ficam apenas na nota local." : "Os vínculos existentes serão mantidos.",
            font: isCopy ? Fonts.reminderHelp : Fonts.fieldLabel, color: secondary
        )
        super.init(
            title: isCopy ? "Salvar uma cópia" : "Renomear nota", back: "Cancelar", confirm: isCopy ? "Salvar cópia" : "Renomear",
            theme: theme
        ) { onAnswer(nil) }
        for label in [nameLabel, folderLabel] { label.setAccessibilityElement(false) }
        for view in [nameLabel, field, nameProblem, help] { card.addSubview(view) }
        if case .copy(let folder) = kind {
            for view in [folderLabel, self.folder, folderProblem] { card.addSubview(view) }
            choose(folder)
        }
        field.text = name
        field.onChange = { [weak self] _ in self?.check() }
        field.onConfirm = { [weak self] in self?.confirm() }
        field.onCancel = { onAnswer(nil) }
        field.onTab = { [weak self] in self?.moveFocus(by: $0) }
        folder.onClick = { [weak self] in self?.askFolder() }
        confirmButton.onClick = { [weak self] in self?.confirm() }
    }

    /// The help under a copy is about a note that is not a file.
    func setHelp(_ text: String) { help.text = text }

    private func choose(_ path: String) {
        chosenFolder = path
        folder.text = describe(path)
        folderProblem.text = ""
        folder.isWrong = false
    }

    private func askFolder() {
        guard !isWaiting else { return }
        Task { [weak self, chooseFolder] in
            guard let path = await chooseFolder() else { return }
            self?.choose(path)
            // What was wrong with the name may have been about the other folder.
            self?.check()
        }
    }

    // MARK: Answer

    private var name: Result<MarkdownName, MarkdownName.Problem> {
        do throws(MarkdownName.Problem) {
            return .success(try MarkdownName(field.text, inPlaceOf: old))
        } catch {
            return .failure(error)
        }
    }

    private func check() {
        let problem = if case .failure(let problem) = name { MarkdownProblem.text(problem) } else { "" }
        tell(problem)
        setConfirm(isEnabled: problem.isEmpty && !isWaiting)
    }

    private func tell(_ problem: String) {
        let isNew = !problem.isEmpty && problem != nameProblem.text
        nameProblem.text = problem
        field.isWrong = !problem.isEmpty
        // Without a copy it is in the same place.
        help.isHidden = !isCopy && !problem.isEmpty
        if isNew { announce(problem) }
    }

    private func confirm() {
        guard !isWaiting else { return }
        guard case .success(let name) = name else { return check() }
        isWaiting = true
        setConfirm(isEnabled: false)
        onAnswer(Answer(name: name, folder: chosenFolder))
    }

    /// The disk did not take it, and the person may try something else.
    func fail(_ problem: UserFile.Problem) {
        isWaiting = false
        let isAboutName = [.taken, .badName].contains(problem) || !isCopy, text = MarkdownProblem.text(problem)
        if isAboutName {
            tell(text)
        } else {
            folderProblem.text = text
            folder.isWrong = true
            announce(text)
        }
        // The same name would find the same file.
        setConfirm(isEnabled: ![.taken, .badName].contains(problem))
        window?.makeFirstResponder(isAboutName ? field.field : folder)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        field.apply(theme)
        folder.apply(theme)
        for label in [nameLabel, folderLabel, help] { label.color = tokens.secondary.ns }
        for label in [nameProblem, folderProblem] { label.color = tokens.error.ns }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias M = Metrics.MarkdownName
        let size = isCopy ? M.copySize : M.renameSize, width = size.width - M.x * 2
        placeCard(size, aboveMiddle: isCopy ? M.copyAboveMiddle : M.renameAboveMiddle, titleX: M.titleX)
        field.frame = CGRect(x: M.x, y: isCopy ? M.nameTop : M.renameTop, width: width, height: M.fieldHeight)
        nameLabel.place(x: M.x, midY: field.frame.minY - M.labelAbove, width: width)
        nameProblem.place(
            x: M.x, midY: isCopy ? field.frame.maxY + M.problemBelow : M.renameHelpMiddle, width: width
        )
        folder.frame = CGRect(x: M.x, y: M.folderTop, width: width, height: M.fieldHeight)
        folderLabel.place(x: M.x, midY: folder.frame.minY - M.labelAbove, width: width)
        folderProblem.place(x: M.x, midY: folder.frame.maxY + M.problemBelow, width: width)
        help.place(x: M.x, midY: isCopy ? M.copyHelpMiddle : M.renameHelpMiddle, width: width)
        let height = Metrics.Dialog.buttonHeight
        let top = size.height - height - (isCopy ? M.copyButtonsBottom : M.renameButtonsBottom)
        let confirmWidth = isCopy ? M.copyWidth : M.renameWidth, backWidth = isCopy ? M.copyCancelWidth : M.renameCancelWidth
        confirmButton.frame = CGRect(x: size.width - M.buttonsRight - confirmWidth, y: top, width: confirmWidth, height: height)
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - M.buttonSpacing - backWidth, y: top, width: backWidth, height: height
        )
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { [field.field] }
    override var stops: [NSView] { [field.field] + (isCopy ? [folder] : []) + [backButton, confirmButton] }

    override func takeKeyboard() {
        window?.makeFirstResponder(field.field)
        // The person writes a name, and the ending stays.
        let name = field.text as NSString, ending = name.pathExtension
        let length = name.length - (MarkdownName.isMarkdown(field.text) ? (ending as NSString).length + 1 : 0)
        field.field.currentEditor()?.selectedRange = NSRange(location: 0, length: max(0, length))
    }

    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        if event.isARepeat { return }
        if let control = stops.first(where: hasKeyboard) as? Clickable, control.isEnabled { control.onClick?() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        field.edit(event, clipboard: clipboard) || super.performKeyEquivalent(with: event)
    }
}
