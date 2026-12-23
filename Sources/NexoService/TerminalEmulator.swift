import Foundation
import NexoProtocol
import SwiftTerm

/// The screenless terminal the service keeps for each shell. The only service file that knows SwiftTerm.
///
/// Only it answers the programs' queries. So an agent does not hang with the window closed, and with two windows
/// open the response does not arrive twice.
final class TerminalEmulator {
    static let historyLines = 5000

    private let terminal: SwiftTerm.Terminal
    private let responses: Responses
    private let onResponse: (Data) -> Void
    private var splitter = SequenceSplitter()
    private var textLimit = CellTextLimit()
    /// `nil` until the first window reports the theme. Without it, there is nothing to answer.
    private var colors: TerminalColors?
    private var pen = Pen()
    private var cursor = Cursor()
    private var rows: Int

    init(grid: Grid, palette: Palette?, onResponse: @escaping (Data) -> Void) {
        responses = Responses()
        self.onResponse = onResponse
        colors = palette.map(TerminalColors.init)
        rows = grid.rows

        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = Self.historyLines
        terminal = SwiftTerm.Terminal(delegate: responses, options: options)
        responses.onSend = onResponse
        if let palette { terminal.updateColorScheme(palette.scheme, notify: false) }
    }

    /// Interprets the program output and returns what should reach the windows: without color queries, title, clipboard,
    /// notifications or what Nexo does not do, and always with whole sequences.
    func feed(_ bytes: Data) -> Data {
        var forWindows = Data()
        splitter.split(bytes) { piece in
            switch piece {
            case .text(let text):
                textLimit.pass(text, cellSize: { cellSize }) { fitting in
                    terminal.feed(buffer: fitting)
                    forWindows.append(contentsOf: fitting)
                }
            case .other(let sequence):
                if Self.asksCapabilities(sequence) { return }
                terminal.feed(buffer: sequence)
                forWindows.append(contentsOf: sequence)
                textLimit.cursorMayHaveMoved()
                if sequence.elementsEqual([0x1B, UInt8(ascii: "c")]) {
                    pen = Pen()
                    cursor = Cursor()
                }
            case .csi(let sequence):
                if Self.isExtendedKeyboard(sequence) || (colors == nil && Self.asksThemePreference(sequence)) { return }
                terminal.feed(buffer: sequence)
                forWindows.append(contentsOf: sequence)
                textLimit.cursorMayHaveMoved()
                pen.observe(sequence)
                cursor.observe(sequence)
            case .osc(let content, let terminator):
                interpret(content, terminator, &forWindows)
            }
        }
        return forWindows
    }

    // MARK: What the engine would answer, and Nexo does not do

    /// The Kitty keyboard protocol, `CSI ? u` and its variants with `<`, `=` and `>`. The window only sends the classic
    /// keys, and a program that believed otherwise would wait for a Shift+Enter that never comes. The plain `CSI u`
    /// restores the cursor.
    private static func isExtendedKeyboard(_ csi: ArraySlice<UInt8>) -> Bool {
        csi.last == UInt8(ascii: "u") && csi.dropFirst(2).first.map { (0x3C...0x3F).contains($0) } == true
    }

    /// XTGETTCAP, `DCS + q`. The engine answers with its own table, which also promises the extended keyboard. What Nexo
    /// does is already in `TERM` and `COLORTERM`.
    private static func asksCapabilities(_ sequence: ArraySlice<UInt8>) -> Bool {
        guard sequence.starts(with: [0x1B, UInt8(ascii: "P")]) else { return false }
        let body = sequence.dropFirst(2)
        guard let final = body.firstIndex(where: { (0x40...0x7E).contains($0) }) else { return false }
        return body[final] == UInt8(ascii: "q") && body[..<final].contains(UInt8(ascii: "+"))
    }

    /// `CSI ? 996 n`. Before the first window there is no theme, and the engine would say it is dark.
    private static func asksThemePreference(_ csi: ArraySlice<UInt8>) -> Bool {
        guard csi.last == UInt8(ascii: "n"), csi.dropFirst(2).first == UInt8(ascii: "?") else { return false }
        return Int(String(decoding: csi.dropFirst(3).prefix { (0x30...0x39).contains($0) }, as: UTF8.self)) == 996
    }

    /// How much text the cell that takes the next accent already has.
    private var cellSize: Int {
        let (column, row) = terminal.getCursorLocation()
        guard let line = terminal.getLine(row: row) else { return 0 }
        return CellTextLimit.cellSize(
            cursor: column, columns: line.count, isSecondHalf: { line[$0].width == 0 },
            size: { terminal.getText(for: line[$0]).unicodeScalars.count }, pendingWrap: { pendingWrap }
        )
    }

    private func interpret(_ content: ArraySlice<UInt8>, _ terminator: [UInt8], _ forWindows: inout Data) {
        guard var updated = colors else { return }
        let before = updated.overrideSequences
        for response in updated.interpret(osc: content) {
            onResponse(Data("\u{1B}]\(response)".utf8) + terminator)
        }
        colors = updated
        guard updated.overrideSequences != before else { return }
        forWindows.append(contentsOf: Array("\u{1B}]".utf8) + content + terminator)
    }

