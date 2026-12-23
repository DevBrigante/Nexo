import Foundation
import NexoProtocol
import SwiftTerm

/// The state of a terminal screen, without drawing. The only window file that knows SwiftTerm.
///
/// The service answers the programs' queries, and whatever the engine tries to answer here while it reads the output
/// is lost on purpose. Only the mouse, which the person moves, turns into bytes for the program.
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
        var italic: Bool
        var underlined: Bool
        var struckThrough: Bool

        var isBlank: Bool { character == " " || width == 0 }
    }

    static let historyLines = 5000

    let grid: Grid
    private(set) var colors: TerminalColors
    private(set) var modes = ScreenModes()
    private let engine: SwiftTerm.Terminal
    /// The engine does not retain its delegate.
    private let outbox = Outbox()
    private var splitter = SequenceSplitter()
    private var textLimit = CellTextLimit()

    /// Takes what the engine sends only while a mouse event is being written.
    private final class Outbox: TerminalDelegate {
        var report: Data?

        func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) { report?.append(contentsOf: data) }
    }

    init(grid: Grid, palette: Palette) {
        self.grid = grid
        colors = TerminalColors(palette: palette)
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = Self.historyLines
        engine = SwiftTerm.Terminal(delegate: outbox, options: options)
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
                textLimit.pass(text, cellSize: { engine.cellSize }) { engine.feed(buffer: $0) }
            case .other(let sequence):
                engine.feed(buffer: sequence)
                textLimit.cursorMayHaveMoved()
                if sequence.elementsEqual([0x1B, UInt8(ascii: "c")]) { modes = ScreenModes() }
            case .csi(let sequence):
                engine.feed(buffer: sequence)
                textLimit.cursorMayHaveMoved()
                modes.observe(sequence)
            case .osc(let content, _):
                _ = colors.interpret(osc: content)
            }
        }
        modes.applicationArrows = engine.applicationCursor
        modes.bracketedPaste = engine.bracketedPasteMode
    }

    // MARK: Mouse

    enum MouseAction {
        case press, release, move
    }

    enum MouseButton {
        case left, middle, right, none
    }

    /// What the program gets for this event, in the encoding it chose. `nil` when it did not ask for events like this.
    /// `point` counts from the first cell, for the encoding that uses pixels.
    func mouseReport(
        _ action: MouseAction, _ button: MouseButton, at position: Position, point: CGPoint,
        shift: Bool, option: Bool, control: Bool
    ) -> Data? {
        let engineAction: TerminalMouseAction = switch action {
        case .press: .press
        case .release: .release
        case .move: .move
        }
        let engineButton: TerminalMouseButton = switch button {
        case .left: .left
        case .middle: .middle
        case .right: .right
        case .none: .none
        }
        outbox.report = Data()
        defer { outbox.report = nil }
        let wanted = engine.sendHostMouse(
            action: engineAction, button: engineButton,
            modifiers: (shift ? 1 : 0) | (option ? 2 : 0) | (control ? 4 : 0),
            col: position.column, row: position.row, pixelX: max(Int(point.x), 0), pixelY: max(Int(point.y), 0)
        )
        return wanted ? outbox.report : nil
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
            italic: style.contains(.italic),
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

    /// Whether it was the terminal that split the text between this row and the next, and not the program.
    private func continues(_ index: Int) -> Bool {
        func hasText(_ cell: CharData) -> Bool { cell.width == 0 || cell.getCharacter() != "\0" }
        guard let row = engine.getLine(row: index), let next = engine.getLine(row: index + 1), next.isWrapped else { return false }
        // The engine keeps the mark even when the program erases the text around it.
        return hasText(row[row.count - 1]) && hasText(next[0])
    }

    /// The text between two positions, both included. What the terminal split comes back whole.
    func text(from start: Position, to end: Position) -> String {
        var text = ""
        for index in start.row...max(start.row, end.row) {
            let cells = row(index)
            let first = index == start.row ? start.column : 0
            let last = index == end.row ? end.column : grid.columns - 1
            guard first <= last, first < cells.count else { continue }
            var fragment = String(cells[first...min(last, cells.count - 1)].filter { $0.width > 0 }.map(\.character))
            let continues = index < end.row && continues(index)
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

    /// How much text the cell that takes the next accent already has.
    var cellSize: Int {
        let (column, row) = getCursorLocation()
        guard let line = getLine(row: row) else { return 0 }
        return CellTextLimit.cellSize(
            cursor: column, columns: line.count, isSecondHalf: { line[$0].width == 0 },
            size: { getText(for: line[$0]).unicodeScalars.count },
            // SwiftTerm keeps this state in an internal field.
            pendingWrap: { Mirror(reflecting: buffer).descendant("pendingWrap") as? Bool ?? false }
        )
    }
}

private extension ColorValue {
    func blended(with other: ColorValue) -> ColorValue {
        func middle(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Int(a) + Int(b)) / 2) }
        return ColorValue(r: middle(r, other.r), g: middle(g, other.g), b: middle(b, other.b))
    }
}
