import AppKit
import NexoProtocol
@testable import NexoService
@testable import NexoUI
import SwiftTerm
import Testing

/// What a terminal has in its history and on its screen, read in the same way from the service and from the window.
struct Contents: Equatable {
    struct Row: Equatable {
        /// One for each character. A cell nothing was written to is a space.
        var characters: [String]
        var continuesPrevious: Bool
        /// Only the last column has nothing written.
        var leavesLastColumn: Bool
        var startsWide: Bool

        init(_ cells: [(text: String, width: Int)], continuesPrevious: Bool) {
            func isBlank(_ index: Int) -> Bool { cells[index].width == 1 && ["", "\0"].contains(cells[index].text) }
            characters = cells.indices.filter { cells[$0].width != 0 }.map { isBlank($0) ? " " : cells[$0].text }
            self.continuesPrevious = continuesPrevious
            leavesLastColumn = cells.count > 1 && isBlank(cells.count - 1) && !isBlank(cells.count - 2)
            startsWide = cells.first?.width == 2
        }

        var text: String { Self.trimmed(characters) }

        static func trimmed(_ characters: [String]) -> String {
            characters[..<(characters.lastIndex { $0 != " " }.map { $0 + 1 } ?? 0)].joined()
        }
    }

    var rows: [Row]
    var cursor: [Int]
    /// How many of the rows are the screen. The others are the history.
    let height: Int

    init(_ emulator: TerminalEmulator, grid: Grid, onlyScreen: Bool = false) throws {
        let terminal = try #require(Mirror(reflecting: emulator).descendant("terminal") as? SwiftTerm.Terminal)
        // The lines are numbered from the start of the session, and a full history no longer has the first ones.
        let first = terminal.buffer.totalLinesTrimmed, top = first + terminal.getTopVisibleRow()
        rows = ((onlyScreen ? top : first)..<(top + terminal.rows)).compactMap(terminal.getScrollInvariantLine).map { line in
            Row((0..<terminal.cols).map { (terminal.getText(for: line[$0]), line.getWidth(index: $0)) }, continuesPrevious: line.isWrapped)
        }
        #expect((terminal.cols, terminal.rows) == (grid.columns, grid.rows))
        cursor = [terminal.getCursorLocation().x, terminal.getCursorLocation().y]
        height = grid.rows
    }

    @MainActor
    init(_ screen: TerminalScreenView, grid: Grid, onlyScreen: Bool = false) throws {
        let snapshot = try #require(screen.terminalContentSnapshot(region: onlyScreen ? .history(maximumScrollbackRows: 0) : .all))
        rows = snapshot.rows.map { row in
            Row(row.cells.prefix(grid.columns).map { ($0.text, $0.width) }, continuesPrevious: row.isWrapped)
        }
        #expect(snapshot.dimensions == TerminalDimensions(cols: grid.columns, rows: grid.rows))
        cursor = [snapshot.cursorColumn, snapshot.cursorRow - snapshot.liveTopRow]
        height = grid.rows
    }

    var history: [String] { rows.dropLast(height).map(\.text) }
    var screen: [String] { rows.suffix(height).map(\.text) }

    /// The text as the program wrote it: without the breaks of the width, nor the column that a wide character leaves empty
    /// when it does not fit. Ends at the last line with something.
    var lines: [String] {
        var lines: [[String]] = []
        for (index, row) in rows.enumerated() {
            let next = index + 1 < rows.count && rows[index + 1].continuesPrevious ? rows[index + 1] : nil
            let characters = next?.startsWide == true && row.leavesLastColumn ? Array(row.characters.dropLast()) : row.characters
            if row.continuesPrevious, !lines.isEmpty { lines[lines.count - 1] += characters } else { lines.append(characters) }
        }
        let texts = lines.map(Row.trimmed)
        return Array(texts[..<(texts.lastIndex { !$0.isEmpty }.map { $0 + 1 } ?? 0)])
    }
}

/// The same terminal in the service and in a window. The window gets what the service hands it, as in the app.
@MainActor
final class BothSides {
    let service: TerminalEmulator
    let window: TerminalScreenView
    private(set) var grid: Grid

    init(_ columns: Int, _ rows: Int, _ output: String = "") {
        Fonts.register()
        grid = Grid(columns: columns, rows: rows)
        service = TerminalEmulator(grid: grid, palette: TerminalPalette.of(.light)) { _ in }
        window = TerminalScreenView(grid: grid, theme: .light, clipboard: FakeClipboard())
        window.show(snapshot: Data())
        print(output)
    }

