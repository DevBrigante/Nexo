import Foundation
import NexoProtocol
import NexoTerminal
import SwiftTerm

/// The screenless terminal the service keeps for each shell. The only service file that knows SwiftTerm.
///
/// Only it answers the programs' queries. So an agent does not hang with the window closed, and with two windows
/// open the response does not arrive twice.
///
/// An engine shows only the screen in use. While a program works on the alternate screen, `main` stands still with the
/// ordinary text, and a second engine follows the program. So both screens can always be read.
final class TerminalEmulator {
    private let main: SwiftTerm.Terminal
    /// Always on its own alternate screen. Created for the first program that uses it, and kept for the next ones.
    private var alternate: SwiftTerm.Terminal?
    private let responses: Responses
    private let onResponse: (Data) -> Void
    private var splitter = SequenceSplitter()
    private var textLimit = CellTextLimit()
    private var modes = ModeTracker()
    /// Those the engine out of use still has.
    private var stoppedModes = ModeTracker()
    /// `nil` until the first window reports the theme. Without it, there is nothing to answer.
    private var colors: TerminalColors?
    private var grid: Grid

    /// The one of the screen in use, and the only one that answers.
    private var engine: SwiftTerm.Terminal {
        if modes.screen == .alternate, let alternate { alternate } else { main }
    }

    init(grid: Grid, palette: Palette?, onResponse: @escaping (Data) -> Void) {
        responses = Responses()
        self.onResponse = onResponse
        colors = palette.map(TerminalColors.init)
        self.grid = grid
        main = Self.engine(grid, history: historyLines, palette, responses)
        responses.onSend = onResponse
    }

    private static func engine(_ grid: Grid, history: Int, _ palette: Palette?, _ responses: Responses) -> SwiftTerm.Terminal {
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = history
        let engine = SwiftTerm.Terminal(delegate: responses, options: options)
        // As the window starts. Without it, a new engine has no tab stops past column 80.
        engine.feed(text: fullReset)
        if let palette { engine.updateColorScheme(palette.scheme, notify: false) }
        return engine
    }

    /// Interprets the program output and returns what should reach the windows: without color queries, title, clipboard,
    /// notifications or what Nexo does not do, and always with whole sequences.
    func feed(_ bytes: Data) -> Data {
        var forWindows = Data()
        splitter.split(bytes) { piece in
            switch piece {
            case .text(let text):
                textLimit.pass(text, cellSize: { cellSize }) { fitting in
                    for piece in fitting.piecesForEngine { engine.feed(buffer: piece) }
                    forWindows.append(contentsOf: fitting)
                }
                modes.observe(text: text)
            case .other(let sequence):
                if sequence.elementsEqual([0x1B, UInt8(ascii: "c")]) {
                    settleMain()
                    alternate = nil
                    stoppedModes = ModeTracker()
                    main.feed(text: Self.fullReset)
                } else {
                    engine.feed(buffer: sequence)
                }
                modes.observe(sequence)
                forWindows.append(contentsOf: sequence)
                textLimit.cursorMayHaveMoved()
            case .csi(let sequence):
                if Self.isExtendedKeyboard(sequence) || (colors == nil && Self.asksThemePreference(sequence)) { return }
                for step in modes.steps(of: sequence) {
                    follow(step)
                    forWindows.append(contentsOf: step)
                }
                textLimit.cursorMayHaveMoved()
            case .osc(let content, let terminator):
                interpret(content, terminator, &forWindows)
            }
        }
        return forWindows
    }

    /// By itself, the engine would keep the cursor hidden and some modes on. The window does the same.
    private static let fullReset = "\u{1B}c\u{1B}[H\u{1B}[?25h\u{1B}[0 q\u{1B}[?45;1004;1045l"

    // MARK: The two screens

    private func follow(_ sequence: ArraySlice<UInt8>) {
        switch modes.screenChange(sequence) {
        case .enter(let savesCursor):
            if savesCursor { main.feed(text: "\u{1B}7") }
            handOver(from: main, to: alternate ?? newAlternate(), .alternate, placingCursor: true)
            modes.observe(sequence)
        case .leave(let clears, let restoresCursor):
            guard let left = alternate else { return }
            settleMain()
            // A restored cursor has its own place.
            handOver(from: left, to: main, .main, placingCursor: !restoresCursor)
            if restoresCursor { main.feed(text: "\u{1B}8") }
            if clears { left.feed(text: "\u{1B}[?1047l\u{1B}[?47h") }
            modes.observe(sequence)
        case nil:
            engine.feed(buffer: sequence)
            modes.observe(sequence)
        }
    }

