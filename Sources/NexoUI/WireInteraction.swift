import AppKit
import NexoCanvas
import NexoProtocol

/// Has the gesture that pulls a wire from one terminal to another, or to a group, and what the canvas shows of it.
/// `CanvasView` hands it the events. The keyboard and VoiceOver get to the same end by another way.
///
/// Nothing is made here: `onDrop` says which two terminals the person joined, and whoever listens decides.
@MainActor
final class WireInteraction {
    /// From the first to the second. Also when they cannot be joined, or are the same.
    var onDrop: ((UUID, UUID) -> Void)?
    /// From the first, which is a terminal, to the second, which is a group. Also when it is already in it.
    var onDropOnGroup: ((UUID, UUID) -> Void)?
    /// With the keyboard, the person is looking at this one, which this wire may already join.
    var onConsider: ((UUID, _ wire: UUID?) -> Void)?
    /// The same, of a group.
    var onConsiderGroup: ((UUID, _ isConnected: Bool) -> Void)?
    /// The terminals of the project on the screen. Without them no frame has a port, and no wire can be pulled.
    var parties: [UUID: WireParty] = [:] { didSet { if parties != oldValue { targetsChanged() } } }
    /// The ones that exist.
    var wires: [CanvasWire] = [] { didSet { if wires != oldValue { targetsChanged() } } }

    /// Over the frames and under the bars of the canvas.
    let overlay: WireOverlayView
    private unowned let canvas: CanvasView
    private var gesture: Gesture?
    /// The one under the pointer, which shows its port. So does the one with the keyboard.
    private var hovered: UUID?

    private enum Gesture {
        /// Pressed at one point of the canvas, and now at another.
        case pulling(UUID, from: CGPoint, to: CGPoint, isClick: Bool)
        /// With the keyboard.
        case choosing(UUID, target: UUID)

        var source: UUID {
            switch self {
            case .pulling(let source, _, _, _), .choosing(let source, _): source
            }
        }
    }

    init(canvas: CanvasView) {
        self.canvas = canvas
        overlay = WireOverlayView(theme: canvas.theme)
    }

    // MARK: Who may be joined

    func refusal(from source: UUID, to target: UUID) -> WireRefusal? {
        guard let source = parties[source], let target = parties[target] else { return .plainShell }
        return .of(source, to: target, among: wires)
    }

    /// The terminals and the groups, the nearest ones first.
    func targets(from source: UUID) -> [UUID] {
        guard parties[source]?.canAsk == true else { return [] }
        return nearest(to: source) { refusal(from: source, to: $0) == nil } or: { isOpen($0, to: source) }
    }

    /// The same, and then the ones that it is already connected to: the keyboard gets to that wire, or to that line, this way.
    func choices(from source: UUID) -> [UUID] {
        targets(from: source) + nearest(to: source) { wire(from: source, to: $0) != nil } or: {
            isJoined($0, to: source) && !isOpen($0, to: source)
        }
    }

    private func wire(from source: UUID, to target: UUID) -> UUID? {
        if case .alreadyConnected(let wire) = refusal(from: source, to: target) { wire } else { nil }
    }

    /// Whether the person may put this terminal in it, or connect it from outside. One that only asks has nowhere else to go once
    /// it is there.
    private func isOpen(_ group: GroupDisplay, to terminal: UUID) -> Bool {
        guard let party = parties[terminal], party.canAsk, group.look != .inactive else { return false }
        guard let line = group.lines.first(where: { $0.terminal == terminal }) else { return true }
        return line.isOutside && party.role == .asksAndAnswers
    }

    private func isJoined(_ group: GroupDisplay, to terminal: UUID) -> Bool {
        group.look != .inactive && group.lines.contains { $0.terminal == terminal && $0.isOutside }
    }

    private func nearest(
        to source: UUID, _ isWanted: (UUID) -> Bool, or isGroupWanted: (GroupDisplay) -> Bool
    ) -> [UUID] {
        guard let origin = canvas.elementView(source)?.frame else { return [] }
        func distance(_ frame: CGRect) -> CGFloat { hypot(frame.midX - origin.midX, frame.midY - origin.midY) }
        let terminals = canvas.elementViews.filter { isWanted($0.elementID) }.map { (id: $0.elementID, frame: $0.frame) }
        let groups = canvas.groupNodes.filter { isGroupWanted($0.group) }.map { (id: $0.group.id, frame: $0.frame) }
        return (terminals + groups).sorted { distance($0.frame) < distance($1.frame) }.map(\.id)
    }

