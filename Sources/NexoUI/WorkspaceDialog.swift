import AppKit
import NexoCanvas
import NexoProtocol

/// Makes a project from a folder, or changes how one looks. It only shows and reports.
final class WorkspaceDialog: WorktreeCardView {
    enum Kind: Equatable {
        case new
        /// The folder stays: who takes a project to another one has to prove that it is the same.
        case edit
    }

    /// What was filled in.
    struct Draft: Equatable {
        /// `nil` while none was chosen.
        var folder: String?
        var look = WorkspaceLook()
    }

    /// Of the symbols that are on the screen.
    enum Page: Int, CaseIterable {
        case emojis, icons

        var title: String { self == .emojis ? "Emoji" : "Ícones" }
    }

    /// Where the person chooses a folder. `nil` when they gave up.
    var chooseFolder: @MainActor () async -> String? = { nil }
    /// What is wrong with a folder. `nil` when it may be of a project.
    var checkFolder: @MainActor (String) async -> String? = { _ in nil }
    /// To VoiceOver.
    var announce: (String) -> Void = { _ in }

    let pages: ChoiceGrid
    let emojis: ChoiceGrid
    let icons: ChoiceGrid
    let swatches: ChoiceGrid
    let name: FormField
    let folder: FolderField
    let folderProblem: TextLabel
    private let colorLabel: TextLabel
    private let nameLabel: TextLabel
    private let folderLabel: TextLabel
    private let kind: Kind
    private let describe: (String) -> String
    private let clipboard: any Clipboard
    private let onAnswer: (Draft?) -> Void
    private(set) var draft: Draft
    /// The name of the folder, while the person did not write another.
    private var automaticName: String?
    /// The person is choosing a folder, or the disk has not answered about it.
    private var isWaiting = false
    private var isAnswered = false

    /// `describe` is how the person reads a folder.
    init(
        _ kind: Kind, draft: Draft = Draft(), clipboard: any Clipboard, theme: Theme,
        describe: @escaping (String) -> String = { $0 }, onAnswer: @escaping (Draft?) -> Void
    ) {
        typealias F = Metrics.WorkspaceForm
        let secondary = Tokens.of(theme).secondary.ns
        self.kind = kind
        self.draft = draft
        self.describe = describe
        self.clipboard = clipboard
        self.onAnswer = onAnswer
        pages = ChoiceGrid(
            Page.allCases.map { SegmentCell($0.title, theme: theme) }, label: "Tipo de símbolo", columns: Page.allCases.count,
            gap: Metrics.Choice.segmentsGap, padding: Metrics.Choice.segmentsPadding, allowsNone: false, hasWell: true, theme: theme
        )
        func grid(_ symbols: [WorkspaceSymbol], _ page: Page) -> ChoiceGrid {
            ChoiceGrid(
                symbols.map { SymbolCell($0, theme: theme) }, label: page.title, columns: F.columns, gap: F.cellGap, theme: theme
            )
        }
        emojis = grid(Self.emojis(with: draft.look.symbol), .emojis)
        icons = grid(WorkspaceIcon.allCases.map(WorkspaceSymbol.icon), .icons)
        swatches = ChoiceGrid(
            WorkspaceAccent.allCases.map { SwatchCell($0, theme: theme) }, label: "Cor", columns: WorkspaceAccent.allCases.count,
            gap: F.swatchGap, theme: theme
        )
        name = FormField(label: "Nome", placeholder: "Nome do projeto", theme: theme)
        folder = FolderField(isFixed: kind == .edit, theme: theme)
        let letters = Fonts.workspaceLabel(.regular)
        colorLabel = TextLabel("Cor", font: letters, color: secondary)
        nameLabel = TextLabel("Nome", font: letters, color: secondary)
        folderLabel = TextLabel("Pasta", font: letters, color: secondary)
        folderProblem = TextLabel(font: Fonts.worktreeLabel(.regular), color: Tokens.of(theme).error.ns, lines: F.problemLines)
        super.init(
            title: kind == .new ? "Novo projeto" : "Editar projeto", back: "Cancelar",
            confirm: kind == .new ? "Criar projeto" : "Salvar", theme: theme
        ) { onAnswer(nil) }
        // As in the design. Esc and "Cancelar" do the same.
        closeButton.isHidden = true
        // The controls say them.
        for label in [colorLabel, nameLabel, folderLabel] { label.setAccessibilityElement(false) }
        for view in [pages, emojis, icons, colorLabel, swatches, nameLabel, name, folderLabel, folder, folderProblem] as [NSView] {
            card.addSubview(view)
        }
        connect()
        fill()
    }

    /// One that came from the file and is not among the ones to choose from takes the place of the last.
    private static func emojis(with symbol: WorkspaceSymbol?) -> [WorkspaceSymbol] {
        let all = WorkspaceSymbol.emojis.map(WorkspaceSymbol.emoji)
        guard let symbol, case .emoji = symbol, !all.contains(symbol) else { return all }
        return all.dropLast() + [symbol]
    }