    private func newAlternate() -> SwiftTerm.Terminal {
        let engine = Self.engine(grid, history: 0, colors?.palette, responses)
        engine.feed(text: "\u{1B}[?47h")
        alternate = engine
        return engine
    }

    /// The two screens share the cursor, the colors and the modes.
    private func handOver(
        from previous: SwiftTerm.Terminal, to next: SwiftTerm.Terminal, _ screen: ModeTracker.Screen, placingCursor: Bool
    ) {
        let cursor = cursor(of: previous), pen = previous.currentAttribute
        var state = modes.handover(
            to: screen, from: stoppedModes, position: placingCursor ? place(cursor, over: next) : "",
            pen: pen == next.currentAttribute && !cursor.pendingWrap ? "" : pen.sgrSequence
        )
        // The first six bits are the mouse mode and its encoding.
        if (previous.hostPointerModes ^ next.hostPointerModes) & 0x3F != 0 {
            state += "\u{1B}[?1000l\u{1B}[?1006l" + mouseModes(of: previous)
        }
        // Turning on some modes makes the engine report something, and the program was already told.
        responses.isMuted = true
        next.feed(text: state)
        responses.isMuted = false
        stoppedModes = modes
    }

    /// As in the window, the main screen only takes a new size when it is shown again.
    private func settleMain() {
        if main.cols != grid.columns || main.rows != grid.rows { main.resize(cols: grid.columns, rows: grid.rows) }
    }

    func resize(_ grid: Grid) {
        self.grid = grid
        if modes.screen == .main {
            main.wrapCursorLine(columns: grid.columns)
            settleMain()
        }
        alternate?.resize(cols: grid.columns, rows: grid.rows)
        textLimit.cursorMayHaveMoved()
    }

    // MARK: What the engine would answer, and Nexo does not do

    /// The Kitty keyboard protocol, `CSI ? u` and its variants with `<`, `=` and `>`. The window only sends the classic
    /// keys, and a program that believed otherwise would wait for a Shift+Enter that never comes. The plain `CSI u`
    /// restores the cursor.
    private static func isExtendedKeyboard(_ csi: ArraySlice<UInt8>) -> Bool {
        csi.last == UInt8(ascii: "u") && csi.dropFirst(2).first.map { (0x3C...0x3F).contains($0) } == true
    }

    /// `CSI ? 996 n`. Before the first window there is no theme, and the engine would say it is dark.
    private static func asksThemePreference(_ csi: ArraySlice<UInt8>) -> Bool {
        guard csi.last == UInt8(ascii: "n"), csi.dropFirst(2).first == UInt8(ascii: "?") else { return false }
        return Int(String(decoding: csi.dropFirst(3).prefix { (0x30...0x39).contains($0) }, as: UTF8.self)) == 996
    }

    /// How much text the cell that takes the next accent already has.
    private var cellSize: Int {
        let engine = engine
        let (column, row) = engine.getCursorLocation()
        guard let line = engine.getLine(row: row) else { return 0 }
        return CellTextLimit.cellSize(
            cursor: column, columns: line.count, isSecondHalf: { line[$0].width == 0 },
            size: { engine.getText(for: line[$0]).unicodeScalars.count }, pendingWrap: { engine.pendingWrap }
        )
    }

    private func interpret(_ content: ArraySlice<UInt8>, _ terminator: [UInt8], _ forWindows: inout Data) {
        let before = colors?.changeCount
        for response in colors?.interpret(osc: content) ?? [] {
            onResponse(Data("\u{1B}]\(response)".utf8) + terminator)
        }
        guard colors?.changeCount != before else { return }
        forWindows.append(contentsOf: Array("\u{1B}]".utf8) + content + terminator)
    }

