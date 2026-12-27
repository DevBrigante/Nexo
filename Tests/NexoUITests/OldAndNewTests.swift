import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// Temporary: compares the emulator with the one before the change. It leaves this branch before the merge.
@Suite(.serialized) struct OldAndNewTests {
    private struct FixedRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    private static let palette = Palette(
        text: ColorValue(0x202124), background: ColorValue(0xFFFFFF), cursor: ColorValue(0x202124),
        ansi: Array(repeating: ColorValue(0x101010), count: 16)
    )
    private static let marks = "a" + String(repeating: "\u{301}", count: 40)
    private static let ordinary: [String] = [
        "word ", "a", "\r\n", "\r\n", "\r", "\u{08}", "\t", "ação", "é", "🐈", "日本", "│─", "└", "\u{301}", "\u{200D}", "\u{600}", "\u{1100}",
        "👩", "👩‍👩‍👦", "👍🏽", "🇧🇷", "🇧", "\u{1F3FD}", "\u{FE0F}", "क्षि", "a long line that goes past the end of the grid and wraps by itself, twice when it is narrow ",
        "\u{1B}[m", "\u{1B}[1;31m", "\u{1B}[22;39m", "\u{1B}[38;5;200m", "\u{1B}[48;2;1;2;3m", "\u{1B}[4:3;58:2::1:2:3m",
        "\u{1B}[38;5m", "\u{1B}[>4;2m", "\u{1B}[44m", "\u{1B}[7m", "\u{1B}[0m",
        "\u{1B}[H", "\u{1B}[3;20H", "\u{1B}[A", "\u{1B}[5C", "\u{1B}[K", "\u{1B}[1K", "\u{1B}[2J", "\u{1B}[3X", "\u{1B}[2P", "\u{1B}[2@", "\u{1B}[L", "\u{1B}[M",
        "\u{1B}[2 q", "\u{1B}[?25l", "\u{1B}[?25h", "\u{1B}[?2004h", "\u{1B}[?1002;1006h", "\u{1B}[?1002l", "\u{1B}[?1004h",
        "\u{1B}[?1049h", "\u{1B}[?1049l", "\u{1B}[?47h", "\u{1B}[?47l", "\u{1B}[?1047h", "\u{1B}[?1047l", "\u{1B}[?1049;1h", "\u{1B}[?1048h", "\u{1B}[?1048l",
        "\u{1B}[?3h", "\u{1B}[?40;25l", "\u{1B}[?7l", "\u{1B}[?7h", "\u{1B}[?7s", "\u{1B}[?7r", "\u{1B}7", "\u{1B}8", "\u{1B}[s", "\u{1B}[u",
        "\u{1B}[2;6r", "\u{1B}[r", "\u{1B}[?6h", "\u{1B}[?6l", "\u{1B}[?69h\u{1B}[3;12s", "\u{1B}[?69l", "\u{1B}[4h", "\u{1B}[4l", "\u{1B}H", "\u{1B}[3g",
        "\u{1B}M", "\u{1B}(0", "\u{1B}(B", "\u{1B})0", "\u{0E}", "\u{0F}", "\u{1B}n", "\u{1B}c", "\u{1B}[!p", "\u{1B}=", "\u{1B}>",
        "\u{1B}[c", "\u{1B}[6n", "\u{1B}[?996n", "\u{1B}[?u", "\u{1B}]11;?\u{07}", "\u{1B}]4;1;?\u{1B}\\",
        "\u{1B}]11;#123456\u{1B}\\", "\u{1B}]111\u{07}", "\u{1B}]0;title\u{07}", "\u{1B}P$qm\u{1B}\\", "\u{1B}Pq!9~\u{1B}\\", "\u{1B}_Gx\u{1B}\\",
        "\u{1B}", "\u{1B}[", "\u{1B}[3", "\u{1B}[3\u{18}", "\u{1B}[3\r1m", "\u{1B}[3\u{7F}1m", "\u{1B}[3é", "\u{1B}]0;", "\u{1B}P", "\u{07}",
    ]
    private static let stray: [[UInt8]] = [[0x9D], [0x9B], [0x90], [0x1B, 0x9D], [0xE2], [0xE2, 0x94], [0xF0, 0x9F], [0x80], [0xFF]]