    private func connect() {
        pages.onChoose = { [weak self] in self?.show(Page(rawValue: $0 ?? 0) ?? .emojis) }
        for grid in [emojis, icons] {
            grid.onChoose = { [weak self, weak grid] index in
                guard let self, let grid else { return }
                draft.look.symbol = index.flatMap { (grid.cells[$0] as? SymbolCell)?.symbol }
                // Only one of the two has the symbol of the project.
                (grid === emojis ? icons : emojis).chosen = nil
            }
        }
        swatches.onChoose = { [weak self] index in
            self?.draft.look.accentColor = index.map { WorkspaceAccent.allCases[$0] }
            self?.showAccent()
        }
        for grid in [pages, emojis, icons, swatches] { grid.announce = { [weak self] in self?.announce($0) } }
        name.onChange = { [weak self] in self?.nameChanged($0) }
        name.onConfirm = { [weak self] in self?.confirm() }
        name.onCancel = { [weak self] in self?.backButton.onClick?() }
        name.onTab = { [weak self] in self?.moveFocus(by: $0) }
        folder.onClick = { [weak self] in self?.askFolder() }
        confirmButton.onClick = { [weak self] in self?.confirm() }
    }

    private func fill() {
        let look = draft.look, symbols = { (grid: ChoiceGrid) in grid.cells.map { ($0 as? SymbolCell)?.symbol } }
        if let symbol = look.symbol {
            emojis.chosen = symbols(emojis).firstIndex(of: symbol)
            icons.chosen = symbols(icons).firstIndex(of: symbol)
        }
        swatches.chosen = look.accentColor.flatMap { WorkspaceAccent.allCases.firstIndex(of: $0) }
        showAccent()
        show(icons.chosen == nil ? .emojis : .icons)
        if let path = draft.folder {
            showFolder(path)
            automaticName = CleanName.clean(Workspace.name(of: path))
        }
        name.text = look.displayName ?? automaticName ?? ""
        showConfirm()
    }

    private func show(_ page: Page) {
        pages.chosen = page.rawValue
        emojis.isHidden = page != .emojis
        icons.isHidden = page != .icons
    }

    private func showAccent() {
        for case let cell as SymbolCell in icons.cells { cell.accent = draft.look.accentColor }
    }

    // MARK: Answer

    private func nameChanged(_ text: String) {
        // More than this is not kept, and the person sees where it ends.
        if text.count > WorkspaceLook.nameLetters { name.text = String(text.prefix(WorkspaceLook.nameLetters)) }
    }

    private var isReady: Bool { !isWaiting && draft.folder != nil && folderProblem.text.isEmpty }

    private func showConfirm() { setConfirm(isEnabled: isReady) }

    private func askFolder() {
        guard kind == .new, !isWaiting else { return }
        isWaiting = true
        showConfirm()
        Task { [weak self, chooseFolder, checkFolder] in
            let path = await chooseFolder()
            if let path { self?.choose(path) }
            var problem: String?
            if let path { problem = await checkFolder(path) }
            guard let self else { return }
            isWaiting = false
            if path != nil { tell(problem) }
            showConfirm()
        }
    }

    /// macOS gives the folders that the person chooses with a slash at the end.
    private func showFolder(_ path: String) { folder.text = describe(AgentTextSanitizer.stripTrailingSlash(path)) }

    private func choose(_ path: String) {
        draft.folder = path
        showFolder(path)
        tell(nil)
        let new = CleanName.clean(Workspace.name(of: path))
        // A name the person wrote stays.
        if WorkspaceLook.cleanName(name.text) == nil || name.text == automaticName { name.text = new }
        automaticName = new
    }

    /// What is wrong with the folder.
    func tell(_ problem: String?) {
        folderProblem.text = problem ?? ""
        folder.isWrong = problem != nil
        needsLayout = true
        if let problem { announce(problem) }
    }

    private func confirm() {
        guard isReady, !isAnswered else { return }
        isAnswered = true
        draft.look.displayName = WorkspaceLook.cleanName(name.text)
        onAnswer(draft)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        for grid in [pages, emojis, icons, swatches] { grid.apply(theme) }
        name.apply(theme)
        folder.apply(theme)
        for label in [colorLabel, nameLabel, folderLabel] { label.color = tokens.secondary.ns }
        folderProblem.color = tokens.error.ns
    }

    // MARK: Layout

    override func showLetters() {
        for label in [colorLabel, nameLabel, folderLabel] { label.font = Fonts.workspaceLabel(measures) }
        folderProblem.font = Fonts.worktreeLabel(measures)
    }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorkspaceForm
        typealias D = Metrics.Field
        measureWindow()
        let measures = measures, x = measures.margin, top = measures.margin + measures.titleHeight + F.titleGap
        let width = min(F.width, roomWidth)

