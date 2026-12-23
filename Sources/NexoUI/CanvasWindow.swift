import AppKit

/// The only window of Nexo. The canvas takes all of it, even behind the three macOS buttons.
final class CanvasWindow: NSWindow {
    let canvasView: CanvasView
    /// ⌘W closes the focused terminal, not the window.
    var onCloseTerminal: (() -> Void)?
    private var placingMacButtons = false
    private var macButtonsPending = false

    init() {
        canvasView = CanvasView(theme: Theme(NSApplication.shared.effectiveAppearance))
        super.init(
            contentRect: CGRect(origin: .zero, size: Metrics.window),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "Nexo"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        isRestorable = false
        contentMinSize = Metrics.minWindow
        contentView = canvasView
        setContentSize(Metrics.window)
        center()
        keepMacButtonsInPlace()
    }

    /// Grows until this much of the canvas shows, as far as the screen allows. Never shrinks.
    func grow(toShow size: CGSize) {
        let available = (screen ?? .main)?.visibleFrame ?? .infinite
        // The canvas takes the whole window, so both have the same size.
        var grown = frame
        grown.size.width = max(frame.width, min(size.width, available.width))
        grown.size.height = max(frame.height, min(size.height, available.height))
        guard grown.size != frame.size else { return }
        grown.origin.x = max(available.minX, min(frame.minX, available.maxX - grown.width))
        grown.origin.y = max(available.minY, min(frame.maxY, available.maxY) - grown.height)
        setFrame(grown, display: true)
    }

    // MARK: macOS buttons

    private var macButtons: [NSButton] {
        [.closeButton, .miniaturizeButton, .zoomButton].compactMap { standardWindowButton($0) }
    }

    /// macOS puts the buttons back in its own place whenever it redoes the title bar, as when the size changes.
    /// A change of appearance resizes only the views around them, which carries the buttons along without a notice of their own.
    private func keepMacButtonsInPlace() {
        let center = NotificationCenter.default
        let titleBar = macButtons.first?.superview
        for view in macButtons + [titleBar, titleBar?.superview].compactMap({ $0 }) {
            view.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(titleBarChanged), name: NSView.frameDidChangeNotification, object: view)
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(placeMacButtons), name: name, object: self)
        }
        placeMacButtons()
    }

    /// macOS is still in the middle of its layout, and a change made now would fight with it. It waits for the end.
    @objc private func titleBarChanged() {
        guard !placingMacButtons, !macButtonsPending else { return }
        macButtonsPending = true
        DispatchQueue.main.async { [weak self] in
            self?.macButtonsPending = false
            self?.placeMacButtons()
        }
    }

    @objc private func placeMacButtons() {
        typealias B = Metrics.MacButtons
        // In full screen the title bar belongs to macOS, which shows and hides it.
        guard !styleMask.contains(.fullScreen), let button = macButtons.first, let titleBar = button.superview,
              let container = titleBar.superview, let windowView = container.superview else { return }
        placingMacButtons = true
        defer { placingMacButtons = false }
        // The container has to reach the buttons, or they would not take clicks.
        let height = B.centerY + button.frame.height / 2
        container.frame = CGRect(
            x: 0, y: windowView.isFlipped ? 0 : windowView.bounds.height - height, width: windowView.bounds.width, height: height
        )
        titleBar.frame = container.bounds
        for (index, button) in macButtons.enumerated() {
            button.setFrameOrigin(CGPoint(
                x: B.firstCenterX + CGFloat(index) * B.spacing - button.frame.width / 2,
                y: titleBar.isFlipped ? height - button.frame.height : 0
            ))
        }
    }

    override func sendEvent(_ event: NSEvent) {
        if !keeps(event) { super.sendEvent(event) }
    }

    /// Whether the event ends here, before any view sees it.
    func keeps(_ event: NSEvent) -> Bool {
        if canvasView.handleDrag(event) { return true }
        switch event.type {
        // On the canvas, two fingers and pinch never belong to the terminal, which would scroll or tell the program.
        case .scrollWheel, .magnify: return true
        case .keyDown: return (firstResponder as? TerminalScreenView)?.takes(event) == true
        default: return false
        }
    }

    @objc func closeTerminal(_ sender: Any?) {
        onCloseTerminal?()
    }
}
