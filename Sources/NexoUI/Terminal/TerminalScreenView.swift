import AppKit
import NexoProtocol
import SwiftTerm
import Synchronization

/// The SwiftTerm view, which draws the terminal, selects, and turns keys and mouse into bytes. The only window file that
/// knows SwiftTerm.
///
/// Here is only what the library does differently from what Nexo needs. Each exception says why it exists.
final class TerminalScreenView: TerminalView {
    var onInput: ((Data) -> Void)?
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// The cursor to show while something else is on top of the text under the pointer. `nil` when nothing is.
    var cursorAbove: ((TerminalScreenView) -> NSCursor?)?

    private(set) var colors: TerminalColors
    private let clipboard: any Clipboard
    private var splitter = SequenceSplitter()
    private var textLimit = CellTextLimit()
    /// The library hands its engine only to the callbacks, and `CellTextLimit` has to measure a cell.
    private let engine = Mutex<Engine?>(nil)
    private let isReading = Mutex(false)
    /// What the person did before the first snapshot. The modes come in it, and without them a paste would run its lines
    /// and an arrow would go out in the wrong form. `nil` from then on.
    private var held: [HeldInput]? = []

    private enum HeldInput {
        case key(NSEvent)
        case paste(String)
        case bytes(Data)
    }

    /// The cell as the library draws it, which is not as wide as the letter: it is rounded to the pixels of the screen.
    /// With the font of the app the result is the same on all screens. Only a view of the library tells it.
    static let cell: CGSize = {
        let view = TerminalView(frame: .zero, font: Fonts.terminal, options: .default)
        view.lineSpacing = Fonts.terminalLineSpacing
        let size = view.caretFrame.size
        view.updateUiClosed()
        return size
    }()

    /// A full reset. By itself, the library would keep the cursor hidden, or where it was on the alternate screen, and some
    /// modes on. The service does the same.
    nonisolated static let reset = Array("\u{1B}c\u{1B}[H\u{1B}[?25h\u{1B}[0 q\u{1B}[?45;1004;1045l".utf8)

    private struct Engine: @unchecked Sendable {
        /// Used only while holding its own lock.
        let terminal: SwiftTerm.Terminal
    }

