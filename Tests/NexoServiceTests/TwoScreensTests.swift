import Foundation
import NexoProtocol
@testable import NexoService
import Testing

private let esc = "\u{1B}"

/// A terminal of 62 columns and 13 rows, and what it answered.
private final class Service {
    private(set) var emulator: TerminalEmulator!
    var answers = ""

    init(columns: Int = 62, rows: Int = 13) {
        emulator = TerminalEmulator(grid: Grid(columns: columns, rows: rows), palette: light) { [unowned self] in
            answers += String(decoding: $0, as: UTF8.self)
        }
    }

    /// A window that opens now, played by another terminal.
    func reopened(columns: Int = 62, rows: Int = 13) -> Service {
        let copy = Service(columns: columns, rows: rows)
        _ = copy.emulator.feed(emulator.snapshot())
        return copy
    }

    @discardableResult
    func feed(_ text: String) -> String { String(decoding: emulator.feed(Data(text.utf8)), as: UTF8.self) }

    var snapshot: String { String(decoding: emulator.snapshot(), as: UTF8.self) }
    var savedText: String { String(decoding: emulator.savedText(), as: UTF8.self) }

    /// Where the cursor is, as a program asks.
    var cursor: String {
        answers = ""
        feed("\(esc)[6n")
        return answers
    }
}

@Suite struct AlternateScreenTests {
    @Test(arguments: [false, true], [1049, 1047, 47])
    func `leaving the full screen brings back the ordinary text`(reopening: Bool, mode: Int) {
        let service = Service()
        service.feed("one\r\ntwo\r\nthree\r\n\(esc)[31mprompt% \(esc)[?\(mode)h\(esc)[2J\(esc)[5;20Hin the editor")
        let seen = reopening ? service.reopened() : service
        #expect(seen.snapshot.contains("in the editor") && seen.snapshot.contains("three"))
        seen.feed("\(esc)[?\(mode)l")
        // Only 1049 also brings back the cursor.
        #expect(seen.cursor == (mode == 1049 ? "\(esc)[4;9R" : "\(esc)[5;33R"))
        #expect(seen.savedText == "one\ntwo\nthree\nprompt% ")
        seen.feed("\(esc)[4;9Hls")
        #expect(seen.savedText == "one\ntwo\nthree\nprompt% ls")
    }

    @Test func `the history is not lost behind a full-screen program`() {
        let service = Service()
        service.feed((1...6000).map { "line-\($0)\r\n" }.joined() + "\(esc)[?1049h\(esc)[Heditor")
        let copy = service.reopened()
        copy.feed("\(esc)[?1049l")
        let lines = copy.snapshot.components(separatedBy: "\r\n").filter { $0.hasPrefix("line-") }
        #expect(lines == (989...6000).map { "line-\($0)" })
    }

    @Test func `both screens fit the limit, and the one in use stays in place`() {
        let service = Service()
        service.feed((1...3000).map { "\(esc)[31mline-\($0)\(esc)[m\r\n" }.joined() + "\(esc)[?1049h\(esc)[Htop\(esc)[13;1Hbottom")
        for limit in [600, 300, 40_000] {
            let snapshot = service.emulator.snapshot(limit: limit)
            #expect(snapshot.count <= limit)
            let copy = Service()
            _ = copy.emulator.feed(snapshot)
            #expect(copy.snapshot.contains("bottom\(esc)[13;7H"), "\(limit)")
        }
    }

    @Test func `4000 full-screen programs in a row do not hold the service`() {
        let service = Service()
        service.feed((1...5000).map { "line-\($0)\r\n" }.joined())
        let output = String(repeating: "\(esc)[?1049h\(esc)[Hx\(esc)[?1049l", count: 4000)
        let time = processorTime { service.feed(output) }
        #expect(time < .seconds(1))
        #expect(service.savedText.hasSuffix("line-5000"))
    }

    @Test func `modes and screens in the same sequence take effect in order`() {
        let service = Service()
        service.feed("shell\(esc)[?25;1049;1h")
        let copy = service.reopened()
        #expect(copy.snapshot == service.snapshot)
        // At the end comes only the position that 1049 saved.
        #expect(service.snapshot.hasSuffix("\(esc)[?1h\(esc)[>0;0;5s"))
        service.feed("\(esc)[?1;1049;2004l")
        #expect(service.snapshot.hasPrefix("shell\r\n") && !service.snapshot.contains("?"))
    }

