import AppKit
import NexoCanvas

/// The buttons beside the desk that do not belong to anything else. The window draws what they are on.
/// `CanvasView` hands it the clicks, and puts the search and the button that creates over it.
final class ToolbarView: NSView {
    let mapButton: RailButton

    init(theme: Theme) {
        mapButton = RailButton(.map, label: "Mapa do projeto", theme: theme)
        super.init(frame: .zero)
        mapButton.setAccessibilityExpanded(false)
        addSubview(mapButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { mapButton.apply(theme) }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias R = Metrics.Rail
        let side = Metrics.Button.rail
        mapButton.frame = CGRect(
            x: (bounds.width - side) / 2, y: bounds.height - R.bottomInset - side, width: side, height: side
        )
    }
}

/// A round button of the rail, or the one that creates, which is blue.
final class RailButton: Clickable {
    /// What it opened, or the tool it turned on, is still there.
    var isOpen = false { didSet { if isOpen != oldValue { showLook() } } }
    private let icon: DeskIcon
    private var theme: Theme
    private let face: SurfaceView
    private lazy var drawing = FaceView { [unowned self] in drawIcon() }
    private var creates: Bool { icon == .plus }

    init(_ icon: DeskIcon, label: String, help: String? = nil, theme: Theme) {
        self.icon = icon
        self.theme = theme
        face = SurfaceView(icon == .plus ? .create : .railButton, theme: theme)
        super.init(label: label)
        if let help { setAccessibilityHelp(help) }
        addSubview(face)
        addSubview(drawing)
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        face.theme = theme
        drawing.needsDisplay = true
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    /// Under the pointer one of the rail rises. Pressed, it stays up and gets darker.
    private func showLook() {
        if creates {
            face.state = isOpen ? .pressed : look
        } else {
            face.kind = isOpen || look != .normal ? .raised : .railButton
            face.state = !isOpen && look == .hovered ? .normal : look
        }
        drawing.needsDisplay = true
    }

    override func layout() {
        super.layout()
        face.frame = bounds
        drawing.frame = bounds
    }

    private func drawIcon() {
        let tokens = Tokens.of(theme), side = creates ? Metrics.Rail.createIcon : Metrics.Button.roundIcon
        let color = creates ? tokens.primaryButtonText : isOpen ? tokens.blue : look == .normal ? tokens.secondary : tokens.text
        icon.draw(in: CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side), color: color.ns)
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
    private let card: SurfaceView

    init(theme: Theme) {
        text = TextLabel("Fechar terminal", font: Fonts.tip, color: Tokens.of(theme).tipText.ns, centered: true)
        card = SurfaceView(.menu, theme: theme)
        typealias T = Metrics.Tip
        super.init(frame: CGRect(x: 0, y: 0, width: text.naturalWidth + T.padding * 2, height: T.height))
        setAccessibilityElement(false)
        text.setAccessibilityElement(false)
        addSubview(card)
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        text.color = Tokens.of(theme).tipText.ns
        card.theme = theme
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        card.frame = bounds
        text.place(x: 0, midY: bounds.midY, width: bounds.width)
    }
}
