import AppKit
import CoreText
import NexoCanvas

/// Text at an exact position. The AppKit text field adds margins of its own.
///
/// A text of one line is drawn from the line its letters sit on, and AppKit has no say in where that is.
final class TextLabel: NSView {
    var text: String { didSet { textChanged() } }
    /// Full text for VoiceOver when `text` is shortened for display.
    var accessibleText: String? { didSet { updateAccessibilityValue() } }
    var color: NSColor { didSet { needsDisplay = true } }
    var font: NSFont { didSet { needsDisplay = true } }
    /// A text button reserves room for both weights. Other labels use their own font.
    var textButtonIsEnabled: Bool? { didSet { needsDisplay = true } }
    var drawingFont: NSFont { textButtonIsEnabled == false ? Fonts.disabledButton(font) : font }
    private let lines: Int
    private let centered: Bool
    private let truncation: NSLineBreakMode
    /// From one line to the next, where the design has them further apart than the font does.
    var linePitch: CGFloat? { didSet { needsDisplay = true } }
    /// Drawn in a stronger font and color at the start of `text`, when `text` starts with it.
    var leadIn: (prefix: String, font: NSFont, color: NSColor)? { didSet { needsDisplay = true } }
    /// Set by `place`, from the top of the view. Without it the text starts at the top.
    private var letterLine: CGFloat?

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
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(text)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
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
        // Between the lines, so that the first one stays where it is.
        if let linePitch { paragraph.lineSpacing = linePitch - (font.ascender - font.descender + font.leading) }
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    private var attributedText: NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        if let leadIn, text.hasPrefix(leadIn.prefix) {
            let range = NSRange(location: 0, length: (leadIn.prefix as NSString).length)
            result.addAttributes([.font: leadIn.font, .foregroundColor: leadIn.color], range: range)
        }
        return result
    }

    var naturalWidth: CGFloat {
        let size = leadIn == nil ? (text as NSString).size(withAttributes: attributes) : attributedText.size()
        guard textButtonIsEnabled != nil else { return size.width.rounded(.up) }
        let disabledWidth = (text as NSString).size(withAttributes: [.font: Fonts.disabledButton(font)]).width
        return max(size.width, disabledWidth).rounded(.up)
    }
    var lineHeight: CGFloat { (font.ascender - font.descender + font.leading).rounded(.up) }

    /// The height the text takes at this width, up to the line limit.
    func height(forWidth width: CGFloat) -> CGFloat {
        let limit = CGSize(width: width, height: .greatestFiniteMagnitude)
        let measured = attributedText.boundingRect(with: limit, options: .usesLineFragmentOrigin, context: nil)
        return min(measured.height.rounded(.up), (linePitch ?? lineHeight) * CGFloat(lines))
    }

    /// Number of wrapped lines at this width, up to the line limit.
    func lineCount(forWidth width: CGFloat) -> Int {
        guard !text.isEmpty, width > 0 else { return 0 }
        let storage = NSTextStorage(attributedString: attributedText)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        var count = 0, index = 0
        while index < layout.numberOfGlyphs {
            var range = NSRange(location: 0, length: 0)
            layout.lineFragmentRect(forGlyphAt: index, effectiveRange: &range)
            count += 1
            index = NSMaxRange(range)
        }
        return min(count, lines)
    }

    /// Shows all of `whole`, or, where it would take more than `height`, the start and the end. VoiceOver gets all of it.
    func fit(_ whole: String, width: CGFloat, height: CGFloat) {
        func fits(_ shown: String) -> Bool {
            if text != shown { text = shown }
            return self.height(forWidth: width) <= height
        }
        if accessibleText != whole { accessibleText = whole }
        if fits(whole) { return }
        var low = 1, high = whole.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(truncateMiddle(whole, to: middle)) { low = middle } else { high = middle - 1 }
        }
        text = truncateMiddle(whole, to: low)
    }

    override var isFlipped: Bool { true }
    // Clicks go through to whoever is behind.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where the letters sit, in the view this one is in. For a text of one line.
    var baseline: CGFloat { frame.minY + (letterLine ?? font.ascender) }

    override func draw(_ dirtyRect: NSRect) {
        guard lines == 1 else {
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            // The system may put the lines a little further apart than asked, and leaves out the last one when it does not fit
            // whole. Half a line more is enough for it, and too little for one that should not be here.
            var box = bounds
            box.size.height += lineHeight / 2
            return attributedText.draw(with: box, options: options, context: nil)
        }
        guard let context = NSGraphicsContext.current?.cgContext, let line = fittedLine else { return }
        let x = centered ? (bounds.width - Self.width(of: line)) / 2 : 0
        // Between two pixels the feet of the letters would be blurred.
        var start = context.convertToDeviceSpace(CGPoint(x: x, y: letterLine ?? font.ascender))
        start.y.round()
        // Not part of the graphics state, so it is put back by hand.
        let matrix = context.textMatrix
        defer { context.textMatrix = matrix }
        // The y of this view points down.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: context.convertToUserSpace(start).y)
        CTLineDraw(line, context)
    }

    private static func width(of line: CTLine) -> CGFloat { CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }

    /// The text, cut where it does not fit. `nil` when not even the "…" does.
    private var fittedLine: CTLine? {
        func line(_ text: String) -> CTLine {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: drawingFont, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        let whole = line(text)
        guard Self.width(of: whole) > bounds.width + Metrics.Text.slack else { return whole }
        let cut: CTLineTruncationType = truncation == .byTruncatingMiddle ? .middle : .end
        return CTLineCreateTruncatedLine(whole, Double(bounds.width), cut, line("…"))
    }

    /// Puts the text on one line around `midY`, as the design does: in a box taller than the letters, which starts at a whole
    /// point. `isExact` is for the texts the design centers in a button or a label, whose box starts wherever it has to.
    func place(x: CGFloat, midY: CGFloat, width: CGFloat, isExact: Bool? = nil) {
        let height = font.pointSize * Metrics.Text.lineHeight
        var top = midY - height / 2
        if !(isExact ?? centered) { top.round(.down) }
        let letters = font.ascender - font.descender, line = top + (height - letters) / 2 + font.ascender
        // The view starts at a whole point, and what is left over goes inside.
        let y = (line - font.ascender).rounded(.down)
        frame = CGRect(x: x, y: y, width: width, height: (line - y - font.descender).rounded(.up))
        guard letterLine != line - y else { return }
        letterLine = line - y
        needsDisplay = true
    }
}

