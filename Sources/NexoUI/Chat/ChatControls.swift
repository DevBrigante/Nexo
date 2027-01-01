import AppKit
import NexoProtocol

/// A choice of the chat, in the row of tools of the field: the model, or what the agent may do.
final class ChatPill: Clickable {
    enum Mark { case agent(Agent, badge: String), icon(ChatIcon) }

    /// While its menu is on the screen.
    var isOpen = false { didSet { if isOpen != oldValue { showLook() } } }
    private var mark: Mark
    private var tokens: Tokens
    private let hasMenu: Bool
    /// It lets the agent do everything, and nobody should miss it.
    private var isWarning = false
    private let label: TextLabel
    private let face: SurfaceView
    private lazy var warningFace = FaceView { [unowned self] in drawWarning() }
    private lazy var drawing = FaceView { [unowned self] in drawMark() }
    private let focusOutline: FocusOutline

    init(_ mark: Mark, hasMenu: Bool, theme: Theme) {
        self.mark = mark
        self.hasMenu = hasMenu
        tokens = .of(theme)
        label = TextLabel(font: Fonts.chatPill, color: tokens.text.ns)
        face = SurfaceView(.subtle, theme: theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, gap: Metrics.Button.ringGap)
        super.init(label: "")
        setAccessibilityRole(.popUpButton)
        label.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [face, warningFace, drawing, label, focusOutline] { addSubview(view) }
    }

    func show(_ mark: Mark, text: String, spoken: String, isWarning: Bool = false, theme: Theme) {
        self.mark = mark
        self.isWarning = isWarning
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        label.text = text
        toolTip = text
        setAccessibilityLabel(spoken)
        showLook()
        needsLayout = true
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    private func showLook() {
        face.kind = isOpen ? .raised : .subtle
        face.state = look
        face.isHidden = isWarning && !isOpen
        warningFace.isHidden = !face.isHidden
        label.font = isWarning ? Fonts.chatPillStrong : Fonts.chatPill
        label.color = (isWarning ? tokens.warning : hasMenu ? tokens.text : look == .normal ? tokens.secondary : tokens.text).ns
        for view in [warningFace, drawing] { view.needsDisplay = true }
    }

    private var badge: String {
        if case .agent(_, let badge) = mark { badge } else { "" }
    }

    private var badgeWidth: CGFloat {
        typealias P = Metrics.Chat.Pill
        guard !badge.isEmpty else { return 0 }
        return (badge as NSString).size(withAttributes: [.font: Fonts.chatPillBadge]).width.rounded(.up) + P.badgeX * 2 + P.gap
    }

    private var markSide: CGFloat {
        if case .agent = mark { Metrics.Chat.Pill.art } else { Metrics.Chat.Pill.icon }
    }

    private var before: CGFloat { Metrics.Chat.Pill.leading + markSide + Metrics.Chat.Pill.gap + badgeWidth }
    private var after: CGFloat {
        typealias P = Metrics.Chat.Pill
        return hasMenu ? P.gap + P.chevron + P.trailing : P.trailing
    }

    var naturalWidth: CGFloat { before + label.naturalWidth + after }
    /// Without its text, where there is no room for it. VoiceOver and the tip still say it.
    var iconWidth: CGFloat { Metrics.Chat.Pill.leading * 2 + markSide }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        for view in [face, warningFace, drawing] { view.frame = bounds }
        let room = bounds.width - before - after
        label.isHidden = bounds.width <= iconWidth
        label.place(x: before, midY: bounds.midY, width: max(0, room), isExact: true)
        drawing.needsDisplay = true
    }

