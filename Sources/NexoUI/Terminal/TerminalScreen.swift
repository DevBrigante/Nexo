import Foundation
import NexoProtocol
import SwiftTerm

/// The state of a terminal screen, without drawing. The only window file that knows SwiftTerm.
///
/// It only interprets output: the service answers the programs' queries, and whatever the engine tries to answer
/// here is lost on purpose.
struct TerminalScreen {
    struct Position: Comparable {
        var row: Int
        var column: Int

        static func < (a: Position, b: Position) -> Bool {
            (a.row, a.column) < (b.row, b.column)
        }
    }

    struct Cell: Equatable {
        var character: Character
        /// 2 for a wide character, and 0 for the cell it also takes.
        var width: Int
        var foreground: ColorValue
        /// `nil` when it is the terminal background.
        var background: ColorValue?
        var bold: Bool
        var underlined: Bool
        var struckThrough: Bool

        var isBlank: Bool { character == " " || width == 0 }
    }

    static let historyLines = 5000

    let grid: Grid
    private(set) var colors: TerminalColors
    private(set) var modes = ScreenModes()
    private var engine: SwiftTerm.Terminal
    private var splitter = SequenceSplitter()

    private final class SilentDelegate: TerminalDelegate {
        func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {}
    }

    /// The engine does not retain its delegate, and the delegate has no state.
    private static nonisolated(unsafe) let silentDelegate = SilentDelegate()

    init(grid: Grid, palette: Palette) {
        self.grid = grid
        colors = TerminalColors(palette: palette)
        engine = Self.newEngine(grid)
    }

    private static func newEngine(_ grid: Grid) -> SwiftTerm.Terminal {
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = historyLines
        return SwiftTerm.Terminal(delegate: silentDelegate, options: options)
    }

    /// Starts over with what the service says is on the screen.
    mutating func restart(with snapshot: Data) {
        self = TerminalScreen(grid: grid, palette: colors.palette)
        feed(snapshot)
    }

    mutating func feed(_ output: Data) {
        splitter.split(output) { piece in
            switch piece {
            case .text(let text):
                engine.feed(buffer: text)
            case .other(let sequence):
                engine.feed(buffer: sequence)
                if sequence.elementsEqual([0x1B, UInt8(ascii: "c")]) { modes = ScreenModes() }
            case .csi(let sequence):
                engine.feed(buffer: sequence)
                modes.observe(sequence)
            case .osc(let content, _):
                _ = colors.interpret(osc: content)
            }
        }
    }

    mutating func apply(_ palette: Palette) {
        colors.apply(palette)
    }

    /// The column may be past the last one when the next character is going to wrap the line.
    var cursor: Position {
        let (column, row) = engine.getCursorLocation()
        return Position(row: row, column: min(column, grid.columns - 1))
    }

    func row(_ index: Int) -> [Cell] {
        guard let row = engine.getLine(row: index) else { return [] }
        return (0..<min(grid.columns, row.count)).map { cell(row[$0]) }
    }

    private func cell(_ cellData: CharData) -> Cell {
        let character = engine.getCharacter(for: cellData)
        let style = cellData.attribute.style
        var foreground = color(cellData.attribute.fg) ?? colors.text
        var background = color(cellData.attribute.bg)
        if style.contains(.inverse) { (foreground, background) = (background ?? colors.background, foreground) }
        if style.contains(.dim) { foreground = foreground.blended(with: background ?? colors.background) }
        if style.contains(.invisible) { foreground = background ?? colors.background }
        return Cell(
            character: character == "\0" ? " " : character,
            width: Int(cellData.width),
            foreground: foreground,
            background: background,
            bold: style.contains(.bold),
            underlined: style.contains(.underline),
            struckThrough: style.contains(.crossedOut)
        )
    }

    private func color(_ color: Attribute.Color) -> ColorValue? {
        switch color {
        case .ansi256(let code): colors.index(code)
        case .trueColor(let r, let g, let b): ColorValue(r: r, g: g, b: b)
        case .defaultColor, .defaultInvertedColor: nil
        }
    }

    /// The text between two positions, both included. A full line continues on the next one without a break, because
    /// it was almost always the terminal that split it.
    func text(from start: Position, to end: Position) -> String {
        var text = ""
        for index in start.row...max(start.row, end.row) {
            let cells = row(index)
            let first = index == start.row ? start.column : 0
            let last = index == end.row ? end.column : grid.columns - 1
            guard first <= last, first < cells.count else { continue }
            var fragment = String(cells[first...min(last, cells.count - 1)].filter { $0.width > 0 }.map(\.character))
            let continues = cells.last?.isBlank == false && index < end.row
            if !continues { while fragment.last == " " { fragment.removeLast() } }
            text += fragment
            if index < end.row, !continues { text += "\n" }
        }
        return text
    }
}

private extension SwiftTerm.Terminal {
    /// Used only if this SwiftTerm version has no `getCharacter(for:)`; when it does, the compiler picks that one,
    /// which also knows composed characters.
    func getCharacter(for cell: CharData, _ fallback: Void = ()) -> Character {
        cell.getCharacter()
    }
}

private extension ColorValue {
    func blended(with other: ColorValue) -> ColorValue {
        func middle(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Int(a) + Int(b)) / 2) }
        return ColorValue(r: middle(r, other.r), g: middle(g, other.g), b: middle(b, other.b))
    }
}
