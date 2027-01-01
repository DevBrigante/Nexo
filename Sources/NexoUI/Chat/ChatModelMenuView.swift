import AppKit
import NexoProtocol

/// The accounts, their models and how much each one thinks. Nothing changes in the chat before Return or a click on a model.
final class ChatModelMenuView: NSView, NSTextFieldDelegate {
    var onAction: ((ChatScreenAction) -> Void)?
    /// The one that opened it decides where the keyboard goes.
    var onClose: (() -> Void)?
    private(set) var state: ChatModelMenuState
    private let theme: Theme
    private let tokens: Tokens
    private let look: Metrics.Chat.Models.Layout
    private let face: SurfaceView
    private let search = InputField()
    private let searchFace: SurfaceView
    private let searchOutline: LayeredFocusOutline
    private let searchIcon: ChatIconView
    private let title: TextLabel
    private let detail: TextLabel
    private let scrollView = NSScrollView()
    private let content = ChatMenuContent()
    private let notice: TextLabel
    private let noticeFace: SurfaceView
    private let levelTitle: TextLabel
    private lazy var lines = FaceView { [unowned self] in drawLines() }
    private var tabs: [ChatModelTab] = []
    private var rows: [ChatModelRow] = []
    private var levels: [ChatLevelRow] = []
    private var empty: [TextLabel] = []

    static let warning = "Trocar de conta ou agente passa resumo e volta para Pedir permissão."