    func print(_ output: String) { window.show(output: service.feed(Data(output.utf8))) }

    func resize(_ columns: Int, _ rows: Int) {
        grid = Grid(columns: columns, rows: rows)
        service.resize(grid)
        window.resize(to: grid)
    }

    /// A window that opens now.
    func reopened() -> TerminalScreenView {
        let view = TerminalScreenView(grid: grid, theme: .light, clipboard: FakeClipboard())
        view.show(snapshot: service.snapshot())
        return view
    }

    /// What both have, which must be the same.
    func contents(_ comment: Comment? = nil, _ location: SourceLocation = #_sourceLocation) throws -> Contents {
        let contents = try Contents(service, grid: grid)
        #expect(try contents == Contents(window, grid: grid), comment, sourceLocation: location)
        return contents
    }
}

let editing = "\u{1B}[?2004h"

/// Growing a terminal with emoji or ideograms used to end the window, and the service with every shell.
@MainActor
@Suite(.serialized)
struct WideCharacterResizeTests {
    private static let mixed = "漢漢漢漢漢漢aaaaaaaaa" + String(repeating: "漢", count: 18)

    /// The smallest output known to end the process, only in the window.
    @Test(arguments: [true, false])
    func `one more column does not end the window`(isEditing: Bool) throws {
        Fonts.register()
        let window = TerminalScreenView(grid: Grid(columns: 30, rows: 5), theme: .light, clipboard: FakeClipboard())
        window.show(snapshot: Data())
        window.show(output: Data(((isEditing ? editing : "") + Self.mixed).utf8))
        window.resize(to: Grid(columns: 9, rows: 2))
        window.show(output: Data("\r\n漢a".utf8))
        window.resize(to: Grid(columns: 10, rows: 2))
        window.show(output: Data("Z".utf8))
        let lines = try Contents(window, grid: Grid(columns: 10, rows: 2)).lines
        #expect(lines.last == "漢aZ")
        #expect(isEditing || lines == [Self.mixed, "漢aZ"])
    }

    @Test(arguments: [true, false])
    func `the smallest case keeps the text on both sides`(isEditing: Bool) throws {
        let both = BothSides(30, 5, (isEditing ? editing : "") + Self.mixed)
        both.resize(9, 2)
        both.print("\r\n漢a")
        both.resize(10, 2)
        both.print("Z")
        let lines = try both.contents().lines
        #expect(lines.filter { $0.contains("漢aZ") } == ["漢aZ"] && lines.last == "漢aZ")
        #expect(isEditing || lines == [Self.mixed, "漢aZ"])
    }

    /// The second row of the paragraph starts and ends with a wide character, and going down one column cuts the last one.
    @Test(arguments: [
        (11, String(repeating: "漢", count: 6)), (20, "漢b" + String(repeating: "漢", count: 9)),
        (89, String(repeating: "漢", count: 45)), (131, String(repeating: "漢", count: 66)),
    ], [true, false])
    func `one column less and back keeps the text`(narrow: (columns: Int, secondRow: String), isEditing: Bool) throws {
        let columns = narrow.columns, letters = String(repeating: "x", count: columns + 1)
        let both = BothSides(columns + 1, 13, "0123456789\r\n" + (isEditing ? editing : "") + letters + narrow.secondRow)
        both.resize(columns, 13)
        both.print("\r\n漢a")
        both.resize(columns + 1, 13)
        both.print("Z")
        let lines = try both.contents().lines
        #expect(lines.first == "0123456789" && lines.last == "漢aZ")
        #expect(lines.filter { $0.contains("0") }.count == 1 && lines.filter { $0.contains("Z") }.count == 1)
        if isEditing {
            // Going down cuts the line someone is editing, which the editor writes again.
            #expect(lines.joined().count { $0 == "x" } == columns)
        } else {
            #expect(lines == ["0123456789", letters + narrow.secondRow, "漢aZ"])
        }
    }

