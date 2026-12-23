import AppKit

/// The only window of Nexo. The canvas takes all of it, even behind the three macOS buttons.
final class CanvasWindow: NSWindow {
    let canvasView: CanvasView
    /// ⌘W closes the focused terminal, not the window.
    var onCloseTerminal: (() -> Void)?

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
    }

    override func sendEvent(_ event: NSEvent) {
        if !canvasView.handleDrag(event) { super.sendEvent(event) }
    }

    @objc func closeTerminal(_ sender: Any?) {
        onCloseTerminal?()
    }
}