    init(_ models: ChatModelState, isCompact: Bool, theme: Theme) {
        typealias M = Metrics.Chat.Models
        self.theme = theme
        tokens = .of(theme)
        look = isCompact ? M.compact : M.wide
        state = ChatModelMenuState(models)
        face = SurfaceView(.menu, radius: M.radius, theme: theme)
        searchFace = SurfaceView(.field, theme: theme)
        searchOutline = LayeredFocusOutline(color: tokens.accent.ns)
        searchIcon = ChatIconView(.find, color: tokens.secondary.ns)
        title = TextLabel(font: Fonts.chatPillStrong, color: tokens.text.ns)
        detail = TextLabel(font: Fonts.caption, color: tokens.secondary.ns)
        notice = TextLabel(Self.warning, font: Fonts.chatMenuNotice(isCompact: isCompact), color: tokens.secondary.ns, lines: 3)
        noticeFace = SurfaceView(.subtle, radius: M.noticeRadius, theme: theme)
        levelTitle = TextLabel("Raciocínio", font: Fonts.strongCaption, color: tokens.secondary.ns)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Modelo e raciocínio")
        notice.linePitch = M.noticePitch
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = content
        prepareSearch()
        for view in [face, lines] { addSubview(view) }
        searchOutline.install(in: self, around: searchFace)
        for view in [searchIcon, search, title, detail, scrollView, noticeFace, notice, levelTitle] { addSubview(view) }
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func prepareSearch() {
        search.isBordered = false
        search.isBezeled = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.usesSingleLineMode = true
        search.cell?.isScrollable = true
        search.cell?.wraps = false
        search.font = Fonts.chatMenuText
        search.textColor = tokens.text.ns
        search.placeholderAttributedString = NSAttributedString(
            string: "Buscar modelo…", attributes: [.font: Fonts.chatMenuText, .foregroundColor: tokens.secondary.ns]
        )
        search.delegate = self
        search.setAccessibilityLabel("Buscar modelo")
        search.onFocus = { [weak self] hasFocus in
            guard let self else { return }
            if hasFocus { state.setFocus(.search) }
            showMarks()
        }
    }

    override var isFlipped: Bool { true }

    /// The accounts may change while it is open.
    func update(_ models: ChatModelState) {
        guard models != state.models else { return }
        let had = state.focus
        state.update(models)
        rebuild()
        if state.focus != had { takeKeyboard() }
    }

    func takeKeyboard() {
        window?.makeFirstResponder(state.focus == .search ? search : self)
        showMarks()
    }

    // MARK: Pieces

    private func rebuild() {
        tabs.forEach { $0.removeFromSuperview() }
        tabs = state.tabs.map { tab in
            let account: ChatModelState.Account? = if case .account(let id) = tab { state.models.account(id) } else { nil }
            let badge = state.models.accounts.count { $0.agent == account?.agent } > 1 ? account?.shortBadge ?? "" : ""
            let view = ChatModelTab(tab, agent: account?.agent, badge: badge, label: account?.title ?? "Favoritos", sizes: look, theme: theme)
            view.onClick = { [weak self] in self?.change { $0.setFocus(.rail); $0.open(tab) } }
            return view
        }
        let add = ChatModelTab(nil, agent: nil, badge: "", label: "Adicionar conta", sizes: look, theme: theme)
        add.onClick = { [weak self] in self?.addAccount() }
        add.isHidden = !state.models.canAdd
        tabs.append(add)
        tabs.forEach { addSubview($0) }
        rebuildList()
    }

    private func addAccount() {
        onClose?()
        onAction?(.addAccount)
    }

    private func rebuildList() {
        rows.forEach { $0.removeFromSuperview() }
        empty.forEach { $0.removeFromSuperview() }
        let isMixed = state.tab == .favorites
        rows = state.rows.enumerated().map { index, row in
            let key = index < ChatModelMenuState.shortcutLimit ? "⌘\(index + 1)" : ""
            let isCurrent = row.key == state.models.choice?.key
            let view = ChatModelRow(row, isCurrent: isCurrent, shortcut: key, showsAgent: isMixed, sizes: look, theme: theme)
            view.onClick = { [weak self] in self?.choose(row.key) }
            view.onStar = { [weak self] in self?.star(row) }
            content.addSubview(view)
            return view
        }
        empty = rows.isEmpty ? emptyTexts() : []
        empty.forEach { content.addSubview($0) }
        title.text = state.title
        detail.text = state.detail
        rebuildLevels()
        needsLayout = true
    }

    private func emptyTexts() -> [TextLabel] {
        let isFavorites = state.tab == .favorites && state.query.isEmpty
        let first = isFavorites ? "Nenhum favorito ainda." : "Nenhum modelo encontrado."
        let second = isFavorites ? "Use a estrela ao lado de um modelo." : "Tente outro nome ou veja outra conta ao lado."
        return [
            TextLabel(first, font: Fonts.chatPillStrong, color: tokens.text.ns, centered: true),
            TextLabel(second, font: Fonts.caption, color: tokens.secondary.ns, centered: true),
        ]
    }

    private func rebuildLevels() {
        levels.forEach { $0.removeFromSuperview() }
        levels = state.levels.map { level in
            let view = ChatLevelRow(ChatPlainText.line(level.name, limit: 30), id: level.id, isInStrip: look.isBelow, theme: theme)
            view.onClick = { [weak self] in self?.change { $0.setFocus(.reasoning); $0.choose(level: level.id) } }
            addSubview(view)
            return view
        }
        levelTitle.isHidden = levels.isEmpty
        lines.needsDisplay = true
        showMarks()
    }

    /// One step of the person, and what it changes on the screen.
    private func change(_ step: (inout ChatModelMenuState) -> Void) {
        let old = state
        step(&state)
        if state.rows != old.rows || state.tab != old.tab {
            rebuildList()
        } else if state.levels != old.levels {
            rebuildLevels()
            needsLayout = true
        }
        if state.focus != old.focus || (state.focus == .search) != isSearching { takeKeyboard() }
        showMarks()
        if state.marked != old.marked { revealMarked() }
    }

    private var isSearching: Bool { search.currentEditor().map { $0 === window?.firstResponder } ?? false }

    private func showMarks() {
        let hasKeys = window?.firstResponder === self
        for view in tabs {
            guard view.tab != nil else {
                view.show(isChosen: false, isFocused: hasKeys && state.isAddMarked)
                view.setAccessibilitySelected(state.isAddMarked)
                continue
            }
            let isChosen = view.tab == state.tab
            view.show(isChosen: isChosen, isFocused: isChosen && hasKeys && state.focus == .rail && !state.isAddMarked)
        }
        for view in rows {
            let isMarked = view.row.key == state.marked
            view.show(
                isMarked: isMarked, isFocused: isMarked && hasKeys && state.focus == .list,
                isStarFocused: isMarked && hasKeys && state.focus == .star
            )
        }
        for view in levels {
            let isChosen = view.id == state.reasoning
            view.show(isChosen: isChosen, isFocused: isChosen && hasKeys && state.focus == .reasoning)
        }
        searchOutline.isHidden = !isSearching
    }

    private func revealMarked() {
        layoutSubtreeIfNeeded()
        if let row = rows.first(where: { $0.row.key == state.marked }) { content.scrollToVisible(row.frame) }
    }

    // MARK: Choosing

    private func choose(_ key: ChatModelKey) {
        state.mark(key)
        confirm()
    }

    private func confirm() {
        guard let choice = state.choice else { return }
        onClose?()
        if choice != state.models.choice { onAction?(.choose(choice)) }
    }

    private func star(_ row: ChatModelMenuState.Row) { onAction?(.setFavorite(row.key, !row.isFavorite)) }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.showMarks() }
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .upArrow: change { $0.arrow(-1, isVertical: true) }
        case .downArrow: change { $0.arrow(1, isVertical: true) }
        case .leftArrow: change { $0.arrow(-1, isVertical: false) }
        case .rightArrow: change { $0.arrow(1, isVertical: false) }
        case .tab: change { $0.moveFocus(1) }
        case .backTab: change { $0.moveFocus(-1) }
        case .carriageReturn, .enter:
            if !event.isARepeat { if state.isAddMarked { addAccount() } else { confirm() } }
        default:
            switch event.charactersIgnoringModifiers {
            case "\u{1B}": onClose?()
            case " ": if !event.isARepeat { pressSpace() }
            default: typeInSearch(event)
            }
        }
    }

    private func pressSpace() {
        switch state.focus {
        case .star: if let row = state.markedRow { star(row) }
        case .list: confirm()
        case .rail: if state.isAddMarked { addAccount() }
        case .reasoning, .search: break
        }
    }

    /// Letters are always for the search.
    private func typeInSearch(_ event: NSEvent) {
        guard event.isOfText else { return }
        change { $0.setFocus(.search) }
        search.typeAtEnd(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .command, let number = event.charactersIgnoringModifiers.flatMap({ Int($0) }),
              (1...ChatModelMenuState.shortcutLimit).contains(number)
        else { return super.performKeyEquivalent(with: event) }
        // Without a row for it, it still does not go to the window.
        if state.rows.indices.contains(number - 1) { choose(state.rows[number - 1].key) }
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        let text = search.stringValue
        change { $0.query = text }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): confirm()
        case #selector(NSResponder.cancelOperation(_:)): onClose?()
        case #selector(NSResponder.insertTab(_:)): change { $0.moveFocus(1) }
        case #selector(NSResponder.insertBacktab(_:)): change { $0.moveFocus(-1) }
        case #selector(NSResponder.moveUp(_:)): change { $0.arrow(-1, isVertical: true) }
        case #selector(NSResponder.moveDown(_:)): change { $0.arrow(1, isVertical: true) }
        default: return false
        }
        return true
    }

    // A click between the pieces does nothing, and does not go through.
    override func mouseDown(with event: NSEvent) {}

    // MARK: Places

    var naturalSize: CGSize {
        let side = look.isBelow || levels.isEmpty ? 0 : look.reasoning
        return CGSize(width: look.rail + look.list + side, height: look.height)
    }

    /// Of the part with the models, to the right of the accounts.
    private var middle: CGRect {
        let side = look.isBelow || levels.isEmpty ? 0 : look.reasoning, strip = look.isBelow && !levels.isEmpty ? look.reasoning : 0
        return CGRect(x: look.rail, y: 0, width: max(0, bounds.width - look.rail - side), height: max(0, bounds.height - strip))
    }

    override func layout() {
        super.layout()
        typealias M = Metrics.Chat.Models
        guard bounds.width > 0 else { return }
        face.frame = bounds
        lines.frame = bounds
        layoutRail()
        let area = middle.insetBy(dx: look.padding, dy: look.padding)
        let box = CGRect(x: area.minX, y: area.minY, width: area.width, height: look.search)
        searchFace.frame = box
        searchOutline.surround(box)
        searchIcon.frame = CGRect(x: box.minX + M.searchX, y: box.midY - M.searchIcon / 2, width: M.searchIcon, height: M.searchIcon)
        let height = search.intrinsicContentSize.height, start = searchIcon.frame.maxX + M.rowGap
        search.frame = CGRect(
            x: start, y: (box.midY - height / 2).rounded(.down), width: max(0, box.maxX - M.searchX - start), height: height
        )
        let header = box.maxY + look.header / 2, end = area.maxX - M.rowX
        let detailWidth = min(detail.naturalWidth, area.width / 2)
        title.place(x: area.minX + M.rowX, midY: header, width: max(0, area.width - M.rowX * 2 - detailWidth - M.rowGap))
        detail.place(x: end - detailWidth, midY: header, width: detailWidth)
        let noticeTop = area.maxY - look.notice
        noticeFace.frame = CGRect(x: area.minX, y: noticeTop, width: area.width, height: look.notice)
        let noticeWidth = area.width - M.noticeX * 2, noticeHeight = min(look.notice, notice.height(forWidth: noticeWidth))
        notice.frame = CGRect(
            x: area.minX + M.noticeX, y: noticeFace.frame.midY - noticeHeight / 2, width: noticeWidth, height: noticeHeight
        )
        let top = box.maxY + look.header
        scrollView.frame = CGRect(x: area.minX, y: top, width: area.width, height: max(0, noticeTop - look.padding - top))
        layoutRows(area.width)
        layoutLevels()
    }

    private func layoutRail() {
        typealias M = Metrics.Chat.Models
        let x = (look.rail - look.cell) / 2, step = look.cell + M.cellGap
        var y = look.padding
        for view in tabs {
            view.frame = CGRect(x: x, y: y, width: look.cell, height: look.cell)
            y += step
            // The line below the favorites.
            if view.tab == .favorites { y += M.cellGap }
        }
        // The one that adds an account stays at the bottom, and the ones that do not fit are reached with the arrows.
        guard let add = tabs.last else { return }
        add.frame.origin.y = bounds.height - look.padding - look.cell
        for view in tabs.dropLast() { view.isHidden = view.frame.maxY > add.frame.minY && view.tab != state.tab }
        guard let chosen = tabs.first(where: { $0.tab == state.tab }), chosen.frame.maxY > add.frame.minY else { return }
        let place = add.frame.minY - step
        for view in tabs.dropLast() where view !== chosen && view.frame.maxY > place { view.isHidden = true }
        chosen.frame.origin.y = place
    }

    private func layoutRows(_ width: CGFloat) {
        typealias M = Metrics.Chat.Models
        for (index, row) in rows.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(index) * look.row, width: width, height: look.row)
        }
        let height = max(CGFloat(rows.count) * look.row, scrollView.frame.height)
        content.frame = CGRect(x: 0, y: 0, width: width, height: height)
        content.order = rows
        guard let first = empty.first, let last = empty.last else { return }
        let middle = height / 2, step = first.lineHeight + M.emptyGap
        first.place(x: 0, midY: middle - step / 2, width: width)
        last.place(x: 0, midY: middle + step / 2, width: width)
    }

    private func layoutLevels() {
        typealias M = Metrics.Chat.Models
        guard !levels.isEmpty else { return }
        if look.isBelow {
            let top = bounds.height - look.reasoning, middle = top + look.reasoning / 2, x = look.rail + look.padding + M.rowX
            levelTitle.place(x: x, midY: middle, width: levelTitle.naturalWidth)
            let start = levelTitle.frame.maxX + M.rowX, room = max(0, bounds.width - look.padding - start)
            let width = (room - M.stripGap * CGFloat(levels.count - 1)) / CGFloat(levels.count)
            for (index, level) in levels.enumerated() {
                level.frame = CGRect(x: start + CGFloat(index) * (width + M.stripGap), y: middle - M.strip / 2, width: width, height: M.strip)
            }
            return
        }
        let x = bounds.width - look.reasoning + look.padding, width = look.reasoning - look.padding * 2
        levelTitle.place(x: x + M.rowX, midY: look.padding + look.search / 2, width: width - M.rowX)
        for (index, level) in levels.enumerated() {
            level.frame = CGRect(x: x, y: look.padding + look.search + CGFloat(index) * M.level, width: width, height: M.level)
        }
    }

    private func drawLines() {
        typealias M = Metrics.Chat.Models
        tokens.dialogBorder.ns.setFill()
        let line = Metrics.border
        CGRect(x: look.rail - line, y: 0, width: line, height: bounds.height).fill()
        let y = look.padding + look.cell + M.cellGap
        CGRect(x: (look.rail - M.divider) / 2, y: y, width: M.divider, height: line).fill()
        guard !levels.isEmpty else { return }
        if look.isBelow {
            CGRect(x: look.rail, y: bounds.height - look.reasoning, width: bounds.width - look.rail, height: line).fill()
        } else {
            CGRect(x: bounds.width - look.reasoning, y: 0, width: line, height: bounds.height).fill()
        }
    }
}

