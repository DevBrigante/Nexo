import AppKit
import NexoCanvas
import NexoProtocol

/// A question with one to three answers.
final class DialogView: ModalView {
    struct TargetRects {
        var frame: CGRect
        var header: CGRect
        var outline: CGRect
    }

    let terminal: TerminalID?
    let card: DialogCard
    let title: TextLabel
    let text: TextLabel
    let programList: ProgramListView?
    let secondary: TextLabel
    let note: TextLabel?
    let buttons: [ActionButton]
    let closeButton: IconButton
    /// Live geometry of the target terminal in this view's coordinates, so a close dialog moves only when it covers all of it.
    var targetRects: (() -> TargetRects?)? { didSet { needsLayout = true } }
    private let shape: Metrics.Dialog.Shape
    private let widths: [CGFloat]
    private let secondaryLeadIn: String?
    private let noteLeadIn: String?
    private let onAnswer: (Int) -> Void

    init(_ content: DialogContent, theme: Theme, onAnswer: @escaping (Int) -> Void) {
        shape = content.layout.shape
        terminal = content.terminal
        secondaryLeadIn = content.secondaryLeadIn
        noteLeadIn = content.noteLeadIn
        self.onAnswer = onAnswer
        let tokens = Tokens.of(theme)
        card = DialogCard(theme: theme)
        title = TextLabel(content.title, font: content.layout.titleFont, color: tokens.text.ns)
        text = TextLabel(content.text, font: content.layout.textFont, color: tokens.text.ns, lines: content.textLines)
        programList = content.programs.isEmpty ? nil : ProgramListView(items: content.programs, theme: theme)
        let bodyLines = content.programs.isEmpty ? Metrics.Dialog.textLines : Metrics.Dialog.explanationLines
        func small(_ text: String) -> TextLabel {
            TextLabel(text, font: Fonts.secondaryText, color: tokens.secondary.ns, lines: bodyLines)
        }
        secondary = small(content.secondary)
        secondary.linePitch = shape.secondaryPitch
        if let secondaryLeadIn { secondary.leadIn = (secondaryLeadIn, Fonts.alertText, tokens.text.ns) }
        note = content.note.map(small)
        note?.linePitch = shape.secondaryPitch
        if let noteLeadIn { note?.leadIn = (noteLeadIn, Fonts.alertText, tokens.text.ns) }
        buttons = content.buttons.map { ActionButton($0.title, style: $0.style, theme: theme) }
        for button in buttons { button.label.font = content.layout.buttonFont }
        widths = zip(content.buttons, buttons).map { content, button in
            let fitted = button.label.naturalWidth + Metrics.Dialog.buttonPadding * 2
            return max(content.width ?? Metrics.Dialog.minButtonWidth, fitted)
        }
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: content.buttons[0].title, theme: theme)
        super.init(theme: theme)
        let views: [NSView] = [title, text] + [programList].compactMap(\.self) + [secondary] + [note].compactMap(\.self)
            + buttons + [closeButton]
        for view in views { card.addSubview(view) }
        addSubview(card)
        for (index, button) in buttons.enumerated() { button.onClick = { onAnswer(index) } }
        closeButton.onClick = { onAnswer(0) }
        secondary.setAccessibilityElement(!content.secondary.isEmpty)
        title.accessibleText = content.spokenTitle
        text.accessibleText = content.spokenText
        secondary.accessibleText = content.spokenSecondary
        setAccessibilityLabel(content.spokenTitle ?? content.title)
        // It does the same as the first button, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        text.color = tokens.text.ns
        programList?.apply(theme)
        secondary.color = tokens.secondary.ns
        if let secondaryLeadIn { secondary.leadIn = (secondaryLeadIn, Fonts.alertText, tokens.text.ns) }
        note?.color = tokens.secondary.ns
        if let noteLeadIn { note?.leadIn = (noteLeadIn, Fonts.alertText, tokens.text.ns) }
        buttons.forEach { $0.apply(theme) }
        closeButton.apply(theme)
    }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        // A long title, or a third button, makes it wider. More text makes it taller.
        let lastSpacing = shape.lastButtonSpacing ?? shape.buttonSpacing
        let buttonsWidth = widths.reduce(shape.buttonSpacing * CGFloat(widths.count - 2) + lastSpacing, +)
        var size = shape.size
        size.width = max(size.width, D.margin + title.naturalWidth + D.titleToEdge, buttonsWidth + D.margin + shape.buttonsRight)
        // In a small window the title gives way, and not the X.
        size.width = min(size.width, max(shape.size.width, bounds.width - D.margin * 2))
        let width = size.width - D.margin * 2

        let secondaryWidth = min(width, shape.secondaryWidth ?? width)
        let noteWidth = min(width, shape.noteWidth ?? width)
        let bottomChrome = shape.textToButtons + D.buttonHeight + shape.buttonsBottom
        let maxHeight = max(0, bounds.height - D.margin * 2)

        if let programList {
            func pitchedHeight(_ label: TextLabel, width: CGFloat) -> CGFloat {
                if let pitch = shape.secondaryPitch { return CGFloat(label.lineCount(forWidth: width)) * pitch }
                return label.height(forWidth: width)
            }
            let secondaryHeight = pitchedHeight(secondary, width: secondaryWidth)
            let noteHeight = note.map { pitchedHeight($0, width: noteWidth) } ?? 0
            let headingHeight = text.height(forWidth: width)
            text.frame = CGRect(x: D.margin, y: D.programHeadingY, width: width, height: headingHeight)
            let listY = max(D.programListY, text.frame.maxY)
            let belowList = D.programListToText + secondaryHeight
                + (note != nil ? shape.lineSpacing + noteHeight : 0) + bottomChrome
            let availableList = max(0, maxHeight - listY - belowList)
            let listHeight = min(programList.naturalHeight, availableList)
            programList.frame = CGRect(x: D.margin, y: listY, width: width, height: listHeight)
            programList.layoutSubtreeIfNeeded()
            secondary.frame = CGRect(
                x: D.margin, y: programList.frame.maxY + D.programListToText,
                width: secondaryWidth, height: secondaryHeight
            )
            note?.frame = CGRect(
                x: D.margin, y: secondary.frame.maxY + shape.lineSpacing, width: noteWidth, height: noteHeight
            )
        } else {
            let secondaryHeight = secondary.height(forWidth: secondaryWidth)
            let noteHeight = note?.height(forWidth: noteWidth) ?? 0
            let naturalTextHeight = text.height(forWidth: width)
            let belowText = shape.lineSpacing + secondaryHeight
                + (note != nil ? shape.lineSpacing + noteHeight : 0) + bottomChrome
            let availableText = maxHeight - shape.textY - belowText
            let maxTextHeight = max(text.lineHeight, (availableText / text.lineHeight).rounded(.down) * text.lineHeight)
            text.frame = CGRect(x: D.margin, y: shape.textY, width: width, height: min(naturalTextHeight, maxTextHeight))
            // A long name takes more lines and pushes the text below.
            secondary.frame = CGRect(
                x: D.margin, y: max(shape.secondaryY, text.frame.maxY + shape.lineSpacing),
                width: secondaryWidth, height: secondaryHeight
            )
            note?.frame = CGRect(
                x: D.margin, y: secondary.frame.maxY + shape.lineSpacing, width: noteWidth, height: noteHeight
            )
        }
        let textEnd = (note ?? secondary).frame.maxY
        size.height = max(size.height, textEnd + bottomChrome)
        let cardX = ((bounds.width - size.width) / 2).rounded()
        let minY = D.margin, maxY = max(D.margin, bounds.height - D.margin - size.height)
        let centeredY = min(max(minY, ((bounds.height - size.height) / 2 - shape.aboveMiddle).rounded()), maxY)
        let cardY = cardYAvoidingTarget(
            centered: CGRect(x: cardX, y: centeredY, width: size.width, height: size.height),
            minY: minY, maxY: maxY
        )
        card.frame = CGRect(x: cardX, y: cardY, width: size.width, height: size.height)

        let highlight = Metrics.TerminalFrame.highlight
        let closeCenter = CGPoint(x: size.width - D.closeInset + D.close / 2, y: D.closeY + D.close / 2)
        closeButton.frame = CGRect(
            x: closeCenter.x - highlight.width / 2, y: closeCenter.y - highlight.height / 2,
            width: highlight.width, height: highlight.height
        )
        title.frame = CGRect(
            x: shape.titleX, y: D.titleY, width: closeButton.frame.minX - shape.titleX, height: title.height(forWidth: width)
        )
        var x = size.width - shape.buttonsRight - buttonsWidth
        for (index, (button, width)) in zip(buttons, widths).enumerated() {
            button.frame = CGRect(
                x: x, y: size.height - shape.buttonsBottom - D.buttonHeight, width: width, height: D.buttonHeight
            )
            x += width + (index == buttons.count - 2 ? lastSpacing : shape.buttonSpacing)
        }
    }

    /// Keeps the card centered unless it would cover the whole visible target terminal; then moves down or up just enough
    /// for the terminal's header (name and X) to show without leaving the window.
    private func cardYAvoidingTarget(centered: CGRect, minY: CGFloat, maxY: CGFloat) -> CGFloat {
        guard let target = targetRects?() else { return centered.minY }
        let visibleTarget = target.frame.intersection(bounds)
        guard !visibleTarget.isNull, !visibleTarget.isEmpty, centered.contains(visibleTarget) else {
            return centered.minY
        }
        guard target.header.minY >= 0, target.header.maxY <= bounds.height else { return centered.minY }
        let gap = Metrics.Dialog.targetGap
        let down: CGFloat? = {
            let withGap = (target.header.maxY + gap).rounded(.up)
            if withGap <= maxY { return withGap }
            let flush = target.header.maxY.rounded(.up)
            return flush <= maxY ? flush : nil
        }()
        let up: CGFloat? = {
            let withGap = (target.outline.minY - gap - centered.height).rounded(.down)
            if withGap >= minY { return withGap }
            let flush = (target.outline.minY - centered.height).rounded(.down)
            return flush >= minY ? flush : nil
        }()
        switch (down, up) {
        case (let d?, let u?):
            return abs(d - centered.minY) <= abs(centered.minY - u) ? d : u
        case (let d?, nil): return d
        case (nil, let u?): return u
        case (nil, nil): return centered.minY
        }
    }

    // MARK: Keyboard

    /// The keyboard starts at the button that changes nothing.
    override func takeKeyboard() { window?.makeFirstResponder(buttons[0]) }

    /// What the button in focus did not want, and it only wants Space. Return does not confirm: someone typing in the
    /// terminal could close it by accident.
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\u{1B}": return onAnswer(0)
        case "\t": return moveFocus(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        // Shift+Tab.
        case "\u{19}": return moveFocus(by: -1)
        default: break
        }
        guard let programList, programList.canScroll else { return }
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: programList.scroll(by: Metrics.Dialog.programRowHeight)
        case Direction.up.key: programList.scroll(by: -Metrics.Dialog.programRowHeight)
        case String(UnicodeScalar(NSPageDownFunctionKey)!): programList.scrollPage(down: true)
        case String(UnicodeScalar(NSPageUpFunctionKey)!): programList.scrollPage(down: false)
        case String(UnicodeScalar(NSHomeFunctionKey)!): programList.scroll(to: 0)
        case String(UnicodeScalar(NSEndFunctionKey)!): programList.scroll(to: .greatestFiniteMagnitude)
        default: break
        }
    }

    private func moveFocus(by step: Int) {
        let current = buttons.firstIndex { window?.firstResponder === $0 } ?? 0
        window?.makeFirstResponder(buttons[(current + step + buttons.count) % buttons.count])
    }
}

/// The dialog rectangle, with the header separated by a line.
final class DialogCard: NSView {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Dialog.shadow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        applyShadow(tokens, Metrics.Dialog.shadow)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(bounds, radius: Metrics.Dialog.radius, background: tokens.dialogBackground.ns, border: tokens.dialogBorder.ns)
        tokens.frameBorder.ns.setFill()
        CGRect(x: 0, y: Metrics.Dialog.header, width: bounds.width, height: Metrics.border).fill()
    }
}