    /// Tells the program that asked to know about theme changes. Only at the end, because it may query the colors at once.
    func apply(_ palette: Palette) {
        if colors?.palette == palette { return }
        if colors == nil {
            colors = TerminalColors(palette: palette)
        } else {
            colors?.apply(palette)
        }
        for engine in [main, alternate].compactMap(\.self) { engine.updateColorScheme(palette.scheme, notify: false) }
        engine.notifyColorScheme()
    }

    // MARK: Snapshot

    /// Bytes that recreate history, both screens, colors, cursors and modes in a new terminal with the same grid.
    /// Palette colors go by index, so the history also changes with the theme.
    func snapshot(limit: Int = Frame.serviceToWindowLimit - Frame.idSize) -> Data {
        settleMain()
        let engine = engine
        let opening = colors?.overrideSequences ?? Data()
        let mainState = state(of: main, .main)
        let closing = modes.restoring(
            margins: margins(of: engine), position: place(cursor(of: engine), over: engine, inUse: true),
            pen: Self.pen(engine.currentAttribute)
        ) + mouseModes(of: engine)
        var available = limit - opening.count - mainState.utf8.count - closing.utf8.count

        // The screens matter more than the history, so they come first when there is not enough room for everything.
        guard modes.screen == .alternate, let alternate else {
            let hidden = hiddenAlternate(&available)
            return opening + draw(allLines(), &available) + hidden + Data((mainState + closing).utf8)
        }
        // The cursor left on the main screen still counts if the size changes.
        let (column, row) = main.getCursorLocation()
        let entering = mainState + margins(of: main) + "\u{1B}[\(row + 1);\(column + 1)H\u{1B}[?47h"
            // The alternate screen starts without modes too.
            + (modes.hasMargins ? "\u{1B}[?69l" : "") + "\u{1B}[H"
        let alternateState = state(of: alternate, .alternate)
        available -= entering.utf8.count - mainState.utf8.count + alternateState.utf8.count
        let alternateLines = draw(Self.visibleLines(of: alternate), &available)
        return opening + draw(allLines(), &available) + Data(entering.utf8) + alternateLines + Data((alternateState + closing).utf8)
    }

    /// The mode 47 leaves the alternate screen without clearing it, and going back finds what was there.
    private func hiddenAlternate(_ available: inout Int) -> Data {
        guard let alternate else { return Data() }
        let lines = Self.visibleLines(of: alternate), state = state(of: alternate, .alternate)
        guard !state.isEmpty || lines.contains(where: { !draw($0).isEmpty }) else { return Data() }
        // The cursor goes along, and must not take there the pending wrap of a full line.
        let entering = "\u{1B}[H\u{1B}[?47h", leaving = state + "\u{1B}[?47l"
        available -= entering.utf8.count + leaving.utf8.count
        return Data(entering.utf8) + draw(lines, &available) + Data(leaving.utf8)
    }

    /// What each screen has of its own besides the text: scroll region, tab stops and saved cursor.
    private func state(of engine: SwiftTerm.Terminal, _ screen: ModeTracker.Screen) -> String {
        let buffer = engine.buffer
        var state = ""
        if buffer.scrollTop != 0 || buffer.scrollBottom != grid.rows - 1 {
            state += "\u{1B}[\(buffer.scrollTop + 1);\(buffer.scrollBottom + 1)r"
        }
        // SwiftTerm keeps them in an internal field.
        let tabStops = (Mirror(reflecting: buffer).descendant("tabStops") as? [Bool] ?? []).prefix(grid.columns)
        if tabStops.enumerated().contains(where: { $1 != ($0 % 8 == 0) }) {
            state += "\u{1B}[3g" + tabStops.indices.filter { tabStops[$0] }.map { "\u{1B}[1;\($0 + 1)H\u{1B}H" }.joined()
        }
        let saved = modes.savedCursor(on: screen)
        if saved != ModeTracker.SavedCursor() || buffer.savedX != 0 || buffer.savedY != 0 || !buffer.savedAttr.isDefault {
            let cursor = Cursor(
                // After a new size it may be outside the screen, and restoring brings it back.
                column: min(max(buffer.savedX, 0), grid.columns - 1), row: min(max(buffer.savedY, 0), grid.rows - 1),
                pendingWrap: Self.flag("savedPendingWrap", of: buffer)
            )
            state += ModeTracker.saving(saved, position: place(cursor, over: engine), pen: Self.pen(buffer.savedAttr))
            if cursor.pendingWrap, let line = engine.getLine(row: cursor.row), !Self.hasText(line[cursor.column]) {
                // The line changed since, and placing the cursor wrote a space at its end.
                state += "\u{1B}[\(cursor.row + 1);\(cursor.column + 1)H\(line[cursor.column].attribute.sgrSequence)\u{1B}[X\u{1B}[m"
            }
        }
        return state
    }