    @Test(arguments: [true, false])
    func `a full-screen program open meanwhile does not spoil the text behind it`(isEditing: Bool) throws {
        let wide = String(repeating: "漢", count: 31), letters = String(repeating: "x", count: 62)
        let both = BothSides(62, 13, (isEditing ? editing : "") + "0123456789\r\n" + letters + wide)
        // Apart from the ideograms behind it.
        both.print("\u{1B}[?1049h" + String(repeating: "字", count: 31))
        both.resize(61, 13)
        both.print("\u{1B}[?1049l\r\n漢a\u{1B}[?1049h")
        both.resize(62, 13)
        both.print("\u{1B}[?1049lZ")
        // Of the unfinished line, each row lost what was past the narrower width.
        #expect(try both.contents().lines == ["0123456789", String(letters.dropLast()) + wide.dropLast(), "漢aZ"])
    }

    @Test func `a wide character pushed into the last column becomes a blank, and nothing else changes`() throws {
        let both = BothSides(10, 5, "0123456789\r\nxxxxxxxxxx漢aaaaaa漢")
        both.print("\u{1B}[3;3H\u{1B}[1@\r\n漢a")
        both.resize(11, 5)
        both.print("Z")
        #expect(try both.contents().rows.map(\.text) == ["0123456789", "xxxxxxxxxx", "漢 aaaaaa", "漢aZ", ""])
    }

    @Test func `the column a wide character leaves empty is neither a break nor a space`() throws {
        let family = "👩‍💻 e\u{301} ok"
        let both = BothSides(10, 5, "aaaaaaaaa漢bb\r\n0123456789012345\r\n\(family)\r\nfim ✅")
        for columns in [13, 9, 12] {
            both.resize(columns, 5)
            #expect(try both.contents().lines == ["aaaaaaaaa漢bb", "0123456789012345", family, "fim ✅"])
        }
        both.print("Z")
        let contents = try both.contents()
        #expect(contents.lines == ["aaaaaaaaa漢bb", "0123456789012345", family, "fim ✅Z"])
        let characters = contents.rows.flatMap(\.characters)
        #expect(characters.contains("👩‍💻") && characters.contains { Array($0.unicodeScalars) == ["e", "\u{301}"] })
    }

    /// Without color, with a background, and on a line that comes in by scrolling already painted, with the column that
    /// stays empty.
    @Test(arguments: ["", "\u{1B}[44m", "\r\n\n\n\n\u{1B}[44m\r\n"])
    func `a window that reopens and then grows shows the same as one that never closed`(before: String) throws {
        let text = "aaaaaaaaa漢bb"
        let both = BothSides(10, 5, before + text)
        let reopened = both.reopened(), wide = Grid(columns: 13, rows: 5)
        both.resize(13, 5)
        reopened.resize(to: wide)
        let contents = try both.contents()
        #expect(try Contents(reopened, grid: wide) == contents)
        #expect(contents.rows.map(\.text).filter { !$0.isEmpty } == [text])
    }

    /// What is painted after the text is not text, however the width changed before the window reopened.
    @Test func `a painted line is not longer for a window that reopens`() throws {
        let both = BothSides(10, 5, "\r\n\n\n\n\u{1B}[44m\r\nab\u{1B}[41m\u{1B}[K\r\n漢c\r\n漢aa漢漢ef")
        for columns in [7, 13, 8, 11, 6] {
            let reopened = both.reopened()
            #expect(try Contents(reopened, grid: both.grid) == both.contents())
            both.resize(columns, 5)
            reopened.resize(to: both.grid)
            let contents = try both.contents()
            #expect(try Contents(reopened, grid: both.grid) == contents, "\(columns) columns")
            #expect(contents.lines.filter { !$0.isEmpty } == ["ab", "漢c", "漢aa漢漢ef"])
        }
    }

    struct Blank: CustomTestStringConvertible {
        let testDescription: String
        let columns: Int
        let output: String
        /// A narrower width before the window reopens, and what comes after it.
        var cut: (columns: Int, output: String)?
        /// After the window reopens.
        let widths: [Int]
        let lines: [String]
    }

