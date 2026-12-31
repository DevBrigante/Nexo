import CoreGraphics
import Foundation

/// Document geometry, in points.
public enum CanvasMetrics {
    /// Of the strip at the top of the window, in view points.
    public static let header: CGFloat = 68
    public static let narrowHeader: CGFloat = 60
    /// What stays free on each side of the desk when everything is shown, in view points.
    public static let fitMargin: CGFloat = 24
    public static let footer: CGFloat = 34
    /// Up to this, in view points, a press that moves is still a click.
    public static let clickSlack: CGFloat = 4
    /// Up to this, in view points, the edges and the middles of the elements attract each other.
    public static let snapDistance: CGFloat = 6
    /// Of an area without terminals.
    public static let emptyArea = CGSize(width: 560, height: 334)
    /// From all there is on the canvas to a new area.
    public static let areaGap: CGFloat = 140
    /// Of the strip above an area, with its name.
    public static let areaLabel: CGFloat = 32
    /// The farthest a frame may start from zero, and the longest side it may have.
    static let positionLimit: CGFloat = 1_000_000
    static let sizeLimit: CGFloat = 100_000

    /// A window with less than this has no rail. The button that creates is over the desk.
    public static let narrowWidth: CGFloat = 900

    public static func isNarrow(_ width: CGFloat) -> Bool { width < narrowWidth }

    /// The part of the canvas where the elements show, in view points. Around it there is only the window. With `start`, only
    /// from there on: something is over what comes before.
    public static func desk(in viewport: CGSize, from start: CGFloat? = nil) -> CGRect {
        let isNarrow = isNarrow(viewport.width)
        let left: CGFloat = isNarrow ? 12 : 96, top: CGFloat = isNarrow ? narrowHeader : 72, margin: CGFloat = isNarrow ? 12 : 16
        let desk = CGRect(
            x: left, y: top, width: max(0, viewport.width - left - margin), height: max(0, viewport.height - top - margin)
        )
        guard let start, start > desk.minX else { return desk }
        let open = min(start, desk.maxX)
        return CGRect(x: open, y: desk.minY, width: desk.maxX - open, height: desk.height)
    }

    /// The part of the desk that takes what has to be whole in view, clear of the button that creates.
    static func fitArea(in viewport: CGSize, from start: CGFloat? = nil) -> CGRect {
        let desk = desk(in: viewport, from: start), left = isNarrow(viewport.width) ? 72 : fitMargin
        return CGRect(
            x: desk.minX + left, y: desk.minY + fitMargin, width: max(0, desk.width - left - fitMargin),
            height: max(0, desk.height - fitMargin * 2)
        )
    }

    /// Whether the layout file takes this frame.
    static func accepts(_ frame: CGRect) -> Bool {
        let origin = frame.origin, size = frame.size
        // Comparisons with NaN and infinity are false here.
        return abs(origin.x) <= positionLimit && abs(origin.y) <= positionLimit
            && size.width > 0 && size.width <= sizeLimit
            && size.height > 0 && size.height <= sizeLimit
    }

    public static func isDrag(from start: CGPoint, to pointer: CGPoint) -> Bool {
        hypot(pointer.x - start.x, pointer.y - start.y) > clickSlack
    }
}

/// What Git says of a worktree, for the area that has its folder.
public struct ListedWorktree: Equatable, Sendable {
    public var folder: String
    /// The branch or, with a detached HEAD, the start of the commit.
    public var title: String
    /// The one of the project, which has no area of its own.
    public var isCurrent: Bool
    /// Whether its folder can be used now.
    public var isReady: Bool
    /// The same wherever Git moves it. `nil` when nobody could tell.
    public var identity: String?
    /// Its folder may be there, but nobody can look now. When it comes back it may be any that Git moved.
    public var isOutOfReach: Bool

    public init(
        folder: String, title: String, isCurrent: Bool = false, isReady: Bool = true, identity: String? = nil,
        isOutOfReach: Bool = false
    ) {
        self.folder = folder
        self.title = title
        self.isCurrent = isCurrent
        self.isReady = isReady
        self.identity = identity
        self.isOutOfReach = isOutOfReach
    }
}

private let gap: CGFloat = 20
private let cascadeStep: CGFloat = 20

@MainActor
public final class CanvasModel {
    public internal(set) var document: CanvasDocument
    /// The elements the next action is about. Like the history, it is only in memory.
    public private(set) var selection: Set<UUID> = []
    private var history = LayoutHistory()
    /// The types this build shows. A terminal always is one of them.
    private let elements: [CanvasElement]
    /// The place of a terminal the service could not bring back for now. It is not on the canvas.
    private struct Waiting {
        var node: CanvasNode
        var isSetAside: Bool
        /// What it is right in front of, which may be another that waits. `nil` behind everything.
        var above: UUID?
    }

    /// The place of an area that is still to come. It counts for everything but the file.
    public var reserved: CGRect?

