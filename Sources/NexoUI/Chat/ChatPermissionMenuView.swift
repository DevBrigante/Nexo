import AppKit
import NexoProtocol

/// What the agent may do in this chat without asking. The one that is chosen here is only in the field once the CLI says so.
final class ChatPermissionMenuView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    var onClose: (() -> Void)?
    private var state: ChatPermissionState
    private let agent: Agent
    private let theme: Theme
    private let tokens: Tokens
    /// The one whose text is on the screen. The arrows change only this.
    private(set) var marked: ChatPermissionChoice
    private let face: SurfaceView
    private let scrollView = NSScrollView()
    private let content = ChatMenuContent()
    private let title: TextLabel
    private let well: SurfaceView
    private let segments: [ChatPermissionSegment]
    private let name: TextLabel
    private let text: TextLabel
    private let warning: TextLabel
    private let warningIcon: ChatIconView
    private lazy var warningFace: FaceView = FaceView { [unowned self] in
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ChatLook(theme).warning.draw(in: warningFace.bounds, radius: Metrics.Chat.Permissions.warningRadius, context: context)
    }
    private lazy var divider: FaceView = FaceView { [unowned self] in
        tokens.dialogBorder.ns.setFill()
        divider.bounds.fill()
    }
    private let footer: TextLabel
    private let settings: ActionButton

    static let fullWarning = "Revise a pasta do chat. Entra no próximo turno após a CLI confirmar e não aprova perguntas já abertas."

    init(_ state: ChatPermissionState, agent: Agent, theme: Theme) {
        typealias P = Metrics.Chat.Permissions
        self.state = state
        self.agent = agent
        self.theme = theme
        tokens = .of(theme)
        marked = state.requested ?? state.mode
        face = SurfaceView(.menu, radius: P.radius, theme: theme)
        title = TextLabel("Permissões neste chat", font: Fonts.strongCaption, color: tokens.secondary.ns)
        well = SurfaceView(.well, theme: theme)
        segments = ChatPermissionChoice.allCases.map { ChatPermissionSegment($0, theme: theme) }
        name = TextLabel(font: Fonts.pieceTitle, color: tokens.text.ns)
        text = TextLabel(font: Fonts.chatMenuText, color: tokens.secondary.ns, lines: 6)
        warning = TextLabel(font: Fonts.caption, color: tokens.warning.ns, lines: 6)
        warningIcon = ChatIconView(.warning, color: tokens.warning.ns)
        footer = TextLabel("Padrão para novos chats", font: Fonts.caption, color: tokens.secondary.ns)
        settings = ActionButton("Ajustes ›", style: .link, theme: theme)
        super.init(frame: .zero)
        settings.takesKeyboard = true
        text.linePitch = P.textPitch
        warning.linePitch = P.warningPitch
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Permissões neste chat")
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = content
        for view in [face, scrollView] as [NSView] { addSubview(view) }
        for view in [title, well] as [NSView] { content.addSubview(view) }
        segments.forEach { content.addSubview($0) }
        for view in [name, text, warningFace, warningIcon, warning, divider, footer, settings] as [NSView] { content.addSubview(view) }
        for segment in segments {
            segment.onClick = { [weak self] in self?.choose(segment.mode) }
        }
        settings.onClick = { [weak self] in
            self?.onClose?()
            self?.onAction?(.openPermissionSettings)
        }
        showMode()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(_ state: ChatPermissionState) {
        guard state != self.state else { return }
        // Once it is confirmed, or refused, the one on the screen is the one that counts.
        if self.state.requested != nil, state.requested == nil { marked = state.mode }
        self.state = state
        if !state.isAvailable(marked) { marked = state.mode }
        showMode()
    }

    private func showMode() {
        for segment in segments {
            let isAvailable = state.isAvailable(segment.mode)
            segment.isEnabled = isAvailable
            segment.show(isChosen: segment.mode == marked, isFocused: segment.mode == marked && window?.firstResponder === self)
            segment.setAccessibilityHelp(state.obstacle(segment.mode, agent: agent))
        }
        name.text = marked.title
        text.text = marked.explanation
        let message = warningText
        warning.text = message
        for view in [warning, warningIcon, warningFace] as [NSView] { view.isHidden = message.isEmpty }
        for view in [divider, footer, settings] as [NSView] { view.isHidden = !state.hasSettings }
        warningFace.needsDisplay = true
        needsLayout = true
    }

    /// Why the last change failed, what to know before total access, or why the others cannot be chosen.
    private var warningText: String {
        if let failure = state.failure { return ChatPlainText.line(failure, limit: 300) }
        if state.requested != nil { return "Esperando a CLI confirmar. Até lá, vale \(state.mode.title)." }
        if marked == .full { return Self.fullWarning }
        return ChatPermissionChoice.allCases.compactMap { state.obstacle($0, agent: agent) }.joined(separator: " ")
    }

    private func choose(_ mode: ChatPermissionChoice) {
        guard state.isAvailable(mode) else { return }
        marked = mode
        showMode()
        onClose?()
        if mode != state.requested ?? state.mode { onAction?(.setPermission(mode)) }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.showMode() }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.showMode() }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        let isOnSettings = window?.firstResponder === settings
        switch event.specialKey {
        case .leftArrow where !isOnSettings: move(-1)
        case .rightArrow where !isOnSettings: move(1)
        case .tab, .backTab:
            guard !settings.isHidden else { return }
            window?.makeFirstResponder(isOnSettings ? self : settings)
            content.scrollToVisible(isOnSettings ? well.frame : settings.frame)
        case .carriageReturn, .enter:
            guard !event.isARepeat else { return }
            if isOnSettings { settings.onClick?() } else { choose(marked) }
        default:
            switch event.charactersIgnoringModifiers {
            case "\u{1B}": onClose?()
            case " " where !isOnSettings: if !event.isARepeat { choose(marked) }
            default: break
            }
        }
    }

    private func move(_ step: Int) {
        marked = state.next(after: marked, step: step)
        showMode()
        content.scrollToVisible(well.frame)
        if let segment = segments.first(where: { $0.mode == marked }) {
            NSAccessibility.post(element: segment, notification: .focusedUIElementChanged)
        }
    }

    // A click between the pieces does nothing, and does not go through.
    override func mouseDown(with event: NSEvent) {}

    // MARK: Places

    private struct Places {
        var name: CGFloat = 0, text: CGRect = .zero, warning: CGRect = .zero, divider: CGFloat = 0, height: CGFloat = 0
    }

    private func measure(_ width: CGFloat) -> Places {
        typealias P = Metrics.Chat.Permissions
        let inside = max(1, width - P.padding * 2)
        var places = Places()
        var y = P.padding + P.title + P.textGap + P.segments + P.gap
        places.name = y + name.lineHeight / 2
        y += name.lineHeight + P.textGap
        places.text = CGRect(x: P.padding, y: y, width: inside, height: text.height(forWidth: inside))
        y = places.text.maxY + P.gap
        if !warning.isHidden {
            let x = P.warningX + P.warningIcon + P.warningGap, height = warning.height(forWidth: inside - x - P.warningX)
            places.warning = CGRect(x: P.padding, y: y, width: inside, height: height + P.warningY * 2)
            y = places.warning.maxY + P.gap
        }
        places.divider = y
        // Without the settings, what is at the end is the text.
        places.height = settings.isHidden ? y - P.gap + P.padding : y + P.footer + P.padding / 2
        return places
    }

    func height(forWidth width: CGFloat) -> CGFloat { measure(width).height.rounded(.up) }

    override func layout() {
        super.layout()
        typealias P = Metrics.Chat.Permissions
        guard bounds.width > 0 else { return }
        let places = measure(bounds.width), inside = bounds.width - P.padding * 2
        face.frame = bounds
        scrollView.frame = bounds
        content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, places.height.rounded(.up)))
        title.place(x: P.padding, midY: P.padding + P.title / 2, width: inside)
        well.frame = CGRect(x: P.padding, y: P.padding + P.title + P.textGap, width: inside, height: P.segments)
        let area = well.frame.insetBy(dx: P.segmentsInset, dy: P.segmentsInset)
        let width = (area.width - P.segmentsInset * CGFloat(segments.count - 1)) / CGFloat(segments.count)
        for (index, segment) in segments.enumerated() {
            segment.frame = CGRect(x: area.minX + CGFloat(index) * (width + P.segmentsInset), y: area.minY, width: width, height: area.height)
        }
        name.place(x: P.padding, midY: places.name, width: inside)
        text.frame = places.text
        warningFace.frame = places.warning
        let box = places.warning.insetBy(dx: P.warningX, dy: P.warningY)
        warningIcon.frame = CGRect(
            x: box.minX, y: box.minY + (P.warningPitch - P.warningIcon) / 2, width: P.warningIcon, height: P.warningIcon
        )
        let start = P.warningIcon + P.warningGap
        warning.frame = CGRect(x: box.minX + start, y: box.minY, width: max(0, box.width - start), height: max(0, box.height))
        divider.frame = CGRect(x: P.padding, y: places.divider, width: inside, height: Metrics.border)
        let middle = places.divider + P.footer / 2 + Metrics.border, link = settings.label.naturalWidth
        footer.place(x: P.padding, midY: middle, width: max(0, inside - link - P.gap))
        settings.frame = CGRect(x: bounds.width - P.padding - link, y: middle - P.footer / 2, width: link, height: P.footer)
    }
}

