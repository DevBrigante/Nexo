import AppKit
import NexoCanvas
import NexoProtocol

/// The projects at the top of the window: the names of a few, and the button of the list of all. A narrow window has only
/// the button, with the open one on it. Nothing else in the header depends on it, so it may leave and come back by itself.
final class WorkspaceStrip: NSView {
    private struct Item: Equatable {
        let id: UUID
        let name: String
        let mark: WorkspaceMark?
        let isOpen: Bool
    }

    let listButton: WorkspaceBar
    private(set) var tabs: [WorkspaceTab] = []
    var openTab: WorkspaceTab? { tabs.first(where: \.isOpen) }
    var onChoose: ((UUID) -> Void)?
    /// The names are others, and take another width.
    var onChange: (() -> Void)?
    private var items: [Item] = []
    private var theme: Theme
    private let well: SurfaceView

    init(theme: Theme) {
        self.theme = theme
        listButton = WorkspaceBar(theme: theme)
        well = SurfaceView(.well, radius: Metrics.WorkspaceStrip.radius, theme: theme)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Projetos")
        addSubview(well)
        addSubview(listButton)
        listButton.onLook = { [weak self] in self?.showLook($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        self.theme = theme
        well.theme = theme
        listButton.apply(theme)
        tabs.forEach { $0.apply(theme) }
    }

    /// `last` goes after the ones of the list.
    func show(_ list: [Workspace], open: UUID?, last: Workspace? = nil) {
        let items = ProjectStrip.projects(of: list, open: open, last: last).map {
            Item(id: $0.id, name: CleanName.clean($0.name), mark: WorkspaceMark(of: $0.look), isOpen: $0.id == open)
        }
        guard items != self.items else { return }
        self.items = items
        let earlier = tabs
        tabs = items.map { item in
            let tab = earlier.first { $0.id == item.id } ?? add(item.id)
            tab.show(item.name, mark: item.mark, isOpen: item.isOpen)
            return tab
        }
        for tab in earlier where !tabs.contains(tab) { tab.removeFromSuperview() }
        onChange?()
    }

    private func add(_ id: UUID) -> WorkspaceTab {
        let tab = WorkspaceTab(id, theme: theme)
        tab.onClick = { [weak self] in self?.onChoose?(id) }
        // In a narrow window the button covers it.
        addSubview(tab, positioned: .below, relativeTo: listButton)
        return tab
    }

    /// In the middle of the window, or as near to it as the bar of the worktrees lets.
    func place(in area: CGRect, endingBefore end: CGFloat) {
        typealias S = Metrics.WorkspaceStrip
        let available = max(0, end - S.gapBeforeBranch - S.minX), alone = CanvasMetrics.isNarrow(area.width) ? openTab : nil
        listButton.project = alone?.name.text
        for tab in tabs { tab.sharesPlace = tab === alone }
        showLook(listButton.look)
        if let alone { return place(alone: alone, in: available) }
        let around = S.padding * 2 + S.item
        let room = max(0, available - around - S.gap)
        let kept = ProjectStrip.fitting(tabs.map(\.width), open: tabs.firstIndex { $0.isOpen }, gap: S.gap, in: room)
        var x = S.padding, moved = false
        for (index, tab) in tabs.enumerated() {
            tab.isHidden = !kept.contains(index)
            guard !tab.isHidden else { continue }
            // The row takes the clicks from the top to the bottom.
            let place = CGRect(x: x, y: 0, width: min(tab.width, room), height: S.height)
            if tab.frame != place { (tab.frame, moved) = (place, true) }
            x = place.maxX + S.gap
        }
        listButton.frame = CGRect(x: x, y: 0, width: S.item + S.padding, height: S.height)
        let width = listButton.frame.maxX, middle = (area.midX - width / 2).rounded()
        let place = CGRect(
            x: max(S.minX, min(middle, S.minX + available - width)), y: S.y, width: width, height: S.height
        )
        if frame != place { (frame, moved) = (place, true) }
        well.frame = bounds
        // Another name may be under the pointer now, and macOS does not tell.
        if moved { for tab in tabs where tab.isHovered { tab.findPointer() } }
    }

    private func place(alone open: WorkspaceTab, in available: CGFloat) {
        typealias S = Metrics.WorkspaceStrip
        for tab in tabs { tab.isHidden = tab !== open }
        let width = min(open.width, max(0, available - S.padding * 2))
        open.frame = CGRect(x: S.padding, y: 0, width: width, height: S.height)
        frame = CGRect(x: S.minX, y: S.narrowY, width: width + S.padding * 2, height: S.height)
        well.frame = bounds
        listButton.frame = bounds
    }

    private func showLook(_ look: Surface.State) {
        for tab in tabs { tab.lookOfButton = tab.sharesPlace ? look : nil }
    }

    override var isFlipped: Bool { true }
    /// What shows of it, in order.
    var controls: [Clickable] { (listButton.project == nil ? tabs.filter { !$0.isHidden } : []) + [listButton] }
    override func accessibilityChildren() -> [Any]? { controls }
}

/// The name of a project, which goes to it.
final class WorkspaceTab: Clickable {
    let id: UUID
    let name: TextLabel
    private(set) var isOpen = false
    /// With the whole name, up to a limit.
    var width: CGFloat {
        min(name.naturalWidth, Metrics.WorkspaceStrip.nameWidth) + beforeName + afterName
    }
    /// `nil` for a project without a symbol or a color, which has only its name.
    private(set) var mark: WorkspaceMark?
    private var beforeName: CGFloat {
        typealias M = Metrics.StripSymbol
        return mark == nil ? Metrics.WorkspaceStrip.itemPadding : M.leading + M.size + M.gap
    }
    /// Under the button of the list, which draws the arrow after the name and answers for the pointer.
    fileprivate var sharesPlace = false { didSet { if sharesPlace != oldValue { needsLayout = true } } }
    fileprivate var lookOfButton: Surface.State? { didSet { if lookOfButton != oldValue { showLook() } } }
    private var afterName: CGFloat {
        typealias S = Metrics.WorkspaceStrip
        return sharesPlace ? S.narrowArrowGap + S.narrowArrow + S.narrowArrowEnd : S.itemPadding
    }
    private var theme: Theme
    private let face: SurfaceView
    private lazy var symbol = FaceView { [unowned self] in drawSymbol() }
    private lazy var bright = FaceView { [unowned self] in drawBright() }

    init(_ id: UUID, theme: Theme) {
        self.id = id
        self.theme = theme
        name = TextLabel(font: Fonts.workspaceTab, color: Tokens.of(theme).secondary.ns)
        face = SurfaceView(.activeItem, radius: Metrics.WorkspaceStrip.itemRadius, theme: theme)
        super.init(label: "")
        setAccessibilityRole(.radioButton)
        setAccessibilitySubrole(NSAccessibility.Subrole(rawValue: "AXTabButton"))
        setAccessibilityValue(false)
        name.setAccessibilityElement(false)
        for view in [face, symbol, name, bright] { addSubview(view) }
        showLook()
    }

    func show(_ text: String, mark: WorkspaceMark? = nil, isOpen: Bool) {
        self.isOpen = isOpen
        self.mark = mark
        name.text = text
        name.font = isOpen ? Fonts.openWorkspaceTab : Fonts.workspaceTab
        setAccessibilityLabel(text)
        setAccessibilityValue(isOpen)
        showLook()
        needsLayout = true
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        face.theme = theme
        showLook()
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    private func showLook() {
        let tokens = Tokens.of(theme)
        face.isHidden = !isOpen
        face.state = lookOfButton ?? look
        // The letters of the open one have a gradient.
        name.isHidden = isOpen
        name.color = (isOpen || look != .normal ? tokens.text : tokens.secondary).ns
        bright.isHidden = !isOpen
        bright.needsDisplay = true
        symbol.isHidden = mark == nil
        symbol.needsDisplay = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        typealias S = Metrics.WorkspaceStrip
        face.frame = bounds.insetBy(dx: 0, dy: S.padding)
        name.place(x: beforeName, midY: bounds.midY, width: max(0, bounds.width - beforeName - afterName))
        // All of the start of the tab: behind an emoji there may be a disc, which is larger.
        symbol.frame = CGRect(x: 0, y: 0, width: beforeName, height: bounds.height)
        bright.frame = name.frame
        bright.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isOpen, let color = Surface.pointer(look, theme), let context = NSGraphicsContext.current?.cgContext else { return }
        context.addPath(Surface.path(bounds.insetBy(dx: 0, dy: Metrics.WorkspaceStrip.padding), radius: Metrics.WorkspaceStrip.itemRadius))
        context.setFillColor(color.ns.cgColor)
        context.fillPath()
    }

    private func drawSymbol() {
        typealias M = Metrics.StripSymbol
        let tokens = Tokens.of(theme), place = CGRect(x: M.leading, y: bounds.midY - M.size / 2, width: M.size, height: M.size)
        let color = isOpen ? Surface.activeItemIcon(theme) : look != .normal ? tokens.text : tokens.secondary
        mark?.draw(in: place, color: color, onLight: isOpen, theme: theme)
    }

    private func drawBright() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer {
            context.endTransparencyLayer()
            context.restoreGState()
        }
        name.draw(name.bounds)
        context.setBlendMode(.sourceIn)
        Surface(fill: .linear(Surface.activeItemText(theme))).draw(in: name.bounds, radius: 0, context: context)
    }
}

/// Opens the list of all the projects. In a narrow window it is over the name of the open one.
/// Shows a blue dot when another project has a foreground program running.
final class WorkspaceBar: Clickable {
    let runningDot: RunningDotView
    private var theme: Theme

    /// True when at least one program is running in the foreground of another project.
    var hasOtherRunning = false {
        didSet {
            guard hasOtherRunning != oldValue else { return }
            runningDot.isHidden = !hasOtherRunning
            updateAccessibility()
        }
    }

    /// The one it is over. `nil` when it has only the arrow.
    fileprivate(set) var project: String? {
        didSet {
            guard project != oldValue else { return }
            setAccessibilityValue(project)
            needsLayout = true
            needsDisplay = true
        }
    }
    fileprivate var onLook: ((Surface.State) -> Void)?

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
            needsDisplay = true
        }
    }

