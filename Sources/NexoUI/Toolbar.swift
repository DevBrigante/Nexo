import AppKit
import NexoCanvas

/// The buttons beside the desk that do not belong to anything else. The window draws what they are on.
/// `CanvasView` hands it the clicks, and puts the search and the button that creates over it.
final class ToolbarView: NSView {
    let mapButton: RailButton
    let feedbackButton: RailButton

    init(theme: Theme) {
        feedbackButton = RailButton(.feedback, label: "Enviar feedback", theme: theme)
        mapButton = RailButton(.map, label: "Mapa do projeto", theme: theme)
        super.init(frame: .zero)
        mapButton.setAccessibilityExpanded(false)
        addSubview(feedbackButton)
        addSubview(mapButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        feedbackButton.apply(theme)
        mapButton.apply(theme)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias R = Metrics.Rail
        let side = Metrics.Button.rail
        mapButton.frame = CGRect(
            x: (bounds.width - side) / 2, y: bounds.height - R.bottomInset - side, width: side, height: side
        )
        feedbackButton.frame = mapButton.frame.offsetBy(dx: 0, dy: -side - R.gap)
    }
}

/// A round button of the rail, or the one that creates, which is blue.
final class RailButton: Clickable {
    /// What it opened, or the tool it turned on, is still there.
    var isOpen = false { didSet { if isOpen != oldValue { showLook() } } }
    var onHover: ((Bool) -> Void)?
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

    override func hoverChanged() {
        showLook()
        onHover?(isHovered)
    }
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

/// The dashed place of the element that is being drawn, with what it will be and where a terminal starts.
final class TerminalPreviewView: NSView {
    let name: TextLabel
    let folder: TextLabel
    let branch: TextLabel
    private let separator: TextLabel
    private let icon: DeskIcon
    private var tokens: Tokens
    private var fullFolder: String
    private var fullBranch: String?
    /// Whether what is being drawn starts in a folder.
    private let hasDestination: Bool
    var showsName: Bool { !name.isHidden }

    init(
        _ tool: ElementTool = CreateMenuView.Entry.terminal.tool, theme: Theme, folder: String = "~", branch: String? = nil,
        hasDestination: Bool = true
    ) {
        tokens = .of(theme)
        icon = tool.icon
        fullFolder = folder
        fullBranch = branch
        self.hasDestination = hasDestination
        name = TextLabel(tool.label, font: Fonts.frameTitle, color: tokens.text.ns)
        self.folder = TextLabel(font: Fonts.preview, color: tokens.secondary.ns)
        self.branch = TextLabel(font: Fonts.preview, color: tokens.secondary.ns)
        separator = TextLabel("·", font: Fonts.preview, color: tokens.secondary.ns)
        separator.setAccessibilityElement(false)
        super.init(frame: .zero)
        for label in [name, self.folder, separator, self.branch] { addSubview(label) }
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
        name.color = tokens.text.ns
        for label in [folder, separator, branch] { label.color = tokens.secondary.ns }
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    private func placeTexts() {
        typealias P = Metrics.TerminalPreview
        let nameX = P.margin + P.icon + P.iconGap, nameWidth = name.naturalWidth
        let hidesName = bounds.height < P.minHeightForName || bounds.width < nameX + nameWidth + P.margin
        if name.isHidden != hidesName {
            name.isHidden = hidesName
            needsDisplay = true
        }
        name.place(x: nameX, midY: P.iconY + P.icon / 2, width: nameWidth)

        let hasRoom = hasDestination && bounds.height >= P.minHeightForText
        let shown = hasRoom ? destination(in: bounds.width - P.margin * 2) : nil
        folder.isHidden = shown == nil
        branch.isHidden = shown?.branch == nil
        separator.isHidden = branch.isHidden
        if folder.text != shown?.folder ?? "" { folder.text = shown?.folder ?? "" }
        if branch.text != shown?.branch ?? "" { branch.text = shown?.branch ?? "" }
        var x = P.margin
        for label in [folder, separator, branch] where !label.isHidden {
            label.place(x: x, midY: bounds.height - P.destination, width: label.naturalWidth)
            x = label.frame.maxX + P.separatorGap
        }
    }

    /// `nil` when not even the start and the end of the folder fit.
    private func destination(in room: CGFloat) -> (folder: String, branch: String?)? {
        let font = folder.font
        if let fullBranch, !fullBranch.isEmpty {
            // These are not the name of a branch, and shortened they say nothing.
            let isWhole = [WorkspacePanelModel.noGit, WorkspacePanelModel.detachedHead].contains(fullBranch)
            let gap = separator.naturalWidth + Metrics.TerminalPreview.separatorGap * 2
            if let share = shareDestination(
                folder: fullFolder, branch: fullBranch, keepsBranch: isWhole, gap: gap, in: room, font: font
            ) {
                return (
                    fitMiddle(fullFolder, width: share.folder, font: font), fitMiddle(fullBranch, width: share.branch, font: font)
                )
            }
        }
        guard !fullFolder.isEmpty, shortestWidth(fullFolder, font) <= room else { return nil }
        return (fitMiddle(fullFolder, width: room, font: font), nil)
    }

    override func layout() {
        super.layout()
        placeTexts()
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias P = Metrics.TerminalPreview
        DeskMarks.drawPlace(bounds, tokens)
        guard showsName else { return }
        icon.draw(in: CGRect(x: P.margin, y: P.iconY, width: P.icon, height: P.icon), color: tokens.blue.ns)
    }
}

/// The tip of the X of a terminal, and of a button of the rail. The system one is slow and does not follow the design.
final class TipView: NSView {
    let text: TextLabel
    private let card: SurfaceView

    init(_ tip: String = "Fechar terminal", theme: Theme) {
        text = TextLabel(tip, font: Fonts.tip, color: Tokens.of(theme).tipText.ns, centered: true)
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
