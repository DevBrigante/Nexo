import AppKit
import NexoCanvas

/// The only window of Nexo. The canvas takes all of it, even behind the three macOS buttons.
class CanvasWindow: NSWindow {
    let canvasView: CanvasView
    /// ⌘W closes the focused terminal, not the window.
    var onCloseTerminal: (() -> Void)?
    /// ⌘O
    var onOpenFolder: (() -> Void)?
    /// ⇧⌘O
    var onSwitchProject: (() -> Void)?
    private var placingMacButtons = false
    private var macButtonsPending = false
    /// What the window may take, for tests. `nil` follows the screen it is on.
    private let fixedScreenArea: CGRect?

    init(screenArea: CGRect? = nil) {
        fixedScreenArea = screenArea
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
        acceptsMouseMovedEvents = true
        contentMinSize = Metrics.minWindow
        contentView = canvasView
        let available = self.screenArea.size
        setContentSize(CGSize(
            width: min(Metrics.window.width, available.width), height: min(Metrics.window.height, available.height)
        ))
        center()
        keepMacButtonsInPlace()
    }

    private var screenArea: CGRect { fixedScreenArea ?? (screen ?? .main)?.visibleFrame ?? .infinite }

    /// Grows until the canvas has this size, as far as the screen allows. Never shrinks.
    func grow(toShow size: CGSize) {
        let available = screenArea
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

    /// Who a press in the window belongs to.
    enum Zone {
        case canvas, macButton
        /// macOS resizes the window from here.
        case edge
    }

    func zone(at point: CGPoint) -> Zone {
        guard !styleMask.contains(.fullScreen) else { return .canvas }
        if macButtons.contains(where: { $0.convert($0.bounds, to: nil).contains(point) }) { return .macButton }
        let inside = CGRect(origin: .zero, size: frame.size).insetBy(dx: Metrics.resizeEdge, dy: Metrics.resizeEdge)
        return inside.contains(point) ? .canvas : .edge
    }

    override func sendEvent(_ event: NSEvent) {
        if !keeps(event) { super.sendEvent(event) }
        // After everyone else: the views also set the cursor, and the canvas has the last word. During a drag it stays.
        if event.type == .mouseMoved || event.type == .leftMouseUp { canvasView.pointerMoved(event) }
    }

    /// Whether the event ends here, before any view sees it.
    func keeps(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseDown, zone(at: event.locationInWindow) != .canvas {
            // The release goes with it, even if the last move of the window never told of its own.
            titleBarPress = .none
            return false
        }
        if canvasView.handleTool(event) || handleTitleBar(event) { return true }
        let canvasPoint = canvasView.convert(event.locationInWindow, from: nil)
        if let gesture = PointerGesture(event, at: canvasPoint) {
            if canvasView.dialog == nil, canvasView.keepsScrollInOverlay(at: canvasPoint) { return false }
            canvasView.navigate(gesture)
            return true
        }
        guard event.type == .keyDown else { return false }
        return isMenuShortcut(event) || (firstResponder as? TerminalScreenView)?.takes(event) == true
    }

    // MARK: Zoom

    @objc func zoomCanvasIn(_ sender: Any?) { canvasView.request(.zoomIn) }
    @objc func zoomCanvasOut(_ sender: Any?) { canvasView.request(.zoomOut) }
    @objc func showActualSize(_ sender: Any?) { canvasView.request(.actualSize) }
    @objc func fitAll(_ sender: Any?) { canvasView.request(.fitAll) }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(zoomCanvasIn), #selector(zoomCanvasOut), #selector(showActualSize), #selector(fitAll):
            canvasView.canMoveCamera
        case #selector(openFolder):
            canvasView.dialog == nil && attachedSheet == nil && canvasView.openingView == nil
        case #selector(switchProject):
            canvasView.dialog == nil && attachedSheet == nil && canvasView.canSwitchProject
        case #selector(closeTerminal):
            canvasView.terminalToClose != nil
        default: super.validateMenuItem(menuItem)
        }
    }

    /// The menu takes these first. One that gets here was refused by it, and is still not for the program.
    private func isMenuShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control]) == .command
            && ["+", "=", "-", "0", "9", "w", "v", "o"].contains(event.charactersIgnoringModifiers?.lowercased())
    }

    // MARK: Title bar

    private enum TitleBarPress {
        case none
        case pressed(NSEvent)
        /// macOS has the window, and may not tell when it lets go.
        case moving
    }

    private var titleBarPress = TitleBarPress.none

    /// With the canvas behind a transparent title bar, macOS does not zoom the window by itself.
    private func handleTitleBar(_ event: NSEvent) -> Bool {
        switch (event.type, titleBarPress) {
        case (.leftMouseDown, _):
            titleBarPress = .none
            guard canvasView.isTitleBar(canvasView.convert(event.locationInWindow, from: nil)) else { return false }
            titleBarPress = .pressed(event)
        case (.leftMouseDragged, .pressed(let start)):
            guard CanvasMetrics.isDrag(from: start.locationInWindow, to: event.locationInWindow) else { break }
            titleBarPress = .moving
            if !styleMask.contains(.fullScreen) { performDrag(with: start) }
        case (.leftMouseDragged, .moving):
            break
        case (.leftMouseUp, .pressed):
            titleBarPress = .none
            if event.clickCount == 2 { titleBarDoubleClicked() }
        case (.leftMouseUp, .moving):
            titleBarPress = .none
        default:
            return false
        }
        return true
    }

    /// Does what the person chose in System Settings.
    private func titleBarDoubleClicked() {
        guard !styleMask.contains(.fullScreen) else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "None": break
        case "Minimize": miniaturize(nil)
        // Fill or zoom. This window has no ideal size, so both take the whole screen, and the next one brings it back.
        default: zoom(nil)
        }
    }

    @objc func closeTerminal(_ sender: Any?) {
        onCloseTerminal?()
    }

    @objc func openFolder(_ sender: Any?) {
        onOpenFolder?()
    }

    @objc func switchProject(_ sender: Any?) {
        onSwitchProject?()
    }
}
