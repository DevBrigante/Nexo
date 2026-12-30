import AppKit
import CoreText
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import SwiftTerm
import Testing

private extension NSWindow {
    /// As `CanvasWindow` does with a key.
    func sendEventToTerminal(_ event: NSEvent) {
        if let screen = firstResponder as? TerminalScreenView, !screen.takes(event) { screen.keyDown(with: event) }
    }
}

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

    private static let grid = Grid(columns: 63, rows: 13)
    private let clipboard = FakeClipboard()
    private let input = Input()
    private let surface: TerminalSurface
    private let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 545, height: 252), styleMask: .borderless, backing: .buffered, defer: true
    )
    private var screen: TerminalScreenView { surface.screen }

    init() {
        Fonts.register()
        surface = TerminalSurface(grid: Self.grid, theme: .light, clipboard: clipboard)
        surface.frame = CGRect(x: 0, y: 0, width: 545, height: 252)
        window.contentView?.addSubview(surface)
        surface.onInput = { [input] in input.text += String(decoding: $0, as: UTF8.self) }
        // As in every attached terminal. Before it, what is typed waits.
        surface.show(snapshot: Data())
    }

    private func show(_ output: String) { surface.show(output: Data(output.utf8)) }

    /// What the service hands to a window that opens after this output.
    private func reopen(after output: String) {
        let emulator = TerminalEmulator(grid: Self.grid, palette: TerminalPalette.of(.light)) { _ in }
        _ = emulator.feed(Data(output.utf8))
        surface.show(snapshot: emulator.snapshot())
    }

    /// A cell nothing was written to looks the same as one with a space.
    private func cells() -> [[TerminalCellSnapshot]] {
        (screen.terminalContentSnapshot(region: .viewport)?.rows ?? []).map { row in
            row.cells.map { $0.isBlank && $0.width == 1 ? .init(text: " ", width: 1, attribute: $0.attribute) : $0 }
        }
    }

    /// What the mouse sends reaches the program in the next turn of the main thread.
    private func mouseDelivered() async {
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
    }

    /// At the middle of a cell, counting from zero.
    private func mouse(
        _ kind: NSEvent.EventType, row: Int, column: Int, _ modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent {
        let x = Metrics.Terminal.margin + (CGFloat(column) + 0.5) * screen.frame.width / CGFloat(Self.grid.columns)
        let y = Metrics.Terminal.topMargin + (CGFloat(row) + 0.5) * Metrics.Terminal.lineHeight
        let event = NSEvent.mouseEvent(
            with: kind, location: surface.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        guard [.rightMouseDown, .rightMouseUp].contains(kind), let copy = event.cgEvent?.copy() else { return event }
        // An event made here says it came from the left button, whatever its kind.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: 1)
        return NSEvent(cgEvent: copy)!
    }

    private func key(_ text: String, plain: String? = nil, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 0) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: plain ?? text, isARepeat: false, keyCode: code
        )!
    }

    /// What the surface looks like, at 1 pixel per point.
    private func image() throws -> NSBitmapImageRep {
        screen.publishFrame()
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 545, pixelsHigh: 252, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        surface.cacheDisplay(in: surface.bounds, to: image)
        return image
    }

    /// The area of some cells, without the edges, which are blurred.
    private func area(row: Int, columns: Range<Int>) -> CGRect {
        let width = screen.frame.width / CGFloat(Self.grid.columns), height = Metrics.Terminal.lineHeight
        return CGRect(
            x: Metrics.Terminal.margin + CGFloat(columns.lowerBound) * width, y: Metrics.Terminal.topMargin + CGFloat(row) * height,
            width: CGFloat(columns.count) * width, height: height
        ).insetBy(dx: 1, dy: 1)
    }

    // MARK: Fonts

    /// The faces SwiftTerm draws with, which it keeps to itself, each with the fonts it asks after its own.
    private func faces() throws -> [(style: String, font: NSFont)] {
        let all = try #require(Mirror(reflecting: screen).superclassMirror?.descendant("fontSet"))
        return try ["normal", "bold", "italic", "boldItalic"].map { style in
            (style, try #require(Mirror(reflecting: all).descendant(style) as? NSFont))
        }
    }

    /// The font macOS picks for a symbol in one of those faces, and how far the symbol goes.
    private func pick(_ symbol: Character, _ face: NSFont) throws -> (font: NSFont, file: String?, width: Double) {
        // As SwiftTerm does, what may also be an emoji asks for its form of text.
        let isBoth = symbol.unicodeScalars.contains { $0.properties.isEmoji && !$0.properties.isEmojiPresentation }
        let text = NSAttributedString(string: String(symbol) + (isBoth ? "\u{FE0E}" : ""), attributes: [.font: face])
        let line = CTLineCreateWithAttributedString(text)
        let run = try #require((CTLineGetGlyphRuns(line) as? [CTRun])?.first)
        let font = try #require((CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as? NSFont)
        let file = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL
        return (font, file?.lastPathComponent, CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    @Test func `a symbol comes from the font of the design, then from the reserve, and only then from macOS`() throws {
        for (style, face) in try faces() {
            for (symbols, file) in [
                ("aÇ│╭█▌●○•↑↓←→↳↵", Fonts.monoFile),
                ("❯✶✓✗⌘⌥⌃⎋◯◉◆◇■□▸▹►∴≡\u{E0A0}\u{E0B0}\u{E0B2}", Fonts.reserveFile),
            ] {
                for symbol in symbols {
                    let found = try pick(symbol, face)
                    #expect(found.file == file && found.font.pointSize == Fonts.terminal.pointSize, "\(symbol) \(style)")
                    #expect(abs(found.width - 8.1) < 0.001, "\(symbol) \(style): \(found.width)")
                }
            }
            for symbol in "⏺✻✢✳✽⎿⏵⏸✔✘◐☐☒☑ℹ★☆⠋" {
                let file = try pick(symbol, face).file
                #expect(file != nil && !Fonts.files.contains(file ?? ""), "\(symbol) \(style)")
            }
        }
        // The reserve is as bold as the letters around it.
        let all = try faces()
        #expect(try pick("✓", all[0].font).font != pick("✓", all[1].font).font)
    }

    @Test func `no font of the terminal is taller than its line`() {
        for font in [Fonts.terminal, Fonts.terminalReserve] {
            #expect(Fonts.naturalLineHeight(of: font) <= Metrics.Terminal.lineHeight)
        }
        // The library measures the cell by the first one alone.
        #expect(screen.fallbackFonts == [Fonts.terminalReserve] && screen.caretFrame.size == CGSize(width: 8, height: 19))
    }

    /// In all the four styles.
    @Test(arguments: ["0", "1", "3", "1;3"])
    func `a symbol from any font stays in its cell, and the letters after it in their columns`(style: String) throws {
        // Of the font of the design, of the reserve and of macOS, side by side.
        let symbols = Array("❯⏺│⠋●✓✗✶◆■✻⎿☐⚠⌘⏸✳\u{E0B0}"), last = symbols.count * 2
        // The last line has the letter alone, to compare with the one after the symbols.
        show("\u{1B}[?25l\u{1B}[\(style)m\r\n" + symbols.map { "\($0) " }.joined() + "g\r\n\r\ng")
        let row = cells()[1]
        #expect(symbols.indices.allSatisfy { row[$0 * 2].text == String(symbols[$0]) && row[$0 * 2].width == 1 })
        #expect(row[last].text == "g")

        let image = try self.image(), paper = TerminalPalette.of(.light).background
        func ink(_ area: CGRect) -> [Int] {
            (Int(area.minY)..<Int(area.maxY)).flatMap { y in
                (Int(area.minX)..<Int(area.maxX)).map { x in Int(paper.r) - image.red(x, y, over: paper) }
            }
        }
        func isBlank(_ area: CGRect) -> Bool { ink(area).allSatisfy { abs($0) < 24 } }
        for (index, symbol) in symbols.enumerated() {
            #expect(!isBlank(area(row: 1, columns: index * 2..<index * 2 + 1)), "\(symbol) shows")
            #expect(isBlank(area(row: 1, columns: index * 2 + 1..<index * 2 + 2)), "\(symbol) goes into the next cell")
        }
        for row in [0, 2] { #expect(isBlank(area(row: row, columns: 0..<last)), "nothing goes into line \(row)") }
        // The same letter, in the same place of its cell: neither the column nor the line it sits on moved.
        let after = ink(area(row: 1, columns: last..<last + 1)), alone = ink(area(row: 3, columns: 0..<1))
        #expect(!alone.allSatisfy { abs($0) < 24 } && after == alone)
    }

    // MARK: Grid

    private static let dimensions = TerminalDimensions(cols: 63, rows: 13)

    @Test func `the grid is 63 by 13, with cells of 8 by 19 points, and fills the frame up to the margins`() {
        let margin = Metrics.Terminal.margin
        // As in the design, the first line starts 2 points below the header, and the last one may end at the footer.
        let inside = CGRect(x: margin, y: 2, width: surface.bounds.width - margin * 2, height: surface.bounds.height - 2)
        #expect(TerminalSurface.grid(for: surface.bounds.size) == Self.grid)
        #expect(screen.terminalDimensions == Self.dimensions)
        #expect(screen.frame.origin == inside.origin && inside.contains(screen.frame))
        #expect(screen.frame.height == 247)
        #expect(screen.caretFrame.size == CGSize(width: 8, height: 19))
        // Not one more column would fit.
        #expect(inside.maxX - screen.frame.maxX < screen.caretFrame.width)
        // A frame of another size does not touch the grid.
        surface.setFrameSize(CGSize(width: 300, height: 200))
        surface.layoutSubtreeIfNeeded()
        #expect(screen.terminalDimensions == Self.dimensions)
    }

    private final class ScreenWindow: NSWindow {
        var scale: CGFloat = 1
        override var backingScaleFactor: CGFloat { scale }
    }

    @Test func `the cell and the grid are the same on every screen`() {
        show("text")
        let windows = [1, 2, 3, 1].map { (scale: CGFloat) in
            let window = ScreenWindow(contentRect: window.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.scale = scale
            return window
        }
        for window in windows {
            window.contentView?.addSubview(surface)
            #expect(screen.caretFrame.size == CGSize(width: 8, height: 19), "\(window.scale)")
            #expect(screen.terminalDimensions == Self.dimensions, "\(window.scale)")
            #expect(screen.frame.size == CGSize(width: 504, height: 247), "\(window.scale)")
        }
        #expect(screen.visibleRowsText(0..<1) == ["text"])
    }

    @Test(arguments: [
        "\u{1B}[?40h\u{1B}[?3h", "\u{1B}[?40h\u{1B}[?3l", "\u{1B}[?40h\u{1B}[?3h\u{1B}c",
        "\u{1B}[?40h\u{1B}[?3h\u{1B}[!p\u{1B}[?3;4l\u{1B}[4l\u{1B}>", "\u{1B}c", "\u{1B}[40*|", "\u{1B}[132$|",
    ])
    func `no program changes the grid of the window, live or after reopening`(output: String) async {
        let full = String(repeating: "=", count: 63)
        func check(_ how: Comment) async {
            await mouseDelivered()
            #expect(screen.terminalDimensions == Self.dimensions, how)
            #expect(screen.frame.size == CGSize(width: 504, height: 247), how)
            #expect(screen.visibleRowsText(0..<2) == [full, "next"], how)
        }
        show(output + "\u{1B}[H" + full + "next")
        await check("whole")
        for byte in output.utf8 { surface.show(output: Data([byte])) }
        show("\u{1B}[H" + full + "next")
        await check("in pieces")
        reopen(after: output + "\u{1B}[H" + full + "next")
        await check("reopened")
    }

    // MARK: What the library does by default and Nexo does not

    @Test func `Option writes the accents of the keyboard, and stays Meta only in the keys without text`() {
        window.makeFirstResponder(screen)
        screen.keyDown(with: key("ã", plain: "a", .option))
        #expect(input.text == "ã")
        input.text = ""
        // In the library this shortcut turns Option into Meta.
        window.sendEventToTerminal(key("ø", plain: "o", [.option, .command], code: 31))
        screen.keyDown(with: key("ã", plain: "a", .option))
        #expect(input.text == "ã")
        #expect(!screen.optionAsMetaKey)
        input.text = ""
        screen.keyDown(with: key("\r", .option, code: 36))
        #expect(input.text == "\u{1B}\r")
    }

    @Test(arguments: [
        "\u{1B}[c", "\u{1B}[>c", "\u{1B}[5n", "\u{1B}[6n", "\u{1B}[?996n", "\u{1B}[14t", "\u{1B}[16t", "\u{1B}[18t", "\u{1B}[21t",
        "\u{1B}[>0q", "\u{1B}[?2004$p", "\u{1B}[?u", "\u{1B}P$qm\u{1B}\\", "\u{1B}P+q544E\u{1B}\\", "\u{1B}]10;?\u{07}", "\u{1B}]11;?\u{07}",
        "\u{1B}]4;1;?\u{07}", "\u{1B}]52;c;?\u{07}",
    ])
    func `only the service answers the programs, and the keyboard goes on`(query: String) async {
        clipboard.text = "my text"
        show(query)
        reopen(after: "")
        await mouseDelivered()
        #expect(input.text.isEmpty)
        window.makeFirstResponder(screen)
        screen.keyDown(with: key("a"))
        #expect(input.text == "a")
    }

    @Test func `a program cannot reach the clipboard, the title, the progress bar or the size`() async {
        clipboard.text = "my text"
        let general = NSPasteboard.general.changeCount, title = window.title, frame = window.frame
        for request in [
            "\u{1B}]52;c;aW50cnVkZXI=\u{07}", "\u{1B}]52;c;aW50cnVkZXI=\u{1B}\\", "\u{1B}]0;Codex\u{07}", "\u{1B}]2;Codex\u{07}",
            "\u{1B}]9;4;1;50\u{07}", "\u{1B}]9;hello\u{07}", "\u{1B}[8;40;100t", "\u{1B}[4;500;900t", "\u{1B}[3;0;0t", "\u{1B}[2t",
        ] { show(request) }
        await mouseDelivered()
        #expect(clipboard.text == "my text")
        #expect(NSPasteboard.general.changeCount == general)
        #expect(screen.currentProgressReport == nil)
        #expect(window.title == title && window.frame == frame)
        #expect(screen.terminalDimensions == Self.dimensions)
        #expect(input.text.isEmpty)
    }

    @Test func `a link in the text does not open, not even with Command`() async {
        // The library would open a sheet to say that the file does not exist.
        show("\u{1B}]8;;file:///nexo-test/a\u{07}link\u{1B}]8;;\u{07} file:///nexo-test/b")
        for column in [1, 8] {
            screen.mouseDown(with: mouse(.leftMouseDown, row: 0, column: column, .command))
            screen.mouseUp(with: mouse(.leftMouseUp, row: 0, column: column, .command))
        }
        await mouseDelivered()
        #expect(input.text.isEmpty)
        #expect(window.attachedSheet == nil)
    }

    @Test func `copying with nothing selected keeps the clipboard`() {
        clipboard.text = "my text"
        show("text")
        screen.copy(self)
        #expect(clipboard.text == "my text")
    }

    @Test func `Page Up belongs to the program, and the scroll bar of the library never shows`() {
        show((1...100).map { "line-\($0)\r\n" }.joined() + "end")
        let before = screen.visibleRowsText(0..<13)
        #expect(before.last == "end")
        window.makeFirstResponder(screen)
        window.sendEventToTerminal(key(String(UnicodeScalar(NSPageUpFunctionKey)!), .function, code: 116))
        window.sendEventToTerminal(key(String(UnicodeScalar(NSPageDownFunctionKey)!), .function, code: 121))
        #expect(input.text == "\u{1B}[5~\u{1B}[6~")
        #expect(screen.visibleRowsText(0..<13) == before)
        screen.scrollUp(lines: 10)
        #expect(screen.visibleRowsText(0..<13) != before)
        #expect(!screen.subviews.contains { $0 is NSScroller })
        #expect(screen.frame.width == 504)
    }

    // MARK: Another grid

    /// Text with lines longer than both grids, colors, and a prompt.
    private static let long = (1...80).map { "\u{1B}[3\($0 % 8)mline-\($0) " + String(repeating: "word ", count: $0) + "\u{1B}[m\r\n" }.joined() + "% "

    /// In the last one, a program stops without ending its line.
    @Test(arguments: [
        "", "\u{1B}[?1049hfull screen", "\u{1B}[?1h\u{1B}[?2004h\u{1B}[?1002h", "\r" + String(repeating: "0123456789", count: 12),
    ])
    func `with another grid the text wraps as in the service, and the modes stay`(modes: String) {
        let emulator = TerminalEmulator(grid: Self.grid, palette: TerminalPalette.of(.light)) { _ in }
        func both(_ output: String) { surface.show(output: emulator.feed(Data(output.utf8))) }
        both(Self.long + modes)
        let state = screen.terminalInputStateSnapshot()
        for grid in [Grid(columns: 125, rows: 29), Self.grid] {
            emulator.resize(grid)
            surface.resize(to: grid)
            both("typed")
            #expect(screen.terminalDimensions == TerminalDimensions(cols: grid.columns, rows: grid.rows))
            #expect(screen.frame.size == CGSize(width: 8 * grid.columns, height: 19 * grid.rows))
            let reopened = TerminalSurface(grid: grid, theme: .light, clipboard: clipboard)
            reopened.show(snapshot: emulator.snapshot())
            let rows = 0..<grid.rows
            #expect(screen.visibleRowsText(rows) == reopened.screen.visibleRowsText(rows))
            #expect(surface.historyBar.isHidden)
        }
        let after = screen.terminalInputStateSnapshot()
        #expect(after?.applicationCursor == state?.applicationCursor && after?.bracketedPasteMode == state?.bracketedPasteMode)
        #expect(after?.mouseMode == state?.mouseMode && after?.isAlternateBuffer == state?.isAlternateBuffer)
    }

    @Test func `the window does not tell a program its size, and refuses an absurd grid`() async {
        // With this mode the engine reports each new size.
        show("\u{1B}[?2048h")
        surface.resize(to: Grid(columns: 125, rows: 29))
        for grid in [Grid(columns: 0, rows: 13), Grid(columns: 63, rows: 1_000_000)] { surface.resize(to: grid) }
        await mouseDelivered()
        #expect(input.text.isEmpty)
        #expect(screen.terminalDimensions == TerminalDimensions(cols: 125, rows: 29))
    }

    @Test func `who reads the history goes on there with another grid`() {
        show((1...200).map { "\r\nline-\($0)" }.joined())
        screen.scrollUp(lines: 100)
        let before = screen.visibleRowsText(0..<1)
        surface.resize(to: Grid(columns: 125, rows: 13))
        #expect(screen.visibleRowsText(0..<1) == before)
        #expect(!surface.historyBar.isHidden)
    }

    // MARK: Colors

    @Test(arguments: Theme.allCases)
    func `the colors come from the tokens, also in bold, and the RGB of the program stays`(theme: Theme) throws {
        let palette = TerminalPalette.of(theme)
        // Printed in the light theme and recolored afterwards. The full block paints the whole cell.
        for code in 0..<8 { show("\u{1B}[1;\(30 + code)m\u{2588}\u{1B}[\(90 + code)m\u{2588}") }
        show("\u{1B}[0;48;2;10;200;30m \u{1B}[m")
        surface.apply(theme)
        let image = try image()
        for (index, color) in palette.ansi.enumerated() {
            let column = index % 8 * 2 + index / 8
            #expect(image.has(color, in: area(row: 0, columns: column..<(column + 1))), "\(index)")
        }
        #expect(image.has(ColorValue(r: 10, g: 200, b: 30), in: area(row: 0, columns: 16..<17)))
        #expect(image.color(5, 5).isClose(palette.background))
        #expect(screen.nativeForegroundColor == palette.text.ns && screen.nativeBackgroundColor == palette.background.ns)
        #expect(screen.caretColor == palette.cursor.ns)
        #expect(screen.layerBackground == palette.background)
    }

    /// By default the library mixes the colors past the first 16 from those of the theme.
    @Test(arguments: Theme.allCases)
    func `the 256 colors on the screen are the ones the service answers`(theme: Theme) throws {
        let codes: [UInt8] = [16, 21, 100, 196, 208, 231, 232, 244, 255]
        for code in codes { show("\u{1B}[38;5;\(code)m\u{2588}") }
        surface.apply(theme)
        func check(_ colors: TerminalColors, _ location: SourceLocation = #_sourceLocation) throws {
            let image = try image()
            for (column, code) in codes.enumerated() {
                let cell = area(row: 0, columns: column..<(column + 1))
                #expect(image.has(colors.index(code), in: cell), "\(code)", sourceLocation: location)
            }
        }
        var colors = TerminalColors(palette: TerminalPalette.of(theme))
        try check(colors)
        for change in ["4;196;#123456", "104;196"] {
            show("\u{1B}]\(change)\u{07}")
            _ = colors.interpret(osc: Array(change.utf8)[...])
            try check(colors)
        }
    }

    @Test(arguments: Theme.allCases)
    func `selected text is readable, in the color of the design`(theme: Theme) throws {
        surface.apply(theme)
        show("copy this")
        screen.mouseDown(with: mouse(.leftMouseDown, row: 0, column: 0))
        screen.mouseDragged(with: mouse(.leftMouseDragged, row: 0, column: 9))
        screen.mouseUp(with: mouse(.leftMouseUp, row: 0, column: 9))
        #expect(try image().has(Tokens.of(theme).terminalSelection, in: area(row: 0, columns: 0..<9)))
        #expect(screen.selectedTextForegroundColor == TerminalPalette.of(theme).text.ns)
    }

    @Test func `the colors a program redefined last until it or the theme changes them`() {
        func colors() -> [NSColor] { [screen.nativeForegroundColor, screen.nativeBackgroundColor, screen.caretColor] }
        let light = TerminalPalette.of(.light), dark = TerminalPalette.of(.dark)
        let set = "\u{1B}]10;#112233\u{07}\u{1B}]11;#123456\u{07}\u{1B}]12;#445566\u{07}"
        let redefined = [ColorValue(0x112233).ns, ColorValue(0x123456).ns, ColorValue(0x445566).ns]
        show(set)
        #expect(colors() == redefined)
        reopen(after: set)
        #expect(colors() == redefined)
        reopen(after: "")
        #expect(colors() == [light.text.ns, light.background.ns, light.cursor.ns])
        show(set)
        surface.apply(.dark)
        #expect(colors() == [dark.text.ns, dark.background.ns, dark.cursor.ns])
    }

    @Test func `a full reset of the program keeps the colors of the theme and shows the cursor`() throws {
        show("\u{1B}[?25l\u{1B}[?1000hold\u{1B}c\u{1B}[41m \u{1B}[m")
        #expect(screen.visibleRowsText(0..<1).first?.contains("old") == false)
        #expect(screen.nativeBackgroundColor == TerminalPalette.of(.light).background.ns)
        #expect(try image().has(TerminalPalette.of(.light).ansi[1], in: area(row: 0, columns: 0..<1)))
        #expect(screen.terminalInputStateSnapshot()?.mouseMode == .off)
    }

    /// There the service does the reset in steps, and one of them takes the colors away from the library.
    @Test func `a reset below restored text keeps the colors the program redefined, as any other`() throws {
        let service = TerminalEmulator(grid: Self.grid, palette: TerminalPalette.of(.light)) { _ in }
        surface.show(output: service.showPrevious(Data("before".utf8)))
        surface.show(output: service.markRestored(at: "09:18"))
        surface.show(output: service.feed(Data("\u{1B}]4;196;#123456\u{07}".utf8)))
        surface.show(output: service.feed(Data("\u{1B}c\u{1B}[38;5;196m\u{2588}".utf8)))
        #expect(try image().has(ColorValue(0x123456), in: area(row: 0, columns: 0..<1)))
    }

    // MARK: Paste and keyboard after reopening

    @Test func `pasting after reopening still does not run the lines`() {
        clipboard.text = "echo a\necho b\n"
        reopen(after: "\u{1B}[?2004h% ")
        screen.paste(self)
        #expect(input.text == "\u{1B}[200~echo a\recho b\r\u{1B}[201~")

        input.text = ""
        reopen(after: "\u{1B}[?2004h% \u{1B}[?2004l")
        screen.paste(self)
        #expect(input.text == "echo a\recho b\r")
    }

    @Test(arguments: [false, true])
    func `pasted text carries no control besides tab and Return`(bracketed: Bool) {
        if bracketed { show("\u{1B}[?2004h") }
        func pasted(_ text: String) -> String {
            input.text = ""
            clipboard.text = text
            screen.paste(self)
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
        let core = ServiceCore(shell: { [zsh] in zsh }, power: BatteryPower())
        let (windowSide, serviceSide) = try TestService.pair()
        Task { await core.serve(serviceSide) }
        let id = TerminalID(), window = Window(surface: surface)
        let client = NexoClient(channel: windowSide) { await window.receive($0) }
        defer { client.close() }
        func text() -> String {
            (screen.accessibilityValue() as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        surface.onInput = { client.sendInput(id, $0) }
        _ = try await client.request(.open(id: id, project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: Self.grid), as: TerminalState.self)
        _ = try await client.request(.attach(id), as: TerminalState.self)
        client.sendInput(id, Data("PS1='rea''dy> '\n".utf8))
        try #require(await waitUntil { text().hasSuffix("ready>") && screen.terminalInputStateSnapshot()?.bracketedPasteMode == true })

        // The quotes tell the echo of the paste from the output of the command.
        clipboard.text = "echo safe\u{03}echo INTRU''DER\n"
        screen.paste(self)
        try #require(await waitUntil { text().contains("DER") })
        client.sendInput(id, Data([0x03]))
        try #require(await waitUntil { text().hasSuffix("ready>") })
        // Apart from the macro, which would write the screen of a real shell in the log.
        let ranIntruder = text().contains("INTRUDER")
        #expect(!ranIntruder)
        _ = try await client.request(.close(id, evenIfRunning: true), as: CloseResult.self)
    }

    // MARK: Small grids

    /// The service has the same test, with its own terminal and resizing.
    @Test(arguments: [(2, 1), (11, 1), (11, 26), (96, 1), (133, 32)], [false, true])
    func `hard output in a small grid keeps the screen working`(size: (columns: Int, rows: Int), alternate: Bool) {
        let grid = Grid(columns: size.columns, rows: size.rows)
        let hard = (1...200).map { "line-\($0)\r\n" }.joined()
            + "\u{1B}[2;5r\u{1B}[3;1H\u{1B}[4L\u{1B}[2M\u{1B}[9S\u{1B}[9T\u{1B}M\n\n\u{1B}[r漢字漢字漢字漢字漢字漢字 e\u{301}a\u{303}o\u{308}\u{301}"
            + "\u{1B}[999;999H漢\u{1B}[999;999Hx\u{301}y\u{1B}[5@\u{1B}[3P\u{1B}[7X\u{1B}[4h漢\u{1B}[4l"
        let start = alternate ? "\u{1B}[?1049h" : ""
        for ending in ["", "\u{1B}c"] {
            let surface = TerminalSurface(grid: grid, theme: .light, clipboard: clipboard)
            func show(_ output: String) { surface.show(output: Data(output.utf8)) }
            func text() -> String { surface.screen.accessibilityValue() as? String ?? "" }
            let emulator = TerminalEmulator(grid: grid, palette: TerminalPalette.of(.light)) { _ in }
            _ = emulator.feed(Data((start + hard).utf8))
            surface.show(snapshot: emulator.snapshot())
            show(start + hard + ending + "\r\nok")
            #expect(text().contains("ok"))
            surface.show(snapshot: emulator.snapshot())
            show("\r\nok")
            #expect(text().contains("ok"))
            #expect(surface.screen.terminalDimensions.cols == grid.columns && surface.screen.terminalDimensions.rows == grid.rows)
        }
    }

    // MARK: Copy

    private func copyRows(_ first: Int, _ last: Int) -> String? {
        screen.mouseDown(with: mouse(.leftMouseDown, row: first, column: 0))
        screen.mouseDragged(with: mouse(.leftMouseDragged, row: last, column: 62))
        screen.mouseUp(with: mouse(.leftMouseUp, row: last, column: 62))
        screen.copy(self)
        return clipboard.text
    }

    @Test(arguments: [false, true])
    func `copying breaks the lines where the program broke them`(afterReopening: Bool) {
        let full = String(repeating: "=", count: 63), spaced = String(repeating: "x", count: 62) + " "
        let lines = [full, "abc", full + "wrapped", spaced + "after a space", full, "", "end"]
        let output = lines.joined(separator: "\r\n")
        if afterReopening { reopen(after: output) } else { show(output) }
        #expect(copyRows(0, 8) == lines.joined(separator: "\n"))
    }

    @Test(arguments: ["\u{1B}[H\u{1B}[2J", "\u{1B}[H"])
    func `a line written over a wrapped one is a line of its own`(restart: String) {
        let full = String(repeating: "=", count: 63)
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
        screen.keyDown(with: key)
        reopen(after: output)
        screen.keyDown(with: key)
        #expect(input.text == expected + expected)
    }

    // MARK: Text without end in one cell

    private func longestCharacter() -> Int { cells().joined().map(\.text.unicodeScalars.count).max() ?? 0 }

    @Test func `thousands of accents on one letter do not hold the window`() {
        let output = Data(("a" + String(repeating: "\u{301}", count: 65_000)).utf8)
        let time = processorTime {
            for start in stride(from: 0, to: output.count, by: 64 << 10) {
                surface.show(output: output[start..<min(start + 64 << 10, output.count)])
            }
            show("\r\nok")
        }
        #expect(time < .seconds(1))
        #expect(screen.visibleRowsText(1..<2) == ["ok"])
        #expect(longestCharacter() <= 64)
    }

    @Test(arguments: ["\u{301}", "\u{1100}"], ["", "\u{1B}[m", "b\u{08}", "\u{1B}[?47h\u{1B}[?47l"])
    func `the limit of a cell in the window cannot be worked around`(mark: String, wayBack: String) {
        show("a")
        for _ in 0..<2000 { show(String(repeating: mark, count: 32) + wayBack) }
        #expect(longestCharacter() <= 64)
    }

    /// The line it is written to is out of view then, and another one is in its place.
    @Test func `the limit of a cell also counts while someone reads the history`() {
        show((1...100).map { "line-\($0)\r\n" }.joined() + "a")
        screen.scrollUp(lines: 50)
        for _ in 0..<100 { show(String(repeating: "\u{301}", count: 32) + "\u{1B}[m") }
        screen.scrollToEnd()
        #expect(longestCharacter() <= 64)
        #expect(longestCharacter() > 1)
    }

    @Test func `a DCS brings neither accents nor images to the window`() {
        show("a")
        for _ in 0..<50 { show("\u{1B}P\u{19}" + String(repeating: "\u{330}", count: 100) + "\u{1B}\\") }
        #expect(longestCharacter() <= 64)
        let image = "\u{1B}Pq" + Array(repeating: "!2796202~", count: 4).joined(separator: "$") + "\u{1B}\\"
        let time = processorTime {
            for _ in 0..<200 { show(image) }
            show("\r\nok")
        }
        #expect(time < .seconds(1))
        #expect(screen.visibleRowsText(1..<2) == ["ok"])
    }

    @Test func `ordinary text with marks shows whole`() {
        func text(_ output: String) -> String {
            show("\u{1B}[H\u{1B}[2J\u{1B}[m" + output)
            return cells()[0].filter { $0.width > 0 }.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        }
        #expect(text("e\u{1B}[1m\u{301}").unicodeScalars.elementsEqual("e\u{301}".unicodeScalars))
        for output in ["ac\u{327}a\u{303}o", "👩‍👩‍👦", String(repeating: "日本", count: 15) + "日"] {
            #expect(text(output).unicodeScalars.elementsEqual(output.unicodeScalars))
        }
    }

    // MARK: Style

    @Test func `the screen after a snapshot is the same, cell by cell`() {
        let lines = (1...30).map { "line-\($0)\r\n" }.joined()
        let output = lines + String(repeating: "=", count: 63) + "\r\n\u{1B}[42m OK \u{1B}[0m \u{1B}[3mtest"
        show(output)
        let live = cells()
        reopen(after: output)
        #expect(cells() == live)
        #expect(live.last?.filter { $0.attribute.bg != .defaultColor }.count == 4)
    }

    /// `SnapshotFidelityTests` looks closer, into the engine. Here the output goes through the view.
    @Test func `reopening after any byte of a full-screen program shows the same`() {
        let output = RecordedOutput.bytes
        func service() -> TerminalEmulator { TerminalEmulator(grid: Self.grid, palette: TerminalPalette.of(.light)) { _ in } }
        surface.show(output: service().feed(Data(output)))
        let live = cells(), modes = screen.terminalInputStateSnapshot(), caret = screen.caretFrame
        #expect(modes?.isAlternateBuffer == true && modes?.focusReportingEnabled == true)
        #expect(live.joined().map(\.text).joined().contains("last ç"))

        let original = service()
        var pieces = output.map { original.feed(Data([$0])) }[...]
        let following = service()
        for cut in output.indices {
            surface.show(snapshot: following.snapshot())
            surface.show(output: Data(pieces.joined()))
            #expect(cells() == live, "\(cut)")
            #expect(screen.terminalInputStateSnapshot() == modes, "\(cut)")
            #expect(screen.caretFrame == caret, "\(cut)")
            _ = following.feed(Data([output[cut]]))
            pieces.removeFirst()
        }
    }

    @Test func `a snapshot over a full-screen program starts from the top`() {
        show("\u{1B}[?1049;1004h\u{1B}[8;20Heditor")
        reopen(after: "shell")
        #expect(screen.visibleRowsText(0..<2) == ["shell", ""])
        #expect(screen.terminalInputStateSnapshot()?.focusReportingEnabled == false)
    }

    // MARK: Mouse

    @Test(arguments: [false, true])
    func `clicks and drags go to the program that asked for the mouse`(afterReopening: Bool) async {
        let modes = "\u{1B}[?1002h\u{1B}[?1006h"
        if afterReopening { reopen(after: modes) } else { show(modes) }
        screen.mouseDown(with: mouse(.leftMouseDown, row: 1, column: 2))
        screen.mouseDragged(with: mouse(.leftMouseDragged, row: 3, column: 4, .control))
        screen.mouseUp(with: mouse(.leftMouseUp, row: 3, column: 4))
        screen.rightMouseDown(with: mouse(.rightMouseDown, row: 0, column: 0))
        screen.rightMouseUp(with: mouse(.rightMouseUp, row: 0, column: 0))
        await mouseDelivered()
        #expect(input.text == "\u{1B}[<0;3;2M\u{1B}[<48;5;4M\u{1B}[<0;5;4m\u{1B}[<2;1;1M\u{1B}[<2;1;1m")
    }

    @Test func `each mode gets only what it asked for`() async {
        func gesture() async -> String {
            input.text = ""
            screen.mouseMoved(with: mouse(.mouseMoved, row: 5, column: 5))
            screen.mouseDown(with: mouse(.leftMouseDown, row: 0, column: 0))
            screen.mouseDragged(with: mouse(.leftMouseDragged, row: 0, column: 1))
            screen.mouseUp(with: mouse(.leftMouseUp, row: 0, column: 1))
            await mouseDelivered()
            return input.text
        }
        #expect(await gesture() == "")
        show("\u{1B}[?1000h")
        #expect(await gesture() == "\u{1B}[M !!\u{1B}[M#\"!")
        show("\u{1B}[?1006h\u{1B}[?1003h")
        #expect(await gesture() == "\u{1B}[<35;6;6M\u{1B}[<0;1;1M\u{1B}[<32;2;1M\u{1B}[<0;2;1m")
        show("\u{1B}[?1003l")
        #expect(await gesture() == "")
    }

    @Test func `with Shift the mouse selects even when the program asked for it`() async {
        show("\u{1B}[?1000h\u{1B}[?1006hcopy this")
        screen.mouseDown(with: mouse(.leftMouseDown, row: 0, column: 0, .shift))
        screen.mouseDragged(with: mouse(.leftMouseDragged, row: 0, column: 4, .shift))
        screen.mouseUp(with: mouse(.leftMouseUp, row: 0, column: 4, .shift))
        screen.copy(self)
        await mouseDelivered()
        #expect(clipboard.text == "copy")
        #expect(input.text.isEmpty)
    }
}
