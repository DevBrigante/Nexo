import AppKit
import NexoProtocol
@testable import NexoService
@testable import NexoUI
import SwiftTerm
import Testing

/// 13 columns: two rows in a terminal of 10 columns, and one from 13 on.
private let first = "aaaaaaaaaaabb", second = "cccccccccccdd", third = "eeeeeeeeeeeff"

private func rows(_ lines: String...) -> String { lines.joined(separator: "\r\n") }
private func move(_ row: Int, _ column: Int) -> String { "\u{1B}[\(row);\(column)H" }
private let wide = Grid(columns: 13, rows: 5), narrow = Grid(columns: 10, rows: 5)
private let save = "\u{1B}7", restore = "\u{1B}8"

/// A change of the width leaves the cursor, and the position a program saved, on the same character. What the program
/// writes next used to land on another line, over other text.
@MainActor
@Suite(.serialized)
struct CursorResizeTests {
    struct Case: CustomTestStringConvertible {
        let testDescription: String
        var from = Grid(columns: 10, rows: 5)
        let output: String
        var to = Grid(columns: 13, rows: 5)
        /// What the program writes after the new width.
        var then = "Z"
        var history: [String] = []
        /// Without the blank rows at the end.
        let screen: [String]
        /// After `then`, as column and row from zero.
        var cursor: [Int]?
        /// Whether someone edits the line of the cursor. Then the engine does not wrap that line again.
        var isEditing = [false, true]
    }

