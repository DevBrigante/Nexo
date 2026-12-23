import AppKit
import NexoProtocol

@MainActor
protocol Clipboard: AnyObject {
    var text: String? { get set }
}

final class SystemClipboard: Clipboard {
    var text: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
        }
    }
}

/// Draws a terminal screen and takes its keyboard and mouse.
///
/// The drawing is ours, not the SwiftTerm view, because the line is 19 pt tall and the grid must not depend on the frame.
/// Scrolling and pinching are not handled here: on the canvas they never belong to the terminal.
final class TerminalSurface: NSView {
    var onInput: ((Data) -> Void)?
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    private(set) var screen: TerminalScreen
    private var theme: Theme
    private let clipboard: any Clipboard
    private var markedText = ""
    /// What the key being handled by the input method means to the program, if it turns out not to be text.
    private var pendingKey: Data?
    private var selection: (start: TerminalScreen.Position, end: TerminalScreen.Position, text: String)?
    /// Where the selection in progress started. `nil` while the mouse belongs to the program.
    private var anchor: TerminalScreen.Position?
    /// The last cell the program was told about.
    private var reportedPosition: TerminalScreen.Position?

    init(grid: Grid, theme: Theme, clipboard: any Clipboard) {
        screen = TerminalScreen(grid: grid, palette: TerminalPalette.of(theme))
        self.theme = theme
        self.clipboard = clipboard
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many cells fit in a surface of this size.
    static func grid(for size: CGSize) -> Grid {
        let margins = Metrics.Terminal.margin * 2
        return Grid(
            columns: Int((size.width - margins) / cellWidth),
            rows: Int((size.height - margins) / Metrics.Terminal.lineHeight)
        )
    }

    static var cellWidth: CGFloat {
        ("0" as NSString).size(withAttributes: [.font: Fonts.terminal]).width
    }

    // MARK: Content

    func show(snapshot: Data) {
        screen.restart(with: snapshot)
        contentChanged()
    }

    func show(output: Data) {
        screen.feed(output)
        contentChanged()
    }

    func apply(_ updated: Theme) {
        theme = updated
        screen.apply(TerminalPalette.of(updated))
        needsDisplay = true
    }

    private func contentChanged() {
        // If the selected text moved or is gone, copying would take something else.
        if let current = selection, screen.text(from: current.start, to: current.end) != current.text { selection = nil }
        needsDisplay = true
    }

    override func accessibilityValue() -> Any? {
        let end = TerminalScreen.Position(row: screen.grid.rows - 1, column: screen.grid.columns - 1)
        return screen.text(from: .init(row: 0, column: 0), to: end)
    }

    // MARK: Drawing

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private func rect(row: Int, column: Int, columns: Int = 1) -> CGRect {
        CGRect(
            x: Metrics.Terminal.margin + CGFloat(column) * Self.cellWidth,
            y: Metrics.Terminal.margin + CGFloat(row) * Metrics.Terminal.lineHeight,
            width: CGFloat(columns) * Self.cellWidth,
            height: Metrics.Terminal.lineHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let tokens = Tokens.of(theme)
        screen.colors.background.ns.setFill()
        bounds.fill()

        for row in 0..<screen.grid.rows {
            let cells = screen.row(row)
            drawBackgrounds(cells, row, tokens)
            drawTexts(cells, row, context)
        }
        drawCursor(context)

        tokens.frameBorder.ns.setFill()
        let border = Metrics.border
        CGRect(x: 0, y: 0, width: border, height: bounds.height).fill()
        CGRect(x: bounds.width - border, y: 0, width: border, height: bounds.height).fill()
    }

    private func drawBackgrounds(_ cells: [TerminalScreen.Cell], _ row: Int, _ tokens: Tokens) {
        for (column, cell) in cells.enumerated() {
            if let background = cell.background {
                background.ns.setFill()
                rect(row: row, column: column).fill()
            }
            if let selection, (selection.start...selection.end).contains(.init(row: row, column: column)) {
                tokens.terminalSelection.ns.setFill()
                rect(row: row, column: column).fill()
            }
        }
    }

    private func drawTexts(_ cells: [TerminalScreen.Cell], _ row: Int, _ context: CGContext) {
        var column = 0
        while column < cells.count {
            let first = cells[column]
            var end = column + 1
            // Plain letters of the same style are drawn together. The others may come from another font, with another width,
            // and each one has to start at its own cell.
            if Self.isPlain(first) {
                while end < cells.count, Self.isPlain(cells[end]), Self.sameStyle(first, cells[end]) { end += 1 }
            }
            let run = cells[column..<end]
            if run.contains(where: { !$0.isBlank || $0.underlined || $0.struckThrough }) {
                drawText(String(run.map(\.character)), style: first, row, column, context)
            }
            column = end
        }
    }

    private static func isPlain(_ cell: TerminalScreen.Cell) -> Bool {
        cell.width == 1 && cell.character.unicodeScalars.count == 1 && cell.character.unicodeScalars.first!.value < 0x250
    }

    private static func sameStyle(_ a: TerminalScreen.Cell, _ b: TerminalScreen.Cell) -> Bool {
        a.foreground == b.foreground && a.bold == b.bold && a.italic == b.italic && a.underlined == b.underlined
            && a.struckThrough == b.struckThrough
    }

    private func drawText(
        _ text: String, style: TerminalScreen.Cell, _ row: Int, _ column: Int, _ context: CGContext
    ) {
        let font = switch (style.bold, style.italic) {
        case (false, false): Fonts.terminal
        case (true, false): Fonts.terminalBold
        case (false, true): Fonts.terminalItalic
        case (true, true): Fonts.terminalBoldItalic
        }
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: style.foreground.ns]
        if style.underlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        let textLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))