    @Test func `a cursor restored with other letters does not lose the lines designated since`() {
        let service = Service()
        // The full screen saves a cursor with lines, and leaving it restores one with letters. G1 still has the lines.
        service.feed("\(esc))0\(esc)[?1049h\u{0E}\(esc)7\(esc)[?1049l")
        for screen in ["", "\(esc)[?1049h"] {
            service.feed(screen)
            let copy = service.reopened()
            for seen in [service, copy] { seen.feed("\(esc)[Hq\u{0E}q\u{0F}q\(esc)8q") }
            #expect(copy.snapshot == service.snapshot)
            #expect(copy.snapshot.contains(screen.isEmpty ? "q─q" : "──q"))
        }
    }

    @Test func `modes stored by the program come back after reopening`() {
        let service = Service()
        service.feed("\(esc)[?2004h\(esc)[?7;2004s\(esc)[?7;2004l")
        let copy = service.reopened()
        // The window did not see what was stored, so it gets the modes themselves.
        copy.feed(service.feed("\(esc)[?7;2004r"))
        #expect(copy.snapshot == service.snapshot)
        #expect(copy.snapshot.hasSuffix("\(esc)[?2004h") && !copy.snapshot.contains("?7"))
    }

    // MARK: Only the engine in use answers

    @Test func `queries on the full screen get one answer, and going in and out gets none`() {
        let service = Service()
        service.feed("\(esc)[?1004h\(esc)[?2031h")
        service.answers = ""
        service.feed("\(esc)[?1049h\(esc)[?1049l\(esc)[?1049h")
        #expect(service.answers.isEmpty)
        #expect(service.cursor == "\(esc)[1;1R")
        service.answers = ""
        service.feed("\(esc)]11;?\u{07}\(esc)[?996n\(esc)[?1004$p")
        #expect(service.answers == "\(esc)]11;rgb:ffff/ffff/ffff\u{07}\(esc)[?997;2n\(esc)[?1004;1$y")
        service.answers = ""
        service.emulator.apply(dark)
        #expect(service.answers == "\(esc)[?997;1n")
        service.feed("\(esc)[?1049l")
        service.answers = ""
        service.emulator.apply(light)
        #expect(service.answers == "\(esc)[?997;2n")
    }

    /// Only the window knows which terminal has the focus, and there may be no window.
    @Test func `a program that asks for the focus and then for the cursor hears only about the cursor`() {
        let output = [
            "one\r\ntwo\r\nthree\r\n\(esc)[31mprompt% \(esc)7",
            "\(esc)[?47h\(esc)[5;5Hin\(esc)[?47l\(esc)[?1047h\(esc)[6;6Hin\(esc)[?1047l\(esc)8\(esc)[?1049h",
            "\(esc)[3;10r\(esc)[?6h\(esc)[35m\(esc)7\(esc)[?7l\(esc)[4h\(esc)=\(esc)[?1h\(esc)[?2004h\(esc)[?1002;1006h\(esc)[?1004h",
            "\(esc)(0lqk\(esc))0\u{0E}qqq\u{0F}\(esc)(Bç🐈",
            "\(esc)[?1049l\(esc)[?1004l\(esc)[?1004;2004h\(esc)[6n",
        ].joined()
        let service = Service()
        let pieces = Data(output.utf8).map { service.emulator.feed(Data([$0])) }
        #expect(service.answers == "\(esc)[4;9R")
        // The mode is on all the same.
        service.answers = ""
        service.feed("\(esc)[?1004$p")
        #expect(service.answers == "\(esc)[?1004;1$y")

        // Also in a terminal that opens after any byte, but the last, which already asks.
        let following = Service()
        for (cut, byte) in output.utf8.enumerated() {
            let copy = following.reopened()
            _ = copy.emulator.feed(Data(pieces[cut...].joined()))
            #expect(copy.answers == "\(esc)[4;9R", "\(cut)")
            _ = following.emulator.feed(Data([byte]))
        }
    }

