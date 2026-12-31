import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

private let window = CGSize(width: 1120, height: 780)
/// Of the default window at 100%, below the strip at the top.
private let screen = CGRect(x: 0, y: 62, width: 1120, height: 718)

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 560, _ height: CGFloat = 334) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

private func area(
    _ folder: String, _ frame: CGRect = rect(0, 0), branch: String? = nil, identity: String? = nil
) -> CanvasArea {
    CanvasArea(folder: folder, branch: branch, identity: identity, frame: frame)
}

/// The same, in another folder.
private func area(_ area: CanvasArea, in folder: String) -> CanvasArea {
    var moved = area
    moved.folder = folder
    return moved
}

@MainActor
private func model(
    _ nodes: [(CGRect, UUID?)] = [], _ areas: [CanvasArea] = [], active: UUID? = nil, camera: Camera = Camera()
) -> (CanvasModel, [UUID]) {
    let nodes = nodes.map { CanvasNode(terminal: UUID(), frame: $0.0, area: $0.1) }
    let document = CanvasDocument(
        id: UUID(), nodes: nodes, camera: SavedCamera(camera: camera, viewport: window), areas: areas, activeArea: active
    )
    return (CanvasModel(document: document), nodes.map(\.id))
}

@MainActor
@Suite struct AreaTests {
    // MARK: A new one

    @Test func `it comes to the right of everything, or in the middle of an empty canvas`() {
        for (nodes, areas, origin) in [
            ([], [], CGPoint(x: 280, y: 254)),
            ([(rect(100, 80, 600, 400), nil)], [], CGPoint(x: 840, y: 80)),
            ([(rect(100, 80, 600, 400), nil)], [area("/busca", rect(840, 200))], CGPoint(x: 1540, y: 80)),
        ] as [([(CGRect, UUID?)], [CanvasArea], CGPoint)] {
            let (m, _) = model(nodes, areas), before = m.document
            let new = ListedWorktree(folder: "/exportar", title: "feat/exportar"), id = m.addArea(for: new, visibleArea: screen)
            #expect(id != nil && m.document.areas.dropLast() == areas[...] && m.document.nodes == before.nodes)
            let added = m.area(of: "/exportar", identity: nil)
            #expect(added?.id == id && added?.frame == rect(origin.x, origin.y) && added?.branch == "feat/exportar")
            #expect(m.camera == before.camera?.camera && m.activeArea == nil)
            // The same worktree has one place, also after its folder is gone.
            let gone = ListedWorktree(folder: "/exportar", title: "feat/exportar", isReady: false)
            #expect(m.addArea(for: new, visibleArea: screen) == id && m.addArea(for: gone, visibleArea: screen) == id)
            #expect(m.document.areas.count == areas.count + 1 && !m.canUndo)
        }
    }

    @Test func `the one of the project and one without its folder get no place`() {
        let (m, _) = model()
        for worktree in [
            ListedWorktree(folder: "/app", title: "main", isCurrent: true), ListedWorktree(folder: "/gone", title: "gone", isReady: false),
            ListedWorktree(folder: "relative", title: "relative"),
        ] {
            #expect(m.addArea(for: worktree, visibleArea: screen) == nil)
        }
        #expect(m.document.areas.isEmpty)
    }

    @Test func `it never goes where the file would refuse it`() {
        let (m, _) = model([(rect(999_900, -1_000_000, 50_000), nil)])
        #expect(m.addArea(for: ListedWorktree(folder: "/far", title: "far"), visibleArea: screen) != nil)
        #expect(m.document.areas.map(\.frame) == [rect(1_000_000, -1_000_000)])
    }

    @Test func `the camera moves only as far as it takes, and gets farther only when it has to`() {
        let terminal = rect(100, 80, 600, 400)
        let (m, _) = model([(terminal, nil)], [area("/exportar", rect(840, 80))]), id = m.document.areas[0].id
        let shown = m.cameraShowing(id, in: window)
        #expect(shown == Camera(origin: CGPoint(x: 320, y: -48)))
        m.setCamera(shown, viewport: window)
        #expect(m.cameraShowing(id, in: window) == shown)

        // In view without any margin is in view.
        let near = Camera(origin: CGPoint(x: 744, y: -24))
        m.setCamera(near, viewport: window)
        #expect(m.cameraShowing(id, in: window) == near)

        let small = CGSize(width: 640, height: 480)
        m.setCamera(Camera(scale: 1.56), viewport: small)
        let far = m.cameraShowing(id, in: small), view = far.toView(rect(840, 48, 560, 366))
        #expect(abs(far.scale - 520.0 / 560) < 0.0001)
        #expect(CGRect(x: 84, y: 84, width: 520, height: 360).insetBy(dx: -0.01, dy: -0.01).contains(view))
        m.setCamera(far, viewport: small)
        #expect(m.cameraShowing(id, in: small) == far)
    }

