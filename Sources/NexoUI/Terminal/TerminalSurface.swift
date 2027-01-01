import AppKit
import NexoCanvas
import NexoProtocol

@MainActor
protocol Clipboard: AnyObject {
    var text: String? { get set }
    /// Another number each time something else is put there.
    var changeCount: Int { get }
}

final class SystemClipboard: Clipboard {
    var changeCount: Int { NSPasteboard.general.changeCount }

    var text: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
        }
    }
}

/// The part of the frame that belongs to the terminal: the SwiftTerm view, with the exact size of the grid, and the
/// margins around it. So the grid never depends on the size of the frame.
final class TerminalSurface: NSView {
    let screen: TerminalScreenView
    let historyBar: HistoryBar
    /// How the person wanted this terminal to look.
    private let style: TerminalAppearance?
    /// Of the two corners at the bottom.
    var cornerRadius: CGFloat = 0 { didSet { if cornerRadius != oldValue { needsDisplay = true } } }
    /// What the current gesture does. `nil` when the rest of it is lost.
    private var scrollKind: TerminalScroll?
    /// Less than a line, waiting for the next event.
    private var scrollRest: CGFloat = 0

    var onInput: ((Data) -> Void)? {
        get { screen.onInput }
        set { screen.onInput = newValue }
    }
    var onClick: (() -> Void)? {
        get { screen.onClick }
        set { screen.onClick = newValue }
    }
    var onFocusChange: ((Bool) -> Void)? {
        get { screen.onFocusChange }
        set { screen.onFocusChange = newValue }
    }

    /// See `TerminalScreenView.cursorAbove`.
    var cursorAbove: ((TerminalScreenView) -> NSCursor?)? {
        get { screen.cursorAbove }
        set { screen.cursorAbove = newValue }
    }
    /// See `TerminalScreenView.pointerReaches`.
    var pointerReaches: ((TerminalScreenView) -> Bool)? {
        get { screen.pointerReaches }
        set { screen.pointerReaches = newValue }
    }
    /// See `TerminalScreenView.isCovered`.
    var isCovered: (() -> Bool)? {
        get { screen.isCovered }
        set { screen.isCovered = newValue }
    }

    init(grid: Grid, theme: Theme, style: TerminalAppearance? = nil, clipboard: any Clipboard) {
        self.style = style
        screen = TerminalScreenView(grid: grid, theme: theme, style: style, clipboard: clipboard)
        historyBar = HistoryBar(color: Tokens.of(style.theme(over: theme)).frameIcons.ns)
        super.init(frame: .zero)
        // The frame may get smaller before the program does.
        clipsToBounds = true
        screen.setFrameOrigin(CGPoint(x: Metrics.Terminal.margin, y: Metrics.Terminal.topMargin))
        addSubview(screen)
        addSubview(historyBar)
        screen.onHistoryChange = { [weak self] in self?.showHistory() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many cells fit in a new surface of this size, as far as the service accepts. From then on the grid is the one
    /// the service has.
    static func grid(for size: CGSize, _ style: TerminalAppearance? = nil) -> Grid {
        let cell = TerminalScreenView.cell(of: TerminalLetters(style))
        func fitting(_ length: CGFloat, _ cell: CGFloat, _ limits: ClosedRange<Int>) -> Int {
            min(max(Int(length / cell), limits.lowerBound), limits.upperBound)
        }
        return Grid(
            columns: fitting(size.width - Metrics.Terminal.margin * 2, cell.width, Grid.columnLimits),
            rows: fitting(size.height - Metrics.Terminal.topMargin, cell.height, Grid.rowLimits)
        )
    }

    func show(snapshot: Data) { screen.show(snapshot: snapshot) }
    func show(output: Data) { screen.show(output: output) }

    func apply(_ updated: Theme) {
        screen.apply(updated)
        historyBar.color = Tokens.of(style.theme(over: updated)).frameIcons.ns
        needsDisplay = true
    }

    func takeKeyboard() {
        window?.makeFirstResponder(screen)
    }

    func resize(to grid: Grid) { screen.resize(to: grid) }

    // MARK: Scroll

    func beginScroll() { scrollKind = screen.scrollKind }

    /// `points` and `point`, where the pointer is, are of this view. Positive goes towards the older text.
    func scroll(by points: CGFloat, at point: CGPoint) {
        // Once the program that was there leaves, the rest is not for the next one: an arrow in the prompt would bring
        // back an old command.
        guard let kind = scrollKind, kind == screen.scrollKind else { return scrollKind = nil }
        scrollRest += points
        let line = screen.letters.lineHeight, exact = scrollRest / line, nearest = exact.rounded()
        let lines = abs(exact - nearest) < Metrics.Terminal.lineSlack ? nearest : exact.rounded(.towardZero)
        scrollRest -= lines * line
        if lines != 0 { screen.scroll(kind, lines: Int(lines), at: convert(point, to: screen)) }
    }

    func scrollToEnd() { screen.scrollToEnd() }

    private func showHistory() { historyBar.show(screen.history, in: bounds) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        showHistory()
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { cornerRadius == 0 }

    /// The margins also belong to the text: a selection may start on them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found === self ? screen : found
    }

    override func draw(_ dirtyRect: NSRect) {
        // Drawing text labels leaves a flipped/shifted text matrix in shared offscreen contexts (`cacheDisplay`).
        NSGraphicsContext.current?.cgContext.textMatrix = .identity
        screen.colors.background.ns.setFill()
        guard cornerRadius > 0 else { return bounds.fill() }
        // The two corners at the top are out of it.
        let area = CGRect(x: 0, y: -cornerRadius, width: bounds.width, height: bounds.height + cornerRadius)
        NSBezierPath(roundedRect: area, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }
}