    /// From back to front.
    private var waiting: [Waiting] = []

    /// What goes to the file. The order is the one of the drawing, also for what waits.
    public var savedDocument: CanvasDocument {
        var saved = document
        for place in waiting {
            let below = saved.nodes.firstIndex { $0.id == place.above }
            saved.nodes.insert(place.node, at: below.map { $0 + 1 } ?? 0)
        }
        return saved
    }

    /// `elements` are the types it shows besides the terminal.
    public init(document: CanvasDocument, elements: [CanvasElement] = []) {
        self.document = document
        self.elements = [.terminal] + elements
    }

    /// The type of what is in this place. `nil` when this build has nothing to show there.
    public func element(of node: CanvasNode) -> CanvasElement? { elements.first { $0.kind == node.kind } }

    /// What the person sees and can act on, from back to front.
    var shownNodes: [CanvasNode] { document.nodes.filter { element(of: $0) != nil } }

    /// Replaces everything with what was saved.
    public func load(_ saved: CanvasDocument) {
        document = saved
        waiting = []
        selection = []
        history = LayoutHistory()
    }

    // MARK: Camera

    public var camera: Camera { document.camera?.camera ?? Camera() }

    /// `viewport` is the size of the canvas.
    public func setCamera(_ camera: Camera, viewport: CGSize) {
        document.camera = SavedCamera(camera: camera, viewport: viewport)
    }

    /// Of the terminals, of the nodes of the groups and of the empty areas.
    var items: [CGRect] {
        document.nodes.map(\.frame) + document.areas.filter { isEmpty($0.id) }.compactMap { bounds(of: $0.id) }
            + document.groups.map(\.frame) + [reserved].compactMap(\.self)
    }

    /// The area all items take. `nil` without any.
    public func contentBounds() -> CGRect? { Self.union(items) }

    static func union(_ frames: [CGRect]) -> CGRect? { frames.reduce(nil) { $0?.union($1) ?? $1 } }

    /// The saved camera, unless this canvas is too small for it: with an item that was in view now completely out, shows
    /// them all. Without a saved camera, that goes for every item. What is over the desk from its edge to `start` only counts
    /// for where they are shown: it comes and goes, and the camera of the person stays.
    public func reopeningCamera(in viewport: CGSize, from start: CGFloat? = nil) -> Camera {
        let expected = items.filter { frame in
            document.camera.map { $0.camera.shows(frame, in: CanvasMetrics.desk(in: $0.viewport)) } ?? true
        }
        let desk = CanvasMetrics.desk(in: viewport)
        if expected.allSatisfy({ camera.shows($0, in: desk) }) { return camera }
        return cameraShowingAll(in: viewport, from: start) ?? camera
    }

    /// `nil` when there is nothing to show. `start` is the one of `CanvasMetrics.desk`, here and in the next ones.
    public func cameraShowingAll(in viewport: CGSize, from start: CGFloat? = nil) -> Camera? {
        contentBounds().map { Camera.fitting($0, in: CanvasMetrics.fitArea(in: viewport, from: start)) }
    }

    // MARK: Elements

    /// Goes in front; a repeated id is not duplicated. With an area that is not on the canvas, it is of the project.
    public func add(
        _ id: UUID, as element: CanvasElement = .terminal, at frame: CGRect, in area: UUID? = nil, file: FileReference? = nil,
        title: String? = nil, appearance: TerminalAppearance? = nil
    ) {
        guard !document.nodes.contains(where: { $0.id == id }) else { return }
        document.nodes.append(CanvasNode(
            id: id, kind: element.kind, frame: frame, area: self.area(area)?.id, file: file, customTitle: title,
            terminalAppearance: appearance
        ))
    }

    /// The file has another name or is somewhere else, and its place here is the same. `true` if that changed something.
    @discardableResult
    public func setFile(_ file: FileReference, of id: UUID) -> Bool {
        guard let i = document.nodes.firstIndex(where: { $0.id == id }), document.nodes[i].file != file else { return false }
        document.nodes[i].file = file
        return true
    }

    /// `true` if the order changed.
    @discardableResult
    public func bringToFront(_ element: UUID) -> Bool { bringToFront([element]) }

    /// The order among them stays.
    @discardableResult
    public func bringToFront(_ elements: Set<UUID>) -> Bool {
        let before = document.nodes
        document.nodes = before.filter { !elements.contains($0.id) } + before.filter { elements.contains($0.id) }
        return document.nodes != before
    }

    /// In place of the previous selection. What is not on the canvas is left out.
    public func select(_ elements: Set<UUID>) {
        selection = elements.intersection(shownNodes.map(\.id))
    }

