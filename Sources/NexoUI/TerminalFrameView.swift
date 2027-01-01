import AppKit
import NexoCanvas
import NexoProtocol

/// The window of a terminal on the canvas: agent or shell name on top, folder and branch at the bottom.
final class TerminalFrameView: ElementFrameView {
    let id: TerminalID
    let surface: TerminalSurface
    let name: TextLabel
    let footer: FrameFooter
    let enlargeButton: IconButton
    let closeButton: IconButton
    /// The name the person gave it. `nil` follows what is open in it.
    let customTitle: String?
    /// How the person wanted it to look.
    let style: TerminalAppearance?
    /// Of what goes over the terminal, which may have a background of its own.
    private var theme: Theme
    private var tokens: Tokens
    var iconStore: VectorArtStore = .shared { didSet { face.needsDisplay = true } }
    var agentSlugMap: [Agent: String] = AgentArtwork.slugs { didSet { face.needsDisplay = true } }
    private lazy var face = FaceView { [unowned self] in drawFace() }

    private(set) var state: TerminalState
    /// Whether the text the service sends now is for this view, and not for the one of an earlier visit to the project.
    var isAttached = false

    var folder: TextLabel { footer.folder }
    var branch: TextLabel { footer.branch }
    /// Not in the canvas without a project, which has nothing of Git.
    private let showsBranch: Bool

