import AppKit

/// What the person sent: the files above, and the text in blue at the right.
final class ChatPersonRow: ChatRowView {
    private lazy var bubble = FaceView { [unowned self] in drawBubble() }
    private let piece: ChatTextPiece
    private let note: TextLabel
    private let focusOutline: FocusOutline
    private var copyButton: ActionButton?
    private var cards: [ChatAttachmentView] = []
    private var message = ChatPersonMessage(text: "")
    /// The keyboard came to this message, or left it. The list shows the button to edit it.
    /// It says which, for the window only knows after this one answered.
    var onFocusChange: ((Bool) -> Void)?

    override init(_ context: ChatContext) {
        piece = ChatTextPiece(clipboard: context.clipboard)
        note = TextLabel(font: Fonts.caption, color: context.tokens.secondary.ns)
        focusOutline = FocusOutline(
            color: context.tokens.accent.ns, radius: Metrics.Chat.Bubble.radius, gap: Metrics.Button.ringGap
        )
        super.init(context)
        focusOutline.isHidden = true
        for view in [focusOutline, bubble, piece, note] { addSubview(view) }
        piece.setSelection(ChatLook.bubbleSelection.ns)
        piece.view.setAccessibilityLabel("Você")
        piece.view.onMention = { [weak self] mention in self?.onAction?(.openMention(mention.target)) }
    }

    private func drawBubble() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ChatLook.bubble.draw(in: bubble.bounds, radius: Metrics.Chat.Bubble.radius, context: context)
    }

    /// The conversation can go back to before this message now.
    var canEdit: Bool { message.canGoBack && context.isIdle }
    var bubbleFrame: CGRect { bubble.isHidden ? cards.last?.frame ?? bounds : bubble.frame }
    override var stops: [NSView] {
        var stops: [NSView] = cards.filter(\.acceptsFirstResponder)
        if let copyButton { stops.append(copyButton) }
        if canEdit { stops.append(self) }
        return stops
    }

    override func canShow(_ content: ChatRow.Content) -> Bool { if case .item(.person) = content { true } else { false } }

    override func show(_ content: ChatRow.Content) {
        guard case .item(.person(let message)) = content else { return }
        if message.attachments != self.message.attachments || cards.isEmpty {
            cards.forEach { $0.removeFromSuperview() }
            cards = message.attachments.map { attachment in
                let card = ChatAttachmentView(attachment, canRemove: false, theme: context.theme)
                card.onClick = { [weak self] in
                    guard let self else { return }
                    onAction?(.openAttachment(item: item, attachment: attachment.id))
                }
                addSubview(card)
                return card
            }
        }
        self.message = message
        cards.forEach { $0.apply(context.theme) }
        focusOutline.color = context.tokens.accent.ns
        let shown = ChatRows.bubble(message), layout = context.layout
        let pitch = ChatStyle.pitch(layout.textPitch, hasMentions: !shown.mentions.isEmpty)
        let text = ChatChip.text(
            shown.text, mentions: shown.mentions,
            attributes: ChatStyle.attributes(font: Fonts.chatText(layout), color: ChatLook.bubbleText.ns, pitch: pitch),
            style: .init(theme: context.theme, font: Fonts.chatChip(layout), pitch: pitch, place: .bubble)
        )
        piece.text = text
        let isEmpty = message.text.isEmpty && message.mentions.isEmpty
        bubble.isHidden = isEmpty
        piece.isHidden = isEmpty
        note.color = context.tokens.secondary.ns
        note.text = shown.isCut ? "Só o começo aparece aqui." : message.delivery == .sending ? "Enviando…" : ""
        note.isHidden = note.text.isEmpty
        setCopy(shown.isCut)
        showAccessibility()
    }

    /// With something to do, VoiceOver stops on the message itself. Without it, only on what is inside.
    private func showAccessibility() {
        setAccessibilityElement(canEdit)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Sua mensagem")
        setAccessibilityCustomActions(canEdit ? [
            NSAccessibilityCustomAction(name: ChatTexts.editFromHere, target: self, selector: #selector(editFromHere)),
        ] : [])
    }

    override func accessibilityPerformPress() -> Bool { editFromHere() }

    @objc @discardableResult private func editFromHere() -> Bool {
        guard canEdit else { return false }
        onAction?(.editFrom(item: item))
        return true
    }

    private func setCopy(_ isShown: Bool) {
        if isShown, copyButton == nil {
            let button = ActionButton("Copiar tudo", style: .notice, theme: context.theme)
            button.takesKeyboard = true
            button.onClick = { [weak self] in
                guard let self else { return }
                context.clipboard.text = message.text
            }
            addSubview(button)
            copyButton = button
        } else if !isShown {
            copyButton?.removeFromSuperview()
            copyButton = nil
        }
        copyButton?.apply(context.theme)
    }

    private struct Places {
        var cards: [CGRect]
        var bubble: CGRect
        var height: CGFloat
    }

    private func measure(_ width: CGFloat) -> Places {
        typealias B = Metrics.Chat.Bubble
        typealias A = Metrics.Chat.Attachment
        let cards = ChatAttachmentFlow.placeAtEnd(self.cards.map { $0.width(upTo: width) }, height: A.height, in: width, gap: A.spacing)
        var bubble = CGRect(x: 0, y: cards.height > 0 ? cards.height + B.gap : 0, width: 0, height: 0)
        if !piece.isHidden {
            let room = (width * B.share).rounded(.down) - B.paddingX * 2
            // A little more, so that the letters do not break again at the width they asked for.
            let text = min(room, piece.usedWidth(forWidth: room) + 1)
            bubble.size = CGSize(width: text + B.paddingX * 2, height: piece.height(forWidth: text) + B.paddingY * 2)
            bubble.origin.x = width - bubble.width
        } else if cards.height > 0 {
            bubble.origin.y = cards.height
        }
        var height = bubble.maxY
        if copyButton != nil {
            height += B.noteGap + Metrics.Button.smallHeight
        } else if !note.isHidden {
            height += B.noteGap + note.lineHeight
        }
        return Places(cards: cards.frames, bubble: bubble, height: height)
    }

    override func height(forWidth width: CGFloat) -> CGFloat { measure(width).height }

    override func layout() {
        super.layout()
        typealias B = Metrics.Chat.Bubble
        let places = measure(bounds.width)
        for (card, frame) in zip(cards, places.cards) { card.frame = frame }
        bubble.frame = places.bubble
        piece.frame = places.bubble.insetBy(dx: B.paddingX, dy: B.paddingY)
        focusOutline.surround(places.bubble)
        var end = bounds.width
        let height = copyButton == nil ? note.lineHeight : Metrics.Button.smallHeight
        let middle = places.bubble.maxY + B.noteGap + height / 2
        if let copyButton {
            end = placeAtEnd([copyButton], right: end, midY: middle, gap: 0) - B.gap
        }
        note.place(x: max(0, end - note.naturalWidth), midY: middle, width: min(end, note.naturalWidth))
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { canEdit }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        onFocusChange?(true)
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        onFocusChange?(false)
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let isPress = [" ", "\r", "\u{03}"].contains(event.charactersIgnoringModifiers)
        guard isPress, canEdit, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
            return super.keyDown(with: event)
        }
        if !event.isARepeat { editFromHere() }
    }
}