    private func margins(of engine: SwiftTerm.Terminal) -> String {
        modes.hasMargins ? "\u{1B}[?69h\u{1B}[\(engine.buffer.marginLeft + 1);\(engine.buffer.marginRight + 1)s" : ""
    }

    // MARK: Lines

    private static func visibleLines(of engine: SwiftTerm.Terminal) -> [BufferLine] {
        (0..<engine.rows).compactMap { row in
            guard let line = engine.getLine(row: row), line.count > engine.cols else { return engine.getLine(row: row) }
            // The alternate screen keeps what no longer fits after it gets narrower.
            let visible = BufferLine(from: line)
            visible.resize(cols: engine.cols, fillData: .Null)
            return visible
        }
    }

    /// The history and the main screen.
    private func allLines() -> [BufferLine] {
        let count = main.getTopVisibleRow() + main.rows
        guard let first = firstStoredLine(count) else { return Self.visibleLines(of: main) }
        return (first..<(first + count)).compactMap { main.getScrollInvariantLine(row: $0) }
    }

    /// SwiftTerm numbers the lines from the start of the session and drops the old ones without saying how many.
    /// Those left form one contiguous block: a step of its size always hits one, and bisection finds the first.
    private func firstStoredLine(_ count: Int) -> Int? {
        func exists(_ line: Int) -> Bool { main.getScrollInvariantLine(row: line) != nil }
        let maxSteps = 1_000_000
        guard var found = (0..<maxSteps).lazy.map({ $0 * count }).first(where: exists) else { return nil }
        var missing = found - count
        while found - missing > 1 {
            let middle = (found + missing) / 2
            if middle >= 0, exists(middle) { found = middle } else { missing = middle }
        }
        return found
    }

    /// Bottom up: if not everything fits, the oldest lines are what stays out.
    private func draw(_ lines: [BufferLine], _ available: inout Int) -> Data {
        // For the position of the first line, when part of the screen stays out.
        available -= 16
        var parts: [[UInt8]] = []
        var next: BufferLine?
        for line in lines.reversed() {
            var bytes = draw(line)
            if let next { bytes += lineBreak(from: line, to: next) }
            if available < bytes.count { break }
            available -= bytes.count
            parts.append(bytes)
            next = line
        }
        let start = parts.count < min(lines.count, grid.rows) ? "\u{1B}[\(grid.rows - parts.count + 1);1H" : ""
        return Data(start.utf8) + Data(parts.reversed().joined())
    }

    /// Between two lines the terminal wrapped by itself there is no forced break, so the text stays whole.
    private func lineBreak(from line: BufferLine, to next: BufferLine) -> [UInt8] {
        guard Self.continues(line, on: next) else { return [0x0D, 0x0A] }
        // A line that comes in by scrolling is born painted with the background in use. If the next one starts with a
        // color, a plain space makes the wrap first, and the line is then written over it.
        return next[0].attribute.isDefault ? [] : [0x20, 0x0D]
    }

    private static func continues(_ line: BufferLine, on next: BufferLine) -> Bool {
        next.isWrapped && hasText(line[line.count - 1]) && hasText(next[0])
    }

    private static func hasText(_ cell: CharData) -> Bool {
        cell.width == 0 || cell.getCharacter() != "\0"
    }

    /// Each line starts and ends with the default colors, so it stands on its own when those above are cut.
    private func draw(_ line: BufferLine) -> [UInt8] {
        var end = line.count
        while end > 0, !Self.hasText(line[end - 1]), line[end - 1].attribute.isDefault { end -= 1 }

        var bytes: [UInt8] = []
        var current: Attribute?
        for column in 0..<end {
            let cell = line[column]
            // The second half of a wide character has nothing to write.
            if cell.width == 0 { continue }
            if cell.attribute != current, current != nil || !cell.attribute.isDefault {
                current = cell.attribute
                bytes += Array(cell.attribute.sgrSequence.utf8)
            }
            bytes += Array(Self.text(at: column, line).utf8)
        }
        if current?.isDefault == false { bytes += Array("\u{1B}[m".utf8) }
        return bytes
    }

