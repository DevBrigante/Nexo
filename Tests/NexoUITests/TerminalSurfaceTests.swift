import AppKit
import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

/// A terminal surface on its own, without canvas or running service.
@MainActor
@Suite(.serialized)
struct TerminalSurfaceTests {
    private final class Input {
        var text = ""
    }

    private static let grid = Grid(columns: 62, rows: 13)
    private let clipboard = FakeClipboard()
    private let input = Input()
    private let surface: TerminalSurface

    init() {
        Fonts.register()
        surface = TerminalSurface(grid: Self.grid, theme: .light, clipboard: clipboard)
        surface.frame = CGRect(x: 0, y: 0, width: 540, height: 282)
        surface.onInput = { [input] in input.text += String(decoding: $0, as: UTF8.self) }
    }

    private func show(_ output: String) { surface.show(output: Data(output.utf8)) }

    /// What the service hands to a window that opens after this output.
    private func reopen(after output: String) {
        let emulator = TerminalEmulator(grid: Self.grid, palette: TerminalPalette.of(.light)) { _ in }
        _ = emulator.feed(Data(output.utf8))
        surface.show(snapshot: emulator.snapshot())
    }

    private func screen() -> [[TerminalScreen.Cell]] { (0..<Self.grid.rows).map { surface.screen.row($0) } }

    /// At the middle of a cell, counting from zero.
    private func mouse(
        _ kind: NSEvent.EventType, row: Int, column: Int, _ modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent {
        let x = Metrics.Terminal.margin + (CGFloat(column) + 0.5) * TerminalSurface.cellWidth
        let y = Metrics.Terminal.margin + (CGFloat(row) + 0.5) * Metrics.Terminal.lineHeight
        return NSEvent.mouseEvent(
            with: kind, location: surface.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    // MARK: Paste and keyboard after reopening

    @Test func `pasting after reopening still does not run the lines`() {
        clipboard.text = "echo a\necho b\n"
        reopen(after: "\u{1B}[?2004h% ")
        surface.paste(nil)
        #expect(input.text == "\u{1B}[200~echo a\recho b\r\u{1B}[201~")

        input.text = ""
        reopen(after: "\u{1B}[?2004h% \u{1B}[?2004l")
        surface.paste(nil)
        #expect(input.text == "echo a\recho b\r")
    }

    @Test(arguments: [("\u{1B}[?1h", "\u{1B}OA"), ("\u{1B}[?1h\u{1B}[?1l", "\u{1B}[A"), ("\u{1B}[?1h\u{1B}[!p", "\u{1B}[A")])
    func `the arrows keep the mode the program chose, live and after reopening`(output: String, expected: String) throws {
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0, windowNumber: 0,
            context: nil, characters: up, charactersIgnoringModifiers: up, isARepeat: false, keyCode: 126
        ))
        show(output)
        surface.keyDown(with: key)
        reopen(after: output)
        surface.keyDown(with: key)
        #expect(input.text == expected + expected)
    }

    // MARK: Style

    @Test func `the screen after a snapshot is the same, cell by cell`() {
        let lines = (1...30).map { "line-\($0)\r\n" }.joined()
        let output = lines + String(repeating: "=", count: 62) + "\r\n\u{1B}[42m OK \u{1B}[0m \u{1B}[3mtest"
        show(output)
        let live = screen()
        reopen(after: output)
        #expect(screen() == live)
        #expect(live.last?.filter { $0.background != nil }.count == 4)
    }

    @Test(arguments: ["", "1;"])
    func `italic text leans to the right on the screen`(bold: String) throws {
        /// How far right the top of a bar is from its bottom, in points.
        func lean(_ style: String) throws -> CGFloat {
            show("\u{1B}[H\u{1B}[2J\u{1B}[\(style)m|\u{1B}[m\u{1B}[5;1H")
            let image = try #require(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / surface.bounds.width
            let columns = Int(5 * scale)..<Int(30 * scale), rows = Int(10 * scale)..<Int(40 * scale)
            let ink = rows.compactMap { y in
                columns.first { (image.colorAt(x: $0, y: y)?.brightnessComponent ?? 1) < 0.7 }
            }
            return CGFloat(try #require(ink.first) - #require(ink.last)) / scale
        }
        // The ends of the bar are blurred, which may cost a point.
        #expect(try abs(lean(bold + "23")) <= 1)
        #expect(try lean(bold + "3") >= 2)
        #expect(surface.screen.row(0).prefix(2).map(\.italic) == [true, false])
    }

    // MARK: Mouse

    @Test(arguments: [false, true])
    func `clicks and drags go to the program that asked for the mouse`(afterReopening: Bool) {
        let modes = "\u{1B}[?1002h\u{1B}[?1006h"
        if afterReopening { reopen(after: modes) } else { show(modes) }
        surface.mouseDown(with: mouse(.leftMouseDown, row: 1, column: 2))
        // Moving inside the same cell is not news.
        surface.mouseDragged(with: mouse(.leftMouseDragged, row: 1, column: 2))
        surface.mouseDragged(with: mouse(.leftMouseDragged, row: 3, column: 4, .control))
        surface.mouseUp(with: mouse(.leftMouseUp, row: 3, column: 4))
        surface.rightMouseDown(with: mouse(.rightMouseDown, row: 0, column: 0))
        surface.rightMouseUp(with: mouse(.rightMouseUp, row: 0, column: 0))
        #expect(input.text == "\u{1B}[<0;3;2M\u{1B}[<48;5;4M\u{1B}[<0;5;4m\u{1B}[<2;1;1M\u{1B}[<2;1;1m")
    }

    @Test func `each mode gets only what it asked for`() {
        func gesture() -> String {
            input.text = ""
            surface.mouseMoved(with: mouse(.mouseMoved, row: 5, column: 5))
            surface.mouseDown(with: mouse(.leftMouseDown, row: 0, column: 0))
            surface.mouseDragged(with: mouse(.leftMouseDragged, row: 0, column: 1))
            surface.mouseUp(with: mouse(.leftMouseUp, row: 0, column: 1))
            return input.text
        }
        #expect(gesture() == "")
        show("\u{1B}[?1000h")
        #expect(gesture() == "\u{1B}[M !!\u{1B}[M#\"!")
        show("\u{1B}[?1006h\u{1B}[?1003h")
        #expect(gesture() == "\u{1B}[<35;6;6M\u{1B}[<0;1;1M\u{1B}[<32;2;1M\u{1B}[<0;2;1m")
        show("\u{1B}[?1003l")
        #expect(gesture() == "")
    }

    @Test func `with Shift the mouse selects even when the program asked for it`() {
        show("\u{1B}[?1000h\u{1B}[?1006hcopy this")
        surface.mouseDown(with: mouse(.leftMouseDown, row: 0, column: 0, .shift))
        surface.mouseDragged(with: mouse(.leftMouseDragged, row: 0, column: 3, .shift))
        surface.mouseUp(with: mouse(.leftMouseUp, row: 0, column: 3, .shift))
        surface.copy(nil)
        #expect(clipboard.text == "copy")
        #expect(input.text.isEmpty)
    }
}