/// An area that responds to a click.
class Clickable: NSView {
    var onClick: (() -> Void)?
    /// Whether something above this control blocks clicks and accessibility presses.
    var isCovered: (() -> Bool)?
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
    /// True while a parent frame moves between layers in the same window so hover tracking is not discarded.
    var isMovingLayer = false
    /// What followed the pointer before the last of those moves. What it still has to tell is about the place that was left.
    private var areasBeforeMove: [NSTrackingArea] = []
    /// In window points, while the pointer is over this area, even if something covers it.
    private var pointer: CGPoint?
    /// What it does cannot be taken back. The click that brings the window to the front does not press it, and neither does the
    /// second one of a double click.
    var needsOwnClick = false
    /// The press that is being released started here. What came under the pointer meanwhile does not answer for it.
    private(set) var isPressed = false {
        didSet {
            guard isPressed != oldValue else { return }
            needsDisplay = true
            pressChanged()
        }
    }
    /// How the surface of this control looks now.
    var look: Surface.State { isPressed && isEnabled ? .pressed : isHovered && isEnabled ? .hovered : .normal }

    init(label: String) {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func hoverChanged() {}
    func pressChanged() {}
    func enabledChanged() {}

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !needsOwnClick }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self
        ))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) {
        mouseExited(area: event.type == .mouseExited ? event.trackingArea : nil)
    }

    func mouseExited(area: NSTrackingArea?) {
        if let area, areasBeforeMove.contains(where: { $0 === area }) { return }
        pointerMoved(to: nil)
    }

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

    /// For after a menu, or a move of this control, when macOS may keep to itself that the pointer left.
    func findPointer() {
        let point = window?.mouseLocationOutsideOfEventStream
        // A view that does not clip sees past its own edges.
        let area = bounds.intersection(visibleRect)
        pointerMoved(to: point.flatMap { area.contains(convert($0, from: nil)) ? $0 : nil })
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = window != nil && (!needsOwnClick || event.clickCount < 2)
    }

    override func mouseUp(with event: NSEvent) {
        defer { isPressed = false }
        guard isPressed, window != nil else { return }
        if isEnabled, isCovered?() != true, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard window != nil, isEnabled, isCovered?() != true else { return false }
        onClick?()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Its press ends with it: the release may come after it is back.
        if window == nil { isPressed = false }
        // A view that leaves the window is not told that the pointer left.
        if window == nil, !isMovingLayer { pointerMoved(to: nil) }
        if window != nil, isMovingLayer {
            areasBeforeMove = trackingAreas
            updateTrackingAreas()
        }
    }
}