final class ChatMenuContent: NSView {
    var order: [NSView] = [] {
        didSet { setAccessibilityChildrenInNavigationOrder(order) }
    }
    override var isFlipped: Bool { true }
}

/// An account, the favorites, or, without any of them, the button that adds one.
private final class ChatModelTab: Clickable {
    let tab: ChatModelMenuState.Tab?
    private let agent: Agent?
    private let badge: String
    private let sizes: Metrics.Chat.Models.Layout
    private let tokens: Tokens
    private let face: SurfaceView
    private lazy var drawing = FaceView { [unowned self] in drawMark() }
    private let focusOutline: FocusOutline
    private var isChosen = false

    init(
        _ tab: ChatModelMenuState.Tab?, agent: Agent?, badge: String, label: String, sizes: Metrics.Chat.Models.Layout, theme: Theme
    ) {
        self.tab = tab
        self.agent = agent
        self.badge = badge
        self.sizes = sizes
        tokens = .of(theme)
        face = SurfaceView(.raised, radius: Metrics.Chat.Models.cellRadius, theme: theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: Metrics.Chat.Models.cellRadius)
        super.init(label: label)
        toolTip = label
        face.isHidden = true
        focusOutline.isHidden = true
        for view in [focusOutline, face, drawing] { addSubview(view) }
    }

