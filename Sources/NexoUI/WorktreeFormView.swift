import AppKit
import NexoProtocol

/// What the form of a new worktree shows.
struct WorktreeFormState: Equatable {
    var base = ""
    /// The branches it may start from.
    var bases: [WorktreePlan.Base] = []
    /// There are more than these.
    var isTruncated = false
    var name = ""
    var folder = ""
    var problem: FieldProblem?
    /// Whether the worktree may be asked for.
    var isReady = true
}

/// Asks where a new worktree starts, the name of its branch and where it goes. It only shows and reports: `WorktreeCreator`
/// decides.
final class WorktreeFormView: CardModalView {
    enum Action: Equatable {
        case back, create, useExisting, chooseFolder
        case start(WorktreePlan.Base)
        case rename(String)
        case writeFolder(String)
    }

    let base: ChoiceField
    let branch: FormField
    let folder: FormField
    let existingButton: ActionButton
    let problem: TextLabel
    let help: TextLabel
    /// The field that has the keyboard first.
    var firstField = WorktreeField.branch
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var openMenu: (NSMenu, NSView) -> Void = { menu, field in
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: field.bounds.maxY), in: field)
    }
    private let labels: [TextLabel]
    private let line = LineView()
    private let clipboard: any Clipboard
    private let onAction: (Action) -> Void
    private(set) var state = WorktreeFormState()

    init(theme: Theme, clipboard: any Clipboard, onAction: @escaping (Action) -> Void) {
        let secondary = Tokens.of(theme).secondary.ns
        self.clipboard = clipboard
        self.onAction = onAction
        labels = ["Partir de", "Nova branch", "Pasta de destino"].map {
            TextLabel($0, font: Fonts.fieldLabel, color: secondary)
        }
        base = ChoiceField(label: "Partir de", theme: theme)
        branch = FormField(label: "Nova branch", placeholder: "Ex. feat/exportar", theme: theme)
        folder = FormField(
            label: "Pasta de destino",
            button: IconButton(.down, size: Metrics.WorktreeForm.icon, label: "Escolher a pasta de destino", theme: theme), theme: theme
        )
        existingButton = ActionButton("Usar existente", style: .link, theme: theme)
        existingButton.label.font = Fonts.panelButton
        existingButton.takesKeyboard = true
        problem = TextLabel(font: Fonts.fieldLabel, color: Tokens.of(theme).error.ns, truncation: .byTruncatingMiddle)
        help = TextLabel("O terminal pode ser criado na área depois.", font: Fonts.fieldLabel, color: secondary)
        super.init(title: "Nova worktree", back: "Cancelar", confirm: "Criar worktree", theme: theme) { onAction(.back) }
        for label in labels {
            card.addSubview(label)
            // The field already has this name.
            label.setAccessibilityElement(false)
        }
        let parts: [NSView] = [base, branch, existingButton, folder, problem, help, line]
        for part in parts { card.addSubview(part) }
        base.onClick = { [weak self] in self?.showBases() }
        branch.onChange = { onAction(.rename($0)) }
        folder.onChange = { onAction(.writeFolder($0)) }
        for field in [branch, folder] {
            field.onConfirm = { onAction(.create) }
            field.onCancel = { onAction(.back) }
            field.onTab = { [weak self] in self?.moveFocus(by: $0) }
        }
        folder.button?.onClick = { onAction(.chooseFolder) }
        existingButton.onClick = { onAction(.useExisting) }
        confirmButton.onClick = { onAction(.create) }
        showColors()
        show(state)
    }

    func show(_ state: WorktreeFormState) {
        self.state = state
        base.text = state.base
        branch.text = state.name
        folder.text = state.folder
        base.isWrong = state.problem?.field == .base
        branch.isWrong = state.problem?.field == .branch
        folder.isWrong = state.problem?.field == .folder
        problem.text = state.problem?.text ?? ""
        problem.isHidden = state.problem == nil
        help.isHidden = state.problem != nil
        setConfirm(isEnabled: state.isReady)
        needsLayout = true
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        base.apply(theme)
        branch.apply(theme)
        folder.apply(theme)
        existingButton.apply(theme)
        showColors()
    }

    private func showColors() {
        for label in labels + [help] { label.color = tokens.secondary.ns }
        problem.color = tokens.error.ns
        line.color = tokens.frameBorder.ns
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        let fields: [(field: WorktreeField, view: NSView)] = [(.base, base), (.branch, branch), (.folder, folder)]
        var pushed: CGFloat = 0
        for (index, item) in fields.enumerated() {
            let (field, view) = item
            let top = pushed + CGFloat(index) * F.step
            labels[index].place(x: F.x, midY: F.labelMiddle + top, width: F.fieldSize.width)
            view.frame = CGRect(origin: CGPoint(x: F.x, y: F.fieldTop + top), size: F.fieldSize)
            guard state.problem?.field == field else { continue }
            let middle = field == .folder ? F.helpMiddle : F.problemMiddle
            problem.place(x: F.x, midY: view.frame.maxY + middle, width: F.fieldSize.width)
            if field != .folder { pushed += F.problemHeight }
        }
        labels[1].frame.size.width = F.existingX - F.x
        let existingWidth = existingButton.label.naturalWidth
        existingButton.frame = CGRect(
            x: F.existingX, y: branch.frame.minY - F.existingAboveField, width: existingWidth, height: F.existingHeight
        )
        help.place(x: F.x, midY: folder.frame.maxY + F.helpMiddle, width: F.fieldSize.width)

        let lineTop = max(F.lineTop, folder.frame.maxY + F.fieldToLine)
        var height = F.size.height + lineTop - F.lineTop
        // In a short window the space above the buttons gives way.
        let given = min(F.slack, max(0, height - (bounds.height - F.margin * 2)))
        height -= given
        placeCard(CGSize(width: F.size.width, height: height), aboveMiddle: F.aboveMiddle, titleX: F.titleX)
        let buttonsTop = height - F.buttonsBottom - Metrics.Dialog.buttonHeight
        line.frame = CGRect(
            x: F.lineX, y: lineTop - (given / 2).rounded(), width: F.lineWidth, height: Metrics.border
        )
        confirmButton.frame = CGRect(
            x: F.size.width - F.buttonsRight - F.createWidth, y: buttonsTop, width: F.createWidth,
            height: Metrics.Dialog.buttonHeight
        )
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - F.buttonSpacing - F.cancelWidth, y: buttonsTop, width: F.cancelWidth,
            height: Metrics.Dialog.buttonHeight
        )
    }

    // MARK: Bases

    private func showBases() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, base) in state.bases.enumerated() {
            let item = NSMenuItem(title: base.title, action: #selector(pickBase(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = base.title == state.base ? .on : .off
            menu.addItem(item)
        }
        if state.isTruncated {
            let count = state.bases.count { if case .branch = $0 { true } else { false } }
            let notice = NSMenuItem(
                title: WorktreePresentation.truncatedBranchesNotice(count: count), action: nil, keyEquivalent: ""
            )
            notice.isEnabled = false
            menu.addItem(.separator())
            menu.addItem(notice)
        }
        openMenu(menu, base)
    }

    @objc private func pickBase(_ item: NSMenuItem) {
        if state.bases.indices.contains(item.tag) { onAction(.start(state.bases[item.tag])) }
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { [branch.field, folder.field] }
    override var stops: [NSView] { [base, branch.field, existingButton, folder.field, backButton, confirmButton] }

    override func takeKeyboard() {
        window?.makeFirstResponder(firstField == .folder ? folder.field : branch.field)
    }

    /// Return is for whatever has the keyboard. In a text field it comes to `onConfirm`, and not here.
    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        if let control = stops.first(where: hasKeyboard) as? Clickable, control.isEnabled { control.onClick?() }
    }

    /// A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        for field in [branch, folder] where field.edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// A line between two parts of a card.
final class LineView: NSView {
    var color: NSColor? { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color?.setFill()
        bounds.fill()
    }
}
