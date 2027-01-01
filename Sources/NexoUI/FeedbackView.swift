import AppKit
import NexoFeedback

/// What the form of a feedback shows.
struct FeedbackState {
    enum Phase { case editing, sending, sent }

    var phase = Phase.editing
    /// With the picture of `print`.
    var draft = FeedbackDraft()
    var print: PreparedPrint?
    var printProblem: PrintProblem?
    /// Why the last attempt did not go.
    var failure: FeedbackError?
    /// A picture is being looked at, and may still get in.
    var isReadingPrint = false
    var origin = FeedbackOrigin(appVersion: "", appBuild: "", macOSVersion: "")

    var canSend: Bool { phase == .editing && draft.canBeSent && !isReadingPrint }
}

/// Asks what happened, and says all that is sent. It only shows and reports: `FeedbackFlow` decides.
final class FeedbackView: WorktreeCardView {
    enum Action {
        /// The X, Esc and "Cancelar", which on the way only stop waiting.
        case close
        case send, another
        case title(String), description(String)
        case capture, choose, removePrint, dismissProblem
        case take(IncomingPrint)
    }

    let dismissButton: RoundCloseButton
    let titleField: FormField
    let descriptionField: DescriptionField
    let printArea: FeedbackPrintArea
    let info: FeedbackInfoView
    let band: FeedbackBand
    let sendingMark: SendingMark
    let sentCard: FeedbackSentCard
    let dropCard: FeedbackDropCard
    let previewCard: FeedbackPreviewCard
    let titleCount: TextLabel
    let descriptionCount: TextLabel
    let scrollView = NSScrollView()
    let topFade: FadeEdgeView
    let bottomFade: FadeEdgeView
    /// The picture that is on the clipboard, if any. While the person types, what also has a text is for the text.
    var pictureOnClipboard: @MainActor (_ isTyping: Bool) -> IncomingPrint? = { _ in nil }
    private let content = FlippedView()
    private let labels: [RunsLabel]
    private let clipboard: any Clipboard
    private let onAction: (Action) -> Void
    private(set) var state = FeedbackState()
    private(set) var isPreviewing = false
    private(set) var isDragging = false
    /// What had the keyboard before something covered the form.
    private weak var coveredStop: NSView?

    init(theme: Theme, clipboard: any Clipboard, onAction: @escaping (Action) -> Void) {
        let tokens = Tokens.of(theme)
        self.clipboard = clipboard
        self.onAction = onAction
        dismissButton = RoundCloseButton(icon: Metrics.Modal.close, label: "Fechar", theme: theme)
        titleField = FormField(label: "Título, opcional", placeholder: "Resumo curto", font: Fonts.feedbackText, theme: theme)
        descriptionField = DescriptionField(theme: theme)
        printArea = FeedbackPrintArea(theme: theme)
        info = FeedbackInfoView(theme: theme)
        band = FeedbackBand(theme: theme)
        sendingMark = SendingMark(theme: theme)
        sentCard = FeedbackSentCard(theme: theme)
        dropCard = FeedbackDropCard(theme: theme)
        previewCard = FeedbackPreviewCard(theme: theme)
        titleCount = TextLabel(font: Fonts.feedbackOptional, color: tokens.secondary.ns)
        descriptionCount = TextLabel(font: Fonts.feedbackOptional, color: tokens.secondary.ns)
        topFade = FadeEdgeView(edge: .top, theme: theme)
        bottomFade = FadeEdgeView(edge: .bottom, theme: theme)
        labels = [RunsLabel(), RunsLabel(), RunsLabel()]
        super.init(title: "Enviar feedback", back: "Cancelar", confirm: "Enviar feedback", theme: theme) { onAction(.close) }
        // The one here takes the keyboard.
        closeButton.isHidden = true
        for view in [scrollView, info, band, sendingMark, dismissButton] { card.addSubview(view) }
        prepareScroll()
        for label in labels {
            content.addSubview(label)
            // The field already has this name.
            label.setAccessibilityElement(false)
        }
        for view in [titleCount, titleField, descriptionCount, descriptionField, printArea] { content.addSubview(view) }
        for view in [sentCard, dropCard, previewCard] { addSubview(view) }
        descriptionField.textView.clipboard = clipboard
        connect()
        registerForDraggedTypes(IncomingPrint.dragTypes)
        showColors()
        showCards()
    }

