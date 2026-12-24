import AppKit
import NexoProtocol

/// The window of a terminal on the canvas: shell name on top, folder at the bottom.
/// The view frame is the layout one. The focus outline sits outside it.
final class TerminalFrameView: NSView {
    let id: TerminalID
    let surface: TerminalSurface
    let name: TextLabel
    let folder: TextLabel
    let enlargeButton: IconButton
    let closeButton: IconButton
    /// On the header or on the footer.
    var onDoubleClick: (() -> Void)?
    private let home: String
    private var tokens: Tokens
    private let outline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    private(set) var state: TerminalState

    init(state: TerminalState, theme: Theme, home: String, clipboard: any Clipboard) {
        id = state.id
        self.state = state
        self.home = home
        tokens = .of(theme)
        surface = TerminalSurface(grid: state.grid, theme: theme, clipboard: clipboard)
        name = TextLabel(state.shell, font: Fonts.frameTitle, color: tokens.frameTitle.ns)
        folder = TextLabel(font: Fonts.footer, color: tokens.frameFooterText.ns)
        enlargeButton = IconButton(.expand, size: Metrics.TerminalFrame.close, label: "Ampliar terminal", theme: theme)
        closeButton = IconButton(.close, size: Metrics.TerminalFrame.close, label: "Fechar terminal", theme: theme)
        outline = FocusOutline(color: tokens.blue.ns, radius: Metrics.TerminalFrame.radius)
        super.init(frame: .zero)
        outline.isHidden = true
        for view in [outline, face, surface, name, folder, enlargeButton, closeButton] { addSubview(view) }
        applyShadow(tokens, Metrics.TerminalFrame.shadow)
        surface.onFocusChange = { [weak self] focus in self?.isFocused = focus }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Whether the keyboard is here.
    private(set) var isFocused = false { didSet { updateOutline() } }
    /// Whether the next action of the canvas is about it.
    var isSelected = false { didSet { if isSelected != oldValue { updateOutline() } } }
    /// Keeps the outline while the dialog has the keyboard.
    var keepsOutline = false { didSet { updateOutline() } }
    /// While it takes the whole canvas. There is nothing to tell it apart from, so it has no outline.
    var isEnlarged = false {
        didSet {
            updateOutline()
            enlargeButton.setAccessibilityLabel(isEnlarged ? "Voltar ao canvas" : "Ampliar terminal")
        }
    }
    var isOutlined: Bool { !outline.isHidden }
    var focusFrame: CGRect { outline.frame }

    /// The one that fills a frame of this size.
    static func grid(for size: CGSize) -> Grid {
        typealias M = Metrics.TerminalFrame
        return TerminalSurface.grid(for: CGSize(width: size.width, height: size.height - M.header - M.footer))
    }

    func update(_ updated: TerminalState) {
        state = updated
        // Only here: the program already has this grid, and what it writes next is for it.
        surface.resize(to: updated.grid)
        updateFolderText()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        surface.apply(theme)
        name.color = tokens.frameTitle.ns
        folder.color = tokens.frameFooterText.ns
        enlargeButton.apply(theme)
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

    /// For VoiceOver. What comes from the service may have anything in it.
    var spokenName: String {
        CleanName.clean(state.shell) + ", " + CleanName.withoutControls(Self.abbreviate(state.folder, home: home))
    }

    private func updateOutline() { outline.isHidden = isEnlarged || !(isFocused || isSelected || keepsOutline) }

    private func updateFolderText() {
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: folder.font]).width
        // The system allows a line break in a folder name, and it would ruin the footer.
        let text = CleanName.withoutControls(Self.abbreviate(state.folder, home: home))
        folder.text = truncateMiddle(text, to: Int(folder.frame.width / characterWidth))
    }

    // MARK: Drawing

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias M = Metrics.TerminalFrame
        outline.surround(bounds)
        face.frame = bounds
        surface.frame = CGRect(x: 0, y: M.header, width: bounds.width, height: bounds.height - M.header - M.footer)

        for (button, inset) in [(enlargeButton, M.enlargeInset), (closeButton, M.closeInset)] {
            let center = CGPoint(x: bounds.width - inset + M.close / 2, y: M.header / 2)
            button.frame = CGRect(
                x: center.x - M.highlight.width / 2, y: center.y - M.highlight.height / 2,
                width: M.highlight.width, height: M.highlight.height
            )
        }
        name.place(x: M.nameX, midY: M.header / 2, width: enlargeButton.frame.minX - M.nameX)
        folder.place(
            x: Metrics.Footer.textX, midY: bounds.height - M.footer / 2,
            width: bounds.width - Metrics.Footer.textX - Metrics.Footer.rightMargin
        )
        updateFolderText()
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

        // Blue, to stand out from the X and the folder.
        Icon.terminal.draw(
            in: CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon), color: tokens.blue.ns
        )
        let icon = Metrics.Footer.icon
        Icon.folder.draw(
            in: CGRect(x: Metrics.Footer.iconX, y: bounds.height - (M.footer + icon) / 2, width: icon, height: icon),
            color: tokens.frameIcons.ns
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        surface.onClick?()
        if event.clickCount == 2 { onDoubleClick?() }
    }
}
