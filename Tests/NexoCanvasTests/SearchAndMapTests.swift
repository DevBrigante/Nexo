import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

@Suite("ProjectSearch")
struct ProjectSearchTests {
    @Test func `matches case, accents and both NFC and NFD Unicode forms`() {
        let composed = "feat/relatório-ação" // NFC
        let decomposed = "feat/relato\u{0301}rio-ac\u{0327}a\u{0303}o" // NFD
        let candidates = [
            SearchCandidate(target: .worktree("path:/wt/nfc"), kind: .worktree, name: composed, order: 0),
            SearchCandidate(target: .worktree("path:/wt/nfd"), kind: .worktree, name: decomposed, order: 1),
        ]

        for query in ["RELATORIO", "relatório", "relato\u{0301}rio", "ACAO", "ação", "ac\u{0327}a\u{0303}o"] {
            let matches = ProjectSearch.results(for: query, in: candidates)
            #expect(matches.map(\.target) == [.worktree("path:/wt/nfc"), .worktree("path:/wt/nfd")], "\(query)")
        }
    }

    @Test func `ranks exact, prefix, segment, substring and context matches in order`() {
        let t1 = UUID(), t2 = UUID(), p1 = UUID()
        let candidates = [
            SearchCandidate(target: .terminal(t1), kind: .terminal, name: "Codex", context: "feat/filtros", order: 0),
            SearchCandidate(target: .project(p1), kind: .project, name: "subfiltros-app", order: 1),
            SearchCandidate(target: .worktree("path:/wt/f"), kind: .worktree, name: "feat/filtros", order: 2),
            SearchCandidate(target: .worktree("path:/wt/p"), kind: .worktree, name: "filtros-v2", order: 3),
            SearchCandidate(target: .worktree("path:/wt/e"), kind: .worktree, name: "filtros", order: 4),
            SearchCandidate(target: .terminal(t2), kind: .terminal, name: "zsh", context: "main", order: 5),
        ]

        let results = ProjectSearch.results(for: "filtros", in: candidates)
        #expect(results.map(\.target) == [
            .worktree("path:/wt/e"),       // exact name
            .worktree("path:/wt/p"),       // prefix name
            .worktree("path:/wt/f"),       // segment boundary in name
            .project(p1),                  // substring in name
            .terminal(t1),                 // context match
        ])
    }

    @Test func `matches multiple space-separated tokens across name and branch context`() {
        let codexFiltros = UUID(), claudeFiltros = UUID(), codexMain = UUID()
        let candidates = [
            SearchCandidate(target: .terminal(codexFiltros), kind: .terminal, name: "Codex", context: "feat/filtros", order: 0),
            SearchCandidate(target: .terminal(claudeFiltros), kind: .terminal, name: "Claude Code", context: "feat/filtros", order: 1),
            SearchCandidate(target: .terminal(codexMain), kind: .terminal, name: "Codex", context: "main", order: 2),
        ]

        let results = ProjectSearch.results(for: "codex filtros", in: candidates)
        #expect(results.map(\.target) == [.terminal(codexFiltros)])
    }

    @Test func `blank and whitespace queries return empty results`() {
        let candidates = [SearchCandidate(target: .worktree("path:/wt/main"), kind: .worktree, name: "main")]
        #expect(ProjectSearch.results(for: "", in: candidates).isEmpty)
        #expect(ProjectSearch.results(for: "   \n\t  ", in: candidates).isEmpty)
    }

    @Test func `worktree ranks ahead of terminal on equal tier`() {
        let terminalID = UUID()
        let candidates = [
            SearchCandidate(target: .terminal(terminalID), kind: .terminal, name: "timeout", order: 0),
            SearchCandidate(target: .worktree("path:/wt/timeout"), kind: .worktree, name: "timeout", order: 1),
        ]
        let results = ProjectSearch.results(for: "timeout", in: candidates)
        #expect(results.map(\.target) == [.worktree("path:/wt/timeout"), .terminal(terminalID)])
    }

    @Test func `preserved area and new worktree with the same branch name stay distinct`() {
        let preservedID = UUID()
        let candidates = [
            SearchCandidate(target: .worktree("id:exportar@2"), kind: .worktree, name: "feat/exportar", order: 0),
            SearchCandidate(target: .area(preservedID), kind: .worktree, name: "feat/exportar", order: 1),
        ]
        let results = ProjectSearch.results(for: "exportar", in: candidates)
        #expect(results.map(\.target) == [.worktree("id:exportar@2"), .area(preservedID)])
    }
}

