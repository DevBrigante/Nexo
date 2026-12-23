import AppKit
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

/// Some sandboxes refuse a PTY. GitHub Actions has them, so there the test is never skipped.
private let hasPTY: Bool = {
    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
    let master = posix_openpt(O_RDWR | O_NOCTTY)
    if master >= 0 { close(master) }
    return master >= 0
}()

/// A terminal surface on its own, without canvas or running service.
@MainActor
@Suite(.serialized)
struct TerminalSurfaceTests {
    private final class Input {
        var text = ""
    }

    /// Shows on the surface what a service sends.
    @MainActor
    private final class Window {
        let surface: TerminalSurface

        init(surface: TerminalSurface) { self.surface = surface }

        func receive(_ notice: ServiceNotice) {
            switch notice {
            case .snapshot(_, let bytes): surface.show(snapshot: bytes)
            case .output(_, let bytes): surface.show(output: bytes)
            case .event, .disconnected: break
            }
        }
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

    @Test(arguments: [false, true])
    func `pasted text carries no control besides tab and Return`(bracketed: Bool) {
        if bracketed { show("\u{1B}[?2004h") }
        func pasted(_ text: String) -> String {
            input.text = ""
            clipboard.text = text
            surface.paste(nil)
            return input.text
        }
        func expected(_ text: String) -> String { bracketed ? "\u{1B}[200~\(text)\u{1B}[201~" : text }

        for control in Array(UInt8(0)..<0x20) + [0x7F] where ![0x09, 0x0A, 0x0D].contains(control) {
            let text = "a\(UnicodeScalar(control))echo INTRUDER\tb\r\nc\n"
            #expect(pasted(text) == expected("aecho INTRUDER\tb\rc\r"), "\(control)")
        }
        // The invisible joiner of an emoji is text, not a control.
        #expect(pasted("ação 👩‍💻\u{9B}201~") == expected("ação 👩‍💻201~"))
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), .timeLimit(.minutes(1)))
    func `a hidden Ctrl+C in the pasted text does not run a command in a real shell`() async throws {
        var zsh = UserShell.fromAccount()
        zsh.path = "/bin/zsh"
        zsh.options = ["-f"]
        let core = ServiceCore(shell: { [zsh] in zsh })
        let (windowSide, serviceSide) = try TestService.pair()
        Task { await core.serve(serviceSide) }
        let id = TerminalID(), window = Window(surface: surface)
        let client = NexoClient(channel: windowSide) { await window.receive($0) }
        defer { client.close() }
        func text() -> String {
            (surface.accessibilityValue() as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        surface.onInput = { client.sendInput(id, $0) }
        _ = try await client.request(.open(id: id, folder: "/private/tmp", grid: Self.grid), as: TerminalState.self)
        _ = try await client.request(.attach(id), as: Done.self)
        client.sendInput(id, Data("PS1='rea''dy> '\n".utf8))
        try #require(await waitUntil { text().hasSuffix("ready>") && surface.screen.modes.bracketedPaste })

        // The quotes tell the echo of the paste from the output of the command.
        clipboard.text = "echo safe\u{03}echo INTRU''DER\n"
        surface.paste(nil)
        try #require(await waitUntil { text().contains("DER") })
        client.sendInput(id, Data([0x03]))
        try #require(await waitUntil { text().hasSuffix("ready>") })
        #expect(!text().contains("INTRUDER"))
        _ = try await client.request(.close(id, evenIfRunning: true), as: CloseResult.self)
    }

    // MARK: Copy

    private func copyRows(_ first: Int, _ last: Int) -> String? {
        surface.mouseDown(with: mouse(.leftMouseDown, row: first, column: 0))
        surface.mouseDragged(with: mouse(.leftMouseDragged, row: last, column: 61))
        surface.mouseUp(with: mouse(.leftMouseUp, row: last, column: 61))
        surface.copy(nil)
        return clipboard.text
    }

    @Test(arguments: [false, true])
    func `copying breaks the lines where the program broke them`(afterReopening: Bool) {
        let full = String(repeating: "=", count: 62), spaced = String(repeating: "x", count: 61) + " "
        let lines = [full, "abc", full + "wrapped", spaced + "after a space", full, "", "end"]
        let output = lines.joined(separator: "\r\n")
        if afterReopening { reopen(after: output) } else { show(output) }
        #expect(copyRows(0, 8) == lines.joined(separator: "\n"))
    }

    @Test(arguments: ["\u{1B}[H\u{1B}[2J", "\u{1B}[H"])
    func `a line written over a wrapped one is a line of its own`(restart: String) {
        let full = String(repeating: "=", count: 62)
        show(full + "old" + restart + full + "\r\nabc")
        #expect(copyRows(0, 1) == full + "\nabc")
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

    // MARK: Text without end in one cell

    private func fed(_ output: String, repeated times: Int = 1, after start: String = "") -> TerminalScreen {
        var screen = TerminalScreen(grid: Self.grid, palette: TerminalPalette.of(.light))
        screen.feed(Data(start.utf8))
        for _ in 0..<times { screen.feed(Data(output.utf8)) }
        return screen
    }

    private func longestCharacter(_ screen: TerminalScreen) -> Int {
        (0..<Self.grid.rows).flatMap(screen.row).map(\.character.unicodeScalars.count).max() ?? 0
    }

    @Test func `thousands of accents on one letter do not hold the window`() {
        let output = Data(("a" + String(repeating: "\u{301}", count: 65_000)).utf8)
        var screen = TerminalScreen(grid: Self.grid, palette: TerminalPalette.of(.light))
        let time = ContinuousClock().measure {
            for start in stride(from: 0, to: output.count, by: 64 << 10) {
                screen.feed(output[start..<min(start + 64 << 10, output.count)])
            }
            screen.feed(Data("\r\nok".utf8))
        }
        #expect(time < .seconds(1))
        #expect(String(screen.row(1).prefix(2).map(\.character)) == "ok")
        #expect(longestCharacter(screen) <= 64)
    }

    @Test(arguments: ["\u{301}", "\u{1100}"], ["", "\u{1B}[m", "b\u{08}", "\u{1B}[?47h\u{1B}[?47l"])
    func `the limit of a cell in the window cannot be worked around`(mark: String, wayBack: String) {
        let screen = fed(String(repeating: mark, count: 32) + wayBack, repeated: 2000, after: "a")
        #expect(longestCharacter(screen) <= 64)
    }

    @Test func `ordinary text with marks shows whole`() {
        func text(_ output: String) -> String {
            fed(output).row(0).filter { $0.width > 0 }.map { String($0.character) }.joined()
                .trimmingCharacters(in: .whitespaces)
        }
        #expect(text("e\u{1B}[1m\u{301}").unicodeScalars.elementsEqual("e\u{301}".unicodeScalars))
        for output in ["ac\u{327}a\u{303}o", "👩‍👩‍👦", String(repeating: "日本", count: 15) + "日"] {
            #expect(text(output).unicodeScalars.elementsEqual(output.unicodeScalars))
        }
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
