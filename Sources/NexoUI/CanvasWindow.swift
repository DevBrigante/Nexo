import AppKit
import NexoCanvas
import NexoProtocol

/// The only window of Nexo. The canvas takes all of it, even behind the three macOS buttons.
class CanvasWindow: NSWindow {
    let canvasView: CanvasView
    /// ⌘W closes the focused terminal, not the window.
    var onCloseTerminal: (() -> Void)?
    /// ⌘O
    var onOpenFolder: (() -> Void)?
    var onNewWorkspace: (() -> Void)?
    /// ⇧⌘O
    var onSwitchProject: (() -> Void)?
    var onOpenMarkdown: (() -> Void)?
    /// ⌘T. `nil` in a version that has no chats.
    var onNewChat: (() -> Void)?
    /// The red button asks to leave, and the window stays until that is decided.
    var onClose: (() -> Void)?
    /// Has the history of the layout, and who is next to whom.
    weak var controller: CanvasController?
    /// Who knows whether a new terminal asks what to open.
    weak var opener: OpenTerminalFlow?
    private var placingMacButtons = false
    private var macButtonsPending = false
    /// What the window may take, for tests. `nil` follows the screen it is on.
    private let fixedScreenArea: CGRect?
    private var isKey = false
    private var isMain = false
    private var isAppActive = NSApplication.shared.isActive

