import AppKit
import NexoProtocol

/// The project button at the top left of the canvas. Shows the active project and a blue dot when another project has a
/// foreground program running.
final class WorkspaceBar: Clickable {
    let name: TextLabel
    let runningDot: RunningDotView
    private var tokens: Tokens

    var projectName = "" {
        didSet {
            let clean = CleanName.clean(projectName)
            guard clean != name.text else { return }
            name.text = clean
            updateAccessibility()
            needsLayout = true
        }
    }

    /// True when at least one program is running in the foreground of another project.
    var hasOtherRunning = false {
        didSet {
            guard hasOtherRunning != oldValue else { return }
            runningDot.isHidden = !hasOtherRunning
            updateAccessibility()
            needsLayout = true
        }
    }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
        }
    }

    init(theme: Theme) {
        tokens = .of(theme)
        name = TextLabel(font: Fonts.workspaceBar, color: tokens.text.ns)
        runningDot = RunningDotView(theme: theme)
        super.init(label: "Workspaces")
        name.setAccessibilityElement(false)
        runningDot.isHidden = true
        setAccessibilityHelp("Trocar de projeto")
        setAccessibilityExpanded(false)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        addSubview(name)
        addSubview(runningDot)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        name.color = tokens.text.ns
        runningDot.apply(theme)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    func place(in area: CGRect, toolbarMinX: CGFloat) {
        typealias W = Metrics.WorkspaceBar
        let available = max(0, toolbarMinX - W.x - W.gapBeforeToolbar)
        frame = CGRect(x: W.x, y: W.y, width: min(W.size.width, available), height: W.size.height)
    }

    private func updateAccessibility() {
        let base = name.text.isEmpty ? "Workspaces" : name.text
        setAccessibilityLabel(hasOtherRunning ? "\(base), programas rodando em outro projeto" : base)
    }

    override func layout() {
        super.layout()
        typealias W = Metrics.WorkspaceBar
        let arrowX = bounds.width - W.arrowInset
        let dotX = arrowX - W.dotGap - W.dot
        runningDot.frame = CGRect(x: dotX, y: ((bounds.height - W.dot) / 2).rounded(), width: W.dot, height: W.dot)
        let nameEnd = (hasOtherRunning ? dotX : arrowX) - W.nameTrailingGap
        name.place(x: W.nameX, midY: bounds.midY, width: max(0, nameEnd - W.nameX))
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias W = Metrics.WorkspaceBar
        drawCard(
            bounds, radius: Metrics.Toolbar.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns
        )
        Icon.side.draw(
            in: CGRect(x: W.iconX, y: (bounds.height - W.icon) / 2, width: W.icon, height: W.icon),
            color: tokens.secondary.ns
        )
        Icon.down.draw(
            in: CGRect(x: bounds.width - W.arrowInset, y: (bounds.height - W.arrow) / 2, width: W.arrow, height: W.arrow),
            color: tokens.secondary.ns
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
