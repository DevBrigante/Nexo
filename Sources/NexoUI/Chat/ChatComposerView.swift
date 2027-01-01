import AppKit
import NexoProtocol

/// The field, with the files above the text and the tools below it.
final class ChatComposerView: NSView {
    var onAction: ((ChatScreenAction) -> Void)?
    var onModelMenu: (() -> Void)?
    var onPermissionMenu: (() -> Void)?
    /// How full the context is.
    var onContextCard: (() -> Void)?
    /// The list of an `@` has something else to show, or is gone.
    var onMentions: (() -> Void)?
    /// It needs another height.
    var onResize: (() -> Void)?
    /// Tab leaves the text, forward or back.
    var onLeave: ((Int) -> Void)?
    /// Esc, with no list open.
    var onEscape: (() -> Void)?
    /// A menu of the chat is open, and nothing can be sent.
    var isMenuOpen = false { didSet { if isMenuOpen != oldValue { showSend() } } }

    let modelPill: ChatPill
    let permissionPill: ChatPill
    let sendButton: ChatSendButton
    let clipButton: ChatIconButton
    let text: ChatFieldTextView
    private let storage = NSTextStorage()
    private let scrollView = NSScrollView()
    private let placeholder: TextLabel
    private let problemIcon: ChatIconView
    private let problem: TextLabel
    let ring: ChatContextRing
    private let waiting: ChatWaitingRow
    private let face: SurfaceView
    private let focusOutline: LayeredFocusOutline
    private let filesView = NSScrollView()
    private let files = ChatFilesView()
    private var cards: [ChatAttachmentView] = []
    private var state: ChatViewState
    private var context: ChatContext
    private var version: Int?
    /// What is being sent, until the chat says that it went, or that it did not.
    private var sending: Int?
    private(set) var session = ChatMentionSession()
    /// What was last told, so that the same draft is not told twice.
    private var told: ChatComposerState?
    private var isFilling = false
    /// Above this one the text scrolls.
    var mostHeight: CGFloat = 0

