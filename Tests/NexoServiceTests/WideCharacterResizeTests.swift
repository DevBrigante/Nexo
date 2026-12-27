import Foundation
import NexoProtocol
@testable import NexoService
import Testing

/// Growing a terminal with emoji or ideograms used to end the service, and with it every shell. `NexoUITests` has the same
/// cases for the window, and compares the two.
@Suite struct WideCharacterResizeTests {
    private func feed(_ emulator: TerminalEmulator, _ text: String) {
        _ = emulator.feed(Data(text.utf8))
    }

    /// The lines up to the cursor. All that comes after the text in a snapshot starts with an ESC.
    private func lines(_ emulator: TerminalEmulator) -> [String] {
        let text = String(decoding: emulator.snapshot(), as: UTF8.self).prefix { $0 != "\u{1B}" }
        var lines = text.components(separatedBy: "\r\n")
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    private static let mixed = "漢漢漢漢漢漢aaaaaaaaa" + String(repeating: "漢", count: 18)

    /// The smallest output known to end the process.
    @Test(arguments: [true, false])
    func `one more column does not end the service`(isEditing: Bool) {
        let emulator = TerminalEmulator(grid: Grid(columns: 30, rows: 5), palette: light) { _ in }
        feed(emulator, (isEditing ? "\u{1B}[?2004h" : "") + Self.mixed)
        emulator.resize(Grid(columns: 9, rows: 2))
        feed(emulator, "\r\n漢a")
        emulator.resize(Grid(columns: 10, rows: 2))
        feed(emulator, "Z")
        #expect(lines(emulator).last == "漢aZ")
        #expect(isEditing || lines(emulator) == [Self.mixed, "漢aZ"])
    }

    @Test(arguments: [
        (4, 5, "xxxx漢漢"), (62, 13, String(repeating: "x", count: 62) + String(repeating: "漢", count: 31)),
    ], [true, false])
    func `going back to the previous width does not end the service`(grid: (columns: Int, rows: Int, text: String), isEditing: Bool) {
        let wide = Grid(columns: grid.columns, rows: grid.rows), narrow = Grid(columns: grid.columns - 1, rows: grid.rows)
        let emulator = TerminalEmulator(grid: wide, palette: light) { _ in }
        feed(emulator, (isEditing ? "\u{1B}[?2004h" : "") + grid.text)
        emulator.resize(narrow)
        feed(emulator, "\r\n漢a")
        emulator.resize(wide)
        feed(emulator, "Z")
        #expect(lines(emulator).last == "漢aZ")
        #expect(isEditing || lines(emulator) == [grid.text, "漢aZ"])
    }

    /// In a single row, the line of the cursor used to be cut, because its place came from the history.
    @Test func `a terminal of one row keeps the line of the cursor`() {
        let emulator = TerminalEmulator(grid: Grid(columns: 3, rows: 1), palette: light) { _ in }
        feed(emulator, "漢漢")
        for columns in [4, 2, 3, 4] { emulator.resize(Grid(columns: columns, rows: 1)) }
        feed(emulator, "Z")
        #expect(lines(emulator) == ["漢漢Z"])
    }

    /// Programs tell terminals apart by this answer, and the copy of the library in `Vendor` must not change it.
    @Test func `the terminal still introduces itself as the official library does`() {
        var response = Data()
        let emulator = TerminalEmulator(grid: Grid(columns: 62, rows: 13), palette: light) { response += $0 }
        feed(emulator, "\u{1B}[>0q")
        #expect(response == Data("\u{1B}P>|SwiftTerm 1.99.6+v1.99.6:\u{1B}\\".utf8))
    }
}
