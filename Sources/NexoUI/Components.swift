import AppKit
import NexoCanvas

/// Text at an exact position. The AppKit text field adds margins of its own.
final class TextLabel: NSView {
    var text: String { didSet { textChanged() } }
    /// Full text for VoiceOver when `text` is shortened for display.
    var accessibleText: String? { didSet { updateAccessibilityValue() } }
    var color: NSColor { didSet { needsDisplay = true } }
    var font: NSFont { didSet { needsDisplay = true } }
    private let lines: Int
    private let centered: Bool
    private let truncation: NSLineBreakMode

    init(
        _ text: String = "", font: NSFont, color: NSColor, lines: Int = 1, centered: Bool = false,
        truncation: NSLineBreakMode = .byTruncatingTail
    ) {
        self.text = text
        self.font = font
        self.color = color
        self.lines = lines
        self.centered = centered
        self.truncation = truncation
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func textChanged() {
        updateAccessibilityValue()
        needsDisplay = true
    }

    private func updateAccessibilityValue() {
        setAccessibilityValue(accessibleText ?? text)
    }

    private var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = centered ? .center : .natural
        paragraph.lineBreakMode = lines > 1 ? .byWordWrapping : truncation
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    var naturalWidth: CGFloat { (text as NSString).size(withAttributes: attributes).width.rounded(.up) }
    var lineHeight: CGFloat { (font.ascender - font.descender + font.leading).rounded(.up) }

    /// The height the text takes at this width, up to the line limit.
    func height(forWidth width: CGFloat) -> CGFloat {
        let limit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let measured = (text as NSString).boundingRect(with: limit, options: .usesLineFragmentOrigin, attributes: attributes)
        return min(measured.height.rounded(.up), lineHeight * CGFloat(lines))
    }

    override var isFlipped: Bool { true }
    // Clicks go through to whoever is behind.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let options: NSString.DrawingOptions = lines == 1 && truncation == .byTruncatingMiddle
            ? [.usesLineFragmentOrigin] : [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        (text as NSString).draw(with: bounds, options: options, attributes: attributes)
    }

    /// Puts the text on one line with its middle at `midY`.
    func place(x: CGFloat, midY: CGFloat, width: CGFloat) {
        frame = CGRect(x: x, y: (midY - lineHeight / 2).rounded(), width: width, height: lineHeight)
    }
}

/// An area that responds to a click.
class Clickable: NSView {
    var onClick: (() -> Void)?
    /// Otherwise it is there, and does nothing.
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            setAccessibilityEnabled(isEnabled)
            enabledChanged()
        }
    }
    /// Whether a click where the pointer is would come here.
    private(set) var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
            hoverChanged()
        }
    }
    /// In window points, while the pointer is over this area, even if something covers it.
    private var pointer: CGPoint?

    init(label: String) {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func hoverChanged() {}
    func enabledChanged() {}

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { pointerMoved(to: nil) }

    private func pointerMoved(to point: CGPoint?) {
        pointer = point
        updateHover()
    }

    /// macOS tells about the pointer even when another view is on top, and does not tell when one comes or goes. Whoever
    /// changes what is on top calls this.
    func updateHover() {
        guard let pointer, let content = window?.contentView else { return isHovered = false }
        isHovered = content.hitTest(content.superview?.convert(pointer, from: nil) ?? pointer) === self
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick?()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A view that leaves the window is not told that the pointer left.
        if window == nil { pointerMoved(to: nil) }
    }
}

/// The X and the icon next to it, with a highlight under the pointer.
final class IconButton: Clickable {
    var onHover: ((Bool) -> Void)?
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

    override func hoverChanged() { onHover?(isHovered) }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            tokens.closeHighlight.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Metrics.TerminalFrame.highlightRadius, yRadius: Metrics.TerminalFrame.highlightRadius).fill()
        }
        let margin = (bounds.width - size) / 2
        icon.draw(in: bounds.insetBy(dx: margin, dy: margin), color: tokens.frameIcons.ns)
    }
}

final class ActionButton: Clickable {
    enum Style {
        case normal, primary, destructive
        /// Look like `normal` and `primary`, but on the canvas.
        case canvas, canvasPrimary
        /// Only the blue text, as in the notices.
        case link
        /// Only the text, in the selection bar. The one that undoes is blue.
        case selection, selectionUndo
    }

    let label: TextLabel
    let style: Style
    /// Only in what covers the canvas, whose buttons must not take the keyboard from the terminal.
    var takesKeyboard: Bool
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(_ text: String, style: Style, theme: Theme) {
        self.style = style
        takesKeyboard = [.normal, .primary, .destructive].contains(style)
        tokens = .of(theme)
        label = TextLabel(
            text, font: Self.font(style), color: Self.textColor(style, tokens), centered: true
        )
        focusOutline = FocusOutline(
            color: tokens.blue.ns, radius: Metrics.Dialog.buttonRadius, gap: style == .primary ? Metrics.border : 0
        )
        super.init(label: text)
        focusOutline.isHidden = true
        for view in [focusOutline, face, label] { addSubview(view) }
    }

    private static func font(_ style: Style) -> NSFont {
        switch style {
        case .normal, .destructive, .canvas, .primary, .canvasPrimary: Fonts.button
        case .link: Fonts.noticeAction
        case .selection, .selectionUndo: Fonts.selectionAction
        }
    }