    @Test func `an area that is still to come has its place, and nobody saves it`() {
        let (m, _) = model([(rect(100, 80, 600, 400), nil)]), before = m.document
        let place = m.placeForArea(visibleArea: screen)
        #expect(place == rect(840, 80))
        m.reserved = place
        #expect(m.document == before)
        // It counts for what comes next, and for the camera.
        #expect(m.placeForArea(visibleArea: screen) == rect(1540, 80))
        #expect(m.cameraShowingAll(in: window)?.shows(place, in: CanvasMetrics.desk(in: window)) == true)
        #expect(m.cameraShowing(areaIn: place, in: window) == Camera(origin: CGPoint(x: 320, y: -48)))

        m.reserved = nil
        let new = ListedWorktree(folder: "/exportar", title: "feat/exportar")
        // Something else may have taken the way to the right meanwhile.
        #expect(m.addArea(for: ListedWorktree(folder: "/busca", title: "feat/busca"), visibleArea: screen) != nil)
        let id = m.addArea(for: new, visibleArea: screen, at: rect(840, 900))
        #expect(m.document.areas.last?.id == id && m.document.areas.last?.frame == rect(840, 900))
        #expect(m.addArea(for: new, visibleArea: screen, at: rect(0, 0)) == id && m.document.areas.last?.frame == rect(840, 900))
    }

    @Test func `the project has nothing to show without terminals`() {
        let (m, _) = model([], [area("/a", rect(5000, 5000))])
        #expect(m.bounds(of: nil) == nil && m.cameraShowing(nil, in: window) == m.camera)
    }

    @Test(arguments: [0.42, 1.0, 1.56])
    func `choosing the empty project shows free space at the current zoom`(zoom: Double) throws {
        let worktree = area("/worktree", rect(1600, 720, 560, 334))
        let neighbor = area("/neighbor", rect(2150, 350, 560, 334))
        let scale = CGFloat(zoom)
        for viewport in [window, CGSize(width: 640, height: 480)] {
            let desk = CanvasMetrics.desk(in: viewport, from: 80)
            let camera = Camera(
                origin: CGPoint(x: worktree.frame.midX - desk.midX / scale, y: worktree.frame.midY - desk.midY / scale), scale: scale
            )
            let (m, _) = model([], [worktree, neighbor], active: worktree.id, camera: camera)
            m.activate(nil)
            let before = m.document
            let landing = m.cameraShowing(nil, in: viewport, from: 80)
            #expect(landing.scale == scale && landing != camera)
            for id in [worktree.id, neighbor.id] {
                let bounds = try #require(m.labelledBounds(of: id))
                #expect(!landing.shows(bounds, in: desk))
            }
            #expect(m.destination(from: landing.toDocument(CGPoint(x: desk.midX, y: desk.midY))) == nil)
            #expect(m.document == before)
            m.setCamera(landing, viewport: viewport)
            #expect(m.cameraShowing(nil, in: viewport, from: 80) == landing)
        }
    }

    // MARK: Where a drawing goes

    @Test func `a drawing belongs to the terminal under it, then to the smallest area, then to the active one`() {
        let export = area("/exportar", rect(900, 120)), timeout = area("/timeout")
        let (m, _) = model([
            (rect(1300, 300, 300, 200), nil), (rect(840, 500, 300, 200), timeout.id), (rect(1500, 60, 300, 200), timeout.id),
        ], [timeout, export], active: timeout.id)
        #expect(m.destination(from: CGPoint(x: 1350, y: 350)) == nil)
        #expect(m.destination(from: CGPoint(x: 950, y: 150)) == export.id)
        #expect(m.destination(from: CGPoint(x: 100, y: 900)) == timeout.id)
        // Between the two terminals of an area.
        #expect(m.destination(from: CGPoint(x: 1200, y: 600)) == timeout.id)
        m.activate(nil)
        #expect(m.destination(from: CGPoint(x: 100, y: 900)) == nil)
        #expect(m.destination(from: CGPoint(x: 1200, y: 600)) == timeout.id)
    }

    @Test func `the terminal in front decides, whatever is behind it`() {
        let export = area("/exportar")
        let (m, ids) = model([(rect(0, 0, 300, 200), nil), (rect(100, 100, 300, 200), export.id)], [export])
        #expect(m.destination(from: CGPoint(x: 150, y: 150)) == export.id)
        m.bringToFront(ids[0])
        #expect(m.destination(from: CGPoint(x: 150, y: 150)) == nil)
    }

    // MARK: Its limits

