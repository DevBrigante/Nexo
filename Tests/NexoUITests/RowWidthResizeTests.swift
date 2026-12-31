import NexoProtocol
@testable import SwiftTerm
import Testing

/// Every row the engine keeps must be as wide as the terminal, also those it does not count yet. A full row printed into a
/// narrower one goes past its cells, and that ends the process.
@MainActor
@Suite(.serialized)
struct RowWidthResizeTests {
    private final class Host: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private let host = Host()

    private func terminal(_ columns: Int, _ rows: Int, history: Int) -> Terminal {
        var options = TerminalOptions.default
        (options.cols, options.rows, options.scrollback) = (columns, rows, history)
        return Terminal(delegate: host, options: options)
    }

    /// Checks before it prints, so that a narrow row fails the test instead of ending the process.
    private func fillScreen(_ terminal: Terminal, _ comment: Comment? = nil, _ location: SourceLocation = #_sourceLocation) throws {
        for buffer in [terminal.normalBuffer, terminal.altBuffer] {
            // The one behind the alternate screen keeps its own grid until it is shown again.
            let narrow = buffer.lines.getArray().compactMap { $0?.count }.filter { $0 < buffer.cols }
            try #require(narrow.isEmpty, comment, sourceLocation: location)
        }
        let full = String((0..<terminal.cols).map { Character(String($0 % 10)) })
        for row in 1...terminal.rows { terminal.feed(text: "\u{1B}[\(row);1H" + full) }
        for row in 0..<terminal.rows {
            let line = try #require(terminal.getLine(row: row), comment, sourceLocation: location)
            // The alternate screen keeps what no longer fits after it gets narrower.
            #expect(line.translateToString(endCol: terminal.cols) == full, comment, sourceLocation: location)
        }
    }

    /// A paragraph that wraps down to the last row, and then takes fewer rows.
    @Test func `a paragraph that wraps again leaves no narrow row`() throws {
        let terminal = terminal(80, 24, history: 500)
        terminal.resize(cols: 3, rows: 43)
        terminal.feed(text: String(String(repeating: "abcdefghij", count: 13).prefix(127)))
        terminal.resize(cols: 4, rows: 43)
        try fillScreen(terminal)
    }

    @Test func `without a history, a taller and wider screen has no narrow row`() throws {
        let terminal = terminal(80, 24, history: 0), text = String(repeating: "abcdefghij", count: 36)
        terminal.feed(text: text.prefix(359) + "\r\n" + text.prefix(81))
        terminal.resize(cols: 4, rows: 59)
        terminal.resize(cols: 7, rows: 60)
        try fillScreen(terminal)
    }

    /// With no history, with one that is full, and with one that has room.
    @Test(arguments: [0, 30, 500], [false, true])
    func `many sizes in a row, with output between them, leave no narrow row`(history: Int, isAlternate: Bool) throws {
        let terminal = terminal(40, 12, history: history)
        terminal.feed(text: (1...60).map { "line \($0) " + String(repeating: "x", count: $0) }.joined(separator: "\r\n"))
        if isAlternate { terminal.feed(text: "\u{1B}[?1049h") }
        for (columns, rows) in [(9, 30), (31, 5), (60, 41), (12, 41), (13, 8), (90, 9), (7, 50), (8, 51), (120, 3), (121, 44)] {
            terminal.resize(cols: columns, rows: rows)
            try fillScreen(terminal, "\(columns) x \(rows)")
            terminal.feed(text: "\u{1B}[2J\u{1B}[H" + String(repeating: "word ", count: 40) + "\r\n\u{1B}[3M")
        }
        if isAlternate {
            terminal.feed(text: "\u{1B}[?1049l")
            try fillScreen(terminal, "back on the main screen")
        }
    }

    /// The alternate screen is empty while it is not shown, and kept the height it had.
    @Test func `the alternate screen gets no history after the terminal shrinks`() {
        let terminal = terminal(80, 40, history: 500)
        terminal.resize(cols: 80, rows: 10)
        terminal.feed(text: "\u{1B}[?1049h" + String(repeating: "\n", count: 30))
        #expect(terminal.buffer.yBase == 0)
        #expect(terminal.buffer.lines.count == 10)
    }

    /// It ended the window. The service has an engine for each screen, and a window that opens now shows what it has.
    @Test func `a program that draws again at each size, in a terminal that had shrunk, does not end the window`() throws {
        let both = BothSides(60, 40)
        both.resize(60, 10)
        both.print("\u{1B}[?1049h" + String(repeating: "\n", count: 16) + "\u{1B}[H")
        for (columns, rows) in [(70, 41), (80, 50), (90, 49)] {
            both.resize(columns, rows)
            let full = String(repeating: "a", count: columns)
            both.print((1...rows).map { "\u{1B}[\($0);1H" + full }.joined())
            let contents = try Contents(both.window, grid: both.grid, onlyScreen: true)
            #expect(contents.screen == Array(repeating: full, count: rows), "\(columns) x \(rows)")
            #expect(try contents == Contents(both.reopened(), grid: both.grid, onlyScreen: true), "\(columns) x \(rows)")
        }
    }
}
