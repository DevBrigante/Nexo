import AppKit
import NexoCanvas
import NexoTestSupport
@testable import NexoUI
import Testing

/// A window with less than 900 points has no rail, and only the open project at the top.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct NarrowWindowTests {
    private func open(_ projects: [Workspace]? = nil, notes: Bool = false) async -> Scene {
        let types = notes ? [NoteFrameView.type] : []
        let scene = projects.map { Scene(projects: $0, elementTypes: types) } ?? Scene(elementTypes: types)
        await scene.controller.start()
        resize(scene, Metrics.minWindow)
        return scene
    }

    private func resize(_ scene: Scene, _ size: CGSize) {
        scene.window.setContentSize(size)
        scene.window.layoutIfNeeded()
    }

    @Test func `the rail leaves and comes back with the width, and the button that creates goes over the desk`() async {
        let scene = await open(), canvas = scene.canvas
        for (width, isNarrow) in [(640, true), (899, true), (900, false), (1120, false), (640, true)] as [(CGFloat, Bool)] {
            resize(scene, CGSize(width: width, height: 600))
            #expect(canvas.isNarrow == isNarrow && canvas.toolbar.isHidden == isNarrow)
            #expect(canvas.searchButton.isHidden == isNarrow && canvas.spacesButton.isHidden == isNarrow)
            #expect(!canvas.createButton.isHidden && !canvas.workspaceStrip.isHidden && !canvas.worktreeBar.isHidden)
            #expect(canvas.createButton.frame.origin == (isNarrow ? CGPoint(x: 18, y: 68) : CGPoint(x: 20, y: 80)), "\(width)")
            #expect(canvas.desk.contains(canvas.createButton.frame) == isNarrow)
            if isNarrow { #expect(canvas.desk == CGRect(x: 12, y: 60, width: width - 24, height: 528)) }
        }
    }

    @Test func `the menu also has the search, the map and the feedback, and closes when the rail comes back`() async throws {
        let scene = await open(notes: true), canvas = scene.canvas
        scene.click(at: Scene.icon)
        var menu = try #require(canvas.createMenu)
        #expect(menu.items.map(\.text.text) == ["Terminal", "Nota", "Cabo", "Worktree", "Buscar", "Mapa", "Enviar feedback"])
        #expect(menu.frame == CGRect(x: 10, y: 60, width: 308, height: 404) && canvas.bounds.contains(menu.frame))
        #expect(menu.item(.search)?.isEnabled == true && menu.item(.map)?.isEnabled == true)

        resize(scene, Metrics.window)
        #expect(canvas.createMenu == nil && !canvas.createButton.isOpen)
        scene.click(at: Scene.icon)
        menu = try #require(canvas.createMenu)
        #expect(menu.items.map(\.text.text) == ["Terminal", "Nota", "Cabo", "Worktree"])
        scene.esc()

        resize(scene, Metrics.minWindow)
        scene.pick(.search)
        #expect(canvas.searchPanel != nil && canvas.createMenu == nil)
        scene.esc()
        #expect(canvas.searchPanel == nil)
        scene.pick(.map)
        let map = try #require(canvas.mapPanel)
        #expect(map.frame.maxX == 616 && map.frame.maxY == 456 && canvas.createMenu == nil)
        scene.pick(.map)
        #expect(canvas.mapPanel == nil)
    }

    @Test func `the open project is the button of the list, and VoiceOver finds only it`() async throws {
        let base = TestFolder.new()
        let projects = try ["app", "blog"].map { name in
            let folder = base.appending(path: name, directoryHint: .isDirectory).path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            return Workspace(id: UUID(), folder: folder)
        }
        let scene = await open(projects), strip = scene.canvas.workspaceStrip, button = strip.listButton
        let tab = try #require(strip.openTab), id = scene.controller.document.id
        #expect(strip.frame.minX == 88 && strip.frame.minY == 7 && strip.frame.height == 46)
        #expect(tab.name.text == "app" && strip.tabs.filter { !$0.isHidden }.count == 1)
        #expect(tab.frame.width == tab.name.naturalWidth + 52 && strip.frame.width == tab.frame.width + 10)
        #expect(button.frame == strip.bounds && button.accessibilityValue() as? String == "app")
        #expect((strip.accessibilityChildren() ?? []).compactMap { $0 as? NSView } == [button])

        // On the name, and on the arrow.
        for x in [strip.frame.minX + 30, strip.frame.maxX - 20] {
            scene.click(at: CGPoint(x: x, y: strip.frame.midY))
            #expect(scene.canvas.workspacePanel != nil)
            scene.click(at: CGPoint(x: x, y: strip.frame.midY))
            #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == id)
        }
        resize(scene, Metrics.window)
        #expect(strip.tabs.allSatisfy { !$0.isHidden } && button.accessibilityValue() == nil)
        #expect(tab.frame.width == tab.name.naturalWidth + 32)
    }

    @Test func `the enlarged terminal takes the desk, and the way back is where the project was`() async throws {
        let scene = await open(), canvas = scene.canvas
        resize(scene, Metrics.window)
        let frameView = try await scene.open(at: 100, 100)
        scene.click(frameView.enlargeButton)
        try #require(canvas.enlarged === frameView)
        resize(scene, Metrics.minWindow)
        #expect(scene.shownFrame(frameView) == CGRect(x: 12, y: 60, width: 616, height: 408))
        #expect(canvas.exitButton.frame == CGRect(x: 88, y: 13, width: 53 + canvas.exitButton.label.naturalWidth, height: 34))
        #expect(canvas.workspaceStrip.isHidden && canvas.createButton.isHidden && canvas.toolbar.isHidden)
        if let label = canvas.enlargedLabel {
            // The name ends where the branch does on the canvas.
            #expect(abs(label.frame.minX + label.nameEnd - 622) <= 1 && label.frame.minX + 12 >= canvas.exitButton.frame.maxX)
        }
        scene.click(canvas.exitButton)
        #expect(canvas.enlarged == nil && !canvas.workspaceStrip.isHidden && canvas.toolbar.isHidden)
    }
}