        let rect = rect(row: row, column: column, columns: text.count)
        let slack = (rect.height - font.ascender + font.descender) / 2
        // Flipping the context, and not the text matrix, keeps the italic leaning to the right.
        context.saveGState()
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.minX, ty: rect.minY + slack + font.ascender))
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(textLine, context)
        context.restoreGState()
        if style.struckThrough {
            style.foreground.ns.setFill()
            CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: Metrics.Terminal.strikethrough).fill()
        }
    }

    private func drawCursor(_ context: CGContext) {
        let position = screen.cursor
        let cells = screen.row(position.row)
        guard position.column < cells.count else { return }
        var cell = cells[position.column]
        let rect = rect(row: position.row, column: position.column, columns: max(cell.width, 1))

        if !markedText.isEmpty {
            // The accent or composition in progress has not gone to the program yet.
            cell.foreground = screen.colors.text
            cell.underlined = true
            screen.colors.background.ns.setFill()
            CGRect(x: rect.minX, y: rect.minY, width: rect.width * CGFloat(markedText.count), height: rect.height).fill()
            drawText(markedText, style: cell, position.row, position.column, context)
            return
        }
        guard screen.modes.cursorVisible else { return }
        screen.colors.cursor.ns.setFill()
        switch screen.modes.cursorShape {
        case .bar:
            // Over a letter the bar gets thinner, so it does not cover it.
            let width = cell.isBlank ? Metrics.Terminal.cursorWidth : Metrics.Terminal.cursorWidthOverText
            CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height).fill()
        case .underline:
            let height = Metrics.Terminal.cursorWidthOverText
            CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height).fill()
        case .block:
            rect.fill()
            cell.foreground = screen.colors.background
            if !cell.isBlank { drawText(String(cell.character), style: cell, position.row, position.column, context) }
        }
    }

    // MARK: Focus and keyboard

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        onFocusChange?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        unmarkText()
        onFocusChange?(false)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let bytes = TerminalKeyboard.bytes(for: event, modes: screen.modes)
        if let bytes, markedText.isEmpty { return send(bytes) }
        // With an accent or a composition in progress, the input method sees the key first: Return may only confirm it.
        pendingKey = bytes
        interpretKeyEvents([event])
        pendingKey = nil
    }

    /// Called for a key the input method did not use. Also keeps the Mac from beeping.
    override func doCommand(by selector: Selector) {
        guard let bytes = pendingKey else { return }
        pendingKey = nil
        if hasMarkedText() { insertText(markedText, replacementRange: markedRange()) }
        send(bytes)
    }

    private func send(_ bytes: Data) {
        NSCursor.setHiddenUntilMouseMoves(true)
        onInput?(bytes)
    }

    // MARK: Mouse and selection

    private func position(_ event: NSEvent) -> TerminalScreen.Position {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(((point.y - Metrics.Terminal.margin) / Metrics.Terminal.lineHeight).rounded(.down))
        let column = Int(((point.x - Metrics.Terminal.margin) / Self.cellWidth).rounded(.down))
        return .init(
            row: min(max(row, 0), screen.grid.rows - 1),
            column: min(max(column, 0), screen.grid.columns - 1)
        )
    }

    /// Hands the event to the program, if it asked for events like this. Returns whether it did.
    @discardableResult
    private func report(
        _ action: TerminalScreen.MouseAction, _ button: TerminalScreen.MouseButton, _ event: NSEvent
    ) -> Bool {
        let position = position(event), point = convert(event.locationInWindow, from: nil)
        // To the program, the mouse moves from cell to cell.
        if action == .move, position == reportedPosition { return true }
        let margin = Metrics.Terminal.margin, modifiers = event.modifierFlags
        guard let bytes = screen.mouseReport(
            action, button, at: position, point: CGPoint(x: point.x - margin, y: point.y - margin),
            shift: modifiers.contains(.shift), option: modifiers.contains(.option), control: modifiers.contains(.control)
        ) else { return false }
        reportedPosition = position
        onInput?(bytes)
        return true
    }

    /// With Shift the mouse always selects, as in other terminals. Without it, the program that asked for the mouse gets it.
    override func mouseDown(with event: NSEvent) {
        onClick?()
        selection = nil
        needsDisplay = true
        if event.modifierFlags.contains(.shift) || !report(.press, .left, event) { anchor = position(event) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else {
            report(.move, .left, event)
            return
        }
        let moving = position(event)
        let start = min(anchor, moving), end = max(anchor, moving)
        selection = (start, end, screen.text(from: start, to: end))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if anchor == nil { report(.release, .left, event) }
        anchor = nil
    }

    override func rightMouseDown(with event: NSEvent) { report(.press, .right, event) }
    override func rightMouseDragged(with event: NSEvent) { report(.move, .right, event) }
    override func rightMouseUp(with event: NSEvent) { report(.release, .right, event) }

    override func otherMouseDown(with event: NSEvent) { reportMiddle(.press, event) }
    override func otherMouseDragged(with event: NSEvent) { reportMiddle(.move, event) }
    override func otherMouseUp(with event: NSEvent) { reportMiddle(.release, event) }

    /// macOS calls every button after the second "other", and the middle one is number 2.
    private func reportMiddle(_ action: TerminalScreen.MouseAction, _ event: NSEvent) {
        if event.buttonNumber == 2 { report(action, .middle, event) }
    }

    override func mouseMoved(with event: NSEvent) { report(.move, .none, event) }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeWhenFirstResponder, .inVisibleRect], owner: self
        ))
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selection?.text, !text.isEmpty else { return }
        clipboard.text = text
    }

    @objc func paste(_ sender: Any?) {
        guard let text = clipboard.text, !text.isEmpty else { return }
        send(TerminalKeyboard.paste(text, modes: screen.modes))
    }
}

/// The macOS input method: accents, dead keys, emoji and dictation.
extension TerminalSurface: @preconcurrency NSTextInputClient {
    private func plainText(_ text: Any) -> String {
        (text as? NSAttributedString)?.string ?? text as? String ?? ""
    }

    func insertText(_ text: Any, replacementRange: NSRange) {
        unmarkText()
        let text = plainText(text)
        if !text.isEmpty { send(Data(text.utf8)) }
    }

    func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = plainText(text)
        needsDisplay = true
    }

    func unmarkText() {
        markedText = ""
        needsDisplay = true
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: markedText.utf16.count) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange { NSRange(location: markedText.utf16.count, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let cursor = screen.cursor
        let inWindow = convert(rect(row: cursor.row, column: cursor.column), to: nil)
        return window?.convertToScreen(inWindow) ?? inWindow
    }
}
