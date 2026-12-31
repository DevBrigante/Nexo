import AppKit
import NexoCanvas

/// The frame of something on the canvas, whatever is in it. The canvas selects, moves, resizes, enlarges, scrolls and reads
/// aloud every element through this, and asks nothing about what is inside. Each type draws itself in a class of its own.
///
/// The view frame is the layout one. The ring around the chosen ones sits outside it. The one in use has a light of its own
/// in the edge, and is the only one with a shadow.
class ElementFrameView: NSView {
    let element: CanvasElement
    let elementID: UUID
    /// What is inside, which takes the clicks and the keyboard. The rest of the frame is its bars.
    let content: NSView
    /// The strip at the top that moves the frame.
    let headerHeight: CGFloat
    /// A click asks for the keyboard. What is inside has to say so too: its clicks do not come through here.
    var onClick: (() -> Void)?
    /// What is inside has the keyboard now, whoever gave it. Only for what may get it by itself, as a text does.
    var onTakeKeyboard: (() -> Void)?
    /// The person wrote something inside.
    var onTyping: (() -> Void)?
    /// What the canvas lets VoiceOver do with it.
    var moreActions: (() -> [NSAccessibilityCustomAction])?
    /// On one of the bars.
    var onDoubleClick: (() -> Void)?
    /// The person is done with what is inside, and goes back to the canvas with this one selected.
    var onLeave: (() -> Void)?
    /// The person took it off the canvas.
    var onRemove: (() -> Void)?
    private let outline: FocusOutline
    private let radius: CGFloat
    private var tokens: Tokens

    /// The subclass adds `content`, over what it draws. Once it has what `spokenName` needs, it calls `updateAccessibility`.
    init(_ element: CanvasElement, id: UUID, content: NSView, headerHeight: CGFloat, radius: CGFloat, theme: Theme) {
        self.element = element
        elementID = id
        self.content = content
        self.headerHeight = headerHeight
        self.radius = radius
        tokens = .of(theme)
        outline = FocusOutline(color: tokens.accent.ns, radius: radius)
        super.init(frame: .zero)
        wantsLayer = true
        outline.isHidden = true
        addSubview(outline)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Of each type

    /// For VoiceOver.
    var spokenName: String { "" }
    /// Whether Esc is for what is inside, which has the keyboard, and does not bring an enlarged element back to the canvas.
    var takesEsc: Bool { false }
    /// Over what is inside, at a point of this view. With `nil` what is inside sets its own, as a text with links does.
    func contentCursor(at point: CGPoint) -> NSCursor? { .arrow }

    /// What shows under it, at its real size, while the keyboard is inside. It does not take the keyboard.
    var toolsBelow: NSView? { nil }

    func takeKeyboard() { window?.makeFirstResponder(content) }

    /// Something came or left under the pointer, which may not have moved. Its buttons look again.
    func updateHover() {}
    /// This one went from under the pointer, or came back, and macOS may keep that to itself. Its buttons ask where it is.
    func findPointer() {}

    /// Another gesture starts, and what is inside has it until the end.
    func beginScroll() {}
    /// `delta` and `point`, where the pointer is, are of this view.
    func scroll(by delta: CGSize, at point: CGPoint) {}

    /// `nil` when search has nothing to show. `place` is the name of the area it is in.
    func searchItem(in place: String?) -> SearchItem? { nil }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        updateOutline()
        castAround()
        lookChanged()
    }

    // MARK: Look

    /// How the frame is painted now. The subclass draws it, and draws again after `lookChanged`.
    var look: Surface {
        var look = Surface.of(isLit ? .focusedFrame : .frame, tokens.theme, options: .current)
        // Too small for more than one color.
        if isFar || DisplayOptions.reducesTransparency, !DisplayOptions.increasesContrast {
            let color = AlphaColor(color: Surface.solidEdge(ofFrameInFocus: isLit, tokens.theme), alpha: 1)
            look.edge = Surface.Edge(gradient: SurfaceGradient(180, [(color, 0), (color, 1)]), width: Metrics.border)
        }
        return look
    }
    func lookChanged() {}
    /// Whether the one in use has the ring too, as one whose edge has no light of its own.
    var ringsInUse: Bool { false }