/// The X and the icon next to it, with a round highlight under the pointer.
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
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override func hoverChanged() { onHover?(isHovered) }
    override func enabledChanged() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if let highlight = Surface.pointer(look, tokens.theme) {
            let side = min(bounds.width, bounds.height)
            highlight.ns.setFill()
            NSBezierPath(ovalIn: CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)).fill()
        }
        let margin = (bounds.width - size) / 2
        icon.draw(in: bounds.insetBy(dx: margin, dy: margin), color: (look == .normal ? tokens.frameIcons : tokens.text).ns)
    }
}

/// A round button with an icon: the one that creates, the ones of the rail beside it, and the one that sends.
final class RoundButton: Clickable {
    enum Style { case create, rail, send }

    /// Of one of the rail, while what it opens is on the screen.
    var isOpen = false { didSet { if isOpen != oldValue { showLook() } } }
    var takesKeyboard = false
    private let icon: Icon
    private let style: Style
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private let face: SurfaceView
    private lazy var drawing = FaceView { [unowned self] in drawIcon() }

    init(_ icon: Icon, style: Style, label: String, theme: Theme) {
        self.icon = icon
        self.style = style
        tokens = .of(theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, gap: Metrics.Button.ringGap)
        face = SurfaceView(Self.kind(style, isRaised: false), theme: theme)
        super.init(label: label)
        focusOutline.isHidden = true
        for view in [face, drawing, focusOutline] { addSubview(view) }
    }

    static func side(_ style: Style) -> CGFloat {
        switch style {
        case .create: Metrics.Button.create
        case .rail: Metrics.Button.rail
        case .send: Metrics.Button.send
        }
    }

    private static func kind(_ style: Style, isRaised: Bool) -> Surface.Kind {
        switch style {
        case .create: .create
        case .rail: isRaised ? .raised : .railButton
        case .send: .primary
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        drawing.needsDisplay = true
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }
    override func enabledChanged() { showLook() }

    private func showLook() {
        // Under the pointer one of the rail rises, and that is all that changes in it. Pressed, it stays up and gets darker.
        face.kind = Self.kind(style, isRaised: isOpen || look != .normal)
        face.state = style == .rail && !isOpen && look == .hovered ? .normal : look
        face.isEnabled = isEnabled
        drawing.alphaValue = isEnabled ? 1 : Surface.disabledOpacity
        drawing.needsDisplay = true
    }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        face.frame = bounds
        drawing.frame = bounds
    }

    private func drawIcon() {
        let color = style != .rail ? tokens.primaryButtonText : isOpen ? tokens.blue : look == .normal ? tokens.secondary : tokens.text
        let side = style == .send ? Metrics.Button.icon : Metrics.Button.roundIcon
        let place = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        // It goes up, as what is sent in a conversation.
        guard style == .send, icon == .arrow, let context = NSGraphicsContext.current?.cgContext else {
            return icon.draw(in: place, color: color.ns)
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: -.pi / 2)
        icon.draw(in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side), color: color.ns)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { takesKeyboard && isEnabled }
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
        guard event.isPressOfButton else { return super.keyDown(with: event) }
        if !event.isARepeat, isEnabled { onClick?() }
    }
}

