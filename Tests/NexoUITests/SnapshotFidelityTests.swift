import Foundation
import NexoProtocol
@testable import NexoService
import NexoTerminal
@testable import NexoUI
import SwiftTerm
import Testing

/// What a full-screen program and a shell may do to a terminal, in an order where each step depends on those before it.
/// For a grid with at least 40 columns and 12 rows.
enum RecordedOutput {
    private static let esc = "\u{1B}"
    static let bytes = Array([
        // Ordinary text in color, with the cursor at row 4, column 9.
        "first line\r\n\(esc)[1;31mred\(esc)[m and \(esc)[38;2;18;171;52mrgb\(esc)[m\r\nação 👩‍💻 日本\r\n\(esc)[44mprompt $\(esc)[0;32m",
        // 1049, with the arrows, the paste, the mouse and the focus of an editor.
        "\(esc)[?1049;1h\(esc)[?2004h\(esc)[?1002;1006h\(esc)[?1004h\(esc)=\(esc)[2J\(esc)[H~\r\n~\r\n\(esc)[7m status ç \(esc)[m",
        // Region and a cursor saved with its color, its lines and the origin mode.
        "\(esc)[3;10r\(esc)[?6h\(esc)[2;5H\(esc)[1;35m\(esc)(0lqk\(esc)7\(esc)(B\(esc)[m\(esc)[8;1Hone\ntwo\nthree\(esc)8x\(esc)[?6l",
        // G1, insertion, and a line that does not wrap.
        "\(esc)(B\(esc))0\u{0E}qqq\u{0F}\(esc)[5;1Habc\(esc)[4h\(esc)[5;1Hxy\(esc)[4l\(esc)[?7l\(esc)[6;38Hoverflow",
        "\(esc)[?25l\(esc)[6 q",
        // The program ends, and what it left on is still on.
        "\(esc)[?1049lafter\(esc)[?7h\(esc)[?25h\(esc)[?1002l\(esc)[?1l\(esc)[r\(esc)[12;1H",
        // 47 finds what it had left, and 1047 does not.
        "\(esc)[?47h\(esc)[Hkept\(esc)[?47l shell \(esc)[?47h\(esc)[2;1Hmore\(esc)[?47l\(esc)[?1047hgone\(esc)[?1047l",
        // A full line, whose next character wraps, and a tab stop out of place.
        "\r\n\(esc)[3;1H\(esc)[1;4H\(esc)H\(esc)[12;1H" + String(repeating: "=", count: 40) + "\(esc)7\rback\(esc)8\(esc)[?7swrapped",
        "\(esc)[?7l\(esc)[?7r\r\n\ttab 🐈\(esc)[!p\(esc)[?1049h\(esc)[33mlast ç\(esc)[?5h",
    ].joined().utf8)
}

/// The engine of a window, without the view: what the snapshot has to recreate.
private final class WindowEngine: TerminalDelegate {
    private(set) var terminal: SwiftTerm.Terminal!

    init(_ grid: Grid, history: Int = 0) {
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = history
        options.cursorStyle = TerminalScreenView.cursorStyle
        terminal = SwiftTerm.Terminal(delegate: self, options: options)
        terminal.feed(byteArray: TerminalScreenView.reset)
    }

    func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {}

    /// As `TerminalScreenView` does.
    func feed(_ bytes: Data) {
        for piece in Array(bytes)[...].piecesForEngine { terminal.feed(buffer: piece) }
    }

    func feed(_ text: String) { feed(Data(text.utf8)) }

    func show(snapshot: Data) {
        feed(snapshot)
        terminal.restoreSavedPosition(from: snapshot)
    }

