import AppKit
import NexoCanvas

/// The top toolbar: the terminal tool, and the ones of the other elements that have one.
/// `CanvasView` hands it the clicks, because the window title bar would get them first.
final class ToolbarView: NSView {
    let terminalButton: ToolButton
    /// After the one of the terminal, in this order.
    private(set) var elementButtons: [(element: CanvasElement, button: ToolButton)] = []
    private var theme: Theme
    private var tokens: Tokens

    init(theme: Theme) {
        self.theme = theme
        tokens = .of(theme)
        terminalButton = ToolButton(
            .terminal, label: "Terminal", help: "Clique e arraste no canvas para desenhar a área de um terminal", theme: theme
        )
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        addSubview(terminalButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func add(_ tool: ElementTool, for element: CanvasElement, onClick: @escaping () -> Void) {
        let button = ToolButton(tool.icon, label: tool.label, help: tool.help, theme: theme)
        button.onClick = onClick
        elementButtons.append((element, button))
        addSubview(button)
        needsLayout = true
    }

    /// The one that draws, if any.
    func show(tool: CanvasElement?) {
        terminalButton.isActive = tool == .terminal
        for (element, button) in elementButtons { button.isActive = tool == element }
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        tokens = .of(theme)
        terminalButton.apply(theme)
        for (_, button) in elementButtons { button.apply(theme) }
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias B = Metrics.Toolbar
        for (i, button) in ([terminalButton] + elementButtons.map(\.button)).enumerated() {
            let place = CGRect(x: CGFloat(i) * B.step, y: 0, width: B.size.width, height: bounds.height)
            button.frame = place.centered(B.highlight)
        }
    }

    /// Wider with each tool.
    var size: CGSize {
        typealias B = Metrics.Toolbar
        return CGSize(width: B.size.width + CGFloat(elementButtons.count) * B.step, height: B.size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(
            bounds, radius: Metrics.Toolbar.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns
        )
    }
}

/// An icon that turns a canvas tool on and off.
final class ToolButton: Clickable {
    var isActive = false {
        didSet {
            setAccessibilityValue(isActive ? 1 : 0)
            needsDisplay = true
        }
    }
    private let icon: Icon
    private var tokens: Tokens

    init(_ icon: Icon, label: String, help: String, theme: Theme) {
        self.icon = icon
        tokens = .of(theme)
        super.init(label: label)
        setAccessibilitySubrole(.toggle)
        setAccessibilityValue(0)
        setAccessibilityHelp(help)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias B = Metrics.Toolbar
        if isActive {
            tokens.activeIconBackground.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: B.highlightRadius, yRadius: B.highlightRadius).fill()
        }
        icon.draw(
            in: bounds.centered(CGSize(width: B.icon, height: B.icon)), color: (isActive ? tokens.blue : tokens.text).ns
        )
    }
}

private extension CGRect {
    func centered(_ size: CGSize) -> CGRect {
        CGRect(x: midX - size.width / 2, y: midY - size.height / 2, width: size.width, height: size.height)
    }
}

/// The dashed rectangle where the element will appear.
final class TerminalPreviewView: NSView {
    let folder: TextLabel
    let branch: TextLabel
    private var tokens: Tokens
    private var fullFolder: String
    private var fullBranch: String?
    /// Whether what is being drawn starts in a folder.
    private let hasDestination: Bool
    private(set) var showsIcon = false
    /// The point where the drawing began, on the corner that stays.
    private(set) lazy var origin = FaceView { [unowned self] in drawOrigin() }
    /// Where the drawing began, in the same points as the frame of this view.
    var start = CGPoint.zero

    init(theme: Theme, folder: String = "~", branch: String? = nil, hasDestination: Bool = true) {
        tokens = .of(theme)
        fullFolder = folder
        fullBranch = branch
        self.hasDestination = hasDestination
        self.folder = TextLabel(font: Fonts.preview, color: tokens.blue.ns)
        self.branch = TextLabel(font: Fonts.preview, color: tokens.blue.ns)
        super.init(frame: .zero)
        addSubview(self.folder)
        addSubview(self.branch)
        addSubview(origin)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(folder: String, branch: String?) {
        fullFolder = folder
        fullBranch = branch
        placeTexts()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        folder.color = tokens.blue.ns
        branch.color = tokens.blue.ns
        origin.needsDisplay = true
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private var folderLineY: CGFloat { bounds.height - Metrics.TerminalPreview.textBase + Metrics.TerminalPreview.icon / 2 }

    private func placeTexts() {
        typealias P = Metrics.TerminalPreview
        guard hasDestination, bounds.height >= P.minHeightForText else {
            hideDestination()
            return
        }
        let charWidth = ("0" as NSString).size(withAttributes: [.font: folder.font]).width
        let available = bounds.width - P.textX - P.rightMargin
        let columns = charWidth > 0 ? Int(available / charWidth) : 0
        guard var fitted = fitDestination(folder: fullFolder, branch: fullBranch, columns: columns) else {
            hideDestination()
            return
        }
        // These are not the name of a branch, and shortened they say nothing.
        if let label = fullBranch, [WorkspacePanelModel.noGit, WorkspacePanelModel.detachedHead].contains(label),
           fitted.branch != label {
            fitted = (truncateMiddle(fullFolder, to: columns), nil)
        }
        if !showsIcon {
            showsIcon = true
            needsDisplay = true
        }
        folder.isHidden = false
        folder.text = fitted.folder
        branch.isHidden = fitted.branch == nil
        branch.text = fitted.branch ?? ""
        placeDestination(
            folder: folder, branch: branch, charWidth: charWidth, midY: folderLineY,
            from: P.textX, to: bounds.width - P.rightMargin, branchX: bounds.width - P.branchInset
        )
    }

    private func hideDestination() {
        folder.text = ""
        branch.text = ""
        folder.isHidden = true
        branch.isHidden = true
        if showsIcon {
            showsIcon = false
            needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        placeTexts()
        // A drawing that began out of view has its point on the nearest corner.
        let side = Metrics.TerminalPreview.origin
        origin.frame = CGRect(
            x: (start.x > frame.midX ? bounds.maxX : 0) - side / 2, y: (start.y > frame.midY ? bounds.maxY : 0) - side / 2,
            width: side, height: side
        )
    }

    private func drawOrigin() {
        let thickness = Metrics.TerminalPreview.thickness
        let circle = NSBezierPath(ovalIn: origin.bounds.insetBy(dx: thickness / 2, dy: thickness / 2))
        circle.lineWidth = thickness
        tokens.toolbarBackground.ns.setFill()
        circle.fill()
        tokens.blue.ns.setStroke()
        circle.stroke()
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias P = Metrics.TerminalPreview
        let insetX = min(P.thickness / 2, bounds.width / 2)
        let insetY = min(P.thickness / 2, bounds.height / 2)
        let rect = bounds.insetBy(dx: insetX, dy: insetY)
        let radius = min(P.radius, min(rect.width, rect.height) / 2)
        let outline = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        tokens.previewFill.ns.setFill()
        outline.fill()
        outline.lineWidth = P.thickness
        outline.setLineDash(P.dash, count: P.dash.count, phase: 0)
        tokens.blue.ns.setStroke()
        outline.stroke()
        if showsIcon {
            Icon.folder.draw(
                in: CGRect(x: P.iconX, y: folderLineY - P.icon / 2, width: P.icon, height: P.icon), color: tokens.blue.ns
            )
        }
    }
}

/// The tip of the X. The system one is slow and does not follow the design.
final class TipView: NSView {
    let text: TextLabel
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        text = TextLabel("Fechar terminal", font: Fonts.tip, color: tokens.tipText.ns, centered: true)
        super.init(frame: CGRect(origin: .zero, size: Metrics.TerminalFrame.tip))
        setAccessibilityElement(false)
        text.setAccessibilityElement(false)
        applyShadow(tokens, Metrics.TerminalFrame.tipShadow)
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        text.color = tokens.tipText.ns
        applyShadow(tokens, Metrics.TerminalFrame.tipShadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        text.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        tokens.tipBackground.ns.setFill()
        let radius = Metrics.TerminalFrame.tipRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}