    /// The first half of a wide character is written over, or the second one is cut, and the other half stays blank with the
    /// style of the character. It is not a space, wherever it is.
    @Test(arguments: [
        Blank(testDescription: "in the last column, before a wide character", columns: 5,
              output: "abc漢\u{1B}[1;4Hx漢b", widths: [9, 4, 7], lines: ["abcx漢b"]),
        Blank(testDescription: "in the middle, until a width puts it in the last column", columns: 10,
              output: "abc漢漢b\u{1B}[1;4Hx\u{1B}[1;9H", widths: [5, 10, 7], lines: ["abcx漢b"]),
        Blank(testDescription: "after all the text", columns: 6,
              output: "abcd漢\u{1B}[1;5Hx\r\nab", widths: [5, 4, 8], lines: ["abcdx", "ab"]),
        Blank(testDescription: "where the line someone edits was cut", columns: 6,
              output: "\u{1B}[?2004habcd漢漢漢漢", cut: (5, "\r\n"), widths: [6, 9, 7], lines: ["abcd漢漢"]),
        Blank(testDescription: "under the cursor, with the next character about to wrap", columns: 6,
              output: "\u{1B}[?2004habcd漢", cut: (5, ""), widths: [], lines: ["abcd"]),
        Blank(testDescription: "under the cursor, and then the terminal grows", columns: 6,
              output: "\u{1B}[?2004habcd漢", cut: (5, ""), widths: [6, 9, 7], lines: ["abcd"]),
    ], ["31", "1", "7", "4;32;44", "44"])
    func `half of a wide character stays blank for a window that reopens`(blank: Blank, style: String) throws {
        let both = BothSides(blank.columns, 5, "\u{1B}[\(style)m" + blank.output)
        if let cut = blank.cut {
            both.resize(cut.columns, 5)
            both.print(cut.output)
        }
        let reopened = both.reopened()
        #expect(try Contents(reopened, grid: both.grid) == both.contents())
        for columns in blank.widths {
            both.resize(columns, 5)
            reopened.resize(to: both.grid)
            #expect(try Contents(reopened, grid: both.grid) == both.contents(), "\(columns) columns")
        }
        #expect(try both.contents().lines == blank.lines)
        both.print("Z")
        reopened.show(output: Data("Z".utf8))
        #expect(try Contents(reopened, grid: both.grid) == both.contents())
    }

    @Test func `a line with its end erased does not stick to the wide character that follows`() throws {
        let both = BothSides(10, 5, "aaaaaaaaaa漢b\u{1B}[1;6H\u{1B}[K")
        let reopened = both.reopened(), wide = Grid(columns: 13, rows: 5)
        both.resize(13, 5)
        reopened.resize(to: wide)
        _ = try both.contents()
        let rows = try Contents(reopened, grid: wide).rows.map(\.text)
        #expect(rows.contains("aaaaa") && rows.contains("漢b"))
        #expect(!rows.contains { $0.contains("aaaaa漢b") })
    }

    enum Filling: CaseIterable { case nothing, narrow, wide }

    @Test(arguments: Filling.allCases)
    func `an empty terminal, plain letters and a history scrolled up keep working`(filling: Filling) throws {
        let numbers = (1...30).map { ($0 < 10 ? "0" : "") + String($0) }
        let lines: [String] = switch filling {
        case .nothing: []
        case .narrow: numbers.map { "linha \($0) abcdefghijklmnop" }
        case .wide: numbers.map { "linha \($0) 漢✅ abcdefghij" }
        }
        let both = BothSides(20, 5, lines.map { $0 + "\r\n" }.joined())
        if filling == .wide {
            both.window.scroll(.history, lines: 1000, at: .zero)
            #expect(both.window.history?.offset == 0)
        }
        both.resize(17, 5)
        _ = try both.contents()
        both.resize(23, 5)
        both.print("Z")
        let contents = try both.contents()
        #expect(contents.lines == lines + ["Z"])
        if filling == .nothing { #expect(contents.rows[0].text == "Z" && contents.cursor == [1, 0]) }
    }
}

// MARK: - Random widths

/// Always the same numbers for the same seed (SplitMix64).
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A terminal that goes from one end of the widths to the other, 1 to 3 columns at a time, with some steps back.
private struct Series {
    enum Cursor: CaseIterable {
        /// A line the program did not finish. All of it wraps.
        case unfinished
        /// Someone edits a single character, which no width cuts.
        case editingShort
        /// Someone edits a long line. Going down cuts it, and only the others are checked.
        case editingLong
    }

    static let widths = 2...200
    let seed: UInt64, rows: Int, cursor: Cursor
    let lines: [String]
    let lastLine: String
    let columns: [Int]

