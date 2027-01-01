import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the desk, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
/// There is a single one, which shows one project at a time.
///
/// The frames and the preview are in document points, and the camera moves them. Everything else stays where it is.
final class CanvasView: NSView {
    /// The person drew this area for an element of this type, holding Option or not. In document points.
    var onDrawArea: ((CanvasElement, CGRect, Bool) -> Void)?
    /// `nil` when it turned off.
    var onToolChange: ((CanvasElement?) -> Void)?
    /// Whether the person may draw one of these now. Whoever says no also tells them why.
    var mayDraw: ((CanvasElement) -> Bool)?
    /// Where the drawing starts, in document points.
    var onStartDrawing: ((CGPoint) -> Void)?
    /// A click with the tool drew nothing, so the destination of that press is over.
    var onCancelDrawing: (() -> Void)?
    /// The frames moved or resized, also mid-gesture.
    var onFramesPlaced: (() -> Void)?
    /// The person clicked the empty canvas, and no element has the keyboard any more.
    var onEmptyClick: (() -> Void)?
    /// The person clicked an empty worktree area on the canvas.
    var onAreaClick: ((UUID) -> Void)?
    var onThemeChange: ((Theme) -> Void)?
    var onCamera: ((CameraChange) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?
    /// The person wants out of the enlarged element.
    var onLeaveEnlarged: (() -> Void)?
    /// The person clicked the workspace bar.
    var onTogglePanel: (() -> Void)?
    /// The person clicked the name of a project at the top.
    var onChooseProject: ((UUID) -> Void)?
    /// The person dismissed the workspace panel (Esc or click outside).
    var onDismissPanel: (() -> Void)?
    var onToggleSidebar: (() -> Void)?
    var onDismissSidebar: (() -> Void)?
    /// The person clicked the worktree bar.
    var onToggleWorktreePanel: (() -> Void)?
    /// The person dismissed the worktree panel (Esc or click outside).
    var onDismissWorktreePanel: (() -> Void)?
    /// Whether what the menu offers can be created now.
    var canCreate: ((CreateMenuView.Choice) -> Bool)?
    /// The person chose this in the menu. The tools of the canvas do not come here.
    var onCreate: ((CreateMenuView.Choice) -> Void)?
    /// The person clicked the search button.
    var onToggleSearch: (() -> Void)?
    /// The person dismissed the search modal (Esc, X or click outside).
    var onDismissSearch: (() -> Void)?
    /// The person clicked the map button.
    var onToggleMap: (() -> Void)?
    /// The person dismissed the map panel (Esc or X).
    var onDismissMap: (() -> Void)?
    /// The person opened "Conexão entre agentes…" from the Nexo menu.
    var onToggleAgentConnectionPanel: (() -> Void)?
    /// The person dismissed the panel at the side with Esc or a click outside.
    var onDismissSidePanel: (() -> Void)?
    /// This one left the canvas, whatever took it away.
    var onSidePanelGone: ((SidePanelHostView) -> Void)?
    /// The panel left the canvas, whatever took it away: the person, a question, or another card in its place.
    var onPanelGone: (() -> Void)?
    /// The same, of the one of the worktrees.
    var onWorktreePanelGone: (() -> Void)?
    /// The person pressed Esc while a slow folder was being read.
    var onCancelReading: (() -> Void)?
    /// Nothing is over the elements any more.
    var onUncover: (() -> Void)?
    /// What the person was in the middle of ended, done or cancelled. See `isBusy`.
    var onIdle: (() -> Void)?
    /// A press started to draw, move, resize or select.
    var onGesture: (() -> Void)?
    /// The person pressed something in the window, or used a command of the menu.
    var onInput: (() -> Void)?
    /// A key while the canvas has the keyboard.
    var onKey: ((CanvasKey) -> Void)?
    /// The person clicked this wire.
    var onWireClick: ((UUID) -> Void)?
    /// The person clicked the node of this group.
    var onGroupClick: ((UUID) -> Void)?
    /// They clicked the line from this terminal, which is connected from outside, to this group.
    var onGroupLineClick: ((_ terminal: UUID, _ group: UUID) -> Void)?
    /// The conversations of the groups that ended, for the menu, and the one that the person picked there.
    var keptConversations: (() -> [(id: UUID, title: String)])?
    var onOpenConversation: ((UUID) -> Void)?
    /// The person began to create something, which is what the welcome card asks for.
    var onStartCreating: (() -> Void)?
    /// The person pressed Esc with nothing over the welcome card.
    var onDismissWelcome: (() -> Void)?
    /// What the keyboard is on, for VoiceOver.
    var onAnnounce: ((String) -> Void)?
    /// Esc gave an element back the size it had.
    var onCancelResize: (() -> Void)?

    /// The person wants the canvas, or something that is on it, while a chat is in its place.
    var onLeaveChat: (() -> Void)?

    /// They want to tell something about Nexo. True when a button of the canvas asked for it, and not the menu bar.
    var onOpenFeedback: ((_ fromButton: Bool) -> Void)?

    let toolbar: ToolbarView
    let workspaceStrip: WorkspaceStrip
    var workspaceBar: WorkspaceBar { workspaceStrip.listButton }
    let worktreeBar: WorktreeBar
    /// Opens the menu of what can be created, and turns the tool off.
    let createButton: RailButton
    private(set) var createMenu: CreateMenuView?
    /// Opens the list of the projects beside the desk, and closes it.
    let spacesButton: RailButton
    let searchButton: RailButton
    let emptyCanvasView: EmptyCanvasView
    /// In the card of the map, while it is open.
    private(set) lazy var zoomControls = ZoomControls(theme: theme) { [weak self] in self?.request($0) }
    /// Shows while there are elements or empty areas and none is in view.
    private(set) var showItems: ActionButton?
    /// Shows while an element is enlarged.
    private(set) lazy var exitButton = ActionButton("Voltar ao canvas", icon: .back, style: .notice, theme: theme)
    /// The element that takes the whole canvas. The camera waits as it was.
    private(set) var enlarged: ElementFrameView?
    /// Of the enlarged element, in the document.
    private var savedFrame = CGRect.zero
    /// The name of the area of the enlarged element, above it. `nil` when there is none to tell, as without Git.
    private(set) var enlargedLabel: AreaView?
    private var enlargedArea: AreaDisplay?
    private(set) var camera = Camera()
    private(set) var theme: Theme
    private(set) var workspacePanel: WorkspacePanelHostView?
    /// Over the desk, and not a card: the person goes on working beside it, and from one project to another.
    private(set) var sidebar: WorkspaceSidebarHostView?
    private(set) var worktreePanel: WorktreePanelHostView?
    private(set) var searchPanel: SearchPanelHostView?
    private(set) var mapPanel: MapPanelHostView?
    private(set) var sidePanel: SidePanelHostView?
    var agentConnectionPanel: AgentConnectionPanelHostView? { sidePanel as? AgentConnectionPanelHostView }
    var wirePanel: WirePanelHostView? { sidePanel as? WirePanelHostView }
    var groupPanel: GroupPanelHostView? { sidePanel as? GroupPanelHostView }
    private(set) var areaViews: [AreaView] = []
    private(set) var wireViews: [WireView] = []
    private(set) var groupNodes: [GroupNodeView] = []
    private(set) var groupWires: [GroupWireView] = []
    /// The node that the keys of the canvas are for.
    var focusedGroup: UUID? {
        didSet { groupNodes.forEach { $0.hasRing = $0.group.id == focusedGroup } }
    }
    /// Over the desk, as the sidebar: the canvas goes on working around it.
    private(set) var welcomeView: WelcomeHostView?
    private var isWelcomeShown: Bool { welcomeView?.isHidden == false }
    private var welcomeHasKeyboard: Bool { welcomeView.map { window?.firstResponder === $0 } ?? false }
    private(set) var openingView: OpeningHostView?
    /// A chat in the place of the canvas, which waits behind it as it was.
    private(set) var chatPage: ChatPageView?
    private(set) var notice: NoticeView?
    private(set) var loading: LoadingView?
    /// The question or the form over everything else.
    private(set) var modal: ModalView?
    var dialog: DialogView? { modal as? DialogView }
    /// The terminal lifted above the dialog backdrop while a close question is about it.
    private(set) var highlightedFrame: TerminalFrameView?
    private(set) var preview: TerminalPreviewView?
    /// The stroke ended, and what goes in its place is being asked: it stays there until `releasePreview`.
    private(set) var isPreviewHeld = false
    private(set) var tip: TipView?
    /// What the element with the keyboard shows under it.
    private(set) var elementTools: NSView?
    /// The reminder the person has not answered yet.
    private(set) var dueReminder: DueReminderView?
    private weak var tipOwner: TerminalFrameView?
    /// All frames in logical drawing order (last is in front), even while one sits in `highlightedFrameLayer`.
    private var allFrames: [ElementFrameView] = []
    /// Area labels and empty boxes stay behind all frames.
    private let areasLayer = WorldView()
    /// Between terminals, and behind them.
    private let wiresLayer = WorldView()
    /// Only frames, so that reordering them does not disturb what sits above.
    private let framesLayer = WorldView()
    /// The nodes stay in reach, with the frame of a terminal in the same place or not.
    private let groupsLayer = WorldView()
    private let previewLayer = WorldView()
    /// From the top left one, clockwise.
    private let deskCorners: [DeskCorner]
    private let overlayLayer = LayerView()
    private let chatLayer = LayerView()
    // What may cover the rest has a level of its own, so that it does not matter which one comes first.
    private let noticeLayer = LayerView()
    private let reminderLayer = LayerView()
    private let loadingLayer = LayerView()
    private let panelLayer = LayerView()
    private let openingLayer = LayerView()
    private let backdropLayer: BackdropView
    private let highlightedFrameLayer = WorldView()
    private let dialogLayer = LayerView()
    private(set) lazy var arrange = ArrangeInteraction(canvas: self)
    private(set) lazy var wiring = WireInteraction(canvas: self)
    private(set) lazy var grouping = GroupInteraction(canvas: self)

    /// `notifications` is where macOS tells about the app.
    init(theme: Theme, notifications: NotificationCenter = .default) {
        self.theme = theme
        toolbar = ToolbarView(theme: theme)
        workspaceStrip = WorkspaceStrip(theme: theme)
        worktreeBar = WorktreeBar(theme: theme)
        createButton = RailButton(.plus, label: "Criar", theme: theme)
        createButton.setAccessibilityExpanded(false)
        spacesButton = RailButton(.home, label: "Projetos", help: "Mostrar a lista de projetos ao lado", theme: theme)
        spacesButton.setAccessibilityExpanded(false)
        searchButton = RailButton(
            .find, label: "Buscar no projeto", help: "Buscar terminais, worktrees e projetos", theme: theme
        )
        deskCorners = (0..<4).map { _ in DeskCorner(theme: theme) }
        emptyCanvasView = EmptyCanvasView(theme: theme)
        backdropLayer = BackdropView(theme: theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.window))
        wantsLayer = true
        addSubview(emptyCanvasView)
        // From the bottom to the top.
        let onDesk: [NSView] = [
            areasLayer, wiresLayer, framesLayer, groupsLayer, previewLayer, arrange.overlay, wiring.overlay,
        ]
        for view in onDesk + deskCorners { addSubview(view) }
        for layerView in [
            overlayLayer, chatLayer, noticeLayer, reminderLayer, loadingLayer, panelLayer, openingLayer, backdropLayer,
        ] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
        addSubview(highlightedFrameLayer)
        dialogLayer.frame = bounds
        dialogLayer.autoresizingMask = [.width, .height]
        addSubview(dialogLayer)
        for view in onDesk + [highlightedFrameLayer] { view.clipsToBounds = true }
        placeDesk()
        overlayLayer.addSubview(toolbar)
        overlayLayer.addSubview(workspaceStrip)
        overlayLayer.addSubview(worktreeBar)
        overlayLayer.addSubview(spacesButton)
        overlayLayer.addSubview(searchButton)
        overlayLayer.addSubview(createButton)
        overlayLayer.addSubview(exitButton)
        for view in [arrange.bar, arrange.countTag, arrange.sizeTag] { overlayLayer.addSubview(view) }
        exitButton.isHidden = true
        exitButton.onClick = { [weak self] in self?.onLeaveEnlarged?() }
        grouping.onClick = { [weak self] in self?.onGroupClick?($0) }
        zoomControls.show(scale: camera.scale)
        createButton.onClick = { [weak self] in self?.toggleCreateMenu() }
        toolbar.mapButton.onClick = { [weak self] in
            self?.leaveChat()
            self?.onToggleMap?()
        }
        toolbar.feedbackButton.onClick = { [weak self] in self?.openFeedback(fromButton: true) }
        toolbar.feedbackButton.onHover = { [weak self] in self?.showFeedbackTip($0) }
        workspaceBar.onClick = { [weak self] in self?.onTogglePanel?() }
        worktreeBar.onClick = { [weak self] in self?.onToggleWorktreePanel?() }
        workspaceStrip.onChoose = { [weak self] in self?.onChooseProject?($0) }
        workspaceStrip.onChange = { [weak self] in self?.placeHeader() }
        worktreeBar.onChange = { [weak self] in self?.placeHeader() }
        spacesButton.onClick = { [weak self] in self?.onToggleSidebar?() }
        searchButton.onClick = { [weak self] in self?.onToggleSearch?() }
        // The movement comes from the window. According to SwiftTerm, macOS 26 may add clicks nobody made when a tracking
        // area asks for it.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self
        ))
        // The gesture depends on the app being in front: without it, the release may never arrive.
        notifications.addObserver(
            self, selector: #selector(appLeftFront), name: NSApplication.didResignActiveNotification, object: nil
        )
        notifications.addObserver(
            self, selector: #selector(appCameToFront), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Desk

    var isNarrow: Bool { CanvasMetrics.isNarrow(bounds.width) }

    /// Where the elements show, in view points.
    var desk: CGRect {
        guard enlarged != nil, !isNarrow else { return CanvasMetrics.desk(in: bounds.size) }
        typealias D = Metrics.Desk
        return CGRect(
            x: D.marginWithoutRail, y: D.topWithoutRail, width: max(0, bounds.width - D.marginWithoutRail * 2),
            height: max(0, bounds.height - D.topWithoutRail - D.marginWithoutRail)
        )
    }

    private var rail: CGRect {
        CGRect(x: Metrics.Rail.x, y: desk.minY, width: Metrics.Rail.width, height: desk.height)
    }

    private var worlds: [WorldView] {
        [areasLayer, wiresLayer, framesLayer, groupsLayer, previewLayer, highlightedFrameLayer]
    }

    /// What the camera moves is cut at the edges of the desk, and the four corners go over it.
    private func placeDesk() {
        let desk = desk
        // The sidebar takes a part of it, and the desk itself stays.
        emptyCanvasView.frame = openDesk
        emptyCanvasView.isCompact = Metrics.WelcomeCard.isCompact(in: bounds.size)
        guard framesLayer.frame != desk || deskCorners[0].canvas != bounds else { return }
        for world in worlds {
            world.frame = desk
            world.show(shownCamera)
        }
        for overlay in [arrange.overlay, wiring.overlay] as [NSView] {
            overlay.frame = desk
            // In the same points as the canvas.
            overlay.bounds = desk
        }
        let side = min(Metrics.Desk.radius(in: bounds.width), desk.width / 2, desk.height / 2)
        for (index, corner) in deskCorners.enumerated() {
            let isRight = index == 1 || index == 2, isBottom = index > 1
            let place = CGRect(
                x: isRight ? desk.maxX - side : desk.minX, y: isBottom ? desk.maxY - side : desk.minY, width: side, height: side
            )
            corner.place(at: place, of: desk, in: bounds)
        }
        loading?.frame = desk
        needsDisplay = true
    }

    // MARK: Frames

    /// In drawing order: the last one is in front.
    var elementViews: [ElementFrameView] {
        get { allFrames }
        // Replacing the list reorders without taking any view out of the window, so the keyboard and the current drag go on.
        set {
            allFrames = newValue
            if let highlighted = highlightedFrame, !newValue.contains(where: { $0 === highlighted }) {
                highlighted.isDialogTarget = false
                highlighted.removeFromSuperview()
                highlightedFrame = nil
            }
            syncDialogHighlight()
            framesLayer.stage.subviews = newValue.filter { $0 !== highlightedFrame }
            takeLostKeyboard()
            if !arrange.hasItsElements || !wiring.hasItsElements { cancelArranging() }
            newValue.forEach { $0.show(scale: shownCamera.scale) }
            for view in newValue where view.moreActions == nil {
                view.moreActions = { [weak self, id = view.elementID] in self?.wiring.actions(from: id) ?? [] }
                view.onFocusChange = { [weak self] in
                    self?.wiring.refresh()
                    self?.placeElementTools()
                }
            }
            hideOtherFrames()
            placeWires()
            updateChromeVisibility()
            contentChanged()
            updateShowItems()
        }
    }

    func elementView(_ id: UUID) -> ElementFrameView? { elementViews.first { $0.elementID == id } }

    /// The ones the service knows. Replacing them leaves the other elements behind them, until the next order.
    var frameViews: [TerminalFrameView] {
        get { elementViews.compactMap { $0 as? TerminalFrameView } }
        set { elementViews = elementViews.filter { !($0 is TerminalFrameView) } + newValue }
    }

    func frameView(_ id: TerminalID) -> TerminalFrameView? { frameViews.first { $0.id == id } }

    /// Whether what the person types is for what is inside an element.
    var isKeyboardInElement: Bool {
        guard let view = window?.firstResponder as? NSView else { return false }
        return elementViews.contains { view.isDescendant(of: $0.content) }
    }

    /// Puts these frames in these places of the document.
    func place(_ frames: [UUID: CGRect]) {
        for view in elementViews {
            if let frame = frames[view.elementID] { view.frame = frame }
        }
        for node in groupNodes {
            if let frame = frames[node.group.id] { node.frame = frame }
        }
        placeWires()
        onFramesPlaced?()
        contentChanged()
        // The X may still be under the pointer, in another place.
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    /// Updates the worktree area labels and empty boxes behind the frames.
    func show(areas: [AreaDisplay]) {
        let existing = Dictionary(uniqueKeysWithValues: areaViews.map { ($0.areaID, $0) })
        let updated: [AreaView] = areas.map { display in
            if let view = existing[display.id] {
                view.showsEmptyContent = showsEmptyContent
                view.update(display)
                return view
            }
            return AreaView(display, theme: theme, showsEmptyContent: showsEmptyContent)
        }
        areaViews = updated
        areasLayer.stage.subviews = updated
        updateChromeVisibility()
        updateShowItems()
    }

    /// Updates the wires between the terminals.
    func show(wires: [WireDisplay]) {
        guard wires != wireViews.map(\.display) else { return }
        let existing = Dictionary(uniqueKeysWithValues: wireViews.map { ($0.display.wire.id, $0) })
        wireViews = wires.map { display in
            if let view = existing[display.wire.id] {
                view.update(display)
                return view
            }
            let view = WireView(display, theme: theme)
            view.onClick = { [weak self] in self?.onWireClick?(display.wire.id) }
            view.isCovered = { [weak self] in self?.isCovered != false }
            return view
        }
        wiresLayer.stage.subviews = groupWires + wireViews
        placeWires()
        contentChanged()
    }

    /// Updates the groups. `joining` is the line that the person pulled to one of them, and has not confirmed.
    func show(groups: [GroupDisplay], joining: (terminal: UUID, group: UUID)?) {
        guard !groups.isEmpty || !groupNodes.isEmpty else { return }
        let existing = Dictionary(uniqueKeysWithValues: groupNodes.map { ($0.group.id, $0) })
        groupNodes = groups.map { group in
            let node = existing[group.id] ?? newNode(of: group)
            node.update(group)
            // The one in the hand of the person stays there, and the release says where it goes.
            if grouping.moving != group.id, node.frame != group.frame { node.frame = group.frame }
            return node
        }
        groupsLayer.stage.subviews = groupNodes
        if groupNode(focusedGroup) == nil { focusedGroup = nil }
        if !grouping.hasItsNode || !wiring.hasItsElements { cancelArranging() }
        showLines(of: groups, joining: joining)
        placeWires()
        wiring.targetsChanged()
        contentChanged()
        updateShowItems()
    }

    private func newNode(of group: GroupDisplay) -> GroupNodeView {
        let node = GroupNodeView(group, theme: theme)
        // Of VoiceOver. The pointer comes through `grouping`.
        node.onClick = { [weak self] in self?.onGroupClick?(group.id) }
        node.isCovered = { [weak self] in self?.isCovered != false }
        return node
    }

    private func showLines(of groups: [GroupDisplay], joining: (terminal: UUID, group: UUID)?) {
        var before = groupWires
        func wire(_ line: GroupDisplay.Line?, from terminal: UUID, to group: GroupDisplay) -> GroupWireView {
            if let place = before.firstIndex(where: { $0.group == group.id && $0.terminal == terminal }) {
                let view = before.remove(at: place)
                view.update(line, in: group)
                return view
            }
            let view = GroupWireView(line, from: terminal, to: group, theme: theme)
            view.onClick = { [weak self] in self?.onGroupLineClick?(terminal, group.id) }
            view.isCovered = { [weak self] in self?.isCovered != false }
            return view
        }
        groupWires = groups.flatMap { group in
            let pulled = joining.flatMap { $0.group == group.id ? $0.terminal : nil }
            // One that was already there shows as it would be.
            return group.lines.filter { $0.terminal != pulled }.map { wire($0, from: $0.terminal, to: group) }
                + (pulled.map { [wire(nil, from: $0, to: group)] } ?? [])
        }
        wiresLayer.stage.subviews = groupWires + wireViews
    }

    func groupNode(_ id: UUID?) -> GroupNodeView? { groupNodes.first { $0.group.id == id } }

    /// Each one goes where its two ends are now, also in the middle of a gesture.
    private func placeWires() {
        guard !wireViews.isEmpty || !groupWires.isEmpty else { return }
        let frames = Dictionary(uniqueKeysWithValues: elementViews.map { ($0.elementID, documentFrame(of: $0)) })
        for view in groupWires {
            let node = groupNode(view.group), terminal = frames[view.terminal]
            view.place(
                node.flatMap { node in terminal.map { CanvasGroup.path(from: $0, to: node.frame) } }, scale: camera.scale
            )
        }
        for view in wireViews {
            let wire = view.display.wire
            guard let source = frames[wire.source], let target = frames[wire.target] else {
                view.place(nil, scale: camera.scale)
                continue
            }
            view.place(wire.curve.fitted(from: source, to: target).path(from: source, to: target), scale: camera.scale)
        }
    }

    /// Where a frame is in the document, also while the element takes the whole canvas.
    func documentFrame(of frameView: ElementFrameView) -> CGRect {
        frameView === enlarged ? savedFrame : frameView.frame
    }

    /// Where a frame is on the canvas, in view points.
    func shownFrame(of frameView: ElementFrameView) -> CGRect { convert(frameView.bounds, from: frameView) }

    /// The same, of an area of the document.
    func shown(_ area: CGRect) -> CGRect { shownCamera.toView(area) }
    func shownPoint(_ point: CGPoint) -> CGPoint { shown(CGRect(origin: point, size: .zero)).origin }

    /// Something came or left under the pointer, which may not move for a while.
    private func contentChanged() {
        placeElementTools()
        layoutSubtreeIfNeeded()
        arrange.refresh()
        wiring.refresh()
        elementViews.forEach { $0.updateHover() }
        updateCursor()
    }

    /// Under the element, or as near as it still shows whole.
    private func placeElementTools() {
        let view = modal == nil && enlarged == nil && chatPage == nil ? elementViews.first(where: \.isFocused) : nil
        let tools = view?.toolsBelow
        if tools !== elementTools {
            elementTools?.removeFromSuperview()
            elementTools = tools
            if let tools { overlayLayer.addSubview(tools, positioned: .below, relativeTo: sidebar ?? toolbar) }
        }
        guard let view, let tools else { return }
        typealias T = Metrics.NoteTools
        let area = shownFrame(of: view), size = tools.frame.size
        tools.isHidden = !area.intersects(desk)
        tools.frame.origin = CGPoint(
            x: max(desk.minX + T.margin, min(area.minX, desk.maxX - T.margin - size.width)).rounded(),
            y: max(desk.minY + T.margin, min(area.maxY + T.gap, desk.maxY - T.margin - size.height)).rounded()
        )
    }

    func showTip(for frameView: TerminalFrameView, _ visible: Bool) {
        // The X the pointer left may only say so after the tip already belongs to another.
        guard visible || tipOwner === frameView else { return }
        tip?.removeFromSuperview()
        tip = nil
        tipOwner = visible ? frameView : nil
        guard visible else { return }
        let newTip = TipView(theme: theme)
        let closeFrame = convert(frameView.closeButton.bounds, from: frameView.closeButton)
        let distance = Metrics.TerminalFrame.tipBelowClose, end = closeFrame.midX + Metrics.TerminalFrame.tipOverhang
        newTip.frame.origin.x = max(min(end, bounds.width) - newTip.frame.width, 0)
        newTip.frame.origin.y = closeFrame.midY + distance
        if newTip.frame.maxY > bounds.height { newTip.frame.origin.y = closeFrame.midY - distance - newTip.frame.height }
        overlayLayer.addSubview(newTip)
        tip = newTip
    }

    /// The tip of the button of the feedback, beside it.
    private(set) var feedbackTip: TipView?

    private func showFeedbackTip(_ isShown: Bool) {
        feedbackTip?.removeFromSuperview()
        feedbackTip = nil
        let button = toolbar.feedbackButton
        guard isShown, !toolbar.isHidden, modal == nil else { return }
        let newTip = TipView(button.accessibilityLabel() ?? "", theme: theme), place = convert(button.bounds, from: button)
        newTip.frame.origin = CGPoint(x: place.maxX + Metrics.Rail.tipGap, y: place.midY - newTip.frame.height / 2)
        overlayLayer.addSubview(newTip)
        feedbackTip = newTip
    }

    /// The form is on the screen.
    var isFeedbackOpen = false {
        didSet { toolbar.feedbackButton.isOpen = isFeedbackOpen }
    }

    /// Where VoiceOver goes on from once the form is gone. In a narrow window the button that creates is what opened it.
    func returnToFeedbackButton() {
        guard modal == nil else { return }
        let button = toolbar.isHidden ? createButton : toolbar.feedbackButton
        if !button.isHidden { NSAccessibility.post(element: button, notification: .focusedUIElementChanged) }
    }

    /// Nothing on the canvas has to be there for this: also in the first use, and with an element enlarged.
    var canOpenFeedback: Bool {
        !isOpeningData && modal == nil && openingView == nil && loading?.isHidden != false && window?.attachedSheet == nil
    }

    func openFeedback(fromButton: Bool) {
        if canOpenFeedback { onOpenFeedback?(fromButton) }
    }

    /// The window as the person sees it, without its three buttons. It is drawn again by Nexo itself, and asks macOS for no
    /// permission.
    func picture() -> Picture? {
        layoutSubtreeIfNeeded()
        guard !bounds.isEmpty, let shown = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: shown)
        return shown.cgImage.map { Picture(image: $0) }
    }

    /// Takes away everything that belongs to a project, and what the person was in the middle of doing in it. Not even
    /// the rest of a scroll, or a key, gets to the next one.
    func clear() {
        window?.makeFirstResponder(self)
        show(panel: nil)
        show(worktreePanel: nil)
        show(searchPanel: nil)
        show(mapPanel: nil)
        show(sidePanel: nil)
        show(enlarged: nil)
        isContentDrag = false
        cancelGestures()
        cancelArranging()
        deactivateTool()
        show(areas: [])
        show(wires: [])
        show(groups: [], joining: nil)
        elementViews = []
        show(selection: [], canUndo: false)
    }

    func show(selection: Set<UUID>, canUndo: Bool) {
        arrange.show(selection: selection, canUndo: canUndo)
        contentChanged()
    }

    // MARK: Enlarged element

    /// Fills the canvas with this element, or brings the canvas back as it was. The frame stays in its layer: a terminal
    /// view that leaves the window ends.
    func show(enlarged id: UUID?) {
        let replacement = id.flatMap(elementView)
        guard replacement !== enlarged else { return }
        cancelGestures()
        cancelArranging()
        deactivateTool()
        show(panel: nil)
        show(worktreePanel: nil)
        show(searchPanel: nil)
        show(mapPanel: nil)
        show(sidePanel: nil)
        enlarged?.frame = savedFrame
        enlarged?.isEnlarged = false
        enlarged = replacement
        if let replacement {
            savedFrame = replacement.frame
            replacement.isEnlarged = true
        }
        ignoresSecondClick = true
        enlargedArea = nil
        updateChromeVisibility()
        hideOtherFrames()
        syncDialogHighlight()
        applyCamera()
        placeEnlarged()
        contentChanged()
        // Buttons went from under the pointer, or came back to where it no longer is, and macOS tells of neither.
        elementViews.forEach { $0.findPointer() }
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    /// What the canvas shows above the elements of this area, while one of them is enlarged.
    func show(enlargedArea replacement: AreaDisplay?) {
        enlargedArea = enlarged == nil ? nil : replacement
        placeEnlargedLabel()
    }

    var isOpeningData = false { didSet { updateChromeVisibility() } }

    private func updateChromeVisibility() {
        let hasDesk = !isOpeningData && enlarged == nil, showCanvasChrome = hasDesk && chatPage == nil
        let hidesRail = !hasDesk || isNarrow
        if toolbar.isHidden != hidesRail { needsDisplay = true }
        toolbar.isHidden = hidesRail
        if hidesRail || modal != nil { showFeedbackTip(false) }
        showSidebar(isHidden: hidesRail)
        // The sidebar says the same, and more.
        workspaceStrip.isHidden = !showCanvasChrome || isSidebarShown
        worktreeBar.isHidden = !showCanvasChrome || !hasWorktrees
        spacesButton.isHidden = toolbar.isHidden
        searchButton.isHidden = toolbar.isHidden
        // In a narrow window the top is of the chat.
        createButton.isHidden = chatPage == nil ? !hasDesk : hidesRail
        framesLayer.isHidden = chatPage != nil
        previewLayer.isHidden = chatPage != nil
        loading?.isHidden = chatPage != nil
        // Each one shows and hides by itself, and knows nothing of a chat over it.
        for view in [arrange.bar, arrange.overlay, wiring.overlay] as [NSView] { view.alphaValue = chatPage == nil ? 1 : 0 }
        areasLayer.isHidden = !showCanvasChrome || (modal as? DialogView)?.hidesAreas == true
        wiresLayer.isHidden = areasLayer.isHidden
        groupsLayer.isHidden = areasLayer.isHidden
        placeDesk()
        exitButton.isHidden = enlarged == nil
        enlargedLabel?.isHidden = exitButton.isHidden
        emptyCanvasView.isHidden = !showCanvasChrome || !elementViews.isEmpty || !areaViews.isEmpty || isToolActive
            || dialog?.allowsProjectSwitch == true || welcomeView != nil
        showWelcome(isHidden: !showCanvasChrome)
        placeChatPage()
        placeFocusOutline()
    }

    /// Whether the canvas is of a project, which may have branches and worktrees.
    var hasWorktrees = true {
        didSet {
            guard hasWorktrees != oldValue else { return }
            show(createMenu: false)
            updateChromeVisibility()
            placeHeader()
        }
    }

    private func hideOtherFrames() {
        elementViews.forEach { $0.isHidden = enlarged != nil && $0 !== enlarged }
    }

    private func placeEnlarged() {
        typealias E = Metrics.Enlarged
        exitButton.frame = CGRect(
            origin: isNarrow ? E.narrowExit : E.exit,
            size: CGSize(width: exitButton.smallWidth, height: Metrics.Button.smallHeight)
        )
        enlarged?.frame = isNarrow ? desk : desk.insetBy(dx: E.margin, dy: E.margin)
        placeEnlargedLabel()
        modal?.needsLayout = true
    }

    /// The same label as on the canvas, at its real size and never over the button.
    private func placeEnlargedLabel() {
        typealias E = Metrics.Enlarged
        guard let enlargedArea else {
            enlargedLabel?.removeFromSuperview()
            enlargedLabel = nil
            return
        }
        // The label has its icon a little after its start.
        let start = exitButton.frame.maxX + E.labelGap - Metrics.Area.labelX
        let end = bounds.maxX - (isNarrow ? Metrics.WorktreeBar.narrowMargin : Metrics.WorktreeBar.margin)
        let display = AreaDisplay(
            id: enlargedArea.id, title: enlargedArea.title, isDetached: enlargedArea.isDetached, folder: "",
            areaFrame: CGRect(
                x: start, y: (isNarrow ? E.narrowLabelY : E.labelY) + CanvasMetrics.areaLabel, width: max(0, end - start),
                height: 0
            ),
            isEmpty: false, isHighlighted: true, isActive: true
        )
        let label = enlargedLabel ?? AreaView(display, theme: theme, showsEmptyContent: false)
        if label === enlargedLabel {
            label.update(display)
        } else {
            label.isHidden = exitButton.isHidden
            overlayLayer.addSubview(label)
            enlargedLabel = label
        }
        // It ends where the branch does on the canvas.
        label.frame.origin.x += max(0, label.frame.width - label.nameEnd)
    }

    // MARK: Sidebar

    /// It waits out of view while the window is narrow, or while there is no desk for it to be beside.
    var isSidebarShown: Bool { sidebar?.isHidden == false }
    var sidebarHasKeyboard: Bool { sidebar?.hasKeyboard == true }

    /// Where the desk starts to show beside the sidebar. `nil` without one. An enlarged element hides the sidebar, and what is
    /// brought into view meanwhile has to be clear of it once the canvas is back.
    var openDeskStart: CGFloat? {
        guard sidebar != nil, !isNarrow else { return nil }
        return WorkspaceSidebarHostView.frame(in: bounds).maxX + Metrics.WorkspaceSidebar.gapAfter
    }

    /// The desk without what the sidebar covers. What is on the desk does not move because of it, only what is over the desk.
    /// What the person asks to see goes here.
    var openDesk: CGRect { isSidebarShown ? CanvasMetrics.desk(in: bounds.size, from: openDeskStart) : desk }

    func show(sidebar replacement: WorkspaceSidebarHostView?) {
        guard replacement !== sidebar else { return }
        let hadKeyboard = sidebarHasKeyboard
        ignoresSecondClick = true
        sidebar?.removeFromSuperview()
        sidebar = replacement
        spacesButton.isOpen = replacement != nil
        spacesButton.setAccessibilityExpanded(replacement != nil)
        if let replacement {
            // Above what is over the desk, and below the buttons and what opens from them.
            overlayLayer.addSubview(replacement, positioned: .below, relativeTo: toolbar)
            replacement.place(in: bounds)
        }
        updateChromeVisibility()
        cancelGesturesOfGoneCards()
        placePanelAndNotice()
        placeShowItems()
        takeLostKeyboard()
        contentChanged()
        elementViews.forEach { $0.findPointer() }
        if hadKeyboard, !hasCard { uncover() }
        restoreWelcomeFocus()
    }

    private func showSidebar(isHidden: Bool) {
        guard let sidebar, sidebar.isHidden != isHidden else { return }
        let hadKeyboard = sidebar.hasKeyboard
        sidebar.isHidden = isHidden
        if hadKeyboard { window?.makeFirstResponder(self) }
        cancelGesturesOfGoneCards()
    }

    /// The person chose something in it, and goes on with what is on the desk.
    func leaveSidebar() {
        guard sidebarHasKeyboard else { return }
        window?.makeFirstResponder(self)
        if !hasCard { uncover() }
        restoreWelcomeFocus()
    }

    // MARK: Chat

    /// Puts a chat in the place of the canvas, or brings the canvas back as it was.
    func show(chatPage replacement: ChatPageView?) {
        guard replacement !== chatPage else { return }
        ignoresSecondClick = true
        if chatPage == nil {
            cancelGestures()
            cancelArranging()
            deactivateTool()
            show(mapPanel: nil)
        }
        chatPage?.removeFromSuperview()
        chatPage = replacement
        if let replacement {
            replacement.onFieldMoved = { [weak self] in self?.placePanelAndNotice() }
            chatLayer.addSubview(replacement)
        }
        updateChromeVisibility()
        cancelGesturesOfGoneCards()
        if let replacement {
            placeChatPage()
            replacement.layoutSubtreeIfNeeded()
            if !hasCard { replacement.takeKeyboard() }
        } else {
            takeLostKeyboard()
            if !hasCard { onUncover?() }
            restoreWelcomeFocus()
        }
        placePanelAndNotice()
        contentChanged()
        elementViews.forEach { $0.findPointer() }
        updateShowItems()
    }

    private func placeChatPage() { chatPage?.place(in: bounds, desk: openDesk, isNarrow: isNarrow) }

    /// What the person asked for is on the canvas.
    private func leaveChat() { if chatPage != nil { onLeaveChat?() } }

    /// Nothing is over the chat or the elements any more, and whichever of them is there has the keyboard back.
    private func uncover() {
        if let chatPage { chatPage.takeKeyboard() } else { onUncover?() }
    }

    // MARK: Camera

    func show(_ camera: Camera) {
        self.camera = camera
        applyCamera()
        placeWires()
        zoomControls.show(scale: camera.scale)
        contentChanged()
        // The X is still under the pointer, in another place.
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    private func applyCamera() {
        worlds.forEach { $0.show(shownCamera) }
        elementViews.forEach { $0.show(scale: shownCamera.scale) }
        modal?.needsLayout = true
        // The desk itself stays as it is.
        if !arrange.previousPlaces.isEmpty { needsDisplay = true }
    }

    /// An enlarged element shows at its real size.
    private var shownCamera: Camera {
        enlarged == nil ? camera.aligned(toPixelsPerPoint: window?.backingScaleFactor ?? 1) : Camera()
    }

    /// Behind something the person has to leave first. The menu still works then, and nothing it does may reach the elements.
    var isCovered: Bool { holdsElements || window?.attachedSheet != nil }

    /// In the middle of something that a question would cancel: moving, resizing, selecting or joining elements, drawing one,
    /// selecting text, or going to another project.
    var isBusy: Bool {
        isArranging || isDrawing || isToolActive || isContentDrag || isChangingWorkspace || wiring.isChoosing
    }
    private var wasBusy = false

    /// The choice of a terminal with the keyboard started or ended.
    func wiringChanged() { busyMayHaveChanged() }

    private func busyMayHaveChanged() {
        let ended = wasBusy && !isBusy
        wasBusy = isBusy
        if ended { onIdle?() }
    }

    /// Neither while drawing, moving or resizing, which would slip from under the pointer, nor while covered.
    private var takesGestures: Bool {
        if case .drawing = press { return false }
        // The panel leaves most of the canvas in view.
        return !isOpeningData && !isArranging && modal == nil && loading == nil && searchPanel == nil && openingView == nil
            && chatPage == nil && window?.attachedSheet == nil
    }

    /// Zoom and fit, also from the menu.
    var canMoveCamera: Bool { takesGestures && enlarged == nil }
    /// Whether the commands about the elements work: the tool, undo and redo, and going from one to another. The panels
    /// take keys of their own.
    var takesCommands: Bool {
        canMoveCamera && workspacePanel == nil && worktreePanel == nil && searchPanel == nil && sidePanel == nil
            && createMenu == nil && !wiring.isChoosing
    }
    /// Whether there is another canvas to go to, which is so as soon as the data is open.
    var hasProjects = false
    var canSwitchProject: Bool {
        hasProjects && (modal == nil || dialog?.allowsProjectSwitch == true) && openingView == nil && loading?.isHidden != false && window?.attachedSheet == nil
    }
    var canOpenWorktreePanel: Bool {
        hasWorktrees && !isOpeningData && modal == nil && openingView == nil && loading?.isHidden != false && enlarged == nil
            && chatPage == nil && window?.attachedSheet == nil
    }
    var canShowChat: Bool { !isOpeningData && modal == nil && openingView == nil && window?.attachedSheet == nil }
    var canOpenSearchPanel: Bool {
        !isOpeningData && modal == nil && openingView == nil && loading?.isHidden != false && enlarged == nil
            && window?.attachedSheet == nil
    }
    var canOpenMapPanel: Bool {
        !isOpeningData && modal == nil && openingView == nil && loading?.isHidden != false && enlarged == nil
            && window?.attachedSheet == nil
    }
    var canOpenAgentConnectionPanel: Bool {
        !isOpeningData && modal == nil && openingView == nil && loading?.isHidden != false && enlarged == nil
            && window?.attachedSheet == nil
    }
    var visibleNoticeButton: ActionButton? {
        guard modal == nil, loading?.isHidden != false, openingView == nil, searchPanel == nil, workspacePanel == nil, worktreePanel == nil,
              sidePanel == nil, createMenu == nil, window?.attachedSheet == nil else { return nil }
        return notice?.button ?? dueReminder?.doneButton
    }

    /// The modal view when it has scrollable content of its own.
    private var modalCard: NSView? {
        guard let modal else { return nil }
        if let dialog = modal as? DialogView { return dialog.scrollArea != nil ? dialog : nil }
        return modal
    }

    /// What has a list of its own, the one on top first. A question without a list has nothing to scroll.
    private var cards: [NSView] {
        let cards: [NSView?] = [
            modalCard, openingView, searchPanel, workspacePanel, worktreePanel, sidePanel, createMenu, mapPanel,
            isSidebarShown ? sidebar : nil, isWelcomeShown ? welcomeView : nil,
            // It has all of the window, and the others are over it.
            chatPage,
        ]
        return cards.compactMap { $0 }
    }

    /// The one that shows here.
    func card(at point: CGPoint) -> NSView? { cards.first { $0.frame.contains(point) } }

    func request(_ change: CameraChange) {
        if canMoveCamera { onCamera?(change) }
    }

    private var scrolling = ScrollGesture()
    private var pinching = ScrollGesture()
    /// Of the card that has the scroll, when it started over one.
    private weak var scrolledList: NSScrollView?

    /// Returns whether the gesture ends here. Otherwise it is for the card under the pointer, and AppKit takes it there.
    @discardableResult
    func navigate(_ gesture: PointerGesture, event: NSEvent? = nil) -> Bool {
        switch gesture.kind {
        case .scroll(let delta):
            switch scrolling.target(for: gesture, pick: { startScroll(at: gesture.point) }) {
            case .canvas: request(.pan(delta))
            case .element(let id):
                guard takesGestures, let view = elementView(id) else { break }
                let scale = shownCamera.scale, shown = CGSize(width: delta.width / scale, height: delta.height / scale)
                view.scroll(by: shown, at: view.convert(gesture.point, from: self))
            case .card(let card): return keep(gesture, event, in: card)
            case nil: break
            }
        case .magnify(let factor):
            switch pinching.target(for: gesture, pick: { startOnCard(at: gesture.point) ?? .canvas }) {
            case .card(let card): return keep(gesture, event, in: card)
            case .canvas, .element: request(.zoom(factor, at: gesture.point))
            case nil: break
            }
        }
        // What is left of a gesture that found the camera held does not move it later.
        if !takesGestures { cancelGestures() }
        return true
    }

    /// A gesture that started on a card is of that card until the inertia ends. Out of it, only its list goes on hearing of
    /// the movement: neither an element nor the camera gets any of it.
    private func keep(_ gesture: PointerGesture, _ event: NSEvent?, in card: NSView) -> Bool {
        guard modal == nil || modal === card else {
            settleList()
            cancelGestures()
            return true
        }
        if self.card(at: gesture.point) === card { return false }
        guard case .scroll = gesture.kind, let event else { return true }
        scrolledList?.scrollWheel(with: event)
        if !gesture.momentum.isDisjoint(with: [.ended, .cancelled]) { settleList() }
        return true
    }

    /// Nobody else brings the list back if it was past its start or its end when the gesture finished out of it.
    private func settleList() {
        guard let scrolledList else { return }
        let content = scrolledList.contentView, inside = content.constrainBoundsRect(content.bounds)
        guard inside.origin != content.bounds.origin else { return }
        content.scroll(to: inside.origin)
        scrolledList.reflectScrolledClipView(content)
    }

    /// `nil` when there is no card here, or a question without a list is over all of them.
    private func startOnCard(at point: CGPoint) -> ScrollTarget? {
        if modal != nil { return modalCard.flatMap { $0.frame.contains(point) ? .card($0) : nil } }
        return card(at: point).map(ScrollTarget.card)
    }

    private func list(in view: NSView, at point: CGPoint) -> NSScrollView? {
        if let list = view as? NSScrollView { return convert(list.bounds, from: list).contains(point) ? list : nil }
        for child in view.subviews {
            if let found = list(in: child, at: point) { return found }
        }
        return nil
    }

    private func startScroll(at point: CGPoint) -> ScrollTarget? {
        if let target = startOnCard(at: point) {
            scrolledList = card(at: point).flatMap { list(in: $0, at: point) }
            return target
        }
        let found = view(at: point), under = elementViews.first { found?.isDescendant(of: $0) == true }
        let takesScroll = enlarged == nil ? under?.isFocused == true : under === enlarged
        guard let under, takesScroll else { return enlarged == nil ? .canvas : nil }
        under.beginScroll()
        return .element(under.elementID)
    }

    private func cancelGestures() {
        scrolling.cancel()
        pinching.cancel()
    }

    /// What is left of a gesture that started on a card goes to nobody once the card leaves, even if another like it comes.
    private func cancelGesturesOfGoneCards() {
        let cards = cards
        func isGone(_ target: ScrollTarget?) -> Bool {
            if case .card(let card)? = target { !cards.contains(card) } else { false }
        }
        if isGone(scrolling.target) { scrolling.cancel() }
        if isGone(pinching.target) { pinching.cancel() }
    }

    /// The part of the document in view.
    var visibleArea: CGRect { camera.toDocument(desk) }

    private var pendingShowItems: Task<Void, Never>?

    /// The button leaves as soon as an item shows, and comes only once everything stops.
    private func updateShowItems() {
        pendingShowItems?.cancel()
        pendingShowItems = nil
        let itemFrames = elementViews.map(\.frame) + areaViews.filter(\.isEmpty).map(\.areaFrame) + groupNodes.map(\.frame)
        let count = itemFrames.count
        let isAway = enlarged == nil && chatPage == nil && count > 0
            && !itemFrames.contains { camera.shows($0, in: desk) }
        let text = count == 1 ? "Mostrar o item do canvas" : "Mostrar os \(count) itens do canvas"
        if isAway, showItems?.label.text == text { return }
        let hadButton = showItems != nil
        showItems?.removeFromSuperview()
        showItems = nil
        if hadButton { contentChanged() }
        guard isAway else { return }
        if hadButton { return addShowItems(text) }
        pendingShowItems = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self?.addShowItems(text) }
        }
    }

    private func addShowItems(_ text: String) {
        let button = ActionButton(text, style: .canvasPrimary, theme: theme)
        button.label.font = Fonts.strongControl
        button.onClick = { [weak self] in self?.request(.fitAll) }
        overlayLayer.addSubview(button, positioned: .below, relativeTo: sidebar ?? toolbar)
        showItems = button
        placeShowItems()
        contentChanged()
    }

    private func placeShowItems() {
        guard let showItems else { return }
        let width = showItems.label.naturalWidth + Metrics.Button.padding * 2, height = Metrics.Button.height
        showItems.frame = CGRect(
            x: (openDesk.midX - width / 2).rounded(), y: (desk.midY - Metrics.ShowItems.aboveMiddle - height / 2).rounded(),
            width: width, height: height
        )
    }

    // MARK: What covers the canvas

    /// Something on the canvas has to leave before the elements get the keyboard. A sheet is another window, with a keyboard
    /// of its own.
    var hasCard: Bool {
        modal != nil || loading?.isHidden == false || workspacePanel != nil || worktreePanel != nil || searchPanel != nil
            || sidePanel != nil || createMenu != nil || openingView != nil
    }

    /// The same, or a chat is where they were.
    var holdsElements: Bool { hasCard || chatPage != nil }

    /// Every card comes and goes through here. While there is one, what the person types is not for an element; once there is
    /// none, whoever had the keyboard asks for it back.
    private func changeCards(_ change: () -> Void) {
        let hadCard = hasCard
        if hadCard { ignoresSecondClick = true }
        change()
        cancelGesturesOfGoneCards()
        if hasCard, elementViews.contains(where: \.isFocused) || sidebarHasKeyboard || welcomeHasKeyboard
            || chatPage?.hasKeyboard == true {
            window?.makeFirstResponder(self)
        }
        takeLostKeyboard()
        restoreWelcomeFocus()
        contentChanged()
        if hadCard, !hasCard { uncover() }
    }

    private func restoreWelcomeFocus() {
        guard !hasCard, mapPanel == nil, isWelcomeShown, let welcomeView, welcomeView.wantsKeyboard, !sidebarHasKeyboard,
              !isKeyboardInElement else { return }
        if window?.firstResponder !== welcomeView { window?.makeFirstResponder(welcomeView) }
    }

    private func showWelcome(isHidden: Bool) {
        guard let welcomeView, welcomeView.isHidden != isHidden else { return }
        let hadKeyboard = welcomeHasKeyboard
        welcomeView.isHidden = isHidden
        if hadKeyboard { window?.makeFirstResponder(self) }
        cancelGesturesOfGoneCards()
        restoreWelcomeFocus()
    }

    // MARK: Keyboard around the desk

    /// The button around the desk that the keyboard is on. The canvas itself has the keys, and these buttons take none, so
    /// that they do not take the keyboard from a terminal.
    private(set) weak var focusedControl: Clickable? {
        didSet {
            guard focusedControl !== oldValue else { return }
            placeFocusOutline()
            guard let focusedControl else { return }
            NSAccessibility.post(element: focusedControl, notification: .focusedUIElementChanged)
            onAnnounce?(SwiftUIButton.spokenName(focusedControl.accessibilityLabel() ?? ""))
        }
    }
    private(set) lazy var controlOutline = FocusOutline(color: Tokens.of(theme).accent.ns, gap: Metrics.Button.ringGap)

    /// The rail from the top to the bottom, then the top, and what the empty canvas offers.
    private var controls: [Clickable] {
        let rail = [createButton, spacesButton, searchButton] + toolbar.subviews.compactMap { $0 as? Clickable }
        let all = rail + workspaceStrip.controls + [worktreeBar, emptyCanvasView.openFolderButton]
        return all.filter { !$0.isHiddenOrHasHiddenAncestor && $0.isEnabled }
    }

    /// With the ring, or only where VoiceOver goes on from.
    func focusCreateButton(withRing: Bool) {
        guard !createButton.isHidden, !hasCard else { return }
        guard withRing else { return NSAccessibility.post(element: createButton, notification: .focusedUIElementChanged) }
        window?.makeFirstResponder(self)
        focusedControl = createButton
    }

    /// Past the ends, the keyboard goes to the welcome card. Without one it goes around.
    private func moveFocusAround(step: Int) {
        let controls = controls
        guard let first = controls.first, let last = controls.last else { return }
        guard let index = controls.firstIndex(where: { $0 === focusedControl }) else {
            focusedControl = step > 0 ? first : last
            return
        }
        if controls.indices.contains(index + step) {
            focusedControl = controls[index + step]
        } else if isWelcomeShown, let welcomeView {
            focusedControl = nil
            window?.makeFirstResponder(welcomeView)
            welcomeView.model.enter(step: step)
        } else {
            focusedControl = step > 0 ? first : last
        }
    }

    private func placeFocusOutline() {
        guard let focusedControl, !focusedControl.isHiddenOrHasHiddenAncestor else {
            if focusedControl != nil { focusedControl = nil }
            return controlOutline.removeFromSuperview()
        }
        let area = focusedControl.isDescendant(of: workspaceStrip)
            ? focusedControl.bounds.insetBy(dx: 0, dy: Metrics.WorkspaceStrip.padding) : focusedControl.bounds
        if controlOutline.superview == nil { overlayLayer.addSubview(controlOutline) }
        controlOutline.surround(overlayLayer.convert(area, from: focusedControl))
    }

    override func resignFirstResponder() -> Bool {
        focusedControl = nil
        return super.resignFirstResponder()
    }

    /// While the canvas has the keyboard and is on one of those buttons, or has nothing of its own to go to.
    private func takesControlKey(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !holdsElements, mapPanel == nil, enlarged == nil, !isToolActive, !isOpeningData,
              window?.attachedSheet == nil, event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else { return false }
        let isBack = event.modifierFlags.contains(.shift)
        switch event.charactersIgnoringModifiers {
        case "\t", "\u{19}":
            let step = isBack || event.charactersIgnoringModifiers == "\u{19}" ? -1 : 1
            if focusedControl == nil {
                // The person clicked the canvas, and comes back to the card.
                guard isWelcomeShown, let welcomeView else {
                    guard !hasWorktrees, elementViews.isEmpty else { return false }
                    moveFocusAround(step: step)
                    return true
                }
                window?.makeFirstResponder(welcomeView)
                welcomeView.model.enter(step: step)
                return true
            }
            moveFocusAround(step: step)
            return true
        case "\r", "\u{03}", " ":
            guard let focusedControl else { return false }
            tookSpace = event.charactersIgnoringModifiers == " "
            if !event.isARepeat { _ = focusedControl.accessibilityPerformPress() }
            return true
        default: return false
        }
    }

    private func toggleCreateMenu() {
        if isToolActive { return deactivateTool() }
        leaveChat()
        guard createMenu == nil else { return show(createMenu: false) }
        if takesCommands, !isChangingWorkspace { show(createMenu: true) }
    }

    func show(createMenu isShown: Bool) {
        guard isShown != (createMenu != nil) else { return }
        // Asked before the terminal in use leaves the keyboard.
        let replacement = !isShown ? nil : CreateMenuView(
            createEntries.filter { hasWorktrees || $0.choice != .worktree }, theme: theme, isEnabled: { [.wire, .worktree].contains($0) ? canCreate?($0) == true : true },
            onChoose: { [weak self] in self?.create($0) }
        )
        changeCards {
            createMenu?.removeFromSuperview()
            createMenu = replacement
            showCreateState()
            guard let replacement else { return }
            cancelArranging()
            overlayLayer.addSubview(replacement, positioned: .below, relativeTo: createButton)
            replacement.place(around: createButton.frame)
            replacement.appear()
            window?.makeFirstResponder(self)
        }
    }

    private func create(_ choice: CreateMenuView.Choice) {
        show(createMenu: false)
        switch choice {
        case .element(let element): toggleTool(element)
        case .wire, .worktree: onCreate?(choice)
        case .search: onToggleSearch?()
        case .map: onToggleMap?()
        case .feedback: openFeedback(fromButton: true)
        }
    }

    private func showCreateState() {
        createButton.isOpen = createMenu != nil || isToolActive
        createButton.setAccessibilityExpanded(createMenu != nil)
        let entry = tool.flatMap { tool in createEntries.first { $0.choice == .element(tool) } }
        createButton.setAccessibilityValue(entry?.tool.label)
    }

    /// What can be drawn, and then what joins the elements. Without the rail, also what it has.
    private var createEntries: [CreateMenuView.Entry] {
        [.terminal] + drawnTypes + [.wire, .worktree] + (isNarrow ? [.search, .map, .feedback] : [])
    }

    func show(panel replacement: WorkspacePanelHostView?) {
        guard replacement != nil || workspacePanel != nil else { return }
        changeCards {
            workspacePanel?.removeFromSuperview()
            workspacePanel = replacement
            workspaceBar.isOpen = replacement != nil
            guard let replacement else {
                onPanelGone?()
                return placePanelAndNotice()
            }
            cancelArranging()
            deactivateTool()
            show(searchPanel: nil)
            show(mapPanel: nil)
            show(sidePanel: nil)
            panelLayer.addSubview(replacement)
            placePanelAndNotice()
            // The field may take a moment to come, and what is typed until then is not for the terminal either.
            window?.makeFirstResponder(self)
            replacement.focusFilter()
        }
    }

    func show(worktreePanel replacement: WorktreePanelHostView?) {
        guard replacement != nil || worktreePanel != nil else { return }
        changeCards {
            worktreePanel?.removeFromSuperview()
            worktreePanel = replacement
            worktreeBar.isOpen = replacement != nil
            guard let replacement else {
                onWorktreePanelGone?()
                return placePanelAndNotice()
            }
            cancelArranging()
            deactivateTool()
            show(searchPanel: nil)
            show(mapPanel: nil)
            show(sidePanel: nil)
            panelLayer.addSubview(replacement)
            placePanelAndNotice()
            window?.makeFirstResponder(self)
        }
    }

    func show(sidePanel replacement: SidePanelHostView?) {
        guard replacement != nil || sidePanel != nil else { return }
        changeCards {
            let previous = sidePanel
            previous?.removeFromSuperview()
            sidePanel = replacement
            if let previous { onSidePanelGone?(previous) }
            guard let replacement else { return placePanelAndNotice() }
            cancelArranging()
            deactivateTool()
            show(panel: nil)
            show(worktreePanel: nil)
            show(searchPanel: nil)
            show(mapPanel: nil)
            panelLayer.addSubview(replacement)
            placePanelAndNotice()
            window?.makeFirstResponder(self)
        }
    }

    func show(searchPanel replacement: SearchPanelHostView?) {
        guard replacement != nil || searchPanel != nil else { return }
        changeCards {
            searchPanel?.model.cancelFileSearch()
            searchPanel?.removeFromSuperview()
            searchPanel = replacement
            guard let replacement else { return placePanelAndNotice() }
            cancelArranging()
            deactivateTool()
            show(panel: nil)
            show(worktreePanel: nil)
            show(mapPanel: nil)
            show(sidePanel: nil)
            panelLayer.addSubview(replacement)
            replacement.place(in: bounds)
            window?.makeFirstResponder(self)
            replacement.focusSearch()
        }
    }

    func show(mapPanel replacement: MapPanelHostView?) {
        guard replacement != nil || mapPanel != nil else { return }
        let wasOpen = mapPanel != nil
        if wasOpen { ignoresSecondClick = true }
        mapPanel?.removeFromSuperview()
        mapPanel = replacement
        zoomControls.removeFromSuperview()
        toolbar.mapButton.isOpen = replacement != nil
        toolbar.mapButton.setAccessibilityExpanded(replacement != nil)
        if let replacement {
            cancelArranging()
            show(createMenu: false)
            show(panel: nil)
            show(worktreePanel: nil)
            show(searchPanel: nil)
            show(sidePanel: nil)
            panelLayer.addSubview(replacement)
            panelLayer.addSubview(zoomControls)
            placePanelAndNotice()
            if elementViews.contains(where: \.isFocused) || welcomeHasKeyboard { window?.makeFirstResponder(self) }
        } else {
            cancelGesturesOfGoneCards()
            placePanelAndNotice()
            if wasOpen, !hasCard, !isKeyboardInElement { uncover() }
            restoreWelcomeFocus()
        }
        takeLostKeyboard()
        contentChanged()
    }

    func show(welcome replacement: WelcomeHostView?) {
        let wasShown = welcomeView != nil
        changeCards {
            if wasShown { ignoresSecondClick = true }
            welcomeView?.removeFromSuperview()
            welcomeView = replacement
            if let replacement {
                cancelArranging()
                deactivateTool()
                // Below the sidebar, the buttons and what opens from them. A panel that is open stays over it.
                overlayLayer.addSubview(replacement, positioned: .below, relativeTo: sidebar ?? toolbar)
            }
            updateChromeVisibility()
            placePanelAndNotice()
            updateShowItems()
        }
    }

    func show(opening replacement: OpeningHostView?) {
        guard replacement != nil || openingView != nil else { return }
        changeCards {
            openingView?.removeFromSuperview()
            openingView = replacement
            guard let replacement else { return }
            cancelArranging()
            deactivateTool()
            show(panel: nil)
            show(worktreePanel: nil)
            show(searchPanel: nil)
            show(mapPanel: nil)
            show(sidePanel: nil)
            openingLayer.addSubview(replacement)
            replacement.place(in: bounds)
        }
    }

    func show(loading replacement: LoadingView?) {
        guard replacement != nil || loading != nil else { return }
        changeCards {
            loading?.removeFromSuperview()
            loading = replacement
            guard let replacement else { return }
            cancelArranging()
            deactivateTool()
            show(panel: nil)
            show(worktreePanel: nil)
            show(searchPanel: nil)
            show(mapPanel: nil)
            show(sidePanel: nil)
            replacement.frame = desk
            // A chat tells by itself how the service is.
            replacement.isHidden = chatPage != nil
            loadingLayer.addSubview(replacement)
        }
    }

    /// It stays until the person answers, and does not take the keyboard.
    func show(reminder replacement: DueReminderView?) {
        guard replacement !== dueReminder else { return }
        ignoresSecondClick = true
        dueReminder?.removeFromSuperview()
        dueReminder = replacement
        if let replacement {
            reminderLayer.addSubview(replacement)
            replacement.place(in: desk)
        }
        contentChanged()
    }

    // MARK: Notice and dialog

    func show(notice replacement: CanvasNotice?, onAction: @escaping () -> Void = {}) {
        guard notice?.notice != replacement else { return }
        let action = { [weak self] in
            self?.ignoresSecondClick = true
            onAction()
        }
        if let notice, notice.updateProgress(replacement) {
            notice.button?.onClick = action
        } else {
            notice?.removeFromSuperview()
            notice = replacement.map { NoticeView($0, theme: theme, onAction: action) }
            if let notice { noticeLayer.addSubview(notice) }
        }
        placePanelAndNotice()
        contentChanged()
    }

    /// The notice goes lower than usual where it would cover the buttons of the welcome card, which goes up if that is not
    /// enough. A panel that gets to it ends sooner.
    /// With the bar of the selection there, the notice goes above it, and so does the map without room beside it.
    func placePanelAndNotice() {
        var panelArea = bounds, worktreesEnd = bounds.maxY, mapEnd = bounds.maxY, agentEnd = bounds.maxY
        var welcomeEnd = bounds.maxY
        func welcomeFrame() -> CGRect? {
            (welcomeView?.model.mode).map { WelcomeHostView.frame(of: $0, in: bounds, desk: openDesk, end: welcomeEnd) }
        }
        defer {
            welcomeView?.place(in: bounds, desk: openDesk, end: welcomeEnd)
            workspacePanel?.place(in: panelArea)
            worktreePanel?.place(in: bounds, endingBefore: worktreesEnd)
            mapPanel?.place(in: bounds, endingBefore: mapEnd)
            if let mapPanel { zoomControls.frame = mapPanel.zoomRow }
            sidePanel?.place(in: bounds, endingBefore: agentEnd)
            searchPanel?.place(in: bounds)
            emptyCanvasView.noticeTop = (notice?.frame.minY).map { $0 - desk.minY }
        }
        arrange.placeBar()
        let bar = arrange.bar.isHidden || chatPage != nil ? nil : arrange.bar.frame
        guard let notice else {
            if let bar, let map = mapPanel?.frame(fitting: bounds), bar.intersects(map) {
                mapEnd = bar.minY - Metrics.Notice.abovePanel
            }
            return
        }
        // In the middle of the desk, and counted from the end of the window. A narrow one gives it all its width.
        let place = openDesk, area = isNarrow ? bounds : CGRect(x: place.minX, y: 0, width: place.width, height: bounds.height)
        let usual = isNarrow ? Metrics.Notice.narrowBottomInset : Metrics.Notice.bottomInset
        let above = chatPage?.fieldInset ?? bar.map { bounds.maxY - $0.minY + Metrics.SelectionBar.noticeGap }
        notice.place(in: area, bottomInset: above ?? usual)
        if let welcome = welcomeFrame(), notice.frame.intersects(welcome) {
            notice.place(in: area, bottomInset: Metrics.Welcome.margin)
            if notice.frame.intersects(welcome) { welcomeEnd = notice.frame.minY }
        }
        guard let panel = workspacePanel?.frame(fitting: bounds)
            ?? worktreePanel?.frame(fitting: bounds)
            ?? sidePanel?.frame(fitting: bounds)
            ?? mapPanel?.frame(fitting: bounds),
              bar.map(notice.frame.union)?.intersects(panel) ?? notice.frame.intersects(panel) else { return }
        panelArea.size.height = notice.frame.minY
        worktreesEnd = notice.frame.minY - Metrics.Notice.abovePanel
        mapEnd = worktreesEnd
        agentEnd = worktreesEnd
    }

    func show(dialog replacement: ModalView?) {
        if modal != nil || replacement != nil { ignoresSecondClick = true }
        modal?.removeFromSuperview()
        modal = replacement
        updateChromeVisibility()
        cancelGesturesOfGoneCards()
        guard let replacement else {
            syncDialogHighlight()
            takeLostKeyboard()
            if let chatPage, !hasCard, window?.firstResponder === self { chatPage.takeKeyboard() }
            restoreWelcomeFocus()
            contentChanged()
            // The question kept the pointer to itself, wherever it went.
            elementViews.forEach { $0.findPointer() }
            return
        }
        cancelArranging()
        deactivateTool()
        show(panel: nil)
        show(worktreePanel: nil)
        show(searchPanel: nil)
        show(mapPanel: nil)
        show(sidePanel: nil)
        replacement.frame = bounds
        replacement.autoresizingMask = [.width, .height]
        dialogLayer.addSubview(replacement)
        syncDialogHighlight()
        replacement.takeKeyboard()
        contentChanged()
    }

    /// Keeps the highlighted terminal, backdrop, dialog overlay flag and target geometry in sync so a dialog never loses its veil.
    private func syncDialogHighlight() {
        let dialog = modal as? DialogView
        // An enlarged element fills the window alone, so the normal modal veil covers it without extra highlight or outline.
        let target = enlarged == nil && chatPage == nil ? dialog?.terminal.flatMap(frameView) : nil
        highlight(frame: target)
        backdropLayer.isHidden = highlightedFrame == nil
        modal?.drawsOverlay = highlightedFrame == nil
        guard let dialog else { return }
        if let target = highlightedFrame {
            dialog.targetRects = { [weak dialog, weak target] in
                guard let dialog, let target, target.window != nil, dialog.window != nil else { return nil }
                return DialogView.TargetRects(
                    frame: dialog.convert(target.bounds, from: target),
                    header: dialog.convert(
                        CGRect(x: 0, y: 0, width: target.bounds.width, height: Metrics.TerminalFrame.header), from: target
                    ),
                    outline: dialog.convert(target.bounds.insetBy(dx: -Metrics.focus, dy: -Metrics.focus), from: target)
                )
            }
        } else {
            dialog.targetRects = nil
        }
    }

    private func highlight(frame replacement: TerminalFrameView?) {
        let target = replacement.flatMap { candidate in allFrames.contains(where: { $0 === candidate }) ? candidate : nil }
        guard target !== highlightedFrame else { return }
        if let old = highlightedFrame {
            highlightedFrame = nil
            old.isDialogTarget = false
            if let index = allFrames.firstIndex(where: { $0 === old }) {
                old.movingLayer {
                    old.removeFromSuperview()
                    if let above = allFrames[(index + 1)...].first(where: { $0.superview === framesLayer.stage }) {
                        framesLayer.stage.addSubview(old, positioned: .below, relativeTo: above)
                    } else {
                        framesLayer.stage.addSubview(old)
                    }
                }
            } else {
                old.removeFromSuperview()
            }
        }
        if let target {
            highlightedFrameLayer.show(shownCamera)
            highlightedFrame = target
            target.isDialogTarget = true
            target.movingLayer {
                target.removeFromSuperview()
                highlightedFrameLayer.stage.addSubview(target)
            }
        }
    }

    // MARK: Tool

    /// What the button that is down is doing.
    private enum Press {
        case none
        /// It belongs to this view. `nil` when there is nothing to click there.
        case forwarded(NSView?)
        case drawing(AreaDrawing)
        /// To move, to resize or to select. `arrange` has the rest.
        case arranging
        /// To pull a wire. `wiring` has the rest.
        case wiring
        /// On the node of a group. `grouping` has the rest.
        case grouping
        /// What is left of a press that ended before the release.
        case cancelled
        /// The same, when one of those three had it. It still counts as the gesture until the release.
        case arrangingCancelled
    }

    private var press = Press.none { didSet { busyMayHaveChanged() } }
    private var previewFolder = "~"
    private(set) var previewBranch: String?
    /// A stroke belongs to the canvas on screen. Wait for the destination before accepting another stroke.
    var isChangingWorkspace = false {
        didSet {
            if isChangingWorkspace { deactivateTool() }
            busyMayHaveChanged()
        }
    }
    /// While there is one, pressing the canvas draws an area for an element of this type.
    private(set) var tool: CanvasElement? {
        didSet {
            showCreateState()
            areaViews.forEach { $0.showsEmptyContent = showsEmptyContent }
            updateChromeVisibility()
            updateCursor()
            onToolChange?(tool)
            busyMayHaveChanged()
        }
    }
    var isToolActive: Bool { tool != nil }
    /// What an empty area says would be under the preview.
    private var showsEmptyContent: Bool { !isToolActive && !isPreviewHeld }

    func setPreviewDestination(folder: String, branch: String?) {
        previewFolder = folder
        previewBranch = branch
        preview?.update(folder: folder, branch: branch)
    }

    /// The ones with a tool, besides the terminal.
    private var drawnTypes: [CreateMenuView.Entry] = []

    func show(tools types: [ElementType]) {
        drawnTypes = types.compactMap { type in
            type.tool.map { CreateMenuView.Entry(choice: .element(type.element), tool: $0) }
        }
    }

    func toggleTool(_ element: CanvasElement) {
        if tool == element { return deactivateTool() }
        if takesCommands, !isChangingWorkspace, mayDraw?(element) ?? true {
            tool = element
            onStartCreating?()
        }
    }

    /// The release may never arrive, and what waits for it would be stuck.
    @objc private func appLeftFront() {
        isAppActive = false
        isContentDrag = false
        pointer = nil
        appliedCursor = nil
        deactivateTool()
        cancelArranging()
        if isArranging { press = .cancelled }
        arrange.pointerMoved(to: nil)
        wiring.pointerMoved(to: nil)
    }

    @objc private func appCameToFront() {
        isAppActive = true
    }

    func deactivateTool() {
        show(createMenu: false)
        let wasDrawing: Bool
        if case .drawing = press {
            press = .cancelled
            wasDrawing = true
        } else {
            wasDrawing = false
        }
        hidePreview()
        if isToolActive { tool = nil }
        if wasDrawing { updateCursor(endingCanvasGesture: true) }
    }

    /// The window hands events here before anyone else: what is at the top is under the title bar, a drawing may start
    /// over an element, and Esc would go to the focused one. Returns true when the event ends here.
    func handleTool(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        switch (event.type, press) {
        case (.leftMouseDown, _):
            cancelArranging()
            press = .none
            isContentDrag = false
            focusedControl = nil
            if event.clickCount < 2 { ignoresSecondClick = false }
            if ignoresSecondClick {
                press = .cancelled
                return true
            }
            guard modal == nil, loading?.isHidden != false else { return false }
            if let openingView {
                return !openingView.frame.contains(point) && !isTitleBar(point)
            }
            if let searchPanel {
                if searchPanel.cardFrame.contains(point) {
                    guard searchPanel.takesPress(at: event.locationInWindow) else { return false }
                    press = .cancelled
                    return true
                }
                press = .cancelled
                onDismissSearch?()
                return true
            }
            if let workspacePanel {
                if workspacePanel.frame.contains(point) {
                    if event.modifierFlags.contains(.control), workspacePanel.openMenu(at: event.locationInWindow) { return true }
                    guard workspacePanel.takesPress(at: event.locationInWindow) else { return false }
                    press = .cancelled
                    return true
                }
                if let control = headerControl(at: point), control !== workspaceBar {
                    forward(event, to: control)
                    return true
                }
                press = .cancelled
                onDismissPanel?()
                return true
            }
            if let worktreePanel {
                if worktreePanel.frame.contains(point) {
                    worktreePanel.model.hideFocusRing()
                    // As a click of the other button.
                    return event.modifierFlags.contains(.control) && worktreePanel.openMenu(at: event.locationInWindow)
                }
                if let control = headerControl(at: point), control !== worktreeBar {
                    forward(event, to: control)
                    return true
                }
                press = .cancelled
                onDismissWorktreePanel?()
                return true
            }
            if let sidePanel {
                if sidePanel.frame.contains(point) {
                    sidePanel.keys.hideFocusRing()
                    return false
                }
                if let control = headerControl(at: point) {
                    forward(event, to: control)
                    return true
                }
                press = .cancelled
                onDismissSidePanel?()
                return true
            }
            if let createMenu {
                let target = view(at: point)
                guard target === createButton || target?.isDescendant(of: createMenu) == true else {
                    press = .cancelled
                    show(createMenu: false)
                    return true
                }
                forward(event, to: target as? Clickable)
                return true
            }
            if let mapPanel, mapPanel.frame.contains(point) {
                mapPanel.model.hideFocusRing()
                return false
            }
            if let sidebar, isSidebarShown, sidebar.frame.contains(point) {
                if event.modifierFlags.contains(.control), sidebar.openMenu(at: event.locationInWindow) { return true }
                guard sidebar.takesPress(at: event.locationInWindow) else { return false }
                press = .cancelled
                return true
            }
            if let chatPage {
                // Without a target it is the title bar. Inside the conversation, AppKit takes the press there.
                guard let target = view(at: point), target !== self,
                      point.y < desk.minY || target is Clickable && !target.isDescendant(of: chatPage) else { return false }
                forward(event, to: target)
                return true
            }
            if isOpeningData { return false }
            if let welcomeView, view(at: point)?.isDescendant(of: welcomeView) == true { return false }
            if isControl(point) {
                forward(event, to: view(at: point) as? Clickable)
            } else if isToolActive, desk.contains(point) {
                // There is no folder for what goes in it yet.
                guard !isPreparing(at: point) else {
                    press = .cancelled
                    break
                }
                let start = camera.toDocument(point)
                press = .drawing(AreaDrawing(from: start, slack: CanvasMetrics.clickSlack / camera.scale))
                onGesture?()
                onStartDrawing?(start)
            } else if let source = wiring.source(at: point) {
                // Before the edge that resizes, which goes on above and below the port.
                press = .wiring
                wiring.press(source, at: point)
                onGesture?()
            } else if let node = groupNode(at: point) {
                press = .grouping
                grouping.press(node, at: point)
                onGesture?()
            } else if event.modifierFlags.contains(.shift), let frameView = arrange.selectable(at: point) {
                press = .arranging
                arrange.pressToSelect(frameView, at: point)
                onGesture?()
            } else if let target = arrange.target(at: point) {
                // Before the click: the second one of a double click enlarges the element, and that cancels the gesture.
                press = .arranging
                arrange.press(target, at: point)
                onGesture?()
                // In a group, giving one of them the keyboard would end the selection. That waits for the release.
                guard !target.isGroup, let frameView = target.frameView else { break }
                if target.kind == .move { frameView.mouseDown(with: event) } else { frameView.onClick?() }
            } else if canArrange(at: point), view(at: point) === self {
                let isAdding = event.modifierFlags.contains(.shift)
                let area = isAdding ? nil : emptyArea(at: point)
                press = .arranging
                arrange.pressGrid(at: point, adding: isAdding, onEmptyArea: area != nil)
                onGesture?()
                if let area {
                    window?.makeFirstResponder(self)
                    onAreaClick?(area)
                } else if !isAdding {
                    // As any click on the empty canvas.
                    mouseDown(with: event)
                }
            } else if point.y < desk.minY, let target = view(at: point), target !== self {
                isContentDrag = element(withContent: target) != nil
                forward(event, to: target)
            } else {
                isContentDrag = element(withContent: view(at: point)) != nil
                return false
            }
        case (.rightMouseDown, _):
            guard modal == nil, loading?.isHidden != false, openingView == nil, searchPanel == nil else { return false }
            if let list: WorkspaceListHostView = workspacePanel ?? (isSidebarShown && !hasCard ? sidebar : nil),
               list.frame.contains(point) {
                list.model.hideFocusRing()
                return list.openMenu(at: event.locationInWindow)
            }
            guard let worktreePanel, worktreePanel.frame.contains(point) else { return false }
            worktreePanel.model.hideFocusRing()
            return worktreePanel.openMenu(at: event.locationInWindow)
        case (.leftMouseDragged, .drawing(var drawing)):
            pointer = bounds.contains(point) ? point : nil
            if pointer == nil { appliedCursor = nil }
            drawing.move(to: camera.toDocument(point), visibleArea: visibleArea)
            press = .drawing(drawing)
            // Back on the button that turned the tool on.
            if createButton.frame.contains(point) {
                hidePreview()
            } else if let area = drawing.area {
                showPreview(area)
            }
        case (.leftMouseUp, .drawing(let drawing)):
            press = .none
            pointer = bounds.contains(point) ? point : nil
            // A click draws nothing, and the tool waits for the next press.
            if createButton.frame.contains(point) {
                deactivateTool()
            } else if let tool, let area = drawing.finalArea(minimum: tool.minimumSize, visibleArea: visibleArea) {
                // Before the tool turns off, which forgets the destination of this drawing.
                onDrawArea?(tool, area, event.modifierFlags.contains(.option))
                deactivateTool()
            } else {
                onCancelDrawing?()
            }
            updateCursor(endingCanvasGesture: true)
        case (.leftMouseDragged, .arranging):
            pointer = bounds.contains(point) ? point : nil
            if pointer == nil { appliedCursor = nil }
            arrange.drag(to: point, snapping: !event.modifierFlags.contains(.command))
        case (.leftMouseUp, .arranging):
            press = .none
            pointer = bounds.contains(point) ? point : nil
            arrange.release()
            updateCursor(endingCanvasGesture: true)
        case (.leftMouseDragged, .wiring):
            pointer = bounds.contains(point) ? point : nil
            if pointer == nil { appliedCursor = nil }
            wiring.drag(to: point)
        case (.leftMouseUp, .wiring):
            press = .none
            pointer = bounds.contains(point) ? point : nil
            wiring.release(at: point)
            updateCursor(endingCanvasGesture: true)
        case (.leftMouseDragged, .grouping):
            pointer = bounds.contains(point) ? point : nil
            if pointer == nil { appliedCursor = nil }
            grouping.drag(to: point)
        case (.leftMouseUp, .grouping):
            press = .none
            pointer = bounds.contains(point) ? point : nil
            grouping.drag(to: point)
            grouping.release()
            updateCursor(endingCanvasGesture: true)
        case (.leftMouseDragged, .forwarded(let target)):
            target?.mouseDragged(with: event)
        case (.leftMouseUp, .forwarded(let target)):
            isContentDrag = false
            press = .none
            pointer = bounds.contains(point) ? point : nil
            target?.mouseUp(with: event)
            updateCursor(endingCanvasGesture: true)
        case (.leftMouseUp, .cancelled), (.leftMouseUp, .arrangingCancelled):
            press = .none
            pointer = bounds.contains(point) ? point : nil
        case (.leftMouseUp, .none):
            if isContentDrag {
                isContentDrag = false
                pointer = bounds.contains(point) ? point : nil
                appliedCursor = nil
            }
            return false
        case (.leftMouseDragged, .cancelled), (.leftMouseDragged, .arrangingCancelled):
            break
        case (.keyDown, _):
            let isForElement = isKeyboardInElement || (chatPage?.hasKeyboard == true && !hasCard)
            let isAnswer = ["\r", "\u{03}", "\u{1B}"].contains(event.charactersIgnoringModifiers)
            let isComposing = (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            // One rule for held keys: a key that acted outside an element never reaches an element, and a held
            // Return, Enter, or Esc outside an element never acts twice or crosses into the layer behind.
            if event.isARepeat {
                if tookKey, isForElement { return true }
                // A button may have given the keyboard to a field, where the same Space would write.
                if tookSpace, event.charactersIgnoringModifiers == " " { return true }
                if isAnswer, !isForElement, modal != nil || !isComposing {
                    tookKey = true
                    return true
                }
            } else {
                // A panel says it by itself: what is typed before its field comes is a text too.
                let isInPanel = modal == nil && (searchPanel != nil || workspacePanel != nil || sidebarHasKeyboard)
                tookSpace = event.charactersIgnoringModifiers == " " && !isInPanel && !(window?.firstResponder is NSTextInputClient)
            }
            if let panel = searchPanel, modal == nil, openingView == nil, loading?.isHidden != false, takesSearchPanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            if let panel = workspacePanel, modal == nil, openingView == nil, loading?.isHidden != false, takesPanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            if let panel = worktreePanel, modal == nil, openingView == nil, loading?.isHidden != false, takesWorktreePanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            if let panel = sidePanel, modal == nil, openingView == nil, loading?.isHidden != false,
               takesSidePanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            if let menu = createMenu, modal == nil, openingView == nil, loading?.isHidden != false, takesCreateMenuKey(event, in: menu) {
                tookKey = true
                return true
            }
            if let welcome = welcomeView, modal == nil, openingView == nil, loading?.isHidden != false,
               searchPanel == nil, workspacePanel == nil, worktreePanel == nil, sidePanel == nil,
               mapPanel == nil, createMenu == nil, window?.attachedSheet == nil, welcomeHasKeyboard,
               takesWelcomeKey(event, in: welcome) {
                tookKey = true
                return true
            }
            if let sidebar, sidebarHasKeyboard, !hasCard, takesPanelKey(event, in: sidebar) {
                tookKey = true
                return true
            }
            if let panel = mapPanel, modal == nil, !isArranging, !isDrawing, !sidebarHasKeyboard,
               !isForElement, takesMapPanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            if modal == nil, !isArranging, !isDrawing, takesControlKey(event) {
                tookKey = true
                return true
            }
            let ends = takes(event)
            tookKey = ends || !isForElement
            return ends
        case (.flagsChanged, _):
            // A program may ask to hear of ⌘ too.
            return isArranging
        default:
            return false
        }
        return true
    }

    /// The first click of a double one enlarged an element, brought the canvas back or took away what covered it. The second
    /// would land on whatever came under the pointer.
    private var ignoresSecondClick = false
    /// Whether the last key was not for an element.
    private var tookKey = false
    /// Whether the last key was a Space that a list or a button took.
    private var tookSpace = false

    /// An Esc that the input method kept for itself takes nothing away later: the next command may come without a key of its own.
    func keyIsOver() {
        searchPanel?.model.pendingAccent = nil
        workspacePanel?.model.pendingAccent = nil
        sidebar?.model.pendingAccent = nil
    }

    private func takesPanelKey(_ event: NSEvent, in panel: WorkspaceListHostView) -> Bool {
        panel.model.pendingAccent = PendingAccent(in: window?.firstResponder, before: event)
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
            panel.model.hideFocusRing()
            return false
        }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.model.moveSelection(delta: -1)
            return true
        case "\t":
            panel.moveFocus(step: event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case "\u{19}":
            panel.moveFocus(step: -1)
            return true
        case "\r", "\u{03}":
            // Held down after it brought the selected row into view, it would open the project before the person looks.
            if !event.isARepeat { panel.activateFocused() }
            return true
        case " " where panel.model.focus != .filter && !panel.model.isFilterFocused:
            tookSpace = true
            if !event.isARepeat { panel.activateFocused() }
            return true
        default:
            // On a button the ring says what Return does. It only goes with the keyboard, when the panel gets a text.
            if event.charactersIgnoringModifiers != "\u{1B}", panel.model.focus == .filter { panel.model.hideFocusRing() }
            return false
        }
    }

    private func takesWorktreePanelKey(_ event: NSEvent, in panel: WorktreePanelHostView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.model.moveSelection(delta: -1)
            return true
        case "\t":
            panel.model.moveFocus(step: event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case "\u{19}":
            panel.model.moveFocus(step: -1)
            return true
        case "\r", "\u{03}", " ":
            tookSpace = event.charactersIgnoringModifiers == " "
            if !event.isARepeat { panel.model.confirmSelection() }
            return true
        default:
            return false
        }
    }

    private func takesSidePanelKey(_ event: NSEvent, in panel: SidePanelHostView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        // The field says by itself what Tab and Return do in it.
        guard !panel.isEditingText else { return false }
        switch event.charactersIgnoringModifiers {
        case "\t":
            panel.keys.moveFocus(step: event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case "\u{19}":
            panel.keys.moveFocus(step: -1)
            return true
        case "\r", "\u{03}", " ":
            tookSpace = event.charactersIgnoringModifiers == " "
            if !event.isARepeat { panel.keys.activateFocused() }
            return true
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.scrollList(by: Metrics.AgentPanel.scrollStep)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.scrollList(by: -Metrics.AgentPanel.scrollStep)
            return true
        case String(UnicodeScalar(NSPageDownFunctionKey)!):
            panel.scrollList(by: panel.bounds.height)
            return true
        case String(UnicodeScalar(NSPageUpFunctionKey)!):
            panel.scrollList(by: -panel.bounds.height)
            return true
        default:
            return false
        }
    }

    private func takesCreateMenuKey(_ event: NSEvent, in menu: CreateMenuView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!): menu.moveSelection(by: 1)
        case String(UnicodeScalar(NSUpArrowFunctionKey)!): menu.moveSelection(by: -1)
        case "\t": menu.moveSelection(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        case "\u{19}": menu.moveSelection(by: -1)
        case "\r", "\u{03}", " ":
            tookSpace = event.charactersIgnoringModifiers == " "
            if !event.isARepeat { menu.chooseSelected() }
        default: return false
        }
        return true
    }

    private func takesWelcomeKey(_ event: NSEvent, in welcome: WelcomeHostView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            welcome.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            welcome.model.moveSelection(delta: -1)
            return true
        case "\t", "\u{19}":
            let isBack = event.modifierFlags.contains(.shift) || event.charactersIgnoringModifiers == "\u{19}"
            if !welcome.model.moveFocus(step: isBack ? -1 : 1) {
                welcome.wantsKeyboard = false
                window?.makeFirstResponder(self)
                moveFocusAround(step: isBack ? -1 : 1)
            }
            return true
        case "\r", "\u{03}", " ":
            tookSpace = event.charactersIgnoringModifiers == " "
            if !event.isARepeat { welcome.model.confirmSelection() }
            return true
        default:
            return false
        }
    }

    private func takesSearchPanelKey(_ event: NSEvent, in panel: SearchPanelHostView) -> Bool {
        panel.model.pendingAccent = PendingAccent(in: window?.firstResponder, before: event)
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
            panel.model.hideFocusRing()
            return false
        }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.model.moveSelection(delta: -1)
            return true
        case "\t":
            panel.moveFocus(step: event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case "\u{19}":
            panel.moveFocus(step: -1)
            return true
        case "\r", "\u{03}":
            if !event.isARepeat { panel.activateFocused() }
            return true
        case " " where panel.model.focus != .field && !panel.model.isFieldFocused:
            tookSpace = true
            if !event.isARepeat { panel.activateFocused() }
            return true
        default:
            if event.charactersIgnoringModifiers != "\u{1B}", panel.model.focus == .field { panel.model.hideFocusRing() }
            return panel.takeEarlyText(event)
        }
    }

    private func takesMapPanelKey(_ event: NSEvent, in panel: MapPanelHostView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.model.moveSelection(delta: -1)
            return true
        case "\t":
            panel.model.moveFocus(step: event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case "\u{19}":
            panel.model.moveFocus(step: -1)
            return true
        case "\r", "\u{03}", " ":
            if !event.isARepeat { panel.model.confirmSelection() }
            return true
        default:
            return false
        }
    }

    /// A shortcut did its job. The key may still be down when ⌘ is not, and what it repeats is not for a program.
    func shortcutUsed() {
        tookKey = true
        onInput?()
    }

    private func takes(_ event: NSEvent) -> Bool {
        let isEsc = event.charactersIgnoringModifiers == "\u{1B}"
        if isArranging, modal == nil {
            if isEsc, case .resize? = cancelArranging() { onCancelResize?() }
            return true
        }
        if isDrawing, modal == nil {
            if isEsc { deactivateTool() }
            return true
        }
        if wiring.isChoosing, modal == nil {
            guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
            wiring.takeKey(event)
            return true
        }
        guard isEsc, modal == nil else { return false }
        if openingView != nil {
            onCancelReading?()
            return true
        }
        if searchPanel != nil {
            if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
            onDismissSearch?()
            return true
        }
        if workspacePanel != nil {
            if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
            onDismissPanel?()
            return true
        }
        if worktreePanel != nil {
            onDismissWorktreePanel?()
            return true
        }
        if let sidePanel {
            if sidePanel.isEditingText, (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
            onDismissSidePanel?()
            return true
        }
        if createMenu != nil {
            show(createMenu: false)
            return true
        }
        if sidebarHasKeyboard {
            if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
            onDismissSidebar?()
            return true
        }
        if isToolActive {
            deactivateTool()
            return true
        }
        if mapPanel != nil, !isKeyboardInElement {
            onDismissMap?()
            return true
        }
        guard event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]) else { return false }
        if isWelcomeShown, loading?.isHidden != false, window?.attachedSheet == nil, !isKeyboardInElement {
            onDismissWelcome?()
            return true
        }
        guard let enlarged else { return false }
        if enlarged.isFocused, enlarged.takesEsc { return false }
        onLeaveEnlarged?()
        return true
    }

    /// From the press to the release, also after it was cancelled.
    var isArranging: Bool {
        switch press {
        case .arranging, .wiring, .grouping, .arrangingCancelled: true
        case .none, .forwarded, .drawing, .cancelled: false
        }
    }

    private var isDrawing: Bool {
        if case .drawing = press { true } else { false }
    }

    /// Returns what was being done to the frames, or `nil` if it was nothing or still a click.
    @discardableResult
    func cancelArranging() -> ArrangeGesture.Kind? {
        if case .wiring = press {
            press = .arrangingCancelled
            wiring.cancel()
            updateCursor(endingCanvasGesture: true)
            return nil
        }
        if case .grouping = press {
            press = .arrangingCancelled
            let wasMoving = grouping.cancel()
            updateCursor(endingCanvasGesture: true)
            return wasMoving ? .move : nil
        }
        // With the keyboard there is no press.
        wiring.cancel()
        guard case .arranging = press else { return nil }
        press = .arrangingCancelled
        let kind = arrange.cancel()
        updateCursor(endingCanvasGesture: true)
        return kind
    }

    /// Whether a press here may be for the frame of an element.
    func canArrange(at point: CGPoint) -> Bool {
        guard modal == nil, enlarged == nil, !isToolActive, desk.contains(point), !isControl(point) else { return false }
        if let window = window as? CanvasWindow, window.zone(at: convert(point, to: nil)) != .canvas { return false }
        guard let found = view(at: point), !(found is Clickable) else { return false }
        return found === self || found.isDescendant(of: framesLayer)
    }

    /// Whether a press here may be for the port of a terminal.
    func canPullWire(at point: CGPoint) -> Bool {
        guard !isToolActive, reachesElements(at: point), !(view(at: point) is IconButton) else { return false }
        return (window as? CanvasWindow)?.zone(at: convert(point, to: nil)) ?? .canvas == .canvas
    }

    /// Whether the canvas and its elements are what is here, with no bar, notice, panel or button of the window on top.
    func reachesElements(at point: CGPoint) -> Bool {
        guard !isCovered, !isOpeningData, enlarged == nil, desk.contains(point), !isControl(point), let found = view(at: point),
              (window as? CanvasWindow)?.zone(at: convert(point, to: nil)) != .macButton else { return false }
        // Another wire may leave from right there.
        return found === self || found is WireLineView || found.isDescendant(of: framesLayer)
    }

    /// The node of a group that a press here is for, or that gets a wire from a terminal.
    func groupNode(at point: CGPoint) -> GroupNodeView? {
        guard !isCovered, !isOpeningData, enlarged == nil, !isControl(point), let node = view(at: point) as? GroupNodeView,
              (window as? CanvasWindow)?.zone(at: convert(point, to: nil)) ?? .canvas == .canvas else { return nil }
        return node
    }

    /// The element that has one of its bars here, also when a view inside the frame draws them.
    func frameView(barAt point: CGPoint) -> ElementFrameView? {
        guard let found = view(at: point) else { return nil }
        return elementViews.first { found.isDescendant(of: $0) && !found.isDescendant(of: $0.content) }
    }

    /// The element that has this inside. A button there is a button, as anywhere on the canvas.
    private func element(withContent found: NSView?) -> ElementFrameView? {
        guard let found, !(found is Clickable) else { return nil }
        return elementViews.first { found.isDescendant(of: $0.content) }
    }

    private func forward(_ event: NSEvent, to target: NSView?) {
        press = .forwarded(target)
        target?.mouseDown(with: event)
    }

    /// What takes the person to another project, worktree or place, and works also with a panel open.
    private func headerControl(at point: CGPoint) -> Clickable? {
        guard let found = view(at: point) as? Clickable,
              found === worktreeBar || found === spacesButton || found === searchButton
                || found.isDescendant(of: workspaceStrip) else { return nil }
        return found
    }

    /// The bars, the button of the canvas and the one of the notice work the same with the tool on. The rest of the notice
    /// is canvas for the tool, and without it a click there does nothing.
    private func isControl(_ point: CGPoint) -> Bool {
        [
            toolbar, createButton, workspaceStrip, worktreeBar, spacesButton, searchButton, exitButton, showItems, arrange.bar,
            mapPanel, sidebar, welcomeView, elementTools, dueReminder, isToolActive ? nil : notice,
        ].contains {
            $0?.isHidden == false && $0?.frame.contains(point) == true
        } || noticeButton(at: point) != nil
    }

    /// Whether this is in the area of a worktree that is still being made.
    private func isPreparing(at point: CGPoint) -> Bool {
        let place = camera.toDocument(point)
        return areaViews.contains { $0.isPreparing && $0.areaFrame.contains(place) }
    }

    /// The topmost empty, ready worktree area containing `point` in view coordinates.
    func emptyArea(at point: CGPoint) -> UUID? {
        let place = camera.toDocument(point)
        return areaViews.last { $0.isEmpty && !$0.isPreparing && $0.areaFrame.contains(place) }?.areaID
    }

    private func showPreview(_ area: CGRect) {
        let entry = tool.flatMap { tool in createEntries.first { $0.choice == .element(tool) } }
        let preview = preview ?? TerminalPreviewView(
            (entry ?? .terminal).tool, theme: theme, folder: previewFolder, branch: previewBranch,
            hasDestination: tool == .terminal
        )
        if preview.frame.size != area.size { preview.needsDisplay = true }
        preview.frame = area
        if preview.superview == nil { previewLayer.stage.addSubview(preview) }
        preview.layoutSubtreeIfNeeded()
        self.preview = preview
    }

    private func hidePreview() {
        guard !isPreviewHeld else { return }
        preview?.removeFromSuperview()
        preview = nil
    }

    /// Shows where the element will be, also after the tool turns off. Call it while the tool is still on.
    func holdPreview(at area: CGRect) {
        showPreview(area)
        isPreviewHeld = true
    }

    func releasePreview() {
        guard isPreviewHeld else { return }
        isPreviewHeld = false
        hidePreview()
        areaViews.forEach { $0.showsEmptyContent = showsEmptyContent }
    }

    private func noticeButton(at point: CGPoint) -> Clickable? {
        guard modal == nil, let button = notice?.button, view(at: point) === button else { return nil }
        return button
    }

    // MARK: Pointer

    /// How the canvas applies a cursor. Tests observe it without relying only on `NSCursor.current`.
    var applyCursor: (NSCursor) -> Void = { cursor in
        // The app may still have this one while macOS shows its arrow, and setting it again could do nothing.
        if cursor != .arrow, cursor == .current { NSCursor.arrow.set() }
        cursor.set()
    }
    /// The last place of the pointer in the canvas. `nil` when it left.
    private var pointer: CGPoint?
    /// The cursor this view last set while the pointer stayed inside it. `nil` after leaving the canvas or hitting an edge,
    /// where macOS may change the visible cursor without changing `NSCursor.current`.
    private var appliedCursor: NSCursor?
    /// The moves that still set the cursor again. In the first ones after the canvas gets the pointer back, macOS may put its
    /// arrow over what was set, and `NSCursor.current` does not tell.
    private var movesToRepeat = 0
    /// `false` while another app is in front.
    private var isAppActive = true
    /// `true` from a press inside an element until its release, so what is there keeps its cursor across exits.
    private var isContentDrag = false { didSet { busyMayHaveChanged() } }

    /// Whether the canvas may change the visible cursor right now.
    private var ownsPointer: Bool {
        isAppActive && !isContentDrag && window?.attachedSheet == nil
    }

    override func mouseEntered(with event: NSEvent) {
        appliedCursor = nil
        pointerMoved(event)
    }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        appliedCursor = nil
        updateCursor(leavingCanvas: true)
    }

    override func cursorUpdate(with event: NSEvent) {
        appliedCursor = nil
        pointerMoved(event)
    }

    func pointerMoved(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseUp {
            isContentDrag = false
            if !bounds.contains(point) {
                appliedCursor = nil
                window?.invalidateCursorRects(for: self)
            }
        }
        guard isAppActive, window?.attachedSheet == nil else {
            pointer = nil
            appliedCursor = nil
            return
        }
        pointer = bounds.contains(point) ? point : nil
        // A selection of text that ends out of the window also gives the arrow back, or the app would go on with its I-beam.
        updateCursor(endingCanvasGesture: event.type == .leftMouseUp, isMove: event.type == .mouseMoved)
    }

    /// The canvas decides for everything in it, because only what is on top under the pointer counts.
    private func updateCursor(endingCanvasGesture: Bool = false, leavingCanvas: Bool = false, isMove: Bool = false) {
        guard ownsPointer else {
            arrange.pointerMoved(to: nil)
            wiring.pointerMoved(to: nil)
            appliedCursor = nil
            return
        }
        wiring.pointerMoved(to: pointer)
        arrange.pointerMoved(to: pointer.flatMap { wiring.source(at: $0) } == nil && wiring.cursorInUse == nil ? pointer : nil)
        var shown = cursorInUse ?? pointer.flatMap(cursor)
        // Out of the canvas, reset to the arrow only when a canvas gesture ends or the drawing cursor leaves.
        if shown == nil, pointer == nil {
            if endingCanvasGesture, NSCursor.current != .arrow {
                shown = .arrow
            } else if leavingCanvas, NSCursor.current == Cursors.drawing {
                shown = .arrow
            }
        }
        guard let shown else {
            // The last one of the canvas stays until what is inside an element sets its own. To be seen with the first real one.
            appliedCursor = nil
            return
        }
        if appliedCursor == nil { movesToRepeat = 10 } else if isMove { movesToRepeat = max(0, movesToRepeat - 1) }
        if appliedCursor != shown || NSCursor.current != shown || (isMove && movesToRepeat > 0) { applyCursor(shown) }
        appliedCursor = pointer == nil ? nil : shown
    }

    /// Of the gesture, wherever the pointer goes. `nil` while there is none.
    private var cursorInUse: NSCursor? {
        if case .drawing = press { return Cursors.drawing }
        return wiring.cursorInUse ?? grouping.cursorInUse ?? arrange.cursorInUse
    }

    /// `nil` at the edges, where macOS shows how the window resizes, and over what is inside an element that sets its own.
    private func cursor(at point: CGPoint) -> NSCursor? {
        switch (window as? CanvasWindow)?.zone(at: convert(point, to: nil)) {
        case .edge: return nil
        case .macButton: return .arrow
        case .canvas, nil: break
        }
        if let chatPage, !hasCard {
            let found = view(at: point)
            if found?.isDescendant(of: chatPage) == true { return chatPage.cursor(over: found, at: point) }
        }
        if isToolActive, desk.contains(point), !isControl(point) {
            return isPreparing(at: point) ? .arrow : Cursors.drawing
        }
        if wiring.source(at: point) != nil { return .pointingHand }
        if let cursor = arrange.cursor(at: point) { return cursor }
        let found = view(at: point)
        if let button = found as? Clickable { return button.isEnabled ? .pointingHand : .arrow }
        if let element = element(withContent: found) {
            return element.contentCursor(at: element.convert(point, from: self))
        }
        if isFilterField(found, at: point) || isModalField(found) { return .iBeam }
        return isCardButton(found, at: point) ? .pointingHand : .arrow
    }

    /// A button drawn in SwiftUI. Only the card on top takes clicks. `found` is what a click at `point` reaches.
    private func isCardButton(_ found: NSView?, at point: CGPoint) -> Bool {
        // The map, the sidebar and the welcome card leave the rest to the person.
        guard let card = cards.first(where: { found?.isDescendant(of: $0) == true }), card === cards.first || !hasCard
        else { return false }
        return ClickArea.isShown(at: convert(point, to: nil), in: card)
    }

    /// The field where the person types in the panel. `found` is what a click at `point` reaches.
    private func isFilterField(_ found: NSView?, at point: CGPoint) -> Bool {
        for case let list? in [workspacePanel, sidebar] as [WorkspaceListHostView?] {
            if let field = list.filterField, found?.isDescendant(of: list) == true {
                return convert(field.bounds, from: field).contains(point)
            }
        }
        if let searchPanel, let field = searchPanel.searchField, found?.isDescendant(of: searchPanel) == true {
            return convert(field.bounds, from: field).contains(point)
        }
        return false
    }

    private func isModalField(_ found: NSView?) -> Bool {
        modal?.textAreas.contains { found?.isDescendant(of: $0) == true } ?? false
    }

    /// Whether the pointer gets to the text of this terminal, with nothing on top.
    func pointerReaches(_ screen: TerminalScreenView) -> Bool {
        guard let pointer else { return true }
        return !isToolActive && view(at: pointer) === screen
    }

    /// What this terminal shows instead of its own cursor, when it is not what the pointer reaches.
    func cursorAbove(_ screen: TerminalScreenView) -> NSCursor? {
        guard ownsPointer else { return nil }
        if let cursorInUse { return cursorInUse }
        guard let pointer else { return nil }
        // The edge that resizes takes a little of the text.
        if pointerReaches(screen) { return wiring.source(at: pointer) != nil ? .pointingHand : arrange.cursor(at: pointer) }
        // At the edges it is the one macOS already shows.
        return cursor(at: pointer) ?? .current
    }

    /// What a click here would reach.
    private func view(at point: CGPoint) -> NSView? {
        let found = hitTest(convert(point, to: superview))
        // The library puts views of its own over the text, such as its cursor.
        return frameViews.map(\.surface.screen).first { found?.isDescendant(of: $0) == true } ?? found
    }

    /// The window around the desk, which works as its title bar.
    func isTitleBar(_ point: CGPoint) -> Bool { !desk.contains(point) && view(at: point) === self }

    // MARK: Theme

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let newTheme = Theme(effectiveAppearance)
        if newTheme != theme { apply(newTheme) }
    }

    /// Also when macOS changes how colors have to be, with the same theme.
    func apply(_ newTheme: Theme) {
        theme = newTheme
        needsDisplay = true
        toolbar.apply(newTheme)
        createButton.apply(newTheme)
        createMenu?.apply(newTheme)
        deskCorners.forEach { $0.apply(newTheme) }
        workspaceStrip.apply(newTheme)
        worktreeBar.apply(newTheme)
        spacesButton.apply(newTheme)
        searchButton.apply(newTheme)
        emptyCanvasView.apply(newTheme)
        controlOutline.color = Tokens.of(newTheme).accent.ns
        zoomControls.apply(newTheme)
        showItems?.apply(newTheme)
        exitButton.apply(newTheme)
        enlargedLabel?.apply(newTheme)
        areaViews.forEach { $0.apply(newTheme) }
        wireViews.forEach { $0.apply(newTheme) }
        groupWires.forEach { $0.apply(newTheme) }
        groupNodes.forEach { $0.apply(newTheme) }
        elementViews.forEach { $0.apply(newTheme) }
        preview?.apply(newTheme)
        arrange.apply(newTheme)
        wiring.apply(newTheme)
        tip?.apply(newTheme)
        feedbackTip?.apply(newTheme)
        workspacePanel?.apply(newTheme)
        sidebar?.apply(newTheme)
        worktreePanel?.apply(newTheme)
        sidePanel?.apply(newTheme)
        searchPanel?.apply(newTheme)
        mapPanel?.apply(newTheme)
        welcomeView?.apply(newTheme)
        openingView?.apply(newTheme)
        chatPage?.apply(newTheme)
        notice?.apply(newTheme)
        dueReminder?.apply(newTheme)
        loading?.apply(newTheme)
        backdropLayer.apply(newTheme)
        modal?.apply(newTheme)
        onThemeChange?(newTheme)
    }

    override func accessibilityChildren() -> [Any]? {
        if let modal { return [modal] }
        if let openingView { return [openingView] }
        if let loading, !loading.isHidden { return [loading] }
        if let searchPanel { return [searchPanel] }
        if let createMenu { return [createMenu, createButton] }
        if let panel: NSView = workspacePanel ?? worktreePanel ?? sidePanel ?? mapPanel {
            var children: [Any] = [panel]
            if !workspaceStrip.isHidden { children.append(workspaceStrip) }
            if !worktreeBar.isHidden { children.append(worktreeBar) }
            if !spacesButton.isHidden { children.append(spacesButton) }
            if !searchButton.isHidden { children.append(searchButton) }
            if isSidebarShown, let sidebar { children.append(sidebar) }
            if mapPanel != nil {
                children.append(zoomControls)
                if !toolbar.isHidden { children.append(toolbar) }
                if !createButton.isHidden { children.append(createButton) }
                if isWelcomeShown, let welcomeView { children.append(welcomeView) }
            }
            if let notice { children.append(notice) }
            if let dueReminder { children.append(dueReminder) }
            return children
        }
        if let chatPage {
            let around: [NSView?] = [
                createButton, spacesButton, searchButton, toolbar, isSidebarShown ? sidebar : nil, chatPage, notice, dueReminder,
            ]
            return around.compactMap { $0 }.filter { !$0.isHidden }
        }
        // The layers say nothing of their own. What is in them does, as the sidebar.
        return super.accessibilityChildren().map { NSAccessibility.unignoredChildren(from: $0) }
    }

    // MARK: Drawing

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size, wasNarrow = isNarrow
        super.setFrameSize(newSize)
        guard changed else { return }
        needsDisplay = true
        // It would have other choices.
        if isNarrow != wasNarrow { show(createMenu: false) }
        // Also puts the desk in its place.
        updateChromeVisibility()
        placeEnlarged()
        updateShowItems()
        modal?.needsLayout = true
        if !inLiveResize { onResize?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // The pixels of another screen have another size.
        applyCamera()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onResize?()
    }

    override func layout() {
        super.layout()
        typealias R = Metrics.Rail
        toolbar.frame = rail
        let create = isNarrow ? R.narrowCreate : R.create
        createButton.frame = CGRect(origin: create, size: CGSize(width: Metrics.Button.create, height: Metrics.Button.create))
        spacesButton.frame = CGRect(origin: R.spaces, size: CGSize(width: Metrics.Button.rail, height: Metrics.Button.rail))
        searchButton.frame = CGRect(origin: R.search, size: CGSize(width: Metrics.Button.rail, height: Metrics.Button.rail))
        createMenu?.place(around: createButton.frame)
        placeHeader()
        sidebar?.place(in: bounds)
        placeChatPage()
        placeShowItems()
        openingView?.place(in: bounds)
        placePanelAndNotice()
        dueReminder?.place(in: desk)
        placeElementTools()
        if focusedControl === emptyCanvasView.openFolderButton { emptyCanvasView.layoutSubtreeIfNeeded() }
        placeFocusOutline()
    }

    private func placeHeader() {
        worktreeBar.place(in: bounds)
        let end = hasWorktrees ? worktreeBar.frame.minX
            : bounds.maxX - (isNarrow ? Metrics.WorktreeBar.narrowMargin : Metrics.WorktreeBar.margin)
        workspaceStrip.place(in: bounds, endingBefore: end)
        placeFocusOutline()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let tokens = Tokens.of(theme)
        DeskPainting.draw(in: bounds, desk: desk, rail: toolbar.isHidden ? nil : rail, theme, context)
        guard !arrange.previousPlaces.isEmpty else { return }
        context.clip(to: desk)
        tokens.previousPlace.ns.setStroke()
        tokens.previousPlaceFill.ns.setFill()
        for place in arrange.previousPlaces {
            typealias A = Metrics.Arrange
            let radius = Metrics.TerminalFrame.radius * shownCamera.scale
            let outline = NSBezierPath(roundedRect: shown(place), xRadius: radius, yRadius: radius)
            outline.fill()
            outline.lineWidth = A.previousPlaceThickness
            outline.setLineDash(A.previousPlaceDash, count: A.previousPlaceDash.count, phase: 0)
            outline.stroke()
        }
    }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { true }

    /// When the view with the keyboard leaves, AppKit gives it to the window, which does nothing with the keys.
    private func takeLostKeyboard() {
        guard let window, window.firstResponder === window else { return }
        if let chatPage, !hasCard { chatPage.takeKeyboard() } else { window.makeFirstResponder(self) }
    }

    /// Clicking the empty canvas takes the keyboard away from the element.
    override func mouseDown(with event: NSEvent) {
        welcomeView?.wantsKeyboard = false
        window?.makeFirstResponder(self)
        onEmptyClick?()
    }

    /// Without a focused element, most keys have nowhere to go, and the Mac does not need to beep.
    override func keyDown(with event: NSEvent) {
        // What is typed is for the chat, whatever had the keyboard before. What it does not want ends here.
        if let chatPage, !hasCard, window?.firstResponder === self {
            chatPage.take(event)
            return
        }
        // The buttons of the sidebar also leave here what they do not want.
        if takesCommands, !sidebarHasKeyboard, !isKeyboardInElement, let key = CanvasKey(event) { onKey?(key) }
    }
}

