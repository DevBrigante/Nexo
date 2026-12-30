import CNexoPosix
import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

let light = Palette(
    text: ColorValue(0x202124), background: ColorValue(0xFFFFFF), cursor: ColorValue(0x202124),
    ansi: [ColorValue(0x202124), ColorValue(0xB43225)] + Array(repeating: ColorValue(0x101010), count: 14)
)
let dark = Palette(
    text: ColorValue(0xE7E8EB), background: ColorValue(0x1C1D20), cursor: ColorValue(0xE7E8EB),
    ansi: [ColorValue(0x3A3C42), ColorValue(0xF28B82)] + Array(repeating: ColorValue(0xEEEEEE), count: 14)
)

/// One at a time: they only compute, and together they would take every thread the async tests share.
@Suite(.serialized) struct TerminalEmulatorTests {
    private final class Responses {
        var text = ""
    }

    private func emulator(_ palette: Palette? = light) -> (TerminalEmulator, Responses) {
        let responses = Responses()
        return (TerminalEmulator(grid: Grid(columns: 62, rows: 13), palette: palette) {
            responses.text += String(decoding: $0, as: UTF8.self)
        }, responses)
    }

    private func feed(_ emulator: TerminalEmulator, _ text: String) -> String {
        String(decoding: emulator.feed(Data(text.utf8)), as: UTF8.self)
    }

    // MARK: Color queries