    @Test func `they follow the terminals, and come back to the empty size where the last one was`() {
        let export = area("/exportar", rect(840, 80)), a = UUID(), b = UUID()
        let (m, _) = model([], [export])
        #expect(m.bounds(of: export.id) == rect(840, 80))
        m.add(a, at: rect(900, 120, 300, 200), in: export.id)
        m.add(b, at: rect(1300, 200, 300, 200), in: export.id)
        #expect(m.bounds(of: export.id) == rect(900, 120, 700, 280))
        #expect(m.apply([b: rect(1400, 200, 300, 200)], as: .move) != nil)
        #expect(m.bounds(of: export.id) == rect(900, 120, 800, 280))
        #expect(m.apply([b: rect(1400, 200, 400, 300)], as: .resize) != nil)
        #expect(m.bounds(of: export.id) == rect(900, 120, 900, 380))
        m.remove(a)
        #expect(m.bounds(of: export.id) == rect(1400, 200, 400, 300))
        m.remove(b)
        #expect(m.isEmpty(export.id) && m.bounds(of: export.id) == rect(1400, 200))
        #expect(m.undo() == nil && m.document.nodes.isEmpty && m.bounds(of: export.id) == rect(1400, 200))
    }

    @Test func `an empty area counts for what is on the canvas, and one with terminals only through them`() {
        let export = area("/exportar", rect(3000, 100)), used = area("/used", rect(-9000, -9000))
        let (m, _) = model([(rect(100, 100, 300, 200), used.id)], [export, used])
        #expect(m.contentBounds() == rect(100, 100, 3460, 334))
        #expect(m.cameraShowingAll(in: window)?.shows(rect(3000, 100), in: CanvasMetrics.desk(in: window)) == true)
        #expect(model([], [export]).0.contentBounds() == rect(3000, 100))
    }

    @Test func `a terminal of an area that is not on the canvas is of the project`() {
        let (m, _) = model(), terminal = UUID()
        m.add(terminal, at: rect(0, 0), in: UUID())
        m.activate(UUID())
        #expect(m.document.nodes.map(\.area) == [nil] && m.activeArea == nil)
    }

    // MARK: Terminals without a place

    @Test func `they go to the innermost worktree around their folder`() {
        let app = area("/w/app"), export = area("/w/app/exportar"), similar = area("/w/app/export")
        func place(_ folder: String, project: String) -> UUID? {
            let (m, _) = model([], [export, app, similar]), terminal = UUID()
            m.reconcile(alive: [(terminal, CGSize(width: 300, height: 200))], visibleArea: screen, folders: [terminal: folder], project: project)
            return m.document.nodes.first?.area
        }
        #expect(place("/w/app/exportar/src", project: "/p") == export.id)
        #expect(place("/w/app/exportar", project: "/p") == export.id)
        #expect(place("/w/app/other", project: "/p") == app.id)
        #expect(place("/elsewhere", project: "/p") == nil)
        #expect(place("/p/src", project: "/p") == nil)
        // The project may be a worktree inside another.
        #expect(place("/w/app/inner/src", project: "//w/app/inner/") == nil)
        #expect(place("/w/app/exportar/src", project: "/w") == export.id)
    }

    @Test func `area origin persists in layout files and legacy files without origin still decode`() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "nexo-origin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let projectID = UUID()
        let file = LayoutFile(base: base, id: projectID)
        let withOrigin = CanvasArea(
            folder: "/wt/filtros", branch: "feat/filtros", identity: "filtros@1", origin: "release/v1", frame: rect(840, 80)
        )
        let withoutOrigin = CanvasArea(
            folder: "/wt/timeout", branch: "fix/timeout", identity: "timeout@1", frame: rect(1540, 80)
        )
        let document = CanvasDocument(id: projectID, areas: [withOrigin, withoutOrigin])
        #expect(document.version == 5)
        try file.write(document)

        guard case .current(let loaded) = file.read() else {
            Issue.record("Expected .current layout")
            return
        }
        #expect(loaded.areas.count == 2)
        #expect(loaded.areas[0].origin == "release/v1")
        #expect(loaded.areas[1].origin == nil)