/// What a key does while the canvas has the keyboard.
enum CanvasKey: Equatable {
    /// To the nearest element that way.
    case choose(Direction)
    /// The same with ⇧, which is only for the node of a group: it goes farther.
    case push(Direction)
    case chooseNext(forward: Bool)
    case enlarge
    case clearSelection
    case deleteSelection

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return nil }
        switch (Int(scalar.value), modifiers) {
        case (NSTabCharacter, []): self = .chooseNext(forward: true)
        case (NSTabCharacter, .shift), (NSBackTabCharacter, .shift): self = .chooseNext(forward: false)
        case (NSCarriageReturnCharacter, []) where !event.isARepeat, (NSEnterCharacter, []) where !event.isARepeat:
            self = .enlarge
        // Held down, it may be the one that closed the question, which gave the selection back.
        case (0x1B, []) where !event.isARepeat: self = .clearSelection
        case (NSDeleteCharacter, []) where !event.isARepeat,
             (NSBackspaceCharacter, []) where !event.isARepeat,
             (NSDeleteFunctionKey, []) where !event.isARepeat:
            self = .deleteSelection
        case (_, []), (_, .shift):
            guard let direction = Direction(event) else { return nil }
            self = modifiers.isEmpty ? .choose(direction) : .push(direction)
        default: return nil
        }
    }
}

extension Direction {
    /// As the arrow keys write it.
    var key: String {
        let code = switch self {
        case .left: NSLeftArrowFunctionKey
        case .right: NSRightArrowFunctionKey
        case .up: NSUpArrowFunctionKey
        case .down: NSDownArrowFunctionKey
        }
        return String(utf16CodeUnits: [unichar(code)], count: 1)
    }

    /// `nil` when it is not an arrow. The modifiers do not matter.
    init?(_ event: NSEvent) {
        guard let found = Self.allCases.first(where: { $0.key == event.charactersIgnoringModifiers }) else { return nil }
        self = found
    }
}

extension Theme {
    init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// The veil drawn behind a highlighted terminal while a close question is about it.
private final class BackdropView: NSView {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        tokens.dialogOverlay.ns.setFill()
        bounds.fill()
    }
}
