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
    var files = LocalFilesOption()
    /// Whether the worktree may be asked for.
    var isReady = true

    /// Only the files keep it from being made. What is wrong in a field comes first.
    var warnsOfFiles: Bool { problem == nil && files.warning != nil }
}

/// What the form says of the files without a commit, which may go with the new worktree.
struct LocalFilesOption: Equatable {
    enum Choice: Equatable {
        case off
        case on(count: Int)
        /// There were some, and what they were chosen for is no longer what is filled in.
        case review
    }

    enum Count: Equatable {
        case counting
        case ready(Int, source: String)
        case unavailable
        case failed(String)

        init(_ report: LocalFileCountReport?, _ draft: WorktreeDraft) {
            switch report {
            case .ready(let count):
                let folder = CleanName.withoutControls(draft.shown(count.folder))
                self = .ready(count.available, source: "\(draft.base.title), em \(folder)")
            case .blocked(let problem):
                switch problem {
                case .unavailable: self = .unavailable
                case .operationUnderway, .unsafeIndex, .tooManyFiles: self = .failed(problem.text)
                case .reviewRequired, .fileTooLarge, .selectionTooLarge: self = .failed(countFailure)
                }
            case .git(let problem):
                switch problem {
                case .needsPrograms, .conditionalSettings, .filesMissing, .gitBusy:
                    self = .failed(DialogContent.notCreated(problem, folder: "", home: "").text)
                case .tooSlow: self = .failed(CopyFailure.tooSlowToRead)
                default: self = .failed(countFailure)
                }
            case nil: self = .failed(countFailure)
            }
        }
    }

    static let countFailure = "Não foi possível contar os arquivos."
    static let title = "Incluir alterações sem commit"
    static let note = ["Ficam de fora arquivos de ambiente, credenciais,", "caches e saídas de build."]

    var choice = Choice.off
    var count = Count.counting

    var isAvailable: Bool {
        switch count {
        case .unavailable, .ready(0, _): false
        default: true
        }
    }

    var isOn: Bool { choice != .off }
    /// The person has to choose again or give them up: without them, the worktree would not be the one that was asked for.
    var needsReview: Bool { choice == .review || (isOn && !isAvailable) }

    var detail: String {
        switch count {
        case .failed(let text): return text
        case .unavailable: return LocalFilesProblem.unavailable.text
        case .ready(0, _): return LocalFilesState.noChanges
        case _ where needsReview: return LocalFilesProblem.reviewRequired.text
        case .counting: return "Contando…"
        case .ready(let total, let source):
            let files = total == 1 ? "1 arquivo" : "\(total) arquivos"
            let prefix = if case .on(let chosen) = choice { "\(chosen) de " } else { "" }
            return "\(prefix)\(files) de \(source)"
        }
    }

    var canRetry: Bool {
        if case .failed = count { true } else { false }
    }

    var action: String? {
        if canRetry { return "Tentar de novo" }
        return isOn && isAvailable ? "Alterar…" : nil
    }

    var spokenAction: String? {
        if canRetry { return action }
        if case .on(let count) = choice { return count == 1 ? "Rever o arquivo escolhido" : "Rever os \(count) arquivos escolhidos" }
        return isOn ? "Rever os arquivos" : action
    }

    var warning: String? { needsReview ? detail : nil }
}

