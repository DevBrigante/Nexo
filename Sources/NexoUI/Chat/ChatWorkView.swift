import AppKit

/// Above the field: what the agent is doing, for how long, and the button to stop it.
final class ChatWorkView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    var onResize: (() -> Void)?
    /// For the time that goes by.
    var now: () -> Date = { Date() }
    private(set) var isUnfolded = false
    private let face: SurfaceView
    private let spinner: ChatSpinner
    private let label: TextLabel
    private let details: ActionButton
    private let stopButton: ActionButton
    private var rows: [ChatWorkWaitingRow] = []
    private let more: TextLabel
    private var work = ChatWork.idle
    private var theme: Theme
    private(set) var timer: Timer?

    init(theme: Theme) {
        self.theme = theme
        let tokens = Tokens.of(theme)
        face = SurfaceView(.frame, radius: Metrics.Chat.Work.radius, theme: theme)
        spinner = ChatSpinner(color: tokens.progress.ns)
        label = TextLabel(font: Fonts.body, color: tokens.secondary.ns)
        details = ActionButton("Detalhes", style: .notice, theme: theme)
        stopButton = ActionButton("Parar", style: .notice, theme: theme)
        more = TextLabel(font: Fonts.caption, color: tokens.secondary.ns)
        super.init(frame: .zero)
        for button in [details, stopButton] { button.takesKeyboard = true }
        for view in [face, spinner, label, details, stopButton, more] { addSubview(view) }
        details.onClick = { [weak self] in self?.setUnfolded(true) }
        stopButton.onClick = { [weak self] in self?.onAction?(.stop) }
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Andamento")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var stops: [NSView] {
        guard !isHidden else { return [] }
        var stops: [NSView] = isUnfolded ? rows : []
        for button in [details, stopButton] where !button.isHidden && button.isEnabled { stops.append(button) }
        return stops
    }

    func show(_ work: ChatWork, theme: Theme) {
        self.work = work
        self.theme = theme
        let tokens = Tokens.of(theme), waiting = work.waiting
        isHidden = work == .idle
        if waiting.isEmpty { isUnfolded = false }
        face.theme = theme
        spinner.color = tokens.progress.ns
        more.color = tokens.secondary.ns
        details.apply(theme)
        stopButton.apply(theme)
        stopButton.isHidden = !work.holdsSending
        stopButton.isEnabled = work.canStop
        if rows.map(\.waiting) != waiting || rows.first?.theme != theme {
            rows.forEach { $0.removeFromSuperview() }
            rows = waiting.prefix(Metrics.Chat.Work.itemRows).map { item in
                let row = ChatWorkWaitingRow(item, theme: theme)
                row.onClick = { [weak self] in self?.onAction?(.openWaiting(item.id)) }
                addSubview(row)
                return row
            }
        }
        let hidden = waiting.count - rows.count
        more.text = hidden > 0 ? "e mais \(hidden)" : ""
        showLook()
        showTime()
        keepTime()
        needsLayout = true
    }

    private func setUnfolded(_ isUnfolded: Bool) {
        let hadKeyboard = window?.firstResponder === details
        self.isUnfolded = isUnfolded
        showLook()
        onResize?()
        // The button is gone, and what it opened comes in its place.
        if hadKeyboard { window?.makeFirstResponder(stops.first) }
    }

    private func showLook() {
        let tokens = Tokens.of(theme)
        // Without anything that is awaited, there is nothing more to say than how long it takes.
        details.isHidden = isUnfolded || work.waiting.isEmpty
        face.isHidden = !isUnfolded
        rows.forEach { $0.isHidden = !isUnfolded }
        more.isHidden = !isUnfolded || more.text.isEmpty
        label.font = isUnfolded ? Fonts.strongControl : Fonts.body
        label.color = (isUnfolded ? tokens.text : tokens.secondary).ns
        needsLayout = true
    }

    // MARK: Time

    private func showTime() {
        let now = now()
        label.text = ChatTexts.work(work, now: now)
        rows.forEach { $0.showTime(now) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keepTime()
        showTime()
    }

    /// Only while there is something to count and somewhere to show it.
    private func keepTime() {
        let isCounting = window != nil && !work.isStill
        guard isCounting != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard isCounting else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard self != nil else { return timer.invalidate() }
            MainActor.assumeIsolated { self?.showTime() }
        }
        timer.tolerance = Metrics.Chat.Work.tolerance
        // Also while a menu is open or the list scrolls.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: Places

    var naturalHeight: CGFloat {
        typealias W = Metrics.Chat.Work
        guard isUnfolded else { return W.height }
        let list = CGFloat(rows.count) * W.item + (more.isHidden ? 0 : W.item)
        return W.cardY * 2 + W.height + W.itemsTop + list
    }

    override func layout() {
        super.layout()
        typealias W = Metrics.Chat.Work
        face.frame = bounds
        let inset = isUnfolded ? W.cardX : W.inset, top = isUnfolded ? W.cardY : 0, middle = top + W.height / 2
        spinner.frame = CGRect(x: inset, y: middle - W.icon / 2, width: W.icon, height: W.icon)
        let shown = [details, stopButton].filter { !$0.isHidden }
        let end = placeAtEnd(shown, right: bounds.width - inset, midY: middle, gap: W.buttonGap)
        let start = spinner.frame.maxX + W.gap
        label.place(x: start, midY: middle, width: max(0, end - W.gap - start))
        guard isUnfolded else { return }
        var y = top + W.height + W.itemsTop
        for row in rows {
            row.frame = CGRect(x: inset + W.itemsX, y: y, width: max(0, bounds.width - inset * 2 - W.itemsX), height: W.item)
            y += W.item
        }
        more.place(x: inset + W.itemsX, midY: y + W.item / 2, width: max(0, bounds.width - inset * 2 - W.itemsX))
    }
}

