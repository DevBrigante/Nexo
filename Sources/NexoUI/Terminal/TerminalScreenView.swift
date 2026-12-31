import AppKit
import NexoCanvas
import NexoProtocol
import NexoTerminal
import SwiftTerm
import Synchronization

/// What two fingers or the wheel do in a terminal.
enum TerminalScroll {
    case history
    /// The program asked for the mouse, and gets the wheel.
    case program
    /// The program has the whole screen, which keeps no history. As in every terminal, it gets arrows.
    case arrows
}

/// As fractions: how far the text is from the oldest line, and how much of it shows.
struct HistoryPosition: Equatable {
    var offset, visible: CGFloat
}

/// The SwiftTerm view, which draws the terminal, selects, and turns keys and mouse into bytes. The only window file that
/// knows SwiftTerm.
///
/// Here is only what the library does differently from what Nexo needs. Each exception says why it exists.
final class TerminalScreenView: TerminalView {
    var onInput: ((Data) -> Void)?
    var onTyping: (() -> Void)?
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onHistoryChange: (() -> Void)?
    /// Whether the person typed, pasted or clicked here since `CanvasView` last cleared it.
    var wasUsed = false
    /// `nil` at the end of the text.
    private(set) var history: HistoryPosition? {
        didSet { if history != oldValue { onHistoryChange?() } }
    }
    /// The cursor to show while something else is on top of the text under the pointer. `nil` when nothing is.
    var cursorAbove: ((TerminalScreenView) -> NSCursor?)?
    /// Whether the pointer gets to the text here, with nothing on top.
    var pointerReaches: ((TerminalScreenView) -> Bool)?
    /// Whether something over the terminals takes the shortcuts away from them. See `CanvasView.isCovered`.
    var isCovered: (() -> Bool)?
    /// True while `CanvasView` moves this frame between layers within the same window, so SwiftTerm does not shut down.
    var isMovingLayer = false

    private(set) var colors: TerminalColors
    /// How the person wanted this terminal to look.
    private let style: TerminalAppearance?
    let letters: TerminalLetters
    private var cell: CGSize { Self.cell(of: letters) }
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
    static func cell(of letters: TerminalLetters) -> CGSize {
        if let known = cells[letters] { return known }
        let view = TerminalView(frame: .zero, font: Fonts.terminal(for: letters), options: .default)
        view.lineSpacing = Fonts.terminalLineSpacing(for: letters)
        let size = view.caretFrame.size
        view.updateUiClosed()
        cells[letters] = size
        return size
    }

    private static var cells: [TerminalLetters: CGSize] = [:]
    /// With the letters of Nexo.
    static var cell: CGSize { cell(of: .standard) }

    /// A full reset. By itself, the library would keep the cursor hidden, or where it was on the alternate screen, and some
    /// modes on. The service does the same.
    nonisolated static let reset = Array("\u{1B}c\u{1B}[H\u{1B}[?25h\u{1B}[0 q\u{1B}[?45;1004;1045l".utf8)

    /// As in the design. The program may ask for another one.
    nonisolated static let cursorStyle = CursorStyle.steadyBlock

    private struct Engine: @unchecked Sendable {
        /// Used only while holding its own lock.
        let terminal: SwiftTerm.Terminal
    }

    init(grid: Grid, theme: Theme, style: TerminalAppearance? = nil, clipboard: any Clipboard) {
        self.style = style
        letters = TerminalLetters(style)
        colors = TerminalColors(palette: TerminalPalette.of(theme, style))
        self.clipboard = clipboard
        var options = TerminalOptions.default
        options.cols = grid.columns
        options.rows = grid.rows
        options.scrollback = historyLines
        options.cursorStyle = Self.cursorStyle
        options.enableOsc8Hyperlinks = false
        // By default, the library mixes the colors 16 to 255 from those of the theme. The service answers the xterm ones.
        options.ansi256PaletteStrategy = .xterm
        super.init(frame: .zero, font: Fonts.terminal(for: letters), options: options)

        // `HistoryBar` takes its place.
        subviews.first { $0 is NSScroller }?.removeFromSuperview()
        terminalDelegate = self
        lineSpacing = Fonts.terminalLineSpacing(for: letters)
        // The size of the cell and the line of the letters stay the ones of the first font. The library puts each symbol in
        // its cell, whatever font it comes from.
        fallbackFonts = [Fonts.terminalReserve(for: letters)]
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
        scrollToEnd()
        deliver(Self.reset[...])
        read(snapshot)
        withEngine { $0.restoreSavedPosition(from: snapshot) }
        // The snapshot may bring no color, and those of before must not stay.
        showColors()
        releaseHeld()
    }

    func show(output: Data) {
        if read(output) { showColors() }
    }

