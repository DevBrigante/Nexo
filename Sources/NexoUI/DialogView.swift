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

    let allowsProjectSwitch: Bool
    let terminal: TerminalID?
    let hidesAreas: Bool
    let card: DialogCard
    let title: TextLabel
    let text: TextLabel
    let programList: ProgramListView?
    let releaseNotes: ReleaseNotesView?
    let blocksView: DialogBlocksView?
    var scrollArea: DialogListView? {
        if let programList { return programList }
        if let releaseNotes { return releaseNotes }
        return blocksView
    }
    private let updateBody: DialogContent.UpdateBody?
    let warning: TextLabel?
    let busyHint: TextLabel?
    let secondary: TextLabel
    let note: TextLabel?
    /// See `DialogContent.paragraphs`.
    let paragraphs: [(label: TextLabel, isCommand: Bool)]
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
        allowsProjectSwitch = content.allowsProjectSwitch
        shape = content.layout.shape
        terminal = content.terminal
        hidesAreas = content.hidesAreas
        secondaryLeadIn = content.secondaryLeadIn
        noteLeadIn = content.noteLeadIn
        self.onAnswer = onAnswer
        let tokens = Tokens.of(theme)
        let hasNotes = if case .found(let notes, _) = content.updateBody { !notes.isEmpty } else { false }
        // A list fades into a card of one color.
        card = DialogCard(theme: theme, isPlain: !content.programs.isEmpty || !content.blocks.isEmpty || hasNotes)
        title = TextLabel(content.title, font: content.layout.titleFont, color: tokens.text.ns)
        text = TextLabel(content.text, font: content.layout.textFont, color: tokens.text.ns, lines: content.textLines)
        programList = content.programs.isEmpty ? nil : ProgramListView(items: content.programs, theme: theme)
        blocksView = content.blocks.isEmpty ? nil : DialogBlocksView(blocks: content.blocks, theme: theme)
        updateBody = content.updateBody
        switch content.updateBody {
        case .found(let notes, let busy):
            releaseNotes = notes.isEmpty ? nil : ReleaseNotesView(notes: notes, theme: theme)
            busyHint = busy ? TextLabel(
                "Há programas rodando. O Nexo pergunta antes de encerrar.",
                font: Fonts.secondaryText, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines
            ) : nil
            warning = nil
        case .loss(let message):
            warning = message.map {
                TextLabel($0, font: Fonts.alertText, color: tokens.text.ns, lines: Metrics.Dialog.explanationLines)
            }
            releaseNotes = nil
            busyHint = nil
        case nil:
            warning = nil
            releaseNotes = nil
            busyHint = nil
        }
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
        paragraphs = content.paragraphs.map { paragraph in
            switch paragraph {
            case .support(let text, let spoken):
                let label = TextLabel(
                    DialogView.withWholeOptions(text), font: Fonts.secondaryText, color: tokens.secondary.ns,
                    lines: Metrics.Dialog.explanationLines
                )
                label.linePitch = Metrics.Dialog.paragraphPitch
                label.accessibleText = spoken ?? text
                return (label, false)
            case .command(let command): return (TextLabel(command, font: Fonts.command, color: tokens.text.ns), true)
            }
        }
        if !paragraphs.isEmpty { text.linePitch = Metrics.Dialog.paragraphPitch }
        buttons = content.buttons.map { ActionButton($0.title, style: $0.style, theme: theme) }
        for button in buttons { button.label.font = content.layout.buttonFont }
        widths = zip(content.buttons, buttons).map { content, button in
            let fitted = button.label.naturalWidth + Metrics.Dialog.buttonPadding * 2
            return max(content.width ?? Metrics.Dialog.minButtonWidth, fitted)
        }
        closeButton = IconButton(.close, size: Metrics.Dialog.close, label: content.buttons[0].title, theme: theme)
        super.init(theme: theme)
        let labels: [NSView?] = content.blocks.isEmpty
            ? [title, text, scrollArea, warning, secondary, note, busyHint]
            : [title, scrollArea]
        for case let view? in labels { card.addSubview(view) }
        for paragraph in paragraphs { card.addSubview(paragraph.label) }
        for button in buttons { card.addSubview(button) }
        card.addSubview(closeButton)
        addSubview(card)
        for (index, button) in buttons.enumerated() { button.onClick = { onAnswer(index) } }
        closeButton.onClick = { onAnswer(0) }
        for button in buttons { button.needsOwnClick = content.sends }
        closeButton.needsOwnClick = content.sends
        text.setAccessibilityElement(content.blocks.isEmpty)
        secondary.setAccessibilityElement(content.blocks.isEmpty && !content.secondary.isEmpty)
        title.accessibleText = content.spokenTitle
        text.accessibleText = content.spokenText
        secondary.accessibleText = content.spokenSecondary
        setAccessibilityLabel(content.spokenTitle ?? content.title)
        // It does the same as the first button, which would be read twice.
        closeButton.setAccessibilityElement(false)
    }

    /// A line may break after a hyphen, and the two halves of `--profile` would not be read as one word.
    private static func withWholeOptions(_ text: String) -> String { text.replacing("-", with: "-\u{FEFF}") }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        card.apply(theme)
        title.color = tokens.text.ns
        text.color = tokens.text.ns
        scrollArea?.apply(theme)
        warning?.color = tokens.text.ns
        busyHint?.color = tokens.secondary.ns
        secondary.color = tokens.secondary.ns
        if let secondaryLeadIn { secondary.leadIn = (secondaryLeadIn, Fonts.alertText, tokens.text.ns) }
        note?.color = tokens.secondary.ns
        if let noteLeadIn { note?.leadIn = (noteLeadIn, Fonts.alertText, tokens.text.ns) }
        for (label, isCommand) in paragraphs { label.color = (isCommand ? tokens.text : tokens.secondary).ns }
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

        if let updateBody {
            size.height = layoutUpdate(updateBody, width: width, maxHeight: maxHeight)
        } else if !paragraphs.isEmpty {
            size.height = max(size.height, (layoutParagraphs(width: width) + bottomChrome).rounded())
            let excess = size.height - (bounds.height - Metrics.AgentDialog.minMargin * 2)
            if excess > 0 {
                size.height = (layoutParagraphs(width: width, lift: min(excess, D.crowdedLift)) + bottomChrome).rounded()
            }
        } else if let blocksView {
            let blockMaxHeight = max(0, bounds.height - Metrics.AgentDialog.minMargin * 2)
            blocksView.measure(width: width)
            let availableBlocks = max(0, blockMaxHeight - shape.textY - bottomChrome)
            let blocksHeight = min(blocksView.naturalHeight, availableBlocks)
            blocksView.frame = CGRect(x: D.margin, y: shape.textY, width: width, height: blocksHeight)
            blocksView.layoutSubtreeIfNeeded()
            size.height = max(shape.size.height, (shape.textY + blocksHeight + bottomChrome).rounded(.toNearestOrEven))
        } else if let programList {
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
        if updateBody == nil, paragraphs.isEmpty, blocksView == nil {
            let textEnd = (note ?? secondary).frame.maxY
            size.height = max(size.height, textEnd + bottomChrome)
        }
        let cardX = ((bounds.width - size.width) / 2).rounded()
        let verticalMargin = (blocksView != nil || !paragraphs.isEmpty) && size.height > bounds.height - D.margin * 2
            ? Metrics.AgentDialog.minMargin : D.margin
        let minY = verticalMargin, maxY = max(verticalMargin, bounds.height - verticalMargin - size.height)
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

    /// One below the other, from the first line. Returns where the last one ends.
    private func layoutParagraphs(width: CGFloat, lift: CGFloat = 0) -> CGFloat {
        typealias D = Metrics.Dialog
        func height(_ label: TextLabel) -> CGFloat { CGFloat(label.lineCount(forWidth: width)) * D.paragraphPitch }
        text.frame = CGRect(x: D.margin, y: shape.textY - lift, width: width, height: height(text))
        var y = max(shape.secondaryY - lift, text.frame.maxY + shape.lineSpacing), end = text.frame.maxY
        for (label, isCommand) in paragraphs {
            if isCommand {
                let line = label.font.pointSize * Metrics.Text.lineHeight
                label.place(x: D.margin, midY: y + line / 2, width: width, isExact: true)
                end = y + D.commandHeight
            } else {
                label.frame = CGRect(x: D.margin, y: y, width: width, height: height(label))
                end = label.frame.maxY
            }
            y = end + shape.lineSpacing
        }
        return end
    }

    /// Reserve the explanations and buttons first. Only the list can shrink in a short window.
    private func layoutUpdate(_ body: DialogContent.UpdateBody, width: CGFloat, maxHeight: CGFloat) -> CGFloat {
        typealias D = Metrics.Dialog
        typealias U = Metrics.Update
        func height(_ label: TextLabel?) -> CGFloat {
            guard let label else { return 0 }
            if label.linePitch != U.line { label.linePitch = U.line }
            return CGFloat(label.lineCount(forWidth: width)) * U.line
        }
        func place(_ label: NSView?, y: CGFloat, height: CGFloat) {
            label?.frame = CGRect(x: D.margin, y: y, width: width, height: height)
        }
        let secondaryHeight = height(secondary), noteHeight = height(note), hintHeight = height(busyHint)
        let content = secondaryHeight + U.supportGap + noteHeight + (busyHint == nil ? 0 : U.busyGap + hintHeight)
        let buttons = D.buttonHeight + shape.buttonsBottom
        let heading = height(text)
        place(text, y: programList == nil ? shape.textY : D.programHeadingY, height: heading)
        let minimum: CGFloat, bottom: CGFloat
        var y = max(shape.secondaryY, text.frame.maxY + U.warningGap)
        switch body {
        case .found:
            minimum = U.plainHeight
            bottom = content + U.notesToButtons + buttons
            if let releaseNotes {
                releaseNotes.measure(width: width)
                let available = max(0, maxHeight - y - U.notesGap - bottom)
                place(releaseNotes, y: y, height: min(available, releaseNotes.naturalHeight))
                y = releaseNotes.frame.maxY + U.notesGap
            }
        case .loss:
            minimum = U.unsavedHeight
            bottom = content + U.lossToButtons + buttons
            if let programList {
                let extra = warning == nil ? 0 : height(warning) + U.warningGap
                let available = max(0, maxHeight - D.programListY - U.programGap - extra - bottom)
                place(programList, y: D.programListY, height: min(programList.naturalHeight, available))
                y = programList.frame.maxY + U.programGap
                place(warning, y: y, height: height(warning))
                y += extra
            }
        }
        scrollArea?.layoutSubtreeIfNeeded()
        place(secondary, y: y, height: secondaryHeight)
        place(note, y: secondary.frame.maxY + U.supportGap, height: noteHeight)
        place(busyHint, y: y + content - hintHeight, height: hintHeight)
        return max(minimum, (y + bottom).rounded())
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
        guard let programList = scrollArea, programList.canScroll,
              (updateBody == nil && blocksView == nil) || window?.firstResponder === programList else { return }
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: programList.scroll(by: programList.step)
        case Direction.up.key: programList.scroll(by: -programList.step)
        case String(UnicodeScalar(NSPageDownFunctionKey)!): programList.scrollPage(down: true)
        case String(UnicodeScalar(NSPageUpFunctionKey)!): programList.scrollPage(down: false)
        case String(UnicodeScalar(NSHomeFunctionKey)!): programList.scroll(to: 0)
        case String(UnicodeScalar(NSEndFunctionKey)!): programList.scroll(to: .greatestFiniteMagnitude)
        default: break
        }
    }

    private func moveFocus(by step: Int) {
        var stops: [NSView] = buttons
        if (updateBody != nil || blocksView != nil), let scrollArea, scrollArea.canScroll { stops.append(scrollArea) }
        let current = stops.firstIndex { window?.firstResponder === $0 } ?? 0
        window?.makeFirstResponder(stops[(current + step + stops.count) % stops.count])
    }
}

/// The rectangle of a dialog.
final class DialogCard: NSView {
    /// Of one color, for what paints its own rows with that color.
    private let isPlain: Bool
    /// The title is apart from the rest by a line.
    private let hasHeader: Bool
    private var tokens: Tokens

    init(theme: Theme, isPlain: Bool = false, hasHeader: Bool = false) {
        self.isPlain = isPlain
        self.hasHeader = hasHeader
        tokens = .of(theme)
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        castShadow()
        needsDisplay = true
    }

    private var surface: Surface {
        var options = DisplayOptions.current
        if isPlain { options.reducesTransparency = true }
        return .of(.menu, tokens.theme, options: options)
    }

    private func castShadow() { castShadow(surface.shadow, radius: Metrics.Dialog.radius) }

    override func setFrameSize(_ newSize: NSSize) {
        let changes = newSize != frame.size
        super.setFrameSize(newSize)
        guard changes else { return }
        castShadow()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        surface.draw(in: bounds, radius: Metrics.Dialog.radius, context: context)
        guard hasHeader else { return }
        tokens.frameBorder.ns.setFill()
        CGRect(x: 0, y: Metrics.Dialog.header, width: bounds.width, height: Metrics.border).fill()
    }
}
