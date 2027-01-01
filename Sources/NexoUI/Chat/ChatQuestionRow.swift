import AppKit

/// A question of the CLI about what it may do. It never takes the keyboard by itself, and nothing is allowed before all of it
/// was on the screen.
final class ChatQuestionRow: ChatRowView {
    private let face: SurfaceView
    private let icon: ChatIconView
    private let title: TextLabel
    private let asker: TextLabel
    private let stopButton: ActionButton
    private let box: SurfaceView
    private let piece: ChatTextPiece
    private lazy var divider: FaceView = FaceView { [unowned self] in
        context.tokens.dialogBorder.ns.setFill()
        divider.bounds.fill()
    }
    private let more: TextLabel
    private let unfoldButton: ActionButton
    private let placeIcon: ChatIconView
    private let place: TextLabel
    private let seeButton: ActionButton
    private let note: TextLabel
    private var answers: [(option: ChatQuestion.Option, button: ActionButton)] = []
    private let ending: ChatTextPiece
    private var request: ChatQuestion?
    /// The question as it came, before an answer.
    private var given: ChatQuestion?
    private var reading = ChatQuestionReading()
    private var visible: ClosedRange<CGFloat>?
    /// Something is over the conversation.
    private var isObscured = false
    /// Another height, without another state.
    var onResize: (() -> Void)?
    /// Goes to a part of this row.
    var onReveal: ((CGRect) -> Void)?