    init(seed: UInt64, rows: Int, cursor: Cursor) {
        var generator = SeededGenerator(state: seed)
        func text(_ count: Int) -> String {
            (0..<count).map { _ in ["a", "b", "x", "漢", "字", "✅", "🚀", "👩‍💻", "e\u{301}", "7"].randomElement(using: &generator)! }.joined()
        }
        self.seed = seed
        self.rows = rows
        self.cursor = cursor
        // In two columns this takes at most some 2,600 rows, and the history has 5,000.
        lines = (0..<24).map { _ in text(.random(in: Bool.random(using: &generator) ? 1...12 : 40...200, using: &generator)) }
        lastLine = cursor == .editingShort ? ["a", "漢", "🚀"].randomElement(using: &generator)! : text(.random(in: 20...150, using: &generator))
        let grows = seed.isMultiple(of: 2)
        var columns = [grows ? Self.widths.lowerBound : Self.widths.upperBound]
        let end = grows ? Self.widths.upperBound : Self.widths.lowerBound
        while let last = columns.last, last != end {
            let step = Int.random(in: 1...3, using: &generator) * (Int.random(in: 0..<4, using: &generator) == 0 ? -1 : 1)
            let next = min(max(last + (grows ? step : -step), Self.widths.lowerBound), Self.widths.upperBound)
            if next != last { columns.append(next) }
        }
        self.columns = columns
    }

    static let all: [Series] = [1, 2, 5, 13].enumerated().flatMap { index, rows in
        // Up and down, with and without someone editing, for each height.
        [Cursor.unfinished, .unfinished, .editingShort, .editingShort, .editingLong].enumerated().map { place, cursor in
            Series(seed: UInt64(20_261_225 + index * 5 + place), rows: rows, cursor: cursor)
        }
    }
}

/// The cursor in the middle of the screen, as in a program that draws, with text below it and a saved position at the end.
/// What is below fits on the screen in the smallest width, so the cursor never has to leave its character.
private struct MiddleSeries {
    static let widths = 12...90
    let seed: UInt64, rows: Int, isEditing: Bool
    let above: [String], below: [String]
    let line: String
    let columns: [Int]

    init(seed: UInt64, rows: Int, isEditing: Bool) {
        var generator = SeededGenerator(state: seed)
        func text(_ count: Int) -> String {
            (0..<count).map { _ in ["a", "b", "x", "漢", "字", "✅", "🚀", "👩‍💻", "e\u{301}", "7"].randomElement(using: &generator)! }.joined()
        }
        self.seed = seed
        self.rows = rows
        self.isEditing = isEditing
        above = (0..<12).map { _ in text(.random(in: Bool.random(using: &generator) ? 1...12 : 30...120, using: &generator)) }
        let grows = seed.isMultiple(of: 2)
        let start = grows ? Self.widths.lowerBound : Self.widths.upperBound, end = grows ? Self.widths.upperBound : Self.widths.lowerBound
        // The line someone edits is short, and no width cuts it. The other one wraps. In a full row, the next character would
        // go to the row below, over other text.
        var line = ""
        repeat {
            line = text(isEditing ? .random(in: 2...5, using: &generator) : .random(in: 8...14, using: &generator))
        } while [start, end].contains { Self.layout(line, $0).column == $0 }
        self.line = line
        var below: [String] = [], free = rows - Self.layout(line, Self.widths.lowerBound).rows
        while free > 0 {
            let next = text(.random(in: 6...(free > 1 ? 7 * free : 6), using: &generator)), size = Self.layout(next, Self.widths.lowerBound)
            // Room also for the letter that goes after the last one.
            if size.rows > free || size.column == Self.widths.lowerBound || Self.layout(next, start).column == start { continue }
            below.append(next)
            free -= size.rows
        }
        self.below = below
        var columns = [start]
        while let last = columns.last, last != end {
            let step = Int.random(in: 1...3, using: &generator) * (Int.random(in: 0..<4, using: &generator) == 0 ? -1 : 1)
            let next = min(max(last + (grows ? step : -step), Self.widths.lowerBound), Self.widths.upperBound)
            if next != last { columns.append(next) }
        }
        self.columns = columns
    }

    /// How many rows a text takes, and how many columns of the last one.
    static func layout(_ text: String, _ columns: Int) -> (rows: Int, column: Int) {
        let wide: Set<Character> = ["漢", "字", "✅", "🚀", "👩‍💻"]
        var rows = 1, column = 0
        for character in text {
            let width = wide.contains(character) ? 2 : 1
            if column + width > columns {
                rows += 1
                column = 0
            }
            column += width
        }
        return (rows, column)
    }