    /// Also a place that waits: the terminal is not coming back.
    @discardableResult
    public func remove(_ id: UUID) -> Bool {
        guard !waiting.contains(where: { $0.isSetAside && $0.node.id == id }) else { return false }
        let saved = savedDocument.nodes
        guard let place = saved.firstIndex(where: { $0.id == id && element(of: $0) != nil }) else { return false }
        // What waits in front of it is now in front of what was behind it.
        let below = place > 0 ? saved[place - 1].id : nil
        for i in waiting.indices where waiting[i].above == id { waiting[i].above = below }
        waiting.removeAll { $0.node.id == id }
        document.nodes.removeAll { $0.id == id }
        document.wires.removeAll { $0.touches(id) }
        keepGroups { $0 != id }
        leave(saved[place])
        selection.remove(id)
        history.forget(id)
        return true
    }

    /// What `restore` needs. `nil` when it is not on the canvas.
    public func place(of id: UUID) -> (node: CanvasNode, below: UUID?)? {
        guard let i = document.nodes.firstIndex(where: { $0.id == id }) else { return nil }
        return (document.nodes[i], i > 0 ? document.nodes[i - 1].id : nil)
    }

    /// Back where it was, in front of the same one. Without that one, it goes behind them all.
    public func restore(_ node: CanvasNode, above below: UUID?) {
        guard !document.nodes.contains(where: { $0.id == node.id }) else { return }
        var node = node
        node.area = area(node.area)?.id
        let place = document.nodes.firstIndex { $0.id == below }.map { $0 + 1 } ?? 0
        document.nodes.insert(node, at: place)
    }

    // MARK: Wires

    /// The one that joins these two, whichever way it goes.
    public func wire(between a: UUID, and b: UUID) -> CanvasWire? { document.wires.first { $0.pair == [a, b] } }

    /// `nil` when one of them has no place here, or when they are already joined.
    public func connect(_ source: UUID, to target: UUID, goesBothWays: Bool = false, id: UUID = UUID()) -> CanvasWire? {
        guard source != target, wire(between: source, and: target) == nil, !document.wires.contains(where: { $0.id == id }),
              let start = terminalFrame(source), let end = terminalFrame(target)
        else { return nil }
        let wire = CanvasWire(
            id: id, source: source, target: target, goesBothWays: goesBothWays, curve: WireCurve(from: start, to: end)
        )
        document.wires.append(wire)
        return wire
    }

    /// `true` if it was there.
    @discardableResult
    public func disconnect(_ wire: UUID) -> Bool {
        guard let i = document.wires.firstIndex(where: { $0.id == wire }) else { return false }
        document.wires.remove(at: i)
        return true
    }

    /// `true` if it was not so before.
    @discardableResult
    public func setGoesBothWays(_ goesBothWays: Bool, on wire: UUID) -> Bool {
        guard let i = document.wires.firstIndex(where: { $0.id == wire }), document.wires[i].goesBothWays != goesBothWays
        else { return false }
        document.wires[i].goesBothWays = goesBothWays
        return true
    }

    /// Where it is in the document. `frames` has the places of what the person is still moving. `nil` while one of its
    /// terminals waits.
    public func path(of wire: CanvasWire, moving frames: [UUID: CGRect] = [:]) -> WirePath? {
        guard let start = frames[wire.source] ?? terminalFrame(wire.source),
              let end = frames[wire.target] ?? terminalFrame(wire.target)
        else { return nil }
        return wire.curve.fitted(from: start, to: end).path(from: start, to: end)
    }

    func terminalFrame(_ id: UUID) -> CGRect? { document.nodes.first { $0.id == id && $0.isTerminal }?.frame }

    // MARK: Groups

    /// Each one goes on with the terminals that stay, and leaves when fewer than two of those inside do.
    private func keepGroups(_ stays: (UUID) -> Bool) {
        for i in document.groups.indices.reversed() {
            document.groups[i].members.removeAll { !stays($0.terminal) }
            guard document.groups[i].inside.count < 2 else { continue }
            forget(group: document.groups.remove(at: i).id)
        }
    }

    func forget(group: UUID) { history.forget(group) }

    // MARK: Areas

    // In all of this, `nil` is the area of the project.

    public var activeArea: UUID? { document.activeArea }

    /// `nil` also when it is not on the canvas.
    public func area(_ id: UUID?) -> CanvasArea? { document.areas.first { $0.id == id } }
    /// The one of the worktree with this identity, wherever it was. The folder tells only while one of them has no identity:
    /// it may have an area of now and another of a worktree that left.
    public func area(of folder: String, identity: String?) -> CanvasArea? {
        if let identity, let known = document.areas.first(where: { $0.identity == identity }) { return known }
        let here = document.areas.filter { $0.folder == folder }
        return here.first { $0.identity == nil } ?? (identity == nil ? here.last : nil)
    }

    /// The one in front among what it shows.
    public func frontElement(in area: UUID?) -> UUID? { shownNodes.last { $0.area == area }?.id }
    /// With nothing in it to see. Terminals that wait may still have a place there.
    public func isEmpty(_ area: UUID?) -> Bool { !document.nodes.contains { $0.area == area } }