        // Legacy layout JSON without the optional `origin` field decodes cleanly at version 2.
        let legacyJSON = """
        {
          "areas": [
            {
              "branch": "feat/old",
              "folder": "/wt/old",
              "height": 334,
              "id": "\(UUID().uuidString)",
              "identity": "old@1",
              "width": 560,
              "x": 840,
              "y": 80
            }
          ],
          "id": "\(projectID.uuidString)",
          "nodes": [],
          "version": 2
        }
        """
        try Data(legacyJSON.utf8).write(to: base.appending(path: "projects/\(projectID.uuidString.lowercased()).json"))
        guard case .current(let decoded) = file.read() else {
            Issue.record("Expected .current layout")
            return
        }
        #expect(decoded.areas.count == 1)
        #expect(decoded.areas[0].origin == nil)
        #expect(decoded.areas[0].branch == "feat/old")
    }

    @Test func `when the service no longer has them, the area stays where the last one was`() {
        let export = area("/exportar")
        let (m, _) = model([(rect(500, 600, 300, 200), export.id)], [export], active: export.id)
        #expect(m.reconcile(alive: [], visibleArea: screen))
        #expect(m.document.areas.map(\.frame) == [rect(500, 600)] && m.activeArea == export.id)
    }

    /// The list of terminals could not be read, and they may come back in the next service.
    @Test func `while they may still come back, the area stays where they were, and Git does not take it away`() {
        let export = area("/exportar"), frame = rect(500, 600, 300, 200)
        let (m, ids) = model([(frame, export.id)], [export], active: export.id), saved = m.document
        var isChanged = m.reconcile(alive: [], visibleArea: screen, keepingPlaces: true)
        #expect(!isChanged && m.savedDocument == saved)
        #expect(m.isEmpty(export.id) && m.bounds(of: export.id) == frame && m.contentBounds() == frame)
        isChanged = m.update(with: [], isComplete: true, project: "/app")
        #expect(!isChanged && m.savedDocument == saved)
        isChanged = m.reconcile(alive: [(ids[0], frame.size)], visibleArea: screen)
        #expect(!isChanged && m.document == saved && m.bounds(of: export.id) == frame)
    }

    @Test func `the area of one that was waiting and closed is where it was`() {
        let export = area("/exportar")
        let (m, ids) = model([(rect(500, 600, 300, 200), export.id)], [export])
        m.reconcile(alive: [], visibleArea: screen, keepingPlaces: true)
        m.remove(ids[0])
        #expect(m.savedDocument.nodes.isEmpty && m.document.areas.map(\.frame) == [rect(500, 600)])
    }

    @Test func `one that was removed leaves what is in it to the project, also what waits for the service`() {
        let export = area("/exportar"), search = area("/busca", rect(900, 0))
        let (m, ids) = model([
            (rect(0, 0), export.id), (rect(600, 0), export.id), (rect(900, 0), search.id), (rect(0, 600), nil),
        ], [export, search], active: export.id, camera: Camera(origin: CGPoint(x: 40, y: 20), scale: 0.5))
        let before = m.document
        // The service is not there to say what is alive.
        m.reconcile(alive: [], visibleArea: screen, keepingPlaces: true)
        #expect(m.removeArea(export.id))
        #expect(m.savedDocument.nodes.map(\.id) == ids && m.savedDocument.nodes.map(\.area) == [nil, nil, search.id, nil])
        m.reconcile(alive: zip(ids, before.nodes).map { ($0, $1.frame.size) }, visibleArea: screen)
        #expect(m.document.areas == [search] && m.activeArea == nil && m.document.camera == before.camera)
        #expect(m.document.nodes.map(\.id) == ids && m.document.nodes.map(\.area) == [nil, nil, search.id, nil])
        #expect(m.document.nodes.map(\.frame) == before.nodes.map(\.frame))

        // Not in use, and with nothing left in it.
        let after = m.document
        #expect(!m.removeArea(export.id) && m.document == after)
        #expect(m.removeArea(search.id) && m.document.areas.isEmpty && m.document.nodes.map(\.id) == ids)
    }

    // MARK: What Git says

    @Test func `an empty area leaves only after a complete reading without its worktree`() {
        let export = area("/exportar"), filters = area("/filtros"), search = area("/busca", branch: "feat/busca")
        let (m, _) = model([(rect(0, 0), filters.id)], [export, filters, search], active: export.id)
        let before = m.document, list = [ListedWorktree(folder: "/busca", title: "feat/busca")]
        #expect(!m.update(with: list, isComplete: false, project: "/app"))
        #expect(!m.update(with: list, isComplete: true, busy: [export.id], project: "/app"))
        #expect(m.document == before)
        #expect(m.update(with: list, isComplete: true, project: "/app"))
        #expect(m.document.areas == [filters, search] && m.activeArea == nil && m.document.nodes == before.nodes)
        let newer = [
            ListedWorktree(folder: "/busca", title: "outra", isReady: false),
            ListedWorktree(folder: "/filtros", title: "0a0a0a0", identity: "f@1"),
        ]
        #expect(m.update(with: newer, isComplete: false, project: "/app"))
        #expect(m.document.areas.map(\.branch) == ["0a0a0a0", "outra"] && m.document.areas.map(\.identity) == ["f@1", nil])
    }

    @Test func `one that Git moved keeps its place and its terminals in the new folder`() {
        let export = area("/exportar", identity: "e@1"), search = area("/busca", rect(900, 0), identity: "b@1")
        let (m, _) = model([(rect(0, 0), export.id)], [export, search], active: export.id), before = m.document
        // Also when its branch is another one now.
        let list = [
            ListedWorktree(folder: "/novo", title: "outra", identity: "e@1"),
            ListedWorktree(folder: "/outro", title: "feat/busca", identity: "b@1"),
        ]
        // Without all of them, the old folder may be among those that did not come. In use, it waits.
        #expect(!m.update(with: list, isComplete: false, project: "/app"))
        #expect(!m.update(with: list, isComplete: true, busy: [export.id, search.id], project: "/app"))
        #expect(m.update(with: list, isComplete: true, project: "/app"))
        #expect(m.document.areas.map(\.folder) == ["/novo", "/outro"] && m.document.areas.map(\.id) == [export.id, search.id])
        #expect(m.document.areas.map(\.frame) == before.areas.map(\.frame) && m.document.nodes == before.nodes)
        #expect(m.document.areas.map(\.branch) == ["outra", "feat/busca"] && m.activeArea == export.id)
        #expect(list.map { m.addArea(for: $0, visibleArea: screen) } == [export.id, search.id])
    }

    @Test func `the branch, the project and a folder that cannot be used do not pass for one that moved`() {
        let export = area("/exportar", branch: "feat/exportar", identity: "e@1"), review = area("/revisao", rect(900, 0), branch: "feat/b")
        let nodes: [(CGRect, UUID?)] = [(rect(0, 0), export.id), (rect(900, 0), review.id)]
        for other in [
            ListedWorktree(folder: "/app", title: "feat/exportar", isCurrent: true, identity: "e@1"),
            ListedWorktree(folder: "/novo", title: "feat/exportar", isReady: false),
            // The old one was removed, and its branch is now in another.
            ListedWorktree(folder: "/novo", title: "feat/exportar", identity: "n@1"),
            ListedWorktree(folder: "/novo", title: "feat/b", identity: "n@1"),
        ] {
            let (m, _) = model(nodes, [export, review])
            #expect(!m.update(with: [other], isComplete: true, project: "/app"))
            #expect(m.document.areas == [export, review])
        }
    }

    @Test func `two that trade places take their areas along, and one in use stays as it was, with its name`() {
        let a = area("/a", branch: "a", identity: "a@1"), b = area("/b", rect(900, 0), branch: "b", identity: "b@1")
        let nodes: [(CGRect, UUID?)] = [(rect(0, 0), a.id), (rect(900, 0), b.id)]
        let list = [ListedWorktree(folder: "/b", title: "a", identity: "a@1"), ListedWorktree(folder: "/a", title: "b", identity: "b@1")]
        let traded = [
            CanvasArea(id: a.id, folder: "/b", branch: "a", identity: "a@1", frame: a.frame),
            CanvasArea(id: b.id, folder: "/a", branch: "b", identity: "b@1", frame: b.frame),
        ]
        for busy in [[], [a.id], [b.id], [a.id, b.id]] as [Set<UUID>] {
            let (m, _) = model(nodes, [a, b])
            #expect(m.update(with: list, isComplete: true, busy: busy, project: "/app") == (busy.count < 2))
            #expect(m.document.areas == [busy.contains(a.id) ? a : traded[0], busy.contains(b.id) ? b : traded[1]])
            m.update(with: list, isComplete: true, project: "/app")
            #expect(m.document.areas == traded)
        }
    }

    @Test(arguments: [true, false])
    func `another worktree in the same folder gets nothing of the one that was there`(isComplete: Bool) throws {
        let old = area("/exportar", branch: "feat/exportar", identity: "e@1"), empty = area("/busca", rect(900, 0), identity: "b@1")
        let (m, ids) = model([(rect(0, 0), old.id)], [old, empty], active: old.id)
        let new = ListedWorktree(folder: "/exportar", title: "feat/exportar", identity: "e@2")
        let list = [new, ListedWorktree(folder: "/busca", title: "outra", identity: "b@2")]
        #expect(m.update(with: list, isComplete: isComplete, project: "/app") == isComplete)
        #expect(m.document.areas == (isComplete ? [old] : [old, empty]) && m.activeArea == old.id)
        #expect(m.area(of: "/exportar", identity: "e@2") == nil && m.area(of: "/exportar", identity: "e@1") == old)

        // Only when the person asks for it.
        let id = try #require(m.addArea(for: new, visibleArea: screen))
        #expect(id != old.id && m.addArea(for: new, visibleArea: screen) == id)
        let both = m.document.areas
        #expect(!m.update(with: list, isComplete: false, project: "/app"))
        #expect(m.document.areas == both && m.area(of: "/exportar", identity: "e@2")?.id == id)
        // While nobody can tell which one is there, it is the one that came last.
        #expect(m.addArea(for: ListedWorktree(folder: "/exportar", title: "x", isReady: false), visibleArea: screen) == id)

        // The project goes to another folder with both, and the old one leaves with its last terminal.
        #expect(m.moveAreas(from: "/exportar", to: "/novo"))
        #expect(m.document.areas.filter { $0.folder == "/novo" }.map(\.id) == [old.id, id])
        m.remove(ids[0])
        m.update(with: [ListedWorktree(folder: "/novo", title: "feat/exportar", identity: "e@2")], isComplete: true, project: "/app")
        #expect(m.document.areas.map(\.id) == [id] && m.activeArea == nil)
    }

    @Test func `the area of the main worktree goes with it, and the one that comes to its folder gets nothing`() {
        // As it was saved before anybody could tell.
        let old = area("/principal", branch: "main"), (m, _) = model([(rect(0, 0), old.id)], [old], active: old.id)
        let before = m.document, linked = ListedWorktree(folder: "/principal", title: "b", identity: "b@1")
        func main(_ folder: String) -> ListedWorktree { ListedWorktree(folder: folder, title: "main", identity: "main") }
        #expect(m.update(with: [main("/principal")], isComplete: true, project: "/app"))
        #expect(m.document.areas.map(\.id) == [old.id] && m.document.areas.map(\.identity) == ["main"])

        let known = m.document
        #expect(!m.update(with: [linked], isComplete: true, project: "/app"))
        #expect(m.document == known && m.area(of: "/principal", identity: "b@1") == nil)
        #expect(m.update(with: [main("/nova-principal"), linked], isComplete: true, project: "/app"))
        #expect(m.document.areas == [area(known.areas[0], in: "/nova-principal")] && m.document.nodes == before.nodes)
        #expect(m.area(of: "/principal", identity: "b@1") == nil && m.activeArea == old.id)
    }

    @Test func `an area without identity gets the one of its folder, and no two get the same`() {
        let unknown = area("/exportar"), known = area("/antes", rect(900, 0), branch: "feat/exportar", identity: "e@1")
        let list = [ListedWorktree(folder: "/exportar", title: "feat/exportar", identity: "e@1")]
        let (alone, _) = model([], [unknown])
        #expect(alone.update(with: list, isComplete: true, project: "/app"))
        #expect(alone.document.areas.map(\.id) == [unknown.id] && alone.document.areas.map(\.identity) == ["e@1"])

        let (m, _) = model([(rect(0, 0), unknown.id), (rect(900, 0), known.id)], [unknown, known])
        #expect(m.update(with: list, isComplete: true, project: "/app"))
        #expect(m.document.areas.map(\.identity) == [nil, "e@1"] && m.document.areas.map(\.folder) == ["/exportar", "/exportar"])
        #expect(m.addArea(for: list[0], visibleArea: screen) == known.id)
    }

    @Test func `choosing one that Git moved goes to the area it has, which gets its folder and its name of now`() {
        let old = area("/a", branch: "a", identity: "a@1"), (m, _) = model([(rect(0, 0), old.id)], [old]), before = m.document
        let list = [ListedWorktree(folder: "/b", title: "nova", identity: "a@1")]
        #expect(!m.update(with: list, isComplete: false, project: "/app"))
        #expect(m.addArea(for: list[0], visibleArea: screen) == old.id)
        let now = CanvasArea(id: old.id, folder: "/b", branch: "nova", identity: "a@1", frame: old.frame)
        #expect(m.document.areas == [now] && m.document.nodes == before.nodes)
        #expect(!m.update(with: list, isComplete: true, project: "/app"))
    }

    @Test func `one that nobody can look at may be any that moved, and then no known area leaves`() {
        let known = area("/a", identity: "a@1"), unknown = area("/c", rect(900, 0)), all = [known, unknown]
        let stranger = ListedWorktree(folder: "/b", title: "a", isReady: false, isOutOfReach: true)
        let (m, _) = model([], all, active: known.id)
        #expect(m.update(with: [stranger], isComplete: true, project: "/app"))
        #expect(m.document.areas == [known] && m.activeArea == known.id)
        // The disk is back.
        #expect(m.update(with: [ListedWorktree(folder: "/b", title: "a", identity: "a@1")], isComplete: true, project: "/app"))
        #expect(m.document.areas.map(\.id) == [known.id] && m.document.areas.map(\.folder) == ["/b"])

        // One that is really gone, and one that is where it always was, hold nothing.
        let gone = ListedWorktree(folder: "/b", title: "a", isReady: false)
        let known2 = area("/v", rect(900, 0), identity: "v@1")
        let away = ListedWorktree(folder: "/v", title: "v", isReady: false, isOutOfReach: true)
        let (other, _) = model([], [known, known2])
        #expect(other.update(with: [gone, away], isComplete: true, project: "/app"))
        #expect(other.document.areas == [known2])
    }

    @Test func `when two trade folders and nobody can look at one of them, its empty area waits`() {
        let x = area("/a", branch: "x", identity: "x@1"), y = area("/b", rect(900, 0), branch: "y", identity: "y@1")
        let (m, _) = model([], [x, y], active: x.id), known = ListedWorktree(folder: "/a", title: "y", identity: "y@1")
        let stranger = ListedWorktree(folder: "/b", title: "x", isReady: false, isOutOfReach: true)
        #expect(m.update(with: [known, stranger], isComplete: true, project: "/app"))
        #expect(m.document.areas == [x, area(y, in: "/a")] && m.activeArea == x.id)
        // The disk is back.
        let back = ListedWorktree(folder: "/b", title: "x", identity: "x@1")
        #expect(m.update(with: [known, back], isComplete: true, project: "/app"))
        #expect(m.document.areas == [area(x, in: "/b"), area(y, in: "/a")] && m.activeArea == x.id)
    }

    @Test func `an incomplete reading takes nothing from one place to another`() {
        let export = area("/exportar", branch: "feat/exportar", identity: "e@1"), search = area("/busca", rect(900, 0), identity: "b@1")
        let (m, _) = model([(rect(0, 0), export.id)], [export, search], active: export.id), before = m.document
        let list = [
            ListedWorktree(folder: "/exportar", title: "nova", isCurrent: true, identity: "e@1"),
            ListedWorktree(folder: "/novo", title: "b", identity: "b@1"),
        ]
        #expect(m.update(with: list, isComplete: false, project: "/exportar"))
        // The name is what Git says of this worktree now.
        #expect(m.document.areas.map(\.branch) == ["nova", nil] && m.document.areas.map(\.identity) == ["e@1", "b@1"])
        #expect(m.document.areas.map(\.folder) == ["/exportar", "/busca"] && m.document.nodes == before.nodes)
        #expect(m.activeArea == export.id)
    }

    /// The person showed the project in the folder of one of its worktrees.
    @Test func `the area of the worktree the project went to becomes the one of the project`() {
        let export = area("/exportar"), search = area("/busca", rect(900, 0))
        let (m, ids) = model([(rect(0, 0), export.id), (rect(900, 0), search.id)], [export, search], active: export.id)
        let list = [
            ListedWorktree(folder: "/exportar", title: "feat/exportar", isCurrent: true), ListedWorktree(folder: "/busca", title: "feat/busca"),
        ]
        #expect(m.update(with: list, isComplete: true, project: "/exportar"))
        #expect(m.document.areas.map(\.id) == [search.id] && m.activeArea == nil)
        #expect(m.document.nodes.map(\.id) == ids && m.document.nodes.map(\.area) == [nil, search.id])
    }

    @Test func `the worktrees inside a project that moved go with it, and stay while Git has the old path`() {
        let inside = area("/old/app/wt/exportar"), outside = area("/fora/busca"), similar = area("/old/app-2/x")
        let (m, _) = model([], [inside, outside, similar])
        #expect(m.moveAreas(from: "//old/app/", to: "/new/app"))
        #expect(m.document.areas.map(\.folder) == ["/new/app/wt/exportar", "/fora/busca", "/old/app-2/x"])
        #expect(m.document.areas.map(\.id) == [inside.id, outside.id, similar.id])
        #expect(!m.moveAreas(from: "/old/app", to: "/new/app"))

        let list = [
            ListedWorktree(folder: "/fora/busca", title: "busca"), ListedWorktree(folder: "/old/app-2/x", title: "x"),
        ]
        let gone = ListedWorktree(folder: "/old/app/wt/exportar", title: "exportar", isReady: false)
        #expect(m.update(with: list + [gone], isComplete: true, project: "/new/app"))
        #expect(m.document.areas.count == 3)
        #expect(m.update(with: list, isComplete: true, project: "/new/app"))
        #expect(m.document.areas.map(\.folder) == ["/fora/busca", "/old/app-2/x"])
    }

    @Test func `a path is inside another only from a slash on`() {
        #expect(FolderPath.rest(of: "/a/b/c", in: "/a/b") == "/c")
        #expect(FolderPath.rest(of: "/a/b", in: "//a/b/") == "")
        #expect(FolderPath.rest(of: "/a/bc", in: "/a/b") == nil)
        #expect(FolderPath.rest(of: "/a", in: "/") == "/a")
        #expect(FolderPath.joining("/", "/a") == "/a" && FolderPath.joining("/n/", "/a") == "/n/a")
    }
}