final class ActionButton: Clickable {
    enum Style {
        case normal, primary, destructive
        /// Beside a `primary` that asks for the same attention, with an edge of more than one color.
        case secondary
        /// Look like `normal` and `primary`, but on the canvas.
        case canvas, canvasPrimary
        /// In a notice.
        case notice
        /// Only the blue text.
        case link
        /// Only the text, beside a box to check.
        case selection

        /// It is part of a line of text, and not in a button of its own.
        var isInLine: Bool { surface == nil }
        // This style is used for the clickable label of a checkbox.
        var isTextButton: Bool { self != .selection }

        var surface: Surface.Kind? {
            switch self {
            case .normal, .notice: .subtle
            case .primary, .canvasPrimary: .primary
            case .destructive: .destructive
            case .secondary: .secondary
            // What is on the canvas would show through a subtle one.
            case .canvas: .raised
            case .link, .selection: nil
            }
        }
    }

    let label: TextLabel
    let style: Style
    /// Only in what covers the canvas, whose buttons must not take the keyboard from the terminal.
    var takesKeyboard: Bool
    /// Around what shows of it, and also takes the click.
    var margins = NSEdgeInsets() { didSet { needsLayout = true } }
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private let face: SurfaceView
    /// Before the text. VoiceOver does not tell it.
    private let icon: DeskIconView?

    init(_ text: String, icon: DeskIcon? = nil, style: Style, theme: Theme) {
        self.style = style
        takesKeyboard = [.normal, .primary, .secondary, .destructive].contains(style)
        tokens = .of(theme)
        label = TextLabel(
            text, font: Self.font(style), color: Self.textColor(style, tokens), centered: true
        )
        focusOutline = FocusOutline(color: tokens.accent.ns, gap: Metrics.Button.ringGap)
        face = SurfaceView(style.surface ?? .disabledTextButton, theme: theme)
        self.icon = icon.map { DeskIconView($0, color: Self.textColor(style, .of(theme))) }
        super.init(label: text)
        focusOutline.isHidden = true
        enabledChanged()
        for case let view? in [face, self.icon, label, focusOutline] as [NSView?] { addSubview(view) }
    }

    /// Of a small one with all of its content.
    var smallWidth: CGFloat { Metrics.Button.smallPadding * 2 + iconRoom + label.naturalWidth }
    private var iconRoom: CGFloat { icon == nil ? 0 : Metrics.Button.smallIcon + Metrics.Button.iconGap }

    private static func font(_ style: Style) -> NSFont {
        switch style {
        case .normal, .destructive, .primary, .secondary: Fonts.button
        case .canvas, .canvasPrimary: Fonts.panelButton
        case .link: Fonts.noticeAction
        case .notice: Fonts.smallControl
        case .selection: Fonts.selectionAction
        }
    }

    private static func textColor(_ style: Style, _ tokens: Tokens) -> NSColor {
        switch style {
        case .normal, .secondary, .canvas, .notice, .selection: tokens.buttonText.ns
        case .primary, .canvasPrimary: tokens.primaryButtonText.ns
        case .destructive: tokens.destructiveButtonText.ns
        case .link: tokens.blue.ns
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        enabledChanged()
    }

    override func hoverChanged() { face.state = look }
    override func pressChanged() { face.state = look }

    override func enabledChanged() {
        let showsDisabledButton = !isEnabled && !style.isInLine
        face.kind = showsDisabledButton ? .disabledTextButton : style.surface ?? .disabledTextButton
        face.isHidden = !showsDisabledButton && style.isInLine
        face.isEnabled = isEnabled || showsDisabledButton
        face.state = look
        label.textButtonIsEnabled = style.isInLine ? nil : isEnabled
        label.color = !isEnabled && style.isTextButton
            ? Surface.textColor(on: .disabledTextButton, tokens.theme).ns
            : Self.textColor(style, tokens)
        label.alphaValue = isEnabled || style.isTextButton ? 1 : Surface.disabledOpacity
        icon?.color = label.color
        icon?.alphaValue = label.alphaValue
    }

    override func layout() {
        super.layout()
        let shown = CGRect(
            x: margins.left, y: margins.top, width: max(0, bounds.width - margins.left - margins.right),
            height: max(0, bounds.height - margins.top - margins.bottom)
        )
        focusOutline.surround(shown)
        face.frame = shown
        guard let icon else {
            return label.place(x: shown.minX, midY: shown.midY, width: shown.width, isExact: !style.isInLine)
        }
        let side = Metrics.Button.smallIcon, width = min(label.naturalWidth, max(0, shown.width - iconRoom))
        let start = shown.midX - (iconRoom + width) / 2
        icon.frame = CGRect(x: start, y: shown.midY - side / 2, width: side, height: side)
        label.place(x: start + iconRoom, midY: shown.midY, width: width, isExact: !style.isInLine)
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
        guard event.isPressOfButton else { return super.keyDown(with: event) }
        // Held down, it may be of what was here before.
        if !event.isARepeat, isEnabled { onClick?() }
    }
}

/// A drawing of the window inside something that has the name and takes the clicks.
final class DeskIconView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    private let icon: DeskIcon