    func show(isChosen: Bool, isFocused: Bool) {
        self.isChosen = isChosen
        face.isHidden = !isChosen && shade == nil
        focusOutline.isHidden = !isFocused
        setAccessibilitySelected(isChosen)
        drawing.needsDisplay = true
    }

    private var shade: AlphaColor? { Surface.pointer(look, tokens.theme) }

    override func hoverChanged() {
        face.kind = isChosen ? .raised : .subtle
        face.isHidden = !isChosen && shade == nil
    }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        for view in [face, drawing] { view.frame = bounds }
    }

    private func drawMark() {
        typealias M = Metrics.Chat.Models
        func place(_ side: CGFloat) -> CGRect {
            CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        }
        let color = (isChosen ? tokens.text : tokens.secondary).ns
        guard let agent else {
            if tab == nil { return ChatIcon.plus.draw(in: place(M.addIcon), color: color) }
            return ChatIcon.star.draw(in: place(sizes.star), color: color)
        }
        AgentArtwork.draw(agent, theme: tokens.theme, in: place(sizes.art), fallbackColor: color)
        guard !badge.isEmpty else { return }
        let width = (badge as NSString).size(withAttributes: [.font: Fonts.chatRailBadge]).width.rounded(.up) + M.badgeX * 2
        let box = CGRect(
            x: bounds.maxX - M.badgeInset - width, y: bounds.maxY - M.badgeInset - M.badge, width: width, height: M.badge
        )
        ChatBadge.draw(badge, in: box, radius: M.badgeRadius, font: Fonts.chatRailBadge, tokens: tokens)
    }
}