    /// What all there is in it takes or, with nothing, its own place, which is the one of the terminals that wait. The one of
    /// the project has no place of its own.
    public func bounds(of area: UUID?) -> CGRect? {
        if let taken = Self.union(document.nodes.filter { $0.area == area }.map(\.frame)) { return taken }
        guard let known = self.area(area) else { return nil }
        return Self.union(waiting.map(\.node).filter { $0.area == area }.map(\.frame)) ?? known.frame
    }

    /// Bounds of every area (project and worktree areas) computed in a single pass over nodes and waiting terminals.
    public func boundsByArea() -> [UUID?: CGRect] {
        var result: [UUID?: CGRect] = [:]
        for node in document.nodes {
            result[node.area] = result[node.area].map { $0.union(node.frame) } ?? node.frame
        }
        var waitingBounds: [UUID?: CGRect] = [:]
        for place in waiting where result[place.node.area] == nil {
            waitingBounds[place.node.area] = waitingBounds[place.node.area]
                .map { $0.union(place.node.frame) } ?? place.node.frame
        }
        for area in document.areas where result[area.id] == nil {
            result[area.id] = waitingBounds[area.id] ?? area.frame
        }
        return result
    }

    /// The same, with the strip of its name.
    public func labelledBounds(of area: UUID?) -> CGRect? { bounds(of: area).map(Self.labelled) }

    private static func labelled(_ bounds: CGRect) -> CGRect {
        let label = CanvasMetrics.areaLabel
        return CGRect(x: bounds.minX, y: bounds.minY - label, width: bounds.width, height: bounds.height + label)
    }

    /// The area of a drawing that starts here: the one of what is under it, the smallest one around it or, on free
    /// space, the active one.
    public func destination(from point: CGPoint) -> UUID? {
        if let node = document.nodes.last(where: { $0.frame.contains(point) }) { return node.area }
        var smallest: (area: UUID?, size: CGFloat)?
        let areas: [UUID?] = [nil] + document.areas.map { Optional($0.id) }
        for area in areas {
            guard let bounds = self.bounds(of: area), bounds.contains(point) else { continue }
            let size = bounds.width * bounds.height
            if smallest.map({ size < $0.size }) ?? true { smallest = (area, size) }
        }
        if let smallest { return smallest.area }
        return activeArea
    }

    /// `true` if it was another one.
    @discardableResult
    public func activate(_ area: UUID?) -> Bool {
        let before = document.activeArea
        document.activeArea = self.area(area)?.id
        return document.activeArea != before
    }

    /// Where a new area goes: to the right of all there is, from its top, or in the middle of the visible area of an empty
    /// canvas.
    public func placeForArea(visibleArea: CGRect) -> CGRect {
        let size = CanvasMetrics.emptyArea, limit = CanvasMetrics.positionLimit
        var origin = CGPoint(
            x: (visibleArea.midX - size.width / 2).rounded(), y: (visibleArea.midY - size.height / 2).rounded()
        )
        if let content = contentBounds() { origin = CGPoint(x: content.maxX + CanvasMetrics.areaGap, y: content.minY) }
        origin = CGPoint(x: min(max(origin.x, -limit), limit), y: min(max(origin.y, -limit), limit))
        return CGRect(origin: origin, size: size)
    }

    /// For elements that are not terminals and came without a place, in rows beside everything else.
    public func placesForLost(_ count: Int, size: CGSize, gap: CGFloat, inRow: Int, visibleArea: CGRect) -> [CGRect] {
        let start = placeForArea(visibleArea: visibleArea).origin, limit = CanvasMetrics.positionLimit
        return (0..<count).map { i in
            let x = start.x + CGFloat(i % inRow) * (size.width + gap), y = start.y + CGFloat(i / inRow) * (size.height + gap)
            return CGRect(origin: CGPoint(x: min(x, limit), y: min(y, limit)), size: size)
        }
    }

    /// The area of this worktree. One that is not on the canvas yet gets its place, without terminals: `place`, or the one of
    /// any new area. `nil` for the one of the project, and for one whose folder cannot be used now.
    public func addArea(
        for worktree: ListedWorktree, visibleArea: CGRect, at place: CGRect? = nil, origin: String? = nil
    ) -> UUID? {
        if let known = area(of: worktree.folder, identity: worktree.identity) {
            // A list with something missing did not take it there, and now the person asks for this one.
            if worktree.identity != nil, worktree.isReady, let i = document.areas.firstIndex(where: { $0.id == known.id }) {
                document.areas[i].folder = worktree.folder
                document.areas[i].branch = worktree.title
                document.areas[i].identity = worktree.identity
                if let origin, document.areas[i].origin == nil { document.areas[i].origin = origin }
            }
            return known.id
        }
        guard worktree.isReady, !worktree.isCurrent else { return nil }
        let new = CanvasArea(
            folder: worktree.folder, branch: worktree.title, identity: worktree.identity, origin: origin,
            frame: place ?? placeForArea(visibleArea: visibleArea)
        )
        // What the file would refuse would stop everything else from being saved.
        guard new.isValid else { return nil }
        document.areas.append(new)
        return new.id
    }

