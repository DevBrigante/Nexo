import AppKit
import NexoProtocol

@MainActor
protocol Clipboard: AnyObject {
    var text: String? { get set }
}

final class SystemClipboard: Clipboard {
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
    private var theme: Theme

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

    init(grid: Grid, theme: Theme, clipboard: any Clipboard) {
        screen = TerminalScreenView(grid: grid, theme: theme, clipboard: clipboard)
        self.theme = theme
        super.init(frame: .zero)
        screen.setFrameOrigin(CGPoint(x: Metrics.Terminal.margin, y: Metrics.Terminal.margin))
        addSubview(screen)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many cells fit in a new surface of this size, as far as the service accepts. From then on the grid is the one
    /// the service has.
    static func grid(for size: CGSize) -> Grid {
        let margins = Metrics.Terminal.margin * 2, cell = TerminalScreenView.cell
        func fitting(_ length: CGFloat, _ cell: CGFloat, _ limits: ClosedRange<Int>) -> Int {
            min(max(Int((length - margins) / cell), limits.lowerBound), limits.upperBound)
        }
        return Grid(
            columns: fitting(size.width, cell.width, Grid.columnLimits), rows: fitting(size.height, cell.height, Grid.rowLimits)
        )
    }

    func show(snapshot: Data) { screen.show(snapshot: snapshot) }
    func show(output: Data) { screen.show(output: output) }

    func apply(_ updated: Theme) {
        theme = updated
        screen.apply(updated)
        needsDisplay = true
    }

    func takeKeyboard() {
        window?.makeFirstResponder(screen)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    /// The margins also belong to the text: a selection may start on them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found === self ? screen : found
    }

    override func draw(_ dirtyRect: NSRect) {
        // Drawing text labels leaves a flipped/shifted text matrix in shared offscreen contexts (`cacheDisplay`).
        NSGraphicsContext.current?.cgContext.textMatrix = .identity
        screen.colors.background.ns.setFill()
        bounds.fill()
        Tokens.of(theme).frameBorder.ns.setFill()
        let border = Metrics.border
        CGRect(x: 0, y: 0, width: border, height: bounds.height).fill()
        CGRect(x: bounds.width - border, y: 0, width: border, height: bounds.height).fill()
    }
}