private final class ChatModelRow: Clickable {
    let row: ChatModelMenuState.Row
    var onStar: (() -> Void)?
    private let isCurrent: Bool
    private let shortcut: String
    private let showsAgent: Bool
    private let sizes: Metrics.Chat.Models.Layout
    private let tokens: Tokens
    private let name: TextLabel
    private let star: ChatIconButton
    private lazy var drawing = FaceView { [unowned self] in drawRow() }
    private let focusOutline: FocusOutline
    private let starOutline: FocusOutline
    private var isMarked = false

    init(
        _ row: ChatModelMenuState.Row, isCurrent: Bool, shortcut: String, showsAgent: Bool, sizes: Metrics.Chat.Models.Layout,
        theme: Theme
    ) {
        typealias M = Metrics.Chat.Models
        self.row = row
        self.isCurrent = isCurrent
        self.shortcut = shortcut
        self.showsAgent = showsAgent
        self.sizes = sizes
        tokens = .of(theme)
        name = TextLabel(row.name, font: isCurrent ? Fonts.chatPillStrong : Fonts.chatPill, color: tokens.text.ns)
        star = ChatIconButton(
            row.isFavorite ? .filledStar : .star, size: M.favorite,
            label: row.isFavorite ? "Tirar \(row.name) dos favoritos" : "Pôr \(row.name) nos favoritos", theme: theme
        )
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: M.rowRadius - Metrics.focus, isHollow: true)
        starOutline = FocusOutline(color: tokens.accent.ns, isHollow: true)
        super.init(label: [row.name, row.isFast ? "rápido" : "", showsAgent ? row.agent.displayName : "", row.badge]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        star.isMarked = row.isFavorite
        name.setAccessibilityElement(false)
        focusOutline.isHidden = true
        starOutline.isHidden = true
        star.onClick = { [weak self] in self?.onStar?() }
        for view in [drawing, name, star, focusOutline, starOutline] { addSubview(view) }
    }