    init(_ icon: DeskIcon, color: NSColor) {
        self.icon = icon
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds, color: color) }
}

private extension NSEvent {
    /// Space alone. With one of the others it is a shortcut of someone else.
    var isPressOfButton: Bool {
        charactersIgnoringModifiers == " " && modifierFlags.isDisjoint(with: [.control, .option, .command])
    }
}

/// The ring around whoever has the keyboard. It sits outside, and does not change the size of what it surrounds.
///
/// Without a gap it is solid, and what it surrounds covers the middle: with a hole, two touching curves would let what is
/// behind show between them. With a gap, the hole lets the background separate a blue button from the blue ring.
final class FocusOutline: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    /// Of the corners of what is inside. `nil` for a capsule.
    var radius: CGFloat? { didSet { if radius != oldValue { needsDisplay = true } } }
    private let gap: CGFloat
    /// For a second one, above the shadow of what it surrounds. The solid one stays below, behind the curves.
    private let isHollow: Bool

    init(color: NSColor, radius: CGFloat? = nil, gap: CGFloat = 0, isHollow: Bool = false) {
        self.color = color
        self.radius = radius
        self.gap = gap
        self.isHollow = isHollow || gap > 0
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
        let outer = radius.map { $0 + gap + Metrics.focus } ?? min(bounds.width, bounds.height) / 2
        let path = NSBezierPath(roundedRect: bounds, xRadius: outer, yRadius: outer)
        if isHollow {
            let inner = bounds.insetBy(dx: Metrics.focus, dy: Metrics.focus), corner = outer - Metrics.focus
            path.append(NSBezierPath(roundedRect: inner, xRadius: corner, yRadius: corner))
            path.windingRule = .evenOdd
        }
        color.setFill()
        path.fill()
    }
}

/// The outline goes above the face and its shadow. When it touches the face, a solid backing closes the seam
/// around the curves.
@MainActor
final class LayeredFocusOutline {
    private let backing: FocusOutline?
    private let outline: FocusOutline

    var color: NSColor {
        get { outline.color }
        set {
            backing?.color = newValue
            outline.color = newValue
        }
    }

    var radius: CGFloat? {
        get { outline.radius }
        set {
            backing?.radius = newValue
            outline.radius = newValue
        }
    }

    var isHidden: Bool {
        get { outline.isHidden }
        set {
            backing?.isHidden = newValue
            outline.isHidden = newValue
        }
    }

    init(color: NSColor, radius: CGFloat? = nil, gap: CGFloat = 0) {
        backing = gap == 0 ? FocusOutline(color: color, radius: radius) : nil
        outline = FocusOutline(color: color, radius: radius, gap: gap, isHollow: true)
    }

    func install(in parent: NSView, around face: NSView? = nil) {
        if let backing { parent.addSubview(backing) }
        if let face { parent.addSubview(face) }
        parent.addSubview(outline)
    }

    func surround(_ area: CGRect) {
        backing?.surround(area)
        outline.surround(area)
    }
}

/// What a view with a `FocusOutline` would draw itself. A subview always sits above that drawing, and the outline has to
/// be under it.
final class FaceView: NSView {
    private let content: () -> Void

    init(_ content: @escaping () -> Void) {
        self.content = content
        super.init(frame: .zero)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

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
