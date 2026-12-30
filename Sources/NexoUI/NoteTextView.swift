import AppKit
import NexoCanvas
import NexoProtocol

/// The text of a note. The first line is the title, and in a list of tasks each one of the others is a task. Only letters come
/// in, from the keyboard or from outside.
final class NoteTextView: NSTextView {
    var clipboard: (any Clipboard)?
    /// It has other letters.
    var onWrite: ((String, [Note.Edit]) -> Void)?
    /// Whether the text may become this one.
    var accepts: ((String) -> Bool)?
    /// Something was not written, because it would not fit.
    var onFull: (() -> Void)?
    /// Tasks are about to go, or to be emptied, and their marks with them.
    var onLoseMarks: (() -> Void)?
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// Another place for what is typed next.
    var onSelect: (() -> Void)?
    /// The person pressed a key here, or changed the text in any other way.
    var onTyping: (() -> Void)?
    /// ⌘ and Return.
    var onToggleTask: ((_ line: Int) -> Void)?
    var onLeave: (() -> Void)?
    var onOpenLink: ((URL) -> Void)?

    /// What changes from the paper on the canvas to the one that takes most of the window, and from a note to a file.
    @MainActor struct Look {
        /// Only what the file says it is has another look, and its first line is not always the title.
        var isMarkdown = false
        var textX = Metrics.Note.textX, textTop = Metrics.Note.textTop
        var title = Fonts.noteTitle, text = Fonts.noteText
        var linePitch = Metrics.Note.linePitch, titleSpacing = Metrics.Note.titleSpacing
        var byteLimit = Note.byteLimit
        /// In a card, and not in the paper of a note.
        var isInCard = false

        static var file: Look {
            Look(isMarkdown: true, titleSpacing: Metrics.Note.fileTitleSpacing, byteLimit: MarkdownText.byteLimit)
        }

        static var editor: Look {
            typealias E = Metrics.MarkdownEditor
            return Look(
                isMarkdown: true, textX: E.textX, textTop: E.textTop, title: Fonts.editorTitle, text: Fonts.editorText,
                linePitch: E.linePitch, titleSpacing: E.titleSpacing, byteLimit: MarkdownText.byteLimit, isInCard: true
            )
        }
    }

    private(set) var lines = TextLines("")
    private var look = Look()
    private var tokens: Tokens
    private var isList = false
    private var done: Set<Int> = []
    /// What the change going on does to the text. Nothing when nobody told.
    private var edits: [Note.Edit] = []
    /// What the last change wrote. `nil` when nobody told, and then all of the text gets its look again.
    private var written: NSRange?
    /// Written while a word was being composed, which has a look of its own.
    private var waiting: NSRange?
    private var isSettingText = false
    private let history = UndoManager()