        var y = top
        func place(_ grid: ChoiceGrid) { grid.frame = CGRect(origin: CGPoint(x: x, y: y), size: grid.naturalSize) }
        place(pages)
        y = pages.frame.maxY + F.optionsGap
        place(emojis)
        place(icons)
        y = emojis.frame.maxY + F.colorGap
        colorLabel.place(x: x, midY: y + colorLabel.lineHeight / 2, width: F.left)
        y += colorLabel.lineHeight + D.labelGap
        place(swatches)
        let end = swatches.frame.maxY

        let right = x + F.left + F.columnGap, rightWidth = max(0, width - right - x)
        func placeField(_ field: NSView, _ label: TextLabel, top: CGFloat) -> CGFloat {
            label.place(x: right, midY: top + label.lineHeight / 2, width: rightWidth)
            field.frame = CGRect(x: right, y: top + label.lineHeight + D.labelGap, width: rightWidth, height: D.height)
            return field.frame.maxY
        }
        let nameEnd = placeField(name, nameLabel, top: top), folderEnd = placeField(folder, folderLabel, top: nameEnd + F.fieldGap)
        folderProblem.frame = CGRect(
            x: right, y: folderEnd + D.problemGap, width: rightWidth, height: folderProblem.height(forWidth: rightWidth)
        )

        let around = measures.bodyGap + measures.buttonHeight + measures.margin
        // The one of the design in a window with room for it.
        let height = max(max(end, folderProblem.frame.maxY) + around, measures == .regular ? F.height : 0)
        placeCard(CGSize(width: width, height: height))
        placeButtons([backButton, confirmButton], y: height - measures.margin - measures.buttonHeight)
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { [name.field] }
    override var stops: [NSView] {
        [name.field, folder, backButton, confirmButton, pages, emojis.isHidden ? icons : emojis, swatches]
    }

    override func takeKeyboard() {
        window?.makeFirstResponder(name.field)
        name.field.currentEditor()?.selectAll(nil)
    }

    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        if event.isARepeat { return }
        if let control = stops.first(where: hasKeyboard) as? Clickable {
            if control.isEnabled { control.onClick?() }
        } else {
            confirm()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        name.edit(event, clipboard: clipboard) || super.performKeyEquivalent(with: event)
    }
}

/// The folder of a project, and the way to choose another. All of it takes the click.
final class FolderField: Clickable {
    static let empty = "Sem pasta"
    static let choose = "Escolher"
    static let change = "Trocar"

    let value: TextLabel
    let action: TextLabel
    /// `nil` before there is one.
    var text: String? { didSet { showText() } }
    var isWrong = false { didSet { showWrong() } }
    private let isFixed: Bool
    private var tokens: Tokens
    private let focusOutline: LayeredFocusOutline
    private let face: SurfaceView
    private lazy var icon: FaceView = FaceView { [unowned self] in DeskIcon.folder.draw(in: icon.bounds, color: tokens.secondary.ns) }

    /// A fixed one only says which folder it is.
    init(isFixed: Bool = false, theme: Theme) {
        self.isFixed = isFixed
        tokens = .of(theme)
        value = TextLabel(font: Fonts.fieldText, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        action = TextLabel(Self.change, font: Fonts.control, color: tokens.secondary.ns)
        focusOutline = LayeredFocusOutline(color: tokens.accent.ns)
        face = SurfaceView(.field, theme: theme)
        super.init(label: "Pasta")
        if isFixed {
            isEnabled = false
            setAccessibilityEnabled(true)
            setAccessibilityRole(.staticText)
        } else {
            setAccessibilityHelp("Escolhe a pasta do projeto")
        }
        // The field says them.
        for label in [value, action] { label.setAccessibilityElement(false) }
        action.isHidden = isFixed
        focusOutline.isHidden = true
        focusOutline.install(in: self, around: face)
        for view in [icon, value, action] as [NSView] { addSubview(view) }
        showText()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        icon.needsDisplay = true
        showText()
        showLook()
        showWrong()
    }

    private func showText() {
        value.text = text ?? Self.empty
        action.text = text == nil ? Self.choose : Self.change
        value.color = (text == nil ? tokens.secondary : tokens.text).ns
        setAccessibilityValue(value.text)
        needsLayout = true
    }

    private func showWrong() { face.warningRing = isWrong ? tokens.error : nil }

    private func showLook() {
        face.state = look
        action.color = (look == .normal ? tokens.secondary : tokens.text).ns
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    override func layout() {
        super.layout()
        typealias F = Metrics.WorkspaceForm
        let padding = Metrics.Field.padding
        focusOutline.surround(bounds)
        face.frame = bounds
        icon.frame = CGRect(x: padding, y: bounds.midY - F.folderIcon / 2, width: F.folderIcon, height: F.folderIcon)
        let change = action.naturalWidth, end = bounds.width - padding - (isFixed ? 0 : change + F.folderIconGap)
        action.place(x: bounds.width - padding - change, midY: bounds.midY, width: change)
        let x = icon.frame.maxX + F.folderIconGap
        value.place(x: x, midY: bounds.midY, width: max(0, end - x))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        if !event.isARepeat, isEnabled { onClick?() }
    }
}