/// The areas in the layout file, which had none before.
@Suite struct AreaFileTests {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let id = UUID()
    private var file: LayoutFile { LayoutFile(base: base, id: id) }
    private var url: URL { base.appendingPathComponent("projects/\(id.uuidString.lowercased()).json") }

    private func write(_ fields: String) throws {
        try FileManager.default.createDirectory(at: base.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data(#"{"version":1,"id":"\#(id.uuidString)",\#(fields)}"#.utf8).write(to: url)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: base) }

    private func uuid(_ last: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(last)")! }

    private func item(_ last: Int, _ key: String, _ rest: String, width: String = "300") -> String {
        #"{"\#(key)":"\#(uuid(last).uuidString)",\#(rest)"x":\#(last * 10),"y":80,"width":\#(width),"height":200}"#
    }

    private func place(_ last: Int, _ area: Int? = nil) -> CanvasNode {
        CanvasNode(terminal: uuid(last), frame: rect(CGFloat(last * 10), 80, 300, 200), area: area.map(uuid))
    }

    @Test func `they come back as they were, in closed files`() throws {
        defer { cleanUp() }
        let export = area("/wt/-açaí \"2\"", rect(840, 80), branch: "feat/exportar", identity: "a@1.2"), search = area("/wt/busca")
        let document = CanvasDocument(
            id: id, nodes: [place(1), CanvasNode(terminal: uuid(2), frame: rect(0, 0), area: export.id)],
            areas: [export, search], activeArea: search.id
        )
        try file.write(document)
        #expect(file.read() == .current(document))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["version"] as? Int == 5 && json["activeArea"] as? String == search.id.uuidString)
        for (path, mode) in [(url.path, 0o600), (url.deletingLastPathComponent().path, 0o700)] {
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == mode)
        }
    }

    @Test func `a file from before them opens the same`() throws {
        defer { cleanUp() }
        try write(
            #""nodes":[\#(item(1, "terminal", "")),\#(item(2, "terminal", ""))],"#
                + #""camera":{"x":5,"y":6,"scale":0.8,"width":1120,"height":780}"#
        )
        #expect(file.read() == .current(CanvasDocument(
            id: id, nodes: [place(1), place(2)],
            camera: SavedCamera(camera: Camera(origin: CGPoint(x: 5, y: 6), scale: 0.8), viewport: window)
        )))
    }

