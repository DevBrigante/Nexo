import AppKit

/// Where the person writes to the agent. Only letters come in, and the mentions that are chosen in the list.
final class ChatFieldTextView: NSTextView {
    enum Key { case send, up, down, confirm, tab, backTab }

    var clipboard: (any Clipboard)?
    /// It has other letters, or the cursor moved. True when it was the text.
    var onChange: ((Bool) -> Void)?
    /// Returns whether the key was used.
    var onKey: ((Key) -> Bool)?
    var onEscape: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// What came did not fit.
    var onFull: ((ChatRefusal) -> Void)?
    private var theme: Theme
    private var isSettingText = false
    private var isShiftDown = false
    private var selectedChip: Int?
    private let history = UndoManager()

    /// AppKit makes the storage the owner of all the rest, this view included. Whoever makes this has to keep it.
    init(storage: NSTextStorage, theme: Theme) {
        self.theme = theme
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        // A plain one would lose the mentions in an undo. What comes in is still only letters.
        isRichText = true
        importsGraphics = false
        usesFontPanel = false
        allowsUndo = true
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = .zero
        focusRingType = .none
        // What the person writes stays as they wrote it, and goes nowhere but to the agent.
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
        setAccessibilityLabel("Mensagem")
        setAccessibilityPlaceholderValue(ChatTexts.placeholder)
        showColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// NSTextView makes itself through this one too.
    override init(frame: NSRect, textContainer: NSTextContainer?) {
        theme = .light
        super.init(frame: frame, textContainer: textContainer)
    }

    // MARK: What it has

    /// The text and its mentions, in the way that the chat keeps them.
    var written: (text: String, mentions: [ChatMentionChip]) {
        let chips = chips()
        guard !chips.isEmpty else { return (string, []) }
        let split = ChatFieldText.split(string, places: chips.map(\.place))
        return (split.text, zip(chips, split.offsets).map { chip, offset in
            var mention = chip.mention
            mention.offset = offset
            return mention
        })
    }

    private func chips() -> [(place: Int, mention: ChatMentionChip)] {
        guard let textStorage else { return [] }
        var chips: [(place: Int, mention: ChatMentionChip)] = []
        textStorage.enumerateAttribute(.chatMention, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
            guard let mention = value as? ChatMentionChip else { return }
            for place in range.location..<NSMaxRange(range) { chips.append((place, mention)) }
        }
        return chips
    }

    /// Puts another text in the place of all that there was, with the cursor at the end.
    func set(_ text: String, _ mentions: [ChatMentionChip]) {
        isSettingText = true
        selectedChip = nil
        let pitch = pitch(hasMentions: !mentions.isEmpty)
        textStorage?.setAttributedString(
            ChatChip.text(text, mentions: mentions, attributes: attributes(pitch), style: style(pitch))
        )
        isSettingText = false
        history.removeAllActions()
        typingAttributes = attributes(pitch)
        setSelectedRange(NSRange(location: (string as NSString).length, length: 0))
        onChange?(true)
    }

    /// The same mentions, some of which are broken now, or no longer are.
    func setProblems(_ mentions: [ChatMentionChip]) {
        let chips = chips()
        guard chips.count == mentions.count, let textStorage, !hasMarkedText() else { return }
        for (chip, mention) in zip(chips, mentions) where chip.mention.target == mention.target {
            guard chip.mention.problem != mention.problem || chip.mention.name != mention.name else { continue }
            let attributes = ChatChip.attributes(mention, style: style(currentPitch), isSelected: false)
            textStorage.addAttributes(attributes, range: NSRange(location: chip.place, length: 1))
        }
    }

    /// In the place of the `@` and what was written after it, with a space after it.
    func insert(_ mention: ChatMentionChip, replacing range: NSRange) {
        let length = (string as NSString).length
        guard NSMaxRange(range) <= length else { return }
        guard chips().count < ChatComposerState.mentionLimit else {
            onFull?(.tooManyMentions)
            return
        }
        let pitch = pitch(hasMentions: true)
        let text = NSMutableAttributedString(string: String(ChatFieldText.mark), attributes: attributes(pitch))
        text.addAttributes(
            ChatChip.attributes(mention, style: style(pitch), isSelected: false), range: NSRange(location: 0, length: 1)
        )
        text.append(NSAttributedString(string: " ", attributes: attributes(pitch)))
        replace(range, with: text)
    }

    /// As a change of the person, which an undo takes back.
    private func replace(_ range: NSRange, with text: NSAttributedString) {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text.string) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        breakUndoCoalescing()
        scrollRangeToVisible(selectedRange())
    }