    private func check(_ test: Case) throws {
        for isEditing in test.isEditing {
            let comment: Comment = "\(isEditing ? "with" : "without") bracketed paste"
            let both = BothSides(test.from.columns, test.from.rows, (isEditing ? editing : "") + test.output)
            _ = try both.contents(comment)
            both.resize(test.to.columns, test.to.rows)
            _ = try both.contents(comment)
            both.print(test.then)
            let contents = try both.contents(comment)
            let blank = Array(repeating: "", count: max(test.to.rows - test.screen.count, 0))
            #expect(contents.screen == test.screen + blank, comment)
            #expect(contents.history == test.history, comment)
            if let cursor = test.cursor { #expect(contents.cursor == cursor, comment) }
        }
    }

    // MARK: Growing

    @Test(arguments: [
        ("letters", "", first), ("an ideogram on a painted line", "\u{1B}[44m\u{1B}[K", "aaaaaaaaa漢bb"),
        ("an ideogram", "", "aaaaaaaaa漢bb"), ("an emoji", "", "aaaaaaaaa✅bb"), ("a joined emoji", "", "aaaaaaaaa👩‍💻bb"),
    ])
    func `S1 a paragraph that shrinks below does not move the cursor`(kind: String, style: String, text: String) throws {
        try check(Case(
            testDescription: kind, output: rows("top", "AB", style + text) + move(2, 3), screen: ["top", "ABZ", text], cursor: [3, 1]
        ))
    }

    @Test(arguments: [
        Case(testDescription: "only above", output: rows(first, "AB", "fim") + move(3, 3), screen: [first, "ABZ", "fim"], cursor: [3, 1]),
        Case(testDescription: "on both sides", output: rows(first, "AB", second) + move(3, 3), screen: [first, "ABZ", second], cursor: [3, 1]),
    ])
    func `S2 a paragraph that shrinks above takes the cursor along`(test: Case) throws { try check(test) }

    @Test(arguments: [
        Case(testDescription: "one row less, below", output: rows("1", "2", "3", "top", "AB", first) + move(3, 3),
             history: ["1"], screen: ["2", "3", "top", "ABZ", first], cursor: [3, 3]),
        Case(testDescription: "one row less on each side", output: rows("1", "2", "3", first, "AB", second) + move(3, 3),
             history: ["1"], screen: ["2", "3", first, "ABZ", second], cursor: [3, 3]),
        Case(testDescription: "more rows less than the history has", output: rows("1", first, "AB", second) + move(3, 3),
             screen: ["1", first, "ABZ", second], cursor: [3, 2]),
        Case(testDescription: "a paragraph that is in the history", output: rows(second, "1", "2", "top", "AB", first) + move(3, 3),
             history: [second], screen: ["1", "2", "top", "ABZ", first], cursor: [3, 3]),
    ])
    func `S3 the history comes down to fill the screen, and the cursor goes with the text`(test: Case) throws { try check(test) }

    /// After `clear`, the history is above and the rest of the screen is blank.
    @Test func `a paragraph that shrinks in the history takes the cursor along`() throws {
        try check(Case(
            testDescription: "", output: rows(first, second, "1", "2", "3", "4", "5") + move(1, 1) + "\u{1B}[J" + "top\r\nAB",
            history: [first, second], screen: ["top", "ABZ"], cursor: [3, 1]
        ))
    }

    @Test(arguments: [false, true], [false, true])
    func `S4 a full history, at the end or scrolled up, keeps every line once`(isScrolled: Bool, isEditing: Bool) throws {
        let numbers = (1...5010).map { String(format: "%04d", $0) }
        let output = (numbers + ["top", "AB", first]).joined(separator: "\r\n") + move(3, 3)
        let both = BothSides(10, 5, (isEditing ? editing : "") + output)
        #expect(try both.contents().rows.first?.text == "0010")
        if isScrolled { both.window.scroll(.history, lines: 1000, at: .zero) }
        let seen = both.window.accessibilityValue() as? String
        both.resize(13, 5)
        _ = try both.contents()
        if isScrolled {
            #expect(both.window.history != nil)
            #expect(both.window.accessibilityValue() as? String == seen)
        }
        both.print("Z")
        let contents = try both.contents()
        #expect(contents.screen == ["5009", "5010", "top", "ABZ", first])
        #expect(contents.rows.map(\.text) == Array(numbers.dropFirst(9)) + ["top", "ABZ", first])
    }

    @Test(arguments: [
        Case(testDescription: "(a) with the cursor in the paragraph below", output: rows("top", "AB" + save, first),
             then: restore + "Z", screen: ["top", "ABZ", first], isEditing: [false]),
        Case(testDescription: "(b) inside a paragraph", output: rows("top", "abcdefghijkl" + save + "m", "fim"),
             then: restore + "Z", screen: ["top", "abcdefghijklZ", "fim"], cursor: [12, 1]),
        Case(testDescription: "(c) above, with a paragraph up to the cursor", output: rows("top" + save, first, "CD"),
             then: restore + "Z", screen: ["topZ", first, "CD"]),
        Case(testDescription: "(d) below, with a paragraph from the cursor", output: rows("top", first, "CD" + save) + move(1, 4),
             then: restore + "Z", screen: ["top", first, "CDZ"]),
        Case(testDescription: "(e) with history", output: rows("1", "2", "3", "top", "AB", first) + move(3, 3) + save + move(1, 2),
             then: restore + "Z", history: ["1"], screen: ["2", "3", "top", "ABZ", first]),
        Case(testDescription: "(c) and the cursor stays", output: rows("top" + save, first, "CD"), screen: ["top", first, "CDZ"]),
        Case(testDescription: "(d) and the cursor stays", output: rows("top", first, "CD" + save) + move(1, 4), screen: ["topZ", first, "CD"]),
        Case(testDescription: "in the paragraph of the cursor", output: rows("top", "abcdefghijkl" + save + "m"),
             then: restore + "Z", screen: ["top", "abcdefghijklZ"], isEditing: [false]),
        Case(testDescription: "after an ideogram that did not fit", output: rows("top", "aaaaaaaaa漢" + save + "bb", "fim"),
             then: restore + "Z", screen: ["top", "aaaaaaaaa漢Zb", "fim"]),
        Case(testDescription: "where the next character was about to wrap", output: rows("top", "abcdefghij" + save, first),
             then: restore + "Z", screen: ["top", "abcdefghijZ", first], isEditing: [false]),
    ])
    func `S5 the saved position goes back to the same character`(test: Case) throws { try check(test) }

    @Test(arguments: [false, true])
    func `S6 a full-screen program open meanwhile gives the cursor back on the same character`(isEditing: Bool) throws {
        let both = BothSides(10, 5, (isEditing ? editing : "") + rows("top", "AB", first) + move(2, 3) + "\u{1B}[?1049hmenu")
        both.resize(13, 5)
        both.print("\u{1B}[?1049l")
        _ = try both.contents()
        both.print("Z")
        let contents = try both.contents()
        #expect(contents.rows.map(\.text) == ["top", "ABZ", first, "", ""])
        #expect(contents.cursor == [3, 1])
    }

    @Test(arguments: [8, 4])
    func `S7 the width and the height change together`(height: Int) throws {
        try check(Case(
            testDescription: "", output: rows("top", "AB", first) + move(2, 3), to: Grid(columns: 13, rows: height),
            screen: ["top", "ABZ", first], cursor: [3, 1]
        ))
    }

    // MARK: Shrinking

    @Test(arguments: [
        Case(testDescription: "(a) the cursor", from: wide, output: rows("top", "AB", first) + move(2, 3), to: narrow,
             screen: ["top", "ABZ", "aaaaaaaaaa", "abb"], cursor: [3, 1]),
        Case(testDescription: "(b) the saved position", from: wide, output: rows("top", "AB" + save, first), to: narrow,
             then: restore + "Z", screen: ["top", "ABZ", "aaaaaaaaaa", "abb"], cursor: [3, 1], isEditing: [false]),
        Case(testDescription: "above the cursor", from: wide, output: rows(first, "AB", "fim") + move(2, 3), to: narrow,
             screen: ["aaaaaaaaaa", "abb", "ABZ", "fim"], cursor: [3, 2]),
        Case(testDescription: "inside a paragraph", from: wide, output: rows("top", "abcdefghijkl" + save + "m", "fim"), to: narrow,
             then: restore + "Z", screen: ["top", "abcdefghij", "klZ", "fim"], cursor: [3, 2]),
        Case(testDescription: "with history", from: wide, output: rows("1", "2", "3", "top", "AB", first) + move(4, 3), to: narrow,
             history: ["1", "2"], screen: ["3", "top", "ABZ", "aaaaaaaaaa", "abb"], cursor: [3, 2]),
        Case(testDescription: "with history and blank rows", from: wide,
             output: rows("1", "2", "3", "4", "5", "6") + move(1, 1) + "\u{1B}[J" + rows("AB", first, second) + move(1, 3), to: narrow,
             history: ["1"], screen: ["ABZ", "aaaaaaaaaa", "abb", "cccccccccc", "cdd"], cursor: [3, 0]),
        Case(testDescription: "at the end of a line that wraps, with one blank row", from: wide, 
             output: rows("top", first, second, third) + "\r\n" + move(4, 12),
             to: narrow, then: "", history: ["top", "aaaaaaaaaa"], screen: ["abb", "cccccccccc", "cdd", "eeeeeeeeee", "eff"], cursor: [1, 4], isEditing: [false]),
    ])
    func `S9 the cursor stays on the same character in a narrower terminal`(test: Case) throws {
        try check(test)
    }

    /// A blank row where a program saved the position is not free for the text that wraps.
    @Test(arguments: [
        Case(testDescription: "below all the text", from: wide,
             output: rows("h", "top", "AB", "abcdefghijklm", "fim", save) + move(2, 3), to: narrow, then: restore + "Z",
             history: ["h", "top"], screen: ["AB", "abcdefghij", "klm", "fim", "Z"], cursor: [1, 4]),
        Case(testDescription: "without history", from: wide,
             output: rows("top", "AB", "abcdefghijklm", "fim", save) + move(2, 3), to: narrow, then: restore + "Z",
             history: ["top"], screen: ["AB", "abcdefghij", "klm", "fim", "Z"], cursor: [1, 4]),
        Case(testDescription: "with another blank row below, which is free", from: wide,
             output: rows("AB", "abcdefghijklm", "fim", save) + move(1, 3), to: narrow, then: restore + "Z",
             screen: ["AB", "abcdefghij", "klm", "fim", "Z"], cursor: [1, 4]),
        Case(testDescription: "and the line of the cursor wraps", from: wide,
             output: rows("h", "top", "AB", "abcdefghijklm", "fim", save) + move(3, 12), to: narrow, then: "Y" + restore + "Z",
             history: ["h", "top"], screen: ["AB", "abcdefghij", "kYm", "fim", "Z"], cursor: [1, 4], isEditing: [false]),
        Case(testDescription: "and only one of the two fits, so the cursor stays", from: wide,
             output: rows("AB", first, second, save) + move(1, 3), to: narrow,
             screen: ["ABZ", "aaaaaaaaaa", "abb", "cccccccccc", "cdd"], cursor: [3, 0]),
        Case(testDescription: "and only one of the two fits, with the cursor on a line that wraps", from: wide,
             output: rows(first, second, "fim", save) + move(1, 2), to: narrow,
             screen: ["aZaaaaaaaa", "abb", "cccccccccc", "cdd", "fim"], cursor: [2, 0], isEditing: [false]),
    ])
    func `the blank row of the saved position stays in a narrower terminal`(test: Case) throws { try check(test) }

    /// The saved position decides which blank rows go away, so a window that starts over from a snapshot has to know it.
    @Test(arguments: [
        (rows("top", "AB", "abcdefghijklm", "fim", save) + move(2, 3), [], [10]),
        (rows("h", "top", "AB", "abcdefghijklm", "fim", save) + move(2, 3), [], [10]),
        (rows("h", "top", "AB", "abcdefghijklm", "fim", save) + move(3, 12), [], [10]),
        // Below the screen, because only the cursor fits.
        (rows("AB", first, second, save) + move(1, 3), [10], [13, 10]),
        // Above the screen.
        (rows("AB" + save, first, second, "fim") + move(4, 1), [10], [13, 10]),
        // The next character is about to wrap after a blank column, and the snapshot takes another way to tell it.
        (rows("bbbbb", "bbbbbbbbbbbbbb", "cccccccccccccccc", "cc" + save, "") + move(3, 10), [11], [7]),
    ] as [(String, [Int], [Int])], [false, true])
    func `a window that got a snapshot stays equal to the service`(test: (output: String, before: [Int], after: [Int]), isEditing: Bool) throws {
        let both = BothSides(13, 5, (isEditing ? editing : "") + test.output)
        for columns in test.before { both.resize(columns, 5) }
        both.window.show(snapshot: both.service.snapshot())
        _ = try both.contents()
        for columns in test.after {
            both.resize(columns, 5)
            _ = try both.contents("\(columns) columns")
        }
        both.print(move(1, 1) + "Z")
        _ = try both.contents()
    }

    /// The position is the one of the ordinary screen, also while a program uses the alternate one.
    @Test(arguments: [
        rows("AB", first, second, save) + move(1, 3), rows("AB" + save, first, second, "fim") + move(4, 1), rows("AB", first, second),
    ], [("\u{1B}[?47h", "\u{1B}[?47l"), ("\u{1B}[?1049h", "\u{1B}[?1049l")])
    func `a window that got a snapshot of a full-screen program stays equal to the service`(output: String, screen: (enter: String, leave: String)) throws {
        let both = BothSides(13, 5, output)
        // The saved position ends up outside the screen.
        both.resize(10, 5)
        both.print(screen.enter + "menu")
        both.window.show(snapshot: both.service.snapshot())
        both.print(screen.leave)
        _ = try both.contents()
        both.resize(13, 5)
        both.print(restore + "Z")
        _ = try both.contents()
    }

    /// Like text, a painted row goes up instead of being dropped, whether or not the line of the cursor wraps.
    @Test(arguments: [("", 2), (save, 2), ("", 3)], [false, true])
    func `a row with only a background is not dropped`(last: (save: String, cursorRow: Int), isEditing: Bool) throws {
        let output = rows("h", "top", "AB", "abcdefghijklm", "fim", "\u{1B}[44m\u{1B}[K\u{1B}[m" + last.save) + move(last.cursorRow, 3)
        let both = BothSides(13, 5, (isEditing ? editing : "") + output)
        both.resize(10, 5)
        let contents = try both.contents()
        let isCut = isEditing && last.cursorRow == 3
        #expect(contents.history == (isCut ? ["h"] : ["h", "top"]))
        #expect(contents.screen == (isCut ? ["top", "AB", "abcdefghij", "fim", ""] : ["AB", "abcdefghij", "klm", "fim", ""]))
        let terminal = try #require(Mirror(reflecting: both.service).descendant("main") as? SwiftTerm.Terminal)
        let line = try #require(terminal.getLine(row: 4)), row = try #require(both.window.terminalContentSnapshot(region: .all)?.rows.last)
        #expect((0..<10).allSatisfy { line[$0].attribute.bg == .ansi256(code: 4) && row.cells[$0].attribute.bg == .ansi256(code: 4) })
        guard !last.save.isEmpty else { return }
        both.print(restore + "Z")
        #expect(try both.contents().screen == ["AB", "abcdefghij", "klm", "fim", "Z"])
    }

    /// The width comes first, so what it frees or takes counts before any row goes away. Only blank rows are dropped, and the
    /// text that does not fit goes up to the history.
    @Test(arguments: [
        Case(testDescription: "the line of the cursor wraps and takes the blank row", from: wide,
             output: rows("top", "abcdefghijklm", "CD", "fim") + move(2, 2), to: Grid(columns: 10, rows: 4), then: "",
             history: ["top"], screen: ["abcdefghij", "klm", "CD", "fim"], cursor: [1, 0], isEditing: [false]),
        Case(testDescription: "the line of the cursor wraps and does not fit", from: wide,
             output: rows("top", "abcdefghijklm", "CD", "fim") + move(2, 2), to: Grid(columns: 10, rows: 3), then: "",
             history: ["top", "abcdefghij"], screen: ["klm", "CD", "fim"], cursor: [1, 0], isEditing: [false]),
        Case(testDescription: "the paragraph of the cursor starts in the history", from: wide,
             output: rows("abcdefghijklmnopqrstuvwxyz", "1", "2", "3", "4") + move(1, 2), to: Grid(columns: 10, rows: 4), then: "",
             history: ["abcdefghij", "klmnopqrst", "uvwxyz"], screen: ["1", "2", "3", "4"], isEditing: [false]),
        Case(testDescription: "a paragraph wraps below", from: wide, output: rows("top", "AB", first, "fim") + move(2, 3),
             to: Grid(columns: 10, rows: 4), history: ["top"], screen: ["ABZ", "aaaaaaaaaa", "abb", "fim"], cursor: [3, 0]),
        Case(testDescription: "the row that a paragraph frees below is enough", output: rows("top", "AB", first, "fim") + move(2, 3),
             to: Grid(columns: 13, rows: 4), screen: ["top", "ABZ", first, "fim"], cursor: [3, 1]),
        Case(testDescription: "the row that the line of the cursor frees is not for the history",
             output: rows("1", first, "CD", "EF", "fim") + move(2, 3), to: Grid(columns: 13, rows: 4), then: "",
             history: ["1"], screen: [first, "CD", "EF", "fim"], cursor: [12, 0], isEditing: [false]),
        Case(testDescription: "the saved position goes with the text", from: wide,
             output: rows("top", "abcdefghijklm", "CD" + save, "fim") + move(2, 2), to: Grid(columns: 10, rows: 4),
             then: restore + "Z", history: ["top"], screen: ["abcdefghij", "klm", "CDZ", "fim"], isEditing: [false]),
        Case(testDescription: "the next character is about to wrap", from: wide,
             output: rows("top", "abcdefghijklmnopqrst", "CD", "fim") + move(3, 8), to: Grid(columns: 10, rows: 4),
             history: ["top"], screen: ["abcdefghij", "klmnopqrst", "ZD", "fim"], cursor: [1, 2], isEditing: [false]),
    ])
    func `fewer rows along with a new width do not lose text`(test: Case) throws { try check(test) }

    /// The width takes a row, and the text goes up to the history without cancelling the wrap.
    @Test func `the next character still wraps when the text below does not fit`() throws {
        try check(Case(
            testDescription: "", from: wide, output: rows("abcdefghijklmnopqrst", "CD", "EF", first) + move(2, 8), to: narrow,
            history: ["abcdefghij"], screen: ["klmnopqrst", "ZD", "EF", "aaaaaaaaaa", "abb"], cursor: [1, 1], isEditing: [false]
        ))
    }

    @Test(arguments: [false, true])
    func `S9 the rows of a paragraph count as one line`(isEditing: Bool) throws {
        let both = BothSides(13, 5, (isEditing ? editing : "") + rows("top", "AB", first) + move(2, 3))
        both.resize(10, 5)
        both.print("Z")
        #expect(try both.contents().lines == ["top", "ABZ", first])
    }

    @Test(arguments: [false, true])
    func `S10 the text that does not fit goes up to the history, and none is lost`(isEditing: Bool) throws {
        let both = BothSides(13, 5, (isEditing ? editing : "") + rows("top", "AB", first, second, third) + move(2, 3))
        both.resize(10, 5)
        let contents = try both.contents()
        #expect(contents.lines == ["top", "AB", first, second, third])
        #expect(contents.history == ["top", "AB", "aaaaaaaaaa"])
        #expect(contents.screen == ["abb", "cccccccccc", "cdd", "eeeeeeeeee", "eff"])
        #expect(contents.cursor[1] == 0)
    }

    /// The cursor is on the first of the two rows that the paragraph takes, and a single one shows.
    @Test func `a terminal of one row keeps the text after the cursor`() throws {
        let text = "abcdefghijklmnopqrstuvwxyz"
        let both = BothSides(10, 1, text + move(1, 1))
        both.resize(23, 1)
        #expect(try both.contents().lines == [text])
        #expect(try both.contents().screen == ["xyz"])
    }

    // MARK: What stays as it was

    @Test(arguments: [
        Case(testDescription: "(a) an empty terminal", output: "", screen: ["Z"], cursor: [1, 0]),
        Case(testDescription: "(b) nothing to shrink", output: rows("top", "AB") + move(1, 4), screen: ["topZ", "AB"]),
        Case(testDescription: "(c) the same size", output: rows("top", "AB") + move(1, 4), to: narrow, screen: ["topZ", "AB"]),
        Case(testDescription: "(d) a single row", from: Grid(columns: 10, rows: 1), output: "AB", to: Grid(columns: 13, rows: 1), screen: ["ABZ"]),
        Case(testDescription: "(e) after the end of the text", output: rows("top", "AB") + move(4, 8),
             screen: ["top", "AB", "", "       Z"], cursor: [8, 3]),
        Case(testDescription: "(f) past the new last column", from: wide, output: rows("top", "AB") + move(2, 12), to: narrow,
             screen: ["top", "AB       Z"]),
        Case(testDescription: "(g) a full line", output: "abcdefghij", screen: ["abcdefghijZ"]),
        Case(testDescription: "(h) restoring without saving", output: rows("top", "AB") + move(1, 4), then: restore + "Z", screen: ["Zop", "AB"]),
        Case(testDescription: "(i) the line someone edits", from: wide, output: "abcdefghijklm", to: narrow, then: "",
             screen: ["abcdefghij"], isEditing: [true]),
    ])
    func `S11 what does not wrap stays as it was`(test: Case) throws { try check(test) }
}
