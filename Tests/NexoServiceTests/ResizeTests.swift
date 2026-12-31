import Foundation
import NexoProtocol
@testable import NexoService
import Testing

/// What a program prints, and the sizes of its terminal, must never end the service: every shell would go with it.
@Suite(.serialized) struct ResizeTests {
    private func feed(_ emulator: TerminalEmulator, _ text: String) {
        _ = emulator.feed(Data(text.utf8))
    }

    /// Every row of the screen, from the first column to the last.
    private func fillScreen(_ emulator: TerminalEmulator, _ grid: Grid) {
        for row in 1...grid.rows { feed(emulator, "\u{1B}[\(row);1H" + String(repeating: "w", count: grid.columns)) }
    }

    /// The history is full from the start.
    @Test(arguments: [false, true])
    func `many sizes in a row, with output between them, keep the service up`(isAlternate: Bool) {
        var grid = Grid(columns: 40, rows: 12)
        let emulator = TerminalEmulator(grid: grid, palette: light) { _ in }
        feed(emulator, (1...historyLines + 20).map { "line \($0)" }.joined(separator: "\r\n"))
        if isAlternate { feed(emulator, "\u{1B}[?1049h") }
        for (columns, rows) in [(9, 30), (60, 41), (12, 8), (90, 9), (8, 51), (121, 44)] {
            grid = Grid(columns: columns, rows: rows)
            emulator.resize(grid)
            fillScreen(emulator, grid)
            feed(emulator, "\u{1B}[2J\u{1B}[H" + String(repeating: "word ", count: 40) + "\r\n")
        }
        if isAlternate { feed(emulator, "\u{1B}[?1049l") }
        fillScreen(emulator, grid)
        feed(emulator, "\u{1B}[2J\u{1B}[Hend")
        #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("end"))
    }

    /// The sum of a large screen of characters with high numbers did not fit in 32 bits. Only a debug build answers with it.
    @Test func `the checksum of a large screen does not end the service`() {
        var response = Data()
        let emulator = TerminalEmulator(grid: Grid(columns: 120, rows: 40), palette: light) { response += $0 }
        feed(emulator, String(repeating: "\u{10FFFD}", count: 120 * 40) + "\u{1B}[7;1;1;1;40;120*y")
        // The low 16 bits of 4,800 times 0x10FFFD.
        #expect(String(decoding: response, as: UTF8.self).uppercased() == "\u{1B}P7!~C7C0\u{1B}\\")
    }
}