    /// The person joined these two.
    private func drop(_ source: UUID, on target: UUID) {
        if canvas.groupNode(target) != nil { onDropOnGroup?(source, target) } else { onDrop?(source, target) }
    }

    private func consider(_ target: UUID, from source: UUID) {
        if let group = canvas.groupNode(target)?.group {
            onConsiderGroup?(target, isJoined(group, to: source))
        } else {
            onConsider?(target, wire(from: source, to: target))
        }
    }

    /// Or the groups did.
    func targetsChanged() {
        switch gesture {
        case .pulling(let source, _, _, _) where parties[source]?.canAsk != true: canvas.cancelArranging()
        case .choosing(let source, let target) where !choices(from: source).contains(target): canvas.cancelArranging()
        default: break
        }
        refresh()
    }

    /// Of VoiceOver: from the frame of a terminal, one for each terminal or group it may be joined to.
    func actions(from source: UUID) -> [NSAccessibilityCustomAction] {
        targets(from: source).compactMap { target in
            let group = canvas.groupNode(target).map { "Ligar ao grupo \($0.group.name)" }
            guard let title = group ?? canvas.elementView(target).map({ "Conectar a \($0.spokenName)" }) else { return nil }
            return NSAccessibilityCustomAction(name: title) { [weak self] in
                guard let self, canvas.takesCommands, targets(from: source).contains(target) else { return false }
                drop(source, on: target)
                return true
            }
        }
    }

    // MARK: Port

    /// The frame whose port a press here takes. `nil` where a press is for something else.
    func source(at point: CGPoint) -> ElementFrameView? {
        guard !parties.isEmpty, canvas.canPullWire(at: point) else { return nil }
        for view in canvas.elementViews.reversed() {
            if let port = port(of: view), hypot(point.x - port.x, point.y - port.y) <= Metrics.Wire.portTarget { return view }
            if canvas.shownFrame(of: view).contains(point) { return nil }
        }
        return nil
    }

    /// The middle of it, on the canvas. `nil` for a terminal that cannot ask, and for one behind another there.
    private func port(of view: ElementFrameView) -> CGPoint? {
        guard parties[view.elementID]?.canAsk == true else { return nil }
        let middle = canvas.shownPoint(Self.port.point(on: view.frame))
        let inFront = canvas.elementViews.drop { $0 !== view }.dropFirst()
        return inFront.contains { canvas.shownFrame(of: $0).contains(middle) } ? nil : middle
    }

    private static let port = WirePort(side: .right, offset: Metrics.Wire.portOffset)

    /// `nil` when the pointer is nowhere, or is doing something else.
    func pointerMoved(to point: CGPoint?) {
        guard gesture == nil else { return }
        let found = parties.isEmpty ? nil : point.flatMap { point in
            source(at: point) ?? (canvas.canPullWire(at: point) ? frame(at: point) : nil)
        }
        guard hovered != found?.elementID else { return }
        hovered = found?.elementID
        refresh()
    }

    private func frame(at point: CGPoint) -> ElementFrameView? {
        canvas.elementViews.last { canvas.shownFrame(of: $0).contains(point) }
    }

    /// The one that gets the wire if the person lets go here. `nil` over what is on top of the canvas, also with a
    /// terminal below.
    private func target(at point: CGPoint) -> ElementFrameView? { canvas.reachesElements(at: point) ? frame(at: point) : nil }

    // MARK: Gesture

    func press(_ source: ElementFrameView, at point: CGPoint) {
        gesture = .pulling(source.elementID, from: point, to: point, isClick: true)
        refresh()
    }

    func drag(to point: CGPoint) {
        guard case .pulling(let source, let press, _, let isClick) = gesture else { return }
        gesture = .pulling(source, from: press, to: point, isClick: isClick && !CanvasMetrics.isDrag(from: press, to: point))
        refresh()
    }