    init(_ state: ChatViewState, _ context: ChatContext) {
        let theme = context.theme, tokens = context.tokens
        self.state = state
        self.context = context
        text = ChatFieldTextView(storage: storage, theme: theme)
        placeholder = TextLabel(ChatTexts.placeholder, font: Fonts.chatField, color: tokens.secondary.ns)
        problemIcon = ChatIconView(.warning, color: tokens.warning.ns)
        problem = TextLabel(font: Fonts.secondaryText, color: tokens.warning.ns, lines: 3)
        ring = ChatContextRing(theme: theme)
        waiting = ChatWaitingRow(theme: theme)
        face = SurfaceView(.field, radius: Metrics.Chat.Field.radius, theme: theme)
        focusOutline = LayeredFocusOutline(color: tokens.accent.ns, radius: Metrics.Chat.Field.radius)
        clipButton = ChatIconButton(.clip, size: Metrics.Chat.Field.clipIcon, label: "Anexar arquivo", theme: theme)
        modelPill = ChatPill(.agent(state.agent, badge: ""), hasMenu: true, theme: theme)
        permissionPill = ChatPill(.icon(.lock), hasMenu: false, theme: theme)
        sendButton = ChatSendButton(theme: theme)
        super.init(frame: .zero)
        problem.linePitch = Metrics.Chat.Field.problemPitch
        for view in [problem, problemIcon] { view.isHidden = true }
        focusOutline.isHidden = true
        focusOutline.install(in: self, around: face)
        for scroll in [scrollView, filesView] {
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
        }
        scrollView.documentView = text
        filesView.documentView = files
        let parts = [
            waiting, filesView, problemIcon, problem, scrollView, placeholder, clipButton, modelPill, permissionPill, ring, sendButton,
        ]
        for view in parts { addSubview(view) }
        // The field says it.
        placeholder.setAccessibilityElement(false)
        sendButton.nextStop = text
        listen()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func listen() {
        text.clipboard = context.clipboard
        text.onChange = { [weak self] in self?.textChanged(isText: $0) }
        text.onKey = { [weak self] in self?.press($0) ?? false }
        text.onEscape = { [weak self] in self?.escape() }
        text.onFull = { [weak self] in self?.onAction?(.refused($0)) }
        text.onFocusChange = { [weak self] hasFocus in
            guard let self else { return }
            focusOutline.isHidden = !hasFocus
            if !hasFocus { closeMentions() }
        }
        sendButton.onClick = { [weak self] in self?.send() }
        clipButton.onClick = { [weak self] in self?.onAction?(.chooseAttachments) }
        modelPill.onClick = { [weak self] in self?.onModelMenu?() }
        permissionPill.onClick = { [weak self] in self?.onPermissionMenu?() }
        ring.onClick = { [weak self] in self?.onContextCard?() }
        waiting.cancel.onClick = { [weak self] in self?.cancelWaiting() }
    }

    private func cancelWaiting() {
        // The button goes with the row, and the keyboard would go with it.
        window?.makeFirstResponder(text)
        onAction?(.cancelWaiting)
    }

    // MARK: Showing

    func show(_ state: ChatViewState, _ context: ChatContext) {
        self.context = context
        let isNew = version != state.composerVersion
        self.state = state
        // Whatever became of what was sent, the chat has said it.
        if isNew || !state.work.holdsSending { sending = nil }
        text.apply(context.theme)
        if isNew {
            version = state.composerVersion
            told = state.composer
            isFilling = true
            text.set(state.composer.text, state.composer.mentions)
            isFilling = false
            closeMentions()
        } else {
            text.setProblems(state.composer.mentions)
        }
        showFiles()
        showTools()
        session.show(state.mentionResults)
        onMentions?()
        showSend()
        needsLayout = true
    }

    private func showFiles() {
        if cards.map(\.attachment) != state.composer.attachments {
            cards.forEach { $0.removeFromSuperview() }
            cards = state.composer.attachments.map { attachment in
                let card = ChatAttachmentView(attachment, canRemove: true, theme: context.theme)
                card.onRemove = { [weak self] in
                    guard let self else { return }
                    // The button goes with the card, and the keyboard would go with it.
                    window?.makeFirstResponder(text)
                    onAction?(.removeAttachment(attachment.id))
                }
                files.addSubview(card)
                return card
            }
        }
        cards.forEach { $0.apply(context.theme) }
        filesView.isHidden = cards.isEmpty
    }

    private func showTools() {
        let theme = context.theme, tokens = context.tokens
        face.theme = theme
        focusOutline.color = tokens.accent.ns
        placeholder.color = tokens.secondary.ns
        problem.color = tokens.warning.ns
        problemIcon.color = tokens.warning.ns
        clipButton.apply(theme)
        sendButton.apply(theme)
        let models = state.models, account = models.account(models.choice?.key.account)
        // The letters say which account it is, and only when there is more than one of the same agent.
        let isAlone = models.accounts.count { $0.agent == account?.agent } < 2
        modelPill.show(
            .agent(account?.agent ?? state.agent, badge: isAlone ? "" : account?.shortBadge ?? ""), text: models.title,
            spoken: models.spoken, theme: theme
        )
        let mode = state.permission.mode
        permissionPill.show(
            .icon(mode.icon), text: mode.title, spoken: "Permissões: \(mode.title)", isWarning: mode == .full, theme: theme
        )
        if let use = state.context { ring.show(use, theme: theme) }
        hide(ring, state.context == nil)
        waiting.apply(theme)
        if waiting.isHidden == state.hasWaiting {
            hide(waiting, !state.hasWaiting)
            onResize?()
        }
    }

    /// What goes while it has the keyboard gives it back to the text.
    private func hide(_ view: NSView, _ isHidden: Bool) {
        if isHidden, (window?.firstResponder as? NSView)?.isDescendant(of: view) == true { window?.makeFirstResponder(text) }
        view.isHidden = isHidden
    }

    /// What is in the field now, with the files of the chat.
    var written: ChatComposerState {
        let written = text.written
        return ChatComposerState(text: written.text, mentions: written.mentions, attachments: state.composer.attachments)
    }

    private var block: ChatSendBlock? {
        var state = state
        state.composer = written
        if sending != nil { return .answering }
        return state.sendBlock(isMenuOpen: isMenuOpen || session.isOpen)
    }

    private func showSend() {
        let block = block, message = ChatPlainText.line(block?.message ?? "", limit: 300)
        sendButton.isEnabled = block == nil
        sendButton.setAccessibilityHelp(block?.help)
        placeholder.isHidden = (text.string as NSString).length > 0 || text.hasMarkedText()
        guard problem.text != message else { return }
        problem.text = message
        problem.isHidden = message.isEmpty
        problemIcon.isHidden = message.isEmpty
        onResize?()
    }

    // MARK: Writing

    private func textChanged(isText: Bool) {
        if !text.hasMarkedText(), text.window?.firstResponder === text, !isFilling {
            let caret = text.selectedRange(), before = session.query
            // With letters chosen, nothing is being looked for.
            session.update(field: text.string, caret: caret.length == 0 ? caret.location : 0, isTyping: isText)
            if session.query != before {
                onAction?(session.query.map(ChatScreenAction.findMentions) ?? .endMentionSearch)
                onMentions?()
            }
        }
        showSend()
        guard isText else { return }
        onResize?()
        let written = written
        guard !isFilling, written != told else { return }
        told = written
        onAction?(.draftChanged(written))
    }

    private func press(_ key: ChatFieldTextView.Key) -> Bool {
        if session.isOpen {
            switch key {
            case .up, .down:
                session.move(key == .up ? -1 : 1)
                onMentions?()
                return true
            // Inserts the marked one, or only closes the list. It never sends.
            case .confirm, .tab:
                if let row = session.markedRow { insert(row) } else { closeMentions(isDismissal: true) }
                return true
            case .send, .backTab: return true
            }
        }
        switch key {
        case .send: send()
        case .tab: onLeave?(1)
        case .backTab: onLeave?(-1)
        case .confirm, .up, .down: return false
        }
        return true
    }

    func insert(_ row: ChatMentionCandidate) {
        guard let query = session.query else { return }
        closeMentions()
        text.insert(row.mention(at: 0), replacing: query.range)
        window?.makeFirstResponder(text)
    }

    func mark(_ target: ChatMentionChip.Target) {
        session.mark(target)
        onMentions?()
    }

    private func escape() {
        if session.isOpen { closeMentions(isDismissal: true) } else { onEscape?() }
    }

    func closeMentions(isDismissal: Bool = false) {
        guard session.isOpen else { return }
        if isDismissal { session.dismiss() } else { session = ChatMentionSession() }
        onAction?(.endMentionSearch)
        onMentions?()
        showSend()
    }

    private func send() {
        guard block == nil, let version, !text.hasMarkedText() else { return }
        sending = version
        showSend()
        onAction?(.send(written, version: version))
    }

    // MARK: Places

    /// In the order of Tab, after the text.
    var stops: [NSView] {
        var stops: [NSView] = waiting.isHidden ? [] : [waiting.cancel]
        stops += cards.compactMap { $0.removeButton as NSView? }
        stops += [clipButton, modelPill, permissionPill] as [NSView]
        if !ring.isHidden { stops.append(ring) }
        if sendButton.isEnabled { stops.append(sendButton) }
        return stops
    }

    private var textWidth: CGFloat { max(1, bounds.width - Metrics.Chat.Field.leading - Metrics.Chat.Field.trailing) }

    private func filesPlace(_ width: CGFloat) -> (frames: [CGRect], height: CGFloat, shown: CGFloat) {
        typealias A = Metrics.Chat.Attachment
        guard !cards.isEmpty else { return ([], 0, 0) }
        let place = ChatAttachmentFlow.place(cards.map { $0.width(upTo: width) }, height: A.height, in: width, gap: A.spacing)
        let rows = Metrics.Chat.Field.attachmentRows
        // A part of the next row says that there are more.
        let most = A.height * rows + A.spacing * rows + A.padding
        return (place.frames, place.height, min(place.height, most))
    }

    private func problemHeight(_ width: CGFloat) -> CGFloat {
        typealias F = Metrics.Chat.Field
        guard !problem.isHidden else { return 0 }
        return max(F.problemIcon, problem.height(forWidth: width - F.problemIcon - F.problemGap)) + F.problemGap
    }

    private var waitingHeight: CGFloat { waiting.isHidden ? 0 : Metrics.Button.smallHeight + Metrics.Chat.Waiting.gap }

    func height(forWidth width: CGFloat) -> CGFloat {
        typealias F = Metrics.Chat.Field
        let inside = max(1, width - F.leading - F.trailing), files = filesPlace(inside + F.attachmentsOutset).shown
        let above = F.top + waitingHeight + (files > 0 ? files + F.attachmentsGap : 0) + problemHeight(inside)
        let below = F.toolsGap + F.tools + F.bottom
        let least = F.pitch * F.leastLines
        return above + max(least, min(text.height(forWidth: inside), mostHeight - above - below)) + below
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias F = Metrics.Chat.Field
        guard bounds.width > 0 else { return }
        focusOutline.surround(bounds)
        face.frame = bounds
        let width = textWidth
        var y = F.top
        if !waiting.isHidden {
            waiting.frame = CGRect(x: F.leading, y: y, width: width, height: Metrics.Button.smallHeight)
            y += waitingHeight
        }
        let place = filesPlace(width + F.attachmentsOutset)
        if place.shown > 0 {
            filesView.frame = CGRect(x: F.leading - F.attachmentsOutset, y: y, width: width + F.attachmentsOutset, height: place.shown)
            files.frame = CGRect(x: 0, y: 0, width: filesView.frame.width, height: place.height)
            for (card, frame) in zip(cards, place.frames) { card.frame = frame }
            y += place.shown + F.attachmentsGap
        }
        let problemHeight = problemHeight(width)
        if problemHeight > 0 {
            problemIcon.frame = CGRect(x: F.leading, y: y + (F.problemPitch - F.problemIcon) / 2, width: F.problemIcon, height: F.problemIcon)
            let x = F.leading + F.problemIcon + F.problemGap
            problem.frame = CGRect(x: x, y: y, width: width - F.problemIcon - F.problemGap, height: problemHeight - F.problemGap)
            y += problemHeight
        }
        let end = bounds.height - F.bottom - F.tools - F.toolsGap
        scrollView.frame = CGRect(x: F.leading, y: y, width: width, height: max(F.pitch, end - y))
        text.frame.size = CGSize(width: width, height: max(scrollView.frame.height, text.height(forWidth: width)))
        placeholder.place(x: F.leading, midY: y + F.pitch / 2, width: width)
        layoutTools(middle: bounds.height - F.bottom - F.tools / 2)
    }

    private func layoutTools(middle: CGFloat) {
        typealias F = Metrics.Chat.Field
        typealias P = Metrics.Chat.Pill
        let start = F.leading - (F.clip - F.clipIcon) / 2
        clipButton.frame = CGRect(x: start, y: middle - F.clip / 2, width: F.clip, height: F.clip)
        let send = Metrics.Button.send
        sendButton.frame = CGRect(x: bounds.width - F.trailing - send, y: middle - send / 2, width: send, height: send)
        var end = sendButton.frame.minX - F.toolGap
        if !ring.isHidden {
            // What takes the click goes past the place of the ring.
            let side = Metrics.Chat.Ring.side, area = Metrics.Chat.Ring.area
            ring.frame = CGRect(x: end - (side + area) / 2, y: middle - area / 2, width: area, height: area)
            end -= side + F.toolGap
        }
        // The name of the model gives way first, and then the text of the permission. Total access always says its name.
        let x = clipButton.frame.maxX + F.toolGap / 2, room = end - x - F.toolGap
        var permission = permissionPill.naturalWidth
        if room - permission < P.least, state.permission.mode != .full { permission = permissionPill.iconWidth }
        permission = max(0, min(permission, room))
        let model = max(0, min(modelPill.naturalWidth, room - permission))
        modelPill.frame = CGRect(x: x, y: middle - P.height / 2, width: model, height: P.height)
        permissionPill.frame = CGRect(x: end - permission, y: middle - P.height / 2, width: permission, height: P.height)
    }

    /// A click anywhere in the box is for the text.
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(text) }
}

private final class ChatFilesView: NSView {
    override var isFlipped: Bool { true }
}

extension ChatPermissionChoice {
    var icon: ChatIcon {
        switch self {
        case .ask: .lock
        case .edits: .pencil
        case .full: .unlocked
        }
    }
}