    func show(isMarked: Bool, isFocused: Bool, isStarFocused: Bool) {
        self.isMarked = isMarked
        focusOutline.isHidden = !isFocused
        starOutline.isHidden = !isStarFocused
        setAccessibilitySelected(isMarked)
        drawing.needsDisplay = true
    }

    override func hoverChanged() { drawing.needsDisplay = true }
    override func pressChanged() { drawing.needsDisplay = true }

    private var before: CGFloat {
        typealias M = Metrics.Chat.Models
        return M.rowX + (showsAgent ? sizes.star + M.rowGap : 0) + (row.isFast ? M.fast + M.rowGap : 0)
    }

    private var after: CGFloat {
        typealias M = Metrics.Chat.Models
        let key = shortcut.isEmpty ? 0 : keyWidth + M.rowGap
        return M.rowX + key + M.favoriteArea + (isCurrent ? M.check + M.rowGap : 0)
    }

    private var keyWidth: CGFloat {
        typealias M = Metrics.Chat.Models
        return max(M.keyCap, (shortcut as NSString).size(withAttributes: [.font: Fonts.chatStrip]).width.rounded(.up) + M.keyCapX * 2)
    }

    override func layout() {
        super.layout()
        typealias M = Metrics.Chat.Models
        drawing.frame = bounds
        focusOutline.surround(bounds.insetBy(dx: Metrics.focus, dy: Metrics.focus))
        name.place(x: before, midY: bounds.midY, width: max(0, bounds.width - before - after))
        let end = bounds.width - M.rowX - (shortcut.isEmpty ? 0 : keyWidth + M.rowGap)
        star.frame = CGRect(x: end - M.favoriteArea, y: bounds.midY - M.favoriteArea / 2, width: M.favoriteArea, height: M.favoriteArea)
        starOutline.surround(star.frame.insetBy(dx: Metrics.focus, dy: Metrics.focus))
    }

