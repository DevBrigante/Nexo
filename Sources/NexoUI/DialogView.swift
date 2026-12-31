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
    private let design: DialogContent.Layout
    /// Of the buttons, at the least, in the compact measures.
    private let widths: [CGFloat]
    /// The ones that the letters have now.
    private var shownMeasures: Metrics.Modal?
    private let secondaryLeadIn: String?
    private let noteLeadIn: String?
    private let onAnswer: (Int) -> Void

    init(_ content: DialogContent, theme: Theme, onAnswer: @escaping (Int) -> Void) {
        allowsProjectSwitch = content.allowsProjectSwitch
        design = content.layout
        widths = content.buttons.map { $0.width ?? Metrics.Dialog.minButtonWidth }
        terminal = content.terminal
        hidesAreas = content.hidesAreas
        secondaryLeadIn = content.secondaryLeadIn
        noteLeadIn = content.noteLeadIn
        self.onAnswer = onAnswer
        let tokens = Tokens.of(theme)
        // Until the first layout, which knows how tall the window is.
        let measures = Metrics.Modal.regular
        let font = measures.textFont
        card = DialogCard(theme: theme)
        title = TextLabel(content.title, font: measures.titleFont, color: tokens.text.ns)
        text = TextLabel(content.text, font: font, color: tokens.text.ns, lines: content.textLines)
        programList = content.programs.isEmpty ? nil : ProgramListView(items: content.programs, theme: theme)
        blocksView = content.blocks.isEmpty ? nil : DialogBlocksView(blocks: content.blocks, theme: theme)
        updateBody = content.updateBody
        switch content.updateBody {
        case .found(let notes, let busy):
            releaseNotes = notes.isEmpty ? nil : ReleaseNotesView(notes: notes, theme: theme)
            busyHint = busy ? TextLabel(
                "Há programas rodando. O Nexo pergunta antes de encerrar.",
                font: font, color: tokens.secondary.ns, lines: Metrics.Dialog.textLines
            ) : nil
            warning = nil
        case .loss(let message):
            warning = message.map {
                TextLabel($0, font: font, color: tokens.text.ns, lines: Metrics.Dialog.explanationLines)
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
            TextLabel(text, font: font, color: tokens.secondary.ns, lines: bodyLines)
        }
        secondary = small(content.secondary)
        note = content.note.map(small)
        paragraphs = content.paragraphs.map { paragraph in
            switch paragraph {
            case .support(let text, let spoken):
                let label = TextLabel(
                    DialogView.withWholeOptions(text), font: font, color: tokens.secondary.ns,
                    lines: Metrics.Dialog.explanationLines
                )
                label.accessibleText = spoken ?? text
                return (label, false)
            case .command(let command): return (TextLabel(command, font: measures.commandFont, color: tokens.text.ns), true)
            }
        }
        buttons = content.buttons.map { ActionButton($0.title, style: $0.style, theme: theme) }
        closeButton = IconButton(.close, size: Metrics.Modal.close, label: content.buttons[0].title, theme: theme)
        super.init(theme: theme)
        show(measures)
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
        note?.color = tokens.secondary.ns
        showLeadIns()
        for (label, isCommand) in paragraphs { label.color = (isCommand ? tokens.text : tokens.secondary).ns }
        buttons.forEach { $0.apply(theme) }
        closeButton.apply(theme)
    }

    private func showLeadIns() {
        let font = (shownMeasures ?? .regular).strongFont, color = tokens.text.ns
        if let secondaryLeadIn { secondary.leadIn = (secondaryLeadIn, font, color) }
        if let noteLeadIn { note?.leadIn = (noteLeadIn, font, color) }
    }

    /// The letters are other ones when the window gets low, or stops being so.
    private func show(_ measures: Metrics.Modal) {
        guard measures != shownMeasures else { return }
        shownMeasures = measures
        title.font = measures.titleFont
        text.font = measures.textFont(weight: design.textWeight)
        warning?.font = measures.strongFont
        for case let label? in [secondary, note, busyHint] { label.font = measures.textFont }
        for case let label? in [text, warning, secondary, note, busyHint] { label.linePitch = measures.textLine }
        for (label, isCommand) in paragraphs {
            label.font = isCommand ? measures.commandFont : measures.textFont
            if !isCommand { label.linePitch = measures.textLine }
        }
        for button in buttons { button.label.font = measures.buttonFont(button.style) }
        scrollArea?.measures = measures
        card.radius = measures.radius
        showLeadIns()
    }

    /// Something between the title and the buttons, and what separates it from what comes next.
    private struct Row {
        let view: NSView
        let width: CGFloat
        var height: CGFloat
        var gap: CGFloat
    }

    /// From the top to the bottom, for a card with this width. The list is as tall as all of it.
    private func rows(width: CGFloat) -> [Row] {
        let measures = measures
        func row(_ label: TextLabel, limit: CGFloat? = nil) -> Row {
            let width = min(width, limit.map(measures.line) ?? width)
            let lines = CGFloat(label.lineCount(forWidth: width))
            return Row(view: label, width: width, height: lines * measures.textLine, gap: measures.textGap)
        }
        var rows = [row(text)]
        if let scrollArea {
            scrollArea.measure(width: width)
            let gap = programList == nil ? measures.listGap : measures.rowsGap
            rows.append(Row(view: scrollArea, width: width, height: scrollArea.naturalHeight, gap: gap))
        }
        if let warning { rows.append(row(warning)) }
        for (label, isCommand) in paragraphs {
            rows.append(isCommand
                ? Row(view: label, width: width, height: measures.commandLine, gap: measures.subjectGap)
                : row(label))
        }
        rows.append(row(secondary, limit: design.secondaryWidth))
        if let note { rows.append(row(note, limit: design.noteWidth)) }
        if let busyHint { rows.append(row(busyHint)) }
        // What says nothing takes no room.
        for index in rows.indices where rows[index].height == 0 { rows[index].gap = 0 }
        return rows
    }

    private static func height(of rows: [Row]) -> CGFloat {
        let last = rows.last { $0.height > 0 }?.gap ?? 0
        return rows.reduce(-last) { $0 + $1.height + $1.gap }
    }

    /// The list gives way first. Without one, or when that is not enough, the longest text loses its last lines.
    private func fit(_ rows: inout [Row], in available: CGFloat) {
        var excess = Self.height(of: rows) - available
        guard excess > 0 else { return }
        if let index = rows.firstIndex(where: { $0.view === scrollArea }) {
            let given = min(excess, rows[index].height)
            rows[index].height -= given
            excess -= given
        }
        let line = measures.textLine
        while excess > 0, let index = rows.indices.max(by: { rows[$0].height < rows[$1].height }), rows[index].height > line {
            rows[index].height -= line
            excess -= line
        }
    }

    override func layout() {
        super.layout()
        typealias M = Metrics.Modal
        let measures = measures
        show(measures)
        let widths = zip(self.widths, buttons).map { width, button in
            max(measures.scaled(width), button.label.naturalWidth + measures.buttonPadding * 2)
        }
        let buttonsWidth = widths.reduce(M.buttonGap * CGFloat(widths.count - 1), +)
        let maxSize = CGSize(
            width: bounds.width - measures.windowMargin * 2, height: bounds.height - measures.windowMargin * 2
        )
        // A long title, or a third button, makes it wider. In a small window the title gives way, and not the X.
        let titleWidth = title.naturalWidth + measures.scaled(design.width) - measures.titleRoom(inCard: design.width)
        var width = min(max(measures.scaled(design.width), titleWidth, buttonsWidth + measures.margin * 2), maxSize.width)
        let around = measures.header + measures.bodyGap + measures.buttonHeight + measures.margin
        var rows = self.rows(width: width - measures.margin * 2)
        if scrollArea == nil, Self.height(of: rows) + around > maxSize.height {
            width = maxSize.width
            rows = self.rows(width: width - measures.margin * 2)
        }
        fit(&rows, in: maxSize.height - around)

        var y = measures.header
        for row in rows {
            if let label = row.view as? TextLabel, paragraphs.contains(where: { $0.label === label && $0.isCommand }) {
                label.place(x: measures.margin, midY: y + row.height / 2, width: row.width, isExact: true)
            } else {
                row.view.frame = CGRect(x: measures.margin, y: y, width: row.width, height: row.height)
            }
            y += row.height + row.gap
        }
        scrollArea?.layoutSubtreeIfNeeded()

        let size = CGSize(width: width.rounded(), height: (Self.height(of: rows) + around).rounded(.up))
        let minY = min(measures.windowMargin, max(0, (bounds.height - size.height) / 2)).rounded()
        let maxY = max(minY, bounds.height - minY - size.height)
        let centered = CGRect(
            x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width, height: size.height
        )
        card.frame = CGRect(
            x: centered.minX, y: cardYAvoidingTarget(centered: centered, minY: minY, maxY: maxY),
            width: size.width, height: size.height
        )
        closeButton.frame = closeFrame(inWidth: size.width)
        title.place(
            x: measures.margin, midY: measures.margin + measures.titleHeight / 2,
            width: closeButton.frame.minX - measures.margin
        )
        var x = size.width - measures.margin - buttonsWidth
        for (button, width) in zip(buttons, widths) {
            button.frame = CGRect(
                x: x, y: size.height - measures.margin - measures.buttonHeight, width: width, height: measures.buttonHeight
            )
            x += width + M.buttonGap
        }
        arrive(card)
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
    var radius = Metrics.Modal.regular.radius {
        didSet {
            guard radius != oldValue else { return }
            castShadow()
            needsDisplay = true
        }
    }
    private var tokens: Tokens

    init(theme: Theme, isPlain: Bool = false) {
        self.isPlain = isPlain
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

    private func castShadow() { castShadow(surface.shadow, radius: radius) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { castShadow() }
    }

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
        surface.draw(in: bounds, radius: radius, context: context)
    }
}
