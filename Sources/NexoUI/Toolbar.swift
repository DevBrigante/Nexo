import AppKit

/// The top toolbar. In this version it only has the terminal tool.
/// `CanvasView` hands it the clicks, because the window title bar would get them first.
final class ToolbarView: NSView {
    let terminalButton: ToolButton
    private var tokens: Tokens

    init(theme: Theme) {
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

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        terminalButton.apply(theme)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        terminalButton.frame = bounds.centered(Metrics.Toolbar.highlight)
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

/// The dashed rectangle where the terminal will appear.
final class TerminalPreviewView: NSView {
    let folder: TextLabel
    let branch: TextLabel
    private var tokens: Tokens
    private var fullFolder: String
    private var fullBranch: String?
    private(set) var showsIcon = false

    init(theme: Theme, folder: String = "~", branch: String? = nil) {
        tokens = .of(theme)
        fullFolder = folder
        fullBranch = branch
        self.folder = TextLabel(font: Fonts.preview, color: tokens.blue.ns)
        self.branch = TextLabel(font: Fonts.preview, color: tokens.blue.ns)
        super.init(frame: .zero)
        addSubview(self.folder)
        addSubview(self.branch)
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
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private var folderLineY: CGFloat { bounds.height - Metrics.TerminalPreview.textBase + Metrics.TerminalPreview.icon / 2 }

    private func placeTexts() {
        typealias P = Metrics.TerminalPreview
        guard bounds.height >= P.minHeightForText else {
            hideDestination()
            return
        }
        let charWidth = ("0" as NSString).size(withAttributes: [.font: folder.font]).width
        let available = bounds.width - P.textX - P.rightMargin
        let columns = charWidth > 0 ? Int(available / charWidth) : 0
        guard let fitted = fitDestination(folder: fullFolder, branch: fullBranch, columns: columns) else {
            hideDestination()
            return
        }
        if !showsIcon {
            showsIcon = true
            needsDisplay = true
        }
        folder.isHidden = false
        folder.text = fitted.folder
        if let fittedBranch = fitted.branch {
            branch.isHidden = false
            branch.text = fittedBranch
            let folderWidth = min(folder.naturalWidth, max(0, available))
            let branchWidth = min(branch.naturalWidth, max(0, available))
            let minBranchX = P.textX + folderWidth + charWidth
            let preferredBranchX = min(bounds.width - P.branchInset, bounds.width - P.rightMargin - branchWidth)
            let branchX = max(minBranchX, preferredBranchX)
            let maxBranchWidth = max(0, bounds.width - P.rightMargin - branchX)
            folder.place(x: P.textX, midY: folderLineY, width: folderWidth)
            branch.place(x: branchX, midY: folderLineY, width: min(branchWidth, maxBranchWidth))
        } else {
            branch.isHidden = true
            branch.text = ""
            folder.place(x: P.textX, midY: folderLineY, width: max(0, available))
        }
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
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        text.color = tokens.tipText.ns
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
