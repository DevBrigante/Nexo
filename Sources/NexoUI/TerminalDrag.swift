import AppKit

/// The top toolbar. In this version it only has the terminal icon, where the drag starts.
/// The gesture is driven by `CanvasView`, which gets the events before the window title bar.
final class ToolbarView: NSView {
    var inUse = false { didSet { needsDisplay = true } }
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Terminal")
        setAccessibilityHelp("Arraste para o canvas para abrir um terminal")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        typealias B = Metrics.Toolbar
        drawCard(bounds, radius: B.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns)
        func centered(_ size: CGSize) -> CGRect {
            CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        }
        if inUse {
            tokens.activeIconBackground.ns.setFill()
            NSBezierPath(roundedRect: centered(B.highlight), xRadius: B.highlightRadius, yRadius: B.highlightRadius).fill()
        }
        Icon.terminal.draw(
            in: centered(CGSize(width: B.icon, height: B.icon)), color: (inUse ? tokens.blue : tokens.text).ns
        )
    }
}

/// The dashed rectangle where the terminal will appear.
final class DropPreviewView: NSView {
    let folder: TextLabel
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        // In this version the terminal always starts in the home folder.
        folder = TextLabel("~", font: Fonts.preview, color: tokens.blue.ns)
        super.init(frame: .zero)
        addSubview(folder)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        folder.color = tokens.blue.ns
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private var folderLineY: CGFloat { bounds.height - Metrics.DropPreview.textBase + Metrics.DropPreview.icon / 2 }

    override func layout() {
        super.layout()
        folder.place(x: Metrics.DropPreview.textX, midY: folderLineY, width: bounds.width - Metrics.DropPreview.textX * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias P = Metrics.DropPreview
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

/// The icon that follows the pointer.
final class DraggedIconView: NSView {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.DraggedIcon.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        typealias I = Metrics.DraggedIcon
        tokens.blue.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: I.radius, yRadius: I.radius).fill()
        let margin = (bounds.width - I.icon) / 2
        Icon.terminal.draw(in: bounds.insetBy(dx: margin, dy: margin), color: tokens.draggedIcon.ns)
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