    // MARK: Looks

    func apply(_ theme: Theme) {
        guard theme != self.theme else { return }
        self.theme = theme
        showColors()
        restyle(drawsAgain: true)
    }

    private func showColors() {
        let tokens = Tokens.of(theme)
        insertionPointColor = tokens.accent.ns
        selectedTextAttributes = [.backgroundColor: tokens.terminalSelection.ns]
        typingAttributes = attributes(currentPitch)
    }

    private func pitch(hasMentions: Bool) -> CGFloat { ChatStyle.pitch(Metrics.Chat.Field.pitch, hasMentions: hasMentions) }
    private var currentPitch: CGFloat { pitch(hasMentions: !chips().isEmpty) }

    private func attributes(_ pitch: CGFloat) -> [NSAttributedString.Key: Any] {
        ChatStyle.attributes(font: Fonts.chatField, color: Tokens.of(theme).text.ns, pitch: pitch)
    }

    private func style(_ pitch: CGFloat) -> ChatChip.Style { .init(theme: theme, font: Fonts.chatFieldChip, pitch: pitch) }

    /// Everything has the look of the field, whatever an undo or a service of the Mac brought.
    private func restyle(drawsAgain: Bool = false) {
        guard let textStorage, !hasMarkedText() else { return }
        let chips = chips(), pitch = pitch(hasMentions: !chips.isEmpty), whole = NSRange(location: 0, length: textStorage.length)
        let look = attributes(pitch)
        typingAttributes = look
        guard drawsAgain || needsLook(pitch, in: whole) else { return }
        isSettingText = true
        textStorage.beginEditing()
        textStorage.setAttributes(look, range: whole)
        for chip in chips {
            let attributes = ChatChip.attributes(chip.mention, style: style(pitch), isSelected: false)
            textStorage.addAttributes(attributes, range: NSRange(location: chip.place, length: 1))
        }
        textStorage.endEditing()
        isSettingText = false
        selectedChip = nil
    }

    /// Whether some part of the text has another look. Most keys change nothing here.
    private func needsLook(_ pitch: CGFloat, in range: NSRange) -> Bool {
        guard let textStorage, range.length > 0 else { return false }
        var isOther = false
        textStorage.enumerateAttributes(in: range) { attributes, _, stop in
            let paragraph = attributes[.paragraphStyle] as? NSParagraphStyle
            let hasChip = attributes[.chatMention] != nil, isFont = attributes[.font] as? NSFont == Fonts.chatField
            guard paragraph?.minimumLineHeight == pitch, isFont, hasChip == (attributes[.attachment] != nil) else {
                isOther = true
                stop.pointee = true
                return
            }
        }
        return isOther
    }

    /// A mention that is chosen alone has a ring.
    private func showSelectedChip() {
        guard let textStorage, !isSettingText, !hasMarkedText() else { return }
        let range = selectedRange(), old = selectedChip
        var new: Int?
        if range.length == 1, range.location < textStorage.length,
           textStorage.attribute(.chatMention, at: range.location, effectiveRange: nil) != nil { new = range.location }
        guard new != old else { return }
        selectedChip = new
        for (place, isSelected) in [(old, false), (new, true)] {
            guard let place, place < textStorage.length,
                  let mention = textStorage.attribute(.chatMention, at: place, effectiveRange: nil) as? ChatMentionChip
            else { continue }
            let attributes = ChatChip.attributes(mention, style: style(currentPitch), isSelected: isSelected)
            textStorage.addAttributes(attributes, range: NSRange(location: place, length: 1))
        }
    }

    // MARK: Changes

    override var undoManager: UndoManager? { history }

    override func shouldChangeText(inRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard !isSettingText, let replacementStrings, !history.isUndoing, !history.isRedoing else {
            return super.shouldChangeText(inRanges: ranges, replacementStrings: replacementStrings)
        }
        let added = replacementStrings.reduce(0) { $0 + $1.utf8.count }
        if added > 0 {
            let text = string as NSString
            let removed = ranges.reduce(0) { $0 + text.substring(with: $1.rangeValue).utf8.count }
            guard string.utf8.count + added - removed <= ChatComposerState.textLimit else {
                onFull?(.textTooLong)
                return false
            }
        }
        selectedChip = nil
        return super.shouldChangeText(inRanges: ranges, replacementStrings: replacementStrings)
    }

