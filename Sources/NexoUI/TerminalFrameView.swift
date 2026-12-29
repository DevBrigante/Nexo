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
    let enlargeButton: IconButton
    let closeButton: IconButton
    /// On the header or on the footer.
    var onDoubleClick: (() -> Void)?
    private var tokens: Tokens
    private let outline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    private(set) var state: TerminalState
    /// Whether the text the service sends now is for this view, and not for the one of an earlier visit to the project.
    var isAttached = false

    var folder: TextLabel { footer.folder }
    var branch: TextLabel { footer.branch }

    init(state: TerminalState, theme: Theme, home: String, clipboard: any Clipboard) {
        id = state.id
        self.state = state
        tokens = .of(theme)
        surface = TerminalSurface(grid: state.grid, theme: theme, clipboard: clipboard)
        name = TextLabel(Self.title(for: state), font: Fonts.frameTitle, color: tokens.frameTitle.ns)
        footer = FrameFooter(folder: state.folder, branch: state.branch, home: home, theme: theme)
        enlargeButton = IconButton(.expand, size: Metrics.TerminalFrame.close, label: "Ampliar terminal", theme: theme)
        closeButton = IconButton(.frameClose, size: Metrics.TerminalFrame.close, label: "Fechar terminal", theme: theme)
        outline = FocusOutline(color: tokens.blue.ns, radius: Metrics.TerminalFrame.radius)
        super.init(frame: .zero)
        outline.isHidden = true
        for view in [outline, face, surface, name, footer, enlargeButton, closeButton] { addSubview(view) }
        applyShadow(tokens, Metrics.TerminalFrame.shadow)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        updateAccessibility()
        surface.onFocusChange = { [weak self] focus in self?.isFocused = focus }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The one that fills a frame of this size.
    static func grid(for size: CGSize) -> Grid {
        typealias M = Metrics.TerminalFrame
        return TerminalSurface.grid(for: CGSize(width: size.width, height: size.height - M.header - M.footer))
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
    /// Whether the next action of the canvas is about it.
    var isSelected = false {
        didSet {
            if isSelected != oldValue {
                updateOutline()
                setAccessibilitySelected(isSelected)
            }
        }
    }
    /// Keeps the outline while the dialog has the keyboard.
    var keepsOutline = false { didSet { updateOutline() } }
    /// Highlighted above the dialog backdrop when a close question is about this terminal.
    var isDialogTarget = false { didSet { updateOutline() } }
    /// While it takes the whole canvas. There is nothing to tell it apart from, so it has no outline.
    var isEnlarged = false {
        didSet {
            updateOutline()
            enlargeButton.setAccessibilityLabel(isEnlarged ? "Voltar ao canvas" : "Ampliar terminal")
        }
    }
    var isOutlined: Bool { !outline.isHidden }
    var focusFrame: CGRect { outline.frame }

    func update(_ updated: TerminalState) {
        let iconChanged = updated.agent != state.agent
        state = updated
        // Only here: the program already has this grid, and what it writes next is for it.
        surface.resize(to: updated.grid)
        name.text = Self.title(for: updated)
        footer.update(folder: updated.folder, branch: updated.branch)
        updateAccessibility()
        if iconChanged { face.needsDisplay = true }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        surface.apply(theme)
        name.color = tokens.frameTitle.ns
        footer.apply(theme)
        enlargeButton.apply(theme)
        closeButton.apply(theme)
        updateOutline()
        applyShadow(tokens, Metrics.TerminalFrame.shadow)
        face.needsDisplay = true
    }

    /// With `~` in place of the home folder.
    nonisolated static func abbreviate(_ folder: String, home: String) -> String {
        if folder == home { return "~" }
        return folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }

    /// For VoiceOver. What comes from the service may have anything in it.
    var spokenName: String { CleanName.clean(name.text) + ", " + footer.fullFolder }

    private func updateAccessibility() {
        let spoken = spokenName
        setAccessibilityLabel(spoken)
        setAccessibilitySelected(isSelected)
        surface.screen.setAccessibilityLabel(spoken)
    }

    private static func title(for state: TerminalState) -> String {
        state.agent?.displayName ?? state.shell
    }

    /// Preserves terminal rendering and button hover state while moving this frame between canvas layers in the same window.
    func movingLayer(_ work: () -> Void) {
        surface.screen.isMovingLayer = true
        closeButton.isMovingLayer = true
        enlargeButton.isMovingLayer = true
        defer {
            surface.screen.isMovingLayer = false
            closeButton.isMovingLayer = false
            enlargeButton.isMovingLayer = false
        }
        work()
    }

    private func updateOutline() {
        if isDialogTarget, !isEnlarged {
            outline.color = tokens.text.ns
            outline.isHidden = false
        } else {
            outline.color = tokens.blue.ns
            outline.isHidden = isEnlarged || !(isFocused || isSelected || keepsOutline)
        }
    }

    // MARK: Drawing

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias M = Metrics.TerminalFrame
        outline.surround(bounds)
        face.frame = bounds
        surface.frame = CGRect(x: 0, y: M.header, width: bounds.width, height: bounds.height - M.header - M.footer)
        footer.frame = CGRect(x: 0, y: bounds.height - M.footer, width: bounds.width, height: M.footer)

        for (button, inset) in [(enlargeButton, M.enlargeInset), (closeButton, M.closeInset)] {
            let center = CGPoint(x: bounds.width - inset + M.close / 2, y: M.header / 2)
            button.frame = CGRect(
                x: center.x - M.highlight.width / 2, y: center.y - M.highlight.height / 2,
                width: M.highlight.width, height: M.highlight.height
            )
        }
        // The double click still enlarges a frame too narrow for the icon.
        enlargeButton.isHidden = enlargeButton.frame.minX - M.nameX < M.minName
        let nameEnd = (enlargeButton.isHidden ? closeButton : enlargeButton).frame.minX
        name.place(x: M.nameX, midY: M.header / 2, width: max(0, nameEnd - M.nameX))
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
        if event.clickCount == 2 { onDoubleClick?() }
    }
}