    init(theme: Theme) {
        self.theme = theme
        runningDot = RunningDotView(theme: theme)
        super.init(label: "")
        runningDot.isHidden = true
        updateAccessibility()
        setAccessibilityExpanded(false)
        addSubview(runningDot)
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        runningDot.apply(theme)
        needsDisplay = true
    }

    private func updateAccessibility() {
        let base = "Trocar de projeto"
        setAccessibilityLabel(hasOtherRunning ? "\(base), programas rodando em outro projeto" : base)
    }

    override func layout() {
        super.layout()
        typealias S = Metrics.WorkspaceStrip
        // As far from the arrow in both.
        runningDot.frame = CGRect(x: circle.minX + S.dot.x, y: S.dot.y, width: S.dotSide, height: S.dotSide)
    }

    override func hoverChanged() { onLook?(look) }
    override func pressChanged() { onLook?(look) }

    /// Around the arrow.
    private var circle: CGRect {
        typealias S = Metrics.WorkspaceStrip
        let x = project == nil ? 0 : bounds.width - S.padding - S.narrowArrowEnd - (S.narrowArrow + S.item) / 2
        return CGRect(x: x, y: S.padding, width: S.item, height: S.item)
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias S = Metrics.WorkspaceStrip
        let circle = circle, tokens = Tokens.of(theme), side = project == nil ? S.arrow : S.narrowArrow
        if project == nil, let color = Surface.pointer(look, theme) {
            color.ns.setFill()
            NSBezierPath(ovalIn: circle).fill()
        }
        DeskIcon.down.draw(
            in: circle.insetBy(dx: (S.item - side) / 2, dy: (S.item - side) / 2),
            color: (isOpen || project != nil ? tokens.blue : look == .normal ? tokens.secondary : tokens.text).ns
        )
    }
}

/// The 6 pt blue indicator dot shown on `WorkspaceBar` when another project has a foreground program.
final class RunningDotView: NSView {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        tokens.blue.ns.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}