    /// Nothing for the second half of a wide character, and a space for an empty cell or a character cut by the edge.
    private static func text(at column: Int, _ line: BufferLine) -> String {
        let cell = line[column]
        if cell.width == 0 { return "" }
        return hasText(cell) && column + Int(cell.width) <= line.count ? cell.getText() : " "
    }

    // MARK: Cursor, pen and mouse

    private struct Cursor {
        var column, row: Int
        /// The line is full, and only the next character wraps.
        var pendingWrap: Bool
    }

    /// SwiftTerm keeps some of the state in internal fields, and tells no other way that it is there.
    private static func flag(_ name: String, of object: Any) -> Bool {
        Mirror(reflecting: object).descendant(name) as? Bool ?? false
    }

    private func cursor(of engine: SwiftTerm.Terminal) -> Cursor {
        let (column, row) = engine.getCursorLocation()
        // Only at an edge can a wrap be pending. Without this information, the first letter after reopening would erase
        // the last one of the line.
        let isAtEdge = column == engine.cols - 1 || modes.hasMargins
        return Cursor(column: column, row: row, pendingWrap: isAtEdge && engine.pendingWrap)
    }

    /// Moves the cursor in a terminal that shows the same as this engine. Some states only come back by writing again what
    /// is already there.
    private func place(_ cursor: Cursor, over engine: SwiftTerm.Terminal, inUse: Bool = false) -> String {
        func move(to column: Int) -> String { "\u{1B}[\(cursor.row + 1);\(column + 1)H" }
        guard let line = engine.getLine(row: cursor.row), cursor.column < line.count else { return move(to: cursor.column) }
        if cursor.pendingWrap {
            let start = Self.firstHalf(cursor.column, line)
            return move(to: start) + Self.write(line, start...start)
        }
        guard inUse, awaitsRest(line, before: cursor.column, in: engine) else { return move(to: cursor.column) }
        // After a move, a character on its own does not take the rest either. In the first column, a mark that has nothing
        // to join is lost, but the next character is no longer on its own.
        return move(to: 0) + Self.write(line, 0...(cursor.column - 1), mark: "\u{200B}")
    }

    /// An emoji may still be missing a part, which only joins it if the cursor did not move since.
    private func awaitsRest(_ line: BufferLine, before column: Int, in engine: SwiftTerm.Terminal) -> Bool {
        guard column > 0, line[column].width != 0, !modes.hasMargins else { return false }
        let cell = line[Self.firstHalf(column - 1, line)]
        guard Self.hasText(cell), cell.getText().unicodeScalars.last?.isASCII == false else { return false }
        return !Self.flag("cursorStartsNewGrapheme", of: engine)
    }

    private static func firstHalf(_ column: Int, _ line: BufferLine) -> Int {
        var column = column
        while column > 0, line[column].width == 0 { column -= 1 }
        return column
    }

    private static func write(_ line: BufferLine, _ columns: ClosedRange<Int>, mark: String = "") -> String {
        var text = "", current: Attribute?, mark = mark
        for column in columns {
            let attribute = line[column].attribute
            if attribute != current { text += attribute.sgrSequence }
            current = attribute
            text += mark + Self.text(at: column, line)
            mark = ""
        }
        return text + "\u{1B}[m"
    }

    /// The colors and style the program keeps writing with, in a terminal that has the default ones.
    private static func pen(_ attribute: Attribute) -> String {
        // The engine starts with a reset, `ESC [ 0 ;`, which has nothing to do here.
        attribute.isDefault ? "" : "\u{1B}[" + attribute.sgrSequence.dropFirst(4)
    }

    private func mouseModes(of engine: SwiftTerm.Terminal) -> String {
        var modes: [Int] = []
        switch engine.mouseMode {
        case .off: break
        case .x10: modes.append(9)
        case .vt200: modes.append(1000)
        case .buttonEventTracking: modes.append(1002)
        case .anyEvent: modes.append(1003)
        }
        // SwiftTerm only tells the encoding of the mouse in bits 3 to 5 of this value.
        switch engine.hostPointerModes >> 3 & 7 {
        case 1: modes.append(1005)
        case 2: modes.append(1006)
        case 3: modes.append(1015)
        case 4: modes.append(1016)
        default: break
        }
        return modes.map { "\u{1B}[?\($0)h" }.joined()
    }

