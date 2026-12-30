import AppKit
import NexoCanvas

/// The paper of a note on the canvas, with its name on top and its dots, whatever keeps what is written in it.
class PaperFrameView: ElementFrameView {
    let paper: NotePaper
    let name: TextLabel
    let dotsButton: NoteButton
    /// The one this is of. Another project may have something with the same id.
    var project: UUID?
    private var tokens: Tokens
    private lazy var face = FaceView { [unowned self] in drawFace() }

    var text: NoteTextView { paper.text }

    /// The app is leaving, and nothing else is written.
    var isHeld: Bool {
        get { paper.isHeld }
        set { paper.isHeld = newValue }
    }

    init(_ element: CanvasElement, id: UUID, paper: NotePaper, theme: Theme) {
        self.paper = paper
        tokens = .of(theme)
        name = TextLabel(font: Fonts.noteKind, color: tokens.noteText.ns)
        dotsButton = NoteButton(.dots, size: Metrics.Note.icon, label: "Opções da nota", theme: theme)
        super.init(
            element, id: id, content: paper, headerHeight: Metrics.Note.header, radius: Metrics.Note.radius, theme: theme
        )
        for view in [face, paper, name, dotsButton] { addSubview(view) }
        applyShadow(tokens, Metrics.Note.shadow)
        dotsButton.onClick = { [weak self] in self?.showOptions(fromKeyboard: false) }
        text.onClick = { [weak self] in self?.onClick?() }
        text.onLeave = { [weak self] in self?.onLeave?() }
        text.onFocusChange = { [weak self] in
            self?.isFocused = $0
            self?.paper.placeBoxes()
            if $0 { self?.onTakeKeyboard?() }
        }
        text.onTyping = { [weak self] in self?.onTyping?() }
        text.onSelect = { [weak self] in self?.paper.placeBoxes() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Of each type

    /// Beside the name.
    var icon: Icon { .note }
    /// Whether the dots have something to offer.
    var hasOptions: Bool { true }
    func showOptions(fromKeyboard: Bool) {}

    /// After anything of the above, or `spokenName`, is another.
    func changed() {
        dotsButton.isHidden = !hasOptions
        updateAccessibility()
        needsLayout = true
        face.needsDisplay = true
    }

    // MARK: Of the canvas

    override func updateAccessibility() {
        super.updateAccessibility()
        text.setAccessibilityLabel(spokenName)
    }

    /// While a word is being composed the key is of whoever composes it.
    override var takesEsc: Bool { text.hasMarkedText() }

    override func contentCursor(at point: CGPoint) -> NSCursor? {
        paper.isText(at: convert(point, to: paper)) ? nil : .arrow
    }

    override func takeKeyboard() { window?.makeFirstResponder(text) }
    private var buttons: [Clickable] { [dotsButton] + paper.buttons }
    override func updateHover() { buttons.forEach { $0.updateHover() } }
    override func findPointer() { buttons.forEach { $0.findPointer() } }
    override func scroll(by delta: CGSize, at point: CGPoint) { paper.scroll(by: delta.height) }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        tokens = .of(theme)
        name.color = tokens.noteText.ns
        dotsButton.apply(theme)
        paper.apply(theme)
        applyShadow(tokens, Metrics.Note.shadow)
        face.needsDisplay = true
    }

    // MARK: Drawing

    override func layout() {
        super.layout()
        typealias N = Metrics.Note
        face.frame = bounds
        paper.frame = CGRect(x: 0, y: N.header, width: bounds.width, height: max(0, bounds.height - N.header))
        let highlight = Metrics.TerminalFrame.highlight
        dotsButton.frame = CGRect(
            x: bounds.width - N.dotsInset + (N.icon - highlight.width) / 2, y: (N.header - highlight.height) / 2,
            width: highlight.width, height: highlight.height
        )
        name.place(x: N.nameX, midY: N.header / 2, width: max(0, dotsButton.frame.minX - N.nameX))
    }

    private func drawFace() {
        typealias N = Metrics.Note
        let shape = NSBezierPath(roundedRect: bounds, xRadius: N.radius, yRadius: N.radius)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        tokens.notePaper.ns.setFill()
        bounds.fill()
        tokens.noteHeader.ns.setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: N.header).fill()
        NSGraphicsContext.restoreGraphicsState()
        tokens.noteBorder.ns.setStroke()
        let inset = Metrics.border / 2
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: N.radius - inset, yRadius: N.radius - inset
        ).stroke()
        icon.draw(
            in: CGRect(x: N.iconX, y: (N.header - N.icon) / 2, width: N.icon, height: N.icon), color: tokens.noteAccent.ns
        )
    }
}

/// An icon in the color of the note.
final class NoteButton: Clickable {
    private let icon: Icon
    private let size: CGFloat
    private var tokens: Tokens

    init(_ icon: Icon, size: CGFloat, label: String, theme: Theme) {
        self.icon = icon
        self.size = size
        tokens = .of(theme)
        super.init(label: label)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            tokens.closeHighlight.ns.setFill()
            let radius = Metrics.TerminalFrame.highlightRadius
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let margin = (bounds.width - size) / 2
        icon.draw(in: bounds.insetBy(dx: margin, dy: margin), color: tokens.noteAccent.ns)
    }
}