    /// On the empty canvas, or on what is over it, it leaves nothing behind. The last movement may have been somewhere else.
    func release(at point: CGPoint) {
        drag(to: point)
        guard case .pulling(let source, _, _, let isClick) = gesture else { return }
        let target = isClick ? source : target(at: point)?.elementID, node = isClick ? nil : canvas.groupNode(at: point)
        gesture = nil
        refresh()
        if let node { onDropOnGroup?(source, node.group.id) } else if let target, parties[target] != nil { onDrop?(source, target) }
    }

    /// Leaves everything as it was.
    func cancel() {
        guard gesture != nil else { return }
        gesture = nil
        refresh()
        canvas.wiringChanged()
    }

    /// Whether the terminal it came from is still there. Without a gesture there is none to miss.
    var hasItsElements: Bool {
        switch gesture {
        case .pulling(let source, _, _, _): canvas.elementView(source) != nil
        case .choosing(let source, let target):
            canvas.elementView(source) != nil && (canvas.elementView(target) != nil || canvas.groupNode(target) != nil)
        case nil: true
        }
    }

    var cursorInUse: NSCursor? {
        if case .pulling = gesture { return .pointingHand }
        return nil
    }

    // MARK: Keyboard

    var isChoosing: Bool {
        if case .choosing = gesture { true } else { false }
    }

    /// Starts with the nearest one. Without any to join it to, nothing starts.
    func choose(from source: UUID) {
        guard let target = choices(from: source).first else { return }
        canvas.window?.makeFirstResponder(canvas)
        gesture = .choosing(source, target: target)
        refresh()
        canvas.wiringChanged()
        consider(target, from: source)
    }

    /// Every key is for the choice until it ends.
    func takeKey(_ event: NSEvent) {
        guard case .choosing(let source, let target) = gesture else { return }
        let isBackwards = event.modifierFlags.contains(.shift)
        switch event.charactersIgnoringModifiers {
        case "\u{1B}":
            guard !event.isARepeat else { return }
            cancel()
            canvas.elementView(source)?.takeKeyboard()
        case "\r", "\u{03}":
            guard !event.isARepeat else { return }
            cancel()
            drop(source, on: target)
        case "\t": move(by: isBackwards ? -1 : 1)
        case "\u{19}": move(by: -1)
        default:
            switch Direction(event) {
            case .right, .down: move(by: 1)
            case .left, .up: move(by: -1)
            case nil: break
            }
        }
    }

    private func move(by step: Int) {
        guard case .choosing(let source, let target) = gesture else { return }
        let choices = choices(from: source)
        guard let place = choices.firstIndex(of: target) else { return cancel() }
        let next = choices[(place + step + choices.count) % choices.count]
        gesture = .choosing(source, target: next)
        refresh()
        consider(next, from: source)
    }

    // MARK: What shows

    func apply(_ theme: Theme) { overlay.apply(theme) }

    /// After any change to the gesture, to who has the keyboard, or to where the frames are on the canvas.
    func refresh() {
        guard let gesture else {
            let isAway = canvas.isCovered || canvas.enlarged != nil
            let pointed = hovered.flatMap(canvas.elementView), focused = canvas.elementViews.first(where: \.isFocused)
            overlay.ports = isAway ? [] : [pointed, focused === pointed ? nil : focused].compactMap { $0.flatMap(port) }
            overlay.target = nil
            overlay.line = nil
            return
        }
        guard let source = canvas.elementView(gesture.source) else { return }
        switch gesture {
        case .pulling(_, _, _, isClick: true): show(from: source, to: nil, or: nil)
        case .pulling(let id, _, let point, _):
            if let node = canvas.groupNode(at: point), isOpen(node.group, to: id) { return show(from: source, to: node) }
            show(from: source, to: target(at: point).flatMap { refusal(from: id, to: $0.elementID) == nil ? $0 : nil }, or: point)
        case .choosing(_, let target):
            if let node = canvas.groupNode(target) { return show(from: source, to: node) }
            show(from: source, to: canvas.elementView(target), or: nil)
        }
    }

    private func show(from source: ElementFrameView, to target: ElementFrameView?, or free: CGPoint?) {
        guard let target else {
            let start = canvas.shownPoint(Self.port.point(on: source.frame))
            overlay.ports = [start]
            overlay.target = nil
            overlay.line = free.map { WireOverlayView.Line(start: start, end: $0, isJoined: false) }
            return
        }
        let side = WireCurve(from: source.frame, to: target.frame).end.side
        let end = WirePort(side: side, offset: Metrics.Wire.targetOffset).point(on: target.frame)
        show(from: source, to: end, on: canvas.shownFrame(of: target), radius: Metrics.TerminalFrame.radius)
    }