    override init(_ context: ChatContext) {
        typealias R = Metrics.Chat.Request
        let theme = context.theme, tokens = context.tokens
        face = SurfaceView(.frame, radius: R.radius, theme: theme)
        icon = ChatIconView(.warning, color: tokens.warning.ns)
        title = TextLabel(font: Fonts.strongControl, color: tokens.text.ns, lines: 3)
        asker = TextLabel(font: Fonts.secondaryText, color: tokens.secondary.ns)
        stopButton = ActionButton("Parar", style: .notice, theme: theme)
        box = SurfaceView(.field, radius: R.boxRadius, theme: theme)
        piece = ChatTextPiece(clipboard: context.clipboard)
        more = TextLabel(font: Fonts.caption, color: tokens.secondary.ns, lines: 2)
        unfoldButton = ActionButton("Mostrar tudo", style: .notice, theme: theme)
        placeIcon = ChatIconView(.folder, color: tokens.secondary.ns)
        place = TextLabel(font: Fonts.caption, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        seeButton = ActionButton("Ver pedido", style: .notice, theme: theme)
        note = TextLabel(font: Fonts.caption, color: tokens.secondary.ns, lines: 4)
        ending = ChatTextPiece(clipboard: context.clipboard)
        super.init(context)
        title.linePitch = R.titlePitch
        note.linePitch = R.notePitch
        more.linePitch = R.notePitch
        for button in [stopButton, unfoldButton, seeButton] { button.takesKeyboard = true }
        let parts = [
            face, icon, title, asker, stopButton, box, piece, divider, more, unfoldButton, placeIcon, place, seeButton, note, ending,
        ]
        for view in parts { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        stopButton.onClick = { [weak self] in self?.stop() }
        unfoldButton.onClick = { [weak self] in self?.unfold() }
        seeButton.onClick = { [weak self] in self?.see() }
    }

    override func canShow(_ content: ChatRow.Content) -> Bool { if case .item(.request) = content { true } else { false } }

    var isOpen: Bool { request?.isOpen == true }

    /// Refusing first, or what is needed before that.
    override var stops: [NSView] {
        guard request?.state == .waiting else { return [] }
        let rest: [NSView] = answers.map(\.button).filter(\.isEnabled)
        var stops: [NSView] = seeButton.isHidden ? [] : [seeButton]
        stops.append(contentsOf: rest.prefix(1))
        // With a long one still folded, refusing comes first and opening it comes next.
        if !unfoldButton.isHidden { stops.append(unfoldButton) }
        stops.append(contentsOf: rest.dropFirst())
        stops.append(stopButton)
        return stops
    }

    // MARK: Showing

    override func show(_ content: ChatRow.Content) {
        guard case .item(.request(let new)) = content else { return }
        // Something else in the conversation changed, and the answer that was given is still on its way.
        let request = new == given ? self.request ?? new : new
        given = new
        if request.id != self.request?.id || request.lines != self.request?.lines {
            reading = ChatQuestionReading()
            // Of the other one. Nothing of this one was on the screen yet.
            visible = nil
        }
        self.request = request
        let tokens = context.tokens, theme = context.theme, isOpen = request.isOpen
        for button in [stopButton, unfoldButton, seeButton] { button.apply(theme) }
        for surface in [face, box] { surface.theme = theme }
        icon.color = (isOpen ? tokens.warning : tokens.secondary).ns
        title.color = tokens.text.ns
        title.text = request.title
        setAccessibilityLabel(request.title)
        asker.color = tokens.secondary.ns
        let name = request.asker.map { ChatPlainText.line($0, limit: 120) } ?? ""
        asker.text = name.isEmpty ? "" : "Subagente: \(name)"
        for label in [more, place, note] { label.color = tokens.secondary.ns }
        placeIcon.color = tokens.secondary.ns
        placeIcon.icon = request.isOutsideProject ? .warning : request.kind == .internet ? .globe : .folder
        place.text = request.placeText ?? ""
        note.text = request.note ?? ""
        showLines(request)
        showAnswers(request)
        showEnding(request)
        showState()
    }

    private func showLines(_ request: ChatQuestion) {
        let tokens = context.tokens, text = NSMutableAttributedString()
        for (index, line) in request.lines.enumerated() {
            let color = switch line {
            case .text: tokens.text
            case .added: tokens.success
            case .removed: tokens.error
            }
            text.append(ChatStyle.text(
                line.shown + (index == request.lines.count - 1 ? "" : "\n"), font: Fonts.chatCode, color: color.ns,
                pitch: Metrics.Chat.Request.pitch, byLetter: true
            ))
        }
        piece.text = text
        piece.view.selectedTextAttributes = [.backgroundColor: tokens.terminalSelection.ns]
        piece.view.setAccessibilityLabel("Pedido")
    }

    private func showAnswers(_ request: ChatQuestion) {
        if answers.map(\.option) != request.options {
            answers.forEach { $0.button.removeFromSuperview() }
            answers = request.options.map { option in
                let button = ActionButton(
                    option.title, icon: nil, style: option.kind == .allowOnce ? .primary : .notice, theme: context.theme
                )
                button.takesKeyboard = true
                // The click that brings the window to the front answers nothing, and neither does the second one of two.
                button.needsOwnClick = option.kind.allows
                button.onClick = { [weak self] in self?.answer(option) }
                addSubview(button)
                return (option, button)
            }
        }
        answers.forEach { $0.button.apply(context.theme) }
    }

    private func showEnding(_ request: ChatQuestion) {
        guard let end = request.ending else { return ending.text = NSAttributedString() }
        let tokens = context.tokens, pitch = Metrics.Chat.Request.titlePitch, text = NSMutableAttributedString()
        text.append(ChatStyle.text(end.text, font: Fonts.chatActivity, color: tokens.secondary.ns, pitch: pitch))
        if let subject = end.subject {
            text.append(ChatStyle.text(subject, font: Fonts.chatActivityStrong, color: tokens.text.ns, pitch: pitch))
        }
        if let detail = end.detail {
            text.append(ChatStyle.text(
                (end.subject == nil ? "\n" : " ") + detail, font: Fonts.chatActivity, color: tokens.secondary.ns, pitch: pitch
            ))
        }
        ending.text = text
    }

    private var canAllow: Bool {
        guard let request, request.state == .waiting, request.canBeAllowed, !isObscured, window != nil else { return false }
        return reading.canAllow(visible, height: box.frame.height, lines: piece.lineCount(forWidth: textWidth(bounds.width)))
    }

    private func answer(_ option: ChatQuestion.Option) {
        guard let request, request.state == .waiting, request.options.contains(option), !option.kind.allows || canAllow
        else { return }
        guard option.kind != .stop else { return stop() }
        // One answer for each question. The next state says what became of it.
        self.request?.state = .sending
        showState()
        onAction?(.answer(request: request.id, option: option.id))
    }

    private func stop() {
        guard request?.state == .waiting else { return }
        request?.state = .stopping
        showState()
        onAction?(.stop)
    }

    /// What can be done now, with everything in the place that it has.
    private func showState() {
        guard let request else { return }
        let isOpen = request.isOpen, canAllow = canAllow, isWaiting = request.state == .waiting
        let isFolded = isFolded(bounds.width)
        for view in [face, icon, title, box, piece, stopButton] as [NSView] { view.isHidden = !isOpen }
        ending.isHidden = isOpen
        asker.isHidden = !isOpen || asker.text.isEmpty
        note.isHidden = !isOpen || note.text.isEmpty
        divider.isHidden = !isOpen || !isFolded
        more.isHidden = divider.isHidden
        unfoldButton.isHidden = divider.isHidden
        stopButton.isEnabled = isWaiting
        // In the place of the folder, what is being done with the answer.
        let status = request.state == .sending ? "Enviando resposta…" : request.state == .stopping ? "Parando…" : nil
        place.text = status ?? request.placeText ?? ""
        place.color = (status == nil ? context.tokens.secondary : context.tokens.progress).ns
        place.isHidden = !isOpen || place.text.isEmpty
        placeIcon.isHidden = place.isHidden || status != nil
        // It is there while the question is cut, for the ones that allow to have a way to work.
        seeButton.isHidden = !isWaiting || !request.canBeAllowed || isFolded || canAllow || isObscured || visible == nil && window == nil
        for (option, button) in answers {
            button.isHidden = !isOpen
            button.isEnabled = isWaiting && (!option.kind.allows || canAllow)
            button.setAccessibilityHelp(isWaiting && option.kind.allows && !canAllow ? "Veja o pedido inteiro para poder permitir" : nil)
        }
        needsLayout = true
    }

    private func isFolded(_ width: CGFloat) -> Bool {
        guard width > 0 else { return false }
        return reading.isFolded(lines: piece.lineCount(forWidth: textWidth(width)))
    }

    private func unfold() {
        reading.unfold()
        let hadKeyboard = window?.firstResponder === unfoldButton
        showState()
        onResize?()
        // The button is gone, and refusing is the first thing that is left.
        if hadKeyboard, let first = stops.first { window?.makeFirstResponder(first) }
    }

    private func see() {
        guard bounds.height > 0 else { return }
        let hadKeyboard = window?.firstResponder === seeButton
        // From the top, which is where one that is longer than the window has to be read from.
        onReveal?(CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height))
        if hadKeyboard, seeButton.isHidden, let first = stops.first { window?.makeFirstResponder(first) }
    }

    override func visibleChanged(_ visible: CGRect, isObscured: Bool) {
        guard isOpen else { return }
        // It may have just been made, or have other lines, and what counts is the place that the box has now.
        layoutSubtreeIfNeeded()
        guard !box.frame.isEmpty else { return }
        let area = visible.intersection(box.frame)
        let shown: ClosedRange<CGFloat>? = area.isEmpty ? nil : (area.minY - box.frame.minY)...(area.maxY - box.frame.minY)
        guard shown != self.visible || isObscured != self.isObscured else { return }
        self.visible = shown
        self.isObscured = isObscured
        if !isObscured { reading.show(shown, height: box.frame.height) }
        let could = answers.map(\.button.isEnabled), hadButton = !seeButton.isHidden
        showState()
        if could != answers.map(\.button.isEnabled) || hadButton == seeButton.isHidden { layoutSubtreeIfNeeded() }
    }

    // MARK: Places

    private func textWidth(_ width: CGFloat) -> CGFloat {
        typealias R = Metrics.Chat.Request
        return max(1, width - R.leading * 2 - R.boxX * 2)
    }

    private struct Places {
        var title: CGRect = .zero, asker: CGRect = .zero, box: CGRect = .zero
        var text: CGFloat = 0
        /// Around the middle of the answers, and of what is beside them.
        var answersY: CGFloat = 0, placeY: CGFloat = 0
        /// Rows of buttons, from the top.
        var rows: [[ActionButton]] = []
        var note: CGRect = .zero
        var height: CGFloat = 0
    }

    /// The buttons at the end, with "Ver pedido" before them.
    private var footer: [ActionButton] { (seeButton.isHidden ? [] : [seeButton]) + answers.map(\.button) }

    private func measure(_ width: CGFloat) -> Places {
        typealias R = Metrics.Chat.Request
        var places = Places()
        guard isOpen else {
            places.height = max(Metrics.Chat.Activity.height, ending.height(forWidth: width))
            return places
        }
        let inside = width - R.leading * 2, textX = R.leading + R.icon + R.iconGap
        let titleWidth = max(1, width - textX - R.leading - stopButton.smallWidth - R.iconGap)
        let titleHeight = title.height(forWidth: titleWidth)
        places.title = CGRect(x: textX, y: R.top + max(0, (R.header - titleHeight) / 2), width: titleWidth, height: titleHeight)
        var y = max(R.top + R.header, places.title.maxY)
        if !asker.isHidden {
            places.asker = CGRect(x: textX, y: y, width: max(1, width - textX - R.leading), height: asker.lineHeight)
            y = places.asker.maxY
        }
        y += R.boxGap
        let isFolded = isFolded(width)
        places.text = isFolded
            ? CGFloat(ChatQuestionReading.foldedLines) * R.pitch : piece.height(forWidth: textWidth(width))
        places.box = CGRect(
            x: R.leading, y: y, width: inside, height: R.boxY * 2 + places.text + (isFolded ? R.moreRow : 0)
        )
        y = places.box.maxY + R.footerGap
        // Beside the folder when they fit, below it when they do not, and one under the other when not even that.
        let button = Metrics.Button.smallHeight, all = NexoUI.width(of: footer, gap: R.buttonGap)
        let label = place.isHidden ? 0 : (placeIcon.isHidden ? 0 : R.placeIcon + R.placeGap) + place.naturalWidth + R.iconGap
        places.placeY = y + button / 2
        if !place.isHidden, label + all > inside { y += place.lineHeight + R.rowGap }
        if !place.isHidden, label + all > inside { places.placeY = y - R.rowGap - place.lineHeight / 2 }
        var row: [ActionButton] = []
        for item in footer {
            if !row.isEmpty, NexoUI.width(of: row + [item], gap: R.buttonGap) > inside {
                places.rows.append(row)
                row = []
            }
            row.append(item)
        }
        if !row.isEmpty { places.rows.append(row) }
        places.answersY = y + button / 2
        y += CGFloat(max(1, places.rows.count)) * (button + R.rowGap) - R.rowGap
        if !note.isHidden {
            places.note = CGRect(x: R.leading, y: y + R.note, width: inside, height: note.height(forWidth: inside))
            y = places.note.maxY
        }
        places.height = y + R.bottom
        return places
    }

    override func height(forWidth width: CGFloat) -> CGFloat {
        // What is folded depends on the width, and this one may be new.
        if width != bounds.width { showFold(width) }
        let height = measure(width).height
        guard seeButton.isHidden, request?.state == .waiting, request?.canBeAllowed == true else { return height }
        // Room for "Ver pedido", which comes and goes as the conversation scrolls.
        seeButton.isHidden = false
        defer { seeButton.isHidden = true }
        return max(height, measure(width).height)
    }

    private func showFold(_ width: CGFloat) {
        guard isOpen else { return }
        let isFolded = isFolded(width)
        for view in [divider, more, unfoldButton] as [NSView] { view.isHidden = !isFolded }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let isNew = newSize.width != frame.width
        super.setFrameSize(newSize)
        guard isNew else { return }
        // Other lines, which were not read.
        reading.reset()
        visible = nil
        showState()
    }

    override func layout() {
        super.layout()
        typealias R = Metrics.Chat.Request
        guard isOpen else {
            ending.frame = bounds
            return
        }
        let places = measure(bounds.width)
        face.frame = CGRect(x: 0, y: 0, width: bounds.width, height: places.height)
        icon.frame = CGRect(x: R.leading, y: R.top + (R.header - R.icon) / 2, width: R.icon, height: R.icon)
        title.frame = places.title
        asker.frame = places.asker
        stopButton.frame = CGRect(
            x: bounds.width - R.leading - stopButton.smallWidth, y: R.top + (R.header - Metrics.Button.smallHeight) / 2,
            width: stopButton.smallWidth, height: Metrics.Button.smallHeight
        )
        box.frame = places.box
        piece.frame = CGRect(
            x: places.box.minX + R.boxX, y: places.box.minY + R.boxY, width: textWidth(bounds.width), height: places.text
        )
        layoutFold(places)
        let isPlaced = !placeIcon.isHidden
        placeIcon.frame = CGRect(x: R.leading, y: places.placeY - R.placeIcon / 2, width: R.placeIcon, height: R.placeIcon)
        let placeX = R.leading + (isPlaced ? R.placeIcon + R.placeGap : 0)
        place.place(x: placeX, midY: places.placeY, width: min(place.naturalWidth, max(0, bounds.width - R.leading - placeX)))
        for (index, row) in places.rows.enumerated() {
            let middle = places.answersY + CGFloat(index) * (Metrics.Button.smallHeight + R.rowGap)
            _ = placeAtEnd(row, right: bounds.width - R.leading, midY: middle, gap: R.buttonGap)
        }
        note.frame = places.note
    }

    private func layoutFold(_ places: Places) {
        typealias R = Metrics.Chat.Request
        guard !divider.isHidden else { return }
        let hidden = piece.lineCount(forWidth: textWidth(bounds.width)) - ChatQuestionReading.foldedLines
        more.text = "Mais \(ChatTexts.count(hidden, "linha", "linhas")). Veja tudo para poder permitir."
        let top = places.box.maxY - R.moreRow
        divider.frame = CGRect(x: places.box.minX, y: top, width: places.box.width, height: R.line)
        let button = unfoldButton.smallWidth, middle = top + R.moreRow / 2
        unfoldButton.frame = CGRect(
            x: places.box.maxX - R.iconGap - button, y: middle - Metrics.Button.smallHeight / 2, width: button,
            height: Metrics.Button.smallHeight
        )
        let width = max(1, unfoldButton.frame.minX - R.iconGap - places.box.minX - R.boxX), height = more.height(forWidth: width)
        more.frame = CGRect(x: places.box.minX + R.boxX, y: middle - height / 2, width: width, height: height)
    }
}