    private func drawRow() {
        typealias M = Metrics.Chat.Models
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if isMarked { Surface.of(.subtle, tokens.theme, options: .current).draw(in: bounds, radius: M.rowRadius, context: context) }
        if let highlight = Surface.pointer(look, tokens.theme) {
            highlight.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: M.rowRadius, yRadius: M.rowRadius).fill()
        }
        func place(_ x: CGFloat, _ side: CGFloat) -> CGRect { CGRect(x: x, y: bounds.midY - side / 2, width: side, height: side) }
        var x = M.rowX
        if showsAgent {
            AgentArtwork.draw(row.agent, theme: tokens.theme, in: place(x, sizes.star), fallbackColor: tokens.secondary.ns)
            x += sizes.star + M.rowGap
        }
        if row.isFast { ChatIcon.bolt.draw(in: place(x, M.fast), color: tokens.secondary.ns) }
        if isCurrent { ChatIcon.check.draw(in: place(star.frame.minX - M.rowGap / 2 - M.check, M.check), color: tokens.blue.ns) }
        guard !shortcut.isEmpty else { return }
        let box = CGRect(x: bounds.width - M.rowX - keyWidth, y: bounds.midY - M.keyCap / 2, width: keyWidth, height: M.keyCap)
        ChatBadge.draw(shortcut, in: box, radius: M.keyCapRadius, font: Fonts.chatStrip, tokens: tokens)
    }
}

private final class ChatLevelRow: Clickable {
    let id: String
    private let isInStrip: Bool
    private let tokens: Tokens
    private let name: TextLabel
    private let face: SurfaceView
    private let focusOutline: FocusOutline
    private var isChosen = false

    init(_ text: String, id: String, isInStrip: Bool, theme: Theme) {
        self.id = id
        self.isInStrip = isInStrip
        tokens = .of(theme)
        name = TextLabel(text, font: isInStrip ? Fonts.chatStrip : Fonts.chatPill, color: tokens.text.ns, centered: isInStrip)
        face = SurfaceView(.raised, radius: isInStrip ? nil : Metrics.Chat.Models.levelRadius, theme: theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: isInStrip ? nil : Metrics.Chat.Models.levelRadius)
        super.init(label: "Raciocínio \(text)")
        setAccessibilityRole(.radioButton)
        name.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [focusOutline, face, name] { addSubview(view) }
    }

    func show(isChosen: Bool, isFocused: Bool) {
        self.isChosen = isChosen
        focusOutline.isHidden = !isFocused
        setAccessibilityValue(isChosen ? 1 : 0)
        hoverChanged()
    }

    override func hoverChanged() {
        face.kind = isChosen ? .raised : .subtle
        face.isHidden = !isChosen && look == .normal
        name.color = (isChosen || look != .normal ? tokens.text : tokens.secondary).ns
    }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        face.frame = bounds
        let x = isInStrip ? 0 : Metrics.Chat.Models.rowX
        name.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x * 2))
    }
}