    private static func textColor(_ style: Style, _ tokens: Tokens) -> NSColor {
        switch style {
        case .normal, .canvas, .selection: tokens.buttonText.ns
        case .primary, .canvasPrimary: tokens.primaryButtonText.ns
        case .destructive: tokens.destructiveButtonText.ns
        case .link, .selectionUndo: tokens.blue.ns
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.blue.ns
        enabledChanged()
    }

    override func enabledChanged() {
        label.color = isEnabled ? Self.textColor(style, tokens) : tokens.secondary.ns
        face.needsDisplay = true
    }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        face.frame = bounds
        label.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { takesKeyboard && isEnabled }

    /// What the ring says, to VoiceOver.
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        if isEnabled { onClick?() }
    }

    // MARK: Drawing

    private func drawFace() {
        switch style {
        case .normal, .canvas: tokens.buttonBackground.ns.setFill()
        case .primary, .canvasPrimary: tokens.primaryButtonBackground.ns.setFill()
        case .destructive: tokens.destructiveButtonBackground.ns.setFill()
        case .link, .selection, .selectionUndo: return
        }
        if !isEnabled { tokens.frameHeader.ns.setFill() }
        let radius = Metrics.Dialog.buttonRadius, inset = Metrics.border / 2
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: radius, yRadius: radius)
        outline.fill()
        if style == .normal || style == .canvas {
            tokens.buttonBorder.ns.setStroke()
            outline.stroke()
        }
    }
}

/// The ring around whoever has the keyboard. It sits outside, and does not change the size of what it surrounds.
///
/// Without a gap it is solid, and what it surrounds covers the middle: with a hole, two touching curves would let what is
/// behind show between them. With a gap, the hole lets the card background separate a blue button from the blue ring.
final class FocusOutline: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    /// Of the corners of what is inside.
    private let radius: CGFloat
    private let gap: CGFloat

    init(color: NSColor, radius: CGFloat, gap: CGFloat = 0) {
        self.color = color
        self.radius = radius
        self.gap = gap
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func surround(_ area: CGRect) {
        let expansion = Metrics.focus + gap
        frame = area.insetBy(dx: -expansion, dy: -expansion)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let outer = radius + gap + Metrics.focus
        let path = NSBezierPath(roundedRect: bounds, xRadius: outer, yRadius: outer)
        if gap > 0 {
            let inner = bounds.insetBy(dx: Metrics.focus, dy: Metrics.focus)
            path.append(NSBezierPath(roundedRect: inner, xRadius: radius + gap, yRadius: radius + gap))
            path.windingRule = .evenOdd
        }
        color.setFill()
        path.fill()
    }
}

/// What a view with a `FocusOutline` would draw itself. A subview always sits above that drawing, and the outline has to
/// be under it.
final class FaceView: NSView {
    private let content: () -> Void

    init(_ content: @escaping () -> Void) {
        self.content = content
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { content() }
}

extension NSView {
    /// Rounded background with a 1 pt border, as in the toolbar, the notice and the dialog.
    func drawCard(_ rect: CGRect, radius: CGFloat, background: NSColor, border: NSColor) {
        let inset = Metrics.border / 2
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: radius, yRadius: radius)
        background.setFill()
        outline.fill()
        border.setStroke()
        outline.stroke()
    }

    /// The background of the canvas, as this camera shows it.
    func drawCanvasGrid(in dirtyRect: NSRect, camera: Camera, tokens: Tokens) {
        tokens.canvas.ns.setFill()
        dirtyRect.fill()

        tokens.gridLines.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = Metrics.gridThickness
        for x in CanvasView.gridLines(from: camera.origin.x, scale: camera.scale, length: bounds.width) {
            lines.move(to: CGPoint(x: x, y: 0))
            lines.line(to: CGPoint(x: x, y: bounds.height))
        }
        for y in CanvasView.gridLines(from: camera.origin.y, scale: camera.scale, length: bounds.height) {
            lines.move(to: CGPoint(x: 0, y: y))
            lines.line(to: CGPoint(x: bounds.width, y: y))
        }
        lines.stroke()
    }

    func applyShadow(_ tokens: Tokens, _ size: CGFloat) {
        wantsLayer = true
        layer?.shadowColor = tokens.shadow.color.ns.cgColor
        layer?.shadowOpacity = Float(tokens.shadow.alpha)
        layer?.shadowRadius = size * Metrics.Shadow.blur
        // The layer of a view with y pointing down also goes down with positive values.
        layer?.shadowOffset = CGSize(width: 0, height: size * Metrics.Shadow.drop)
    }
}

/// `~/Projects/…/app`: the start tells where it is, and the end, which one it is.
func truncateMiddle(_ text: String, to maximum: Int) -> String {
    guard text.count > maximum, maximum > 0 else { return text }
    let end = (maximum - 1) / 2
    return text.prefix(maximum - 1 - end) + "…" + text.suffix(end)
}

/// Fits `text` inside `width` by cutting from the middle, as in paths and long branch names.
@MainActor
func fitMiddle(_ text: String, width: CGFloat, font: NSFont) -> String {
    guard width > 0 else { return "" }
    func fits(_ value: String) -> Bool {
        (value as NSString).size(withAttributes: [.font: font]).width.rounded(.up) <= width
    }
    if fits(text) { return text }
    var low = 0, high = text.count
    while low < high {
        let mid = (low + high + 1) / 2
        if fits(truncateMiddle(text, to: mid)) { low = mid } else { high = mid - 1 }
    }
    return low > 0 ? truncateMiddle(text, to: low) : ""
}
