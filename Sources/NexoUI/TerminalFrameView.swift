import AppKit
import NexoCanvas
import NexoProtocol

/// The window of a terminal on the canvas: agent or shell name on top, folder and branch at the bottom.
/// The view frame is the layout one. The focus outline sits outside it.
final class TerminalFrameView: NSView {
    let id: TerminalID
    let surface: TerminalSurface
    let name: TextLabel
    let footer: FrameFooter
    let closeButton: CloseButton
    private var tokens: Tokens
    private let outline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    private(set) var state: TerminalState

    var folder: TextLabel { footer.folder }
    var branch: TextLabel { footer.branch }

    init(state: TerminalState, theme: Theme, home: String, clipboard: any Clipboard) {
        id = state.id
        self.state = state
        tokens = .of(theme)
        surface = TerminalSurface(grid: state.grid, theme: theme, clipboard: clipboard)
        name = TextLabel(Self.title(for: state), font: Fonts.frameTitle, color: tokens.frameTitle.ns)
        footer = FrameFooter(folder: state.folder, branch: state.branch, home: home, theme: theme)
        closeButton = CloseButton(label: "Fechar terminal", icon: Metrics.TerminalFrame.close, theme: theme)
        outline = FocusOutline(color: tokens.blue.ns, radius: Metrics.TerminalFrame.radius)
        super.init(frame: .zero)
        outline.isHidden = true
        for view in [outline, face, surface, name, footer, closeButton] { addSubview(view) }
        applyShadow(tokens, Metrics.TerminalFrame.shadow)
        surface.onFocusChange = { [weak self] focus in self?.isFocused = focus }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many cells fit in a new frame of this size.
    static func grid(for frameSize: CGSize) -> Grid {
        typealias M = Metrics.TerminalFrame
        let surface = CGSize(width: frameSize.width, height: frameSize.height - M.header - M.footer)
        return TerminalSurface.grid(for: surface)
    }

    /// Smallest frame in which this grid fits whole, never smaller than the terminal minimum.
    static func size(for grid: Grid) -> CGSize {
        typealias M = Metrics.TerminalFrame
        let margins = Metrics.Terminal.margin * 2
        let cell = TerminalScreenView.cell
        let minimum = CanvasElement.terminal.minimumSize
        let width = (CGFloat(grid.columns) * cell.width).rounded(.up) + margins
        let height = (CGFloat(grid.rows) * cell.height).rounded(.up) + margins + M.header + M.footer
        return CGSize(width: max(width, minimum.width), height: max(height, minimum.height))
    }

    /// Whether the keyboard is here.
    private(set) var isFocused = false { didSet { updateOutline() } }
    /// Keeps the outline while the dialog has the keyboard.
    var keepsOutline = false { didSet { updateOutline() } }
    var isOutlined: Bool { !outline.isHidden }
    var focusFrame: CGRect { outline.frame }

    func update(_ updated: TerminalState) {
        let iconChanged = updated.agent != state.agent
        state = updated
        name.text = Self.title(for: updated)
        footer.update(folder: updated.folder, branch: updated.branch)
        if iconChanged { face.needsDisplay = true }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        surface.apply(theme)
        name.color = tokens.frameTitle.ns
        footer.apply(theme)
        closeButton.apply(theme)
        outline.color = tokens.blue.ns
        applyShadow(tokens, Metrics.TerminalFrame.shadow)
        face.needsDisplay = true
    }

    /// With `~` in place of the home folder.
    static func abbreviate(_ folder: String, home: String) -> String {
        if folder == home { return "~" }
        return folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }

    private static func title(for state: TerminalState) -> String {
        state.agent?.displayName ?? state.shell
    }

    private func updateOutline() { outline.isHidden = !(isFocused || keepsOutline) }

    // MARK: Drawing

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias M = Metrics.TerminalFrame
        outline.surround(bounds)
        face.frame = bounds
        surface.frame = CGRect(x: 0, y: M.header, width: bounds.width, height: bounds.height - M.header - M.footer)
        footer.frame = CGRect(x: 0, y: bounds.height - M.footer, width: bounds.width, height: M.footer)

        let closeCenter = CGPoint(x: bounds.width - M.closeInset + M.close / 2, y: M.header / 2)
        closeButton.frame = CGRect(
            x: closeCenter.x - M.highlight.width / 2, y: closeCenter.y - M.highlight.height / 2,
            width: M.highlight.width, height: M.highlight.height
        )
        name.place(x: M.nameX, midY: M.header / 2, width: max(0, closeButton.frame.minX - M.nameX))
    }

    private func drawFace() {
        typealias M = Metrics.TerminalFrame
        let shape = NSBezierPath(roundedRect: bounds, xRadius: M.radius, yRadius: M.radius)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        tokens.frameHeader.ns.setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: M.header).fill()
        tokens.frameFooter.ns.setFill()
        CGRect(x: 0, y: bounds.height - M.footer, width: bounds.width, height: M.footer).fill()
        NSGraphicsContext.restoreGraphicsState()

        tokens.frameBorder.ns.setStroke()
        // The line is centered on the path, so half of it goes inside.
        let inset = Metrics.border / 2
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: M.radius - inset, yRadius: M.radius - inset
        ).stroke()

        let iconColor = state.agent == .claudeCode ? tokens.claude.ns : tokens.blue.ns
        Icon.of(state.agent).draw(
            in: CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon), color: iconColor
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        surface.onClick?()
    }
}
