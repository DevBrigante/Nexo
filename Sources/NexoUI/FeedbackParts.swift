import AppKit
import NexoFeedback
import NexoProtocol

/// Counts from the top, as everything else.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A round button that is only an X, and takes the keyboard.
final class RoundCloseButton: Clickable {
    private let icon: CGFloat
    private var tokens: Tokens
    private let outline: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }

    init(icon: CGFloat = Metrics.Feedback.roundIcon, label: String, theme: Theme) {
        self.icon = icon
        tokens = .of(theme)
        outline = FocusOutline(color: tokens.accent.ns, isHollow: true)
        super.init(label: label)
        outline.isHidden = true
        for view in [face, outline] { addSubview(view) }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        outline.color = tokens.accent.ns
        face.needsDisplay = true
    }

    override func hoverChanged() { face.needsDisplay = true }
    override func pressChanged() { face.needsDisplay = true }

    override func layout() {
        super.layout()
        face.frame = bounds
        // Inside, where nothing cuts it.
        outline.frame = bounds
        face.needsDisplay = true
    }

    private func drawFace() {
        if let highlight = Surface.pointer(look, tokens.theme) {
            highlight.ns.setFill()
            NSBezierPath(ovalIn: face.bounds).fill()
        }
        let place = CGRect(x: face.bounds.midX - icon / 2, y: face.bounds.midY - icon / 2, width: icon, height: icon)
        DeskIcon.close.draw(in: place, color: (look == .normal ? tokens.secondary : tokens.text).ns)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { isEnabled }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        outline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        outline.isHidden = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyDown(with: event) }
        if !event.isARepeat, isEnabled { onClick?() }
    }
}

/// The text of the description. Only letters come in, and nothing corrects them.
final class DescriptionTextView: NSTextView {
    var clipboard: (any Clipboard)?
    var onWrite: ((String) -> Void)?
    var onTab: ((Int) -> Void)?
    var onCancel: (() -> Void)?
    var onFocus: ((Bool) -> Void)?
    /// Whether the picture that is on the clipboard went to the form, in the place of a text.
    var takesPicture: (() -> Bool)?
    private let history = UndoManager()

    /// AppKit makes the storage the owner of all the rest, this view included. Whoever makes this has to keep it.
    init(storage: NSTextStorage) {
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        focusRingType = .none
        // What the person writes stays as they wrote it, and goes nowhere until they send it.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        inlinePredictionType = .no
        writingToolsBehavior = .none
        setAccessibilityLabel("Descrição")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// NSTextView makes itself through this one too.
    override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }

    override var undoManager: UndoManager? { history }
    override var acceptsFirstResponder: Bool { isEditable }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    /// What is dragged over the form is a picture, and goes to it.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }

    func show(_ text: String) {
        guard !(string as NSString).isEqual(to: text), !hasMarkedText() else { return }
        string = text
        history.removeAllActions()
    }

    func style(color: NSColor, insertion: NSColor, selection: NSColor, pitch: CGFloat) {
        let font = Fonts.feedbackText, paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Fonts.lineSpacing(for: font, pitch: pitch)
        let look: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        defaultParagraphStyle = paragraph
        insertionPointColor = insertion
        selectedTextAttributes = [.backgroundColor: selection]
        // A word that is being composed has a look of its own, and gets this one with the next change.
        if let textStorage, !hasMarkedText() {
            textStorage.setAttributes(look, range: NSRange(location: 0, length: textStorage.length))
        }
        typingAttributes = look
    }

    override func didChangeText() {
        super.didChangeText()
        onWrite?(string)
    }

    override func paste(_ sender: Any?) {
        guard isEditable, takesPicture?() != true, let text = clipboard?.text, !text.isEmpty else { return }
        insertText(text, replacementRange: selectedRange())
    }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocus?(true) }
        return took
    }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        if left { onFocus?(false) }
        return left
    }

    // MARK: Keyboard

    override func insertTab(_ sender: Any?) { onTab?(1) }
    override func insertBacktab(_ sender: Any?) { onTab?(-1) }

    override func keyDown(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == "\u{1B}" else { return super.keyDown(with: event) }
        // With an accent pending, only the accent goes.
        guard hasMarkedText() else {
            onCancel?()
            return
        }
        let accent = PendingAccent(in: self, before: event)
        super.keyDown(with: event)
        if hasMarkedText() { cancelComposition() } else { accent?.remove(from: self) }
    }

    /// Esc was dealt with in `keyDown`. Here it would list words to complete the one being written.
    override func cancelOperation(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}
}