    /// What Git said of the worktrees. An area is of the one with its identity, and the folder only tells while it has none:
    /// another worktree may come to the same folder, and gets nothing of what was there. Only a complete reading takes
    /// something from one place to another: the area of one that Git moved goes along to its new folder, the one the project
    /// is in now becomes the one of the project, and an empty one whose worktree is no longer there leaves. Never one that is
    /// in `busy`, nor one that still has terminals, which stays as it is. Returns `true` if something in the file changed.
    @discardableResult
    public func update(
        with worktrees: [ListedWorktree], isComplete: Bool, busy: Set<UUID> = [], project: String
    ) -> Bool {
        let before = savedDocument, used = Set(before.nodes.compactMap(\.area))
        let identities = Set(before.areas.compactMap(\.identity)), folders = Set(before.areas.map(\.folder))
        var movable: [String: ListedWorktree] = [:]
        for worktree in worktrees where isComplete && worktree.isReady && !worktree.isCurrent {
            if let identity = worktree.identity { movable[identity] = worktree }
        }
        // It may be any of those that are not where they were. The folder of an area says who is in it only until Git shows
        // the one of that area somewhere else.
        let found = Set(worktrees.compactMap(\.identity))
        let left = Set(before.areas.filter { $0.identity.map(found.contains) == true }.map(\.folder))
        let hasStranger = worktrees.contains {
            $0.isOutOfReach && (!folders.contains($0.folder) || left.contains($0.folder))
        }

        for (i, area) in before.areas.enumerated().reversed() {
            let moved = busy.contains(area.id) ? nil : area.identity.flatMap { movable[$0] }
            if let worktree = moved ?? worktrees.first(where: { $0.folder == area.folder }) {
                let isNewlyKnown = area.identity == nil && worktree.identity.map(identities.contains) == false
                if worktree.identity == area.identity || isNewlyKnown {
                    document.areas[i].folder = worktree.folder
                    document.areas[i].branch = worktree.title
                    document.areas[i].identity = worktree.identity
                    if worktree.isCurrent, isComplete, !hasKeptPlaces(in: area.id) { mergeIntoProject(at: i) }
                    continue
                }
                // It may still be the one of this area.
                if worktree.identity == nil { continue }
            }
            guard isComplete, !busy.contains(area.id), !used.contains(area.id), area.identity == nil || !hasStranger
            else { continue }
            // After the project moves, Git goes on with the old path of what was inside until someone repairs it.
            let hasOldPath = FolderPath.rest(of: area.folder, in: project).map { rest in
                worktrees.contains {
                    !$0.isReady && $0.folder.hasSuffix(rest) && FolderPath.rest(of: $0.folder, in: project) == nil
                }
            }
            if hasOldPath == true { continue }
            document.areas.remove(at: i)
            if document.activeArea == area.id { document.activeArea = nil }
        }
        return savedDocument != before
    }

    private func hasKeptPlaces(in area: UUID) -> Bool {
        waiting.contains { $0.isSetAside && $0.node.area == area }
    }

    /// Whether this area exists and has no kept terminal places preventing removal.
    public func canRemoveArea(_ id: UUID) -> Bool {
        !hasKeptPlaces(in: id) && document.areas.contains { $0.id == id }
    }

    /// The worktree of this area is gone, with its folder. A terminal that ended has already left, and any that is still here,
    /// or that waits for the service, stays where it is and is of the project. `false` when there is no such area.
    @discardableResult
    public func removeArea(_ id: UUID) -> Bool {
        guard !hasKeptPlaces(in: id), let i = document.areas.firstIndex(where: { $0.id == id }) else { return false }
        mergeIntoProject(at: i)
        return true
    }

    /// The project is now in the worktree of this area, or that one is gone. What is in it stays where it is.
    private func mergeIntoProject(at i: Int) {
        let id = document.areas.remove(at: i).id
        for i in document.nodes.indices where document.nodes[i].area == id { document.nodes[i].area = nil }
        for i in waiting.indices where waiting[i].node.area == id { waiting[i].node.area = nil }
        if document.activeArea == id { document.activeArea = nil }
    }

    /// The folder of the project went from one place to another, and so did the worktrees inside it. Returns `true` if
    /// something changed.
    @discardableResult
    public func moveAreas(from old: String, to new: String) -> Bool {
        let before = document.areas
        for i in before.indices {
            guard let rest = FolderPath.rest(of: before[i].folder, in: old) else { continue }
            var moved = before[i]
            moved.folder = FolderPath.joining(new, rest)
            if moved.isValid, !document.areas.contains(where: { $0.id != moved.id && $0.key == moved.key }) {
                document.areas[i] = moved
            }
        }
        return document.areas != before
    }