private extension ChatWork {
    /// Its text says no time.
    var isStill: Bool {
        switch self {
        case .idle, .stopping: true
        case .working, .subagents: false
        }
    }
}

/// A chat, a command or a subagent that the agent waits for. A click goes to it.
private final class ChatWorkWaitingRow: Clickable {
    let waiting: ChatWork.Waiting
    let theme: Theme
    private let icon: ChatIconView
    private let label: TextLabel
    private let focusOutline: FocusOutline

    init(_ waiting: ChatWork.Waiting, theme: Theme) {
        self.waiting = waiting
        self.theme = theme
        let tokens = Tokens.of(theme), drawing: ChatIcon = switch waiting.kind {
        case .chat: .chat
        case .command: .terminal
        case .subagent: .subagent
        }
        icon = ChatIconView(drawing, color: tokens.secondary.ns)
        label = TextLabel(font: Fonts.chatActivity, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        focusOutline = FocusOutline(color: tokens.accent.ns, isHollow: true)
        super.init(label: ChatPlainText.line(waiting.name))
        label.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [icon, label, focusOutline] { addSubview(view) }
    }

    func showTime(_ now: Date) {
        let time = waiting.since.map { ChatTexts.duration(ChatTexts.seconds(from: $0, to: now)) }
        label.text = [ChatPlainText.line(waiting.name), time].compactMap(\.self).joined(separator: " · ")
    }

    override func hoverChanged() { label.color = (look == .normal ? Tokens.of(theme).secondary : Tokens.of(theme).text).ns }

    override func layout() {
        super.layout()
        typealias W = Metrics.Chat.Work
        icon.frame = CGRect(x: 0, y: bounds.midY - W.itemIcon / 2, width: W.itemIcon, height: W.itemIcon)
        let start = W.itemIcon + W.gap
        label.place(x: start, midY: bounds.midY, width: max(0, bounds.width - start))
        focusOutline.surround(bounds.insetBy(dx: Metrics.focus, dy: Metrics.focus))
    }

    override var acceptsFirstResponder: Bool { true }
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
