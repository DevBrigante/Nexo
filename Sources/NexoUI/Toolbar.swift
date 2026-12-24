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
    private let fullFolder: String
    private var tokens: Tokens

    /// `folder` is where the terminal will start, as it shows. `branch` is the Git branch, "Sem Git", "HEAD destacado", or nil.
    init(folder text: String, branch branchText: String? = nil, theme: Theme) {
        fullFolder = text
        tokens = .of(theme)
        folder = TextLabel(text, font: Fonts.preview, color: tokens.blue.ns)
        branch = TextLabel(branchText ?? "", font: Fonts.preview, color: tokens.blue.ns)
        super.init(frame: .zero)
        branch.isHidden = branch.text.isEmpty
        addSubview(folder)
        addSubview(branch)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var branchText: String? {
        get { branch.text.isEmpty ? nil : branch.text }
        set {
            branch.text = newValue ?? ""
            needsLayout = true
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        folder.color = tokens.blue.ns
        branch.color = tokens.blue.ns
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private var folderLineY: CGFloat { bounds.height - Metrics.TerminalPreview.textBase + Metrics.TerminalPreview.icon / 2 }

    override func layout() {
        super.layout()
        typealias P = Metrics.TerminalPreview
        let available = max(0, bounds.width - P.textX - P.rightMargin)
        let folderWidth: CGFloat
        if !branch.text.isEmpty, available >= P.minFolderWidth + P.branchGap + branch.naturalWidth {
            let branchWidth = branch.naturalWidth
            branch.isHidden = false
            branch.place(x: bounds.width - P.rightMargin - branchWidth, midY: folderLineY, width: branchWidth)
            folderWidth = available - branchWidth - P.branchGap
        } else {
            branch.isHidden = true
            folderWidth = available
        }
        folder.place(x: P.textX, midY: folderLineY, width: folderWidth)
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: folder.font]).width
        if characterWidth > 0 {
            folder.text = truncateMiddle(fullFolder, to: Int(folderWidth / characterWidth))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias P = Metrics.TerminalPreview
        let outline = NSBezierPath(
            roundedRect: bounds.insetBy(dx: P.thickness / 2, dy: P.thickness / 2), xRadius: P.radius, yRadius: P.radius
        )
        tokens.previewFill.ns.setFill()
        outline.fill()
        outline.lineWidth = P.thickness
        outline.setLineDash(P.dash, count: P.dash.count, phase: 0)
        tokens.blue.ns.setStroke()
        outline.stroke()
        Icon.folder.draw(
            in: CGRect(x: P.iconX, y: folderLineY - P.icon / 2, width: P.icon, height: P.icon), color: tokens.blue.ns
        )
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