@Suite("ProjectMapLayout")
struct ProjectMapLayoutTests {
    private let mapSize = CGSize(width: 331, height: 133)

    @Test func `empty canvas produces empty layout`() {
        let layout = ProjectMapLayout.compute(areas: [], terminals: [], in: mapSize)
        #expect(layout.isEmpty && layout.worldBounds == nil)
        #expect(layout.hit(at: CGPoint(x: 50, y: 50)) == nil)
    }

    @Test func `positions areas and terminals proportionally with active highlight enclosing its terminals`() throws {
        let areaA: UUID? = nil
        let areaB = UUID()
        let t1 = UUID(), t2 = UUID(), t3 = UUID()
        let f1 = CGRect(x: 0, y: 0, width: 480, height: 400)
        let f2 = CGRect(x: 560, y: 40, width: 420, height: 300)
        let f3 = CGRect(x: 0, y: 520, width: 440, height: 140)

        let layout = ProjectMapLayout.compute(
            areas: [
                MapAreaInput(id: areaA, frame: f1.union(f2), isActive: true, isEmpty: false),
                MapAreaInput(id: areaB, frame: f3, isActive: false, isEmpty: false),
            ],
            terminals: [
                MapTerminalInput(id: t1, areaID: areaA, frame: f1),
                MapTerminalInput(id: t2, areaID: areaA, frame: f2),
                MapTerminalInput(id: t3, areaID: areaB, frame: f3),
            ],
            in: mapSize
        )

        #expect(layout.terminals.count == 3)
        #expect(layout.areas.count == 2)
        let active = try #require(layout.areas.first { $0.isActive })
        let inactive = try #require(layout.areas.first { !$0.isActive })
        let mt1 = try #require(layout.terminals.first { $0.id == t1 })
        let mt2 = try #require(layout.terminals.first { $0.id == t2 })
        let mt3 = try #require(layout.terminals.first { $0.id == t3 })

        #expect(mt1.isInActiveArea && mt2.isInActiveArea && !mt3.isInActiveArea)
        #expect(active.frame.contains(mt1.frame) && active.frame.contains(mt2.frame))
        #expect(inactive.frame.contains(mt3.frame))
        #expect(mt2.frame.minX > mt1.frame.maxX)
        #expect(mt3.frame.minY > mt1.frame.maxY)
        let box = CGRect(origin: .zero, size: mapSize)
        for area in layout.areas { #expect(box.contains(area.frame)) }
        for term in layout.terminals { #expect(box.contains(term.frame)) }
        #expect(layout.hit(at: CGPoint(x: inactive.frame.midX, y: inactive.frame.midY)) == MapHit(areaID: areaB))
    }

    @Test func `very distant areas remain visible and inside the minimap box`() throws {
        let near = UUID(), far = UUID(), tNear = UUID(), tFar = UUID()
        let fNear = CGRect(x: 0, y: 0, width: 400, height: 300)
        let fFar = CGRect(x: 500_000, y: 0, width: 400, height: 300)
        let layout = ProjectMapLayout.compute(
            areas: [
                MapAreaInput(id: near, frame: fNear, isActive: true, isEmpty: false),
                MapAreaInput(id: far, frame: fFar, isActive: false, isEmpty: false),
            ],
            terminals: [
                MapTerminalInput(id: tNear, areaID: near, frame: fNear),
                MapTerminalInput(id: tFar, areaID: far, frame: fFar),
            ],
            in: mapSize
        )

        let box = CGRect(origin: .zero, size: mapSize)
        for term in layout.terminals {
            #expect(box.contains(term.frame))
            #expect(term.frame.width >= 6 && term.frame.height >= 4)
        }
        let left = try #require(layout.terminals.first { $0.id == tNear })
        let right = try #require(layout.terminals.first { $0.id == tFar })
        #expect(right.frame.minX > left.frame.maxX)
    }

    @Test func `empty worktree area appears and is hit-testable`() throws {
        let emptyArea = UUID()
        let layout = ProjectMapLayout.compute(
            areas: [MapAreaInput(id: emptyArea, frame: CGRect(x: 0, y: 0, width: 560, height: 334), isActive: true, isEmpty: true)],
            terminals: [],
            in: mapSize
        )
        #expect(layout.areas.count == 1 && layout.terminals.isEmpty)
        let area = try #require(layout.areas.first)
        #expect(area.isEmpty && area.isActive)
        #expect(layout.hit(at: CGPoint(x: area.frame.midX, y: area.frame.midY)) == MapHit(areaID: emptyArea))
    }

    @Test func `hit picks frontmost terminal first, then smallest area with deterministic tie-breaker`() {
        let large = UUID(), small = UUID()
        let tBack = UUID(), tFront = UUID()
        let shared = CGRect(x: 20, y: 20, width: 40, height: 30)
        let layout = ProjectMapLayout(
            areas: [
                MapAreaLayout(id: large, frame: CGRect(x: 0, y: 0, width: 200, height: 100), isActive: false, isEmpty: false),
                MapAreaLayout(id: small, frame: CGRect(x: 10, y: 10, width: 60, height: 50), isActive: false, isEmpty: false),
            ],
            terminals: [
                MapTerminalLayout(id: tBack, areaID: small, frame: shared, isInActiveArea: false),
                MapTerminalLayout(id: tFront, areaID: large, frame: shared, isInActiveArea: false),
            ],
            worldBounds: CGRect(x: 0, y: 0, width: 1000, height: 500)
        )
        // Inside overlapping terminals, the frontmost terminal's area wins even though its area is larger.
        #expect(layout.hit(at: CGPoint(x: 40, y: 35)) == MapHit(areaID: large))
        // Outside terminals, the smallest containing area wins.
        #expect(layout.hit(at: CGPoint(x: 15, y: 15)) == MapHit(areaID: small))
        // Outside small area, large area wins.
        #expect(layout.hit(at: CGPoint(x: 150, y: 80)) == MapHit(areaID: large))

        // Equal-size tie-breakers: active first, then project area (nil), then UUID order.
        let idA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let sameBox = CGRect(x: 10, y: 10, width: 50, height: 40)
        let activeTie = ProjectMapLayout(
            areas: [
                MapAreaLayout(id: idA, frame: sameBox, isActive: false, isEmpty: true),
                MapAreaLayout(id: idB, frame: sameBox, isActive: true, isEmpty: true),
            ],
            terminals: [],
            worldBounds: sameBox
        )
        #expect(activeTie.hit(at: CGPoint(x: 30, y: 30)) == MapHit(areaID: idB))

        let projectTie = ProjectMapLayout(
            areas: [
                MapAreaLayout(id: idA, frame: sameBox, isActive: false, isEmpty: true),
                MapAreaLayout(id: nil, frame: sameBox, isActive: false, isEmpty: false),
            ],
            terminals: [],
            worldBounds: sameBox
        )
        #expect(projectTie.hit(at: CGPoint(x: 30, y: 30)) == MapHit(areaID: nil))

        let uuidTie = ProjectMapLayout(
            areas: [
                MapAreaLayout(id: idB, frame: sameBox, isActive: false, isEmpty: true),
                MapAreaLayout(id: idA, frame: sameBox, isActive: false, isEmpty: true),
            ],
            terminals: [],
            worldBounds: sameBox
        )
        #expect(uuidTie.hit(at: CGPoint(x: 30, y: 30)) == MapHit(areaID: idA))
    }

    @Test @MainActor func `boundsByArea matches bounds(of:) for project, populated, empty and waiting areas`() {
        let populated = CanvasArea(folder: "/wt/a", branch: "feat/a", frame: CGRect(x: 0, y: 0, width: 560, height: 334))
        let empty = CanvasArea(folder: "/wt/b", branch: "feat/b", frame: CGRect(x: 1200, y: 0, width: 560, height: 334))
        let waitingArea = CanvasArea(folder: "/wt/c", branch: "feat/c", frame: CGRect(x: 2400, y: 0, width: 560, height: 334))
        let tProj = UUID(), tPop1 = UUID(), tPop2 = UUID(), tWait = UUID()
        let model = CanvasModel(document: CanvasDocument(
            id: UUID(),
            nodes: [
                CanvasNode(terminal: tProj, frame: CGRect(x: 10, y: 20, width: 300, height: 200), area: nil),
                CanvasNode(terminal: tPop1, frame: CGRect(x: 600, y: 100, width: 300, height: 200), area: populated.id),
                CanvasNode(terminal: tPop2, frame: CGRect(x: 950, y: 150, width: 200, height: 180), area: populated.id),
                CanvasNode(terminal: tWait, frame: CGRect(x: 2450, y: 80, width: 400, height: 260), area: waitingArea.id),
            ],
            areas: [populated, empty, waitingArea]
        ))
        // Keep tWait as a waiting terminal while removing it from live document.nodes.
        model.reconcile(
            alive: [
                (tProj, CGSize(width: 300, height: 200)),
                (tPop1, CGSize(width: 300, height: 200)),
                (tPop2, CGSize(width: 200, height: 180)),
            ],
            visibleArea: CGRect(x: 0, y: 0, width: 1120, height: 780),
            keepingPlaces: true
        )

        let grouped = model.boundsByArea()
        #expect(grouped[nil] == model.bounds(of: nil))
        #expect(grouped[populated.id] == model.bounds(of: populated.id))
        #expect(grouped[empty.id] == model.bounds(of: empty.id))
        #expect(grouped[waitingArea.id] == model.bounds(of: waitingArea.id))
    }

    @Test @MainActor func `cameraShowing terminal reveals off-screen terminal and preserves camera when already visible`() {
        let id = UUID()
        let model = CanvasModel(document: CanvasDocument(
            id: UUID(),
            nodes: [CanvasNode(terminal: id, frame: CGRect(x: 2000, y: 1200, width: 400, height: 300))]
        ))
        let viewport = CGSize(width: 1120, height: 780)
        let moved = model.cameraShowing(terminal: id, in: viewport)
        #expect(moved != model.camera)
        #expect(moved.shows(CGRect(x: 2000, y: 1200, width: 400, height: 300), in: viewport))

        model.setCamera(moved, viewport: viewport)
        #expect(model.cameraShowing(terminal: id, in: viewport) == moved)
    }

    @Test("cameraShowing reveals whole terminal and area from panned canvas at 42%, 100% and 156%", arguments: [0.42, 1.0, 1.56] as [CGFloat])
    @MainActor func cameraShowingAtScales(scale: CGFloat) throws {
        let area = CanvasArea(folder: "/wt/far", branch: "feat/far", frame: CGRect(x: 1800, y: 900, width: 560, height: 334))
        let terminalID = UUID()
        let terminalFrame = CGRect(x: 1840, y: 940, width: 320, height: 220)
        let model = CanvasModel(document: CanvasDocument(
            id: UUID(),
            nodes: [CanvasNode(terminal: terminalID, frame: terminalFrame, area: area.id)],
            areas: [area]
        ))
        let viewport = CGSize(width: 1120, height: 780)
        let visible = CGRect(x: 0, y: CanvasMetrics.topInset, width: viewport.width, height: viewport.height - CanvasMetrics.topInset)
            .insetBy(dx: -1, dy: -1)
        let panned = Camera(origin: CGPoint(x: -900, y: -500), scale: scale)
        model.setCamera(panned, viewport: viewport)

        let toTerminal = model.cameraShowing(terminal: terminalID, in: viewport)
        #expect(visible.contains(toTerminal.toView(terminalFrame)), "terminal at \(scale)")

        let toArea = model.cameraShowing(area.id, in: viewport)
        let areaBounds = try #require(model.labelledBounds(of: area.id))
        #expect(visible.contains(toArea.toView(areaBounds)), "area at \(scale)")
    }

    @Test @MainActor func `reserved preparing area stays out of boundsByArea while cameraShowing(areaIn:) frames it`() {
        let terminalID = UUID()
        let terminalFrame = CGRect(x: 80, y: 100, width: 400, height: 300)
        let model = CanvasModel(document: CanvasDocument(
            id: UUID(),
            nodes: [CanvasNode(terminal: terminalID, frame: terminalFrame)]
        ))
        let reserved = CGRect(x: 2000, y: 100, width: 560, height: 334)
        model.reserved = reserved

        let grouped = model.boundsByArea()
        #expect(grouped.count == 1 && grouped[nil] == terminalFrame)

        let viewport = CGSize(width: 1120, height: 780)
        let moved = model.cameraShowing(areaIn: reserved, in: viewport)
        let visible = CGRect(x: 0, y: CanvasMetrics.topInset, width: viewport.width, height: viewport.height - CanvasMetrics.topInset)
            .insetBy(dx: -1, dy: -1)
        let labelled = CGRect(
            x: reserved.minX, y: reserved.minY - CanvasMetrics.areaLabel,
            width: reserved.width, height: reserved.height + CanvasMetrics.areaLabel
        )
        #expect(visible.contains(moved.toView(labelled)))
    }
}