    init(grid: Grid, theme: Theme, clipboard: any Clipboard) {
        colors = TerminalColors(palette: TerminalPalette.of(theme))
        self.clipboard = clipboard
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        // On the canvas the history never scrolls. Without it here, a selection dragged past the edge and the scroll bar
        // have nowhere to go. The service keeps the history and sends it in each snapshot.
        options.scrollback = 0
        // As in the design. The program may change it.
        options.cursorStyle = .steadyBar
        options.enableOsc8Hyperlinks = false
        // By default, the library mixes the colors 16 to 255 from those of the theme. The service answers the xterm ones.
        options.ansi256PaletteStrategy = .xterm
        super.init(frame: .zero, font: Fonts.terminal, options: options)

        terminalDelegate = self
        lineSpacing = Fonts.terminalLineSpacing
        // Option belongs to the accents. In the keys without text, such as Return and the arrows, it stays Meta.
        optionAsMetaKey = false
        optionAsMetaKeyForFunctionalKeys = true
        // The 16 colors are exactly those of the theme: bold does not pick another one.
        useBrightColors = false
        collapseBrightColorsToBase = false
        // Links do not open in this version, so nothing in the text looks like one.
        linkReporting = .none
        linkHighlightMode = .alwaysWithModifier
        bellStyle = .none
        caretViewTracksFocus = false
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
        deliver(Self.reset[...])
        apply(theme)
        setFrameSize(getOptimalFrameSize().size)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Content

    /// Starts over with what the service says is on the screen.
    func show(snapshot: Data) {
        splitter = SequenceSplitter()
        textLimit = CellTextLimit()
        colors = TerminalColors(palette: colors.palette)
        deliver(Self.reset[...])
        read(snapshot)
        // The snapshot may bring no color, and those of before must not stay.
        showColors()
        releaseHeld()
    }

    func show(output: Data) {
        if read(output) { showColors() }
    }

    func apply(_ theme: Theme) {
        let palette = TerminalPalette.of(theme)
        colors.apply(palette)
        selectedTextBackgroundColor = Tokens.of(theme).terminalSelection.ns
        selectedTextForegroundColor = palette.text.ns
        showColors()
    }

    /// Returns whether the colors may have changed.
    @discardableResult
    private func read(_ output: Data) -> Bool {
        var colorsChanged = false
        // Each delivery to the library costs a lock and a frame request, and colored output is made of tiny pieces.
        var pending: [UInt8] = []
        func deliverPending() {
            if !pending.isEmpty { deliver(pending[...]) }
            pending.removeAll(keepingCapacity: true)
        }
        splitter.split(output) { piece in
            switch piece {
            case .text(let text):
                textLimit.pass(text, cellSize: {
                    deliverPending()
                    return cellSize
                }) { pending += $0 }
            case .other(let sequence) where sequence.elementsEqual([0x1B, UInt8(ascii: "c")]):
                pending += Self.reset
                textLimit.cursorMayHaveMoved()
                colorsChanged = true
            case .other(let sequence), .csi(let sequence):
                pending += sequence
                textLimit.cursorMayHaveMoved()
            case .osc(let content, _):
                // Only colors matter. The title, the clipboard, links, progress and notifications never reach the library.
                _ = colors.interpret(osc: content)
                colorsChanged = true
            }
        }
        deliverPending()
        return colorsChanged
    }

    /// The service answers the programs' queries, and whatever the engine tries to answer here meanwhile is lost on purpose.
    private func deliver(_ bytes: ArraySlice<UInt8>) {
        isReading.withLock { $0 = true }
        for piece in bytes.piecesForEngine { feed(byteArray: piece) }
        isReading.withLock { $0 = false }
    }

    private func showColors() {
        nativeForegroundColor = colors.text.ns
        nativeBackgroundColor = colors.background.ns
        caretColor = colors.cursor.ns
        installColors((0..<UInt8(Palette.ansiColorCount)).map { index in
            let color = colors.index(index)
            // The library counts 16 bits per channel.
            return Color(red: UInt16(color.r) * 257, green: UInt16(color.g) * 257, blue: UInt16(color.b) * 257)
        })
        // The library takes only the 16 colors of the theme. Those a program redefined past them go as sequences.
        let overrides = colors.overrideSequences
        if !overrides.isEmpty { deliver(Array(overrides)[...]) }
        superview?.needsDisplay = true
    }

    /// How much text the cell that takes the next accent already has.
    private var cellSize: Int {
        guard let terminal = engine.withLock({ $0 })?.terminal else { return 0 }
        return terminal.terminalLock.withLock {
            let (column, row) = terminal.getCursorLocation()
            guard let line = terminal.getLine(row: row) else { return 0 }
            return CellTextLimit.cellSize(
                cursor: column, columns: line.count, isSecondHalf: { line[$0].width == 0 },
                size: { terminal.getText(for: line[$0]).unicodeScalars.count },
                // SwiftTerm keeps this state in an internal field.
                pendingWrap: { Mirror(reflecting: terminal.buffer).descendant("pendingWrap") as? Bool ?? false }
            )
        }
    }

    /// Comes with every reset, and the first one is in `init`.
    override nonisolated func bufferActivated(source: SwiftTerm.Terminal) {
        let found = Engine(terminal: source)
        engine.withLock { $0 = found }
        super.bufferActivated(source: source)
    }

    /// What comes from the engine: the mouse and the focus, which belong to the person, and the answers, which do not.
    override nonisolated func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        if !isReading.withLock({ $0 }) { super.send(source: source, data: data) }
    }

    override func accessibilityValue() -> Any? {
        visibleRowsText(0..<terminalDimensions.rows).joined(separator: "\n")
    }

    // MARK: Focus, keyboard and mouse