    /// The one in use, also while a dialog has its keyboard. Enlarged, there is nothing to tell it apart from.
    private(set) var isLit = false {
        didSet {
            guard isLit != oldValue else { return }
            castAround()
            lookChanged()
        }
    }
    /// Whether the canvas shows it too small for the details of its edge.
    private var isFar = false { didSet { if isFar != oldValue { lookChanged() } } }
    private var shownScale: CGFloat?

    /// The canvas shows it at this scale from now on.
    func show(scale: CGFloat) {
        guard scale != shownScale else { return }
        shownScale = scale
        isFar = scale < Metrics.TerminalFrame.solidEdgeScale
        if isLit { castAround() }
    }

    /// The layer may count its points in another scale, the one of the canvas, and the shadow is in the points of the layer.
    private func castAround() {
        guard let layer else { return }
        guard isLit, let shade = look.shadow, !bounds.isEmpty else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
            return
        }
        let area = convertToLayer(bounds), scale = area.width / bounds.width
        layer.shadowColor = shade.color.color.ns.cgColor
        layer.shadowOpacity = Float(shade.color.alpha)
        layer.shadowRadius = shade.blur / 2 * scale
        // Core Animation shadow offsets point up on macOS even in a flipped view, so downward shadows use a negative y.
        layer.shadowOffset = CGSize(width: 0, height: -shade.y * scale)
        layer.shadowPath = Surface.path(area, radius: radius * scale)
    }

    // MARK: State

    /// Whether the keyboard is inside. The subclass says so.
    var isFocused = false {
        didSet {
            updateOutline()
            if isFocused != oldValue { onFocusChange?() }
        }
    }
    var onFocusChange: (() -> Void)?
    /// Whether the next action of the canvas is about it.
    var isSelected = false {
        didSet {
            if isSelected != oldValue {
                updateOutline()
                setAccessibilitySelected(isSelected)
            }
        }
    }
    /// Keeps the look of the one in use while the dialog has the keyboard.
    var keepsOutline = false { didSet { updateOutline() } }
    /// Highlighted above the dialog backdrop when the question is about it.
    var isDialogTarget = false { didSet { updateOutline() } }
    /// While it takes the whole canvas. There is nothing to tell it apart from, so it has no outline.
    var isEnlarged = false { didSet { updateOutline() } }
    /// Whether something tells it apart from the others: the light of the one in use, or the ring.
    var isOutlined: Bool { isLit || hasRing }
    var hasRing: Bool { !outline.isHidden }
    var focusFrame: CGRect { outline.frame }

    /// After `spokenName` changes.
    func updateAccessibility() {
        setAccessibilityLabel(spokenName)
        setAccessibilitySelected(isSelected)
    }

    private func updateOutline() {
        isLit = !isEnlarged && (isFocused || keepsOutline)
        let color = isDialogTarget ? tokens.text.ns : tokens.accent.ns
        if outline.color != color { outline.color = color }
        // With more contrast all the edges have the same line, and the light does not show.
        outline.isHidden = isEnlarged
            || !(isDialogTarget || isSelected || (isLit && (ringsInUse || DisplayOptions.increasesContrast)))
    }

    // MARK: View

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, isLit { castAround() }
    }

    override func layout() {
        super.layout()
        outline.surround(bounds)
        if isLit { castAround() }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        (super.accessibilityCustomActions() ?? []) + (moreActions?() ?? [])
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        if event.clickCount == 2 { onDoubleClick?() }
    }
}

/// A type of element that the service knows nothing about. It is on the canvas as soon as it is drawn, and comes back from
/// the layout file.
struct ElementType {
    let element: CanvasElement
    /// What creates it, in the menu of the canvas. Without one, only the app puts it there.
    var tool: ElementTool?
    let makeView: @MainActor (_ node: CanvasNode, _ theme: Theme) -> ElementFrameView
}

/// Something that the person has and that no layout has a place for.
struct LostElement {
    let id: UUID
    let element: CanvasElement
    /// The one it shows.
    var file: FileReference?
}

struct ElementTool {
    let icon: DeskIcon
    let label: String
    /// For VoiceOver.
    let help: String
}

/// How many there are, as the canvas says it.
enum ElementCount {
    static func text(_ count: Int, areTerminals: Bool) -> String {
        switch (count, areTerminals) {
        case (1, true): "1 terminal"
        case (_, true): "\(count) terminais"
        case (1, false): "1 item"
        case (_, false): "\(count) itens"
        }
    }
}