    /// Where the line of the group is going to be.
    private func show(from source: ElementFrameView, to node: GroupNodeView) {
        let end = CanvasGroup.path(from: source.frame, to: node.frame).end
        show(from: source, to: end, on: canvas.shown(node.frame), radius: Metrics.GroupNode.height / 2)
    }

    /// `end` and `radius` are in the document, and `area` is on the canvas.
    private func show(from source: ElementFrameView, to end: CGPoint, on area: CGRect, radius: CGFloat) {
        let start = canvas.shownPoint(Self.port.point(on: source.frame))
        overlay.ports = [start]
        overlay.target = .init(area: area, radius: radius * canvas.camera.scale)
        overlay.line = .init(start: start, end: canvas.shownPoint(end), isJoined: true)
    }
}

/// What pulling a wire shows, in points of the screen: no scale makes it thicker.
final class WireOverlayView: NSView {
    struct Line: Equatable {
        var start, end: CGPoint
        /// It ends on a terminal, and not on the pointer.
        var isJoined: Bool
    }

    struct Target: Equatable {
        var area: CGRect
        var radius: CGFloat
    }

    /// The middle of each one: of the terminal under the pointer, and of the one with the keyboard.
    var ports: [CGPoint] = [] { didSet { if ports != oldValue { needsDisplay = true } } }
    var line: Line? { didSet { if line != oldValue { needsDisplay = true } } }
    var target: Target? { didSet { if target != oldValue { needsDisplay = true } } }
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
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
        typealias W = Metrics.Wire
        typealias L = Metrics.WireLook
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let color = tokens.wire
        if let target {
            let outside = W.targetDistance, area = target.area.insetBy(dx: -outside, dy: -outside)
            context.addPath(Surface.path(area, radius: target.radius + outside))
            context.setFillColor(tokens.wireTargetFill.ns.cgColor)
            context.fillPath()
            context.addPath(Surface.path(area, radius: target.radius + outside))
            context.setStrokeColor(tokens.accent.ns.cgColor)
            context.setLineWidth(Metrics.focus)
            context.strokePath()
        }
        if let line {
            // As a wire that the person has not confirmed.
            let path = Self.path(of: line).cgPath
            context.setLineCap(.round)
            if !DisplayOptions.reducesTransparency {
                context.addPath(path)
                context.setStrokeColor(color.ns(L.haloOpacity).cgColor)
                context.setLineWidth(L.halo)
                context.strokePath()
            }
            context.addPath(path)
            context.setStrokeColor(color.ns.cgColor)
            context.setLineWidth(L.thickness)
            context.setLineDash(phase: 0, lengths: L.dash)
            context.strokePath()
            context.setLineDash(phase: 0, lengths: [])
        }
        for port in ports + (line.flatMap { $0.isJoined ? [$0.end] : nil } ?? []) {
            let dot = CGRect(x: port.x - L.end / 2, y: port.y - L.end / 2, width: L.end, height: L.end)
            context.setFillColor(color.ns.cgColor)
            context.fillEllipse(in: dot)
            context.setStrokeColor(tokens.canvas.ns.cgColor)
            context.setLineWidth(L.endRing)
            context.strokeEllipse(in: dot)
        }
    }

    /// It hangs, and less so when the ends are close.
    static func path(of line: Line) -> NSBezierPath {
        typealias W = Metrics.Wire
        let start = line.start, end = line.end, way: CGFloat = end.x < start.x ? -1 : 1
        let share = min(hypot(end.x - start.x, end.y - start.y) / W.previewReach, 1)
        let path = NSBezierPath()
        path.move(to: start)
        path.curve(
            to: end,
            controlPoint1: CGPoint(x: start.x + way * W.previewStart.width * share, y: start.y + W.previewStart.height * share),
            controlPoint2: CGPoint(x: end.x - way * W.previewEnd.width * share, y: end.y + W.previewEnd.height * share)
        )
        return path
    }
}