    private func compare(_ streams: Int, _ fragments: [[UInt8]], _ seed: UInt64) -> [String: Int] {
        var random = FixedRandom(state: seed), wrong = ["windows": 0, "answers": 0, "snapshot": 0, "cut": 0, "saved": 0]
        for _ in 0..<streams {
            let grid = Grid(columns: Int.random(in: 20...90, using: &random), rows: Int.random(in: 5...20, using: &random))
            let palette = Int.random(in: 0..<5, using: &random) == 0 ? nil : Self.palette
            var oldAnswers = Data(), newAnswers = Data(), oldOut = Data(), newOut = Data()
            let old = OldTerminalEmulator(grid: grid, palette: palette) { oldAnswers += $0 }
            let new = TerminalEmulator(grid: grid, palette: palette) { newAnswers += $0 }
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                var output = Data()
                for _ in 0..<Int.random(in: 1...40, using: &random) { output += fragments.randomElement(using: &random)! }
                var rest = output[...]
                while !rest.isEmpty {
                    let chunk = Data(rest.prefix(Int.random(in: 1...300, using: &random)))
                    rest = rest.dropFirst(chunk.count)
                    oldOut += old.feed(chunk)
                    newOut += new.feed(chunk)
                }
                if Int.random(in: 0..<4, using: &random) == 0 {
                    let size = Grid(columns: Int.random(in: 20...90, using: &random), rows: Int.random(in: 5...20, using: &random))
                    old.resize(size)
                    new.resize(size)
                }
            }
            if oldOut != newOut { wrong["windows"]! += 1 }
            if oldAnswers != newAnswers { wrong["answers"]! += 1 }
            let snapshot = old.snapshot()
            if snapshot != new.snapshot() { wrong["snapshot"]! += 1 }
            let limit = Int.random(in: 1...(snapshot.count + 40), using: &random)
            if old.snapshot(limit: limit) != new.snapshot(limit: limit) { wrong["cut"]! += 1 }
            if old.savedText() != new.savedText() { wrong["saved"]! += 1 }
        }
        return wrong
    }

    @Test(arguments: 1...8 as ClosedRange<UInt64>) func `ordinary output gives the same bytes`(seed: UInt64) {
        let wrong = compare(150, Self.ordinary.map { Array($0.utf8) } + Self.stray, seed &* 0x2545_F491_4F6C_DD1D)
        print("COMPARED ordinary seed \(seed): \(wrong.sorted { $0.key < $1.key }) of 150")
        #expect(wrong.values.allSatisfy { $0 == 0 })
    }

    /// Only told: a color no longer starts the count of a full cell again.
    @Test func `cells past the limit of marks`() {
        let marks = [Self.marks, Self.marks + "\u{1B}[1m\u{301}", Self.marks + "\u{1B}[C\u{1B}[D\u{301}"]
        let wrong = compare(150, (Self.ordinary + marks + marks).map { Array($0.utf8) }, 77)
        print("COMPARED marks: \(wrong.sorted { $0.key < $1.key }) of 150")
    }

    @Test func `time`() {
        func median(_ body: () -> Void) -> Double {
            let clock = ContinuousClock()
            return (0..<5).map { _ in clock.measure(body) / .milliseconds(1) }.sorted()[2]
        }
        let grid = Grid(columns: 200, rows: 50)
        let words = ["let", "value", "=", "function(argument)", "return", "// a comment"]
        func line(_ n: Int, colored: Bool) -> String {
            (0..<24).map { let w = words[($0 + n) % words.count]; return colored ? "\u{1B}[3\(($0 + n) % 8)m\(w)\u{1B}[m " : w + " " }.joined() + "\r\n"
        }
        for colored in [true, false] {
            let text = Data((0..<5200).map { line($0, colored: colored) }.joined().utf8)
            let chunks = stride(from: 0, to: text.count, by: 1024).map { text[$0..<min($0 + 1024, text.count)] }.map { Data($0) }
            let old = OldTerminalEmulator(grid: grid, palette: Self.palette) { _ in }, new = TerminalEmulator(grid: grid, palette: Self.palette) { _ in }
            let size = Double(text.count) / 1_048_576
            let a = median { for c in chunks { _ = old.feed(c) } } / size, b = median { for c in chunks { _ = new.feed(c) } } / size
            let c = median { _ = old.snapshot() }, d = median { _ = new.snapshot() }
            print("TIMED \(colored ? "colored" : "plain"): feed \(a) -> \(b) ms/MB, snapshot \(c) -> \(d) ms")
        }
    }
}