    // MARK: New size

    @Test func `both screens take a new size`() {
        let service = Service()
        let long = String(repeating: "abcdefghij", count: 5)
        service.feed(long + "\r\nshell% \(esc)[?1049h\(esc)[2J\(esc)[H" + String(repeating: "e", count: 60))
        service.emulator.resize(Grid(columns: 40, rows: 8))
        let copy = service.reopened(columns: 40, rows: 8)
        #expect(copy.snapshot == service.snapshot)
        copy.feed("\(esc)[999;999H")
        #expect(copy.cursor == "\(esc)[8;40R")
        copy.feed("\(esc)[?1049l")
        #expect(copy.savedText == long + "\nshell% ")
        #expect(copy.cursor == "\(esc)[3;8R")
    }

    // MARK: Reset

    @Test func `a full reset from the full screen leaves nothing behind`() {
        let service = Service()
        service.feed("old\(esc)[?1049;1004;45h\(esc)[5;5Hinside\(esc)[3;9r\(esc)cnew")
        #expect(service.snapshot.hasPrefix("new\r\n") && !service.snapshot.contains("?"))
        #expect(service.cursor == "\(esc)[1;4R")
        #expect(service.savedText == "new")
    }
}

/// The text of a shell that ended.
@Suite struct PreviousTextTests {
    private func shown(_ text: String, columns: Int = 80) -> Service {
        let service = Service(columns: columns)
        _ = service.emulator.showPrevious(Data(text.utf8))
        return service
    }

    @Test func `only text and line breaks are saved`() {
        let service = Service()
        service.feed("\(esc)[32mverde\(esc)[m  ok\r\n\r\n\(esc)[44mação 👩‍💻 日本\(esc)[m\r\n" + String(repeating: "=", count: 62) + "wrapped\r\n\r\n\r\n")
        #expect(service.savedText == "verde  ok\n\nação 👩‍💻 日本\n" + String(repeating: "=", count: 62) + "wrapped")
        #expect(Service().savedText.isEmpty)
    }

    @Test func `what a full-screen program was showing goes below the ordinary text`() {
        let service = Service()
        service.feed("antes do editor\r\n\(esc)[?1049h\(esc)[2J\(esc)[2;1Hconteudo visivel")
        #expect(service.savedText == "antes do editor\n\nconteudo visivel")
        service.feed("\(esc)[?1049l")
        #expect(service.savedText == "antes do editor")
    }

    @Test func `the limit keeps the end, from a whole line`() {
        let service = Service()
        service.feed((1...3000).map { "linha-\($0)\r\n" }.joined())
        let saved = String(decoding: service.emulator.savedText(limit: 1000), as: UTF8.self)
        #expect(saved.utf8.count <= 1000 && saved.utf8.count > 980)
        #expect(saved.hasPrefix("linha-") && saved.hasSuffix("linha-3000") && !saved.contains("linha-1\n"))

        // A single line without end is cut between two characters.
        let long = Service()
        long.feed(String(repeating: "日", count: 1000))
        #expect(String(decoding: long.emulator.savedText(limit: 100), as: UTF8.self) == String(repeating: "日", count: 33))
    }

    /// A wide character that does not fit leaves the last column empty, which is neither a break nor a space.
    @Test func `a line wrapped before a wide character is saved whole`() {
        let line = String(repeating: "x", count: 61) + "漢b", second = "ab" + String(repeating: "漢", count: 40)
        let service = Service()
        service.feed("\(line)\r\n\(esc)[44m\(second)\(esc)[m\r\nfim")
        #expect(service.savedText == "\(line)\n\(second)\nfim")
        #expect(shown(service.savedText, columns: 62).savedText == service.savedText)

        // There, the line ends before the column that stays empty, and the next one does not belong to it.
        let erased = Service()
        erased.feed(String(repeating: "x", count: 62) + "漢b\(esc)[1;6H\(esc)[K")
        #expect(erased.savedText == "xxxxx\n漢b")
    }

