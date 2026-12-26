import Foundation
import NexoProtocol
@testable import NexoService
import Testing

let tinyGrids = [
    Grid(columns: 2, rows: 1), Grid(columns: 11, rows: 1), Grid(columns: 11, rows: 26),
    Grid(columns: 96, rows: 1), Grid(columns: 133, rows: 32),
]

/// What a program may print that is hard on a small grid: scrolling, a scroll region, lines inserted and deleted, wide
/// text, combined accents and the cursor past the screen.
let hardOutput = (1...200).map { "line-\($0)\r\n" }.joined()
    + "\u{1B}[2;5r\u{1B}[3;1H\u{1B}[4L\u{1B}[2M\u{1B}[9S\u{1B}[9T\u{1B}D\u{1B}M\n\n\u{1B}[r"
    + "漢字漢字漢字漢字漢字漢字漢字 e\u{301}a\u{303}o\u{308}\u{301} 👩‍👩‍👦"
    + "\u{1B}[999;999H漢\u{1B}[999;999Hx\u{301}y\u{1B}[5@\u{1B}[3P\u{1B}[7X\u{1B}[4h漢\u{1B}[4l\u{1B}[?6h\u{1B}[H\u{1B}[?6l"
    + "\u{1B}[999A\u{1B}[999C\u{1B}[999B\u{1B}[999D\u{1B}[J\u{1B}[1J\u{1B}7\u{1B}[999;999H\u{1B}8\t\t\u{08}\u{08}z"

@Suite struct TinyGridTests {
    private final class Responses {
        var text = ""
    }

    private func feed(_ emulator: TerminalEmulator, _ text: String) {
        _ = emulator.feed(Data(text.utf8))
    }

    private func text(_ emulator: TerminalEmulator) -> String {
        String(decoding: emulator.snapshot(), as: UTF8.self)
    }

    private func size(_ emulator: TerminalEmulator, _ responses: Responses) -> String {
        responses.text = ""
        feed(emulator, "\u{1B}[999;999H\u{1B}[6n")
        return responses.text
    }

    @Test(arguments: tinyGrids, [false, true])
    func `hard output in a small grid keeps the terminal working`(grid: Grid, alternate: Bool) {
        for ending in ["", "\u{1B}c"] {
            let responses = Responses()
            let emulator = TerminalEmulator(grid: grid, palette: light) { responses.text += String(decoding: $0, as: UTF8.self) }
            if alternate { feed(emulator, "\u{1B}[?1049h") }
            feed(emulator, hardOutput + ending)
            #expect(size(emulator, responses) == "\u{1B}[\(grid.rows);\(grid.columns)R")
            feed(emulator, "\r\nok")
            #expect(text(emulator).contains("ok"))

            // Who attaches now sees the same, and goes on from there.
            let copy = TerminalEmulator(grid: grid, palette: light) { _ in }
            _ = copy.feed(emulator.snapshot())
            for output in ["", hardOutput, "\r\nok"] {
                feed(copy, output)
                #expect(text(copy).contains("ok") || output == hardOutput)
            }
        }
    }

    @Test(arguments: tinyGrids, [false, true])
    func `resizing between all the grids, in any screen, keeps the terminal working`(start: Grid, alternate: Bool) {
        for ending in ["", "\u{1B}c"] {
            for next in tinyGrids where next != start {
                let responses = Responses()
                let emulator = TerminalEmulator(grid: start, palette: light) { responses.text += String(decoding: $0, as: UTF8.self) }
                if alternate { feed(emulator, "\u{1B}[?1049h") }
                for grid in [next, start, next] {
                    feed(emulator, hardOutput + ending)
                    emulator.resize(grid)
                    #expect(size(emulator, responses) == "\u{1B}[\(grid.rows);\(grid.columns)R")
                    feed(emulator, "\r\nok")
                    #expect(text(emulator).contains("ok"))
                }
            }
        }
    }

    @Test(arguments: tinyGrids, tinyGrids)
    func `the normal screen is still there after the program leaves the alternate one`(start: Grid, next: Grid) {
        let emulator = TerminalEmulator(grid: start, palette: light) { _ in }
        // Short lines, so that the narrowest grid does not break them.
        feed(emulator, "\u{1B}[31mAA\u{1B}[m\r\nBB\r\nCC")
        feed(emulator, "\u{1B}[?1049h" + hardOutput)
        emulator.resize(next)
        feed(emulator, hardOutput)
        emulator.resize(start)
        emulator.resize(next)
        feed(emulator, hardOutput + "\u{1B}[?1049l")
        let text = text(emulator)
        for line in ["AA", "BB", "CC"] { #expect(text.contains(line)) }
        #expect(!text.contains("line-"))
        #expect(text.contains("\u{1B}[0;31mAA"))
        feed(emulator, "\r\nok")
        #expect(self.text(emulator).contains("ok"))
    }
}