    // MARK: Text that outlives the shell

    /// Only text and line breaks. Below the ordinary text comes what a full-screen program was showing, because otherwise
    /// the conversation of an agent would be lost.
    func savedText(limit: Int = 4 << 20) -> Data {
        settleMain()
        var lines = Self.text(of: allLines())
        if modes.screen == .alternate, let alternate { lines += Self.text(of: Self.visibleLines(of: alternate)) }
        let text = Data(lines.joined(separator: "\n").utf8)
        guard text.count > limit else { return text }
        // What is left starts at a whole line or, if there is a single one, at a whole character.
        let end = text.suffix(limit)
        if let lineBreak = end.firstIndex(of: 0x0A) { return Data(end[(lineBreak + 1)...]) }
        return Data(end.drop { $0 & 0xC0 == 0x80 })
    }

    /// Lines the terminal wrapped by itself are one, and the empty ones at the end do not count.
    private static func text(of lines: [BufferLine]) -> [String] {
        var texts: [String] = []
        var previous: BufferLine?
        for line in lines {
            var end = line.count
            while end > 0, !hasText(line[end - 1]) { end -= 1 }
            let text = (0..<end).map { Self.text(at: $0, line) }.joined()
            if let previous, continues(previous, on: line) {
                texts[texts.count - 1] += text
            } else {
                texts.append(text)
            }
            previous = line
        }
        while texts.last?.allSatisfy(\.isWhitespace) == true { texts.removeLast() }
        return texts
    }

    /// Shows in gray the text of a shell that ended, and returns what should reach the windows. The file may have been
    /// edited: nothing in it is a control, besides the line break.
    func showPrevious(_ text: Data) -> Data {
        var shown = String.UnicodeScalarView()
        for scalar in String(decoding: text, as: UTF8.self).unicodeScalars {
            if scalar == "\n" {
                shown.append(contentsOf: "\r\n".unicodeScalars)
            } else if scalar.properties.generalCategory != .control {
                shown.append(scalar)
            }
        }
        return shown.isEmpty ? Data() : feed(Data((Self.previousPen + String(shown) + "\u{1B}[m").utf8))
    }

    /// Separates the text of the shell that ended from the one that starts, and returns what should reach the windows.
    func markRestored(at time: String) -> Data {
        let width = min(grid.columns, Self.markWidth)
        let mark = "── Sessão restaurada  ·  \(time) ".padding(toLength: width, withPad: "─", startingAt: 0)
        let isLineEmpty = main.getCursorLocation().x == 0
        return feed(Data(((isLineEmpty ? "" : "\r\n") + "\r\n" + Self.previousPen + mark + "\u{1B}[m\r\n\r\n").utf8))
    }

    /// ANSI 8 by index, so it follows the theme.
    private static let previousPen = "\u{1B}[90m"
    private static let markWidth = 43
}

private extension Palette {
    var scheme: TerminalColorScheme {
        background.brightness > text.brightness ? .light : .dark
    }
}

private extension ColorValue {
    /// Enough to tell which of two colors is lighter.
    var brightness: Int { 299 * Int(r) + 587 * Int(g) + 114 * Int(b) }
}

private extension Attribute {
    var isDefault: Bool {
        fg == .defaultColor && bg == .defaultColor && style.isEmpty && underlineStyle == .none && underlineColor == nil
    }
}

private final class Responses: TerminalDelegate {
    var onSend: ((Data) -> Void)?
    var isMuted = false

    func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        if !isMuted, !Self.isFocusReport(data) { onSend?(Data(data)) }
    }

    /// `CSI I` and `CSI O`. The engine says it has the focus as soon as a program asks to know, but only the window can
    /// tell, and reports each change by itself.
    private static func isFocusReport(_ data: ArraySlice<UInt8>) -> Bool {
        // The introducer takes one byte or two.
        data.count <= 3 && [UInt8(ascii: "I"), UInt8(ascii: "O")].contains(data.last)
    }
}