    func resize(_ grid: Grid) {
        rows = grid.rows
        terminal.resize(cols: grid.columns, rows: grid.rows)
        textLimit.cursorMayHaveMoved()
    }

    /// Tells the program that asked to know about theme changes. Only at the end, because it may query the colors at once.
    func apply(_ palette: Palette) {
        if colors?.palette == palette { return }
        if colors == nil {
            colors = TerminalColors(palette: palette)
        } else {
            colors?.apply(palette)
        }
        terminal.updateColorScheme(palette.scheme)
    }

    // MARK: Snapshot

    /// Bytes that recreate history, screen, colors, cursor and input modes in a new terminal with the same grid.
    /// Palette colors go by index, so the history also changes with the theme.
    func snapshot(limit: Int = Frame.serviceToWindowLimit - Frame.idSize) -> Data {
        let opening = colors?.overrideSequences ?? Data()
        let closing = cursorPosition() + pen.sequence + cursor.sequence + inputModes()
        var available = limit - opening.count - closing.count

        // Bottom up: if not everything fits, the oldest history is what stays out.
        var parts: [[UInt8]] = []
        var next: BufferLine?
        for line in allLines().reversed() {
            var bytes = draw(line)
            if let next { bytes += lineBreak(from: line, to: next) }
            available -= bytes.count
            if available < 0 { break }
            parts.append(bytes)
            next = line
        }
        return opening + Data(parts.reversed().joined()) + closing
    }

    private func allLines() -> [BufferLine] {
        let count = terminal.getTopVisibleRow() + rows
        guard let first = firstStoredLine(count) else {
            return (0..<rows).compactMap { terminal.getLine(row: $0) }
        }
        return (first..<(first + count)).compactMap { terminal.getScrollInvariantLine(row: $0) }
    }

    /// SwiftTerm numbers the lines from the start of the session and drops the old ones without saying how many.
    /// Those left form one contiguous block: a step of its size always hits one, and bisection finds the first.
    private func firstStoredLine(_ count: Int) -> Int? {
        func exists(_ line: Int) -> Bool { terminal.getScrollInvariantLine(row: line) != nil }
        let maxSteps = 1_000_000
        guard var found = (0..<maxSteps).lazy.map({ $0 * count }).first(where: exists) else { return nil }
        var missing = found - count
        while found - missing > 1 {
            let middle = (found + missing) / 2
            if middle >= 0, exists(middle) { found = middle } else { missing = middle }
        }
        return found
    }

    /// Between two lines the terminal wrapped by itself there is no forced break, so the text stays whole.
    private func lineBreak(from line: BufferLine, to next: BufferLine) -> [UInt8] {
        guard next.isWrapped, Self.hasText(line[line.count - 1]), Self.hasText(next[0]) else { return [0x0D, 0x0A] }
        // A line that comes in by scrolling is born painted with the background in use. If the next one starts with a
        // color, a plain space makes the wrap first, and the line is then written over it.
        return next[0].attribute.isDefault ? [] : [0x20, 0x0D]
    }

    /// What the program asked of keyboard, paste and mouse. Without these, a paste after reopening would run line by
    /// line in a shell that had asked to receive it whole.
    private func inputModes() -> Data {
        var modes: [Int] = []
        if terminal.applicationCursor { modes.append(1) }
        if terminal.bracketedPasteMode { modes.append(2004) }
        switch terminal.mouseMode {
        case .off: break
        case .x10: modes.append(9)
        case .vt200: modes.append(1000)
        case .buttonEventTracking: modes.append(1002)
        case .anyEvent: modes.append(1003)
        }
        // SwiftTerm only tells the encoding of the mouse in bits 3 to 5 of this value.
        switch terminal.hostPointerModes >> 3 & 7 {
        case 1: modes.append(1005)
        case 2: modes.append(1006)
        case 3: modes.append(1015)
        case 4: modes.append(1016)
        default: break
        }
        return Data(modes.map { "\u{1B}[?\($0)h" }.joined().utf8)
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
                bytes += Self.sgr(cell.attribute)
            }
            bytes += Self.hasText(cell) ? Array(String(terminal.getCharacter(for: cell)).utf8) : [0x20]
        }
        if current?.isDefault == false { bytes += Array("\u{1B}[m".utf8) }
        return bytes
    }

    private static func sgr(_ attribute: Attribute) -> [UInt8] {
        var codes = ["0"]
        let styles: [(CharacterStyle, String)] = [
            (.bold, "1"), (.dim, "2"), (.italic, "3"), (.underline, "4"),
            (.blink, "5"), (.inverse, "7"), (.invisible, "8"), (.crossedOut, "9"),
        ]
        codes += styles.filter { attribute.style.contains($0.0) }.map(\.1)
        codes += color(attribute.fg, normal: 30, bright: 90, extended: 38)
        codes += color(attribute.bg, normal: 40, bright: 100, extended: 48)
        return Array("\u{1B}[\(codes.joined(separator: ";"))m".utf8)
    }

    private static func color(_ color: Attribute.Color, normal: Int, bright: Int, extended: Int) -> [String] {
        switch color {
        case .ansi256(let code) where code < 8: ["\(normal + Int(code))"]
        case .ansi256(let code) where code < 16: ["\(bright + Int(code) - 8)"]
        case .ansi256(let code): ["\(extended);5;\(code)"]
        case .trueColor(let r, let g, let b): ["\(extended);2;\(r);\(g);\(b)"]
        case .defaultColor, .defaultInvertedColor: []
        }
    }

    /// SwiftTerm keeps this state in an internal field, and the cursor position is the same with or without it. Without
    /// this information, the first letter after reopening would erase the last one of the line.
    private var pendingWrap: Bool {
        Mirror(reflecting: terminal.buffer).descendant("pendingWrap") as? Bool ?? false
    }

    private func cursorPosition() -> Data {
        let (column, line) = terminal.getCursorLocation()
        guard pendingWrap, let last = terminal.getLine(row: line) else {
            return Data("\u{1B}[\(line + 1);\(column + 1)H".utf8)
        }
        // The line is full and wraps only with the next character. Only writing the last character again recreates this state.
        var start = last.count - 1
        while start > 0, last[start].width == 0 { start -= 1 }
        let cell = last[start]
        return Data("\u{1B}[\(line + 1);\(start + 1)H".utf8) + Self.sgr(cell.attribute)
            + Data(String(terminal.getCharacter(for: cell)).utf8) + Data("\u{1B}[m".utf8)
    }
}