/// The box around the description, which scrolls inside it.
final class DescriptionField: NSView {
    let textView: DescriptionTextView
    private let storage = NSTextStorage()
    private let scrollView = NSScrollView()
    private let placeholder: TextLabel
    private let outline: LayeredFocusOutline
    private let face: SurfaceView
    private var tokens: Tokens
    private var look = Metrics.Feedback.regular
    var isLocked = false {
        didSet {
            guard isLocked != oldValue else { return }
            textView.isEditable = !isLocked
            textView.isSelectable = !isLocked
            showLook()
        }
    }

    init(theme: Theme) {
        tokens = .of(theme)
        textView = DescriptionTextView(storage: storage)
        placeholder = TextLabel(
            "Conte o que aconteceu ou o que poderia melhorar…", font: Fonts.feedbackText, color: tokens.secondary.ns
        )
        outline = LayeredFocusOutline(color: tokens.accent.ns, radius: Metrics.Feedback.fieldRadius)
        face = SurfaceView(.field, radius: Metrics.Feedback.fieldRadius, theme: theme)
        super.init(frame: .zero)
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = textView
        placeholder.setAccessibilityElement(false)
        textView.setAccessibilityPlaceholderValue(placeholder.text)
        outline.isHidden = true
        outline.install(in: self, around: face)
        for view in [placeholder, scrollView] { addSubview(view) }
        textView.onFocus = { [weak self] in self?.outline.isHidden = !$0 }
        showLook()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String) {
        textView.show(text)
        placeholder.isHidden = !textView.string.isEmpty
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        outline.color = tokens.accent.ns
        face.theme = theme
        placeholder.color = tokens.secondary.ns
        showLook()
    }

    func show(_ look: Metrics.Feedback) {
        guard look != self.look else { return }
        self.look = look
        showLook()
        needsLayout = true
    }

    private func showLook() {
        let color = isLocked ? tokens.secondary : tokens.text
        textView.textContainerInset = look.descriptionInset
        textView.style(
            color: color.ns, insertion: tokens.accent.ns, selection: tokens.terminalSelection.ns, pitch: look.descriptionPitch
        )
    }

    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) { if !isLocked { window?.makeFirstResponder(textView) } }

    override func layout() {
        super.layout()
        outline.surround(bounds)
        face.frame = bounds
        scrollView.frame = bounds
        textView.minSize = scrollView.contentSize
        if textView.frame.width != scrollView.contentSize.width { textView.setFrameSize(scrollView.contentSize) }
        textView.sizeToFit()
        let inset = look.descriptionInset
        placeholder.place(
            x: inset.width, midY: inset.height + placeholder.lineHeight / 2, width: max(0, bounds.width - inset.width * 2)
        )
    }
}

/// What went wrong, with an icon, over its color.
final class FeedbackBand: NSView {
    enum Tone { case error, warning }

    let label = RunsLabel()
    private let icon: DeskIconHolder
    private var tone = Tone.warning
    private var texts = (strong: "", rest: "")
    private var tokens: Tokens
    private var look = Metrics.Feedback.regular

    init(theme: Theme) {
        tokens = .of(theme)
        icon = DeskIconHolder(.warning, color: tokens.warning)
        super.init(frame: .zero)
        for view in [icon, label] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ tone: Tone, icon: DeskIcon, strong: String = "", rest: String) {
        self.tone = tone
        self.icon.icon = icon
        texts = (strong, rest)
        showLook()
    }

    func show(_ look: Metrics.Feedback) {
        self.look = look
        showLook()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        showLook()
    }

    private func showLook() {
        icon.color = tone == .error ? tokens.error : tokens.warning
        label.pitch = look.bandPitch
        let strong = RunsLabel.Run(text: texts.strong, font: Fonts.feedbackBand(look, isStrong: true), color: tokens.text)
        let gap = texts.strong.isEmpty ? "" : " "
        label.runs = [strong, .init(text: gap + texts.rest, font: Fonts.feedbackBand(look), color: tokens.text)]
        needsLayout = true
        needsDisplay = true
    }

    private var textX: CGFloat { look.bandX + Metrics.Feedback.bandIcon + Metrics.Feedback.bandIconGap }