/// Asks where a new worktree starts, the name of its branch and where it goes. It only shows and reports: `WorktreeCreator`
/// decides.
final class WorktreeFormView: WorktreeCardView {
    enum Action: Equatable {
        case back, create, useExisting, chooseFolder, chooseFiles, leaveFiles, retryCount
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
    let filesTitle: TextLabel
    let filesBox: CheckBox
    let filesButton: ActionButton
    let filesDetail: TextLabel
    let filesAction: ActionButton
    /// Only a reason or warning may wrap. The source path always stays on one line.
    private let filesReason: TextLabel
    let filesNote: [TextLabel]
    /// The field that has the keyboard first.
    var firstField = WorktreeField.branch
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var openMenu: (NSMenu, NSView) -> Void = { menu, field in
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: field.bounds.maxY), in: field)
    }
    private let labels: [TextLabel]
    let line = LineView()
    /// All that is above the line. It only moves in a window too short for it.
    let scrollView = NSScrollView()
    private let content = FormContentView()
    let topFade: FadeEdgeView
    let bottomFade: FadeEdgeView
    private let clipboard: any Clipboard
    private let onAction: (Action) -> Void
    private(set) var state = WorktreeFormState()

    init(theme: Theme, clipboard: any Clipboard, onAction: @escaping (Action) -> Void) {
        let secondary = Tokens.of(theme).secondary.ns
        self.clipboard = clipboard
        self.onAction = onAction
        topFade = FadeEdgeView(edge: .top, theme: theme)
        bottomFade = FadeEdgeView(edge: .bottom, theme: theme)
        labels = ["Partir de", "Nova branch", "Pasta de destino"].map {
            TextLabel($0, font: Fonts.worktreeLabel(.regular), color: secondary)
        }
        base = ChoiceField(label: "Partir de", theme: theme)
        branch = FormField(label: "Nova branch", placeholder: "Ex. feat/exportar", theme: theme)
        folder = FormField(
            label: "Pasta de destino",
            button: IconButton(.down, size: Metrics.WorktreeForm.icon, label: "Escolher a pasta de destino", theme: theme), theme: theme
        )
        existingButton = ActionButton("Usar existente", style: .link, theme: theme)
        existingButton.takesKeyboard = true
        problem = TextLabel(font: Fonts.worktreeLabel(.regular), color: Tokens.of(theme).error.ns, truncation: .byTruncatingMiddle)
        help = TextLabel("O terminal pode ser criado na área depois.", font: Fonts.worktreeLabel(.regular), color: secondary)
        filesTitle = TextLabel("Arquivos locais", font: Metrics.Modal.regular.strongFont, color: Tokens.of(theme).text.ns)
        filesBox = CheckBox(label: LocalFilesOption.title, theme: theme)
        filesButton = ActionButton(LocalFilesOption.title, style: .selection, theme: theme)
        filesDetail = TextLabel(font: Fonts.worktreeLabel(.regular), color: secondary, truncation: .byTruncatingMiddle)
        filesReason = TextLabel(font: Fonts.worktreeLabel(.regular), color: secondary, lines: 2)
        filesReason.linePitch = Metrics.WorktreeForm.filesNotePitch
        filesAction = ActionButton("", style: .link, theme: theme)
        filesNote = LocalFilesOption.note.map { TextLabel($0, font: Fonts.worktreeLabel(.regular), color: secondary) }
        super.init(title: "Nova worktree", back: "Cancelar", confirm: "Criar worktree", theme: theme) { onAction(.back) }
        for label in labels {
            content.addSubview(label)
            // The field already has this name.
            label.setAccessibilityElement(false)
        }
        // The box already has it.
        filesButton.setAccessibilityElement(false)
        filesButton.label.setAccessibilityElement(false)
        filesAction.label.setAccessibilityElement(false)
        let parts: [NSView] = [
            base, branch, existingButton, folder, problem, help, filesTitle, filesBox, filesButton, filesDetail, filesReason, filesAction,
        ]
        for part in parts { content.addSubview(part) }
        for label in filesNote { content.addSubview(label) }
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = content
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        for fade in [topFade, bottomFade] { scrollView.addSubview(fade, positioned: .above, relativeTo: clip) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateFades), name: NSView.boundsDidChangeNotification, object: clip
        )
        for part in [scrollView, line] { card.addSubview(part) }
        base.onClick = { [weak self] in self?.showBases() }
        branch.onChange = { onAction(.rename($0)) }
        folder.onChange = { onAction(.writeFolder($0)) }
        for field in [branch, folder] {
            field.onConfirm = { onAction(.create) }
            field.onCancel = { onAction(.back) }
            field.onTab = { [weak self] in self?.moveFocus(by: $0) }
            // The other view only has the keyboard after this. A click goes there without passing by `moveFocus`.
            field.onFocusChange = { [weak self] in self?.revealWarningLater() }
        }
        folder.button?.onClick = { onAction(.chooseFolder) }
        existingButton.onClick = { onAction(.useExisting) }
        filesBox.onClick = { [weak self] in onAction(self?.state.files.isOn == true ? .leaveFiles : .chooseFiles) }
        filesButton.onClick = filesBox.onClick
        filesAction.onClick = { [weak self] in onAction(self?.state.files.canRetry == true ? .retryCount : .chooseFiles) }
        confirmButton.onClick = { onAction(.create) }
        showColors()
        show(state)
    }

    func show(_ state: WorktreeFormState) {
        let before = self.state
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
        show(state.files)
        setConfirm(isEnabled: state.isReady)
        needsLayout = true
        // What is wrong may be out of sight in a short window.
        if let problem = state.problem, problem != before.problem { reveal(view(of: problem.field)) }
        if state.files.warning != before.files.warning || !before.warnsOfFiles { revealWarning() }
    }

    private func show(_ files: LocalFilesOption) {
        let hadKeyboard = hasKeyboard(filesBox) || hasKeyboard(filesAction)
        // Without a worktree to take them from, all that is left is to give them up.
        filesBox.isEnabled = files.isAvailable || files.isOn
        filesBox.isOn = files.isOn
        filesBox.setAccessibilityHelp(files.detail)
        filesButton.isEnabled = filesBox.isEnabled
        filesDetail.text = files.detail
        filesReason.text = files.detail
        filesAction.label.text = files.action ?? ""
        filesAction.isEnabled = files.action != nil
        filesAction.takesKeyboard = files.action != nil
        filesAction.isHidden = files.action == nil
        filesAction.setAccessibilityLabel(files.spokenAction)
        showNoteColor()
        // Another branch to start from is what may bring them back.
        if hadKeyboard, !stops.contains(where: { $0.acceptsFirstResponder && hasKeyboard($0) }) {
            window?.makeFirstResponder(filesBox.isEnabled ? filesBox : base)
        }
    }

    private func showNoteColor() {
        filesDetail.color = (state.files.needsReview ? tokens.warning : tokens.secondary).ns
        filesReason.color = filesDetail.color
        for label in filesNote { label.color = tokens.secondary.ns }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        base.apply(theme)
        branch.apply(theme)
        folder.apply(theme)
        existingButton.apply(theme)
        filesBox.apply(theme)
        filesButton.apply(theme)
        filesAction.apply(theme)
        topFade.apply(theme)
        bottomFade.apply(theme)
        showColors()
    }

    private func showColors() {
        for label in labels + [help] { label.color = tokens.secondary.ns }
        problem.color = tokens.error.ns
        filesTitle.color = tokens.text.ns
        showNoteColor()
        line.color = tokens.dialogBorder.ns
    }

    override func showLetters() {
        let small = Fonts.worktreeLabel(measures)
        for label in labels + filesNote + [problem, help, filesDetail, filesReason, existingButton.label, filesAction.label] {
            label.font = small
        }
        existingButton.needsLayout = true
        filesTitle.font = measures.strongFont
        filesButton.label.font = measures.textFont
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias F = Metrics.WorktreeForm
        measureWindow()
        let measures = measures, regular = Metrics.Modal.regular
        let isCompact = measures == .compact
        // Everything has its place below a title of the regular size.
        let start = regular.header
        let header = isCompact ? F.compactHeader : start
        let whole = F.size.height - (start - header) - (regular.buttonHeight - measures.buttonHeight)
        let size = CGSize(width: F.size.width, height: min(whole, roomHeight(forWidth: F.size.width)))
        placeCard(size)
        // In a short window the empty spaces give way first, and then the fields scroll.
        var missing = whole - size.height
        func give(_ most: CGFloat) -> CGFloat {
            let given = min(most, missing)
            missing -= given
            return given
        }
        let buttonsTop = size.height - (F.buttonsBottom - give(F.bottomSlack)) - measures.buttonHeight
        let lineGap = F.lineToButtons - give(F.buttonsSlack)
        let lineTop = min(buttonsTop - lineGap, size.height - (isCompact ? F.compactFooter : 0))
        let aboveLine = give(F.lineSlack), aboveFiles = give(isCompact ? F.compactFilesSlack : F.filesSlack)
        line.frame = CGRect(x: F.lineX, y: lineTop, width: size.width - F.lineX * 2, height: Metrics.border)
        placeButtons([backButton, confirmButton], y: buttonsTop, right: size.width - F.x - F.fieldSize.width)

        scrollView.frame = CGRect(x: 0, y: header, width: size.width, height: max(0, lineTop - header))
        placeFiles(from: start + aboveFiles)
        let contentHeight = F.lineTop - start - aboveLine - aboveFiles
        // A reason may take a second line. Keep the whole note within scrolling reach.
        let height = max(contentHeight, scrollView.frame.height, filesArea.maxY + F.fade)
        scrollView.tile()
        content.frame = CGRect(x: 0, y: 0, width: scrollView.contentSize.width, height: height)
        placeFields(from: start)
        let clip = scrollView.contentView
        let maxOffset = max(0, height - clip.bounds.height)
        let offset = min(max(0, clip.bounds.minY), maxOffset)
        if offset != clip.bounds.minY { clip.scroll(to: CGPoint(x: 0, y: offset)) }
        scrollView.reflectScrolledClipView(clip)
        topFade.place(in: scrollView, height: F.fade)
        bottomFade.place(in: scrollView, height: F.fade)
        updateFades()
    }

    @objc private func updateFades() {
        let visible = scrollView.contentView.bounds
        let slack = Metrics.Dialog.programScrollSlack
        let canScroll = content.frame.height > visible.height + slack
        topFade.isHidden = !canScroll || visible.minY <= slack
        bottomFade.isHidden = !canScroll || visible.maxY >= content.frame.maxY - slack
    }

    /// `start` is where the content is, from the top of the card.
    private func placeFields(from start: CGFloat) {
        typealias F = Metrics.WorktreeForm
        var pushed = -start
        for (index, field) in [WorktreeField.base, .branch, .folder].enumerated() {
            let box = view(of: field), top = pushed + CGFloat(index) * F.step
            let middle = F.labelMiddle + top
            let linkWidth = field == .branch ? existingButton.label.naturalWidth : 0
            let label = labels[index]
            label.place(x: F.x, midY: middle, width: F.fieldSize.width - linkWidth)
            box.frame = CGRect(origin: CGPoint(x: F.x, y: F.fieldTop + top), size: F.fieldSize)
            if field == .branch {
                existingButton.frame = CGRect(
                    x: box.frame.maxX - linkWidth, y: existingButton.frame.minY, width: linkWidth, height: F.linkHeight
                )
                existingButton.layoutSubtreeIfNeeded()
                existingButton.frame.origin.y = label.baseline - existingButton.label.baseline
            }
            guard state.problem?.field == field else { continue }
            let problemMiddle = field == .folder ? F.helpMiddle : F.problemMiddle
            problem.place(x: F.x, midY: box.frame.maxY + problemMiddle, width: F.fieldSize.width)
            if field != .folder { pushed += F.problemHeight }
        }
        help.place(x: F.x, midY: folder.frame.maxY + F.helpMiddle, width: F.fieldSize.width)
    }

    private func placeFiles(from start: CGFloat) {
        typealias F = Metrics.WorktreeForm
        filesTitle.place(x: F.x, midY: F.filesTitleMiddle - start, width: F.fieldSize.width)
        let reach = F.filesBoxReach
        filesBox.frame = CGRect(x: F.filesBox.x - reach / 2, y: F.filesBox.y - reach / 2 - start, width: reach, height: reach)
        filesButton.frame = CGRect(
            x: F.filesTextX, y: F.filesTextTop - start, width: filesButton.label.naturalWidth, height: F.filesTextHeight
        )
        let right = F.x + F.fieldSize.width, width = filesAction.label.naturalWidth
        filesAction.frame = CGRect(
            x: right - width, y: F.filesDetailTop - start, width: width, height: F.linkHeight
        )
        let available = right - F.filesTextX - (filesAction.isHidden ? 0 : width + F.actionGap)
        let wraps = (state.files.canRetry || state.files.needsReview) && filesDetail.naturalWidth > available
        filesDetail.isHidden = wraps
        filesReason.isHidden = !wraps
        filesDetail.place(x: F.filesTextX, midY: F.filesDetailMiddle - start, width: available)
        filesReason.frame = CGRect(
            x: F.filesTextX, y: F.filesDetailTop - start, width: available, height: F.filesNotePitch * 2
        )
        let extra = wraps ? F.filesNotePitch : 0
        for (index, label) in filesNote.enumerated() {
            let middle = F.filesNoteMiddle + CGFloat(index) * F.filesNotePitch + extra
            label.place(x: F.x, midY: middle - start, width: F.fieldSize.width)
        }
    }

    private func view(of field: WorktreeField) -> NSView {
        switch field {
        case .base: base
        case .branch: branch
        case .folder: folder
        case .files: filesBox
        }
    }

    /// The reason can wrap to a second line in place of the usual file detail.
    var filesMessage: TextLabel { filesDetail.isHidden ? filesReason : filesDetail }

    /// The box of the files with all of its note.
    private var filesArea: CGRect { filesNote.reduce(filesBox.frame) { $0.union($1.frame) } }

    /// Where it is in what scrolls. `nil` for what is always in sight.
    private func area(of view: NSView) -> CGRect? {
        switch view {
        case filesBox, filesAction: filesArea
        case branch.field: branch.frame
        case folder.field: folder.frame
        default: view.isDescendant(of: content) ? view.frame : nil
        }
    }

    /// Brings it to where the person sees it, when the window is too short for everything. The warning about the files comes
    /// along, unless there is no room for both.
    private func reveal(_ view: NSView) {
        guard window != nil else { return }
        layoutSubtreeIfNeeded()
        guard var area = area(of: view) ?? (state.warnsOfFiles ? filesArea : nil) else { return }
        let height = scrollView.contentView.bounds.height
        if state.warnsOfFiles {
            let both = area.union(filesArea)
            if both.height <= height {
                area = both
            } else {
                // Keep the warning above the fade even when the explanatory note has to scroll out of sight.
                var warning = area.union(filesBox.frame).union(filesMessage.frame)
                warning.size.height += Metrics.WorktreeForm.fade
                if warning.height <= height { area = warning }
            }
        }
        let margin = min(Metrics.WorktreeForm.fade, max(0, (height - area.height) / 2))
        content.scrollToVisible(area.insetBy(dx: 0, dy: -margin))
    }

    /// The keyboard stays where it is, and so does what has it: without room for both, the warning waits for the person to leave.
    private func revealWarning() {
        if state.warnsOfFiles { reveal(stops.first(where: hasKeyboard) ?? filesBox) }
    }

    private func revealWarningLater() {
        Task { [weak self] in self?.revealWarning() }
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
    override var stops: [NSView] {
        [base, branch.field, existingButton, folder.field, filesBox, filesAction, backButton, confirmButton]
    }

    /// Without another place to start, at what the person has to put right.
    override func takeKeyboard() { takeKeyboard(in: firstField == .branch && state.warnsOfFiles ? .files : firstField) }

    func takeKeyboard(in field: WorktreeField) {
        let view: NSView = switch field {
        case .base: base
        case .folder: folder.field
        case .files where filesBox.acceptsFirstResponder: filesBox
        case .branch, .files: branch.field
        }
        window?.makeFirstResponder(view)
        reveal(view)
    }

    override func moveFocus(by step: Int) {
        filesBox.showsFocusRing = true
        super.moveFocus(by: step)
        if let view = stops.first(where: hasKeyboard) { reveal(view) }
    }

    /// Return is for whatever has the keyboard. In a text field it comes to `onConfirm`, and not here.
    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        // Held down, it may be the one that brought the form back, and would take away what was chosen.
        if event.isARepeat { return }
        if let control = stops.first(where: hasKeyboard) as? Clickable, control.isEnabled { control.onClick?() }
    }

    /// A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        for field in [branch, folder] where field.edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Counts from the top, as everything else.
private final class FormContentView: NSView {
    override var isFlipped: Bool { true }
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