    /// The area of the innermost worktree that has this folder. `project` is the folder of the one of the project.
    private func innermostArea(with folder: String, project: String?) -> UUID? {
        func depth(_ worktree: String) -> Int? {
            FolderPath.rest(of: folder, in: worktree) == nil ? nil : FolderPath.normal(worktree).utf8.count
        }
        var innermost: UUID?, deepest = project.flatMap(depth) ?? 0
        for area in document.areas {
            guard let depth = depth(area.folder), depth > deepest else { continue }
            (innermost, deepest) = (area.id, depth)
        }
        return innermost
    }

    /// An area left with nothing is where the last thing was.
    private func leave(_ node: CanvasNode) {
        guard let i = document.areas.firstIndex(where: { $0.id == node.area }),
              !savedDocument.nodes.contains(where: { $0.area == node.area }) else { return }
        document.areas[i].frame = CGRect(origin: node.frame.origin, size: CanvasMetrics.emptyArea)
    }

    /// The same camera while the whole area is in view, with its name. Otherwise it moves only as far as it takes, and gets
    /// farther only when the area does not fit. An empty project opens free space when a worktree is in view.
    public func cameraShowing(_ area: UUID?, in viewport: CGSize, from start: CGFloat? = nil) -> Camera {
        if let frame = bounds(of: area) { return cameraShowing(areaIn: frame, in: viewport, from: start) }
        guard area == nil, !waiting.contains(where: { $0.node.area == nil }) else { return camera }
        return cameraShowingEmptyProject(in: viewport, from: start)
    }

    private func cameraShowingEmptyProject(in viewport: CGSize, from start: CGFloat?) -> Camera {
        let desk = CanvasMetrics.desk(in: viewport, from: start)
        guard !desk.isEmpty else { return camera }
        let occupied = boundsByArea().values.map(Self.labelled) + document.groups.map(\.frame) + [reserved].compactMap(\.self)
        let visible = camera.toDocument(desk)
        guard occupied.contains(where: visible.intersects) else { return camera }

        // Each interval describes the camera origins that would place an occupied area inside the desk.
        let relativeDesk = Camera(scale: camera.scale).toDocument(desk)
        let margin = CanvasMetrics.fitMargin / camera.scale
        let columns = occupied.filter { $0.minY < visible.maxY && $0.maxY > visible.minY }.map {
            ($0.minX - relativeDesk.maxX - margin)...($0.maxX - relativeDesk.minX + margin)
        }
        let rows = occupied.filter { $0.minX < visible.maxX && $0.maxX > visible.minX }.map {
            ($0.minY - relativeDesk.maxY - margin)...($0.maxY - relativeDesk.minY + margin)
        }
        let origin = camera.origin
        let candidates = [
            Self.nearestFreeOrigin(origin.x, avoiding: columns).map { CGPoint(x: $0, y: origin.y) },
            Self.nearestFreeOrigin(origin.y, avoiding: rows).map { CGPoint(x: origin.x, y: $0) },
        ].compactMap(\.self)
        guard let next = candidates.min(by: {
            abs($0.x - origin.x) + abs($0.y - origin.y) < abs($1.x - origin.x) + abs($1.y - origin.y)
        }) else { return camera }
        return Camera(origin: next, scale: camera.scale)
    }

    private static func nearestFreeOrigin(_ current: CGFloat, avoiding intervals: [ClosedRange<CGFloat>]) -> CGFloat? {
        let sorted = intervals.sorted { $0.lowerBound < $1.lowerBound }
        var before = current, after = current
        for range in sorted.reversed() where range.lowerBound < before && before < range.upperBound {
            before = range.lowerBound
        }
        for range in sorted where range.lowerBound < after && after < range.upperBound {
            after = range.upperBound
        }
        return [before, after].filter(Camera.originLimits.contains).min { abs($0 - current) < abs($1 - current) }
    }

    /// For an area with this place, even if it is still to come.
    public func cameraShowing(areaIn place: CGRect, in viewport: CGSize, from start: CGFloat? = nil) -> Camera {
        cameraShowing(Self.labelled(place), in: viewport, from: start)
    }

    /// The same camera while this element is whole in view. Otherwise it moves only as far as it takes, and gets farther
    /// only when it does not fit.
    public func cameraShowing(terminal id: UUID, in viewport: CGSize, from start: CGFloat? = nil) -> Camera {
        guard let frame = shownNodes.first(where: { $0.id == id })?.frame else { return camera }
        return cameraShowing(frame, in: viewport, from: start)
    }