    /// Goes to the end of the last line, saves the position, and goes up to the end of the line in the middle.
    var output: String {
        let width = columns[0], place = Self.layout(line, width)
        let up = below.map { Self.layout($0, width).rows }.reduce(0, +)
        let text = (above + [line] + below).joined(separator: "\r\n")
        let goBack = "\u{1B}7\r\u{1B}[\(up)A\u{1B}[\(place.column + 1)G"
        return (isEditing ? editing : "") + text + goBack
    }

    /// Up and down, for each height, with and without someone editing, twice.
    static let all: [MiddleSeries] = (0..<16).map { (index: Int) -> MiddleSeries in
        let rows = [5, 13][index / 2 % 2], isEditing = index / 4 % 2 == 0
        return MiddleSeries(seed: UInt64(20_261_300 + index), rows: rows, isEditing: isEditing)
    }
}

extension WideCharacterResizeTests {
    @Test func `the series with the cursor in the middle are always the same, and go through every width`() {
        #expect(Set(MiddleSeries.all.flatMap(\.columns)) == Set(MiddleSeries.widths))
        for (first, second) in zip(MiddleSeries.all, MiddleSeries.all.map { MiddleSeries(seed: $0.seed, rows: $0.rows, isEditing: $0.isEditing) }) {
            #expect(first.columns == second.columns && first.output == second.output)
            #expect(!first.below.isEmpty)
        }
    }

    @Test(arguments: MiddleSeries.all.indices)
    func `any width keeps the cursor in the middle, and the saved position, on their characters`(index: Int) throws {
        let series = MiddleSeries.all[index]
        let both = BothSides(series.columns[0], series.rows, series.output)
        for (step, columns) in series.columns.enumerated().dropFirst() {
            both.resize(columns, series.rows)
            // As when the window falls behind.
            if step == series.columns.count / 2 { both.window.show(snapshot: both.service.snapshot()) }
            let isSame = try Contents(both.service, grid: both.grid, onlyScreen: true)
                == Contents(both.window, grid: both.grid, onlyScreen: true)
            #expect(isSame, "seed \(series.seed), \(columns) columns, step \(step)")
            if !isSame { return }
        }
        let end: Comment = "seed \(series.seed), \(both.grid.columns) columns, at the end"
        both.print("Z")
        _ = try both.contents(end)
        both.print("\u{1B}8S")
        let lines = try both.contents(end).lines
        var expected = series.above + [series.line + "Z"] + series.below
        expected[expected.count - 1] += "S"
        #expect(zip(lines, expected).enumerated().first { $1.0 != $1.1 }?.offset == nil && lines.count == expected.count, end)
    }

    @Test func `the random series go through every width, always in the same way`() {
        #expect(Set(Series.all.flatMap(\.columns)) == Set(Series.widths))
        for (first, second) in zip(Series.all, Series.all.map { Series(seed: $0.seed, rows: $0.rows, cursor: $0.cursor) }) {
            #expect(first.columns == second.columns && first.lines == second.lines && first.lastLine == second.lastLine)
            #expect(zip(first.columns, first.columns.dropFirst()).allSatisfy { (1...3).contains(abs($0 - $1)) })
        }
    }

    @Test(arguments: Series.all.indices)
    func `any width keeps the text, the cursor and both sides equal`(index: Int) throws {
        let series = Series.all[index]
        let both = BothSides(series.columns[0], series.rows, series.lines.map { $0 + "\r\n" }.joined())
        both.print((series.cursor == .unfinished ? "" : editing) + series.lastLine)
        for (step, columns) in series.columns.enumerated().dropFirst() {
            both.resize(columns, series.rows)
            // All the history at each step would take most of the time. It is compared at the end.
            let isSame = try Contents(both.service, grid: both.grid, onlyScreen: true)
                == Contents(both.window, grid: both.grid, onlyScreen: true)
            #expect(isSame, "seed \(series.seed), \(columns) columns, step \(step)")
            if !isSame { return }
        }
        both.print("Z")
        let end: Comment = "seed \(series.seed), \(both.grid.columns) columns, at the end"
        let lines = try both.contents(end).lines
        if series.cursor == .editingLong {
            #expect(Array(lines.prefix(series.lines.count)) == series.lines, end)
        } else {
            // The number of the line says enough, and all the text would not.
            let expected = series.lines + [series.lastLine + "Z"]
            #expect(zip(lines, expected).enumerated().first { $1.0 != $1.1 }?.offset == nil && lines.count == expected.count, end)
        }
    }
}