private extension SwiftTerm.Terminal {
    /// Used only if this SwiftTerm version has no `getCharacter(for:)`; when it does, the compiler picks that one,
    /// which also knows composed characters.
    func getCharacter(for cell: CharData, _ fallback: Void = ()) -> Character {
        cell.getCharacter()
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
    var isDefault: Bool { fg == .defaultColor && bg == .defaultColor && style.isEmpty }
}

private final class Responses: TerminalDelegate {
    var onSend: ((Data) -> Void)?

    func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        onSend?(Data(data))
    }
}

/// The colors and style the program will keep writing with. SwiftTerm does not report them.
private struct Pen {
    /// The last value of each attribute, in the order it was set.
    private var values: [(group: Int, code: String)] = []

    var sequence: Data {
        values.isEmpty ? Data() : Data("\u{1B}[\(values.map(\.code).joined(separator: ";"))m".utf8)
    }

    mutating func observe(_ csi: ArraySlice<UInt8>) {
        guard csi.last == UInt8(ascii: "m") else { return }
        let body = String(decoding: csi.dropFirst(2).dropLast(), as: UTF8.self)
        // "CSI > ... m" configures the keyboard and has nothing to do with colors.
        guard body.allSatisfy({ $0.isNumber || $0 == ";" || $0 == ":" }) else { return }

        var parts = body.split(separator: ";", omittingEmptySubsequences: false).map(String.init)[...]
        while let part = parts.popFirst() {
            let code = Int(part.prefix { $0 != ":" }) ?? 0
            var whole = part
            if [38, 48, 58].contains(code), !part.contains(":") {
                let extra = parts.first == "5" ? 2 : parts.first == "2" ? 4 : 0
                whole = ([part] + parts.prefix(extra)).joined(separator: ";")
                parts = parts.dropFirst(extra)
            }
            record(code, whole)
        }
    }

    private mutating func record(_ code: Int, _ whole: String) {
        let group: Int
        var turnsOff = false
        switch code {
        case 0: values = []; return
        case 1, 2: group = code
        case 22:
            values.removeAll { $0.group == 1 || $0.group == 2 }
            return
        case 3...9: group = code == 6 ? 5 : code
        case 21: group = 4
        case 23...29: group = code - 20; turnsOff = true
        case 30...38, 90...97: group = 30
        case 39: group = 30; turnsOff = true
        case 40...48, 100...107: group = 40
        case 49: group = 40; turnsOff = true
        case 58: group = 58
        case 59: group = 58; turnsOff = true
        default: return
        }
        values.removeAll { $0.group == group }
        if !turnsOff { values.append((group, whole)) }
    }
}

/// Cursor shape and visibility, which the program may change.
private struct Cursor {
    private var shape: ArraySlice<UInt8> = []
    private var hidden = false

    var sequence: Data {
        Data(shape) + (hidden ? Data("\u{1B}[?25l".utf8) : Data())
    }

    mutating func observe(_ csi: ArraySlice<UInt8>) {
        if csi.suffix(2).elementsEqual(" q".utf8) {
            shape = csi
        } else if csi.dropFirst(2).elementsEqual("?25l".utf8) {
            hidden = true
        } else if csi.dropFirst(2).elementsEqual("?25h".utf8) {
            hidden = false
        }
    }
}
