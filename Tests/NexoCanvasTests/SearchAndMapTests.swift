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
            SearchCandidate(target: .worktree(path: "/wt/nfc"), kind: .worktree, name: composed, order: 0),
            SearchCandidate(target: .worktree(path: "/wt/nfd"), kind: .worktree, name: decomposed, order: 1),
        ]

        for query in ["RELATORIO", "relatório", "relato\u{0301}rio", "ACAO", "ação", "ac\u{0327}a\u{0303}o"] {
            let matches = ProjectSearch.results(for: query, in: candidates)
            #expect(matches.map(\.target) == [.worktree(path: "/wt/nfc"), .worktree(path: "/wt/nfd")], "\(query)")
        }
    }

    @Test func `ranks exact, prefix, segment, substring and context matches in order`() {
        let t1 = UUID(), t2 = UUID(), p1 = UUID()
        let candidates = [
            SearchCandidate(target: .terminal(t1), kind: .terminal, name: "Codex", context: "feat/filtros", order: 0),
            SearchCandidate(target: .project(p1), kind: .project, name: "subfiltros-app", order: 1),
            SearchCandidate(target: .worktree(path: "/wt/f"), kind: .worktree, name: "feat/filtros", order: 2),
            SearchCandidate(target: .worktree(path: "/wt/p"), kind: .worktree, name: "filtros-v2", order: 3),
            SearchCandidate(target: .worktree(path: "/wt/e"), kind: .worktree, name: "filtros", order: 4),
            SearchCandidate(target: .terminal(t2), kind: .terminal, name: "zsh", context: "main", order: 5),
        ]

        let results = ProjectSearch.results(for: "filtros", in: candidates)
        #expect(results.map(\.target) == [
            .worktree(path: "/wt/e"),      // exact name
            .worktree(path: "/wt/p"),      // prefix name
            .worktree(path: "/wt/f"),      // segment boundary in name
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
        let candidates = [SearchCandidate(target: .worktree(path: "/wt/main"), kind: .worktree, name: "main")]
        #expect(ProjectSearch.results(for: "", in: candidates).isEmpty)
        #expect(ProjectSearch.results(for: "   \n\t  ", in: candidates).isEmpty)
    }

    @Test func `worktree ranks ahead of terminal on equal tier`() {
        let terminalID = UUID()
        let candidates = [
            SearchCandidate(target: .terminal(terminalID), kind: .terminal, name: "timeout", order: 0),
            SearchCandidate(target: .worktree(path: "/wt/timeout"), kind: .worktree, name: "timeout", order: 1),
        ]
        let results = ProjectSearch.results(for: "timeout", in: candidates)
        #expect(results.map(\.target) == [.worktree(path: "/wt/timeout"), .terminal(terminalID)])
    }
}

@Suite("ProjectMapLayout")
struct ProjectMapLayoutTests {
    private let mapSize = CGSize(width: 331, height: 133)

    @Test func `empty canvas produces empty layout`() {
        let layout = ProjectMapLayout.compute(areas: [], terminals: [], in: mapSize)
        #expect(layout.isEmpty && layout.worldBounds == nil)
        #expect(layout.area(at: CGPoint(x: 50, y: 50)) == nil)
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
        let active = try #require(layout.areas.first(where: \.isActive))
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
        #expect(layout.area(at: CGPoint(x: inactive.frame.midX, y: inactive.frame.midY))?.id == areaB)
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
        #expect(layout.area(at: CGPoint(x: area.frame.midX, y: area.frame.midY))?.id == emptyArea)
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
}