private final class ChatPermissionSegment: Clickable {
    let mode: ChatPermissionChoice
    private let tokens: Tokens
    private let face: SurfaceView
    private let focusOutline: FocusOutline
    private let name: TextLabel
    private let icon: ChatIconView
    private var isChosen = false

    init(_ mode: ChatPermissionChoice, theme: Theme) {
        self.mode = mode
        tokens = .of(theme)
        face = SurfaceView(.raised, radius: Metrics.Chat.Permissions.segmentRadius, theme: theme)
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: Metrics.Chat.Permissions.segmentRadius)
        name = TextLabel(mode.segment, font: Fonts.chatPill, color: tokens.secondary.ns)
        icon = ChatIconView(mode.icon, color: tokens.secondary.ns)
        super.init(label: mode.title)
        setAccessibilityRole(.radioButton)
        name.setAccessibilityElement(false)
        focusOutline.isHidden = true
        for view in [focusOutline, face, icon, name] { addSubview(view) }
    }

    func show(isChosen: Bool, isFocused: Bool) {
        self.isChosen = isChosen
        focusOutline.isHidden = !isFocused
        setAccessibilityValue(isChosen ? 1 : 0)
        setAccessibilityFocused(isFocused)
        showLook()
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }
    override func enabledChanged() { showLook() }

    private func showLook() {
        let isStrong = isChosen && mode == .full
        face.isHidden = !isChosen
        let color = isStrong ? tokens.warning : isChosen || look != .normal ? tokens.text : tokens.secondary
        name.font = isStrong ? Fonts.chatPillStrong : Fonts.chatPill
        name.color = color.ns
        icon.color = color.ns
        for view in [name, icon] as [NSView] { view.alphaValue = isEnabled ? 1 : Surface.disabledOpacity }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        typealias P = Metrics.Chat.Permissions
        focusOutline.surround(bounds)
        face.frame = bounds
        let width = min(name.naturalWidth, max(0, bounds.width - P.segmentIcon - P.segmentGap)), all = P.segmentIcon + P.segmentGap + width
        icon.frame = CGRect(x: bounds.midX - all / 2, y: bounds.midY - P.segmentIcon / 2, width: P.segmentIcon, height: P.segmentIcon)
        name.place(x: icon.frame.maxX + P.segmentGap, midY: bounds.midY, width: width, isExact: true)
    }
}