    /// Everything that decides what the next output does. Part of it is internal to the library, and a field that changes
    /// its name comes out as missing.
    var state: [String: String] {
        var state = Self.fields(of: terminal!, [
            "originMode", "insertMode", "wraparound", "applicationKeypad", "applicationCursor", "sendFocus", "lineFeedMode", "marginMode",
            "reverseWraparound", "bracketedPasteMode", "alternateScrollMode", "backarrowKeyMode", "cursorHidden", "gLevel", "gCharsets",
            "charset", "mouseMode", "curAttr",
        ])
        let buffer = terminal.buffer
        state.merge(Self.fields(of: buffer, [
            "_x", "_y", "pendingWrap", "_scrollTop", "_scrollBottom", "savedPendingWrap", "savedOriginMode", "savedMarginMode", "savedAttr",
            "savedCharset",
        ])) { $1 }
        // A new size may leave it outside the screen, and restoring brings it back.
        state["saved at"] = "\(max(buffer.savedX, 0)) \(min(max(buffer.savedY, 0), terminal.rows - 1))"
        state["tabStops"] = "\((Mirror(reflecting: buffer).descendant("tabStops") as? [Bool])?.prefix(terminal.cols) ?? [])"
        state["screen"] = terminal.isCurrentBufferAlternate ? "alternate" : "main"
        state["shape"] = "\(terminal.options.cursorStyle)"
        state["encoding"] = "\(terminal.hostPointerModes >> 3 & 7)"
        if state["marginMode"] == "true" { state["margins"] = "\(buffer.marginLeft) \(buffer.marginRight)" }
        for row in 0..<terminal.rows {
            let line = terminal.getLine(row: row)!
            // A cell nothing was written to looks the same as one with a space.
            state["row \(row)"] = (0..<terminal.cols).map { column in
                let cell = line[column], text = cell.getText()
                return (text == "\0" && cell.width == 1 ? " " : text) + "\(cell.width)" + cell.attribute.sgrSequence.dropFirst()
            }.joined(separator: "|")
        }
        return state
    }

    private static func fields(of object: Any, _ names: Set<String>) -> [String: String] {
        var found = Dictionary(uniqueKeysWithValues: names.map { ($0, "missing") })
        for case (let name?, let value) in Mirror(reflecting: object).children where names.contains(name) { found[name] = describe(value) }
        return found
    }

    /// Dictionaries come in any order.
    private static func describe(_ value: Any) -> String {
        if let set = value as? [UInt8: String] { return "\(set.sorted { $0.key < $1.key })" }
        if let sets = value as? [[UInt8: String]?] { return sets.map { describe($0 as Any) }.joined(separator: "/") }
        return "\(value)"
    }
}

/// A window that opens at any moment ends up as the one that saw everything.
@Suite struct SnapshotFidelityTests {
    private static let small = Grid(columns: 24, rows: 7), recorded = Grid(columns: 40, rows: 12)

    private func service(_ grid: Grid) -> TerminalEmulator {
        TerminalEmulator(grid: grid, palette: TerminalPalette.of(.light)) { _ in }
    }

    private func differences(_ expected: WindowEngine, _ actual: WindowEngine, _ when: String) -> [String] {
        let expected = expected.state, actual = actual.state
        return expected.keys.sorted().filter { expected[$0] != actual[$0] }
            .map { "\(when), \($0): \(expected[$0] ?? "") became \(actual[$0] ?? "")" }
    }

    /// On the screen in use and, by leaving it, on the other one.
    private func allDifferences(_ expected: WindowEngine, _ others: [(String, WindowEngine)]) -> [String] {
        var found = others.flatMap { differences(expected, $1, $0) }
        for exit in ["\u{1B}[?47l", "\u{1B}[?1049l"] {
            expected.feed(exit)
            for (name, window) in others {
                window.feed(exit)
                found += differences(expected, window, "\(name) after \(exit.dropFirst())")
            }
        }
        return found
    }

    @Test func `the cursor is a block until the program asks for another shape, also in a window that opens later`() {
        for (request, style) in [
            ("", .steadyBlock), ("\u{1B}[6 q", .steadyBar), ("\u{1B}[3 q", .blinkUnderline), ("\u{1B}[0 q", .steadyBlock),
        ] as [(String, CursorStyle)] {
            let service = service(Self.small), live = WindowEngine(Self.small), reopened = WindowEngine(Self.small)
            // What the program had before asking must not stay.
            live.feed(service.feed(Data("\u{1B}[4 q\u{1B}[0 q\(request)".utf8)))
            reopened.show(snapshot: service.snapshot())
            #expect(live.terminal.options.cursorStyle == style && reopened.terminal.options.cursorStyle == style, "\(style)")
        }
    }

