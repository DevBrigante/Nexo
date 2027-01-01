import AppKit
import NexoProtocol

/// How much of what the agent can remember is in use. It is only there with a measure of the CLI, and a click tells the rest.
final class ChatContextRing: Clickable {
    /// While what it opens is on the screen.
    var isOpen = false { didSet { if isOpen != oldValue { drawing.needsDisplay = true } } }
    private var state: ChatContextState?
    private var theme: Theme
    private lazy var drawing = FaceView { [unowned self] in drawRing() }
    private let focusOutline: FocusOutline

    init(theme: Theme) {
        self.theme = theme
        focusOutline = FocusOutline(color: Tokens.of(theme).accent.ns, gap: Metrics.Button.ringGap)
        super.init(label: ChatContextState.title)
        setAccessibilityRole(.popUpButton)
        focusOutline.isHidden = true
        for view in [focusOutline, drawing] { addSubview(view) }
    }

    func show(_ state: ChatContextState, theme: Theme) {
        guard state != self.state || theme != self.theme else { return }
        self.state = state
        self.theme = theme
        focusOutline.color = Tokens.of(theme).accent.ns
        toolTip = "\(ChatContextState.title): \(state.percent)"
        setAccessibilityLabel(state.spoken)
        drawing.needsDisplay = true
    }

    override func hoverChanged() { drawing.needsDisplay = true }
    override func pressChanged() { drawing.needsDisplay = true }

    override func layout() {
        super.layout()
        focusOutline.surround(bounds)
        drawing.frame = bounds
    }