    func height(forWidth width: CGFloat) -> CGFloat {
        label.height(forWidth: width - textX - look.bandX) + look.bandY * 2
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let side = Metrics.Feedback.bandIcon
        icon.frame = CGRect(x: look.bandX, y: look.bandY + (look.bandPitch - side) / 2, width: side, height: side)
        label.frame = CGRect(
            x: textX, y: look.bandY, width: max(0, bounds.width - textX - look.bandX), height: max(0, bounds.height - look.bandY * 2)
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        (tone == .error ? tokens.errorBand : tokens.warningBand).ns.setFill()
        let radius = Metrics.Feedback.bandRadius
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// A drawing that may become another one.
final class DeskIconHolder: NSView {
    var icon: DeskIcon { didSet { needsDisplay = true } }
    var color: ColorValue { didSet { needsDisplay = true } }

    init(_ icon: DeskIcon, color: ColorValue) {
        self.icon = icon
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds, color: color.ns) }
}

/// Says all that is sent, always in sight above the buttons.
final class FeedbackInfoView: NSView {
    let first = RunsLabel()
    let second = RunsLabel()
    private let icon: DeskIconHolder
    private let face: SurfaceView
    private var tokens: Tokens
    private var look = Metrics.Feedback.regular
    private var texts: (origin: FeedbackOrigin, hasPrint: Bool, isSending: Bool)?

    init(theme: Theme) {
        tokens = .of(theme)
        icon = DeskIconHolder(.shield, color: tokens.blue)
        face = SurfaceView(.subtle, theme: theme)
        super.init(frame: .zero)
        for view in [face, icon, first, second] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// All of it, for whoever checks what the person was told.
    var text: String { [first, second].filter { !$0.isHidden }.map(\.text).joined(separator: " ") }

    func show(_ origin: FeedbackOrigin, hasPrint: Bool, isSending: Bool) {
        texts = (origin, hasPrint, isSending)
        showLook()
    }

    func show(_ look: Metrics.Feedback) {
        self.look = look
        showLook()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        icon.color = tokens.blue
        face.theme = theme
        showLook()
    }

    private func showLook() {
        guard let texts else { return }
        let isCompact = look == .compact, font = Fonts.feedbackInfo(look)
        let care = FeedbackTexts.care(hasPrint: texts.hasPrint, isSending: texts.isSending, isCompact: isCompact)
        var runs: [RunsLabel.Run] = [
            RunsLabel.Run(text: FeedbackTexts.sentLead, font: Fonts.feedbackInfo(look, isStrong: true), color: tokens.text),
            RunsLabel.Run(
                text: " " + FeedbackTexts.sent(texts.origin, hasPrint: texts.hasPrint, isCompact: isCompact), font: font, color: tokens.text
            ),
        ]
        if isCompact { runs.append(RunsLabel.Run(text: " " + care, font: font, color: tokens.secondary)) }
        first.runs = runs
        second.runs = isCompact ? [] : [RunsLabel.Run(text: care, font: font, color: tokens.secondary)]
        second.isHidden = isCompact
        for label in [first, second] { label.pitch = look.infoPitch }
        face.radius = look.infoRadius
        needsLayout = true
    }

    private var textX: CGFloat { look.infoX + look.infoIcon + look.infoIconGap }
    private func textWidth(_ width: CGFloat) -> CGFloat { max(0, width - textX - look.infoX) }

    func height(forWidth width: CGFloat) -> CGFloat {
        let width = textWidth(width)
        return first.height(forWidth: width) + (second.isHidden ? 0 : look.infoSecondGap + second.height(forWidth: width)) + look.infoY * 2
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        face.frame = bounds
        let side = look.infoIcon, width = textWidth(bounds.width)
        icon.frame = CGRect(x: look.infoX, y: look.infoY + (look.infoPitch - side) / 2, width: side, height: side)
        first.frame = CGRect(x: textX, y: look.infoY, width: width, height: first.height(forWidth: width))
        second.frame = CGRect(
            x: textX, y: first.frame.maxY + look.infoSecondGap, width: width, height: second.height(forWidth: width)
        )
    }
}

/// In the place of the button that sends, while it does. It never looks off.
final class SendingMark: NSView {
    private let face: SurfaceView
    private let spinner: SpinnerView
    private let label: TextLabel
    private var look = Metrics.Feedback.regular

    init(theme: Theme) {
        let color = Tokens.of(theme).primaryButtonText
        face = SurfaceView(.primary, theme: theme)
        spinner = SpinnerView(color: color)
        label = TextLabel("Enviando…", font: Metrics.Modal.regular.buttonFont(.primary), color: color.ns)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(label.text)
        label.setAccessibilityElement(false)
        for view in [face, spinner, label] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        let color = Tokens.of(theme).primaryButtonText
        face.theme = theme
        spinner.color = color
        label.color = color.ns
    }

    func show(_ look: Metrics.Feedback, _ measures: Metrics.Modal) {
        self.look = look
        label.font = measures.buttonFont(.primary)
        needsLayout = true
    }

    var naturalWidth: CGFloat { look.buttonPadding * 2 + look.spinner + Metrics.Feedback.spinnerGap + label.naturalWidth }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        face.frame = bounds
        let side = look.spinner
        spinner.frame = CGRect(x: look.buttonPadding, y: bounds.midY - side / 2, width: side, height: side)
        label.place(x: spinner.frame.maxX + Metrics.Feedback.spinnerGap, midY: bounds.midY, width: label.naturalWidth)
    }
}