    @Test(arguments: 0..<4)
    func `a snapshot after any byte, plus the rest, gives the same as the whole output`(part: Int) {
        let output = RecordedOutput.bytes, following = service(Self.recorded)
        let pieces = output.map { following.feed(Data([$0])) }
        let whole = WindowEngine(Self.recorded)
        whole.feed(service(Self.recorded).feed(Data(output)))
        let expected = whole.state, atEnd = following.snapshot()
        #expect(expected.values.allSatisfy { $0 != "missing" })

        let original = service(Self.recorded)
        for cut in 0...output.count {
            if cut > 0 { _ = original.feed(Data([output[cut - 1]])) }
            guard cut % 4 == part else { continue }
            let snapshot = original.snapshot(), rest = Data(pieces[cut...].joined())
            let window = WindowEngine(Self.recorded), copy = service(Self.recorded)
            window.show(snapshot: snapshot)
            window.feed(rest)
            _ = copy.feed(snapshot)
            _ = copy.feed(rest)
            let actual = window.state
            #expect(expected.keys.sorted().filter { expected[$0] != actual[$0] }.isEmpty, "\(cut)")
            #expect(copy.snapshot() == atEnd, "\(cut)")        }
    }

    /// Orders nobody would think of. The seed is fixed, so a failure always comes back.
    @Test(arguments: 0..<6)
    func `any mix of sequences survives a snapshot, also with a new size in between`(seed: Int) {
        let resized = [nil, Grid(columns: 31, rows: 10), Grid(columns: 17, rows: 5)][seed % 3]
        var random = Seeded(state: UInt64(9100 + seed))
        for _ in 0..<100 {
            let pieces = (0..<Int.random(in: 1...25, using: &random)).map { _ in Self.vocabulary.randomElement(using: &random)! }
            let output = Array(pieces.joined().utf8), cut = Int.random(in: 0...output.count, using: &random)
            // Only with history do lines come back to a taller screen.
            let history = resized == nil ? 0 : historyLines
            let live = WindowEngine(Self.small, history: history), service = service(Self.small)
            let start = service.feed(Data(output[..<cut]))
            if let resized {
                live.feed(start)
                live.terminal.changeWidth(columns: resized.columns, rows: resized.rows)
                live.terminal.resize(cols: resized.columns, rows: resized.rows)
                service.resize(resized)
            }
            let reopened = WindowEngine(resized ?? Self.small, history: history), later = WindowEngine(resized ?? Self.small, history: history)
            reopened.show(snapshot: service.snapshot())
            let rest = service.feed(Data(output[cut...]))
            reopened.feed(rest)
            live.feed(resized == nil ? self.service(Self.small).feed(Data(output)) : rest)
            // This one says whether the service saw the same as the window.
            later.show(snapshot: service.snapshot())
            let found = allDifferences(live, [("reopened", reopened), ("service", later)])
            #expect(found.isEmpty, "\(pieces) cut at \(cut): \(found.first ?? "")")
        }
    }

    /// Turning them off takes away only those of the screen in use, and a restored cursor turns them on again.
    @Test(arguments: [
        ("\u{1B}[?69h\u{1B}[3;12s\u{1B}[?1049h\u{1B}[!p", "\u{1B}[?1049l"),
        ("\u{1B}[?69h\u{1B}[3;12s\u{1B}[?1049h\u{1B}[?69l", "\u{1B}[?1049l"),
        ("\u{1B}[?69h\u{1B}[3;12s\u{1B}7\u{1B}[?47h\u{1B}[?69l\u{1B}[?47l", "\u{1B}8"),
        ("\u{1B}[?69h\u{1B}[?47h\u{1B}[3;12s\u{1B}[?47l", "\u{1B}[?47h"),
    ])
    func `each screen keeps its margins when they are turned off on the other one`(output: String, next: String) {
        let service = service(Self.small), live = WindowEngine(Self.small), reopened = WindowEngine(Self.small), later = WindowEngine(Self.small)
        live.feed(service.feed(Data(output.utf8)))
        reopened.show(snapshot: service.snapshot())
        let rest = service.feed(Data(next.utf8))
        live.feed(rest)
        reopened.feed(rest)
        later.show(snapshot: service.snapshot())
        #expect(live.state["margins"] == "2 11")
        let found = differences(live, reopened, "reopened") + differences(live, later, "service")
        #expect(found.isEmpty, "\(found.first ?? "")")
    }

    /// While a new shell opens below the text of the last one, the service changes some of what it asks.
    @Test(arguments: 0..<4)
    func `any mix of sequences below restored text looks the same in the window, now and reopened`(seed: Int) {
        var random = Seeded(state: UInt64(4200 + seed))
        for _ in 0..<100 {
            let pieces = (0..<Int.random(in: 1...25, using: &random)).map { _ in
                (Self.vocabulary + ["\u{1B}c", "\u{1B}[1J", "\u{1B}[H\u{1B}[J"]).randomElement(using: &random)!
            }
            let live = WindowEngine(Self.small, history: historyLines), reopened = WindowEngine(Self.small, history: historyLines)
            let service = service(Self.small)
            live.feed(service.showPrevious(Data("one\ntwo\nthree".utf8)))
            live.feed(service.markRestored(at: "09:18"))
            live.feed(service.feed(Data(pieces.joined().utf8)))
            reopened.show(snapshot: service.snapshot())
            let found = allDifferences(live, [("reopened", reopened)])
            #expect(found.isEmpty, "\(pieces): \(found.first ?? "")")
        }
    }

    private static let vocabulary = [
        "abc", "x", "ção", "日本", "👩‍💻", "🇧🇷", "🐈", "e\u{301}", "qqq", String(repeating: "=", count: 24), "\r\n", "\n", "\r", "\u{08}", "\t",
        "\u{1B}[?1049h", "\u{1B}[?1049l", "\u{1B}[?47h", "\u{1B}[?47l", "\u{1B}[?1047h", "\u{1B}[?1047l", "\u{1B}[?1;1049;25l",
        "\u{1B}[?1049;2004h", "\u{1B}7", "\u{1B}8", "\u{1B}[s", "\u{1B}[u", "\u{1B}[?1048h", "\u{1B}[?1048l", "\u{1B}[2;5r", "\u{1B}[r",
        "\u{1B}[3;4H", "\u{1B}[7;24H", "\u{1B}[H", "\u{1B}[2J", "\u{1B}[K", "\u{1B}[J", "\u{1B}[L", "\u{1B}[M", "\u{1B}M", "\u{1B}[2P",
        "\u{1B}[2@", "\u{1B}[S", "\u{1B}[A", "\u{1B}[2b", "\u{1B}[?6h", "\u{1B}[?6l", "\u{1B}[?7l", "\u{1B}[?7h", "\u{1B}[?7s",
        "\u{1B}[?7;2004r", "\u{1B}[4h", "\u{1B}[4l", "\u{1B}[20h", "\u{1B}[20l", "\u{1B}=", "\u{1B}>", "\u{1B}[?1h", "\u{1B}[?1l",
        "\u{1B}[?2004h", "\u{1B}[?2004s", "\u{1B}[?1002h", "\u{1B}[?1006h", "\u{1B}[?1003l", "\u{1B}[?1004h", "\u{1B}[?1004l",
        "\u{1B}[?1007l", "\u{1B}(0", "\u{1B}(B", "\u{1B})0", "\u{1B})B", "\u{0E}", "\u{0F}", "\u{1B}*0", "\u{1B}n", "\u{1B}%G",
        "\u{1B}[31m", "\u{1B}[1;4m", "\u{1B}[m", "\u{1B}[48;5;200m", "\u{1B}[38;2;1;2;3m", "\u{1B}[4:3;58;5;9m", "\u{1B}[4 q",
        "\u{1B}[0 q", "\u{1B}[9 q", "\u{1B}[?25l", "\u{1B}[?25h", "\u{1B}[!p", "\u{1B}[3g", "\u{1B}H", "\u{1B}[?45h", "\u{1B}[?69h",
        "\u{1B}[3;12s", "\u{1B}#8", "\u{1B}[3J", "\u{1B}[?5h", "\u{1B}[?67h",
    ]
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