    /// The same camera while `content` is whole in view. Otherwise it moves only as far as it takes, and gets farther
    /// only when `content` does not fit.
    public func cameraShowing(_ content: CGRect, in viewport: CGSize, from start: CGFloat? = nil) -> Camera {
        let desk = CanvasMetrics.desk(in: viewport, from: start)
        // Half a point is more than any rounding error, and too little for anyone to see.
        if desk.insetBy(dx: -0.5, dy: -0.5).contains(camera.toView(content)) { return camera }
        let space = CanvasMetrics.fitArea(in: viewport, from: start)
        let fits = min(space.width / content.width, space.height / content.height)
        let middle = CGPoint(x: desk.midX, y: desk.midY)
        let near = fits < camera.scale ? camera.zoomed(to: fits, at: middle) : camera
        return near.revealing(content, in: space)
    }

    // MARK: Arrange

    public var canUndo: Bool { !history.done.isEmpty }
    public var canRedo: Bool { !history.undone.isEmpty }

    /// Puts these elements in these places, as one step to undo. Returns `nil` when nothing changes. An unknown element
    /// or a frame the layout file would refuse stops all of it. The node of a group counts as an element here.
    public func apply(_ frames: [UUID: CGRect], as kind: LayoutChange.Kind) -> LayoutChange? {
        change(to: frames, as: kind, isNudge: false)
    }

    /// One press of an arrow: with those right before it, it is a single step to undo.
    public func nudge(group: UUID, by offset: CGVector) -> LayoutChange? {
        guard let frame = self.group(group)?.frame else { return nil }
        return change(to: [group: frame.offsetBy(dx: offset.dx, dy: offset.dy)], as: .move, isNudge: true)
    }

    private func change(to frames: [UUID: CGRect], as kind: LayoutChange.Kind, isNudge: Bool) -> LayoutChange? {
        let places = document.nodes.map { ($0.id, $0.frame) } + document.groups.map { ($0.id, $0.frame) }
        let current = Dictionary(places) { first, _ in first }
        guard frames.allSatisfy({ current[$0.key] != nil && CanvasMetrics.accepts($0.value) }) else { return nil }
        let after = frames.filter { current[$0.key] != $0.value }
        guard !after.isEmpty else { return nil }
        let change = LayoutChange(kind: kind, before: current.filter { after[$0.key] != nil }, after: after)
        history.add(change, isNudge: isNudge)
        place(after)
        return change
    }

    /// The same, to the selected ones.
    public func arrange(_ arrangement: Arrangement) -> LayoutChange? {
        let selected = document.nodes.filter { selection.contains($0.id) }.map { ($0.id, $0.frame) }
        let kind: LayoutChange.Kind = switch arrangement {
        case .alignTop: .align
        case .distribute: .distribute
        }
        return apply(arrangement.placing(Dictionary(uniqueKeysWithValues: selected)), as: kind)
    }

    /// What changed now: `after` is what to show. `nil` when there is nothing to undo.
    public func undo() -> LayoutChange? {
        let change = history.undo()
        if let change { place(change.after) }
        return change
    }

    public func redo() -> LayoutChange? {
        let change = history.redo()
        if let change { place(change.after) }
        return change
    }

    private func place(_ frames: [UUID: CGRect]) {
        for i in document.nodes.indices {
            if let frame = frames[document.nodes[i].id] { document.nodes[i].frame = frame }
        }
        for i in document.groups.indices {
            if let frame = frames[document.groups[i].id] { document.groups[i].frame = frame }
        }
        for (i, wire) in document.wires.enumerated() {
            guard let start = terminalFrame(wire.source), let end = terminalFrame(wire.target) else { continue }
            document.wires[i].curve = wire.curve.fitted(from: start, to: end)
        }
    }