    @Test func `each query gets one response with the same terminator, in the theme colors`() {
        let (emulator, responses) = emulator()
        #expect(feed(emulator, "a\u{1B}]10;?\u{07}b\u{1B}]11;?\u{1B}\\c") == "abc")
        #expect(responses.text == "\u{1B}]10;rgb:2020/2121/2424\u{07}\u{1B}]11;rgb:ffff/ffff/ffff\u{1B}\\")

        responses.text = ""
        _ = feed(emulator, "\u{1B}]11;#123456\u{07}\u{1B}]11;?\u{07}")
        #expect(responses.text == "\u{1B}]11;rgb:1212/3434/5656\u{07}")

        responses.text = ""
        emulator.apply(dark)
        _ = feed(emulator, "\u{1B}]10;?\u{07}\u{1B}]11;?\u{07}\u{1B}]12;?\u{07}\u{1B}]4;1;?\u{07}")
        #expect(responses.text == "\u{1B}]10;rgb:e7e7/e8e8/ebeb\u{07}\u{1B}]11;rgb:1c1c/1d1d/2020\u{07}"
            + "\u{1B}]12;rgb:e7e7/e8e8/ebeb\u{07}\u{1B}]4;1;rgb:f2f2/8b8b/8282\u{07}")
    }

    /// All 256 colors redefined, and then many short sequences. The work of each one cannot depend on how many colors
    /// changed before.
    @Test(arguments: ["0;t", "4;1;#123456", "4;1;?", "112"])
    func `redefined colors do not make the next sequences hold the service`(content: String) {
        let (emulator, responses) = emulator()
        let palette = (0...255).map { "\u{1B}]4;\($0);#123456\u{07}" }.joined()
        #expect(feed(emulator, palette) == palette)
        let output = String(repeating: "\u{1B}]\(content)\u{07}", count: 6000)
        let time = processorTime { #expect(feed(emulator, output).isEmpty) }
        #expect(time < .seconds(1))
        let expected = content.hasSuffix("?") ? String(repeating: "\u{1B}]4;1;rgb:1212/3434/5656\u{07}", count: 6000) : ""
        #expect(responses.text == expected)
    }

    @Test func `only a real color change reaches the windows`() {
        let (emulator, _) = emulator()
        let changes = [
            "4;1;#123456", "4;1;#654321", "4;2;#654321;3;#654321", "10;#123456;#123456", "12;#123456",
            "104;1", "104", "110", "111", "112",
        ]
        for change in changes {
            let sequence = "\u{1B}]\(change)\u{1B}\\"
            #expect(feed(emulator, sequence) == sequence)
            #expect(feed(emulator, sequence).isEmpty, "\(change) again")
        }
        // Next to a query, or to a color that stays, a change still passes.
        for mixed in ["\u{1B}]4;1;?;2;#123456\u{07}", "\u{1B}]4;2;#123456;3;#123456\u{07}"] {
            #expect(feed(emulator, mixed) == mixed)
        }
    }

    @Test func `without a reported theme no response is made up`() {
        let (emulator, responses) = emulator(nil)
        _ = feed(emulator, "\u{1B}]11;?\u{07}")
        #expect(responses.text.isEmpty)
    }

    @Test func `title, clipboard, links and notifications neither pass nor get a response`() {
        let (emulator, responses) = emulator()
        let hostile = "\u{1B}]0;Codex\u{07}\u{1B}]52;c;Y2hhbmdlZA==\u{07}\u{1B}]52;c;?\u{07}\u{1B}]8;;https://example.invalid\u{1B}\\"
            + "\u{1B}]9;notice\u{07}\u{1B}]777;notify;a;b\u{07}\u{1B}_Ga=T,t=f;L2V0Yw==\u{1B}\\ok"
        #expect(feed(emulator, hostile) == "ok")
        #expect(responses.text.isEmpty)
        #expect(!String(decoding: emulator.snapshot(), as: UTF8.self).contains("Codex"))
    }

    /// The engine takes the 8-bit controls and DEL in the middle of a sequence differently from text. None of them may
    /// open there a string that was not filtered here.
    @Test(arguments: [
        [0x1B, 0x9D], [0x1B, 0x7F, 0x5D], [0x1B, 0x28, 0x9D], [0x1B, 0x28, 0x7F, 0x9D], [0x1B, 0x5B, 0x9D], [0x1B, 0x5B, 0x33, 0x9D],
        [0x1B, 0x50, 0x9D], [0x1B, 0x50, 0x71, 0x9D], [0x1B, 0x9F], [0x1B, 0x5B, 0x9F], [0x1B, 0x50, 0x71, 0x9F],
    ] as [[UInt8]])
    func `an 8-bit control inside a sequence does not get past the filter`(opening: [UInt8]) {
        for content in ["5522;type=read:id=INTRUDER;Lg==", "11;#123456", "Ga=q,i=1,s=1,v=1,f=32;AAAAAA=="] {
            let output = opening + Array(content.utf8) + [0x07] + Array("ok".utf8)
            for chunks in [[output], output.map { [$0] }] {
                let (emulator, responses) = emulator()
                let forWindows = chunks.reduce(into: Data()) { $0 += emulator.feed(Data($1)) }
                #expect(responses.text.isEmpty)
                #expect(!String(decoding: forWindows, as: UTF8.self).contains("INTRUDER"))
                #expect(forWindows.suffix(2).elementsEqual("ok".utf8))
                // The engine is back to plain text, and not waiting for the end of a string.
                #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("ok"))
            }
        }
    }

    @Test(arguments: [[0x1B, 0x9D], [0x1B, 0x5B, 0x9D], [0x1B, 0x50, 0x71, 0x9D]] as [[UInt8]])
    func `a color query opened by an 8-bit control gets no response`(opening: [UInt8]) {
        let (emulator, responses) = emulator()
        _ = emulator.feed(Data(opening + Array("11;?".utf8) + [0x07]))
        #expect(responses.text.isEmpty)
        // The next one, well formed, is answered as always.
        _ = feed(emulator, "\u{1B}]11;?\u{07}")
        #expect(responses.text == "\u{1B}]11;rgb:ffff/ffff/ffff\u{07}")
    }

    @Test func `the service is the one answering the cursor position`() {
        let (emulator, responses) = emulator()
        _ = feed(emulator, "abc\u{1B}[6n")
        #expect(responses.text == "\u{1B}[1;4R")
    }

    // MARK: Theme preference

    @Test func `the theme preference follows the palette, and only a change is announced`() {
        let (emulator, responses) = emulator()
        func query() -> String {
            responses.text = ""
            _ = feed(emulator, "\u{1B}[?996n")
            return responses.text
        }
        #expect(query() == "\u{1B}[?997;2n")
        responses.text = ""
        emulator.apply(dark)
        #expect(responses.text.isEmpty)
        #expect(query() == "\u{1B}[?997;1n")

        // A background the program chose is not the theme.
        _ = feed(emulator, "\u{1B}]11;#ffffff\u{07}\u{1B}[?2031h")
        #expect(query() == "\u{1B}[?997;1n")
        responses.text = ""
        emulator.apply(dark)
        #expect(responses.text.isEmpty)
        emulator.apply(light)
        emulator.apply(light)
        #expect(responses.text == "\u{1B}[?997;2n")
    }

    @Test func `who is told of the theme change already gets the new colors`() {
        var emulator: TerminalEmulator?
        var text = ""
        emulator = TerminalEmulator(grid: Grid(columns: 62, rows: 13), palette: light) {
            let response = String(decoding: $0, as: UTF8.self)
            text += response
            if response.hasSuffix("n") { _ = emulator?.feed(Data("\u{1B}]11;?\u{07}".utf8)) }
        }
        _ = emulator?.feed(Data("\u{1B}[?2031h".utf8))
        emulator?.apply(dark)
        #expect(text == "\u{1B}[?997;1n\u{1B}]11;rgb:1c1c/1d1d/2020\u{07}")
        emulator = nil
    }

    @Test(arguments: ["\u{1B}[?996n", "\u{1B}[?0996n", "\u{1B}[?996;1n"])
    func `without a reported theme no preference is made up`(query: String) {
        let (emulator, responses) = emulator(nil)
        _ = feed(emulator, query)
        #expect(responses.text.isEmpty)
        emulator.apply(light)
        _ = feed(emulator, query)
        #expect(responses.text == "\u{1B}[?997;2n")
    }

    // MARK: Extended keyboard

    /// `fullkbd` is the last one, asked for by its terminfo name.
    @Test(arguments: [
        "\u{1B}[?u", "\u{1B}[>1u", "\u{1B}[=1u", "\u{1B}[=1;2u", "\u{1B}[<u", "\u{1B}[<1u",
        "\u{1B}P+q66756C6C6B6264\u{1B}\\", "\u{1B}P1+q66756C6C6B6264\u{1B}\\",
    ])
    func `the extended keyboard, which the window does not have, is not announced`(sequence: String) {
        for chunks in [[Data(sequence.utf8)], sequence.utf8.map { Data([$0]) }] {
            let (emulator, responses) = emulator()
            let forWindows = chunks.reduce(into: Data()) { $0 += emulator.feed($1) }
            #expect(forWindows.isEmpty)
            #expect(responses.text.isEmpty)
            #expect(feed(emulator, "ok") == "ok")
        }
    }

    @Test func `an 8-bit sequence does not get the extended keyboard announced`() {
        let (emulator, responses) = emulator()
        _ = emulator.feed(Data([0x9B] + Array("?u".utf8)))
        _ = emulator.feed(Data([0x90] + Array("+q66756C6C6B6264".utf8) + [0x9C]))
        #expect(responses.text.isEmpty)
    }

    @Test func `the neighbors of the extended keyboard still work`() {
        let (emulator, responses) = emulator()
        #expect(feed(emulator, "ab\u{1B}[s\u{1B}[5;9H\u{1B}[u\u{1B}[6n") == "ab\u{1B}[s\u{1B}[5;9H\u{1B}[u\u{1B}[6n")
        #expect(responses.text == "\u{1B}[1;3R")
        responses.text = ""
        _ = feed(emulator, "\u{1B}P$qm\u{1B}\\")
        #expect(responses.text.hasPrefix("\u{1B}P1$r"))
    }

    // MARK: Text without end in one cell

    private static let accents = String(repeating: "\u{301}", count: 32)
    private static let jamo = String(repeating: "\u{1100}", count: 32)
    private static let waysBack: [String] = [
        accents + "\u{1B}[m", accents + "b\u{08}", accents + "\u{1B}[?47h\u{1B}[?47l", accents + "\u{1B}[C\u{1B}[D",
        accents + "\u{1B}7\u{1B}8", jamo, jamo + "\u{1B}[m", String(repeating: "\u{600}", count: 31) + "1",
    ]
    private static let ordinary: [String] = [
        "e\u{1B}[1m\u{301}", "ac\u{327}a\u{303}o", "👩‍👩‍👦", String(repeating: "日本", count: 31),
        String(repeating: "─", count: 62), "한국어 \u{1112}\u{1161}\u{11AB}",
    ]

    private func longestCharacter(_ emulator: TerminalEmulator) -> Int {
        String(decoding: emulator.snapshot(), as: UTF8.self).map(\.unicodeScalars.count).max() ?? 0
    }

    @Test func `thousands of accents on one letter do not hold the service`() {
        let (emulator, _) = emulator()
        let output = Array(("a" + String(repeating: "\u{301}", count: 65_000)).utf8)
        let time = processorTime {
            for start in stride(from: 0, to: output.count, by: 64 << 10) {
                _ = emulator.feed(Data(output[start..<min(start + 64 << 10, output.count)]))
            }
            _ = feed(emulator, "\r\nok")
        }
        #expect(time < .seconds(1))
        #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("\r\nok"))
        #expect(longestCharacter(emulator) <= 64)
    }

    /// Each one comes back to the same cell by another way.
    @Test(arguments: waysBack)
    func `the limit of a cell cannot be worked around`(output: String) {
        for start in ["a", String(repeating: "x", count: 61) + "a"] {
            let (emulator, _) = emulator()
            _ = feed(emulator, start)
            for _ in 0..<2000 { _ = feed(emulator, output) }
            #expect(longestCharacter(emulator) <= 64)
            _ = feed(emulator, "\r\nok")
            #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("ok"))
        }
    }

    /// The engine leaves a DCS at the byte 0x19 and prints the rest.
    @Test func `accents inside a DCS do not reach the cell`() {
        let (emulator, _) = emulator()
        _ = feed(emulator, "a")
        let hidden = "\u{1B}P\u{19}" + String(repeating: "\u{330}", count: 100) + "\u{1B}\\"
        for _ in 0..<50 { #expect(feed(emulator, hidden).isEmpty) }
        #expect(longestCharacter(emulator) <= 64)
    }

    @Test func `an image in a DCS is not drawn, neither here nor in the window`() {
        let (emulator, _) = emulator()
        // 50 bytes that would paint 67 million pixels.
        let image = "\u{1B}Pq" + Array(repeating: "!2796202~", count: 4).joined(separator: "$") + "\u{1B}\\"
        let time = processorTime {
            for _ in 0..<200 { #expect(feed(emulator, image).isEmpty) }
            _ = feed(emulator, "\r\nok")
        }
        #expect(time < .seconds(1))
        #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("\r\nok"))
    }

    @Test func `a resize that moves the cursor to another cell does not restart its count`() {
        let (emulator, _) = emulator()
        // On the alternate screen the text stays in place, and the cursor is what the narrower grid pulls back.
        _ = feed(emulator, "\u{1B}[?1049h\u{1B}[1;20Ha")
        for _ in 0..<5 {
            _ = feed(emulator, "\u{1B}[1;40Hb")
            emulator.resize(Grid(columns: 20, rows: 13))
            _ = feed(emulator, Self.accents)
            emulator.resize(Grid(columns: 62, rows: 13))
        }
        #expect((2...64).contains(longestCharacter(emulator)))
    }

    @Test(arguments: ordinary)
    func `ordinary text with marks passes untouched`(output: String) {
        let (whole, _) = emulator(), (split, _) = emulator()
        #expect(feed(whole, output) == output)
        let pieces = output.utf8.map { split.feed(Data([$0])) }
        #expect(String(decoding: Data(pieces.joined()), as: UTF8.self) == output)
        #expect(split.snapshot() == whole.snapshot())
        // By scalars: to a String, the accent is part of the "m".
        let text = output.unicodeScalars.split(separator: "\u{1B}[1m".unicodeScalars).joined()
        #expect(String(decoding: whole.snapshot(), as: UTF8.self).unicodeScalars.starts(with: text))
    }

    // MARK: Output in any chunks

    /// Always the same numbers, so that a failure repeats.
    private struct FixedRandom: RandomNumberGenerator {
        private var state: UInt64 = 0x2545_F491_4F6C_DD1D

        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    /// Without emoji joined into one, such as a family: the engine itself draws them differently when they arrive in parts.
    private static let fragments: [String] = [
        // Text, controls and marks, up to a full cell and past it.
        "word ", "a", "\r\n", "\r", "\u{08}", "\t", "ação", "🐈", "日本", "│─", "\u{301}", "\u{200D}", "\u{600}", "\u{1100}",
        accents, accents + "\u{1B}[1m\u{301}", accents + "\u{1B}[C\u{1B}[D\u{301}",
        // Colors.
        "\u{1B}[m", "\u{1B}[1;31m", "\u{1B}[22;39m", "\u{1B}[38;5;200m", "\u{1B}[48;2;1;2;3m", "\u{1B}[4:3;58:2::1:2:3m",
        "\u{1B}[38;5m", "\u{1B}[>4;2m",
        // Cursor, modes, screens and resets, with the modes that change the number of columns.
        "\u{1B}[H", "\u{1B}[3;60H", "\u{1B}[A", "\u{1B}[K", "\u{1B}[2J", "\u{1B}[2 q", "\u{1B}[?25l",
        "\u{1B}[?25h", "\u{1B}[?2004h", "\u{1B}[?1049h", "\u{1B}[?1049l",
        "\u{1B}[?3h", "\u{1B}[?40;25l", "\u{1B}[?7l", "\u{1B}[?7h", "\u{1B}7", "\u{1B}8",
        "\u{1B}M", "\u{1B}(0", "\u{1B}(B", "\u{1B}c", "\u{1B}[!p",
        // Queries, colors redefined, and strings that do not pass.
        "\u{1B}[c", "\u{1B}[6n", "\u{1B}[?996n", "\u{1B}[?u", "\u{1B}]11;?\u{07}",
        "\u{1B}]11;#123456\u{1B}\\", "\u{1B}]111\u{07}", "\u{1B}]0;title\u{07}",
        "\u{1B}P$qm\u{1B}\\", "\u{1B}Pq!9~\u{1B}\\", "\u{1B}_Gx\u{1B}\\",
        // Broken, interrupted and without an end.
        "\u{1B}", "\u{1B}[", "\u{1B}[3", "\u{1B}[3\u{18}", "\u{1B}[3\r1m", "\u{1B}[3\u{7F}1m",
        "\u{1B}[3é", "\u{1B}]0;", "\u{1B}P", "\u{07}",
    ]
    private static let strayBytes: [[UInt8]] = [
        [0x9D], [0x9B], [0x90], [0x1B, 0x9D], [0x1B, 0x5B, 0x9F], [0xE2], [0xE2, 0x94], [0xF0, 0x9F], [0x80], [0xFF],
    ]

    /// What reaches the engine together depends on the chunks. Nothing else may.
    @Test func `how the output is cut changes nothing`() {
        let fragments = Self.fragments.map { Array($0.utf8) } + Self.strayBytes
        var random = FixedRandom()
        for round in 0..<100 {
            let output = (0..<150).flatMap { _ in fragments.randomElement(using: &random) ?? [] }
            var chunks: [[UInt8]] = [], rest = output[...]
            while !rest.isEmpty {
                let chunk = rest.prefix(Int.random(in: 1...(round.isMultiple(of: 2) ? 8 : 400), using: &random))
                chunks.append(Array(chunk))
                rest = rest.dropFirst(chunk.count)
            }
            // Without a theme some queries take another way.
            let palette = round.isMultiple(of: 5) ? nil : light
            let (whole, answers) = emulator(palette)
            let forWindows = whole.feed(Data(output)), snapshot = whole.snapshot()
            for cut in [chunks, output.map { [$0] }] {
                let (split, splitAnswers) = emulator(palette)
                let splitForWindows = cut.reduce(into: Data()) { $0 += split.feed(Data($1)) }
                #expect(splitForWindows == forWindows, "round \(round)")
                #expect(splitAnswers.text == answers.text, "round \(round)")
                #expect(split.snapshot() == snapshot, "round \(round)")
            }
        }
    }

    // MARK: Snapshot

    /// Feeds a new emulator with the first one's snapshot and compares the snapshots of both.
    private func checkSnapshot(_ output: String, _ location: SourceLocation = #_sourceLocation) -> String {
        let (original, _) = emulator()
        _ = feed(original, output)
        let snapshot = original.snapshot()
        let (copy, _) = emulator()
        _ = copy.feed(snapshot)
        #expect(copy.snapshot() == snapshot, sourceLocation: location)
        return String(decoding: snapshot, as: UTF8.self)
    }

    @Test func `the snapshot recreates text, indexed colors, fixed color and cursor`() {
        let snapshot = checkSnapshot(
            "\u{1B}[31mred\u{1B}[m \u{1B}[38;2;10;200;30mfixed\u{1B}[m\r\n\u{1B}[1;7;93;44mstyle\u{1B}[m\r\nação 🐈 日本\u{1B}[2;3H"
        )
        #expect(snapshot.contains("\u{1B}[0;31mred"))
        #expect(snapshot.contains("\u{1B}[0;38;2;10;200;30mfixed"))
        #expect(snapshot.contains("\u{1B}[0;1;7;93;44mstyle"))
        #expect(snapshot.contains("ação 🐈 日本"))
        #expect(snapshot.hasSuffix("\u{1B}[2;3H"))
    }

    @Test func `the snapshot keeps the current color, the cursor shape and the redefined color`() {
        let snapshot = checkSnapshot("\u{1B}]11;#123456\u{07}\u{1B}[4 q\u{1B}[?25l\u{1B}[1;32mgreen")
        #expect(snapshot.hasPrefix("\u{1B}]11;rgb:1212/3434/5656\u{1B}\\"))
        #expect(snapshot.hasSuffix("\u{1B}[1;32m\u{1B}[4 q\u{1B}[?25l"))
        #expect(!checkSnapshot("\u{1B}[1;32mgreen\u{1B}[0m").hasSuffix("m"))
        #expect(checkSnapshot("\u{1B}[1;38;5;200;4mx\u{1B}[22;24m").hasSuffix("\u{1B}[38;5;200m"))
    }

    @Test func `a full line and a pending wrap stay the same`() {
        let full = String(repeating: "x", count: 62)
        #expect(checkSnapshot(full + "continues").contains(full + "continues"))
        #expect(checkSnapshot(full + "\r\n\r\nend").contains(full + "\r\n\r\nend"))

        // With a pending wrap, the "y" goes to the line below. With the cursor just resting on the last column, it stays there.
        for (output, yLine) in [(full, 2), (full.dropLast(2) + "日", 2), (full + "\u{1B}[1;62H", 1)] {
            let (original, _) = emulator()
            _ = feed(original, output)
            let (copy, _) = emulator()
            _ = copy.feed(original.snapshot())
            _ = feed(original, "y")
            _ = feed(copy, "y")
            #expect(copy.snapshot() == original.snapshot())
            let position = yLine == 2 ? "\u{1B}[2;2H" : "\u{1B}[1;62H"
            #expect(String(decoding: original.snapshot(), as: UTF8.self).contains(position))
        }
    }

    @Test(arguments: ["\u{1B}[42m", "\u{1B}[7m"], ["\r\n", ""])
    func `a colored line below a full one is painted only where it was`(style: String, lineBreak: String) {
        let scrolling = (1...30).map { "line-\($0)\r\n" }.joined()
        let ruler = String(repeating: "=", count: 62)
        _ = checkSnapshot(scrolling + ruler + lineBreak + style + " OK \u{1B}[0m test")
        // On a screen that is not full yet nothing is painted, and in the snapshot the same line may come in by scrolling.
        _ = checkSnapshot(ruler + lineBreak + style + " OK \u{1B}[0m test\u{1B}[13;1H" + scrolling)
        _ = checkSnapshot(scrolling + "\u{1B}[H" + ruler + lineBreak + style + " OK \u{1B}[0m test")
        _ = checkSnapshot(scrolling + "\u{1B}[12;1H" + ruler + lineBreak + style + " OK \u{1B}[0m test")
    }

    /// Writing over half of a wide character leaves the other half blank, with the style of the character: here the second
    /// half and the first one, at the start, in the middle and at the end of the line, and after another wide character.
    @Test(arguments: ["31", "7", "1;4;93;44", "44"], ["", "\u{1B}[m"])
    func `the snapshot keeps the style of what is left of a wide character`(style: String, over: String) {
        let row = "\u{1B}[\(style)m日本ab日本" + String(repeating: "x", count: 48) + "日本\(over)"
        for column in [1, 2, 4, 7, 8, 9, 10, 59, 60, 61] {
            for text in ["y", "語"] {
                let snapshot = checkSnapshot("\(row)\u{1B}[1;\(column)H\(text)\r\nend")
                // No program wrote a space.
                #expect(!snapshot.contains(" "))
            }
        }
    }

    @Test func `the snapshot brings back the keyboard, paste and mouse modes still in effect`() {
        #expect(checkSnapshot("\u{1B}[?1;2004h% ").hasSuffix("\u{1B}[?1h\u{1B}[?2004h"))
        #expect(checkSnapshot("\u{1B}[?1002h\u{1B}[?1006h").hasSuffix("\u{1B}[?1002h\u{1B}[?1006h"))
        #expect(!checkSnapshot("\u{1B}[?1;1002;1006;2004h% \u{1B}[?1;1002;1006;2004l").contains("?"))
        // After a full reset SwiftTerm still remembers the encoding, which means nothing with the mouse off.
        #expect(checkSnapshot("\u{1B}[?1;1002;1006;2004h% \u{1B}c").hasSuffix("H\u{1B}[?1006h"))
    }

    // MARK: Grid

    /// In the middle, what the `reset` command sends.
    private static let columnChanges = [
        "\u{1B}[?40h\u{1B}[?3h", "\u{1B}[?40;3h", "\u{1B}[?40h\u{1B}[?3l", "\u{1B}[?40h\u{1B}[?3h\u{1B}c",
        "\u{1B}[?40h\u{1B}[?3h\u{1B}[!p\u{1B}[?3;4l\u{1B}[4l\u{1B}>", "\u{1B}c\u{1B}[!p\u{1B}[?3;4l\u{1B}[4l\u{1B}>", "\u{1B}c",
        "\u{1B}[8;40;132t", "\u{1B}[40t", "\u{1B}[40*|", "\u{1B}[132$|",
    ]

    @Test(arguments: columnChanges, [62, 132])
    func `no program changes the grid, not even with a reset`(output: String, columns: Int) {
        let grid = Grid(columns: columns, rows: 13), full = String(repeating: "x", count: columns)
        for chunks in [[Data(output.utf8)], output.utf8.map { Data([$0]) }] {
            var responses = ""
            let emulator = TerminalEmulator(grid: grid, palette: light) { responses += String(decoding: $0, as: UTF8.self) }
            let forWindows = chunks.reduce(into: Data()) { $0 += emulator.feed($1) }
            // The cursor stops at the last row and at the last column.
            _ = feed(emulator, "\u{1B}[999;999H\u{1B}[6n")
            #expect(responses.hasSuffix("\u{1B}[13;\(columns)R"))

            _ = feed(emulator, "\u{1B}[H" + full + "next")
            let snapshot = emulator.snapshot()
            #expect(String(decoding: snapshot, as: UTF8.self).contains(full + "next"))
            // Both who reopens and who was already open see the same.
            for start in [snapshot, forWindows + Data(("\u{1B}[H" + full + "next").utf8)] {
                let window = TerminalEmulator(grid: grid, palette: light) { _ in }
                _ = window.feed(start)
                #expect(window.snapshot() == snapshot)
            }
        }
    }

    @Test func `a reset still does everything else`() {
        let (emulator, _) = emulator()
        _ = feed(emulator, "old\u{1B}[31m\u{1B}[?25l\u{1B}[?1;2004h\u{1B}[?40h\u{1B}[?3h\u{1B}cnew")
        let snapshot = String(decoding: emulator.snapshot(), as: UTF8.self)
        #expect(snapshot.hasPrefix("new\r\n"))
        #expect(!snapshot.contains("old") && !snapshot.contains("?") && !snapshot.contains("m"))
    }

    @Test func `history stops at 5000 lines and the next output neither loses nor repeats`() {
        let (original, _) = emulator()
        for n in 1...6000 { _ = feed(original, "hist-\(n)\r\n") }
        let (copy, _) = emulator()
        _ = copy.feed(original.snapshot())
        for n in 6001...6020 {
            let next = original.feed(Data("hist-\(n)\r\n".utf8))
            _ = copy.feed(next)
        }
        let lines = String(decoding: copy.snapshot(), as: UTF8.self).components(separatedBy: "\r\n")
            .filter { $0.hasPrefix("hist-") }
        #expect(lines == (1009...6020).map { "hist-\($0)" })
    }

    @Test func `the snapshot respects the limit by cutting the oldest history`() {
        let (emulator, _) = emulator()
        for n in 1...3000 { _ = feed(emulator, "\u{1B}[31mline-\(n)\u{1B}[m\r\n") }
        let snapshot = emulator.snapshot(limit: 10_000)
        #expect(snapshot.count <= 10_000)
        let text = String(decoding: snapshot, as: UTF8.self)
        #expect(text.contains("line-3000\u{1B}[m"))
        #expect(!text.contains("line-1\u{1B}[m"))
    }

    private static let small = Grid(columns: 20, rows: 5)
    private static let ruler = "12345678901234567890"
    /// The three empty lines at the end of the small grid.
    private static let below = "\r\n\r\n\r\n"
    /// What a program writes, and the whole snapshot.
    private static let drawings: [(String, String)] = [
        ("", "\r\n\(below)\u{1B}[1;1H"),
        // Wide and composed characters. An accent apart from its letter stays apart.
        ("a日b🐈c", "a日b🐈c\r\n\(below)\u{1B}[1;8H"),
        ("e\u{301}👩‍👩‍👦x\u{1B}[H", "e\u{301}👩‍👩‍👦x\r\n\(below)\u{1B}[1;1H"),
        // Cells nobody wrote to stay empty.
        ("\u{1B}[3Cx\u{1B}[2Cy", "\u{1B}[3X\u{1B}[3Cx\u{1B}[2X\u{1B}[2Cy\r\n\(below)\u{1B}[1;8H"),
        // With a pending wrap, the last character comes again in its color.
        ("\(ruler)", "\(ruler)\r\n\(below)\u{1B}[1;20H\u{1B}[0m0\u{1B}[m"),
        ("\u{1B}[31m\(ruler)", "\u{1B}[0;31m\(ruler)\u{1B}[m\r\n\(below)\u{1B}[1;20H\u{1B}[0;31m0\u{1B}[m\u{1B}[31m"),
        ("123456789012345678日", "123456789012345678日\r\n\(below)\u{1B}[1;19H\u{1B}[0m日\u{1B}[m"),
        // A line the terminal wrapped, the same with a color on the next one, and a full line with a forced break.
        ("\(ruler)ab", "\(ruler)ab\(below)\u{1B}[2;3H"),
        ("\(ruler)\u{1B}[42mab\u{1B}[m", "\(ruler) \r\u{1B}[0;42mab\u{1B}[m\(below)\u{1B}[2;3H"),
        ("\(ruler)\r\nab", "\(ruler)\r\nab\(below)\u{1B}[2;3H"),
        // A tail with only a background goes to the last column. One with the default colors stays out.
        ("\u{1B}[44mab\u{1B}[K\u{1B}[m", "\u{1B}[0;44mab\u{1B}[18X\u{1B}[m\r\n\(below)\u{1B}[1;3H"),
        ("ab\u{1B}[48;2;1;2;3m\u{1B}[K\u{1B}[m", "ab\u{1B}[0;48;2;1;2;3m\u{1B}[18X\u{1B}[m\r\n\(below)\u{1B}[1;3H"),
        ("\u{1B}[44mab\u{1B}[m\u{1B}[K", "\u{1B}[0;44mab\u{1B}[m\r\n\(below)\u{1B}[1;3H"),
        // Fixed colors, and a color that comes back on the same line and on the next one.
        ("\u{1B}[38;2;1;2;3;48;2;4;5;6mx\u{1B}[38;2;3;2;1my\u{1B}[m",
         "\u{1B}[0;38;2;1;2;3;48;2;4;5;6mx\u{1B}[0;38;2;3;2;1;48;2;4;5;6my\u{1B}[m\r\n\(below)\u{1B}[1;3H"),
        ("\u{1B}[31ma\u{1B}[mb\u{1B}[31mc\r\nd\u{1B}[m",
         "\u{1B}[0;31ma\u{1B}[0mb\u{1B}[0;31mc\u{1B}[m\r\n\u{1B}[0;31md\u{1B}[m\(below)\u{1B}[2;2H"),
    ]

    /// As bytes: to a String, an accent apart from its letter and one with it are the same.
    @Test(arguments: drawings)
    func `the snapshot has exactly these bytes`(output: String, expected: String) {
        #expect(emulator(Self.small, output).snapshot() == Data(expected.utf8))
    }

    @Test func `the limit cuts the history between two lines`() {
        let there = emulator(Self.small, (1...8).map { "\u{1B}[31mline-\($0)\u{1B}[m\r\n" }.joined())
        let line6to8 = "\u{1B}[0;31mline-6\u{1B}[m\r\n\u{1B}[0;31mline-7\u{1B}[m\r\n\u{1B}[0;31mline-8\u{1B}[m\r\n"
        let line5 = "\u{1B}[0;31mline-5\u{1B}[m\r\n", cursor = "\u{1B}[5;1H"
        // Room is kept for the position of the first line, which is only written when part of the screen stays out.
        let enough = (line5 + line6to8 + cursor).utf8.count + 16
        #expect(there.snapshot(limit: enough - 1) == Data(("\u{1B}[2;1H" + line6to8 + cursor).utf8))
        #expect(there.snapshot(limit: enough) == Data((line5 + line6to8 + cursor).utf8))
    }

    @Test func `thousands of colors keep each line in its own`() {
        let numbers = 0..<4200
        let there = emulator(Self.small, numbers.map { "\u{1B}[38;2;1;\($0 / 256);\($0 % 256)mx\u{1B}[m\r\n" }.joined())
        let lines = numbers.map { "\u{1B}[0;38;2;1;\($0 / 256);\($0 % 256)mx\u{1B}[m\r\n" }.joined()
        #expect(there.snapshot() == Data((lines + "\u{1B}[5;1H").utf8))
    }

    // MARK: Another grid

    private static let narrow = Grid(columns: 63, rows: 13), wide = Grid(columns: 125, rows: 29)
    private static let digits = (0..<400).map { String($0 % 10) }.joined()
    /// What a program wrote before it stopped, with the cursor still on the line.
    private static let unfinished: [String] = [
        (90, ""), (125, ""), (126, ""), (63, ""), (64, ""), (400, ""), (62, "日本 and more"), (61, "日"), (126, "\u{1B}[32mx"),
        (90, "     "), (125, "e\u{301}"),
    ].map { count, end in "\u{1B}[31m\(digits.prefix(count))\(end)" }

    private func emulator(_ grid: Grid, _ outputs: String...) -> TerminalEmulator {
        let emulator = TerminalEmulator(grid: grid, palette: light) { _ in }
        for output in outputs { _ = feed(emulator, output) }
        return emulator
    }

    /// The engine moves the saved cursor along with the lines, even if nobody saved one. Saved now, it is where the cursor is.
    private func afterSavingCursor(_ emulator: TerminalEmulator) -> Data {
        _ = feed(emulator, "\u{1B}7")
        return emulator.snapshot()
    }

    @Test(arguments: unfinished, ["", "above\r\n", (1...40).map { "line-\($0)\r\n" }.joined()])
    func `the line of the cursor ends up as if the terminal always had this grid`(line: String, before: String) {
        let there = emulator(Self.wide, before + line)
        for _ in 0..<3 {
            there.resize(Self.narrow)
            #expect(afterSavingCursor(there) == afterSavingCursor(emulator(Self.narrow, before + line)))
            there.resize(Self.wide)
            #expect(afterSavingCursor(there) == afterSavingCursor(emulator(Self.wide, before + line)))
        }
        there.resize(Self.narrow)
        for next in ["next", "\r\nend"] { _ = feed(there, next) }
        #expect(afterSavingCursor(there) == afterSavingCursor(emulator(Self.narrow, before + line, "next", "\r\nend")))
    }

    /// A menu leaves the cursor above other text. The mark goes over the character the cursor was on.
    @Test(arguments: ["", "\r\nbelow"], [0, 30, 62, 63, 89])
    func `the cursor stays on the same character`(below: String, column: Int) {
        // In the narrow grid the wide character does not fit at the end of the second row.
        let text = Self.digits.prefix(125) + "日本"
        let there = emulator(Self.wide, "above\r\n" + text + below + "\u{1B}[2;\(column + 1)H")
        there.resize(Self.narrow)
        _ = feed(there, "X")
        _ = feed(there, "\u{1B}[H")
        let marked = text.prefix(column) + "X" + text.dropFirst(column + 1)
        #expect(afterSavingCursor(there) == afterSavingCursor(emulator(Self.narrow, "above\r\n" + marked + below + "\u{1B}[H")))
    }

    /// To write its line again, an editor goes up the rows the line had. It must find it there, and nothing else.
    @Test func `the line someone is editing is left for the editor`() {
        let line = String(Self.digits.prefix(90)), editing = "\u{1B}[?2004h"
        let there = emulator(Self.wide, "above\r\n" + editing + line)
        there.resize(Self.narrow)
        _ = feed(there, "\r\u{1B}[J" + line)
        #expect(there.snapshot() == emulator(Self.narrow, "above\r\n" + editing + line).snapshot())
        there.resize(Self.wide)
        _ = feed(there, "\u{1B}[A\r\u{1B}[J" + line)
        #expect(there.snapshot() == emulator(Self.wide, "above\r\n" + editing + line).snapshot())
    }

    @Test func `a line longer than the whole history keeps its end`() {
        let there = emulator(Self.wide, String(repeating: Self.digits, count: 1600) + "end")
        there.resize(Self.narrow)
        _ = feed(there, "!")
        #expect(String(decoding: there.snapshot(), as: UTF8.self).contains(Self.digits + "end!"))
    }

    @Test func `a snapshot taken in the middle of a sequence does not break what comes next`() {
        let output = Array("before \u{1B}[31mação\u{1B}]11;#123456\u{07} end".utf8)
        let (whole, _) = emulator()
        _ = whole.feed(Data(output))
        for cut in output.indices {
            let (original, _) = emulator()
            _ = original.feed(Data(output[..<cut]))
            let (copy, _) = emulator()
            _ = copy.feed(original.snapshot())
            _ = copy.feed(original.feed(Data(output[cut...])))
            #expect(copy.snapshot() == whole.snapshot())
        }
    }
}

@Suite struct ProgramNameTests {
    @Test(arguments: [
        (["claude"], "2.1.356", "claude"),
        (["/tmp/naïve folder/claude"], "2.1.356", "claude"),
        (["-zsh"], "zsh", "zsh"),
        (["npm run dev --option=fake-argument"], "node", "npm"),
        (["sh", "/private/tmp/api/task.sh"], "sh", "task.sh"),
        (["sh"], "sh", "sh"),
        (["sh", "-c", "curl --option=fake-argument"], "sh", "sh"),
        (["bash", "-lc", "fake-argument"], "bash", "bash"),
        (["bash", "-s", "--", "fake-argument"], "bash", "bash"),
        (["sh", "-s", "fake-argument"], "sh", "sh"),
        (["zsh", "-es", "fake-argument"], "zsh", "zsh"),
        (["bash", "-euo", "pipefail", "/tmp/task.sh"], "bash", "task.sh"),
        (["/usr/local/bin/node", "--inspect", "-r", "./hook.js", "/x/codex.js", "fake-argument"], "node", "codex.js"),
        (["node", "-e", "fake-argument"], "node", "node"),
        (["node", "--eval=fake-argument"], "node", "node"),
        (["python3", "-m", "http.server"], "python3", "python3"),
        (["/Library/Python.app/Contents/MacOS/Python", "/tmp/task.py", "fake-argument"], "Python", "task.py"),
        (["/Library/Python.app/Contents/MacOS/Python", "-m", "http.server"], "Python", "python3"),
        (["python3.15", "-u", "task.py"], "python3.15", "task.py"),
        (["python", "-c", "fake-argument"], "python3.15", "python"),
        ([], "Python", "python3"),
        (["perl", "-ne", "fake-argument"], "perl", "perl"),
        // A value glued to its option is not a list of options.
        (["ruby", "-Itest", "a.rb"], "ruby", "a.rb"),
        (["ruby", "-rbundler/setup", "a.rb"], "ruby", "a.rb"),
        (["ruby", "-W:no-deprecated", "a.rb"], "ruby", "a.rb"),
        (["ruby", "--encoding", "utf-8", "a.rb"], "ruby", "a.rb"),
        (["perl", "-MData::Dumper", "a.pl"], "perl", "a.pl"),
        (["perl", "-i.orig", "a.pl"], "perl", "a.pl"),
        (["perl", "-d:NYTProf", "a.pl"], "perl", "a.pl"),
        (["perl", "-MData::Dumper", "-e", "fake-argument"], "perl", "perl"),
        (["perl", "-lane", "fake-argument"], "perl", "perl"),
        (["perl", "-pi.bak", "-e", "fake-argument"], "perl", "perl"),
        (["python3", "-Wonce", "a.py"], "python3", "a.py"),
        (["python3", "-W", "once", "a.py"], "python3", "a.py"),
        (["python3", "-Im", "http.server"], "python3", "python3"),
        (["node", "--env-file", ".env", "app.js"], "node", "app.js"),
        (["node", "--env-file=.env", "app.js"], "node", "app.js"),
        (["node", "--max-old-space-size", "4096", "app.js"], "node", "app.js"),
        (["node", "--max_old_space_size=4096", "app.js"], "node", "app.js"),
        (["node", "--max_old_space_size", "4096", "app.js"], "node", "app.js"),
        (["node", "-pe", "fake-argument"], "node", "node"),
        (["node", "--run", "dev"], "node", "node"),
        (["zsh", "+o", "nomatch", "/tmp/task.sh"], "zsh", "task.sh"),
        (["zsh", "-onomatch", "/tmp/task.sh"], "zsh", "task.sh"),
        (["zsh", "--emulate", "sh", "/tmp/task.sh"], "zsh", "task.sh"),
        (["", "fake-argument"], "empty-test", "empty-test"),
        ([], "empty-test", "empty-test"),
        (["\u{07}" + String(repeating: "a", count: 100)], "x", String(repeating: "a", count: 80)),
    ])
    func `a name the person recognizes`(invocation: [String], system: String, expected: String) {
        #expect(ProgramName.choose(invocation: invocation, systemName: system) == expected)
    }

    @Test func `without any name none is made up`() {
        #expect(ProgramName.choose(invocation: [], systemName: nil) == nil)
        #expect(ProgramName.choose(invocation: ["\u{07}"], systemName: "") == nil)
    }

    @Test(arguments: [
        ["-zsh"], ["-zsh", "-f"], ["zsh", "-il"], ["/opt/homebrew/bin/fish"], ["fish", "-l", "-C", "set -g x 1"],
        ["fish", "--init-command", "set -g x 1"], ["bash", "--rcfile", "/tmp/rc", "-i"], ["zsh", "-o", "nomatch"],
        ["nu", "--config", "/tmp/config.nu"], ["tcsh"], ["python3", "/opt/homebrew/bin/xonsh"], ["-my-shell"],
        ["/bin/sh", "/usr/local/bin/my-shell"],
    ])
    func `a shell in the place of the shell is still a shell`(invocation: [String]) {
        #expect(ProgramName.isShell(invocation: invocation, openedAs: "my-shell"))
    }

    @Test(arguments: [
        ["sleep", "7200"], ["-sleep"], ["node", "/x/codex.js"], ["python3"], ["claude"], ["tmux"], ["zsh", "/tmp/task.sh"],
        ["bash", "-c", "fake-argument"], ["zsh", "-ic", "fake-argument"], ["fish", "/tmp/build.fish"],
        ["fish", "--command", "fake-argument"], ["other-shell"], [""], [],
    ])
    func `a program in the place of the shell is not a shell, nor is a shell that runs a script`(invocation: [String]) {
        #expect(!ProgramName.isShell(invocation: invocation, openedAs: "my-shell"))
    }

    /// The process is the one that opened, before and after the `exec`.
    @Test func `what replaces a real shell is found by its process`() async throws {
        func spawn(_ command: String...) throws -> pid_t {
            var arguments = command.map { strdup($0) } + [nil], environment: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { arguments.forEach { free($0) } }
            var pid: pid_t = 0
            try #require(nexo_spawn_detached(command[0], &arguments, &environment, nil, 0, &pid) == 0)
            return pid
        }
        let replaced = try spawn("/bin/zsh", "-fc", "exec /bin/sleep 60"), exited = try spawn("/usr/bin/true")
        defer {
            kill(replaced, SIGKILL)
            for pid in [replaced, exited] { waitpid(pid, nil, 0) }
        }
        #expect(await waitUntil { ProgramName.occupant(of: replaced, openedAs: "zsh") == .program(name: "sleep", agent: nil) })
        // Nobody else is in the session, so the process itself is all there is to see.
        #expect(nexo_shell_has_programs(replaced) == 0)
        // It has exited and still waits to be collected.
        #expect(await waitUntil { ProgramName.occupant(of: exited, openedAs: "zsh") == .shell })
    }

    private func block(_ path: String, _ arguments: [String], _ variables: [String] = ["VARIABLE=do-not-inherit"]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: Int32(arguments.count)) { Array($0) }
        let padded = Array(path.utf8) + Array(repeating: 0, count: 8 - path.utf8.count % 8)
        bytes += padded
        for text in arguments + variables { bytes += Array(text.utf8) + [0] }
        return bytes
    }

    @Test(arguments: ["/bin/a", "/bin/abc", "/bin/abcd", "/bin/abcdefghijkl"])
    func `an empty invoked name does not let the next argument pass for a name`(path: String) {
        for arguments in [["", "fake-argument"], ["name", "b"], ["", ""]] {
            #expect(block(path, arguments).withUnsafeBytes { ProgramName.split($0) } == arguments)
            #expect(block(path, arguments).withUnsafeBytes { ProgramName.split($0, limit: 1) } == [arguments[0]])
        }
    }

    /// As Codex itself chooses it. An argument may look like a variable.
    @Test func `the folder of a Codex comes from its variables, and from nothing else`() {
        func folder(_ variables: [String], _ arguments: [String] = ["codex", "CODEX_HOME=/no", ""]) -> String? {
            block("/bin/codex", arguments, variables).withUnsafeBytes { CodexFolder.find(in: $0) }
        }
        #expect(folder(["A=1", "HOME=/people/a", "CODEX_HOME=/homes/a", "CODEX_HOME=/homes/b"]) == "/homes/a")
        #expect(folder(["XCODEX_HOME=/no", "CODEX_HOME=", "HOME=/people/a", "HOME=/no"]) == "/people/a/.codex")
        // It was not said, it is not whole, or the system told nothing after the arguments.
        #expect(folder(["A=1"]) == nil && folder(["HOME=/people/a", "CODEX_HOME=homes/a"]) == nil && folder([]) == nil)
        // After the variables there are things of the system.
        #expect(folder(["A=1", "", "HOME=/no"]) == nil)
        #expect(block("/bin/codex", ["codex", "-m"]).prefix(24).withUnsafeBytes { CodexFolder.find(in: $0) } == nil)
    }

    @Test func `reads the real process by the name of the link, not of the executable`() throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appending(path: "2.1.356"), link = folder.appending(path: "claude")
        // A binary of ours: macOS kills a copy of one of its own, such as `sleep`, as soon as it starts.
        try FileManager.default.copyItem(at: #require(RealService.executable), to: executable)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)

        // It lives for as long as the other end of its channel is open.
        let (windowSide, serviceSide) = try socketPair()
        defer { close(windowSide) }
        let service = try RealService(executable: link, channels: [serviceSide])
        #expect(ProgramName.read(service.pid) == "claude")
        #expect(!service.hasExited())
    }

    /// On macOS, `python3` replaces itself with an executable called `Python`.
    @Test(arguments: ["/usr/bin/python3", "/opt/homebrew/bin/python3"].filter(FileManager.default.isExecutableFile))
    func `a real Python goes by the script`(python: String) async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = "import sys, time; open(sys.argv[1], 'w').close(); time.sleep(30)"
        try Data(script.utf8).write(to: folder.appending(path: "task.py"))

        for (arguments, expected) in [(["task.py", "started-1"], "task.py"), (["-m", "task", "started-2"], "python3")] {
            let process = Process()
            process.executableURL = URL(filePath: python)
            process.arguments = arguments
            process.currentDirectoryURL = folder
            try process.run()
            defer { process.terminate() }
            // Once the script runs, the replacement is over.
            let started = folder.appending(path: arguments.last!).path
            try #require(await waitUntil(.seconds(30)) { FileManager.default.fileExists(atPath: started) })
            #expect(ProgramName.read(process.processIdentifier) == expected)
        }
    }
}

@Suite struct UserShellTests {
    @Test func `the environment is built from scratch`() {
        let shell = UserShell.fromAccount(serviceEnvironment: ["SERVICE_ONLY": "do-not-inherit", "SSH_AUTH_SOCK": "/tmp/agent"])
        // Apart from the macro, which would write the values of the account in the log.
        let names = Set(shell.environment.keys)
        let isUTF8 = shell.environment["LANG"]?.hasSuffix("UTF-8") == true
        let inventsAgent = UserShell.fromAccount(serviceEnvironment: [:]).environment["SSH_AUTH_SOCK"] != nil
        #expect(names == [
            "HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "LANG", "TERM", "COLORTERM", "TERM_PROGRAM", "SSH_AUTH_SOCK",
        ])
        #expect(isUTF8)
        let isLogin = shell.arguments == ["-" + shell.name]
        #expect(isLogin)
        #expect(!inventsAgent)
    }

    @Test func `the tests can ask for a shell without configuration, still as a login shell`() {
        let shell = Server.shell(from: ["nexo-service", "--descriptors", "3", "--shell", "/bin/zsh", "-f"])
        #expect(shell.path == "/bin/zsh")
        #expect(shell.arguments == ["-zsh", "-f"])
        let isFromAccount = Server.shell(from: ["nexo-service", "--descriptors", "3"]).arguments == UserShell.fromAccount().arguments
        #expect(isFromAccount)
    }

    @Test func `a language the system does not have falls back to one it has`() {
        #expect(UserShell.language(Locale(identifier: "pt_BR")) == "pt_BR.UTF-8")
        #expect(UserShell.language(Locale(identifier: "en_BR")) == "en_US.UTF-8")
    }
}