    func apply(_ theme: Theme) {
        let palette = TerminalPalette.of(theme, style)
        colors.apply(palette)
        selectedTextBackgroundColor = Tokens.of(style.theme(over: theme)).terminalSelection.ns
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
            case .other(let sequence):
                pending += sequence
                textLimit.cursorMayHaveMoved()
            case .csi(let sequence):
                pending += sequence
                // Colors leave the cursor where it is. To measure the cell again after each one would cost more than all the rest.
                if sequence.last != UInt8(ascii: "m") { textLimit.cursorMayHaveMoved() }
            case .osc(let content, _):
                // Only colors matter. The title, the clipboard, links, progress and notifications never reach the library.
                _ = colors.interpret(osc: content)
                colorsChanged = true
            }
        }
        deliverPending()
        updateHistory()
        return colorsChanged
    }

    /// The text wraps again as it does in the service.
    func resize(to grid: Grid) {
        let current = terminalDimensions
        guard grid.isValid, (current.cols, current.rows) != (grid.columns, grid.rows) else { return }
        selectNone()
        let isAtEnd = history == nil
        // Only the service tells the program its size.
        whileReading {
            withEngine { $0.changeWidth(columns: grid.columns, rows: grid.rows) }
            setFrameSize(CGSize(width: cell.width * CGFloat(grid.columns), height: cell.height * CGFloat(grid.rows)))
            // While the person drags the edge of the window, the library leaves it for later, and the next output already
            // counts on this grid.
            withEngine { terminal in
                if (terminal.cols, terminal.rows) != (grid.columns, grid.rows) { terminal.resize(cols: grid.columns, rows: grid.rows) }
            }
        }
        textLimit.cursorMayHaveMoved()
        scrollTo(row: isAtEnd ? .max : withEngine { $0.getTopVisibleRow() } ?? .max)
        updateHistory()
    }

    // MARK: History and scroll

    func scrollToEnd() {
        scrollTo(row: .max)
        updateHistory()
    }

    private func updateHistory() {
        let wasAway = history != nil
        history = canScroll && scrollPosition < 1 ? HistoryPosition(offset: scrollPosition, visible: scrollThumbsize) : nil
        // The program may erase the history someone is reading. Without this, the library would not follow the new text.
        if wasAway, history == nil { scrollTo(row: .max) }
    }

    /// For a gesture that starts now.
    var scrollKind: TerminalScroll {
        guard let state = terminalInputStateSnapshot() else { return .history }
        if state.mouseMode != .off { return .program }
        return state.isAlternateBuffer ? .arrows : .history
    }

    /// Positive `lines` go towards the older text. `point` is where the pointer is.
    func scroll(_ kind: TerminalScroll, lines: Int, at point: CGPoint) {
        switch kind {
        case .history:
            if lines > 0 { scrollUp(lines: lines) } else { scrollDown(lines: -lines) }
        case .program:
            // The y of this view points up.
            let place = CGPoint(x: point.x, y: bounds.height - point.y), pixels = window?.backingScaleFactor ?? 1
            func clamp(_ value: CGFloat, to count: Int) -> Int { min(max(Int(value), 0), count - 1) }
            withEngine { terminal in
                let wheel = terminal.encodeButton(button: lines > 0 ? 4 : 5, release: false, shift: false, meta: false, control: false)
                for _ in 0..<abs(lines) {
                    terminal.sendEvent(
                        buttonFlags: wheel,
                        x: clamp(place.x / cell.width, to: terminal.cols), y: clamp(place.y / cell.height, to: terminal.rows),
                        pixelX: clamp(place.x * pixels, to: Int(bounds.width * pixels)),
                        pixelY: clamp(place.y * pixels, to: Int(bounds.height * pixels))
                    )
                }
            }
        case .arrows:
            let form = terminalInputStateSnapshot()?.applicationCursor == true ? "O" : "["
            sendInput(Data(String(repeating: "\u{1B}\(form)\(lines > 0 ? "A" : "B")", count: abs(lines)).utf8))
        }
    }

    /// Of a shell that has just opened: with nothing written, the cursor is still in the first cell.
    var hasOutput: Bool { withEngine { $0.getCursorLocation() != (0, 0) } ?? false }

    @discardableResult
    private func withEngine<R>(_ body: (SwiftTerm.Terminal) -> R) -> R? {
        guard let terminal = engine.withLock({ $0 })?.terminal else { return nil }
        return terminal.terminalLock.withLock { body(terminal) }
    }

    /// The service answers the programs' queries, and whatever the engine tries to answer here meanwhile is lost on purpose.
    private func deliver(_ bytes: ArraySlice<UInt8>) {
        whileReading { feed(byteArray: bytes) }
    }

    private func whileReading(_ work: () -> Void) {
        isReading.withLock { $0 = true }
        work()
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
        withEngine { terminal in
            let (column, row) = terminal.getCursorLocation()
            guard let line = cursorLine(terminal, row) else { return 0 }
            return CellTextLimit.cellSize(
                cursor: column, columns: line.count, isSecondHalf: { line[$0].width == 0 },
                size: { terminal.getText(for: line[$0]).unicodeScalars.count },
                pendingWrap: { terminal.pendingWrap }
            )
        } ?? 0
    }

    /// `getLine` counts from the first line in view. While someone reads the history, the program writes further down.
    private func cursorLine(_ terminal: SwiftTerm.Terminal, _ row: Int) -> BufferLine? {
        history == nil ? terminal.getLine(row: row) : terminal.getScrollInvariantLine(row: terminal.screenTop + row)
    }

    /// Comes with every reset, and the first one is in `init`.
    override nonisolated func bufferActivated(source: SwiftTerm.Terminal) {
        let found = Engine(terminal: source)
        engine.withLock { $0 = found }
        super.bufferActivated(source: source)
    }

    /// What comes from the engine: the mouse and the focus, which belong to the person, and the answers, which do not.
    override nonisolated func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        if isReading.withLock({ $0 }) { return }
        let bytes = Data(data)
        // The engine is locked until this returns. The library would deliver it along with what is typed.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !Self.isHover(bytes) || self.isUnderPointer else { return }
                self.confirmMarkedText()
                self.sendInput(bytes)
            }
        }
    }

    /// The library hands each movement to all the terminals of the window, also to one that is hidden or behind another.
    private var isUnderPointer: Bool { !isHiddenOrHasHiddenAncestor && pointerReaches?(self) != false }

    /// Whether this tells a program that the mouse moved with no button down. A drag may go on outside the text.
    private static func isHover(_ bytes: Data) -> Bool {
        guard bytes.starts(with: "\u{1B}[".utf8) else { return false }
        let report = bytes.dropFirst(2)
        func number(_ digits: Data) -> Int? { Int(String(decoding: digits.prefix { $0 != UInt8(ascii: ";") }, as: UTF8.self)) }
        // Only the forms that start with "<" do not add 32 to the button.
        let button = switch report.first {
        case UInt8(ascii: "M"): report.dropFirst().first.map { Int($0) - 32 }
        case UInt8(ascii: "<"): number(report.dropFirst())
        default: number(report).map { $0 - 32 }
        }
        // 32 is a movement, 3 is no button, and 64 is the wheel. The other bits are Shift, Option and Control.
        return button.map { $0 & 0b110_0011 == 32 + 3 } ?? false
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
        wasUsed = true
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

    /// What the person typed or pasted, and wants to see arrive.
    private func sendTyped(_ bytes: Data) {
        onTyping?()
        wasUsed = true
        scrollToEnd()
        sendInput(bytes)
    }

    private func sendInput(_ bytes: Data) {
        if held != nil { held?.append(.bytes(bytes)) } else { onInput?(bytes) }
    }

    /// Handles the keys the library would keep for itself. The window asks before delivering a key, because `keyDown` of
    /// the library cannot be overridden.
    func takes(_ event: NSEvent) -> Bool {
        if held != nil {
            held?.append(.key(event))
            // With Command it may be a shortcut of the app, which sends nothing.
            if !event.modifierFlags.contains(.command) { wasUsed = true }
            return true
        }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // The library would turn Option into Meta, and the accents would be gone.
        if modifiers == [.option, .command], event.charactersIgnoringModifiers == "o" { return true }
        // The library would scroll the history, and these keys belong to the program.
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
        sendTyped(Data(text.utf8))
    }

    /// A frame that leaves the canvas does not come back, and the library asks to be told.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if window != nil, newWindow == nil, !isMovingLayer { updateUiClosed() }
    }

    // MARK: Clipboard

    /// The library would empty the clipboard when nothing is selected.
    override func copy(_ sender: Any) {
        if let text = getSelection(), !text.isEmpty { clipboard.text = text }
    }

    /// Pasted lines run, and this view may keep the keyboard behind a card. macOS also looks for who takes the menu here
    /// when nothing in the folder picker does.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isCovered?() == true { return false }
        return super.validateUserInterfaceItem(item)
    }

    /// The library lets some control characters through, and any of them may be a shortcut of the program.
    override func paste(_ sender: Any) {
        guard isCovered?() != true, let text = clipboard.text, !text.isEmpty else { return }
        guard held != nil else { return sendPasted(text) }
        held?.append(.paste(text))
        wasUsed = true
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
        sendTyped(Data(data))
    }

    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    /// By a gesture, or by a selection dragged past the edge.
    func scrolled(source: TerminalView, position: Double) { updateHistory() }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