    /// AppKit makes the storage the owner of all the rest, this view included. Whoever makes this has to keep it.
    init(storage: NSTextStorage, look: Look = Look(), theme: Theme) {
        self.look = look
        tokens = .of(theme)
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
        textContainerInset = CGSize(width: look.textX, height: look.textTop)
        focusRingType = .none
        // What the person writes stays as they wrote it, and goes nowhere.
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
        showColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// NSTextView makes itself through this one too.
    override init(frame: NSRect, textContainer: NSTextContainer?) {
        tokens = .of(.light)
        super.init(frame: frame, textContainer: textContainer)
    }

    // MARK: Look

    /// Shows this text, which did not come from the keyboard. What could be undone was of the other one.
    func show(_ text: String) {
        if look.isMarkdown { return showChange(to: text) }
        guard string != text else { return }
        isSettingText = true
        string = text
        isSettingText = false
        history.removeAllActions()
        lines = TextLines(text)
        restyle()
    }

    /// Only the part that is another. The rest stays where the person was reading, and so does what they had selected.
    private func showChange(to text: String) {
        // Swift takes two ways of writing an accent for the same, and a file does not.
        guard let textStorage, !(string as NSString).isEqual(to: text), let change = TextChange(from: string, to: text)
        else { return }
        let selected = selectedRange(), reading = placeOfReading(), isComposing = hasMarkedText()
        isSettingText = true
        if isComposing {
            // The accent stays as a letter: what the input method would write next is of a place that is about to move.
            unmarkText()
            inputContext?.discardMarkedText()
        }
        textStorage.replaceCharacters(in: change.range, with: change.letters)
        isSettingText = false
        history.removeAllActions()
        waiting = nil
        lines = TextLines(text)
        let new = NSRange(location: change.range.location, length: (change.letters as NSString).length)
        restyle(isComposing ? 0...lines.count - 1 : lines.around(new))
        let start = change.moved(selected.location), end = change.moved(NSMaxRange(selected))
        setSelectedRange(NSRange(location: start, length: max(0, end - start)))
        if let reading { goBack(to: change.moved(reading.place), above: reading.above) }
    }

    /// The first letter in view, and how much of its row is above the top. `nil` at the start, where the person sees what comes.
    private func placeOfReading() -> (place: Int, above: CGFloat)? {
        guard let layoutManager, let textContainer, visibleRect.minY > 0, textStorage?.length ?? 0 > 0 else { return nil }
        let area = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyph = layoutManager.glyphRange(forBoundingRect: area, in: textContainer).location
        guard glyph < layoutManager.numberOfGlyphs else { return nil }
        let row = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return (layoutManager.characterIndexForGlyph(at: glyph), area.minY - row.minY)
    }

    private func goBack(to place: Int, above: CGFloat) {
        guard let layoutManager, let textContainer, let clip = enclosingScrollView?.contentView, let length = textStorage?.length,
              length > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        sizeToFit()
        let glyph = layoutManager.glyphIndexForCharacter(at: min(place, length - 1))
        let row = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        var area = clip.bounds
        area.origin.y = row.minY + textContainerOrigin.y + above
        clip.scroll(to: clip.constrainBoundsRect(area).origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    func show(isList: Bool, done: Set<Int>) {
        guard isList != self.isList || done != self.done else { return }
        let changed = done.symmetricDifference(self.done), isSameList = isList == self.isList
        self.isList = isList
        self.done = done
        guard isSameList else { return restyle() }
        // Most of them only moved, and took their look along.
        let known = changed.filter { $0 < lines.count }
        if known.count < 8 { known.forEach { restyle($0...$0) } } else { restyle() }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        showColors()
        restyle()
    }

    private var letters: ColorValue { look.isInCard ? tokens.text : tokens.noteText }

    private func showColors() {
        insertionPointColor = letters.ns
        // Links and tasks that are done have colors that would be hard to read on this one.
        selectedTextAttributes = [.backgroundColor: tokens.noteSelection.ns, .foregroundColor: letters.ns]
        // The rest of the look of a link is in the text, or it would go over the one of the selection.
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
    }

    private func kind(of line: Int, in text: NSString) -> MarkdownLook {
        if look.isMarkdown { return MarkdownLook(of: lines.range(of: line), in: text) }
        return line == 0 ? .title : isList && done.contains(line) ? .done : .plain
    }

    private func attributes(of kind: MarkdownLook) -> [NSAttributedString.Key: Any] {
        typealias N = Metrics.Note
        let paragraph = NSMutableParagraphStyle(), font = kind == .title ? look.title : look.text
        if kind == .title {
            paragraph.paragraphSpacing = look.titleSpacing
        } else {
            paragraph.lineSpacing = Fonts.lineSpacing(for: font, pitch: look.linePitch)
            if isList {
                paragraph.firstLineHeadIndent = N.taskIndent
                paragraph.headIndent = N.taskIndent
                paragraph.paragraphSpacing = N.taskPitch - N.linePitch
            }
        }
        return [.font: font, .foregroundColor: (kind == .done ? tokens.noteFaint : letters).ns, .paragraphStyle: paragraph]
    }

    private func restyle() { restyle(0...lines.count - 1) }

    private func restyle(_ changed: ClosedRange<Int>) {
        guard let textStorage else { return }
        guard !hasMarkedText() else { return waiting = NSRange(location: 0, length: textStorage.length) }
        let range = lines.range(of: changed)
        textStorage.beginEditing()
        let whole = textStorage.string as NSString
        textStorage.setAttributes(attributes(of: .plain), range: range)
        // Of a list only these may have another look, and it may have thousands of lines.
        let others = look.isMarkdown ? Array(changed) : ([0] + done.filter { $0 > 0 }).filter(changed.contains)
        for line in others {
            let kind = kind(of: line, in: whole)
            if kind != .plain { textStorage.setAttributes(attributes(of: kind), range: lines.range(of: line)) }
        }
        var text = whole.substring(with: range)
        // As AppKit has it, each step through the letters takes much longer.
        text.makeContiguousUTF8()
        for link in NoteLink.all(in: text) {
            var place = NSRange(link.range, in: text)
            place.location += range.location
            textStorage.addAttributes([
                .link: link.url, .toolTip: link.url.absoluteString, .foregroundColor: tokens.blue.ns,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: place)
        }
        textStorage.endEditing()
        styleTyping()
    }

    /// What is typed next has the look of the line it goes to, also when that is empty.
    private func styleTyping() { typingAttributes = attributes(of: kind(of: currentLine, in: string as NSString)) }

    // MARK: Lines

    /// False in the middle of a change, when AppKit may already scroll or resize this, and the lines are still the ones of before.
    var hasLinesOfText: Bool { lines.range(of: 0...lines.count - 1).length == textStorage?.length }

    /// The one with the insertion point.
    var currentLine: Int { lines.line(at: selectedRange().location) }

    /// The first row of each line in view, in points of this view.
    func visibleRows() -> [(line: Int, row: CGRect)] {
        guard let layoutManager, let textContainer else { return [] }
        let origin = textContainerOrigin, end = (string as NSString).length
        let area = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: area, in: textContainer)
        let shown = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return (lines.line(at: shown.location)...lines.line(at: NSMaxRange(shown))).map { line in
            let start = lines.range(of: line).location
            // After the last break there are no letters, and only the place for them.
            let row = start == end && end > 0
                ? layoutManager.extraLineFragmentRect
                : layoutManager.lineFragmentRect(
                    forGlyphAt: layoutManager.glyphIndexForCharacter(at: start), effectiveRange: nil
                )
            return (line, row.offsetBy(dx: origin.x, dy: origin.y))
        }
    }

    func text(of line: Int) -> String {
        guard line < lines.count else { return "" }
        return (string as NSString).substring(with: lines.range(of: line)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func isBlank(_ line: Int) -> Bool { text(of: line).isEmpty }

    /// Whether the line with the insertion point is a task. The empty one is not yet.
    var isInTask: Bool { isList && isEditable && currentLine > 0 && !isBlank(currentLine) }

    func toggleTask() { if isInTask { onToggleTask?(currentLine) } }

    /// Goes on in a new line at the end of the text, or in the last one if it is still empty.
    func addLine() {
        let end = NSRange(location: (string as NSString).length, length: 0)
        setSelectedRange(end)
        if lines.count == 1 || lines.range(of: lines.count - 1).length > 0 { insertNewline(nil) }
        scrollRangeToVisible(selectedRange())
    }

    // MARK: Changes

    override var undoManager: UndoManager? { history }

    override func shouldChangeText(inRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard !isSettingText, let replacementStrings, ranges.count == replacementStrings.count else {
            return super.shouldChangeText(inRanges: ranges, replacementStrings: replacementStrings)
        }
        // The undo of the menu bar does not ask.
        guard isEditable else { return false }
        onTyping?()
        let text = string as NSString
        // An undo only brings back what was already here.
        if !history.isUndoing, !history.isRedoing, !fits(replacementStrings, in: ranges, of: text) {
            onFull?()
            return false
        }
        if mayLoseMarks(replacementStrings, in: ranges, of: text) {
            // With the letters that went before it, the undo would bring them back without the marks.
            breakUndoCoalescing()
            onLoseMarks?()
        }
        guard super.shouldChangeText(inRanges: ranges, replacementStrings: replacementStrings) else { return false }
        edits = zip(ranges, replacementStrings).map { Note.Edit($0.rangeValue, $1) }
        if ranges.count == 1 {
            written = NSRange(location: ranges[0].rangeValue.location, length: (replacementStrings[0] as NSString).length)
        }
        return true
    }

    private func fits(_ new: [String], in ranges: [NSValue], of text: NSString) -> Bool {
        let added = new.reduce(0) { $0 + $1.utf8.count }
        // A break may take two in a file.
        guard added > 0, string.utf8.count + added * 2 + lines.count + 3 > look.byteLimit else { return true }
        let whole = NSMutableString(string: text as String)
        // From the end, so that the ranges to come stay where they are.
        for (range, new) in zip(ranges.map(\.rangeValue), new).sorted(by: { a, b in a.0.location > b.0.location }) {
            whole.replaceCharacters(in: range, with: new)
        }
        return accepts?(whole as String) ?? true
    }

    private func mayLoseMarks(_ new: [String], in ranges: [NSValue], of text: NSString) -> Bool {
        guard !done.isEmpty, ranges.count == 1 else { return !done.isEmpty }
        let range = ranges[0].rangeValue
        if text.substring(with: range).contains("\n") { return true }
        let line = lines.line(at: range.location), whole = lines.range(of: line)
        guard done.contains(line) else { return false }
        let before = NSRange(location: whole.location, length: range.location - whole.location)
        let after = NSRange(location: NSMaxRange(range), length: NSMaxRange(whole) - NSMaxRange(range))
        let left = text.substring(with: before) + new[0] + text.substring(with: after)
        return new[0].contains("\n") || left.allSatisfy(\.isWhitespace)
    }

    override func didChangeText() {
        super.didChangeText()
        guard !isSettingText else { return }
        let range = if let written, let waiting { NSUnionRange(written, waiting) } else { written ?? waiting }
        written = nil
        lines = TextLines(string)
        onWrite?(string, edits)
        edits = []
        if hasMarkedText() {
            waiting = range ?? NSRange(location: 0, length: (string as NSString).length)
        } else {
            waiting = nil
            restyle(range.map(lines.around) ?? 0...lines.count - 1)
        }
        onSelect?()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting, !hasMarkedText(), hasLinesOfText else { return }
        styleTyping()
        onSelect?()
    }

    // The other breaks look like a new line, and are not one for a note.
    override func insertLineBreak(_ sender: Any?) { insertNewline(sender) }
    override func insertParagraphSeparator(_ sender: Any?) { insertNewline(sender) }
    override func insertContainerBreak(_ sender: Any?) { insertNewline(sender) }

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
        let text = Note.clean(text)
        if !text.isEmpty { insertText(text, replacementRange: rangeForUserTextChange) }
    }

    override func paste(_ sender: Any?) {
        guard isEditable, let text = clipboard?.text else { return }
        breakUndoCoalescing()
        insert(text)
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    override func copy(_ sender: Any?) {
        let selected = selectedRange()
        if selected.length > 0 { clipboard?.text = (string as NSString).substring(with: selected) }
    }

    override func cut(_ sender: Any?) {
        guard isEditable, selectedRange().length > 0 else { return }
        copy(sender)
        delete(sender)
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { onOpenLink?(url) }
    }

    // MARK: Keyboard and mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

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
        guard event.charactersIgnoringModifiers == "\u{1B}" else {
            onTyping?()
            return super.keyDown(with: event)
        }
        // With an accent pending, only the accent goes.
        guard hasMarkedText() else {
            onLeave?()
            return
        }
        let accent = PendingAccent(in: self, before: event)
        super.keyDown(with: event)
        if hasMarkedText() { cancelComposition() } else { accent?.remove(from: self) }
    }

    /// Esc was dealt with in `keyDown`. Here it would list words to complete the one being written.
    override func cancelOperation(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}

    /// A window asks its views before the menu, whose ⌘Z is of the layout.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) {
            if !event.isARepeat { toggleTask() }
            return true
        }
        if !isEditable, event.charactersIgnoringModifiers?.lowercased() != "a" { return super.performKeyEquivalent(with: event) }
        if let clipboard, edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
