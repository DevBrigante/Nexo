import AppKit
import NexoCanvas
import NexoTestSupport
@testable import NexoUI
import Testing

/// The projects and the branch at the top of the window.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceStripTests {
    private func canvas(_ width: CGFloat = 1120) -> CanvasView {
        Fonts.register()
        let canvas = CanvasView(theme: .light)
        resize(canvas, width)
        return canvas
    }
    private func resize(_ canvas: CanvasView, _ width: CGFloat) {
        canvas.setFrameSize(CGSize(width: width, height: 780))
        canvas.needsLayout = true
        canvas.layoutSubtreeIfNeeded()
    }
    /// With their folders on the disk.
    private func realProjects(_ names: String..., in base: URL) throws -> [Workspace] {
        try names.map { name in
            let folder = base.appending(path: name, directoryHint: .isDirectory).path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            return Workspace(id: UUID(), folder: folder)
        }
    }
    private func projects(_ names: String...) -> [Workspace] { names.map { Workspace(id: UUID(), folder: "/projects/\($0)") } }
    private func shown(_ strip: WorkspaceStrip) -> [String] { strip.tabs.filter { !$0.isHidden }.map(\.name.text) }

    @Test func `the names sit side by side in the middle, with the button of the list at the end`() throws {
        let canvas = canvas(), strip = canvas.workspaceStrip, list = projects("vendas", "app", "biblioteca")
        strip.show(list, open: list[0].id)
        canvas.layoutSubtreeIfNeeded()
        #expect(shown(strip) == ["app", "biblioteca", "vendas"])
        #expect(strip.openTab?.id == list[0].id && strip.tabs.filter(\.isOpen).count == 1)
        #expect(abs(strip.frame.midX - 560) <= 0.5 && strip.frame.minY == 11 && strip.frame.height == 46)
        var end = CGFloat(1)
        for tab in strip.tabs {
            #expect(tab.frame.minX == end + 4 && tab.frame.width == tab.name.naturalWidth + 32 && tab.frame.height == 46)
            end = tab.frame.maxX
        }
        #expect(strip.listButton.frame == CGRect(x: end + 4, y: 0, width: 41, height: 46))
        #expect(strip.frame.width == strip.listButton.frame.maxX)
        #expect((strip.accessibilityChildren() ?? []).compactMap { $0 as? NSView } == strip.tabs + [strip.listButton])
        #expect(strip.tabs.map { $0.accessibilityValue() as? Bool } == [false, false, true])
    }

    @Test func `without room the last ones leave first, and the open one stays`() {
        let canvas = canvas(), strip = canvas.workspaceStrip
        let list = projects("a-primeiro", "b-segundo", "c-terceiro", "d-quarto", "e-quinto")
        canvas.worktreeBar.label = "feat/exportar"
        for (index, project) in list.enumerated() {
            strip.show(list, open: project.id)
            for width in stride(from: CGFloat(1440), through: 640, by: -50) {
                resize(canvas, width)
                let names = shown(strip), all = list.map(\.name)
                #expect(width < 900 ? names == [project.name] : names.contains(project.name), "\(width)")
                let others = names.filter { $0 != project.name }
                #expect(others == Array(all.filter { $0 != project.name }.prefix(others.count)), "\(width)")
                #expect(strip.frame.minX >= 88 && strip.frame.maxX <= canvas.worktreeBar.frame.minX - 12, "\(width)")
                #expect(strip.tabs.filter { !$0.isHidden }.allSatisfy { strip.bounds.contains($0.frame) }, "\(width)")
            }
            #expect(shown(strip).count < list.count, "\(index)")
            resize(canvas, 1440)
            #expect(shown(strip).count == list.count, "\(index)")
        }
    }

    @Test func `a long name is cut, and VoiceOver gets all of it`() throws {
        let canvas = canvas(640), strip = canvas.workspaceStrip, long = String(repeating: "projeto-enorme-", count: 5)
        let list = projects(long, "app")
        strip.show(list, open: list[0].id)
        canvas.worktreeBar.label = String(repeating: "feat/exportar-", count: 8)
        canvas.layoutSubtreeIfNeeded()
        let tab = try #require(strip.openTab)
        #expect(tab.frame.width <= 232 && tab.accessibilityLabel() == long)
        let bar = canvas.worktreeBar
        #expect(bar.name.text.contains("…") && bar.name.frame.width <= 160 && bar.accessibilityLabel() == bar.label)
        #expect(strip.frame.maxX < bar.frame.minX && bar.frame.maxX == 634)
    }

    @Test func `the same list keeps the same names, and another one keeps what is still there`() {
        let canvas = canvas(), strip = canvas.workspaceStrip, list = projects("app", "blog", "vendas")
        var changes = 0
        strip.show(list, open: list[0].id)
        let tabs = strip.tabs, change = strip.onChange
        strip.onChange = {
            changes += 1
            change?()
        }
        strip.show(list, open: list[0].id)
        #expect(changes == 0 && strip.tabs == tabs)
        // As when the person goes to it: it is the last one used now.
        strip.show([list[1], list[0], list[2]], open: list[1].id)
        #expect(changes == 1 && strip.tabs == tabs && strip.openTab === tabs[1])
        strip.show([list[1], list[2]], open: list[1].id)
        #expect(strip.tabs == Array(tabs[1...]) && tabs[0].superview == nil)
    }

    @Test func `it leaves and comes back without moving the rest`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let canvas = scene.canvas, strip = canvas.workspaceStrip
        scene.window.layoutIfNeeded()
        let places = [strip, canvas.worktreeBar, canvas.createButton, canvas.searchButton, canvas.toolbar].map(\.frame)
        for isHidden in [true, false] {
            strip.isHidden = isHidden
            canvas.needsLayout = true
            canvas.layoutSubtreeIfNeeded()
            #expect([strip, canvas.worktreeBar, canvas.createButton, canvas.searchButton, canvas.toolbar].map(\.frame) == places)
            #expect(canvas.isTitleBar(CGPoint(x: strip.frame.midX, y: 34)) == isHidden)
        }
    }

    @Test(arguments: Theme.allCases)
    func `the open one rises with bright letters, and the others answer to the pointer`(theme: Theme) async throws {
        let base = TestFolder.new()
        let scene = Scene(projects: try realProjects("app", "blog", in: base))
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let strip = scene.canvas.workspaceStrip, tokens = Tokens.of(theme)
        let open = try #require(strip.openTab), other = try #require(strip.tabs.first { !$0.isOpen })
        func area(_ view: NSView) -> CGRect { scene.canvas.convert(view.bounds, from: view) }
        let image = try scene.screenshot(pixelsPerPoint: 2), first = area(open)
        // The letters start blue, over a light that is blue too.
        let isBright = (Int(first.minX * 2)..<Int(first.minX * 2) + 80).contains { x in
            (Int(first.minY * 2)..<Int(first.maxY * 2)).contains { y in
                let color = image.color(x, y)
                return theme == .light ? color.r < 70 && color.b > 110 : color.r > 115 && color.b > 220
            }
        }
        #expect(isBright)
        #expect(open.name.isHidden && !other.name.isHidden)
        #expect(other.name.color == tokens.secondary.ns)
        scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(other)))
        #expect(NSCursor.current == .pointingHand)
        other.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(other)))
        #expect(other.isHovered && other.name.color == tokens.text.ns && open.name.isHidden)
        other.mouseExited(with: scene.pointer(.mouseExited, Scene.empty))
        #expect(!other.isHovered && other.name.color == tokens.secondary.ns)
    }

    @Test func `a click on a name goes to its project, also with the list open, and the names stay where they are`() async throws {
        let base = TestFolder.new()
        let list = try realProjects("app", "blog", "vendas", in: base), scene = Scene(projects: list)
        await scene.controller.start()
        let strip = scene.canvas.workspaceStrip, names = strip.tabs.map(\.name.text)
        try #require(names == ["app", "blog", "vendas", "Sem projeto"])

        scene.click(strip.tabs[2])
        #expect(await waitUntil { scene.controller.document.id == list[2].id })
        #expect(strip.openTab?.id == list[2].id && strip.tabs.map(\.name.text) == names)

        scene.click(strip.listButton)
        try #require(scene.canvas.workspacePanel != nil)
        scene.click(strip.tabs[1])
        #expect(scene.canvas.workspacePanel == nil)
        #expect(await waitUntil { scene.controller.document.id == list[1].id })

        scene.click(scene.canvas.worktreeBar)
        try #require(scene.canvas.worktreePanel != nil)
        scene.click(strip.tabs[0])
        #expect(scene.canvas.worktreePanel == nil)
        #expect(await waitUntil { scene.controller.document.id == list[0].id })
        #expect(strip.tabs.map(\.name.text) == names)

        // The button of the list also closes it.
        scene.click(strip.listButton)
        try #require(scene.canvas.workspacePanel != nil)
        scene.click(strip.listButton)
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == list[0].id)
    }

    @Test func `with a question on the screen a name does nothing`() async throws {
        let base = TestFolder.new()
        let scene = Scene(projects: try realProjects("app", "blog", in: base))
        await scene.controller.start()
        let frameView = try await scene.open(at: 560, 420)
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.click(frameView.closeButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let open = scene.controller.document.id
        for tab in scene.canvas.workspaceStrip.tabs { tab.onClick?() }
        #expect(scene.canvas.dialog != nil && scene.controller.document.id == open)
    }
}