    init(channel: AppChannel = .current, screenArea: CGRect? = nil, notifications: NotificationCenter = .default) {
        fixedScreenArea = screenArea
        DisplayOptions.refresh()
        canvasView = CanvasView(theme: Theme(NSApplication.shared.effectiveAppearance), notifications: notifications)
        super.init(
            contentRect: CGRect(origin: .zero, size: Metrics.window),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = channel.name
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(sheetEnded), name: NSWindow.didEndSheetNotification, object: self
        )
        for (name, action) in [
            (NSApplication.didBecomeActiveNotification, #selector(appBecameActive)),
            (NSApplication.didResignActiveNotification, #selector(appResignedActive)),
        ] { notifications.addObserver(self, selector: action, name: name, object: nil) }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @objc private func displayOptionsChanged() {
        DisplayOptions.refresh()
        canvasView.apply(canvasView.theme)
    }

    /// Whoever asked for the sheet may have its answer before the sheet leaves.
    @objc private func sheetEnded() { canvasView.onIdle?() }

    // MARK: Keyboard

    /// Whether what is typed in the Mac comes to this window. It follows what macOS tells: asked in the middle of a change, it
    /// may still give the answer of before.
    var hasKeyboard: Bool { isKey && isMain && isAppActive }

    override func becomeKey() {
        super.becomeKey()
        isKey = true
        controller?.keyboardMoved()
    }

    override func resignKey() {
        super.resignKey()
        isKey = false
        controller?.keyboardMoved()
    }

    override func becomeMain() {
        super.becomeMain()
        isMain = true
        controller?.keyboardMoved()
    }

    override func resignMain() {
        super.resignMain()
        isMain = false
        controller?.keyboardMoved()
    }

    @objc private func appBecameActive() {
        isAppActive = true
        controller?.keyboardMoved()
    }

    @objc private func appResignedActive() {
        isAppActive = false
        controller?.keyboardMoved()
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        defer { controller?.keyboardMoved() }
        return super.makeFirstResponder(responder)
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
        let isNarrow = CanvasMetrics.isNarrow(windowView.bounds.width)
        let height = (isNarrow ? CanvasMetrics.narrowHeader : CanvasMetrics.header) / 2 + button.frame.height / 2
        container.frame = CGRect(
            x: 0, y: windowView.isFlipped ? 0 : windowView.bounds.height - height, width: windowView.bounds.width, height: height
        )
        titleBar.frame = container.bounds
        for (index, button) in macButtons.enumerated() {
            button.setFrameOrigin(CGPoint(
                x: (isNarrow ? B.narrowFirstCenterX : B.firstCenterX) + CGFloat(index) * B.spacing - button.frame.width / 2,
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
        if event.type == .keyDown { canvasView.keyIsOver() }
        // After everyone else: the views also set the cursor, and the canvas has the last word. During a drag it stays.
        if event.type == .mouseMoved || event.type == .leftMouseUp { canvasView.pointerMoved(event) }
    }

    /// Whether the event ends here, before any view sees it.
    func keeps(_ event: NSEvent) -> Bool {
        if [.leftMouseDown, .rightMouseDown, .keyDown].contains(event.type) { canvasView.onInput?() }
        if event.type == .leftMouseDown, zone(at: event.locationInWindow) != .canvas {
            // The release goes with it, even if the last move of the window never told of its own.
            titleBarPress = .none
            return false
        }
        if canvasView.handleTool(event) || handleTitleBar(event) { return true }
        let canvasPoint = canvasView.convert(event.locationInWindow, from: nil)
        if let gesture = PointerGesture(event, at: canvasPoint) { return canvasView.navigate(gesture, event: event) }
        guard event.type == .keyDown else { return false }
        if isCanvasShortcut(event) {
            canvasView.shortcutUsed()
            return true
        }
        return (firstResponder as? TerminalScreenView)?.takes(event) == true
    }

    // MARK: Commands

    @objc func zoomCanvasIn(_ sender: Any?) { change(.zoomIn) }
    @objc func zoomCanvasOut(_ sender: Any?) { change(.zoomOut) }
    @objc func showActualSize(_ sender: Any?) { change(.actualSize) }
    @objc func fitAll(_ sender: Any?) { change(.fitAll) }

    private func change(_ camera: CameraChange) {
        canvasView.shortcutUsed()
        canvasView.request(camera)
    }

    // Not `undo` and `redo`, which AppKit gives to whatever text is being edited.
    @objc func undoLayout(_ sender: Any?) { if let history = noteHistory { history.undo() } else { run { $0.undoLayout() } } }
    @objc func redoLayout(_ sender: Any?) { if let history = noteHistory { history.redo() } else { run { $0.redoLayout() } } }
    /// While the person writes in a note or to an agent, these are about that text.
    private var noteHistory: UndoManager? { noteText?.undoManager ?? (firstResponder as? ChatFieldTextView)?.undoManager }

    @objc func focusTerminalToTheLeft(_ sender: Any?) { run { $0.focusNeighbor(.left) } }
    @objc func focusTerminalToTheRight(_ sender: Any?) { run { $0.focusNeighbor(.right) } }
    @objc func focusTerminalAbove(_ sender: Any?) { run { $0.focusNeighbor(.up) } }
    @objc func focusTerminalBelow(_ sender: Any?) { run { $0.focusNeighbor(.down) } }
    @objc func toggleEnlargedTerminal(_ sender: Any?) { run { $0.toggleEnlargedFocused() } }
    @objc func returnFocusToCanvas(_ sender: Any?) { run { $0.returnFocusToCanvas() } }
    @objc func connectTerminal(_ sender: Any?) { run { $0.connectTerminal() } }
    @objc func showNoteOptions(_ sender: Any?) {
        // The menu bar works with the pointer and with the keys.
        let isFromKeyboard = NSApplication.shared.currentEvent?.type == .keyDown
        run { $0.noteInUse?.showOptions(fromKeyboard: isFromKeyboard) }
    }
    @objc func askWhatToOpen(_ sender: Any?) {
        canvasView.shortcutUsed()
        opener?.askAgain()
    }
    @objc func openMarkdown(_ sender: Any?) {
        canvasView.shortcutUsed()
        onOpenMarkdown?()
    }
    @objc func toggleNoteTask(_ sender: Any?) {
        canvasView.shortcutUsed()
        noteText?.toggleTask()
    }
    /// While the person writes in a note.
    private var noteText: NoteTextView? { firstResponder as? NoteTextView }

    @objc func groupTerminals(_ sender: Any?) { run { $0.groupSelection() } }

    @objc func openConversation(_ sender: Any?) {
        canvasView.shortcutUsed()
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID, canvasView.canOpenAgentConnectionPanel else { return }
        canvasView.onOpenConversation?(id)
    }

    @objc func toggleWorktreePanel(_ sender: Any?) {
        canvasView.shortcutUsed()
        if canvasView.canOpenWorktreePanel { canvasView.onToggleWorktreePanel?() }
    }

    @objc func toggleAgentConnectionPanel(_ sender: Any?) {
        canvasView.shortcutUsed()
        if canvasView.canOpenAgentConnectionPanel { canvasView.onToggleAgentConnectionPanel?() }
    }

    @objc func sendFeedback(_ sender: Any?) {
        canvasView.shortcutUsed()
        canvasView.openFeedback(fromButton: false)
    }

    @objc func performNoticeAction(_ sender: Any?) {
        canvasView.shortcutUsed()
        canvasView.visibleNoticeButton?.onClick?()
    }

    private func run(_ command: (CanvasController) -> Void) {
        canvasView.shortcutUsed()
        if let controller { command(controller) }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(zoomCanvasIn), #selector(zoomCanvasOut), #selector(showActualSize), #selector(fitAll):
            return canvasView.canMoveCamera
        case #selector(focusTerminalToTheLeft), #selector(focusTerminalToTheRight), #selector(focusTerminalAbove),
             #selector(focusTerminalBelow):
            return canvasView.takesCommands
        case #selector(toggleEnlargedTerminal):
            let enlarge = controller?.enlargesAnotherType == true ? "Ampliar item" : "Ampliar terminal"
            menuItem.title = canvasView.enlarged != nil ? "Voltar ao canvas" : enlarge
            return controller?.canToggleEnlarged == true
        case #selector(returnFocusToCanvas):
            return controller?.canReturnFocusToCanvas == true
        case #selector(showNoteOptions):
            return controller?.noteInUse?.hasOptions == true
        case #selector(openMarkdown):
            return onOpenMarkdown != nil && canvasView.takesCommands && controller?.isOnScreen == true
        case #selector(askWhatToOpen):
            guard let opener, !canvasView.isOpeningData else { return false }
            menuItem.state = opener.asksAlways ? .on : .off
            // What opens without the question is chosen in the question itself.
            menuItem.toolTip = opener.asksAlways ? "Para não perguntar mais, use “Abrir sempre assim” ao criar um terminal." : nil
            return !opener.asksAlways && canvasView.modal == nil
        case #selector(toggleNoteTask):
            return noteText?.isInTask == true
        case #selector(connectTerminal):
            return controller?.canConnectTerminal == true
        case #selector(groupTerminals):
            return controller?.canGroupSelection == true
        case #selector(openConversation):
            return canvasView.canOpenAgentConnectionPanel
        case #selector(undoLayout):
            return noteHistory?.canUndo ?? (controller?.canUndoLayout == true)
        case #selector(redoLayout):
            return noteHistory?.canRedo ?? (controller?.canRedoLayout == true)
        case #selector(openFolder), #selector(newWorkspace):
            return !canvasView.isOpeningData && canvasView.modal == nil && canvasView.loading?.isHidden != false
                && attachedSheet == nil && canvasView.openingView == nil
        case #selector(newChat):
            return onNewChat != nil && canvasView.canShowChat
        case #selector(switchProject):
            return canvasView.canSwitchProject
        case #selector(toggleWorktreePanel):
            return canvasView.canOpenWorktreePanel && canvasView.onToggleWorktreePanel != nil
        case #selector(toggleAgentConnectionPanel):
            return canvasView.canOpenAgentConnectionPanel && canvasView.onToggleAgentConnectionPanel != nil
        case #selector(sendFeedback):
            return canvasView.canOpenFeedback && canvasView.onOpenFeedback != nil
        case #selector(performNoticeAction):
            if let button = canvasView.visibleNoticeButton {
                menuItem.title = button.label.text
                return true
            }
            menuItem.title = "Ação do aviso"
            return false
        case #selector(closeTerminal):
            return panelInFront != nil || controller?.canCloseTerminal == true
        default:
            return super.validateMenuItem(menuItem)
        }
    }

    /// The menu takes these first. One that gets here was refused by it, and is still not for the program.
    private func isCanvasShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        if modifiers == [.command, .option], !event.modifierFlags.contains(.shift) { return Direction(event) != nil }
        let key = event.charactersIgnoringModifiers?.lowercased()
        return modifiers == .command && (["+", "=", "-", "0", "9", "z", "w", "v", "o"].contains(key) || key == "t" && onNewChat != nil)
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

    /// AppKit asks the window itself when it has no delegate.
    @objc func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose?()
        return false
    }

    /// Who has the keyboard in the app.
    var keyboardOwner: NSWindow? { NSApplication.shared.keyWindow }

    /// The window with the keyboard, when it is one of its own that ⌘W closes, such as the panel about the app. A sheet, or a
    /// window that has one, waits for an answer.
    static func panel(withKeyboard front: NSWindow?) -> NSWindow? {
        guard let front, !(front is CanvasWindow), front.sheetParent == nil, front.attachedSheet == nil,
              front.styleMask.contains(.closable) else { return nil }
        return front
    }

    /// AppKit still sends the commands here with it in front.
    private var panelInFront: NSWindow? { Self.panel(withKeyboard: keyboardOwner) }

    @objc func closeTerminal(_ sender: Any?) {
        if let panelInFront { return panelInFront.close() }
        canvasView.shortcutUsed()
        onCloseTerminal?()
    }

    @objc func openFolder(_ sender: Any?) {
        canvasView.shortcutUsed()
        onOpenFolder?()
    }

    @objc func newWorkspace(_ sender: Any?) {
        canvasView.shortcutUsed()
        onNewWorkspace?()
    }

    @objc func newChat(_ sender: Any?) {
        canvasView.shortcutUsed()
        onNewChat?()
    }

    @objc func switchProject(_ sender: Any?) {
        canvasView.shortcutUsed()
        onSwitchProject?()
    }
}
