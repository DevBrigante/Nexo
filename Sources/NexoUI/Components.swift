import AppKit

/// Text at an exact position. The AppKit text field adds margins of its own.
final class TextLabel: NSView {
    var text: String { didSet { textChanged() } }
    var color: NSColor { didSet { needsDisplay = true } }
    let font: NSFont
    private let lines: Int
    private let centered: Bool

    init(_ text: String = "", font: NSFont, color: NSColor, lines: Int = 1, centered: Bool = false) {
        self.text = text
        self.font = font
        self.color = color
        self.lines = lines
        self.centered = centered
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func textChanged() {
        setAccessibilityValue(text)
        needsDisplay = true
    }

    private var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = centered ? .center : .natural
        paragraph.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    var naturalWidth: CGFloat { (text as NSString).size(withAttributes: attributes).width.rounded(.up) }
    private var lineHeight: CGFloat { (font.ascender - font.descender + font.leading).rounded(.up) }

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
        (text as NSString).draw(
            with: bounds, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes
        )
    }

    /// Puts the text on one line with its middle at `midY`.
    func place(x: CGFloat, midY: CGFloat, width: CGFloat) {
        frame = CGRect(x: x, y: (midY - lineHeight / 2).rounded(), width: width, height: lineHeight)
    }
}

/// An area that responds to a click. Subclasses only draw.
class Clickable: NSView {
    var onClick: (() -> Void)?
    private(set) var isHovered = false {
        didSet {
            needsDisplay = true
            hoverChanged()
        }
    }

    init(label: String) {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func hoverChanged() {}

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A view that leaves the window is not told that the pointer left.
        if window == nil, isHovered { isHovered = false }
    }
}

/// The X, with a highlight under the pointer.
final class CloseButton: Clickable {
    var onHover: ((Bool) -> Void)?
    private let icon: CGFloat
    private var tokens: Tokens

    init(label: String, icon: CGFloat, theme: Theme) {
        self.icon = icon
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
        let margin = (bounds.width - icon) / 2
        Icon.close.draw(in: bounds.insetBy(dx: margin, dy: margin), color: tokens.frameIcons.ns)
    }
}

final class ActionButton: Clickable {
    enum Style {
        case normal, destructive
        /// Only the blue text, as in the notices.
        case link
    }

    let label: TextLabel
    private let style: Style
    private var tokens: Tokens

    init(_ text: String, style: Style, theme: Theme) {
        self.style = style
        tokens = .of(theme)
        label = TextLabel(
            text, font: style == .link ? Fonts.noticeAction : Fonts.button,
            color: Self.textColor(style, tokens), centered: true
        )
        super.init(label: text)
        addSubview(label)
    }

    private static func textColor(_ style: Style, _ tokens: Tokens) -> NSColor {
        switch style {
        case .normal: tokens.buttonText.ns
        case .destructive: tokens.destructiveButtonText.ns
        case .link: tokens.blue.ns
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        label.color = Self.textColor(style, tokens)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        label.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard style != .link else { return }
        (style == .destructive ? tokens.destructiveButtonBackground : tokens.buttonBackground).ns.setFill()
        let radius = Metrics.Dialog.buttonRadius, inset = Metrics.border / 2
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: radius, yRadius: radius)
        outline.fill()
        if style == .normal {
            tokens.buttonBorder.ns.setStroke()
            outline.stroke()
        }
    }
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
