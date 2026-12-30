import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

private let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
private let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)

/// What the button that creates opens.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CreateMenuTests {
    @Test func `it goes around the button, and only what can be created is on`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.click(at: Scene.icon)
        let menu = try #require(scene.canvas.createMenu)
        #expect(scene.canvas.createButton.frame == CGRect(x: 20, y: 80, width: 56, height: 56))
        #expect(menu.frame == CGRect(x: 12, y: 72, width: 308, height: 180))
        #expect(menu.items.map(\.choice) == [.terminal, .wire, .worktree])
        #expect(menu.items.map(\.text.text) == ["Terminal", "Cabo", "Worktree"])
        #expect(menu.items.map(\.frame.minY) == [12, 68, 124] && menu.items.allSatisfy { $0.frame.height == 52 })
        // There is no terminal for a wire to leave from.
        let wire = try #require(menu.item(.wire))
        #expect(menu.item(.terminal)?.isEnabled == true && !wire.isEnabled)
        #expect(wire.alphaValue == Surface.disabledOpacity)
        scene.click(wire)
        #expect(scene.canvas.createMenu === menu && !scene.canvas.wiring.isChoosing)
        #expect(menu.layer?.shadowPath != nil)
    }

    @Test func `the button, Esc and a click outside close it, and the terminal gets the keyboard back`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 560, 420)
        let closings: [() -> Void] = [
            { scene.click(at: Scene.icon) }, { scene.esc() }, { scene.click(at: Scene.empty) },
            // Between the button and the card there is only what is behind.
            { scene.click(at: CGPoint(x: 60, y: 240)) },
        ]
        for (index, close) in closings.enumerated() {
            try #require(frameView.isFocused)
            scene.click(at: Scene.icon)
            try #require(scene.canvas.createMenu != nil)
            #expect(!frameView.isFocused && scene.canvas.createButton.isOpen)
            close()
            #expect(scene.canvas.createMenu == nil && !scene.canvas.createButton.isOpen, "\(index)")
            #expect(frameView.isFocused && !scene.canvas.isToolActive, "\(index)")
        }
        #expect(scene.canvas.frameViews.count == 1)
    }

    @Test func `the keyboard goes only through what is on, and nothing reaches the terminal`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 560, 420)
        let typed = scene.service.shells[0].typed
        var chosen: [CreateMenuView.Choice] = []
        scene.canvas.canCreate = { $0 == .worktree }
        scene.canvas.onCreate = { chosen.append($0) }
        scene.click(at: Scene.icon)
        let menu = try #require(scene.canvas.createMenu)
        #expect(menu.selected == nil)
        // Nothing is chosen yet.
        scene.key("\r", code: 36)
        #expect(scene.canvas.createMenu === menu && chosen.isEmpty)
        for (key, choice) in [(down, .terminal), (down, .worktree), (down, .terminal), (up, .worktree), ("\t", .terminal)]
            as [(String, CreateMenuView.Choice)] {
            scene.key(key)
            #expect(menu.selected?.choice == choice)
        }
        #expect(menu.items.filter { $0.isAccessibilityFocused() }.count == 1)
        scene.key("a")
        scene.key(up)
        scene.key("\r", code: 36)
        #expect(chosen == [.worktree] && scene.canvas.createMenu == nil)
        #expect(scene.service.shells[0].typed == typed)
    }

    @Test func `from it starts a wire that leaves from the terminal in use`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let a = try await scene.open(at: 100, 76), b = try await scene.open(at: 560, 420)
        scene.canvas.wiring.onDrop = { _, _ in }
        scene.canvas.wiring.parties = Dictionary(uniqueKeysWithValues: [a, b].map {
            ($0.id.value, WireParty(terminal: $0.id.value, project: Scene.project, role: .asksAndAnswers))
        })
        scene.click(at: Scene.icon)
        let wire = try #require(scene.canvas.createMenu?.item(.wire))
        #expect(wire.isEnabled && wire.alphaValue == 1)
        scene.click(wire)
        #expect(scene.canvas.createMenu == nil && scene.canvas.wiring.isChoosing)
    }

    /// In the same place as before, there is only one button for the tool.
    @Test func `with the tool on the button is lit, and a click on it only turns the tool off`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        #expect(scene.canvas.isToolActive && scene.canvas.createButton.isOpen)
        scene.click(at: Scene.icon)
        #expect(!scene.canvas.isToolActive && scene.canvas.createMenu == nil && !scene.canvas.createButton.isOpen)
    }
}