    private func drawRing() {
        guard let state, let context = NSGraphicsContext.current?.cgContext else { return }
        typealias R = Metrics.Chat.Ring
        let tokens = Tokens.of(theme), radius = (R.side - R.line) / 2, center = CGPoint(x: bounds.midX, y: bounds.midY)
        if isOpen {
            Surface.solid(.raised, theme).ns.setFill()
            NSBezierPath(ovalIn: bounds).fill()
            tokens.accent.ns.setStroke()
            let edge = NSBezierPath(ovalIn: bounds.insetBy(dx: Metrics.focus / 2, dy: Metrics.focus / 2))
            edge.lineWidth = Metrics.focus
            edge.stroke()
        } else if let highlight = Surface.pointer(look, theme) {
            highlight.ns.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        // It starts at the top, and goes as a clock does.
        let top = -CGFloat.pi / 2, turn = CGFloat.pi * 2
        func arc(from start: CGFloat, to end: CGFloat, _ color: ColorValue, _ cap: CGLineCap) {
            context.setLineCap(cap)
            context.setStrokeColor(color.ns.cgColor)
            context.addArc(center: center, radius: radius, startAngle: top + turn * start, endAngle: top + turn * end, clockwise: false)
            context.strokePath()
        }
        context.setLineWidth(R.line)
        arc(from: 0, to: 1, tokens.progressTrack, .butt)
        if state.use > 0 { arc(from: 0, to: CGFloat(state.use), ChatLook(theme).contextColor(state.level), .round) }
        guard let mark = state.mark else { return }
        context.setLineWidth(R.line * 2)
        let middle = CGFloat(mark), half = R.mark / radius / turn / 2
        arc(from: middle - half, to: middle + half, tokens.text, .butt)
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

/// What the ring opens: how much is in use, when the CLI compacts, and the button to do it now.
final class ChatContextCard: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    var onClose: (() -> Void)?
    private(set) var state: ChatContextState
    private let theme: Theme
    private var tokens: Tokens { .of(theme) }
    private let face: SurfaceView
    private let scrollView = NSScrollView()
    private let content = ChatContextContent()
    private let title: TextLabel
    private let percent: TextLabel
    private let amount: TextLabel
    private let text: TextLabel
    private let note: TextLabel
    private(set) var button: ActionButton?
    private lazy var bar = FaceView { [unowned self] in drawBar() }

    init(_ state: ChatContextState, theme: Theme) {
        typealias C = Metrics.Chat.ContextCard
        self.state = state
        self.theme = theme
        let tokens = Tokens.of(theme)
        face = SurfaceView(.menu, radius: C.radius, theme: theme)
        title = TextLabel(ChatContextState.title, font: Fonts.pieceTitle, color: tokens.text.ns)
        percent = TextLabel(font: Fonts.strongControl, color: tokens.text.ns)
        amount = TextLabel(font: Fonts.caption, color: tokens.secondary.ns)
        text = TextLabel(font: Fonts.chatMenuText, color: tokens.text.ns, lines: 4)
        note = TextLabel(ChatContextState.compactingNote, font: Fonts.caption, color: tokens.secondary.ns, lines: 2)
        super.init(frame: .zero)
        text.linePitch = C.pitch
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = content
        for view in [face, scrollView] as [NSView] { addSubview(view) }
        for view in [title, percent, amount, bar, text, note] as [NSView] { content.addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(ChatContextState.title)
        showState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(_ state: ChatContextState) {
        guard state != self.state else { return }
        self.state = state
        showState()
    }

    private func showState() {
        percent.text = state.percent
        percent.color = (state.level == .normal ? tokens.text : ChatLook(theme).contextColor(state.level)).ns
        amount.text = state.amount
        text.text = state.explanation
        showButton()
        note.isHidden = !state.isCompacting
        bar.needsDisplay = true
        needsLayout = true
    }

    private func showButton() {
        let title = state.canCompact ? state.isCompacting ? ChatContextState.compacting : ChatContextState.compact : nil
        if button?.label.text != title {
            let hadKeyboard = button.map { window?.firstResponder === $0 } ?? false
            if hadKeyboard { window?.makeFirstResponder(self) }
            button?.removeFromSuperview()
            button = title.map { ActionButton($0, style: .notice, theme: theme) }
            button?.takesKeyboard = true
            button?.onClick = { [weak self] in self?.onAction?(.compact) }
            if let button { content.addSubview(button) }
        }
        button?.isEnabled = !state.isCompacting && !state.isBusy
        button?.setAccessibilityHelp(state.isBusy ? "Espere a resposta terminar" : nil)
        if button?.isEnabled == false, let button, window?.firstResponder === button { window?.makeFirstResponder(self) }
    }

    private func drawBar() {
        typealias C = Metrics.Chat.ContextCard
        let track = CGRect(x: 0, y: (bar.bounds.height - C.bar) / 2, width: bar.bounds.width, height: C.bar)
        tokens.progressTrack.ns.setFill()
        NSBezierPath(roundedRect: track, xRadius: C.barRadius, yRadius: C.barRadius).fill()
        if state.use > 0 {
            var used = track
            used.size.width = max(C.bar, track.width * CGFloat(state.use))
            (state.level == .normal ? tokens.progress : ChatLook(theme).contextColor(state.level)).ns.setFill()
            NSBezierPath(roundedRect: used, xRadius: C.barRadius, yRadius: C.barRadius).fill()
        }
        guard let mark = state.mark else { return }
        let line = CGRect(x: track.width * CGFloat(mark) - C.mark / 2, y: bar.bounds.midY - C.markHeight / 2, width: C.mark, height: C.markHeight)
        tokens.text.ns.setFill()
        NSBezierPath(roundedRect: line, xRadius: C.markRadius, yRadius: C.markRadius).fill()
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    func takeKeyboard() {
        if let button, button.isEnabled { window?.makeFirstResponder(button) } else { window?.makeFirstResponder(self) }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .tab, .backTab: takeKeyboard()
        case .carriageReturn, .enter: press(event)
        default:
            switch event.charactersIgnoringModifiers {
            case "\u{1B}": onClose?()
            case " ": press(event)
            default: break
            }
        }
    }

    private func press(_ event: NSEvent) {
        guard !event.isARepeat, let button, button.isEnabled, window?.firstResponder === button else { return }
        button.onClick?()
    }

    // A click between the pieces does nothing, and does not go through.
    override func mouseDown(with event: NSEvent) {}

    // MARK: Places

    private struct Places {
        var amount: CGFloat = 0, bar: CGFloat = 0, text: CGRect = .zero, button: CGFloat = 0, note: CGRect = .zero, height: CGFloat = 0
    }

    private func measure(_ width: CGFloat) -> Places {
        typealias C = Metrics.Chat.ContextCard
        let inside = max(1, width - C.paddingX * 2)
        var places = Places(), y = C.paddingY + title.lineHeight + C.amountGap
        places.amount = y + amount.lineHeight / 2
        y += amount.lineHeight + C.barGap
        places.bar = y + C.bar / 2
        y += C.bar + C.textGap
        places.text = CGRect(x: C.paddingX, y: y, width: inside, height: text.height(forWidth: inside))
        y = places.text.maxY
        if let button {
            y += C.buttonGap
            places.button = y + Metrics.Button.smallHeight / 2
            if !note.isHidden {
                let x = C.paddingX + button.smallWidth + C.noteGap, room = max(1, width - C.paddingX - x), height = note.height(forWidth: room)
                places.note = CGRect(x: x, y: places.button - height / 2, width: room, height: height)
            }
            y += Metrics.Button.smallHeight
        }
        places.height = y + C.paddingY
        return places
    }

    func height(forWidth width: CGFloat) -> CGFloat { measure(width).height.rounded(.up) }

    override func layout() {
        super.layout()
        typealias C = Metrics.Chat.ContextCard
        guard bounds.width > 0 else { return }
        let places = measure(bounds.width), inside = bounds.width - C.paddingX * 2, top = C.paddingY + title.lineHeight / 2
        face.frame = bounds
        scrollView.frame = bounds
        content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, places.height.rounded(.up)))
        let number = min(percent.naturalWidth, inside)
        title.place(x: C.paddingX, midY: top, width: max(0, inside - number - C.noteGap))
        percent.place(x: bounds.width - C.paddingX - number, midY: top, width: number)
        amount.place(x: C.paddingX, midY: places.amount, width: inside)
        bar.frame = CGRect(x: C.paddingX, y: places.bar - C.markHeight / 2, width: inside, height: C.markHeight)
        text.frame = places.text
        note.frame = places.note
        guard let button else { return }
        let height = Metrics.Button.smallHeight
        button.frame = CGRect(x: C.paddingX, y: places.button - height / 2, width: button.smallWidth, height: height)
    }
}

private final class ChatContextContent: NSView {
    override var isFlipped: Bool { true }
}

/// Above the text of the field: the message that goes out once the context is compacted.
final class ChatWaitingRow: NSView {
    let cancel: ActionButton
    private let spinner: ChatSpinner
    private let label: TextLabel

    init(theme: Theme) {
        let tokens = Tokens.of(theme)
        cancel = ActionButton(ChatTexts.cancel, style: .notice, theme: theme)
        spinner = ChatSpinner(color: tokens.progress.ns)
        label = TextLabel(ChatTexts.waitsForCompaction, font: Fonts.control, color: tokens.secondary.ns)
        super.init(frame: .zero)
        cancel.takesKeyboard = true
        for view in [spinner, label, cancel] as [NSView] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func apply(_ theme: Theme) {
        let tokens = Tokens.of(theme)
        cancel.apply(theme)
        spinner.color = tokens.progress.ns
        label.color = tokens.secondary.ns
    }

    override func layout() {
        super.layout()
        typealias W = Metrics.Chat.Waiting
        let height = Metrics.Button.smallHeight, width = cancel.smallWidth, start = W.icon + W.gap
        spinner.frame = CGRect(x: 0, y: bounds.midY - W.icon / 2, width: W.icon, height: W.icon)
        cancel.frame = CGRect(x: bounds.width - width, y: bounds.midY - height / 2, width: width, height: height)
        label.place(x: start, midY: bounds.midY, width: max(0, cancel.frame.minX - W.gap - start))
    }
}

/// A line across the conversation, where what came before it was made smaller.
final class ChatCompactionRow: ChatRowView {
    private let icon: ChatIconView
    private let label: TextLabel
    private lazy var lines = FaceView { [unowned self] in drawLines() }

    override init(_ context: ChatContext) {
        icon = ChatIconView(.compact, color: context.tokens.secondary.ns)
        label = TextLabel(font: Fonts.caption, color: context.tokens.secondary.ns)
        super.init(context)
        for view in [lines, icon, label] as [NSView] {
            addSubview(view)
            view.setAccessibilityElement(false)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    override func canShow(_ content: ChatRow.Content) -> Bool {
        if case .item(.compaction(.done)) = content { true } else { false }
    }

    override func show(_ content: ChatRow.Content) {
        guard case .item(.compaction(let line)) = content else { return }
        icon.color = context.tokens.secondary.ns
        label.color = context.tokens.secondary.ns
        label.text = line.text
        setAccessibilityValue(line.spoken)
        lines.needsDisplay = true
    }

    override func height(forWidth width: CGFloat) -> CGFloat { Metrics.Chat.Divider.height }

    override func layout() {
        super.layout()
        typealias D = Metrics.Chat.Divider
        let text = min(label.naturalWidth, max(0, bounds.width - D.icon - D.iconGap - D.gap * 2))
        let start = ((bounds.width - D.icon - D.iconGap - text) / 2).rounded()
        lines.frame = bounds
        lines.needsDisplay = true
        icon.frame = CGRect(x: start, y: bounds.midY - D.icon / 2, width: D.icon, height: D.icon)
        label.place(x: icon.frame.maxX + D.iconGap, midY: bounds.midY, width: text)
    }

    private func drawLines() {
        typealias D = Metrics.Chat.Divider
        context.tokens.dialogBorder.ns.setFill()
        let y = (bounds.midY - Metrics.border / 2).rounded(), left = icon.frame.minX - D.gap, right = label.frame.maxX + D.gap
        CGRect(x: 0, y: y, width: max(0, left), height: Metrics.border).fill()
        CGRect(x: right, y: y, width: max(0, bounds.width - right), height: Metrics.border).fill()
    }
}