    /// Every cell may have many accents, and then a full history takes hundreds of times the limit.
    @Test func `what is over the limit takes no time`() {
        let service = Service(columns: 200, rows: 24)
        let line = String(repeating: "a" + String(repeating: "\u{301}", count: 15), count: 200) + "\r\n"
        for _ in 0..<200 { service.feed(line) }
        var whole = Data(), end = Data()
        let wholeTime = processorTime { whole = service.emulator.savedText() }
        let endTime = processorTime { end = service.emulator.savedText(limit: 16 << 10) }
        #expect(whole.count > 1 << 20 && end.count <= 16 << 10 && end.count > 8 << 10)
        #expect(whole.suffix(end.count) == end)
        #expect(endTime * 5 < wholeTime, "\(endTime) of \(wholeTime)")
    }

    @Test func `the previous text comes back in the gray of the theme, and what is written next does not`() {
        let service = shown("verde\n\nação 👩‍💻")
        service.feed("prompt")
        #expect(service.snapshot.hasPrefix("\(esc)[0;90mverde\(esc)[m\r\n\r\n\(esc)[0;90mação 👩‍💻\(esc)[0mprompt\r\n"))
        #expect(service.savedText == "verde\n\nação 👩‍💻prompt")
    }

    @Test func `the windows get the same as the service shows`() {
        let service = Service(), window = Service()
        _ = window.emulator.feed(service.emulator.showPrevious(Data("antes\nfim".utf8)))
        _ = window.emulator.feed(service.emulator.markRestored(at: "09:18"))
        #expect(window.snapshot == service.snapshot)
    }

    @Test func `an edited file brings neither colors, links, queries nor keys`() {
        let service = shown("ola\(esc)]11;?\u{07}\(esc)[6n\(esc)[31mred\(esc)]8;;https://example.invalid\(esc)\\link\u{03}\u{05}\r\u{9B}6n\u{85}\0fim")
        service.feed("\(esc)[H")
        #expect(service.answers.isEmpty)
        #expect(service.savedText == "ola]11;?[6n[31mred]8;;https://example.invalid\\link6nfim")
        #expect(service.snapshot.hasPrefix("\(esc)[0;90mola]11;?[6n[31mred]8;;https://example.invalid\\link6nfim\(esc)[m\r\n"))
    }

    @Test func `the mark takes 43 columns and leaves an empty line on each side`() {
        let service = shown("fim")
        _ = service.emulator.markRestored(at: "09:18")
        service.feed("% ")
        #expect(service.savedText == "fim\n\n── Sessão restaurada  ·  09:18 ────────────\n\n% ")
        #expect(service.savedText.split(separator: "\n")[1].count == 43)
        #expect(service.snapshot.contains("\(esc)[0;90m── Sessão restaurada"))
    }

    @Test func `the mark never wraps in a narrow terminal`() {
        let service = shown("fim", columns: 30)
        _ = service.emulator.markRestored(at: "09:18")
        service.feed("% ")
        #expect(service.savedText == "fim\n\n── Sessão restaurada  ·  09:18\n\n% ")
        let line = service.savedText.split(separator: "\n")[1]
        #expect(line.count == 30)
    }

    @Test func `without previous text only the mark is there`() {
        let service = shown("")
        _ = service.emulator.markRestored(at: "23:59")
        #expect(service.savedText == "\n── Sessão restaurada  ·  23:59 ────────────")
        #expect(service.cursor == "\(esc)[4;1R")
    }

    @Test func `a second restart keeps the first mark`() {
        let first = shown("fim")
        _ = first.emulator.markRestored(at: "09:18")
        first.feed("% \r\n")
        let second = shown(first.savedText)
        _ = second.emulator.markRestored(at: "10:00")
        #expect(second.savedText == first.savedText + "\n\n── Sessão restaurada  ·  10:00 ────────────")
    }
}