    @Test func `a bad area takes only itself away, and its terminals stay in their places`() throws {
        defer { cleanUp() }
        let good = item(5, "id", #""folder":"/wt/a","branch":"a","#)
        let areas = [
            good, good, item(6, "id", #""folder":"/wt/a","#), item(7, "id", #""folder":"/wt/b","#, width: "\"wide\""),
            item(8, "id", #""folder":"relative","#), item(9, "id", #""folder":"/wt/c","#, width: "NaN"), "7",
        ]
        let nodes = [(1, 5), (2, 6), (3, 7), (4, 8)].map { node, area in
            item(node, "terminal", #""area":"\#(uuid(area).uuidString)","#)
        } + [item(5, "terminal", #""area":7,"#)]
        try write(#""nodes":[\#(nodes.joined(separator: ","))],"areas":[\#(areas.joined(separator: ","))],"activeArea":"\#(uuid(7).uuidString)""#)
        let expected = CanvasDocument(
            id: id, nodes: [place(1, 5), place(2), place(3), place(4), place(5)],
            areas: [CanvasArea(id: uuid(5), folder: "/wt/a", branch: "a", frame: rect(50, 80, 300, 200))]
        )
        #expect(file.read() == .current(expected))
        try file.write(expected)
        #expect(file.read() == .current(expected))
    }

    @Test func `two worktrees of the same folder both come back, and one worktree comes back once`() throws {
        defer { cleanUp() }
        let old = CanvasArea(id: uuid(5), folder: "/wt/a", branch: "a", identity: "a@1", frame: rect(50, 80, 300, 200))
        let new = CanvasArea(id: uuid(6), folder: "/wt/a", branch: "a", identity: "a@2", frame: rect(60, 80, 300, 200))
        let unknown = CanvasArea(id: uuid(7), folder: "/wt/a", branch: nil, frame: rect(70, 80, 300, 200))
        let document = CanvasDocument(
            id: id, nodes: [place(1, 5), place(2, 6), place(3, 7)], areas: [old, new, unknown], activeArea: old.id
        )
        try file.write(document)
        #expect(file.read() == .current(document))

        let same = [5, 6].map { item($0, "id", #""folder":"/wt/\#($0)","identity":"a@1","#) }.joined(separator: ",")
        let node = item(1, "terminal", #""area":"\#(uuid(6).uuidString)","#)
        try write(#""nodes":[\#(node)],"areas":[\#(same)]"#)
        guard case .current(let read) = file.read() else {
            Issue.record("the file was not read")
            return
        }
        #expect(read.areas.map(\.id) == [uuid(5)] && read.nodes == [place(1)])
    }

    @Test(arguments: [#""areas":7"#, #""areas":null,"activeArea":[]"#, #""areas":{"a":1},"activeArea":"x""#])
    func `areas that are not a list leave the terminals`(bad: String) throws {
        defer { cleanUp() }
        try write(#""nodes":[\#(item(1, "terminal", ""))],\#(bad)"#)
        #expect(file.read() == .current(CanvasDocument(id: id, nodes: [place(1)])))
    }

    @Test func `what it would not read does not replace a good file`() throws {
        defer { cleanUp() }
        let good = CanvasDocument(id: id, areas: [area("/wt/a")])
        try file.write(good)
        for bad in [
            CanvasDocument(id: id, areas: [area("relative")]), CanvasDocument(id: id, areas: [area("/a"), area("/a")]),
            CanvasDocument(id: id, areas: [area("/a", identity: "a@1"), area("/b", identity: "a@1")]),
            CanvasDocument(id: id, nodes: [place(1, 2)]), CanvasDocument(id: id, activeArea: UUID()),
            CanvasDocument(id: id, areas: [area("/" + String(repeating: "a", count: 1024))]),
        ] { #expect(throws: LayoutError.noPermissionOrSpace) { try file.write(bad) } }
        #expect(file.read() == .current(good))
    }
}