    private func prepareScroll() {
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = content
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        for fade in [topFade, bottomFade] { scrollView.addSubview(fade, positioned: .above, relativeTo: clip) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateFades), name: NSView.boundsDidChangeNotification, object: clip
        )
    }

    private func connect() {
        let onAction = onAction
        dismissButton.onClick = { onAction(.close) }
        confirmButton.onClick = { onAction(.send) }
        titleField.onChange = { onAction(.title($0)) }
        titleField.onConfirm = { [weak self] in self?.focusDescription() }
        titleField.onCancel = { onAction(.close) }
        titleField.onTab = { [weak self] in self?.moveFocus(by: $0) }
        let text = descriptionField.textView
        text.onWrite = { [weak self] in
            onAction(.description($0))
            self?.descriptionField.show($0)
        }
        text.onTab = { [weak self] in self?.moveFocus(by: $0) }
        text.onCancel = { onAction(.close) }
        text.takesPicture = { [weak self] in self?.pastePicture() ?? false }
        printArea.captureButton.onClick = { onAction(.capture) }
        printArea.captureAgainButton.onClick = { onAction(.capture) }
        for button in [printArea.chooseButton, printArea.chooseAgainButton] { button.onClick = { onAction(.choose) } }
        printArea.removeButton.onClick = { onAction(.removePrint) }
        printArea.dismissButton.onClick = { onAction(.dismissProblem) }
        printArea.seeButton.onClick = { [weak self] in self?.setPreview(true) }
        for button in [previewCard.closeButton, previewCard.backButton] as [Clickable] {
            button.onClick = { [weak self] in self?.setPreview(false) }
        }
        previewCard.removeButton.onClick = { [weak self] in
            self?.setPreview(false)
            onAction(.removePrint)
        }
        sentCard.closeButton.onClick = { onAction(.close) }
        sentCard.againButton.onClick = { onAction(.another) }
    }

    // MARK: State

    func show(_ state: FeedbackState) {
        let before = self.state.phase
        self.state = state
        let isLocked = state.phase != .editing
        // A field that is locked with the keyboard in it would keep it.
        if isLocked, before == .editing { window?.makeFirstResponder(nil) }
        titleField.isLocked = isLocked
        descriptionField.isLocked = isLocked
        titleField.text = state.draft.title
        descriptionField.show(state.draft.description)
        printArea.show(state.print, problem: state.printProblem, isLocked: isLocked)
        previewCard.show(state.print)
        info.show(state.origin, hasPrint: state.print != nil, isSending: isLocked)
        band.isHidden = state.failure == nil
        if let failure = state.failure { show(failure) }
        let confirm = state.failure == nil ? "Enviar feedback" : "Tentar de novo"
        confirmButton.label.text = confirm
        confirmButton.setAccessibilityLabel(confirm)
        confirmButton.isHidden = state.phase == .sending
        sendingMark.isHidden = !confirmButton.isHidden
        showCounts()
        if state.print == nil || isLocked { isPreviewing = false }
        if isLocked { isDragging = false }
        showCards()
        setConfirm(isEnabled: state.canSend)
        needsLayout = true
        if before != state.phase { takeKeyboard() } else { keepKeyboard() }
    }

    private func show(_ failure: FeedbackError) {
        let text = FeedbackTexts.failure(failure)
        let (tone, icon): (FeedbackBand.Tone, DeskIcon) = switch failure {
        case .offline: (.warning, .offline)
        case .rateLimited: (.warning, .warning)
        case .serverError, .notConfigured, .cancelled: (.error, .failed)
        }
        band.show(tone, icon: icon, strong: text.strong, rest: text.rest)
    }

    private func showCounts() {
        typealias F = Metrics.Feedback
        let counts = [
            (titleCount, state.draft.titleRoom, FeedbackDraft.maxTitle, F.titleWarning),
            (descriptionCount, state.draft.descriptionRoom, FeedbackDraft.maxDescription, F.descriptionWarning),
        ]
        for (label, room, limit, warning) in counts {
            label.text = FeedbackTexts.count(room, of: limit, from: warning) ?? ""
            label.isHidden = label.text.isEmpty
            label.color = (room < 0 ? tokens.error : tokens.secondary).ns
        }
    }

    /// Only one of them at a time.
    private func showCards() {
        let isSent = state.phase == .sent
        sentCard.isHidden = !isSent
        dropCard.isHidden = isSent || !isDragging
        previewCard.isHidden = isSent || isDragging || !isPreviewing
        card.isHidden = isSent || isDragging || isPreviewing
        setAccessibilityLabel(isSent ? sentCard.title.text : isPreviewing ? "Prévia do print" : title.text)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        dismissButton.apply(theme)
        titleField.apply(theme)
        descriptionField.apply(theme)
        printArea.apply(theme)
        info.apply(theme)
        band.apply(theme)
        sendingMark.apply(theme)
        sentCard.apply(theme)
        dropCard.apply(theme)
        previewCard.apply(theme)
        topFade.apply(theme)
        bottomFade.apply(theme)
        showColors()
        showCounts()
    }

    private func showColors() {
        let optional = " (opcional)"
        for (label, text) in zip(labels, [("Título", optional), ("Descrição", ""), ("Print", optional)]) {
            label.pitch = Metrics.Feedback.detailLine
            label.runs = [
                .init(text: text.0, font: Fonts.feedbackLabel, color: tokens.secondary),
                .init(text: text.1, font: Fonts.feedbackOptional, color: tokens.secondary),
            ]
        }
    }

    // MARK: Covering the form

    /// The form gives its place to something else, or has it back, and the keyboard with it.
    private func setCover(returningTo stop: NSView? = nil, _ change: () -> Void) {
        let wasCovered = card.isHidden
        if !wasCovered { coveredStop = stop ?? stops.first(where: hasKeyboard) }
        change()
        showCards()
        needsLayout = true
        guard wasCovered != card.isHidden else { return }
        if card.isHidden { takeKeyboard() } else { giveKeyboardBack() }
    }

    private func giveKeyboardBack() {
        defer { coveredStop = nil }
        guard let coveredStop, stops.contains(where: { $0 === coveredStop }), coveredStop.acceptsFirstResponder else {
            return takeKeyboard()
        }
        window?.makeFirstResponder(coveredStop)
        (coveredStop as? NSTextField)?.goToEnd()
    }

    func setPreview(_ isShown: Bool) {
        guard isShown != isPreviewing, !isShown || state.print != nil else { return }
        setCover(returningTo: isShown ? printArea.seeButton : nil) { isPreviewing = isShown }
    }

    func setDragging(_ isOver: Bool) {
        guard isOver != isDragging, !isOver || state.phase == .editing else { return }
        setCover { isDragging = isOver }
    }

    /// Out of the way of a picture of the window, and only for that long.
    func hidden<Value>(during work: () -> Value) -> Value {
        coveredStop = stops.first(where: hasKeyboard)
        isHidden = true
        // Whoever AppKit would choose now is behind this.
        window?.makeFirstResponder(nil)
        defer {
            isHidden = false
            giveKeyboardBack()
        }
        return work()
    }

    // MARK: Layout

    private typealias F = Metrics.Feedback

    /// The regular one, or the compact one in a window without room for it.
    override var measures: Metrics.Modal { isCompact ? .compact : .regular }

    /// Found at the start of each layout, by looking at the regular one.
    private var isCompact = false

    private var needsCompact: Bool {
        guard bounds.height >= Metrics.Modal.lowWindow else { return true }
        let margin = Metrics.Modal.regular.windowMargin
        return bounds.height - max(cardTop(width: F.regular.width), margin) - margin < wholeHeight(.regular)
    }

    private var form: Metrics.Feedback { isCompact ? .compact : .regular }

    private func fieldsHeight(_ form: Metrics.Feedback) -> CGFloat {
        let labels = (F.detailLine + form.labelGap) * CGFloat(self.labels.count)
        let print = printArea.height(forWidth: form.width - form.marginX * 2)
        return labels + form.titleField + form.description + print + form.sectionGap * 2
    }

    private func endHeight(_ form: Metrics.Feedback) -> CGFloat {
        let width = form.width - form.marginX * 2
        let warning = band.isHidden ? 0 : form.bandGap + band.height(forWidth: width)
        return form.infoGap + info.height(forWidth: width) + warning + form.buttonsTop + form.button + form.marginY
    }

    private func headerHeight(_ form: Metrics.Feedback) -> CGFloat {
        let measures: Metrics.Modal = form == .compact ? .compact : .regular
        return form.marginY + measures.titleHeight + form.titleGap
    }

    /// Of the card, with everything in sight. The one of the design has some room to spare.
    private func wholeHeight(_ form: Metrics.Feedback) -> CGFloat {
        info.show(form)
        band.show(form)
        printArea.show(form)
        let natural = headerHeight(form) + fieldsHeight(form) + endHeight(form)
        guard form == .regular else { return max(F.compactHeight, natural.rounded(.up)) }
        let designed = (state.print == nil ? F.emptyHeight : F.attachedHeight) + (band.isHidden ? 0 : F.bandHeight)
        return max(designed, natural.rounded(.up))
    }

    override func layout() {
        super.layout()
        for view in [sentCard, dropCard, previewCard] { view.frame = bounds }
        isCompact = needsCompact
        placeForm(form)
        let shown = [sentCard.card, dropCard.card, previewCard.card, card].first { $0.superview?.isHidden == false && !$0.isHidden }
        subviews.filter { !$0.isHidden && $0 !== card }.forEach { $0.layoutSubtreeIfNeeded() }
        if let shown { arrive(shown) }
    }

    private func placeForm(_ form: Metrics.Feedback) {
        let measures = measures
        let whole = wholeHeight(form), size = CGSize(width: form.width, height: min(whole, roomHeight(forWidth: form.width)))
        descriptionField.show(form)
        sendingMark.show(form, measures)
        card.radius = measures.radius
        card.frame = cardPlace(size)
        title.font = measures.titleFont
        for button in [backButton, confirmButton] { button.label.font = measures.buttonFont(button.style) }

        let right = size.width - form.marginX, width = right - form.marginX, round = F.round
        let titleMiddle = form.marginY + measures.titleHeight / 2
        // The X is in line with the edge of the fields, and what takes the click goes past it.
        dismissButton.frame = CGRect(
            x: right - (round + Metrics.Modal.close) / 2, y: titleMiddle - round / 2, width: round, height: round
        )
        title.place(x: form.marginX, midY: titleMiddle, width: dismissButton.frame.minX - form.marginX)

        let header = headerHeight(form), fields = fieldsHeight(form)
        let viewport = max(0, min(fields, size.height - header - endHeight(form)))
        scrollView.frame = CGRect(x: 0, y: header, width: size.width, height: viewport)
        placeFields(form, height: max(fields, viewport), width: width)

        var y = scrollView.frame.maxY + form.infoGap
        info.frame = CGRect(x: form.marginX, y: y, width: width, height: info.height(forWidth: width))
        y = info.frame.maxY + form.bandGap
        if !band.isHidden { band.frame = CGRect(x: form.marginX, y: y, width: width, height: band.height(forWidth: width)) }

        let buttonsY = size.height - form.marginY - form.button
        let confirmWidth = confirmButton.label.naturalWidth + form.buttonPadding * 2
        confirmButton.frame = CGRect(x: right - confirmWidth, y: buttonsY, width: confirmWidth, height: form.button)
        let sendingWidth = sendingMark.naturalWidth
        sendingMark.frame = CGRect(x: right - sendingWidth, y: buttonsY, width: sendingWidth, height: form.button)
        let start = (confirmButton.isHidden ? sendingMark : confirmButton).frame.minX - Metrics.Modal.buttonGap
        let backWidth = backButton.label.naturalWidth + form.buttonPadding * 2
        backButton.frame = CGRect(x: start - backWidth, y: buttonsY, width: backWidth, height: form.button)
    }

    private func placeFields(_ form: Metrics.Feedback, height: CGFloat, width: CGFloat) {
        scrollView.tile()
        content.frame = CGRect(x: 0, y: 0, width: scrollView.contentSize.width, height: height)
        let heights = [form.titleField, form.description, printArea.height(forWidth: width)]
        let counts: [TextLabel?] = [titleCount, descriptionCount, nil]
        var y: CGFloat = 0
        for (index, field) in ([titleField, descriptionField, printArea] as [NSView]).enumerated() {
            let countWidth = counts[index].map { $0.isHidden ? 0 : $0.naturalWidth } ?? 0
            labels[index].frame = CGRect(x: form.marginX, y: y, width: width - countWidth, height: F.detailLine)
            counts[index]?.place(x: form.marginX + width - countWidth, midY: y + F.detailLine / 2, width: countWidth)
            y += F.detailLine + form.labelGap
            field.frame = CGRect(x: form.marginX, y: y, width: width, height: heights[index])
            y = field.frame.maxY + form.sectionGap
        }
        let clip = scrollView.contentView, most = max(0, height - clip.bounds.height)
        let offset = min(max(0, clip.bounds.minY), most)
        if offset != clip.bounds.minY { clip.scroll(to: CGPoint(x: 0, y: offset)) }
        scrollView.reflectScrolledClipView(clip)
        for fade in [topFade, bottomFade] { fade.place(in: scrollView, height: F.fade) }
        updateFades()
    }

    @objc private func updateFades() {
        let visible = scrollView.contentView.bounds, slack = Metrics.Dialog.programScrollSlack
        let canScroll = content.frame.height > visible.height + slack
        topFade.isHidden = !canScroll || visible.minY <= slack
        bottomFade.isHidden = !canScroll || visible.maxY >= content.frame.maxY - slack
    }

    /// Brings what has the keyboard to where the person sees it, with its name.
    private func reveal(_ view: NSView) {
        guard window != nil, view.isDescendant(of: content) else { return }
        layoutSubtreeIfNeeded()
        let fields: [NSView] = [titleField, descriptionField, printArea]
        guard let index = fields.firstIndex(where: { view.isDescendant(of: $0) }) else { return }
        let field = fields[index]
        let area = field.frame.union(labels[index].frame), height = scrollView.contentView.bounds.height
        let margin = min(F.fade, max(0, (height - area.height) / 2))
        content.scrollToVisible(area.insetBy(dx: 0, dy: -margin))
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { titleField.isLocked || card.isHidden ? [] : [titleField.field] }
    override var textAreas: [NSView] { textFields + (descriptionField.isLocked || card.isHidden ? [] : [descriptionField.textView]) }

    override var stops: [NSView] {
        if state.phase == .sent { return [sentCard.againButton, sentCard.closeButton] }
        if isDragging { return [] }
        if isPreviewing { return [previewCard.closeButton, previewCard.removeButton, previewCard.backButton] }
        if state.phase == .sending { return [dismissButton, backButton] }
        let fields: [NSView] = [dismissButton, titleField.field, descriptionField.textView], ends: [NSView] = [backButton, confirmButton]
        return fields + printArea.stops + ends
    }

    override func takeKeyboard() {
        let first: NSView? = switch state.phase {
        case .sent: sentCard.closeButton
        case .sending: backButton
        case .editing: isDragging ? nil : isPreviewing ? previewCard.backButton : descriptionField.textView
        }
        window?.makeFirstResponder(first)
        if let first { reveal(first) }
    }

    private func focusDescription() {
        window?.makeFirstResponder(descriptionField.textView)
        reveal(descriptionField.textView)
    }

    /// What had it may have left, as the button that took the picture.
    private func keepKeyboard() {
        guard window != nil, !isHidden, !stops.contains(where: hasKeyboard), let next = card.isHidden ? stops.last : printArea.stops.first
        else { return }
        window?.makeFirstResponder(next.acceptsFirstResponder ? next : descriptionField.textView)
        reveal(next)
    }

    override func leaveConfirm() {
        if state.phase == .editing { focusDescription() } else { takeKeyboard() }
    }

    override func moveFocus(by step: Int) {
        super.moveFocus(by: step)
        if let view = stops.first(where: hasKeyboard) { reveal(view) }
    }

    /// Return is for whatever has the keyboard. In the title it comes to `onConfirm`, and in the description it is a new line.
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}" where isPreviewing && state.phase == .editing: setPreview(false)
        case "\t" where event.modifierFlags.contains(.shift): moveFocus(by: -1)
        case "\r", "\u{03}":
            // Held down, it may be of what was here before.
            guard !event.isARepeat, let control = stops.first(where: hasKeyboard) as? Clickable, control.isEnabled else { return }
            control.onClick?()
        default: super.keyDown(with: event)
        }
    }

    /// A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) {
            if !event.isARepeat, state.canSend, !card.isHidden { onAction(.send) }
            return true
        }
        guard state.phase == .editing, !card.isHidden else { return super.performKeyEquivalent(with: event) }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v", pastePicture() { return true }
        if titleField.edit(event, clipboard: clipboard) { return true }
        let text = descriptionField.textView
        if window?.firstResponder === text, text.edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Pictures from outside

    /// For the menu, when no text has the keyboard.
    @objc func paste(_ sender: Any?) { _ = pastePicture() }

    private func pastePicture() -> Bool {
        guard state.phase == .editing, !card.isHidden else { return false }
        let isTyping = hasKeyboard(titleField.field) || hasKeyboard(descriptionField.textView)
        guard let picture = pictureOnClipboard(isTyping) else { return false }
        onAction(.take(picture))
        return true
    }

    /// False when nothing came of it.
    func drop(_ picture: IncomingPrint?) -> Bool {
        setDragging(false)
        guard let picture, state.phase == .editing else { return false }
        onAction(.take(picture))
        return true
    }

    private func isPicture(_ sender: any NSDraggingInfo) -> Bool {
        state.phase == .editing && !isPreviewing && sender.draggingPasteboard.availableType(from: IncomingPrint.dragTypes) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isPicture(sender) else { return [] }
        setDragging(true)
        return .copy
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { isDragging ? .copy : [] }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { setDragging(false) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { setDragging(false) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        drop(IncomingPrint(sender.draggingPasteboard, isTyping: false))
    }
}
