import AppKit
import NexoProtocol

/// What every part of a chat is told by whoever shows it.
struct ChatContext {
    var theme: Theme
    var layout: Metrics.Chat.Layout
    /// The agent is stopped, and a message can go back to the field.
    var isIdle = true
    let clipboard: any Clipboard
    var tokens: Tokens { .of(theme) }
}

final class ChatIconView: NSView {
    var icon: ChatIcon { didSet { if icon != oldValue { needsDisplay = true } } }
    var color: NSColor { didSet { needsDisplay = true } }

    init(_ icon: ChatIcon, color: NSColor) {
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

/// The circle of what is going on. Only its layer turns, and it is still with less motion or with nobody looking.
final class ChatSpinner: NSView {
    var color: NSColor { didSet { ring.strokeColor = color.cgColor } }
    private let ring = CAShapeLayer()

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
        ring.fillColor = nil
        ring.strokeColor = color.cgColor
        layer?.addSublayer(ring)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(turnIfSeen), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isTurning: Bool { ring.animation(forKey: Self.key) != nil }
    private static let key = "turn"

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default, name = NSWindow.didChangeOcclusionStateNotification
        if let window { center.removeObserver(self, name: name, object: window) }
        if let newWindow { center.addObserver(self, selector: #selector(turnIfSeen), name: name, object: newWindow) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        turnIfSeen()
    }

    @objc private func turnIfSeen() {
        guard let window, window.occlusionState.contains(.visible), !DisplayOptions.current.reducesMotion else {
            return ring.removeAnimation(forKey: Self.key)
        }
        guard !isTurning else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = CGFloat.pi * 2
        turn.duration = Metrics.Chat.Work.turn
        turn.repeatCount = .infinity
        ring.add(turn, forKey: Self.key)
    }

    override func layout() {
        super.layout()
        guard let part = ChatIcon.working.parts.first, !bounds.isEmpty else { return }
        let scale = bounds.width / DeskIcon.side
        var size = CGAffineTransform(scaleX: scale, y: scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.bounds = CGRect(origin: .zero, size: bounds.size)
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ring.path = part.path.copy(using: &size)
        ring.lineWidth = (part.thickness ?? 0) * scale
        ring.lineCap = .round
        CATransaction.commit()
    }
}

/// A small button that is only an icon. Tab goes to it, and Space presses it.
final class ChatIconButton: Clickable {
    var isMarked = false { didSet { drawing.needsDisplay = true } }
    var icon: ChatIcon { didSet { drawing.needsDisplay = true } }
    private let size: CGFloat
    private var tokens: Tokens
    private let focusOutline: FocusOutline
    private lazy var drawing = FaceView { [unowned self] in drawIcon() }

    init(_ icon: ChatIcon, size: CGFloat, label: String, theme: Theme) {
        self.icon = icon
        self.size = size
        tokens = .of(theme)
        focusOutline = FocusOutline(color: tokens.accent.ns)
        super.init(label: label)
        toolTip = label
        focusOutline.isHidden = true
        for view in [focusOutline, drawing] { addSubview(view) }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        drawing.needsDisplay = true
    }

    override func hoverChanged() { drawing.needsDisplay = true }
    override func pressChanged() { drawing.needsDisplay = true }
    override func enabledChanged() { drawing.needsDisplay = true }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        drawing.frame = bounds
    }

    private func drawIcon() {
        if !focusOutline.isHidden {
            tokens.fieldBackground.ns.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        if let highlight = Surface.pointer(look, tokens.theme) {
            highlight.ns.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        let color = isMarked ? tokens.warning : look == .normal ? tokens.secondary : tokens.text
        let place = CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
        icon.draw(in: place, color: color.ns(isEnabled ? 1 : Surface.disabledOpacity))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        drawing.needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        drawing.needsDisplay = true
        return super.resignFirstResponder()
    }
}

/// Text that can be selected and copied, and nothing else. It has no links, and what is typed on it goes to the field.
final class ChatTextPiece: NSView {
    let view: ChatSelectableText
    /// AppKit makes it the owner of all the rest.
    private let storage = NSTextStorage()
    private let container: NSTextContainer
    private let manager = NSLayoutManager()
    private var measured: (width: CGFloat, height: CGFloat, lines: Int)?

    init(clipboard: any Clipboard) {
        container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        view = ChatSelectableText(container: container)
        view.clipboard = clipboard
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var text: NSAttributedString {
        get { storage }
        set {
            guard !storage.isEqual(to: newValue) else { return }
            storage.setAttributedString(newValue)
            measured = nil
        }
    }

    /// Over the blue of a message the color of the system would not be seen.
    func setSelection(_ color: NSColor) { view.selectedTextAttributes = [.backgroundColor: color] }

    private func measure(_ width: CGFloat) -> (width: CGFloat, height: CGFloat, lines: Int) {
        let width = max(1, width.rounded(.down))
        if let measured, measured.width == width { return measured }
        container.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        var lines = 0, glyph = 0
        while glyph < manager.numberOfGlyphs {
            var range = NSRange(location: 0, length: 0)
            manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            lines += 1
            glyph = max(glyph + 1, NSMaxRange(range))
        }
        if manager.extraLineFragmentTextContainer != nil { lines += 1 }
        let result = (width, manager.usedRect(for: container).height.rounded(.up), lines)
        measured = result
        return result
    }

    func height(forWidth width: CGFloat) -> CGFloat { measure(width).height }
    func lineCount(forWidth width: CGFloat) -> Int { measure(width).lines }

    /// Of the widest line, when it is broken at this width.
    func usedWidth(forWidth width: CGFloat) -> CGFloat {
        _ = measure(width)
        return min(width, manager.usedRect(for: container).width.rounded(.up))
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, measure(bounds.width).height))
    }
}

final class ChatSelectableText: NSTextView {
    var clipboard: (any Clipboard)?
    /// A click on a mention.
    var onMention: ((ChatMentionChip) -> Void)?

    init(container: NSTextContainer) {
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        focusRingType = .none
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        writingToolsBehavior = .none
        displaysLinkToolTips = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// NSTextView makes itself through this one too.
    override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // It opens nothing, whatever the text says.
    override func clicked(onLink link: Any, at charIndex: Int) {}

    override func mouseDown(with event: NSEvent) {
        if let onMention, let chip = mention(at: convert(event.locationInWindow, from: nil)) { return onMention(chip) }
        super.mouseDown(with: event)
    }

    func mention(at point: CGPoint) -> ChatMentionChip? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0, layoutManager.numberOfGlyphs > 0
        else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs else { return nil }
        let area = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard area.contains(point) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < textStorage.length else { return nil }
        return textStorage.attribute(.chatMention, at: index, effectiveRange: nil) as? ChatMentionChip
    }

    // MARK: Copying

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0, let textStorage, let clipboard else { return }
        ChatCopy.copy(textStorage.attributedSubstring(from: range), to: clipboard)
    }

    /// Everything else is for the field or for the list.
    override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }
    override func cancelOperation(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}
}

/// How the texts of a chat are made. Every one of them came through `ChatPlainText`.
@MainActor
enum ChatStyle {
    static func text(_ text: String, font: NSFont, color: NSColor, pitch: CGFloat, byLetter: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: attributes(font: font, color: color, pitch: pitch, byLetter: byLetter))
    }

    /// `byLetter` breaks a long line anywhere, for code.
    static func attributes(
        font: NSFont, color: NSColor, pitch: CGFloat, byLetter: Bool = false
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = pitch
        paragraph.maximumLineHeight = pitch
        paragraph.lineBreakMode = byLetter ? .byCharWrapping : .byWordWrapping
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph, .baselineOffset: raise(font, pitch: pitch)]
    }

    /// AppKit leaves all the room above the letters. This gives half of it to the other side.
    static func raise(_ font: NSFont, pitch: CGFloat) -> CGFloat { max(0, pitch - Fonts.naturalLineHeight(of: font)) / 2 }

    /// The lines of a text with mentions are taller, or they would be cut.
    static func pitch(_ pitch: CGFloat, hasMentions: Bool) -> CGFloat {
        hasMentions ? max(pitch, Metrics.Chat.Field.chipPitch) : pitch
    }
}

/// Lays out from right to left what goes at the end of a row, and gives back where it starts.
@MainActor
func placeAtEnd(_ buttons: [ActionButton], right: CGFloat, midY: CGFloat, gap: CGFloat) -> CGFloat {
    var x = right
    let height = Metrics.Button.smallHeight
    for button in buttons.reversed() {
        x -= button.smallWidth
        button.frame = CGRect(x: x, y: midY - height / 2, width: button.smallWidth, height: height)
        x -= gap
    }
    return buttons.isEmpty ? right : x + gap
}

@MainActor
func width(of buttons: [ActionButton], gap: CGFloat) -> CGFloat {
    buttons.reduce(0) { $0 + $1.smallWidth } + gap * CGFloat(max(0, buttons.count - 1))
}