    private func drawWarning() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ChatLook(tokens.theme).warning.draw(in: bounds, radius: bounds.height / 2, context: context)
        guard let highlight = Surface.pointer(look, tokens.theme) else { return }
        highlight.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    private func drawMark() {
        typealias P = Metrics.Chat.Pill
        let side = markSide, isSmall = label.isHidden
        let x = isSmall ? (bounds.width - side) / 2 : P.leading
        let place = CGRect(x: x, y: bounds.midY - side / 2, width: side, height: side)
        switch mark {
        case .agent(let agent, _): AgentArtwork.draw(agent, theme: tokens.theme, in: place, fallbackColor: tokens.secondary.ns)
        case .icon(let icon): icon.draw(in: place, color: label.color)
        }
        guard !isSmall else { return }
        if !badge.isEmpty {
            let box = CGRect(x: place.maxX + P.gap, y: bounds.midY - P.badge / 2, width: badgeWidth - P.gap, height: P.badge)
            ChatBadge.draw(badge, in: box, radius: P.badgeRadius, font: Fonts.chatPillBadge, tokens: tokens)
        }
        guard hasMenu else { return }
        let end = CGRect(
            x: bounds.width - P.trailing - P.chevron, y: bounds.midY - P.chevron / 2, width: P.chevron, height: P.chevron
        )
        ChatIcon.down.draw(in: end, color: tokens.secondary.ns)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }
}

/// The two or three letters of an account.
@MainActor
enum ChatBadge {
    static func draw(_ text: String, in box: CGRect, radius: CGFloat, font: NSFont, tokens: Tokens) {
        Surface.solid(.key, tokens.theme).ns.setFill()
        let inset = Metrics.border / 2
        let outline = NSBezierPath(roundedRect: box.insetBy(dx: inset, dy: inset), xRadius: radius, yRadius: radius)
        outline.fill()
        tokens.dialogBorder.ns.setStroke()
        outline.stroke()
        let letters = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: tokens.text.ns])
        let size = letters.size()
        letters.draw(at: CGPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2))
    }
}

/// Sends the message. Off, it is neutral, and its icon can still be seen.
final class ChatSendButton: Clickable {
    private var tokens: Tokens
    private let face: SurfaceView
    private lazy var drawing = FaceView { [unowned self] in drawIcon() }
    private let focusOutline: FocusOutline

    init(theme: Theme) {
        tokens = .of(theme)
        face = SurfaceView(.primary, theme: theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, gap: Metrics.Button.ringGap)
        super.init(label: "Enviar")
        toolTip = "Enviar"
        focusOutline.isHidden = true
        for view in [face, drawing, focusOutline] { addSubview(view) }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        focusOutline.color = tokens.accent.ns
        face.theme = theme
        showLook()
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    override func enabledChanged() {
        showLook()
        // It would keep the keys of a button that does nothing.
        if !isEnabled, window?.firstResponder === self { window?.makeFirstResponder(nextStop) }
    }

    /// Who gets the keyboard when this one goes off.
    weak var nextStop: NSView?

    private func showLook() {
        face.kind = isEnabled ? .primary : .disabledTextButton
        face.state = look
        drawing.needsDisplay = true
    }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        face.frame = bounds
        drawing.frame = bounds
    }

    private func drawIcon() {
        let side = Metrics.Chat.Field.sendIcon
        let place = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        ChatIcon.send.draw(in: place, color: (isEnabled ? tokens.primaryButtonText : tokens.secondary).ns)
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }
}

/// How much of what the agent can remember is in use. It is only there with a measure of the CLI.
final class ChatContextRing: NSView {
    private(set) var use: Double = 0
    private var theme: Theme

    init(theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ use: Double, theme: Theme) {
        self.use = use.isFinite ? min(max(0, use), 1) : 0
        self.theme = theme
        let text = "Contexto: \(Int((self.use * 100).rounded()))% usado"
        toolTip = text
        setAccessibilityValue(text)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let line = Metrics.Chat.Ring.line, tokens = Tokens.of(theme), radius = (bounds.width - line) / 2
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        context.setLineWidth(line)
        context.setLineCap(.round)
        context.setStrokeColor(tokens.progressTrack.ns.cgColor)
        context.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        context.strokePath()
        guard use > 0 else { return }
        let start = -CGFloat.pi / 2
        context.setStrokeColor(ChatLook(theme).contextColor(use).ns.cgColor)
        context.addArc(center: center, radius: radius, startAngle: start, endAngle: start + .pi * 2 * use, clockwise: false)
        context.strokePath()
    }
}
