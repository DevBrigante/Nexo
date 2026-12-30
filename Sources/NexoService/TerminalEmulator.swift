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
    /// What a program calls its window. Nexo shows it nowhere.
    var onTitle: ((String) -> Void)?
    private var splitter = SequenceSplitter()
    private var textLimit = CellTextLimit()
    private var modes = ModeTracker()
    /// Those the engine out of use still has.
    private var stoppedModes = ModeTracker()
    /// `nil` until the first window reports the theme. Without it, there is nothing to answer.
    private var colors: TerminalColors?
    private var grid: Grid
    /// Where the new shell starts, below the text of the one that ended, counted as in `screenTop`. Only while it opens, and
    /// `nil` in any other terminal.
    private var restoredEnd: Int?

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
        // Each delivery to the engine has a fixed cost, and colored output is made of tiny pieces.
        var pending: [UInt8] = []
        func deliverPending() {
            if pending.isEmpty { return }
            engine.feed(buffer: pending[...])
            forWindows.append(contentsOf: pending)
            pending.removeAll(keepingCapacity: true)
        }
        /// In the place of what the program sent, so the engine and the windows get the same.
        func rewrite(_ output: String) {
            var parts = SequenceSplitter()
            parts.split(output.utf8, take)
        }
        func take(_ piece: SequenceSplitter.Piece) {
            switch piece {
            case .text(let text):
                textLimit.pass(text, cellSize: {
                    deliverPending()
                    return cellSize
                }) { fitting in
                    for (index, piece) in fitting.piecesForEngine.enumerated() {
                        // The last byte of a character still goes in another delivery.
                        if index > 0 { deliverPending() }
                        pending += piece
                    }
                }
                modes.observe(text: text)
            case .other(let sequence):
                if sequence.elementsEqual([0x1B, UInt8(ascii: "c")]) {
                    deliverPending()
                    if restoredEnd == nil {
                        settleMain()
                        main.feed(text: Self.fullReset)
                        forWindows.append(contentsOf: sequence)
                    } else {
                        // The reset itself would take the history away. Each screen goes back to how it starts, and `CSI ? 1047 l`
                        // erases the alternate one.
                        if let alternate {
                            rewrite("\u{1B}[?47h")
                            rewrite(resetSequences(of: alternate) + "\u{1B}[?1047l")
                        }
                        rewrite(resetSequences(of: main) + "\u{1B}[H\u{1B}[2J")
                        deliverPending()
                        // `CSI ! p` takes the colors of the program away, and a full reset does not. After any OSC the windows show
                        // them again, and this one changes nothing.
                        forWindows.append(contentsOf: "\u{1B}]0;\u{07}".utf8)
                    }
                    alternate = nil
                    stoppedModes = ModeTracker()
                } else {
                    pending += sequence
                }
                modes.observe(sequence)
                textLimit.cursorMayHaveMoved()
            case .csi(let sequence):
                if Self.isExtendedKeyboard(sequence) || (colors == nil && Self.asksThemePreference(sequence)) { return }
                if sequence.last == UInt8(ascii: "m") {
                    // Colors change no mode and leave the cursor where it is, so what is known of its cell stays true.
                    pending += sequence
                    return
                }
                if restoredEnd != nil, let part = Self.erasedPart(sequence) {
                    if part == 3 { return }
                    deliverPending()
                    rewrite(movingRestoredUp(erasing: part))
                }
                for step in modes.steps(of: sequence) {
                    if let change = modes.screenChange(step) {
                        // What came before belongs to the engine of the screen that is left.
                        deliverPending()
                        follow(change, step)
                        forWindows.append(contentsOf: step)
                    } else {
                        pending += step
                        modes.observe(step)
                    }
                }
                textLimit.cursorMayHaveMoved()
            case .osc(let content, let terminator):
                // The engine has queries to answer too, and the order of the answers is the order of the queries.
                deliverPending()
                interpret(content, terminator, &forWindows)
            }
        }
        splitter.split(bytes, take)
        deliverPending()
        return forWindows
    }

    /// By itself, the engine would keep the cursor hidden and some modes on. The window does the same.
    private static let fullReset = "\u{1B}c\u{1B}[H\u{1B}[?25h\u{1B}[0 q\u{1B}[?45;1004;1045l"

    // MARK: The two screens

    private func follow(_ change: ModeTracker.ScreenChange, _ sequence: ArraySlice<UInt8>) {
        switch change {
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
        // In the window, turning the margins off takes away only those of the screen in use.
        let buffer = next.buffer, margins = (left: buffer.marginLeft, right: buffer.marginRight)
        next.feed(text: state)
        (buffer.marginLeft, buffer.marginRight) = (margins.left, margins.right)
        responses.isMuted = false
        stoppedModes = modes
    }

    /// As in the window, the main screen only takes a new size when it is shown again.
    private func settleMain() {
        guard main.cols != grid.columns || main.rows != grid.rows else { return }
        followingRestoredEnd { main.resize(cols: grid.columns, rows: grid.rows) }
    }

    func resize(_ grid: Grid) {
        self.grid = grid
        if modes.screen == .main {
            followingRestoredEnd { main.changeWidth(columns: grid.columns, rows: grid.rows) }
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
        if content.starts(with: "0;".utf8) || content.starts(with: "2;".utf8) {
            onTitle?(String(decoding: content.dropFirst(2), as: UTF8.self))
        }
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
            margins: modes.hasMargins ? margins(of: engine) : "", position: place(cursor(of: engine), over: engine, inUse: true),
            pen: Self.pen(engine.currentAttribute)
        ) + mouseModes(of: engine) + main.savedPosition
        var available = limit - opening.count - mainState.utf8.count - closing.utf8.count

        // The screens matter more than the history, so they come first when there is not enough room for everything.
        guard modes.screen == .alternate, let alternate else {
            let hidden = hiddenAlternate(&available)
            // Margins turned off on the other screen are still those of this one, and a restored cursor may turn them on.
            let areOff = hasMargins(main) && !modes.hasMargins
            let turnedOff = areOff ? "\u{1B}[H" + margins(of: main) + "\u{1B}[?47h\u{1B}[?69l\u{1B}[?47l" : ""
            available -= turnedOff.utf8.count
            return opening + draw(allLines(), &available) + hidden + Data((mainState + turnedOff + closing).utf8)
        }
        // The cursor left on the main screen still counts if the size changes.
        let (column, row) = main.getCursorLocation()
        // Also those that are off by now: a restored cursor may turn them on.
        let mainMargins = modes.hasMargins || hasMargins(main) ? margins(of: main) : ""
        let entering = mainState + mainMargins + "\u{1B}[\(row + 1);\(column + 1)H\u{1B}[?47h"
            // The alternate screen starts without modes too.
            + (mainMargins.isEmpty ? "" : "\u{1B}[?69l") + "\u{1B}[H"
        let alternateState = state(of: alternate, .alternate)
        available -= entering.utf8.count - mainState.utf8.count + alternateState.utf8.count
        let alternateLines = draw(Self.visibleLines(of: alternate), &available)
        return opening + draw(allLines(), &available) + Data(entering.utf8) + alternateLines + Data((alternateState + closing).utf8)
    }

    /// The mode 47 leaves the alternate screen without clearing it, and going back finds what was there.
    private func hiddenAlternate(_ available: inout Int) -> Data {
        guard let alternate else { return Data() }
        let lines = Self.visibleLines(of: alternate)
        let state = state(of: alternate, .alternate) + (hasMargins(alternate) ? margins(of: alternate) : "")
        var sequences: [Attribute: [UInt8]] = [:]
        guard !state.isEmpty || lines.contains(where: { !draw($0, &sequences).isEmpty }) else { return Data() }
        // The cursor goes along, and must not take there the pending wrap of a full line.
        let entering = "\u{1B}[H\u{1B}[?47h", leaving = state + "\u{1B}[?47l" + (hasMargins(alternate) ? "\u{1B}[?69l" : "")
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
        if let tabStops = changedTabStops(of: engine) { state += Self.setting(tabStops: tabStops) }
        let saved = modes.savedCursor(on: screen)
        // On the main screen, a new size also depends on whether a program saved one.
        let isSaved = screen == .main && buffer.hasSavedPosition
        if isSaved || saved != ModeTracker.SavedCursor() || buffer.savedX != 0 || buffer.savedY != 0 || !buffer.savedAttr.isDefault {
            let cursor = Cursor(
                // After a new size it may be outside the screen, and restoring brings it back.
                column: min(max(buffer.savedX, 0), grid.columns - 1), row: min(max(buffer.savedY, 0), grid.rows - 1),
                pendingWrap: Self.flag("savedPendingWrap", of: buffer)
            )
            state += ModeTracker.saving(saved, position: place(cursor, over: engine), pen: Self.pen(buffer.savedAttr))
        }
        return state
    }

    /// The columns with a tab stop, or `nil` when they are as in a new terminal: every 8 columns.
    private func changedTabStops(of engine: SwiftTerm.Terminal) -> [Int]? {
        // SwiftTerm keeps them in an internal field.
        let tabStops = (Mirror(reflecting: engine.buffer).descendant("tabStops") as? [Bool] ?? []).prefix(grid.columns)
        guard tabStops.enumerated().contains(where: { $1 != ($0 % 8 == 0) }) else { return nil }
        return tabStops.indices.filter { tabStops[$0] }
    }

    private static func setting(tabStops: [Int]) -> String {
        "\u{1B}[3g" + tabStops.map { "\u{1B}[1;\($0 + 1)H\u{1B}H" }.joined()
    }

    private func margins(of engine: SwiftTerm.Terminal) -> String {
        "\u{1B}[?69h\u{1B}[\(engine.buffer.marginLeft + 1);\(engine.buffer.marginRight + 1)s"
    }

    /// Whether this screen has margins of its own, in use or not.
    private func hasMargins(_ engine: SwiftTerm.Terminal) -> Bool {
        engine.buffer.marginLeft != 0 || engine.buffer.marginRight != engine.cols - 1
    }

    // MARK: Lines

    private static func visibleLines(of engine: SwiftTerm.Terminal) -> [BufferLine] {
        (0..<engine.rows).compactMap { visibleLine($0, of: engine) }
    }

    private static func visibleLine(_ row: Int, of engine: SwiftTerm.Terminal) -> BufferLine? {
        guard let line = engine.getLine(row: row), line.count > engine.cols else { return engine.getLine(row: row) }
        // The alternate screen keeps what no longer fits after it gets narrower.
        let visible = BufferLine(from: line)
        visible.resize(cols: engine.cols, fillData: .Null)
        // Half of a wide character is a blank, as on the main screen.
        let last = engine.cols - 1
        if visible[last].width == 2 { visible[last] = engine.makeCharData(attribute: visible[last].attribute, scalar: "\0") }
        return visible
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
        var sequences: [Attribute: [UInt8]] = [:]
        for line in lines.reversed() {
            var bytes = draw(line, &sequences)
            if let next { bytes += lineBreak(from: line, to: next) }
            if available < bytes.count { break }
            available -= bytes.count
            parts.append(bytes)
            next = line
        }
        let start = parts.count < min(lines.count, grid.rows) ? "\u{1B}[\(grid.rows - parts.count + 1);1H" : ""
        var drawn = Data(start.utf8)
        for part in parts.reversed() { drawn.append(contentsOf: part) }
        return drawn
    }

    /// Between two lines the terminal wrapped by itself there is no forced break, so the text stays whole.
    private func lineBreak(from line: BufferLine, to next: BufferLine) -> [UInt8] {
        guard let wrap = Self.wrap(of: line, on: next) else { return [0x0D, 0x0A] }
        if next[0].attribute.isDefault { return [] }
        // A line that comes in by scrolling is born painted with the background in use. If the next one starts with a
        // color, a plain space makes the wrap first, and the line is then written over it. Where the last column stays
        // empty, only a space as wide as the character does.
        return switch wrap {
        case .full: [0x20, 0x0D]
        case .leavesLastColumn: Array("\u{3000}\r".utf8)
        }
    }

    private enum Wrap { case full, leavesLastColumn }

    /// How the terminal went by itself from one line to the next. `nil` when there is a break between them.
    private static func wrap(of line: BufferLine, on next: BufferLine) -> Wrap? {
        guard next.isWrapped, hasText(next[0]) else { return nil }
        let last = line.count - 1
        if hasText(line[last]) { return .full }
        // A wide character that does not fit in the last column wraps by itself, and leaves only that column empty.
        return next[0].width == 2 && last > 0 && hasText(line[last - 1]) ? .leavesLastColumn : nil
    }

    private static func hasText(_ cell: CharData) -> Bool {
        cell.width == 0 || cell.getCharacter() != "\0"
    }

    /// What to write for the cell, or `nil` when it has nothing written.
    private static func written(in cell: CharData) -> String? {
        let text = cell.getText()
        return text.utf8.first == 0 ? nil : text
    }

    /// Nothing written, and an attribute that passes the test.
    private static func isEmpty(_ line: BufferLine, _ column: Int, where matches: (Attribute) -> Bool) -> Bool {
        if line.getWidth(index: column) == 0 { return false }
        // Most of a history is like this, and it does not take building the cell.
        if !line.hasContent(index: column) { return matches(CharData.Null.attribute) }
        let cell = line[column]
        return matches(cell.attribute) && written(in: cell) == nil
    }

    private static func sequence(of attribute: Attribute, _ known: inout [Attribute: [UInt8]]) -> [UInt8] {
        if let sequence = known[attribute] { return sequence }
        // A program can give each cell another color.
        if known.count == 4096 { known = [:] }
        let sequence = Array(attribute.sgrSequence.utf8)
        known[attribute] = sequence
        return sequence
    }

    /// Each line starts and ends with the default colors, so it stands on its own when those above are cut.
    ///
    /// A cell with nothing written stays that way. A space would become part of the text in another grid, where the engine
    /// skips the column that a wide character leaves empty.
    ///
    /// It goes through every cell of the history while the other terminals wait. So it builds each cell once at most, and the
    /// sequence of each color once for all lines.
    private func draw(_ line: BufferLine, _ sequences: inout [Attribute: [UInt8]]) -> [UInt8] {
        var end = line.count
        while end > 0, Self.isEmpty(line, end - 1, where: \.isDefault) { end -= 1 }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(end)
        var current: Attribute?
        func select(_ attribute: Attribute) {
            guard attribute != current, current != nil || !attribute.isDefault else { return }
            current = attribute
            bytes += Self.sequence(of: attribute, &sequences)
        }
        func move(to column: Int) { bytes += Array("\u{1B}[\(column + 1)G".utf8) }
        func write(_ cell: CharData) {
            select(cell.attribute)
            bytes += (Self.written(in: cell) ?? "\u{1B}[X").utf8
        }

        var column = 0
        while column < end {
            let cell = line[column]
            // The second half of a wide character has nothing to write.
            if cell.width == 0 {
                column += 1
            } else if let text = Self.written(in: cell) {
                select(cell.attribute)
                bytes += text.utf8
                column += 1
            } else if cell.attribute.isOnlyBackground {
                var count = 1
                while column + count < end, Self.isEmpty(line, column + count, where: { $0 == cell.attribute }) { count += 1 }
                select(cell.attribute)
                column += count
                bytes += Array("\u{1B}[\(count)X\(column < end ? "\u{1B}[\(count)C" : "")".utf8)
            } else {
                // Erasing leaves only the background. The rest comes from a wide character that lost its other half, so one
                // is written here and loses it again: the second half, or the first one in the last column.
                let isLast = column == line.count - 1
                if isLast { move(to: column - 1) }
                select(cell.attribute)
                bytes += Array("\u{3000}".utf8)
                if isLast {
                    let previous = line[column - 1].width == 0 ? max(column - 2, 0) : column - 1
                    move(to: previous)
                    write(line[previous])
                } else {
                    move(to: column + 1)
                    select(CharData.Null.attribute)
                    bytes += Array("\u{1B}[X".utf8)
                }
                column += 1
            }
        }
        if current?.isDefault == false { bytes += Array("\u{1B}[m".utf8) }
        return bytes
    }

    /// Nothing for the second half of a wide character, and a space for an empty cell.
    private static func text(of cell: CharData) -> String {
        cell.width == 0 ? "" : hasText(cell) ? cell.getText() : " "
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
        guard let line = Self.visibleLine(cursor.row, of: engine), cursor.column < line.count else { return move(to: cursor.column) }
        if cursor.pendingWrap {
            let start = Self.firstHalf(cursor.column, line)
            return move(to: start) + Self.write(line, start...start, row: cursor.row)
        }
        guard inUse, awaitsRest(line, before: cursor.column, in: engine) else { return move(to: cursor.column) }
        // After a move, a character on its own does not take the rest either. In the first column, a mark that has nothing
        // to join is lost, but the next character is no longer on its own.
        return move(to: 0) + Self.write(line, 0...(cursor.column - 1), row: cursor.row, mark: "\u{200B}")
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

    /// Writes again what is in these columns, and leaves the cursor after them.
    private static func write(_ line: BufferLine, _ columns: ClosedRange<Int>, row: Int, mark: String = "") -> String {
        var text = "", blanks = "", current: Attribute?, mark = mark
        for column in columns {
            let cell = line[column]
            if cell.attribute != current { text += cell.attribute.sgrSequence }
            current = cell.attribute
            text += mark + Self.text(of: cell)
            mark = ""
            // A cell with nothing written took a space. Filling it with nothing does not move the cursor.
            if !hasText(cell) {
                let place = "\(row + 1);\(column + 1)"
                blanks += cell.attribute.sgrSequence + "\u{1B}[0;\(place);\(place)$x"
            }
        }
        return text + blanks + "\u{1B}[m"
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
    ///
    /// Bottom up, as in `draw`: a full history can take much more than the limit, and what stays out is not even put together.
    func savedText(limit: Int = 4 << 20) -> Data {
        settleMain()
        var screens = [allLines()]
        if modes.screen == .alternate, let alternate { screens.append(Self.visibleLines(of: alternate)) }

        var parts: [String] = [], size = 0
        for lines in screens.reversed() where size <= limit {
            var next: BufferLine?
            for line in lines.reversed() where size <= limit {
                var text = Self.text(of: line)
                // The empty lines at the end do not count.
                if next == nil, text.allSatisfy(\.isWhitespace) { continue }
                // Lines the terminal wrapped by itself are one.
                let isWhole = next.map { Self.wrap(of: line, on: $0) == nil } ?? !parts.isEmpty
                if isWhole { text += "\n" }
                parts.append(text)
                size += text.utf8.count
                next = line
            }
        }
        let text = Data(parts.reversed().joined().utf8)
        guard text.count > limit else { return text }
        // What is left starts at a whole line or, if there is a single one, at a whole character.
        let end = text.suffix(limit)
        if let lineBreak = end.firstIndex(of: 0x0A) { return Data(end[(lineBreak + 1)...]) }
        return Data(end.drop { $0 & 0xC0 == 0x80 })
    }

    /// Up to the last cell with something written.
    private static func text(of line: BufferLine) -> String {
        var end = line.count
        while end > 0, !hasText(line[end - 1]) { end -= 1 }
        return (0..<end).map { text(of: line[$0]) }.joined()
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
        let shown = feed(Data(((isLineEmpty ? "" : "\r\n") + "\r\n" + Self.previousPen + mark + "\u{1B}[m\r\n\r\n").utf8))
        restoredEnd = main.screenTop + main.getCursorLocation().y
        return shown
    }

    /// ANSI 8 by index, so it follows the theme.
    private static let previousPen = "\u{1B}[90m"
    private static let markWidth = 43

    // MARK: A new shell that clears the screen

    /// The new shell is in use. From here on it erases what it asks to, as in any other terminal.
    func stopKeepingRestored() { restoredEnd = nil }
    var isKeepingRestored: Bool { restoredEnd != nil }

    /// 0 for what is below the cursor, 1 above it, 2 for the screen and 3 for the history. `nil` when it is not `CSI J`, or when
    /// the number is too large to be any of them.
    private static func erasedPart(_ csi: ArraySlice<UInt8>) -> Int? {
        guard csi.last == UInt8(ascii: "J") else { return nil }
        // The engine erases with any of the prefixes, `<`, `=`, `>` and `?`.
        let number = csi.dropFirst(2).dropLast().drop { (0x3C...0x3F).contains($0) }.prefix { (0x30...0x39).contains($0) }
        return number.isEmpty ? 0 : Int(String(decoding: number, as: UTF8.self))
    }

    /// Scrolls the restored rows that are still on the screen up to the history, before the shell erases them. What the shell
    /// wrote goes up along with its cursor, as if the screen had started with it. Nothing when they are not in the way.
    private func movingRestoredUp(erasing part: Int) -> String {
        guard let restoredEnd, modes.screen == .main else { return "" }
        let (column, row) = main.getCursorLocation(), count = restoredEnd - main.screenTop
        // A prompt erases what is below it all the time.
        guard count > 0, part == 1 || part == 2 || (part == 0 && row < count) else { return "" }
        let buffer = main.buffer, isAbove = row < count, newRow = isAbove ? row : row - count
        // Only the last row of the whole screen scrolls into the history, and the new row takes the background in use. A window
        // that is changing its size may have more rows.
        var output = modes.hasOrigin ? "\u{1B}[?6l" : ""
        if modes.hasMargins { output += "\u{1B}[?69l" }
        output += "\u{1B}[m\u{1B}[r\u{1B}[9999;1H" + String(repeating: "\n", count: count)
        // With the cursor above all of its rows, erasing below takes them too, and erasing above does not reach them: they go
        // back to where they were.
        if part == 0 { output += "\u{1B}[H\u{1B}[9999M" }
        if part == 1, isAbove { output += "\u{1B}[H\u{1B}[\(count)L" }
        if modes.hasMargins { output += margins(of: main) }
        if buffer.scrollTop != 0 || buffer.scrollBottom != main.rows - 1 {
            output += "\u{1B}[\(buffer.scrollTop + 1);\(buffer.scrollBottom + 1)r"
        }
        output += Self.pen(main.currentAttribute) + "\u{1B}[\(newRow + 1);\(column + 1)H"
        // Last, because it changes what a position means. Turning it on does not move the cursor.
        if modes.hasOrigin { output += "\u{1B}[?6h" }
        return output
    }

    /// What a full reset does to the screen in use, which is of this engine, besides erasing it. `CSI ! p` takes away the saved
    /// cursor, the scroll region, the margins, the colors and the protection of characters.
    private func resetSequences(of engine: SwiftTerm.Terminal) -> String {
        var output = ModeTracker().handover(to: .main, from: modes, position: "", pen: "")
        output += "\u{1B}[?1000l\u{1B}[?1006l\u{1B}[!p"
        // What it leaves on and `ModeTracker` does not know: modes, and answers in 8 bits.
        output += "\u{1B}[?12;18;19;35;42;95;2026;2033;2048;5522l\u{1B} F"
        if changedTabStops(of: engine) != nil { output += Self.setting(tabStops: Array(stride(from: 0, to: grid.columns, by: 8))) }
        return output
    }

    /// A new size changes how many rows the text takes, but the lines are still the same objects. With the cursor above them,
    /// fewer rows drop the last ones, and the new end is after the last one left.
    private func followingRestoredEnd(_ resize: () -> Void) {
        guard let end = restoredEnd else { return resize() }
        func line(_ row: Int) -> BufferLine? { main.getScrollInvariantLine(row: row) }
        // Those above the screen always stay, so one is enough. A wider window joins the rows of a wrapped line, and only the
        // first one stays.
        var start = min(main.screenTop, end) - 1
        while start > main.buffer.totalLinesTrimmed, line(start)?.isWrapped == true { start -= 1 }
        let before = (start..<end).compactMap(line)
        resize()
        guard !before.isEmpty else { return }
        let rows = main.buffer.totalLinesTrimmed..<(main.screenTop + main.rows)
        restoredEnd = rows.last { row in before.contains { $0 === line(row) } }.map { last in
            // The rest of a line that takes more rows than before.
            var end = last + 1
            while line(end)?.isWrapped == true { end += 1 }
            return end
        }
    }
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
    var isDefault: Bool { isOnlyBackground && bg == .defaultColor }
    /// All that erasing leaves in a cell.
    var isOnlyBackground: Bool {
        fg == .defaultColor && style.isEmpty && underlineStyle == .none && underlineColor == nil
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