    override var hasFocus: Bool {
        get { super.hasFocus }
        set {
            super.hasFocus = newValue
            if !newValue { unmarkText() }
            onFocusChange?(newValue)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    /// The one over the text: the I-beam, or the arrow while the program has the mouse.
    var textCursor: NSCursor { super.pointerCursor(modifiers: NSEvent.modifierFlags) }

    /// The library sets the cursor on its own, also when the output changes the mouse mode, and does not know that
    /// something covers it.
    override func pointerCursor(modifiers: NSEvent.ModifierFlags) -> NSCursor {
        cursorAbove?(self) ?? super.pointerCursor(modifiers: modifiers)
    }

    /// A cursor rect also counts where something covers the view. `CanvasView` picks the cursor for the whole window.
    override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {}

    private func releaseHeld() {
        guard let inputs = held else { return }
        held = nil
        for input in inputs {
            switch input {
            case .key(let event): if !takes(event) { keyDown(with: event) }
            case .paste(let text): sendPasted(text)
            case .bytes(let bytes): onInput?(bytes)
            }
        }
    }

    private func sendInput(_ bytes: Data) {
        if held != nil { held?.append(.bytes(bytes)) } else { onInput?(bytes) }
    }

    /// Handles the keys the library would keep for itself. The window asks before delivering a key, because `keyDown` of
    /// the library cannot be overridden.
    func takes(_ event: NSEvent) -> Bool {
        if held != nil {
            held?.append(.key(event))
            return true
        }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // The library would turn Option into Meta, and the accents would be gone.
        if modifiers == [.option, .command], event.charactersIgnoringModifiers == "o" { return true }
        // The library would scroll the history. On the canvas it does not scroll, so the key belongs to the program.
        guard modifiers.isEmpty, !hasMarkedText(), let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else {
            return false
        }
        switch Int(scalar.value) {
        case NSPageUpFunctionKey: send(txt: "\u{1B}[5~")
        case NSPageDownFunctionKey: send(txt: "\u{1B}[6~")
        default: return false
        }
        return true
    }

    /// With an accent or a composition pending, the input method sees the key first. The library would lose a Ctrl+C that
    /// the input method did not want.
    override func interpretKeyEvents(_ events: [NSEvent]) {
        let pending = markedText
        super.interpretKeyEvents(events)
        guard let pending, markedText == pending, let event = events.first, event.modifierFlags.contains(.control) else { return }
        confirmMarkedText()
        keyDown(with: event)
    }

    private var markedText: String? {
        hasMarkedText() ? attributedSubstring(forProposedRange: markedRange(), actualRange: nil)?.string : nil
    }

    private func confirmMarkedText() {
        guard let text = markedText else { return }
        unmarkText()
        sendInput(Data(text.utf8))
    }

    /// A frame that leaves the canvas does not come back, and the library asks to be told.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if window != nil, newWindow == nil { updateUiClosed() }
    }

    // MARK: Clipboard

    /// The library would empty the clipboard when nothing is selected.
    override func copy(_ sender: Any) {
        if let text = getSelection(), !text.isEmpty { clipboard.text = text }
    }

    /// The library lets some control characters through, and any of them may be a shortcut of the program.
    override func paste(_ sender: Any) {
        guard let text = clipboard.text, !text.isEmpty else { return }
        if held != nil { held?.append(.paste(text)) } else { sendPasted(text) }
    }

    private func sendPasted(_ text: String) {
        send(txt: Self.pasted(text, bracketed: terminalInputStateSnapshot()?.bracketedPasteMode == true))
    }

    /// Pasted text never carries keys: an ESC or a Ctrl+C hidden in it could end the paste, and the rest would turn into
    /// a command. Of the control characters, only tab and the line break are text.
    private static func pasted(_ text: String, bracketed: Bool) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        let sanitized = String(lines.unicodeScalars.filter {
            $0 == "\t" || $0 == "\r" || $0.properties.generalCategory != .control
        })
        return bracketed ? "\u{1B}[200~\(sanitized)\u{1B}[201~" : sanitized
    }
}

/// What a program may ask of the application is ignored: size, title, clipboard and links.
extension TerminalScreenView: TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // A key that is not text confirms the accent still pending, and the library would lose it.
        confirmMarkedText()
        sendInput(Data(data))
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