/// A new shell whose configuration clears the screen while it opens, below the text of the one that ended.
@Suite struct ClearingShellTests {
    static let clears = [
        "\(esc)[2J", "\(esc)[2J\(esc)[H", "\(esc)[H\(esc)[J", "\(esc)[H\(esc)[0J", "\(esc)[?2J", "\(esc)[1J", "\(esc)[3J",
        "\(esc)[>2J", "\(esc)[=2J", "\(esc)[<2J", "\(esc)[>3J", "\(esc)[>3J\(esc)[>2J",
        // As `clear` does on macOS, and with a terminfo that also erases the history.
        "\(esc)[H\(esc)[2J", "\(esc)[H\(esc)[2J\(esc)[3J", "\(esc)[3J\(esc)[H\(esc)[2J",
        "\(esc)c", "\(esc)c\(esc)[H\(esc)[2J\(esc)[3J",
        // Neither the margins nor the origin hold back what is erased.
        "\(esc)[?6h\(esc)[2J\(esc)[?6l", "\(esc)[?69h\(esc)[5;20s\(esc)[?6h\(esc)[2J\(esc)[?6l\(esc)[?69l",
        "welcome\r\nto the shell\(esc)[H\(esc)[2J", "welcome\(esc)[H\(esc)[J", "welcome\(esc)c",
        // The alternate screen, left as it should be or by a reset.
        "\(esc)[?1049h\(esc)[2J\(esc)[Hinside\(esc)[?1049l", "\(esc)[?47h\(esc)[Hinside\(esc)c",
    ]

    /// The service and a window that saw it all, after a restart over this many lines.
    private func restored(_ lines: Int) -> (service: Service, window: Service) {
        let service = Service(), window = Service()
        let previous = (1...lines).map { "line-\($0)" }.joined(separator: "\n")
        _ = window.emulator.feed(service.emulator.showPrevious(Data(previous.utf8)))
        _ = window.emulator.feed(service.emulator.markRestored(at: "09:18"))
        return (service, window)
    }

    /// 3 lines fit the screen, and 40 also fill the history.
    @Test(arguments: clears, [3, 40])
    func `the previous text and the mark stay, once and without more blank lines`(clear: String, lines: Int) {
        let plain = restored(lines).service
        plain.feed("% ")
        let (service, window) = restored(lines)
        window.feed(service.feed(clear + "% "))
        #expect(service.savedText == plain.savedText)
        #expect(window.savedText == plain.savedText)
        #expect(window.snapshot == service.snapshot)
        #expect(service.reopened().snapshot == service.snapshot)

        let (slow, slowWindow) = restored(lines)
        for byte in (clear + "% ").utf8 { _ = slowWindow.emulator.feed(slow.emulator.feed(Data([byte]))) }
        #expect(slow.snapshot == service.snapshot && slowWindow.snapshot == service.snapshot)
    }