    init(
        state: TerminalState, theme window: Theme, title: String? = nil, style: TerminalAppearance? = nil, home: String,
        clipboard: any Clipboard, showsBranch: Bool = true
    ) {
        self.showsBranch = showsBranch
        let theme = style.theme(over: window)
        id = state.id
        self.state = state
        customTitle = title
        self.style = style
        self.theme = theme
        tokens = .of(theme)
        surface = TerminalSurface(grid: state.grid, theme: window, style: style, clipboard: clipboard)
        name = TextLabel(title ?? Self.title(for: state), font: Fonts.frameTitle, color: tokens.frameTitle.ns)
        footer = FrameFooter(folder: state.folder, branch: showsBranch ? state.branch : nil, home: home, theme: theme)
        enlargeButton = IconButton(.expand, size: Metrics.TerminalFrame.enlarge, label: "Ampliar terminal", theme: theme)
        closeButton = IconButton(.frameClose, size: Metrics.TerminalFrame.close, label: "Fechar terminal", theme: theme)
        super.init(
            .terminal, id: state.id.value, content: surface, headerHeight: Metrics.TerminalFrame.header,
            radius: Metrics.TerminalFrame.radius, theme: window
        )
        for view in [face, surface, name, footer, enlargeButton, closeButton] { addSubview(view) }
        updateAccessibility()
        surface.onClick = { [weak self] in self?.onClick?() }
        surface.onFocusChange = { [weak self] focus in self?.isFocused = focus }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The one that fills a frame of this size.
    static func grid(for size: CGSize, _ style: TerminalAppearance? = nil) -> Grid {
        TerminalSurface.grid(for: content(of: size).size, style)
    }

    /// The place of the terminal in a frame of this size: from side to side, inside the edge.
    private static func content(of size: CGSize) -> CGRect {
        let top = Metrics.TerminalFrame.header, bottom = footer(of: size) == 0 ? Metrics.border : footer(of: size)
        return CGRect(
            x: Metrics.border, y: top, width: max(0, size.width - Metrics.border * 2), height: max(0, size.height - top - bottom)
        )
    }

    /// What the footer takes of a frame of this size.
    private static func footer(of size: CGSize) -> CGFloat {
        size.height < Metrics.TerminalFrame.heightWithFooter ? 0 : Metrics.TerminalFrame.footer
    }

    /// Smallest frame in which this grid fits whole, never smaller than the terminal minimum.
    static func size(for grid: Grid, _ style: TerminalAppearance? = nil) -> CGSize {
        typealias M = Metrics.TerminalFrame
        let margins = (Metrics.Terminal.margin + Metrics.border) * 2
        let cell = TerminalScreenView.cell(of: TerminalLetters(style))
        let minimum = CanvasElement.terminal.minimumSize
        let width = (CGFloat(grid.columns) * cell.width).rounded(.up) + margins
        let height = (CGFloat(grid.rows) * cell.height).rounded(.up) + Metrics.Terminal.topMargin + M.header + M.footer
        return CGSize(width: max(width, minimum.width), height: max(height, minimum.height))
    }

    override var isEnlarged: Bool {
        didSet {
            if isEnlarged { surface.screen.wasUsed = false }
            enlargeButton.setAccessibilityLabel(isEnlarged ? "Voltar ao canvas" : "Ampliar terminal")
        }
    }

    /// Once the person uses the terminal, the key is of the program, as in every terminal.
    override var takesEsc: Bool { surface.screen.wasUsed || surface.screen.hasMarkedText() }
    override func contentCursor(at point: CGPoint) -> NSCursor? { surface.screen.textCursor }

    override func takeKeyboard() { surface.takeKeyboard() }
    override func updateHover() { [closeButton, enlargeButton].forEach { $0.updateHover() } }
    override func findPointer() { [closeButton, enlargeButton].forEach { $0.findPointer() } }
    override func beginScroll() { surface.beginScroll() }
    override func scroll(by delta: CGSize, at point: CGPoint) {
        surface.scroll(by: delta.height, at: convert(point, to: surface))
    }

    func update(_ updated: TerminalState) {
        let iconChanged = updated.agent != state.agent
        state = updated
        // Only here: the program already has this grid, and what it writes next is for it.
        surface.resize(to: updated.grid)
        let title = customTitle ?? Self.title(for: updated)
        if name.text != title { name.text = title }
        footer.update(folder: updated.folder, branch: showsBranch ? updated.branch : nil)
        updateAccessibility()
        if iconChanged {
            face.needsDisplay = true
            needsLayout = true
        }
    }

    override func lookChanged() { face.needsDisplay = true }

    /// The edge is one of the canvas, as the others. What is inside it goes from the header to the footer in one color.
    override var look: Surface {
        var look = super.look
        if let background = style?.background {
            look.fill = background.frameFill(inFocus: isLit, plain: DisplayOptions.reducesTransparency)
        }
        return look
    }

    override func apply(_ window: Theme) {
        super.apply(window)
        let theme = style.theme(over: window)
        self.theme = theme
        tokens = .of(theme)
        surface.apply(window)
        name.color = tokens.frameTitle.ns
        footer.apply(theme)
        enlargeButton.apply(theme)
        closeButton.apply(theme)
    }

    /// With `~` in place of the home folder.
    nonisolated static func abbreviate(_ folder: String, home: String) -> String {
        if folder == home { return "~" }
        return folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }

    /// For VoiceOver. What comes from the service may have anything in it.
    override var spokenName: String {
        // The icon says to the others what is open in one with a name of its own.
        let program = customTitle == nil ? nil : CleanName.clean(Self.title(for: state))
        return [CleanName.clean(name.text), program, footer.fullFolder].compactMap(\.self).joined(separator: ", ")
    }

    override func updateAccessibility() {
        super.updateAccessibility()
        surface.screen.setAccessibilityLabel(spokenName)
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

    // MARK: Drawing

    override func layout() {
        super.layout()
        typealias M = Metrics.TerminalFrame
        face.frame = bounds
        surface.frame = Self.content(of: bounds.size)
        footer.isHidden = Self.footer(of: bounds.size) == 0
        // Without the footer the text goes down to the round corners.
        surface.cornerRadius = footer.isHidden ? M.radius - Metrics.border : 0
        footer.frame = CGRect(x: 0, y: bounds.height - M.footer, width: bounds.width, height: M.footer)

        let side = Metrics.Button.frame
        for (button, inset) in [(enlargeButton, M.enlargeInset), (closeButton, M.closeInset)] {
            button.frame = CGRect(x: bounds.width - inset - side / 2, y: (M.header - side) / 2, width: side, height: side)
        }
        let nameX = iconRect.maxX + M.iconGap
        // The double click still enlarges a frame too narrow for the icon.
        enlargeButton.isHidden = enlargeButton.frame.minX - nameX < M.minName
        let nameEnd = (enlargeButton.isHidden ? closeButton : enlargeButton).frame.minX
        name.place(x: nameX, midY: M.header / 2, width: max(0, nameEnd - nameX))
    }

    /// Of the agent, or of the shell.
    var iconRect: CGRect {
        typealias M = Metrics.TerminalFrame
        let side = state.agent == nil ? M.shellIcon : M.icon
        return CGRect(x: M.iconX, y: (M.header - side) / 2, width: side, height: side)
    }

    private func drawFace() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        look.draw(in: bounds, radius: Metrics.TerminalFrame.radius, context: context)
        if let agent = state.agent {
            AgentArtwork.draw(
                agent, theme: theme, in: iconRect, fallbackColor: tokens.frameIcons.ns,
                store: iconStore, map: agentSlugMap
            )
        } else {
            DeskIcon.terminal.draw(in: iconRect, color: tokens.blue.ns, context: context)
        }
    }
}