    /// The service says which terminals exist; the layout says where they go. A terminal without a place gets one in the
    /// visible area, and goes to the worktree its folder is in: `folders` has the ones of the terminals, and `project` is the
    /// one of the project. With `keepingPlaces`, a terminal that is not there may still come back, and its place waits in the
    /// file. What is not a terminal is none of the service's business. Returns `true` if something in the file changed.
    @discardableResult
    public func reconcile(
        alive: [(id: UUID, size: CGSize)], visibleArea: CGRect, folders: [UUID: String] = [:], project: String? = nil,
        keepingPlaces: Bool = false, settingAside: Set<UUID> = []
    ) -> Bool {
        let existing = Set(alive.map(\.id))
        let before = savedDocument
        // In whole points, so that the frame is sharp at its real size.
        let left = visibleArea.minX.rounded(.up), top = visibleArea.minY.rounded(.up)
        let area = CGRect(
            x: left, y: top, width: visibleArea.maxX.rounded(.down) - left, height: visibleArea.maxY.rounded(.down) - top
        )
        func isHere(_ node: CanvasNode) -> Bool { !node.isTerminal || existing.contains(node.id) }
        var known = before.nodes
        // The id is of the terminal, which would stay out of the canvas, and so the place is of it too.
        for i in known.indices where existing.contains(known[i].id) { known[i].kind = .terminal }
        let absent = known.filter { !isHere($0) }
        document.nodes = known.filter(isHere)
        let retained = known.filter { isHere($0) || keepingPlaces || settingAside.contains($0.id) }
        waiting = retained.indices.filter { !isHere(retained[$0]) }.map {
            Waiting(node: retained[$0], isSetAside: settingAside.contains(retained[$0].id),
                    above: $0 > 0 ? retained[$0 - 1].id : nil)
        }
        // As when each one closes, so that no step to undo is left about a terminal that did not come back.
        for node in absent {
            selection.remove(node.id)
            history.forget(node.id)
            leave(node)
        }
        let placed = Set(retained.map(\.id))
        document.wires.removeAll { !placed.isSuperset(of: $0.pair) }
        keepGroups(placed.contains)
        let reservedPlaces = waiting.filter(\.isSetAside).map { $0.node.frame }
        for (terminal, size) in alive where !document.nodes.contains(where: { $0.id == terminal }) {
            let occupied = document.nodes.map(\.frame) + reservedPlaces
            var frame = Self.freeSpot(of: size, among: occupied, visibleArea: area)
            // When even the cascade overlaps a hidden terminal, extend the canvas instead.
            if reservedPlaces.contains(where: { Self.overlaps($0, frame) }), let bounds = Self.union(occupied) {
                let candidates = [CGPoint(x: bounds.maxX + gap, y: top), CGPoint(x: left, y: bounds.maxY + gap),
                                  CGPoint(x: bounds.minX - gap - size.width, y: top), CGPoint(x: left, y: bounds.minY - gap - size.height)]
                if let place = candidates.map({ CGRect(origin: $0, size: size) }).first(where: CanvasMetrics.accepts) {
                    frame = place
                } else {
                    // The occupied bounds can span all four limits without filling the space between them.
                    let limit = CanvasMetrics.positionLimit
                    let canvas = CGRect(x: -limit, y: -limit, width: 2 * limit + size.width, height: 2 * limit + size.height)
                    frame = Self.scan(size, reservedPlaces, area: canvas, margin: 0, overflow: 0) ?? frame
                }
            }
            add(terminal, at: frame, in: folders[terminal].flatMap { innermostArea(with: $0, project: project) })
        }
        return savedDocument != before
    }

    static func freeSpot(of size: CGSize, among occupied: [CGRect], visibleArea area: CGRect) -> CGRect {
        let attempts: [(margin: CGFloat, overflow: CGFloat)] = [(gap, 0), (0, 0), (0, CanvasMetrics.footer)]
        for (margin, overflow) in attempts {
            if let frame = scan(size, occupied, area: area, margin: margin, overflow: overflow) {
                return frame
            }
        }
        return cascade(size, occupied, area: area)
    }

    /// Testing the edges of the area and of the frames is enough: if there is room, some spot touches them.
    private static func scan(
        _ size: CGSize, _ occupied: [CGRect], area: CGRect, margin: CGFloat, overflow: CGFloat
    ) -> CGRect? {
        let lowestX = area.minX
        let highestX = area.maxX - size.width
        let lowestY = area.minY
        let highestY = area.maxY + overflow - size.height
        guard lowestX <= highestX, lowestY <= highestY else { return nil }

        let reach = CGRect(x: lowestX, y: lowestY, width: area.maxX - lowestX, height: highestY + size.height - lowestY)
            .insetBy(dx: -margin, dy: -margin)
        let nearby = occupied.filter { $0.intersects(reach) }

        var xs: Set<CGFloat> = [lowestX, highestX]
        var ys: Set<CGFloat> = [lowestY, highestY]
        for other in nearby {
            xs.formUnion([other.maxX + margin, other.minX - margin - size.width])
            ys.formUnion([other.maxY + margin, other.minY - margin - size.height])
        }
        let columns = xs.filter { $0 >= lowestX && $0 <= highestX }.sorted()
        for y in ys.filter({ $0 >= lowestY && $0 <= highestY }).sorted() {
            for x in columns {
                let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
                let withMargin = frame.insetBy(dx: -margin, dy: -margin)
                let isFree = nearby.allSatisfy { !overlaps(withMargin, $0) }
                if isFree { return frame }
            }
        }
        return nil
    }

    /// Touching does not count.
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY
    }

    private static func cascade(_ size: CGSize, _ occupied: [CGRect], area: CGRect) -> CGRect {
        let start = CGRect(
            origin: CGPoint(x: area.minX + cascadeStep, y: area.minY),
            size: size
        )
        var frame = start
        while occupied.contains(frame) {
            frame = frame.offsetBy(dx: cascadeStep, dy: cascadeStep)
            // With every position taken, there is nothing to skip: use the start again.
            if frame.maxX > area.maxX || frame.maxY > area.maxY { return start }
        }
        return frame
    }
}