    @Test func `once the shell is in use, and in any other terminal, erasing is as always`() {
        let other = Service(), inUse = restored(40).service
        other.feed("line-1\r\n% ")
        inUse.feed("% ")
        inUse.emulator.stopKeepingRestored()
        for service in [other, inUse] {
            for clear in Self.clears { #expect(service.feed(clear) == clear) }
            service.feed("\(esc)[H\(esc)[2J\(esc)[3J% ")
            #expect(service.savedText == "% ")
        }
    }

    @Test func `a prompt that erases only what is below it leaves the screen where it is`() {
        let service = restored(3).service, prompt = "\r\(esc)[J% \(esc)[K\r\n\r\(esc)[0J% "
        #expect(service.feed(prompt) == prompt)
        #expect(service.cursor == "\(esc)[8;3R")
    }

    /// The engine erases nothing with it.
    @Test func `a number too large for any erasing moves nothing`() {
        let service = restored(3).service, output = "\(esc)[H\(esc)[99999999999999999999J"
        #expect(service.feed(output) == output)
    }

    @Test func `the screen is as the shell asked, and only the cursor goes along with its text`() {
        let service = restored(3).service, new = Service()
        // The mark leaves the shell at row 7.
        #expect(service.cursor == "\(esc)[7;1R")
        let output = "\(esc)[3;9r\(esc)[41;33m\(esc)[2J"
        for (service, start) in [(service, "\(esc)[9;5H"), (new, "\(esc)[3;5H")] {
            service.feed(output.replacingOccurrences(of: "\(esc)[2J", with: start + "\(esc)[2J") + "x")
            #expect(service.cursor == "\(esc)[3;6R")
        }
        #expect(service.snapshot.hasSuffix(new.snapshot))
        // Above the text of the shell, a position is one of the screen.
        let above = restored(3).service
        above.feed("shell\(esc)[4;2H\(esc)[Jx")
        #expect(above.cursor == "\(esc)[4;3R")
        #expect(!above.savedText.contains("shell") && above.savedText.contains("line-3\n\n── Sessão restaurada"))
    }

    @Test func `the margins, the region and the origin are still there after the text goes up`() {
        let service = restored(3).service, new = Service()
        for terminal in [service, new] {
            terminal.feed("\(esc)[2;9r\(esc)[?69h\(esc)[5;20s\(esc)[?6h\(esc)[31m\(esc)[H\(esc)[2Jx")
        }
        #expect(service.savedText.contains("line-3\n\n── Sessão restaurada"))
        #expect(service.snapshot.hasSuffix(new.snapshot))
        #expect(service.cursor == new.cursor)
    }

    @Test(arguments: ["\(esc)[H", "\(esc)[3;4H"])
    func `erasing above the cursor does not take the text of the shell below it`(move: String) {
        let service = restored(3).service, new = Service()
        // The mark leaves the shell at row 7.
        service.feed("KEEP\(move)\(esc)[1Jx")
        new.feed("\(esc)[7;1HKEEP\(move)\(esc)[1Jx")
        #expect(service.savedText.contains("line-3\n\n── Sessão restaurada"))
        #expect(service.snapshot.hasSuffix(new.snapshot))
    }

    @Test func `a reset turns off what was on, also on the alternate screen`() {
        let service = restored(3).service, plain = restored(3).service
        service.feed("\(esc)[?47;2004;1000;1006h\(esc)(0\(esc)[4;20h\(esc)[?25l\(esc)[6 q\(esc)[3;9r\(esc)[?6;7l\(esc)[31mx\(esc)c% ")
        plain.feed("\(esc)[H\(esc)[2J% ")
        #expect(service.snapshot == plain.snapshot)
    }

    /// The same output in a terminal that was not restored, where the reset is the one of the engine.
    @Test(arguments: [
        // A saved cursor, tab stops, stored modes and the protection of characters, on the main screen.
        "\(esc)[31m\(esc)[5;10H\(esc)7", "\(esc)[3g\(esc)[1;6H\(esc)H", "\(esc)[?2004h\(esc)[?2004s", "\(esc)VX", "\(esc)[1\"qX",
        "\(esc)[?69h\(esc)[5;20s\(esc)[?6h\(esc)7",
        // On the alternate one, left on it or not.
        "\(esc)[?47h\(esc)[3g\(esc)[31m\(esc)[5;10H\(esc)7\(esc)VX", "\(esc)[?47h\(esc)[3g\(esc)[3;9r\(esc)[5;10H\(esc)7X\(esc)[?47l",
        "\(esc)7\(esc)[?1049h\(esc)[?69h\(esc)[5;20s\(esc)7\(esc)[?1002;1006h", "\(esc)[?69h\(esc)[5;20s\(esc)7\(esc)[?47h",
    ])
    func `a reset leaves the same state as in any other terminal`(before: String) {
        let (service, window) = restored(3), plain = Service()
        window.feed(service.feed(before + "\(esc)c"))
        plain.feed(before + "\(esc)c")
        func compare(_ step: String) {
            #expect(service.snapshot.hasSuffix(plain.snapshot), "\(step)")
            #expect(window.snapshot == service.snapshot, "\(step)")
        }
        compare("reset")
        // What comes back from before only shows when something asks for it.
        for next in [
            "Y\(esc)[2J", "\(esc)8a\tb", "\(esc)[?2004r", "\(esc)[?47h", "\(esc)8c\td", "\(esc)[?47l", "\(esc)[?1049l", "\(esc)[?69he",
        ] {
            window.feed(service.feed(next))
            plain.feed(next)
            compare(next)
        }
        #expect(service.savedText.contains("line-3\n\n── Sessão restaurada"))
    }

    /// The snapshot does not have these, but the engine answers whether they are on.
    @Test(arguments: ["", "\(esc)[?47h"])
    func `a reset turns off the modes that only the engine knows`(screen: String) {
        let service = restored(3).service, plain = Service(), modes = [12, 18, 19, 35, 42, 95, 2026, 2033, 2048, 5522]
        let on = modes.map { "\(esc)[?\($0)h" }.joined() + "\(esc) G"
        for terminal in [service, plain] {
            terminal.feed(on + screen + on + "\(esc)c")
            terminal.answers = ""
            terminal.feed(modes.map { "\(esc)[?\($0)$p" }.joined())
        }
        #expect(!plain.answers.isEmpty && service.answers == plain.answers)
    }

    @Test func `a new size while the shell opens does not lose the place of its text`() {
        let previous = (1...6).map { "\($0)" + String(repeating: "-", count: 50) }.joined(separator: "\n")
        for sizes in [[Grid(columns: 30, rows: 13)], [Grid(columns: 62, rows: 9), Grid(columns: 90, rows: 20)], [Grid(columns: 20, rows: 30)]] {
            let texts = [true, false].map { clears in
                let service = Service()
                _ = service.emulator.showPrevious(Data(previous.utf8))
                _ = service.emulator.markRestored(at: "09:18")
                for size in sizes { service.emulator.resize(size) }
                service.feed((clears ? "\(esc)[H\(esc)[2J\(esc)[3J" : "") + "% ")
                return service.savedText
            }
            #expect(texts[0] == texts[1], "\(sizes)")
        }
    }

    /// With the cursor at the top, fewer rows drop those at the end, and in the narrow one the mark also wraps.
    @Test(arguments: [Grid(columns: 62, rows: 5), Grid(columns: 30, rows: 5)])
    func `a lower window between going to the top and erasing does not lose the text`(grid: Grid) {
        let service = restored(3).service
        service.feed("\(esc)[H")
        service.emulator.resize(grid)
        service.feed("\(esc)[2J% ")
        #expect(service.savedText == "line-1\nline-2\nline-3\n\n── Sessão restaurada  ·  09:18 ────────────\n% ")
    }

    /// In the narrow window the mark takes 2 or 3 rows, and the first one goes up to the history before the others. From the
    /// last row, line breaks only scroll, and the wider window joins the mark again. From the top they go over it, and the
    /// engine then keeps its rows apart, in any terminal.
    @Test(arguments: [Grid(columns: 30, rows: 5), Grid(columns: 20, rows: 4)], [("\(esc)[99;1H", 5), ("\(esc)[99;1H", 8), ("", 9)])
    func `a mark that was wrapped still ends the restored text in a wider window`(narrow: Grid, down: (String, Int)) {
        let (move, breaks) = down
        /// The second one is an ordinary terminal from the mark on.
        let service = Service(rows: 10), ordinary = Service(rows: 10)
        for terminal in [service, ordinary] {
            _ = terminal.emulator.showPrevious(Data("line-1\nline-2\nline-3".utf8))
            _ = terminal.emulator.markRestored(at: "09:18")
            if terminal === ordinary { terminal.emulator.stopKeepingRestored() }
            terminal.feed("\(esc)[H")
            terminal.emulator.resize(Grid(columns: 62, rows: 5))
            terminal.emulator.resize(narrow)
            terminal.feed(move + String(repeating: "\r\n", count: breaks))
            terminal.emulator.resize(Grid(columns: 62, rows: 10))
        }
        let isWhole = ordinary.savedText.hasSuffix("\n── Sessão restaurada  ·  09:18 ────────────")
        #expect(isWhole == !move.isEmpty)
        service.feed("\(esc)[H\(esc)[2J% ")
        #expect(service.savedText == ordinary.savedText + "\n% ")
    }

    @Test func `a full history and the limit of the saved text still count`() {
        let service = restored(6000).service
        service.feed("\(esc)[H\(esc)[2J\(esc)[3J% ")
        let lines = service.savedText.components(separatedBy: "\n")
        #expect(lines.suffix(5).first == "line-6000" && lines.last == "% ")
        #expect(lines.count <= historyLines + 13 && lines.count > historyLines - 13)
        let saved = String(decoding: service.emulator.savedText(limit: 1000), as: UTF8.self)
        #expect(saved.utf8.count <= 1000 && saved.hasPrefix("line-") && saved.hasSuffix("% "))
    }
}