    override func didChangeText() {
        super.didChangeText()
        guard !isSettingText else { return }
        restyle()
        onChange?(true)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting, !isSettingText else { return }
        showSelectedChip()
        onChange?(false)
    }

    // MARK: From outside

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    /// Also what is dropped here, and what a service of the Mac gives back.
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, type == .string, let text = pasteboard.string(forType: .string) else { return false }
        insert(text)
        return true
    }

    private func insert(_ text: String) {
        let text = ChatFieldText.clean(text)
        if !text.isEmpty { insertText(text, replacementRange: rangeForUserTextChange) }
    }

    override func paste(_ sender: Any?) {
        guard isEditable, let clipboard else { return }
        guard let copied = ChatCopy.mentions(in: clipboard) else {
            breakUndoCoalescing()
            if let text = clipboard.text { insert(text) }
            return
        }
        guard chips().count + copied.mentions.count <= ChatComposerState.mentionLimit else {
            onFull?(.tooManyMentions)
            return
        }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return }
        let pitch = pitch(hasMentions: true), clean = ChatFieldText.clean(copied.text, copied.mentions)
        replace(range, with: ChatChip.text(
            clean.text, mentions: clean.mentions, attributes: attributes(pitch), style: style(pitch)
        ))
    }

    override func pasteAsPlainText(_ sender: Any?) {
        guard isEditable, let text = clipboard?.text else { return }
        breakUndoCoalescing()
        insert(text)
    }

    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0, let textStorage, let clipboard else { return }
        ChatCopy.copy(textStorage.attributedSubstring(from: range), to: clipboard)
    }

    override func cut(_ sender: Any?) {
        guard isEditable, selectedRange().length > 0 else { return }
        copy(sender)
        delete(sender)
    }

    // It opens nothing.
    override func clicked(onLink link: Any, at charIndex: Int) {}

    // MARK: Keyboard and mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocusChange?(true) }
        return took
    }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        if left { onFocusChange?(false) }
        return left
    }

    override func keyDown(with event: NSEvent) {
        isShiftDown = event.modifierFlags.contains(.shift)
        defer { isShiftDown = false }
        guard event.charactersIgnoringModifiers == "\u{1B}" else { return super.keyDown(with: event) }
        // With an accent pending, only the accent goes.
        guard hasMarkedText() else {
            onEscape?()
            return
        }
        let accent = PendingAccent(in: self, before: event)
        super.keyDown(with: event)
        if hasMarkedText() { cancelComposition() } else { accent?.remove(from: self) }
    }

    /// Return sends, and with Shift it starts another line.
    override func insertNewline(_ sender: Any?) {
        guard !isShiftDown else { return super.insertNewline(sender) }
        if onKey?(.confirm) != true { _ = onKey?(.send) }
    }

    override func insertTab(_ sender: Any?) { _ = onKey?(.tab) }
    override func insertBacktab(_ sender: Any?) { _ = onKey?(.backTab) }
    override func moveUp(_ sender: Any?) { if onKey?(.up) != true { super.moveUp(sender) } }
    override func moveDown(_ sender: Any?) { if onKey?(.down) != true { super.moveDown(sender) } }

    /// Esc was dealt with in `keyDown`. Here it would list words to complete the one being written.
    override func cancelOperation(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}

    /// A window asks its views before the menu, whose ⌘Z is of the layout.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, let clipboard else { return super.performKeyEquivalent(with: event) }
        // The common one would copy the letters without the mentions.
        if event.charactersIgnoringModifiers?.lowercased() == "x",
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            cut(nil)
            return true
        }
        return edit(event, clipboard: clipboard) || super.performKeyEquivalent(with: event)
    }

    // MARK: Size

    /// Of all the text at this width.
    func height(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager, let textContainer, width > 0 else { return Metrics.Chat.Field.pitch }
        if textContainer.size.width != width { textContainer.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude) }
        layoutManager.ensureLayout(for: textContainer)
        return max(currentPitch, layoutManager.usedRect(for: textContainer).height.rounded(.up))
    }
}
