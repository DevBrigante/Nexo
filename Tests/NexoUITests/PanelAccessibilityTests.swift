import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import SwiftUI
import Testing

/// What VoiceOver finds in a view, at any depth.
@MainActor
private func elements(in view: NSView) -> [any NSAccessibilityProtocol] {
    func inside(_ element: any NSAccessibilityProtocol, _ depth: Int) -> [any NSAccessibilityProtocol] {
        guard depth < 30 else { return [] }
        let children = (element.accessibilityChildren() ?? []).compactMap { $0 as? any NSAccessibilityProtocol }
        return children + children.flatMap { inside($0, depth + 1) }
    }
    return inside(view, 0)
}

/// AppKit tells the name of a box as its title, and SwiftUI may tell it as its label.
@MainActor
private func element(named name: String, in view: NSView) -> (any NSAccessibilityProtocol)? {
    elements(in: view).first { [$0.accessibilityLabel(), $0.accessibilityTitle()].contains(name) }
}

/// SwiftUI may build this tree only while something like VoiceOver is on. Without it there is nothing to look at here.
@MainActor
private func tellsWhatIsSelected() async -> Bool {
    let scene = Scene(), probe = NSHostingView(rootView: Button("probe") {}.accessibilityAddTraits(.isSelected))
    scene.canvas.addSubview(probe)
    probe.frame = scene.canvas.bounds
    return await waitUntil(.seconds(5)) {
        scene.window.layoutIfNeeded()
        return elements(in: probe).contains { $0.isAccessibilitySelected() }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PanelAccessibilityTests {
    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `only the selected row says that it is selected`() async throws {
        let scene = Scene(), projects = ["a", "b", "c"].map { Workspace(id: UUID(), folder: "/tmp/" + $0) }
        let panel = WorkspacePanelHostView(model: WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/tmp",
            onSelect: { _ in }, onOpenFolder: {}, onClose: {}
        ))
        scene.canvas.show(panel: panel)
        /// The first letter of the label is the name of the project.
        func selected() -> [String] {
            scene.window.layoutIfNeeded()
            return elements(in: panel).filter { $0.isAccessibilitySelected() }
                .compactMap { $0.accessibilityLabel().map { String($0.prefix(1)) } }
        }
        #expect(await waitUntil(.seconds(10)) { Set(selected()) == ["a"] })
        panel.model.moveSelection(delta: 1)
        #expect(await waitUntil(.seconds(10)) { Set(selected()) == ["b"] })
        panel.model.query = "zzz"
        #expect(await waitUntil(.seconds(10)) { selected().isEmpty })
    }

    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `the selected worktree says it, with its folder, and the X closes the panel`() async throws {
        let scene = Scene(), commit = String(repeating: "0a", count: 20)
        let worktrees = ["feat/a", "feat/b"].map { Worktree(path: "/wt/\($0.suffix(1))", branch: $0, commit: commit) }
        let panel = WorktreePanelHostView(model: WorktreePanelModel(
            theme: .light, report: .repository(worktrees, .complete), isReading: false, activeFolder: "/wt/a",
            onCanvasFolders: [], onSelect: { _ in }, onRetry: {}, onClose: { scene.canvas.show(worktreePanel: nil) }
        ))
        scene.canvas.show(worktreePanel: panel)
        func selected() -> Set<String> {
            scene.window.layoutIfNeeded()
            return Set(elements(in: panel).filter { $0.isAccessibilitySelected() }.compactMap { $0.accessibilityLabel() })
        }
        #expect(await waitUntil(.seconds(10)) { selected() == ["feat/a, a"] })
        panel.model.moveSelection(delta: 1)
        #expect(await waitUntil(.seconds(10)) { selected() == ["feat/b, b"] })
        let close = try #require(elements(in: panel).first { $0.accessibilityLabel() == "Fechar" })
        #expect(close.accessibilityPerformPress())
        #expect(await waitUntil(.seconds(10)) { scene.canvas.worktreePanel == nil })
    }

    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `unavailable worktree row is disabled and recent row speaks full path`() async throws {
        let scene = Scene(), commit = String(repeating: "0a", count: 20)
        let ready = Worktree(path: "/wt/ready", branch: "feat/ready", commit: commit, folder: .ready)
        let missing = Worktree(path: "/wt/missing", branch: "feat/missing", commit: commit, folder: .missing)
        let panel = WorktreePanelHostView(model: WorktreePanelModel(
            theme: .light, report: .repository([ready, missing], .complete), isReading: false, activeFolder: nil,
            onCanvasFolders: [], onSelect: { _ in }, onRetry: {}, onClose: {}
        ))
        scene.canvas.show(worktreePanel: panel)
        #expect(await waitUntil(.seconds(10)) {
            scene.window.layoutIfNeeded()
            let items = elements(in: panel)
            let disabled = items.first { $0.accessibilityLabel() == "feat/missing, Pasta movida  ·  missing" }
            let enabled = items.first { $0.accessibilityLabel() == "feat/ready, ready" }
            return disabled?.isAccessibilityEnabled() == false && enabled?.isAccessibilityEnabled() == true
        })

        let longFolder = "/tmp/" + String(repeating: "segmento-bem-longo/", count: 4) + "projeto"
        let project = Workspace(id: UUID(), folder: longFolder)
        let welcome = WelcomeHostView(model: WelcomeModel(
            mode: .recentOnly([project]), theme: .light, home: "/private/tmp", onOpenFolder: {}, onSelectProject: { _ in }
        ))
        scene.canvas.show(welcome: welcome)
        #expect(await waitUntil(.seconds(10)) {
            scene.window.layoutIfNeeded()
            return elements(in: welcome).contains { $0.accessibilityLabel() == "projeto, \(longFolder)" }
        })
    }

    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `search panel reports only the selected row and closes via X`() async throws {
        let scene = Scene()
        let first = SearchItem(
            target: .worktree("path:/wt/filtros"), kind: .worktree, icon: .symbol(.branch), title: "feat/filtros",
            subtitleLeading: "Worktree", subtitleTrailing: "1 terminal", searchableContext: "filtros",
            action: .area(UUID())
        )
        let second = SearchItem(
            target: .terminal(UUID()), kind: .terminal, icon: .agent(.codex), title: "Codex",
            subtitleLeading: "feat/filtros", subtitleTrailing: "~/filtros", searchableContext: "feat/filtros",
            action: .terminal(TerminalID())
        )
        let panel = SearchPanelHostView(model: SearchPanelModel(
            theme: .light, projectName: "app-pedidos", items: [first, second], recentItems: [first, second],
            onOpen: { _ in }, onClose: { scene.canvas.show(searchPanel: nil) }
        ))
        scene.canvas.show(searchPanel: panel)
        func selected() -> Set<String> {
            scene.window.layoutIfNeeded()
            return Set(elements(in: panel).filter { $0.isAccessibilitySelected() }.compactMap { $0.accessibilityLabel() })
        }
        #expect(await waitUntil(.seconds(10)) { selected() == [first.spokenName] })
        panel.model.moveSelection(delta: 1)
        #expect(await waitUntil(.seconds(10)) { selected() == [second.spokenName] })
        let close = try #require(elements(in: panel).first { $0.accessibilityLabel() == "Fechar" })
        #expect(close.accessibilityPerformPress())
        #expect(await waitUntil(.seconds(10)) { scene.canvas.searchPanel == nil })
    }

    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `map panel reports only the active or selected branch and closes via X`() async throws {
        let scene = Scene()
        let a = MapBranchItem(id: "/wt/a", title: "feat/a", isActive: true, isDetached: false, isEnabled: true, action: .area(nil))
        let b = MapBranchItem(id: "/wt/b", title: "feat/b", isActive: false, isDetached: false, isEnabled: true, action: .area(nil))
        let panel = MapPanelHostView(model: MapPanelModel(
            theme: .light, areas: [], terminals: [], branchContent: .list([a, b], truncated: false),
            onSelectArea: { _ in }, onSelectBranch: { _ in }, onRetry: {}, onClose: { scene.canvas.show(mapPanel: nil) }
        ))
        scene.canvas.show(mapPanel: panel)
        func selected() -> Set<String> {
            scene.window.layoutIfNeeded()
            return Set(elements(in: panel).filter { $0.isAccessibilitySelected() }.compactMap { $0.accessibilityLabel() })
        }
        #expect(await waitUntil(.seconds(10)) { selected() == [a.spokenName] })
        panel.model.moveSelection(delta: 1)
        #expect(await waitUntil(.seconds(10)) { selected() == [b.spokenName] })
        let close = try #require(elements(in: panel).first { $0.accessibilityLabel() == "Fechar" })
        #expect(close.accessibilityPerformPress())
        #expect(await waitUntil(.seconds(10)) { scene.canvas.mapPanel == nil })
    }

    @Test(.enabled("SwiftUI does not tell what is selected in a window of the tests") { await tellsWhatIsSelected() })
    func `each file is a box to check, and one that cannot go is off`() async throws {
        let scene = Scene(), files = [("a.swift", 1), ("filme.mov", LocalFilesPreview.fileLimit + 1)].map {
            LocalFile(id: UUID(), path: $0.0, size: $0.1)
        }
        let view = LocalFilesView(theme: .light) { _ in }
        view.show(LocalFilesState(source: "main", target: "feat/a", content: .files(LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "feat/a", files: files, hasProtected: false, hasIgnored: false
        ))))
        scene.canvas.show(dialog: view)
        #expect(await waitUntil(.seconds(10)) {
            scene.window.layoutIfNeeded()
            guard let free = element(named: "a.swift", in: view),
                  let large = element(named: "filme.mov, Maior que 50 MB", in: view) else { return false }
            return free.isAccessibilityEnabled() && !large.isAccessibilityEnabled()
        })
    }
}
