import AppKit
import NexoCanvas
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

/// The projects beside the desk, the button that opens them, and what can be done with each one.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceSidebarTests {
    private let base = TestFolder.new()

    /// A project with its folder on the disk.
    private func project(_ name: String, _ look: WorkspaceLook = .init()) throws -> Workspace {
        let folder = base.appending(path: name, directoryHint: .isDirectory).path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var project = Workspace(id: UUID(), folder: folder)
        project.look = look
        return project
    }

    private func start(_ projects: [Workspace], size: CGSize = Metrics.window) async -> Scene {
        let scene = Scene(projects: projects)
        scene.window.setContentSize(size)
        await scene.controller.start()
        scene.window.layoutIfNeeded()
        return scene
    }

    private func openSidebar(_ scene: Scene) async throws -> WorkspaceSidebarHostView {
        scene.click(scene.canvas.spacesButton)
        let sidebar = try #require(scene.canvas.sidebar)
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            return sidebar.filterField?.currentEditor() != nil
        })
        return sidebar
    }

    /// What SwiftUI does about a change comes in a later turn.
    private func settle(_ scene: Scene) async {
        for _ in 0..<5 {
            scene.window.layoutIfNeeded()
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        }
        scene.window.layoutIfNeeded()
    }

    /// Runs nothing of AppKit, which would hold the test until the menu closes.
    private func menu(of id: UUID, in list: WorkspaceListHostView, _ scene: Scene) async throws -> NSMenu {
        func button() -> WorkspaceMenuButton? { list.firstInside(WorkspaceMenuButton.self, where: { $0.workspace.id == id }) }
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            return button() != nil
        })
        var opened: NSMenu?
        list.showMenu = { menu, _, _ in opened = menu }
        try #require(button()?.accessibilityPerformPress() == true)
        return try #require(opened)
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let index = menu.indexOfItem(withTitle: title)
        try #require(index >= 0)
        menu.performActionForItem(at: index)
    }

    // MARK: Opening and closing

    @Test func `the house opens it over the desk, the names at the top leave, and nothing on the desk moves`() async throws {
        let scene = await start([try project("app"), try project("blog")]), canvas = scene.canvas
        let frameView = try await scene.open(at: 460, 283)
        let before = (frame: frameView.frame, camera: canvas.camera, desk: canvas.desk)
        #expect(canvas.spacesButton.frame == CGRect(x: 22, y: 164, width: 52, height: 52))
        #expect(canvas.spacesButton.accessibilityLabel() == "Projetos" && !canvas.spacesButton.isAccessibilityExpanded())

        let sidebar = try await openSidebar(scene)
        #expect(sidebar.frame == CGRect(x: 96, y: 72, width: 332, height: 692))
        #expect(canvas.workspaceStrip.isHidden && !canvas.worktreeBar.isHidden)
        #expect(canvas.spacesButton.isOpen && canvas.spacesButton.isAccessibilityExpanded())
        let spoken = (canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(spoken.filter { $0 === sidebar }.count == 1 && spoken.contains(canvas.spacesButton) && spoken.contains(frameView))
        #expect(sidebar.isAccessibilityElement() && sidebar.accessibilityLabel() == "Projetos")
        #expect(frameView.frame == before.frame && canvas.camera == before.camera && canvas.desk == before.desk)
        // What is over the desk goes to where the desk still shows.
        #expect(canvas.openDesk.minX > sidebar.frame.maxX && canvas.openDesk.maxX == canvas.desk.maxX)
        canvas.show(notice: .layoutNotSaved)
        scene.window.layoutIfNeeded()
        #expect(try !#require(canvas.notice).frame.intersects(sidebar.frame))

        // The person goes on working with it open.
        scene.click(frameView.surface)
        #expect(frameView.isFocused && canvas.sidebar === sidebar && !sidebar.hasKeyboard)

        scene.click(canvas.spacesButton)
        #expect(canvas.sidebar == nil && !canvas.workspaceStrip.isHidden)
        #expect(!canvas.spacesButton.isOpen && !canvas.spacesButton.isAccessibilityExpanded())
        #expect(frameView.frame == before.frame && canvas.camera == before.camera && frameView.isFocused)
    }

    /// All that takes the person to something on the desk.
    enum Route: CaseIterable { case fitAll, element, enlargedElement, search, area, worktree, keyboard, undo }

    @Test(arguments: Route.allCases)
    func `what is brought into view goes beside it, and closing it moves nothing`(route: Route) async throws {
        let scene = await start([try project("app")]), canvas = scene.canvas
        let frameView = try await scene.open(at: 460, 283), id = frameView.elementID
        _ = try await openSidebar(scene)
        let project = try #require(scene.window.controller), open = canvas.openDesk
        /// Puts this part of the document there, with the pointer on the empty desk below everything.
        func move(_ frame: CGRect, to x: CGFloat) {
            scene.scroll(x - canvas.camera.toView(frame).minX, 0, at: CGPoint(x: 700, y: 750))
        }
        func isBeside(_ frame: CGRect) -> Bool {
            open.insetBy(dx: -1, dy: -1).contains(canvas.camera.toView(frame))
        }

        if route == .worktree {
            let worktree = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: String(repeating: "a", count: 40))
            project.choose(worktree)
            let area = try #require(scene.controller.document.areas.first { $0.folder == worktree.path }).frame
            move(area, to: 110)
            try #require(!isBeside(area))
            project.choose(worktree)
            #expect(isBeside(area))
        } else {
            // It has the keyboard, and not the filter.
            scene.click(frameView.surface)
            if route == .undo {
                let before = frameView.frame, top = CGPoint(x: 730, y: 283 + frameView.headerHeight / 2)
                scene.mouse(.leftMouseDown, top.x, top.y)
                scene.mouse(.leftMouseDragged, top.x + 40, top.y + 40)
                scene.mouse(.leftMouseUp, top.x + 40, top.y + 40)
                try #require(frameView.frame != before && project.canUndoLayout)
                // Its end is still on the desk, below the sidebar.
                move(before, to: -200)
            } else {
                move(frameView.frame, to: 110)
            }
            try #require(!isBeside(frameView.frame))
            switch route {
            case .fitAll: scene.window.fitAll(nil)
            case .element: project.bringIntoUse(id)
            case .enlargedElement:
                project.toggleEnlargedFocused()
                try #require(canvas.enlarged === frameView && !canvas.isSidebarShown)
                project.bringIntoUse(id)
                project.toggleEnlargedFocused()
                try #require(canvas.enlarged == nil && canvas.isSidebarShown)
            case .search: project.openElementFromSearch(id)
            case .area: project.chooseArea(nil)
            case .keyboard:
                scene.click(at: CGPoint(x: 700, y: 750))
                project.focusNeighbor(.right)
            case .undo: project.undoLayout()
            case .worktree: break
            }
            #expect(isBeside(frameView.frame), "\(canvas.camera.toView(frameView.frame))")
        }
        let camera = canvas.camera
        scene.click(canvas.spacesButton)
        #expect(canvas.sidebar == nil && canvas.camera == camera)
    }

    @Test(arguments: [1120, 900, 640] as [CGFloat])
    func `what an empty desk says is in the middle of what shows of it`(width: CGFloat) async throws {
        let scene = await start([try project("app")], size: CGSize(width: width, height: 780)), canvas = scene.canvas
        let empty = canvas.emptyCanvasView
        func check(_ area: CGRect) {
            scene.window.layoutIfNeeded()
            #expect(!empty.isHidden && empty.frame == area)
            for label in [empty.title, empty.path, empty.hint] {
                let shown = canvas.convert(label.frame, from: empty)
                #expect(abs(shown.midX - area.midX) <= 1 && area.contains(shown), "\(label.text)")
            }
            #expect(empty.hint.frame.width >= empty.hint.naturalWidth)
        }
        check(canvas.desk)
        if canvas.isNarrow {
            // There is no sidebar, and nothing covers the desk.
            scene.controller.openSidebar()
            #expect(canvas.sidebar == nil)
            return check(canvas.desk)
        }
        let sidebar = try await openSidebar(scene)
        #expect(canvas.openDesk.minX > sidebar.frame.maxX)
        check(canvas.openDesk)
        scene.window.setContentSize(CGSize(width: 640, height: 780))
        check(canvas.desk)
        scene.window.setContentSize(CGSize(width: width, height: 780))
        check(canvas.openDesk)
        scene.controller.closeSidebar()
        check(canvas.desk)
    }

    @Test func `a click or a scroll on it does not get to the desk`() async throws {
        let scene = await start([try project("app")]), canvas = scene.canvas
        try await scene.open(at: 460, 283)
        let sidebar = try await openSidebar(scene), camera = canvas.camera
        let empty = CGPoint(x: sidebar.frame.midX, y: sidebar.frame.midY)
        scene.scroll(0, -120, at: empty)
        #expect(canvas.camera == camera && canvas.card(at: empty) === sidebar)
        // The desk to the side of it still moves.
        scene.scroll(0, -120, at: CGPoint(x: 700, y: 700))
        #expect(canvas.camera != camera)
    }

    @Test func `a narrow window has the list at the top in its place, and the sidebar comes back with the width`() async throws {
        let scene = await start([try project("app"), try project("blog")]), canvas = scene.canvas
        let sidebar = try await openSidebar(scene)
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(canvas.isNarrow && !canvas.isSidebarShown && !canvas.workspaceStrip.isHidden && canvas.spacesButton.isHidden)
        #expect(!sidebar.hasKeyboard && canvas.openDesk == canvas.desk)

        scene.click(canvas.workspaceBar)
        let panel = try #require(canvas.workspacePanel)
        scene.window.layoutIfNeeded()
        #expect(canvas.bounds.contains(panel.frame) && panel.model.focusOrder.contains(.newWorkspace))
        scene.esc()
        #expect(canvas.workspacePanel == nil)

        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        #expect(canvas.isSidebarShown && canvas.sidebar === sidebar && canvas.workspaceStrip.isHidden)

        scene.controller.closeSidebar()
        scene.window.setContentSize(Metrics.minWindow)
        scene.controller.openSidebar()
        #expect(canvas.sidebar == nil)
    }

    @Test(arguments: Theme.allCases, [false, true])
    func `it has the surface of a menu in both themes, also without transparency`(theme: Theme, isOpaque: Bool) async throws {
        let scene = await start([try project("app")])
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let options = DisplayOptions.override
        defer { DisplayOptions.override = options }
        DisplayOptions.override = DisplayOptions(reducesTransparency: isOpaque, increasesContrast: isOpaque)
        let sidebar = try await openSidebar(scene)
        await settle(scene)
        #expect(sidebar.model.theme == theme)
        // Below its only row, away from the edges.
        let color = try scene.screenshot().color(262, 492)
        #expect(Surface.of(.menu, theme).paints(color, over: Tokens.of(theme).canvas))
        // Nothing behind it is blurred.
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        #expect(!all(sidebar).contains { $0 is NSVisualEffectView })
    }

    // MARK: The list

    @Test func `typing filters by name or by folder, and the keys go to a project`() async throws {
        let app = try project("app"), blog = try project("blog", .init(displayName: "Diário")), vendas = try project("vendas")
        let scene = await start([app, blog, vendas]), sidebar = try await openSidebar(scene), model = sidebar.model
        #expect(sidebar.filterField?.accessibilityLabel() == "Buscar" && sidebar.filterField?.placeholderAttributedString?.string == "Buscar")
        #expect(model.results.map(\.name) == ["app", "Diário", "vendas"] && model.selectedID == app.id)
        for letter in "diario" { scene.key(String(letter)) }
        await settle(scene)
        #expect(model.query == "diario" && model.results.map(\.id) == [blog.id])
        model.query = "/blog"
        #expect(model.results.map(\.id) == [blog.id])
        model.query = "zzz"
        #expect(model.results.isEmpty && model.focusOrder == [.filter, .clearFilter, .list, .newWorkspace])
        model.query = ""
        await settle(scene)

        // The arrows, and Return. It stays open, and the order is the same.
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        #expect(model.selectedID == blog.id)
        scene.key("\r", code: 36)
        #expect(await waitUntil { scene.controller.document.id == blog.id })
        #expect(scene.canvas.sidebar === sidebar && model.activeID == blog.id && !sidebar.hasKeyboard)
        #expect(model.results.map(\.name) == ["app", "Diário", "vendas"])

        // Without the keyboard Esc is not for it. With it, it closes.
        scene.esc()
        #expect(scene.canvas.sidebar === sidebar)
        sidebar.focusFilter()
        scene.esc()
        #expect(scene.canvas.sidebar == nil && !scene.canvas.workspaceStrip.isHidden)
    }

    @Test(arguments: [true, false])
    func `going to another project clears the filter`(byReturn: Bool) async throws {
        let app = try project("app"), blog = try project("blog")
        let scene = await start([app, blog]), sidebar = try await openSidebar(scene), model = sidebar.model
        for letter in "blog" { scene.key(String(letter)) }
        try #require(await waitUntil { model.query == "blog" && model.results.map(\.id) == [blog.id] })
        // The button of a row does the same as the click.
        if byReturn { scene.key("\r", code: 36) } else { model.onSelect(blog.id) }
        try #require(await waitUntil { scene.controller.document.id == blog.id })
        #expect(model.query.isEmpty && model.results.map(\.id) == [app.id, blog.id] && model.selectedID == blog.id)
        #expect(scene.canvas.sidebar === sidebar && !sidebar.hasKeyboard)
        #expect(await waitUntil {
            scene.window.layoutIfNeeded()
            return sidebar.filterField?.stringValue == ""
        })
    }

    @Test func `while the service is away a row says only the folder`() async throws {
        let app = try project("app"), service = RestartingService()
        let scene = Scene(projects: [app], connect: service.connect), connection = scene.controller.connection
        await scene.controller.start()
        let model = try await openSidebar(scene).model
        let path = try #require(model.subtitleParts(of: app).descriptor)
        #expect(path.hasSuffix("/app") && model.subtitle(of: app) == path + "  ·  Vazio")
        service.isDown = true
        service.crash()
        try #require(await waitUntil { connection.client == nil })
        #expect(model.subtitleParts(of: app).count == nil && model.subtitle(of: app) == path)
        service.isDown = false
        try #require(await waitUntil { connection.client != nil })
        #expect(model.subtitle(of: app) == path + "  ·  Vazio")
    }

    @Test func `a row says the folder and the terminals, or what is wrong with the folder`() async throws {
        let app = try project("app"), gone = Workspace(id: UUID(), folder: base.path + "/sumiu")
        let scene = await start([app, gone]), model = try await openSidebar(scene).model
        try await scene.open(at: 460, 283)
        #expect(await waitUntil { model.subtitleParts(of: app).count == "1 terminal" })
        #expect(model.subtitleParts(of: app).descriptor?.hasSuffix("/app") == true)
        #expect(await waitUntil { model.subtitle(of: gone) == "Pasta movida  ·  Vazio" })
    }

    @Test func `closed projects count only the items the canvas can show from their layouts`() async throws {
        let app = try project("app"), notes = try project("notes"), markdown = try project("markdown")
        let mixed = try project("mixed"), empty = try project("empty")
        let scene = Scene(
            projects: [app, notes, markdown, mixed, empty], elementTypes: [NoteFrameView.type, MarkdownFrameView.type]
        )
        let frame = CGRect(x: 100, y: 100, width: 320, height: 240)
        let note = CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: frame)
        let anotherNote = CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: frame)
        let file = CanvasNode(
            id: UUID(), kind: MarkdownFrameView.element.kind, frame: frame, file: try #require(FileReference("missing.md"))
        )
        for (project, nodes) in [(notes, [note, anotherNote]), (markdown, [file]), (mixed, [note, anotherNote, file])] {
            try LayoutFile(base: scene.base, id: project.id).write(CanvasDocument(id: project.id, nodes: nodes))
        }
        let area = CanvasArea(folder: empty.folder + "/worktree", branch: "topic", frame: frame)
        let hidden = CanvasNode(id: UUID(), kind: .other("unsupported"), frame: frame)
        let oldTerminal = CanvasNode(terminal: UUID(), frame: frame, area: area.id)
        try LayoutFile(base: scene.base, id: empty.id).write(
            CanvasDocument(id: empty.id, nodes: [hidden, oldTerminal], areas: [area])
        )
        await scene.controller.start()
        let model = try await openSidebar(scene).model
        #expect(await waitUntil {
            model.subtitleParts(of: notes).count == "2 notas"
                && model.subtitleParts(of: markdown).count == "1 nota"
                && model.subtitleParts(of: mixed).count == "3 notas"
                && model.subtitleParts(of: empty).count == "Vazio"
        })
        let path = try #require(model.subtitleParts(of: mixed).descriptor)
        #expect(model.subtitle(of: mixed) == path + "  ·  3 notas")
        #expect(scene.controller.canvas(ofProject: mixed.id) == nil)

        scene.controller.closeSidebar()
        try #require(scene.controller.openPanel())
        let panel = try #require(scene.canvas.workspacePanel)
        #expect(panel.model.subtitleParts(of: mixed).count == "3 notas")
    }

    @Test func `notes with something of another kind are items`() {
        let frame = CGRect(x: 0, y: 0, width: 320, height: 240), another = CanvasNode.Kind.other("another")
        let nodes = [NoteFrameView.element.kind, MarkdownFrameView.element.kind, another].map {
            CanvasNode(id: UUID(), kind: $0, frame: frame)
        }
        let kinds = Set(nodes.map(\.kind))
        #expect(ProjectContents(nodes: nodes, showing: kinds).text == "3 itens")
        #expect(ProjectContents(nodes: [nodes[2]], showing: kinds).text == "1 item")
        #expect(ProjectContents(nodes: nodes, showing: kinds.subtracting([another])).text == "2 notas")
        #expect(ProjectContents(nodes: [], showing: kinds).text == "Vazio" && ProjectContents.unknown.text == nil)
    }

    @Test(arguments: [nil, "{}", "{\"version\":999}"])
    func `a closed project without a whole layout keeps its files and omits the count`(json: String?) async throws {
        let app = try project("app"), closed = try project("closed")
        let scene = Scene(projects: [app, closed], elementTypes: [NoteFrameView.type, MarkdownFrameView.type])
        // Only now: with a newer one there from the beginning, Nexo asks what to do before it opens anything.
        await scene.controller.start()
        try FileManager.default.createDirectory(at: scene.folder, withIntermediateDirectories: true)
        let file = scene.folder.appending(path: "\(closed.id.uuidString.lowercased()).json")
        if let json {
            try Data(json.utf8).write(to: file)
        } else {
            // A path that leads out of the project takes the place of that one away, and the other stays.
            let frame = CGRect(x: 100, y: 100, width: 320, height: 240), layout = LayoutFile(base: scene.base, id: closed.id)
            try layout.write(CanvasDocument(id: closed.id, nodes: [
                CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: frame),
                CanvasNode(
                    id: UUID(), kind: MarkdownFrameView.element.kind, frame: frame,
                    file: try #require(FileReference("docs/filters.md"))
                ),
            ]))
            let text = try String(contentsOf: file, encoding: .utf8)
            try Data(text.replacingOccurrences(of: "docs", with: "..").utf8).write(to: file)
            guard case .partial = layout.read() else {
                Issue.record("only that one is lost")
                return
            }
        }
        let bytes = try Data(contentsOf: file)

        scene.controller.openSidebar()
        let model = try #require(scene.canvas.sidebar).model
        #expect(model.projectContents[closed.id] == nil && model.subtitleParts(of: closed).count == nil)
        try #require(await waitUntil { model.projectContents[closed.id] == .unknown })
        let path = try #require(model.subtitleParts(of: closed).descriptor)
        #expect(model.subtitle(of: closed) == path)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".previous"))
        #expect(!FileManager.default.fileExists(atPath: file.path + ".corrupted"))
    }

    @Test func `an open project updates the sidebar as notes and terminals come and go`() async throws {
        let app = try project("app")
        let scene = Scene(projects: [app], elementTypes: [NoteFrameView.type])
        await scene.controller.start()
        let model = try await openSidebar(scene).model
        #expect(model.subtitleParts(of: app).count == "Vazio")
        try #require(await waitUntil { !scene.controller.notes.isReading })

        let frame = CGRect(x: 460, y: 283, width: 320, height: 240)
        scene.canvas.onDrawArea?(NoteFrameView.element, frame, false)
        #expect(model.subtitleParts(of: app).count == "1 nota")
        scene.canvas.onDrawArea?(NoteFrameView.element, frame.offsetBy(dx: 340, dy: 0), false)
        #expect(model.subtitleParts(of: app).count == "2 notas")

        let note = try #require(scene.canvas.elementViews.last as? NoteFrameView)
        note.dotsButton.onClick?()
        let options = try #require(scene.canvas.modal as? NoteOptionsView)
        try #require(options.rows.first { $0.option == .delete }).onClick?()
        #expect(model.subtitleParts(of: app).count == "1 nota")

        scene.canvas.onDrawArea?(.terminal, CGRect(x: 460, y: 550, width: 540, height: 342), false)
        #expect(await waitUntil { model.subtitleParts(of: app).count == "1 terminal" })
        scene.service.shells.last?.exit()
        #expect(await waitUntil { model.subtitleParts(of: app).count == "1 nota" })
    }

    @Test func `Tab goes from the filter to the row, its menu and the new one, and a click hides the ring`() async throws {
        let scene = await start([try project("app")]), sidebar = try await openSidebar(scene), model = sidebar.model
        #expect(model.focusOrder == [.filter, .list, .options, .newWorkspace] && !model.showsFocusRing)
        for focus in [WorkspacePanelModel.Focus.list, .options, .newWorkspace, .filter] {
            scene.key("\t", code: 48)
            await settle(scene)
            #expect(model.focus == focus && model.showsFocusRing && sidebar.hasKeyboard)
        }
        scene.key("\t", .shift, code: 48)
        scene.key("\r", code: 36)
        #expect(scene.canvas.modal is WorkspaceDialog)
    }

    // MARK: What can be done with one

    @Test func `the menu of a row edits it, and the new look shows everywhere`() async throws {
        let app = try project("app"), blog = try project("blog")
        let scene = await start([app, blog]), sidebar = try await openSidebar(scene)
        let menu = try await menu(of: app.id, in: sidebar, scene)
        #expect(menu.items.map(\.title) == ["Editar projeto…", "Mostrar no Finder", "", "Remover da lista"])
        try choose("Mostrar no Finder", in: menu)
        #expect(scene.revealedFolders == [app.folder])

        try choose("Editar projeto…", in: menu)
        let dialog = try #require(scene.canvas.modal as? WorkspaceDialog)
        scene.window.layoutIfNeeded()
        #expect(dialog.name.text == "app" && dialog.folder.value.text.hasSuffix("/app"))
        dialog.name.text = "Pedidos\u{202E}"
        scene.click(dialog.pages.cells[1])
        scene.click(dialog.icons.cells[1])
        scene.click(dialog.swatches.cells[1])
        scene.click(dialog.confirmButton)
        let look = WorkspaceLook(displayName: "Pedidos", symbol: .icon(.chart), accentColor: .lagoon)
        #expect(scene.canvas.modal == nil && scene.controller.list.workspace(app.id)?.look == look)
        #expect(sidebar.model.results.map(\.name) == ["blog", "Pedidos"])
        #expect(await waitUntil {
            if case .current(let list) = scene.listFile.read() { list.workspace(app.id)?.look == look } else { false }
        })
        scene.controller.closeSidebar()
        let tab = try #require(scene.canvas.workspaceStrip.openTab)
        #expect(tab.name.text == "Pedidos" && tab.mark == WorkspaceMark(symbol: .icon(.chart), accent: .lagoon))
    }

    /// How the list has the folder. The service always answers with it as it is on the disk.
    enum Way: CaseIterable { case real, underLink, linkOfAnotherName }

    @Test(arguments: Way.allCases)
    func `removing one takes it from the list, and its folder brings it back as it was`(way: Way) async throws {
        let look = WorkspaceLook(displayName: "Diário", symbol: .emoji("🌿"), accentColor: .grass)
        let app = try project("app"), folder = try project("blog").folder
        let resolved = try #require(realpath(folder, nil))
        defer { free(resolved) }
        let real = String(cString: resolved), link = base.path + "/atalho"
        if way != .real {
            let destination = way == .underLink ? base.path : real
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: destination)
        }
        let listed = switch way {
        case .real: real
        case .underLink: link + "/blog"
        case .linkOfAnotherName: link
        }
        var blog = Workspace(id: UUID(), folder: listed)
        blog.look = look
        let scene = await start([app, blog]), sidebar = try await openSidebar(scene)
        // The one on the screen has nowhere to go.
        let own = try await menu(of: app.id, in: sidebar, scene).item(withTitle: "Remover da lista")
        #expect(own?.isEnabled == false && own?.toolTip?.isEmpty == false)

        try choose("Remover da lista", in: try await menu(of: blog.id, in: sidebar, scene))
        var question = try #require(scene.canvas.dialog)
        scene.window.layoutIfNeeded()
        #expect(question.titles == ["Cancelar", "Remover da lista"])
        scene.click(question.cancelButton)
        #expect(scene.canvas.dialog == nil && scene.controller.list.workspaces.count == 2)

        try choose("Remover da lista", in: try await menu(of: blog.id, in: sidebar, scene))
        question = try #require(scene.canvas.dialog)
        scene.window.layoutIfNeeded()
        scene.click(question.confirmButton)
        #expect(scene.controller.list.workspaces.map(\.id) == [app.id] && sidebar.model.results.map(\.id) == [app.id])
        #expect(FileManager.default.fileExists(atPath: blog.folder))

        scene.picker.answers = [real]
        await scene.controller.chooseFolder()
        #expect(await waitUntil { scene.controller.document.id == blog.id })
        #expect(scene.controller.list.workspace(blog.id)?.look == look && scene.controller.list.workspace(blog.id)?.folder == real)
        #expect(Set(scene.controller.list.workspaces.map(\.id)) == [app.id, blog.id])
    }

    @Test func `one with terminals is not removed`() async throws {
        let app = try project("app"), blog = try project("blog"), scene = await start([app, blog])
        try await scene.open(at: 460, 283)
        let sidebar = try await openSidebar(scene)
        sidebar.model.onSelect(blog.id)
        try #require(await waitUntil { scene.controller.document.id == blog.id })
        let removal = try #require(try await menu(of: app.id, in: sidebar, scene).item(withTitle: "Remover da lista"))
        #expect(!removal.isEnabled && removal.toolTip == "Este projeto tem terminais. Encerre-os antes de remover.")
        sidebar.model.actions.remove(app.id)
        #expect(scene.canvas.dialog == nil && scene.controller.list.workspaces.count == 2)
    }

    /// The list of terminals is empty then, also for a project that has some.
    @Test func `while the service is away none is removed, and it comes back knowing which ones have terminals`() async throws {
        let app = try project("app"), blog = try project("blog"), empty = try project("vazio"), service = RestartingService()
        let scene = Scene(projects: [app, blog, empty], connect: service.connect), controller = scene.controller
        await controller.start()
        scene.window.layoutIfNeeded()
        scene.drawArea(CGRect(x: 460, y: 283, width: 540, height: 342))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let sidebar = try await openSidebar(scene)
        sidebar.model.onSelect(blog.id)
        try #require(await waitUntil { controller.document.id == blog.id })
        func removal(_ id: UUID) async throws -> NSMenuItem {
            try #require(try await menu(of: id, in: sidebar, scene).item(withTitle: "Remover da lista"))
        }
        let withTerminals = "Este projeto tem terminais. Encerre-os antes de remover."
        #expect(try await removal(app.id).toolTip == withTerminals)

        // Answering a question from before removes nothing.
        let before = try await menu(of: empty.id, in: sidebar, scene)
        try choose("Remover da lista", in: before)
        let question = try #require(scene.canvas.dialog)
        service.isDown = true
        service.crash()
        _ = try await scene.notice("Reconectando…")
        try #require(controller.connection.client == nil && controller.connection.terminals.isEmpty)
        try #require(scene.canvas.dialog === question)
        scene.click(question.confirmButton)
        #expect(scene.canvas.dialog == nil && controller.list.workspaces.count == 3)
        // Nor does the menu that was already open, which says so as soon as the service is gone.
        let away = "Espere o serviço do Nexo voltar para remover este projeto."
        let old = try #require(before.item(withTitle: "Remover da lista"))
        #expect(!old.isEnabled && old.toolTip == away)
        #expect(before.item(withTitle: "Editar projeto…")?.isEnabled == true)
        sidebar.model.actions.remove(empty.id)
        #expect(scene.canvas.dialog == nil)
        for id in [app.id, empty.id] {
            let item = try await removal(id)
            #expect(!item.isEnabled && item.toolTip == away)
            sidebar.model.actions.remove(id)
            #expect(scene.canvas.dialog == nil && controller.list.workspaces.count == 3)
        }

        // Another one that is open when it comes back.
        let open = try await removal(empty.id)
        try #require(!open.isEnabled)
        service.isDown = false
        try #require(await waitUntil { controller.connection.terminals.contains { $0.project == app.id } })
        #expect(open.isEnabled && open.toolTip == nil)
        let still = try await removal(app.id)
        #expect(!still.isEnabled && still.toolTip == withTerminals)
        let free = try await removal(empty.id)
        #expect(free.isEnabled && free.toolTip == nil)
        // The canvas may still be coming back.
        try #require(await waitUntil {
            if scene.canvas.dialog == nil { sidebar.model.actions.remove(empty.id) }
            return scene.canvas.dialog != nil
        })
        let again = try #require(scene.canvas.dialog)
        scene.window.layoutIfNeeded()
        scene.click(again.confirmButton)
        #expect(Set(controller.list.workspaces.map(\.id)) == [app.id, blog.id])
    }

    // MARK: A new one

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `a new one comes to the screen with the look it was given`(size: CGSize) async throws {
        let app = try project("app"), loja = try project("loja"), scene = await start([app], size: size)
        let item = try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu?.item(withTitle: "Novo projeto…"))
        #expect(scene.window.validateMenuItem(item))
        scene.window.newWorkspace(nil)
        let dialog = try #require(scene.canvas.modal as? WorkspaceDialog)
        scene.window.layoutIfNeeded()
        #expect(!scene.window.validateMenuItem(item) && !dialog.confirmButton.isEnabled)

        // The folder of a project that is already in the list.
        scene.picker.answers = [app.folder]
        scene.click(dialog.folder)
        try #require(await waitUntil { !dialog.folderProblem.text.isEmpty })
        #expect(dialog.folderProblem.text == "Esta pasta já é do projeto “app”." && !dialog.confirmButton.isEnabled)

        scene.picker.answers = [loja.folder]
        try #require(await waitUntil {
            if scene.picker.questions.count == 1 { dialog.folder.onClick?() }
            return dialog.confirmButton.isEnabled
        })
        #expect(dialog.name.text == "loja" && scene.canvas.modal === dialog)
        scene.window.layoutIfNeeded()
        scene.click(dialog.emojis.cells[1])
        scene.click(dialog.swatches.cells[3])
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.controller.list.workspaces.count == 2 && scene.controller.document.id != app.id })
        let made = try #require(scene.controller.list.workspace(scene.controller.document.id))
        #expect(made.look == WorkspaceLook(symbol: .emoji("🛒"), accentColor: .sun) && made.name == "loja")
        #expect(scene.canvas.workspaceStrip.openTab?.mark == WorkspaceMark(symbol: .emoji("🛒"), accent: .sun))
    }

    /// As one that stays on the screen while the service stops and comes back.
    @Test func `a menu that is open follows the service, in the sidebar and in the panel`() async throws {
        for inSidebar in [true, false] {
            let app = try project("app"), blog = try project("blog"), service = RestartingService()
            let scene = Scene(projects: [app, blog], connect: service.connect), connection = scene.controller.connection
            await scene.controller.start()
            let list: WorkspaceListHostView
            if inSidebar {
                list = try await openSidebar(scene)
            } else {
                scene.window.switchProject(nil)
                list = try #require(scene.canvas.workspacePanel)
            }
            let opened = try await menu(of: blog.id, in: list, scene)
            let item = try #require(opened.item(withTitle: "Remover da lista"))
            try #require(item.isEnabled && item.toolTip == nil)
            service.isDown = true
            service.crash()
            try #require(await waitUntil { connection.client == nil })
            #expect(!item.isEnabled && item.toolTip == "Espere o serviço do Nexo voltar para remover este projeto.")
            service.isDown = false
            try #require(await waitUntil { connection.client != nil })
            #expect(item.isEnabled && item.toolTip == nil)
        }
    }

    // MARK: The names at the top

    /// The contrast is the one of the pixels, of each part of the icon and of what is behind it.
    @Test(arguments: Theme.allCases, [false, true])
    func `the icon of the open one can be seen over the light behind it, also without transparency`(
        theme: Theme, isOpaque: Bool
    ) async throws {
        typealias M = Metrics.StripSymbol
        let scene = await start([try project("app", .init(symbol: .icon(.box)))])
        let before = DisplayOptions.override
        defer { DisplayOptions.override = before }
        let options = DisplayOptions(reducesTransparency: isOpaque)
        DisplayOptions.override = options
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await settle(scene)
        let tab = try #require(scene.canvas.workspaceStrip.openTab)
        // It also makes the tab paint itself again, with the options of now.
        tab.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(tab)))
        try #require(tab.look == .hovered)
        let face = tab.bounds.insetBy(dx: 0, dy: Metrics.WorkspaceStrip.padding), scale = M.size / DeskIcon.side
        let surface = Surface.of(.activeItem, theme, state: .hovered, options: options)
        let light = try #require(Surface.of(.activeItem, theme).spot).x
        for accent in WorkspaceAccent.allCases.map(Optional.some) + [nil] {
            tab.show("app", mark: WorkspaceMark(symbol: .icon(.box), accent: accent), isOpen: true)
            let image = try scene.screenshot(pixelsPerPoint: 2), color = accent?.markOnLight(theme) ?? Surface.activeItemIcon(theme)
            func pixel(_ point: CGPoint) -> ColorValue {
                let place = scene.canvas.convert(point, from: tab)
                return image.color(Int(place.x * 2), Int(place.y * 2))
            }
            // The first two let the background through.
            for (index, part) in WorkspaceIcon.box.drawing.parts.enumerated() {
                let middle = part.path.boundingBoxOfPath
                let point = CGPoint(x: M.leading + middle.midX * scale, y: tab.bounds.midY - M.size / 2 + middle.midY * scale)
                // As far from the middle of the light, to the other side, where the icon does not get.
                let painted = pixel(point), behind = pixel(CGPoint(x: light * 2 - point.x, y: point.y))
                let ground = try #require(surface.color(at: point, in: face))
                let expected = AlphaColor(color: color, alpha: part.opacity(WorkspaceMark.faintnessOnLight)).over(ground)
                let what = "\(String(describing: accent)), part \(index): \(painted) on \(behind)"
                #expect(painted.isNear(expected) && behind.isNear(ground), "\(what), not \(expected) on \(ground)")
                #expect(Contrast.ratio(painted, behind) >= 3, "\(what)")
            }
            #expect(tab.look == .hovered)
        }
    }

    @Test func `a name at the top has its symbol before it, and one without a symbol stays as it was`() {
        Fonts.register()
        let canvas = CanvasView(theme: .light), strip = canvas.workspaceStrip
        canvas.setFrameSize(Metrics.window)
        var list = ["app", "blog", "casa"].map { Workspace(id: UUID(), folder: "/projects/" + $0) }
        list[1].look.symbol = .emoji("🚀")
        list[2].look.accentColor = .violet
        strip.show(list, open: list[0].id)
        canvas.layoutSubtreeIfNeeded()
        #expect(strip.tabs.map(\.mark) == [
            nil, WorkspaceMark(symbol: .emoji("🚀"), accent: nil), WorkspaceMark(symbol: .icon(.folder), accent: .violet),
        ])
        for (tab, start) in zip(strip.tabs, [16, 41, 41] as [CGFloat]) {
            #expect(tab.width == tab.name.naturalWidth + start + 16 && tab.name.frame.minX == start)
            #expect(tab.accessibilityLabel() == tab.name.text)
        }
    }
}
