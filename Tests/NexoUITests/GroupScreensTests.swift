import AppKit
import NexoCanvas
import NexoProcess
@testable import NexoProtocol
import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Testing

/// The two terminals of the design, and a third one below the second.
private let places = [
    CGRect(x: 52, y: 102, width: 482, height: 405), CGRect(x: 637, y: 147, width: 428, height: 299),
    CGRect(x: 760, y: 540, width: 305, height: 200),
]
/// The free place that is nearest to the middle of the first two.
private let nodeOrigin = CGPoint(x: 554, y: 466)
private let scales: [CGFloat] = [0.42, 0.56, 1, 1.56]

/// Keeps the node at the left of where a panel opens.
private func camera(_ scale: CGFloat) -> Camera {
    Camera(origin: CGPoint(x: 610 - 400 / scale, y: 482 - 390 / scale), scale: scale)
}

/// The window, with these agents in its terminals, and a service of groups that does as the test says.
@MainActor
private struct Team {
    let scene: Scene
    let frames: [TerminalFrameView]
    let groups = FakeGroups(project: Scene.project)
    let wires = FakeWires()

    init(
        _ agents: [Agent?] = [.claudeCode, .claudeCode, .antigravity], _ camera: Camera = Camera(), notes: [CanvasNode] = [],
        home: String = Scene.home
    ) async throws {
        let (scene, frames) = try await openScene(Array(places.prefix(agents.count)), camera, notes: notes, home: home)
        self.scene = scene
        self.frames = frames
        for (index, agent) in agents.enumerated() { if let agent { put(agent, in: index) } }
        try #require(await waitUntil { frames.map(\.state.agent) == agents })
        start(scene)
    }

    func start(_ scene: Scene) {
        scene.controller.environment.wires = { [wires] _ in wires }
        scene.controller.environment.groups = { [groups] _ in groups }
        scene.controller.wires.start()
        scene.controller.groups.start()
    }

    /// The service of the terminals only follows this process, and never talks to it.
    func put(_ agent: Agent?, in index: Int) {
        let run = ProcessRun(pid: pid_t(900_000 + index), seconds: 1, microseconds: 0)
        scene.service.shells[index].putInFront(agent.map { SeenAgent(agent: $0, run: run) })
    }

    var canvas: CanvasView { scene.canvas }
    var node: GroupNodeView? { canvas.groupNodes.first }
    var looks: [GroupDisplay.Look] { canvas.groupNodes.map(\.group.look) }
    var ids: [UUID] { frames.map(\.elementID) }

    @discardableResult
    func make(_ members: [Int] = [0, 1], named name: String = "Filtros") async throws -> GroupNodeView {
        scene.controller.groups.propose(members.map { ids[$0] })
        let model = try #require(scene.groupPanel)
        model.rename(to: name)
        model.onAction(.create)
        try #require(await waitUntil { canvas.groupPanel == nil && looks == [.active] })
        return try #require(node)
    }

    func middle(_ node: GroupNodeView) -> CGPoint { scene.shown(node.frame.midX, node.frame.midY) }

    /// Pulls a wire from the port of this terminal, without releasing.
    func pull(from index: Int, to end: CGPoint) {
        let frame = frames[index].frame
        let port = scene.shown(frame.maxX, frame.minY + min(Metrics.Wire.portOffset, frame.height / 2))
        scene.press(port)
        scene.mouse(.leftMouseDragged, port.x + 20, port.y)
        scene.mouse(.leftMouseDragged, end.x, end.y)
    }

    func question(_ state: AgentQuestion.State, in group: UUID, id: UUID = UUID()) -> GroupQuestion {
        .sample(GroupSpeaker(frames[0].id, .claudeCode), [(GroupSpeaker(frames[1].id, .claudeCode, "feat/login"), state)], in: group, id: id)
    }
}

@MainActor
private extension Scene {
    var groupPanel: GroupPanelModel? { canvas.groupPanel?.model }
    var titles: [String]? { groupPanel?.buttons.map(\.title) }
    var draft: GroupDraft? { if case .new(let draft) = groupPanel?.page { draft } else { nil } }
    var members: GroupMembers? { if case .members(let members) = groupPanel?.page { members } else { nil } }
    var conversation: GroupConversation? { if case .conversation(let conversation) = groupPanel?.page { conversation } else { nil } }
    var savedGroups: [CanvasGroup] { if case .current(let document) = layoutFile.read() { document.groups } else { [] } }
    /// Of the bar of the selection.
    var actions: [String] {
        let bar = canvas.arrange.bar
        return bar.isHidden ? [] : [bar.group, bar.align, bar.distribute, bar.undo].filter { !$0.isHidden }.map(\.label.text)
    }

    func act(_ action: GroupAction) throws { try #require(groupPanel).onAction(action) }

    func shiftClick(_ frameView: TerminalFrameView) {
        let point = header(frameView)
        mouse(.leftMouseDown, point.x, point.y, .shift)
        mouse(.leftMouseUp, point.x, point.y, .shift)
    }

    func editor() throws -> NSTextView {
        window.layoutIfNeeded()
        return try #require(canvas.groupPanel?.nameField?.field.currentEditor() as? NSTextView)
    }

    func item(_ title: String, of menu: String) throws -> NSMenuItem {
        let menus = NexoApp.menu(connectsTerminals: true)
        return try #require(menus.item(withTitle: menu)?.submenu?.item(withTitle: title))
    }

    /// What the menu of the project has of the groups that ended, each time that it opens.
    func conversationItems() throws -> [NSMenuItem] {
        let menu = try #require(NexoApp.menu(connectsTerminals: true).item(withTitle: "Projeto")?.submenu)
        let conversations = ConversationsMenu { [window] in window }
        for _ in 0..<2 { conversations.menuNeedsUpdate(menu) }
        return menu.items.filter { $0.action == #selector(CanvasWindow.openConversation) }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct GroupCanvasTests {
    @Test func `without a service nothing of a group shows, and the ones of the file stay in it`() async throws {
        let (scene, frames) = try await openScene(places, Camera())
        guard case .current(var document) = scene.layoutFile.read() else {
            Issue.record("the layout did not come back")
            return
        }
        let group = CanvasGroup(
            name: "Filtros", members: frames.prefix(2).map { CanvasGroup.Member(terminal: $0.elementID) },
            frame: CGRect(origin: nodeOrigin, size: CGSize(width: 140, height: 32))
        )
        document.groups = [group]
        let again = try await scene.reopen(with: document)
        #expect(again.canvas.groupNodes.isEmpty && again.canvas.groupWires.isEmpty)
        // Shift also takes the terminal that has the keyboard. Start on the empty canvas.
        again.click(at: again.shown(300, 600))
        for id in frames.prefix(2).map(\.id) { again.shiftClick(try #require(again.canvas.frameView(id))) }
        #expect(again.canvas.arrange.selectedTerminals == frames.prefix(2).map(\.elementID))
        #expect(again.actions == ["Alinhar acima"])
        again.click(again.canvas.arrange.bar.align)
        #expect(await waitUntil { again.notice == "Terminais alinhados." })
        #expect(again.savedGroups == [group])
        #expect(NexoApp.menu().item(withTitle: "Editar")?.submenu?.item(withTitle: "Agrupar…") == nil)
    }

    @Test func `the node goes to the nearest free place, with a line to each terminal and nothing else moved`() async throws {
        let team = try await Team(), scene = team.scene, node = try await team.make()
        #expect(node.frame.origin == nodeOrigin && node.frame.size == GroupNodeView.size(name: "Filtros", count: 2))
        #expect(node.frame.height == Metrics.GroupNode.height && team.frames.map(\.frame) == places)
        #expect(node.accessibilityLabel() == "Grupo Filtros, 2 terminais" && node.accessibilityRole() == .button)
        let lines = team.canvas.groupWires
        #expect(lines.map(\.terminal) == Array(team.ids.prefix(2)))
        #expect(lines.compactMap(\.path) == places.prefix(2).map { CanvasGroup.path(from: $0, to: node.frame) })
        // Everybody inside talks to everybody.
        #expect(lines.allSatisfy { $0.style == .init(isBlue: true, isDashed: false) && !$0.isAccessibilityElement() })
        #expect(scene.savedGroups.map(\.name) == ["Filtros"] && scene.savedGroups.map(\.frame) == [node.frame])
        #expect(scene.notice == "Grupo Filtros criado.")
    }

    // MARK: With notes

    @Test func `a lasso around a group and a note takes the note along, and only terminals make a group`() async throws {
        // Where the node would go.
        let note = CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: CGRect(x: 545, y: 456, width: 200, height: 150))
        let team = try await Team([.claudeCode, .claudeCode], notes: [note]), scene = team.scene
        let view = try #require(team.canvas.elementView(note.id))
        func lasso() { scene.dragAndDrop(CGPoint(x: 100, y: 640), by: 980, -540) }
        lasso()
        #expect(Set(team.canvas.arrange.selectedTerminals) == Set(team.ids) && scene.actions.first == "Agrupar…")
        scene.click(team.canvas.arrange.bar.group)
        #expect(scene.draft?.inside.map(\.id) == team.ids)
        try scene.act(.create)
        try #require(await waitUntil { team.looks == [.active] && scene.groupPanel == nil })
        let node = try #require(team.node), before = node.frame
        #expect(!node.frame.intersects(note.frame) && view.frame == note.frame)

        // The node of a group has its own place, and what is in the selection leaves together.
        lasso()
        scene.dragAndDrop(scene.header(team.frames[0]), by: 20, 10)
        // It may have stopped at a line of the grid.
        let x = view.frame.minX - note.frame.minX, y = view.frame.minY - note.frame.minY
        #expect(x > 0 && y > 0 && node.frame == before)
        #expect(team.frames.map(\.frame) == places.prefix(2).map { $0.offsetBy(dx: x, dy: y) })
        guard case .current(let document) = scene.layoutFile.read() else {
            Issue.record("the layout did not come back")
            return
        }
        #expect(document.nodes.map(\.id).contains(note.id) && document.groups.map(\.frame) == [before])
    }

    @Test func `a wire goes over a note, and ends in no note`() async throws {
        let note = CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: CGRect(x: 545, y: 456, width: 200, height: 150))
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode], notes: [note]), scene = team.scene
        let over = scene.shown(note.frame.midX, note.frame.midY)
        team.pull(from: 0, to: over)
        #expect(team.canvas.wiring.overlay.line?.end == over && team.canvas.wiring.overlay.target == nil)
        scene.release(over)
        #expect(team.canvas.wirePanel == nil && scene.groupPanel == nil && !team.canvas.isBusy)

        let end = scene.shown(places[2].midX, places[2].midY)
        team.pull(from: 0, to: over)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        #expect(team.canvas.wiring.overlay.target?.area == team.canvas.shown(places[2]))
        scene.release(end)
        #expect(team.canvas.wirePanel != nil && team.canvas.elementView(note.id)?.frame == note.frame)
    }

    @Test func `closing one of a group leaves what was just written in a file on its way there`() async throws {
        let made = TestFolder.new("project")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        let home = try UserFile.real(made.path), url = URL(filePath: home).appending(path: "a.md")
        defer { try? FileManager.default.removeItem(atPath: home) }
        try Data("text".utf8).write(to: url)
        let note = CanvasNode(
            id: UUID(), kind: MarkdownFrameView.element.kind, frame: CGRect(x: 545, y: 456, width: 200, height: 150),
            file: try #require(FileReference("a.md"))
        )
        let team = try await Team([.claudeCode, .claudeCode], notes: [note], home: home), scene = team.scene
        let file = try #require(team.canvas.elementView(note.id) as? MarkdownFrameView)
        try #require(await waitUntil { file.state.note.text != nil })
        let group = try await team.make().group.id
        file.text.insertText("my ", replacementRange: NSRange(location: 0, length: 0))
        team.frames[1].takeKeyboard()
        scene.controller.closeFocused()
        try #require(await waitUntil { team.canvas.dialog != nil })
        #expect(team.canvas.dialog?.note?.text == "O grupo Filtros será desfeito.")
        scene.click(try #require(team.canvas.dialog).confirmButton)
        try #require(await waitUntil { team.canvas.frameViews.count == 1 })
        team.groups.end(group, hasConversation: false)
        #expect(team.canvas.groupNodes.isEmpty && file.text.string == "my text" && team.canvas.elementView(note.id) === file)
        #expect(await waitUntil { (try? Data(contentsOf: url)) == Data("my text".utf8) && !file.state.note.isEdited })
    }

    @Test(arguments: scales)
    func `a click opens it, and a drag takes it with its lines`(scale: CGFloat) async throws {
        let team = try await Team([.claudeCode, .claudeCode], camera(scale)), scene = team.scene, node = try await team.make()
        let before = node.frame, starts = team.canvas.groupWires.map(\.path?.start), middle = team.middle(node)
        scene.click(at: middle)
        #expect(scene.members?.group == "Filtros" && scene.titles == ["Desfazer grupo", "Ver conversa"])
        scene.esc()
        #expect(scene.groupPanel == nil && node.frame == before)

        let end = scene.drag(middle, by: 40, 30), moved = before.offsetBy(dx: 40, dy: 30)
        #expect(node.frame == moved && team.canvas.isBusy)
        // The node is now under the second terminal. Its line leaves from the bottom.
        #expect(team.canvas.groupWires.map(\.path?.start) == [
            CGPoint(x: places[0].maxX, y: places[0].midY), CGPoint(x: moved.midX, y: places[1].maxY),
        ])
        #expect(team.canvas.groupWires.compactMap(\.path?.end) == team.frames.map { CanvasGroup.path(from: $0.frame, to: moved).end })
        // What the service tells in the middle of it does not take it out of the hand.
        team.groups.onChange?()
        #expect(node.frame == moved && team.canvas.groupNodes == [node])
        scene.esc()
        #expect(node.frame == before && scene.savedGroups.map(\.frame) == [before])
        #expect(team.canvas.groupWires.map(\.path?.start) == starts)
        scene.release(end)
        #expect(node.frame == before && scene.groupPanel == nil && !team.canvas.isBusy)

        scene.dragAndDrop(middle, by: 40, 30)
        #expect(node.frame == moved && scene.savedGroups.map(\.frame) == [moved] && scene.groupPanel == nil)
        // The node shows it, and only VoiceOver tells.
        #expect(scene.announcements.last == "Grupo movido." && scene.notice?.contains("movido") != true)
        scene.shortcut("Desfazer")
        #expect(node.frame == before && scene.savedGroups.map(\.frame) == [before])
        scene.shortcut("Refazer")
        #expect(node.frame == moved && team.frames.map(\.frame) == Array(places.prefix(2)))
    }

    @Test func `the frames go under it, and it goes away with the canvas under an enlarged terminal`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), node = try await team.make(), canvas = team.canvas
        canvas.place([team.ids[1]: CGRect(x: 500, y: 400, width: 428, height: 299)])
        #expect(canvas.groupNode(at: team.middle(node)) === node)
        canvas.show(enlarged: team.ids[0])
        #expect(node.isHiddenOrHasHiddenAncestor && canvas.groupNode(at: team.middle(node)) == nil)
        canvas.show(enlarged: nil)
        #expect(!node.isHiddenOrHasHiddenAncestor)
        canvas.clear()
        #expect(canvas.groupNodes.isEmpty && canvas.groupWires.isEmpty)
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `to fit everything counts the node too`(size: CGSize) async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make()
        scene.window.setContentSize(size)
        let far = node.frame.offsetBy(dx: -900, dy: 600)
        let move = try #require(team.canvas.grouping.onMove)
        move(node.group.id, far)
        #expect(node.frame == far)
        scene.window.fitAll(nil)
        #expect(await waitUntil { team.canvas.bounds.contains(team.canvas.shown(node.frame)) })
        #expect(team.frames.allSatisfy { team.canvas.bounds.contains(scene.shownFrame($0)) })
    }

    @Test(arguments: [Theme.light, .dark])
    func `blue while it carries something, and grey in a pause or without permission`(theme: Theme) async throws {
        let team = try await Team(), scene = team.scene, node = try await team.make(), id = node.group.id
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let tokens = Tokens.of(theme)
        /// Beside the text, and above it.
        func colors() throws -> [ColorValue] {
            let image = try scene.screenshot(pixelsPerPoint: 2), area = node.frame
            return [image.color(Int(area.minX * 2) + 14, Int(area.midY * 2)), image.color(Int(area.midX * 2), Int(area.minY * 2) + 6)]
        }
        func isClose(_ colors: [ColorValue], _ background: ColorValue) -> Bool { colors.allSatisfy { $0.isClose(background) } }
        let width = node.frame.width
        #expect(isClose(try colors(), tokens.wire))
        team.groups.change(id) { $0.isPaused = true }
        #expect(isClose(try colors(), tokens.wirePaused) && node.group.suffix == " · Em pausa" && node.frame.width == width)
        #expect(team.canvas.groupWires.allSatisfy { $0.style == .init(isBlue: false, isDashed: false) })
        #expect(node.accessibilityLabel() == "Grupo Filtros, 2 terminais, em pausa")
        team.groups.ledger = GroupLedger()
        #expect(isClose(try colors(), tokens.wirePaused) && team.looks == [.inactive] && node.group.suffix == " · 2")
        #expect(team.canvas.groupWires.allSatisfy { $0.style == .init(isBlue: false, isDashed: true) })
    }

    @Test func `a long name ends in three dots in the node, and VoiceOver reads all of it`() async throws {
        let name = String(repeating: "Filtros da vitrine ", count: 4) + "x"
        let team = try await Team([.claudeCode, .claudeCode]), node = try await team.make(named: name)
        let widest = Metrics.GroupNode.nameWidth + Metrics.GroupNode.padding * 2
        #expect(node.frame.width > widest && node.frame.width < widest + 100)
        #expect(node.accessibilityLabel() == "Grupo \(name), 2 terminais")
    }

    // MARK: A wire to the node

    @Test func `a wire pulled to the node asks how, and who only asks is connected from outside`() async throws {
        let team = try await Team(), scene = team.scene, node = try await team.make(), canvas = team.canvas, end = team.middle(node)
        team.pull(from: 2, to: end)
        #expect(canvas.wiring.overlay.target?.area == canvas.shown(node.frame) && canvas.wiring.overlay.line?.isJoined == true)
        scene.release(end)
        #expect(scene.groupPanel?.page.title == "Ligar a Filtros" && scene.titles == ["Cancelar", "Ligar"])
        // The line is there while they decide, and carries nothing.
        #expect(canvas.groupWires.last?.style == .init(isBlue: true, isDashed: true) && canvas.groupWires.count == 3)
        scene.esc()
        #expect(canvas.groupWires.count == 2 && team.groups.joined.isEmpty)

        team.pull(from: 2, to: end)
        scene.release(end)
        try scene.act(.join(isOutside: true))
        try #require(await waitUntil { canvas.groupPanel == nil && canvas.groupWires.last?.style.sign == .arrow })
        #expect(team.groups.joined == [GroupMember(terminal: team.frames[2].id, agent: .antigravity, isOutside: true)])
        #expect(node.accessibilityLabel() == "Grupo Filtros, 2 terminais")
        let line = try #require(canvas.groupWires.last), middle = try #require(line.path).middle
        #expect(line.isAccessibilityElement() && line.accessibilityLabel() == "Antigravity para o grupo Filtros")
        scene.click(at: scene.shown(middle.x, middle.y))
        #expect(scene.conversation?.kind == .outside(name: "Antigravity") && scene.titles == ["Desconectar"])
        try scene.act(.disconnect)
        #expect(await waitUntil { scene.notice == "Antigravity saiu de Filtros." })
        #expect(canvas.groupWires.count == 2 && scene.groupPanel == nil)
    }

    @Test func `the lines from inside take no press, and one more agent may come inside`() async throws {
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode]), scene = team.scene, node = try await team.make()
        let middle = try #require(team.canvas.groupWires.first?.path).middle
        scene.click(at: scene.shown(middle.x, middle.y))
        #expect(scene.groupPanel == nil)
        team.pull(from: 2, to: team.middle(node))
        scene.release(team.middle(node))
        #expect(scene.titles == ["Cancelar", "Só ligar", "Entrar no grupo"])
        try scene.act(.join(isOutside: false))
        #expect(await waitUntil { scene.groupPanel == nil && node.group.count == 3 })
        #expect(scene.savedGroups.first?.inside == team.ids)
        // From one that is already there, it opens the group.
        team.pull(from: 2, to: team.middle(node))
        scene.release(team.middle(node))
        #expect(scene.members?.inside.count == 3)
    }

    @Test func `the keyboard and VoiceOver get to the group as to a terminal`() async throws {
        let team = try await Team(), scene = team.scene, node = try await team.make()
        team.frames[2].takeKeyboard()
        try #require(team.frames[2].isFocused)
        let names = try #require(team.frames[2].accessibilityCustomActions()).map(\.name)
        #expect(names.contains("Ligar ao grupo Filtros"))
        let item = try scene.item("Conectar a outro terminal…", of: "Terminal")
        #expect(scene.window.validateMenuItem(item))
        _ = scene.window.tryToPerform(try #require(item.action), with: item)
        for _ in 0..<3 where scene.announcements.last != "Grupo Filtros, 2 terminais" { scene.key("\t", code: 48) }
        #expect(scene.announcements.last == "Grupo Filtros, 2 terminais")
        #expect(team.canvas.wiring.overlay.target?.area == team.canvas.shown(node.frame))
        scene.key("\r", code: 36)
        #expect(scene.groupPanel?.page.title == "Ligar a Filtros")
    }

    // MARK: Keys

    @Test func `Tab gets to the node, the arrows move it, and Return opens it`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make()
        let before = node.frame, arrow: NSEvent.ModifierFlags = [.function, .numericPad]
        scene.window.makeFirstResponder(team.canvas)
        for _ in 0..<4 where !node.hasRing { scene.key("\t", code: 48) }
        #expect(node.hasRing && team.canvas.focusedGroup == node.group.id && team.frames.allSatisfy { !$0.isSelected && !$0.isFocused })
        #expect(scene.announcements.last == "Grupo Filtros, 2 terminais")
        scene.key(Direction.right.key, arrow)
        #expect(node.frame == before.offsetBy(dx: 10, dy: 0))
        scene.key(Direction.down.key, arrow.union(.shift))
        #expect(node.frame == before.offsetBy(dx: 10, dy: 50) && scene.savedGroups.map(\.frame) == [node.frame])
        // Those in a row are one step.
        scene.shortcut("Desfazer")
        #expect(node.frame == before && team.frames.map(\.frame) == Array(places.prefix(2)))
        scene.key("\r", code: 36)
        #expect(scene.members?.group == "Filtros")
        scene.esc()
        scene.key("\t", code: 48)
        #expect(!node.hasRing && team.frames.contains(where: \.isSelected))
        // A terminal with the keyboard gets the arrows again.
        scene.window.makeFirstResponder(team.canvas)
        team.canvas.focusedGroup = node.group.id
        team.frames[0].takeKeyboard()
        #expect(!node.hasRing)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct GroupPanelTests {
    // MARK: New group

    @Test func `two selected terminals become a group, by the bar and the card`() async throws {
        let team = try await Team(), scene = team.scene, item = try scene.item("Agrupar…", of: "Editar")
        scene.click(at: scene.shown(300, 600))
        scene.shiftClick(team.frames[1])
        #expect(team.canvas.arrange.selectedTerminals == [team.ids[1]])
        #expect(!scene.window.validateMenuItem(item))
        scene.shiftClick(team.frames[0])
        #expect(team.canvas.arrange.selectedTerminals == Array(team.ids.prefix(2)))
        #expect(scene.actions == ["Agrupar…", "Alinhar acima"] && scene.window.validateMenuItem(item))
        scene.click(team.canvas.arrange.bar.group)
        #expect(scene.groupPanel?.page.title == "Agrupar terminais" && scene.titles == ["Cancelar", "Agrupar"])
        // From left to right, whatever the order they were selected in.
        #expect(scene.draft?.inside.map(\.id) == Array(team.ids.prefix(2)) && scene.draft?.name == "Grupo 1")
        #expect(scene.draft?.introduction == "Os dois Claude Code perguntam e respondem entre si.")
        // Nothing is made, nor allowed, before they say so: also by a Return that was for something else.
        scene.key("\r", code: 36)
        #expect(team.groups.formed.isEmpty && team.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty)

        scene.key("\t", code: 48)
        let editor = try scene.editor()
        #expect(team.canvas.groupPanel?.isEditingText == true && scene.groupPanel?.focus == .name)
        editor.selectAll(nil)
        editor.insertText("Filtros", replacementRange: editor.selectedRange())
        #expect(scene.draft?.name == "Filtros")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(scene.groupPanel?.isFocused(.create) == true && team.canvas.groupPanel?.isEditingText == false)
        #expect(team.groups.formed.isEmpty)
        scene.key("\r", code: 36)
        try #require(await waitUntil { team.looks == [.active] })
        let formed = try #require(team.groups.formed.first)
        #expect(formed.name == "Filtros" && formed.members == team.frames.prefix(2).map { GroupMember(terminal: $0.id, agent: .claudeCode) })
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `what is typed in the name stays in it, and Esc leaves nothing behind`() async throws {
        let team = try await Team(), scene = team.scene
        scene.shiftClick(team.frames[0])
        scene.shiftClick(team.frames[1])
        let item = try scene.item("Agrupar…", of: "Editar"), shown = team.frames.map(\.frame)
        _ = scene.window.tryToPerform(try #require(item.action), with: item)
        scene.window.layoutIfNeeded()
        let field = try #require(team.canvas.groupPanel?.nameField)
        scene.click(field)
        let editor = try scene.editor()
        editor.selectAll(nil)
        scene.clipboard.text = nil
        // As a view gets it before the menu, whose ⌘Z is of the layout.
        for key in ["x", "z"] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: scene.window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            #expect(team.canvas.groupPanel?.performKeyEquivalent(with: event) == true)
        }
        #expect(scene.clipboard.text == "Grupo 1" && team.frames.map(\.frame) == shown)
        scene.esc()
        #expect(scene.groupPanel == nil && team.canvas.groupNodes.isEmpty && team.groups.formed.isEmpty && scene.savedGroups.isEmpty)
    }

    @Test func `who leaves before the answer ends without the group, and a refusal stays in the card`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, groups = team.groups
        groups.holdsAnswers = true
        scene.controller.groups.propose(team.ids)
        try scene.act(.create)
        try #require(await waitUntil { groups.isHolding })
        #expect(scene.draft?.isSending == true && scene.groupPanel?.focusOrder == [.close])
        scene.esc()
        groups.release()
        #expect(await waitUntil { groups.dissolved == groups.formed.map(\.id) && groups.ledger.active.isEmpty })
        #expect(team.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty)

        scene.controller.groups.propose(team.ids)
        groups.refusal = .refused(.terminal(team.frames[1].id, .agentChanged))
        try scene.act(.create)
        #expect(await waitUntil { scene.draft?.error == GroupText.agentChanged && scene.draft?.isSending == false })
        #expect(scene.announced.last?.priority == .high)
        groups.refusal = .failed
        try scene.act(.create)
        #expect(await waitUntil { scene.notice == "Não foi possível agrupar os terminais. Tente de novo." })
        #expect(scene.draft?.canCreate == true && team.canvas.groupNodes.isEmpty)
    }

    @Test func `with a single one that is asked there is no group to make`() async throws {
        let team = try await Team(), scene = team.scene
        scene.controller.groups.propose([team.ids[0], team.ids[2]])
        #expect(scene.draft?.obstacle == "Um grupo precisa de dois agentes que recebam perguntas. O Antigravity não recebe.")
        #expect(scene.titles == ["Cancelar"])
        scene.esc()
        try await team.make()
        scene.controller.groups.propose([team.ids[0], team.ids[1]])
        #expect(scene.draft?.obstacle?.hasSuffix("já está em Filtros. Tire-o de lá antes.") == true && scene.titles == ["Cancelar"])
    }

    // MARK: Terminals

    @Test func `another agent takes part only after the person confirms it, in its row`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make(), id = node.group.id
        scene.click(at: team.middle(node))
        team.put(nil, in: 1)
        try #require(await waitUntil { team.frames[1].state.agent == nil })
        team.groups.put(nil, in: team.frames[1].id, of: id)
        #expect(scene.members?.inside.last?.note == "Sem agente. Quando um abrir, confirme aqui.")
        #expect(team.canvas.groupWires.map(\.style.isDashed) == [false, true] && node.group.count == 2)
        team.put(.claudeCode, in: 1)
        try #require(await waitUntil { team.frames[1].state.agent == .claudeCode })
        team.groups.put(.claudeCode, in: team.frames[1].id, of: id)
        #expect(scene.members?.inside.map(\.needsConfirmation) == [false, true] && scene.members?.showsCompany == true)
        #expect(scene.groupPanel?.focusOrder.contains(.confirm(team.ids[1])) == true)
        try scene.act(.confirm(team.ids[1]))
        #expect(await waitUntil { scene.members?.isSending == false && scene.members?.inside.last?.needsConfirmation == false })
        #expect(team.groups.joined == [GroupMember(terminal: team.frames[1].id, agent: .claudeCode)])
        #expect(team.canvas.groupWires.allSatisfy { !$0.style.isDashed })
    }

    @Test func `who is taken out may come back, and the last but one asks first`() async throws {
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode]), scene = team.scene
        let node = try await team.make([0, 1, 2]), id = node.group.id
        scene.controller.groups.open(id)
        try scene.act(.remove(team.ids[2]))
        #expect(await waitUntil { scene.notice == "Claude Code, de ~, saiu de Filtros." })
        #expect(team.canvas.dialog == nil && node.group.count == 2 && scene.groupPanel == nil)
        scene.click(try #require(team.canvas.notice?.button))
        #expect(await waitUntil { node.group.count == 3 })

        scene.controller.groups.open(id)
        try scene.act(.remove(team.ids[2]))
        try #require(await waitUntil { node.group.count == 2 && scene.groupPanel == nil })
        scene.controller.groups.open(id)
        try scene.act(.remove(team.ids[1]))
        let dialog = try #require(team.canvas.dialog)
        #expect(dialog.title.text == "Desfazer o grupo Filtros?" && dialog.titles == ["Voltar", "Desfazer grupo"])
        #expect(team.groups.left.count == 2)
        scene.click(dialog.cancelButton)
        #expect(scene.members?.group == "Filtros" && team.canvas.groupNodes.count == 1)
        try scene.act(.dissolve)
        scene.click(try #require(team.canvas.dialog).confirmButton)
        #expect(await waitUntil { team.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty })
        #expect(team.groups.dissolved == [id] && team.canvas.frameViews.count == 3)
    }

    /// To undo brings back what was there, and allows nobody else.
    @Test func `another agent does not come back to the group before the person confirms it`() async throws {
        let team = try await Team(), scene = team.scene
        let id = try await team.make([0, 1, 2]).group.id, terminal = team.frames[2].id
        let press = try #require(team.canvas.onGroupLineClick)
        func takeOut() async throws {
            press(terminal.value, id)
            try scene.act(.disconnect)
            try #require(await waitUntil { scene.notice?.hasSuffix(" saiu de Filtros.") == true })
        }
        func put(_ agent: Agent?) async throws {
            team.put(agent, in: 2)
            try #require(await waitUntil { team.frames[2].state.agent == agent })
        }
        func undo() throws { scene.click(try #require(team.canvas.notice?.button)) }

        // The person had not confirmed the new agent on the outside line.
        try await put(.claudeCode)
        team.groups.put(.claudeCode, in: terminal, of: id)
        try await takeOut()
        try undo()
        #expect(scene.groupPanel?.page.title == "Ligar a Filtros" && team.groups.joined.isEmpty)
        try scene.act(.join(isOutside: true))
        #expect(await waitUntil { scene.savedGroups.first?.outside == [terminal.value] && scene.groupPanel == nil })
        #expect(team.groups.joined == [GroupMember(terminal: terminal, agent: .claudeCode, isOutside: true)])

        // It changed between the two clicks.
        try await takeOut()
        try await put(.antigravity)
        try undo()
        #expect(scene.groupPanel?.page.title == "Ligar a Filtros" && team.groups.joined.count == 1)
        #expect(scene.titles == ["Cancelar", "Ligar"])
        scene.esc()
        #expect(team.node?.group.count == 2 && scene.savedGroups.first?.outside.isEmpty == true && team.groups.joined.count == 1)
    }

    @Test func `one that closed and opened again was not confirmed, from outside too`() async throws {
        let team = try await Team(), scene = team.scene, id = try await team.make([0, 1, 2]).group.id
        let press = try #require(team.canvas.onGroupLineClick)
        press(team.ids[2], id)
        try scene.act(.disconnect)
        try #require(await waitUntil { scene.notice == "Antigravity saiu de Filtros." })
        for agent in [nil, .antigravity] as [Agent?] {
            team.put(agent, in: 2)
            try #require(await waitUntil { team.frames[2].state.agent == agent })
        }
        scene.click(try #require(team.canvas.notice?.button))
        #expect(scene.titles == ["Cancelar", "Ligar"] && team.groups.joined.isEmpty)
    }

    @Test func `a group that waits for the person stays when the service was late, and says that it is over`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, id = try await team.make().group.id
        let live = try #require(team.groups.ledger.active[id]).live
        team.groups.ledger = GroupLedger()
        scene.controller.groups.open(id)
        team.groups.refusal = .failed
        try scene.act(.confirmAll)
        #expect(await waitUntil { scene.notice == "Não foi possível mudar o grupo. Tente de novo." })
        // It was made after all, and undone because nobody waited for it.
        team.groups.ledger.apply(live)
        team.groups.end(id, as: .dissolved, hasConversation: false)
        #expect(team.looks == [.inactive] && scene.savedGroups.map(\.id) == [id])
        scene.esc()
        scene.service.shells[1].exit()
        #expect(await waitUntil { scene.notice == "O grupo Filtros foi desfeito." })
        #expect(team.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty)
    }

    @Test func `one inside that now only asks stays inside when the person confirms the group`() async throws {
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode]), scene = team.scene
        let id = try await team.make([0, 1, 2]).group.id
        team.put(.antigravity, in: 2)
        try #require(await waitUntil { team.frames[2].state.agent == .antigravity })
        team.groups.ledger = GroupLedger()
        scene.controller.groups.open(id)
        #expect(scene.members?.inside.last?.note == "Só pergunta por enquanto. O Antigravity não recebe.")
        try scene.act(.confirmAll)
        #expect(await waitUntil { team.looks == [.active] })
        #expect(team.groups.formed.last?.members.map(\.isOutside) == [false, false, false])
        #expect(scene.savedGroups.first?.inside.count == 3 && scene.savedGroups.first?.outside.isEmpty == true)
    }

    @Test func `one inside that only asks leaves for good, and the notice offers nothing`() async throws {
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode]), scene = team.scene
        let id = try await team.make([0, 1, 2]).group.id
        team.put(.antigravity, in: 2)
        try #require(await waitUntil { team.frames[2].state.agent == .antigravity })
        scene.controller.groups.open(id)
        try scene.act(.remove(team.ids[2]))
        try #require(await waitUntil { scene.savedGroups.first?.inside.count == 2 && scene.notice?.hasSuffix("saiu de Filtros.") == true })
        #expect(team.canvas.notice != nil && team.canvas.notice?.button == nil)
    }

    @Test func `after opening again the group waits for the person, who confirms all of it at once`() async throws {
        let team = try await Team([.claudeCode, .claudeCode])
        let id = try await team.make().group.id, frame = team.node?.frame
        // The service forgot what the person had allowed.
        team.groups.ledger = GroupLedger()
        let scene = await team.scene.reopen()
        try #require(await waitUntil { scene.canvas.frameViews.compactMap(\.state.agent).count == 2 })
        team.start(scene)
        let node = try #require(scene.canvas.groupNodes.first)
        #expect(node.group.look == .inactive && node.frame == frame && node.group.id == id)
        #expect(node.accessibilityLabel() == "Grupo Filtros, 2 terminais, sem permissão")
        scene.click(at: scene.shown(node.frame.midX, node.frame.midY))
        #expect(scene.members?.status == "O grupo foi interrompido. Confirme de novo." && scene.members?.showsCompany == true)
        #expect(scene.titles == ["Desfazer grupo", "Confirmar"] && scene.members?.inside.allSatisfy { $0.note == nil } == true)
        try scene.act(.confirmAll)
        #expect(await waitUntil { node.group.look == .active && scene.groupPanel == nil })
        #expect(team.groups.formed.map(\.id) == [id, id] && scene.savedGroups.map(\.id) == [id])
    }

    @Test func `who is outside of a group without permission has a panel of its own, to take its wire away`() async throws {
        let team = try await Team(), scene = team.scene, id = try await team.make([0, 1, 2]).group.id
        let press = try #require(team.canvas.onGroupLineClick)
        press(team.ids[2], id)
        #expect(scene.groupPanel?.page.title == "Conversa" && scene.titles == ["Desconectar"])
        // The service forgot what the person had allowed.
        team.groups.ledger = GroupLedger()
        #expect(scene.groupPanel?.page.title == "Ligar a Filtros" && scene.titles == ["Remover cabo", "Ver terminais"])
        #expect(scene.conversation?.kind == .cutOff(name: "Antigravity", canConfirm: true))
        #expect(scene.conversation?.interruption == "O grupo foi interrompido. Confirme de novo.")
        try scene.act(.showTerminals)
        #expect(scene.members?.access == .inactive(canConfirm: true))
        press(team.ids[2], id)
        try scene.act(.disconnect)
        #expect(scene.groupPanel == nil && scene.savedGroups.map { $0.outside } == [[]] && team.groups.left.isEmpty)
        #expect(scene.notice == "Antigravity saiu de Filtros.")
        scene.click(try #require(team.canvas.notice?.button))
        #expect(scene.savedGroups.map { $0.outside } == [[team.ids[2]]])
    }

    // MARK: Pause and conversation

    @Test func `a pause tells the person once, and goes on from the notice or from the panel`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make(), id = node.group.id
        let paused = "10 mensagens sem você. Filtros está em pausa."
        team.groups.change(id) { $0.isPaused = true }
        #expect(scene.notice == paused && team.looks == [.paused])
        team.groups.onChange?()
        #expect(scene.announcements.count { $0 == paused } == 1)
        scene.click(at: team.middle(node))
        #expect(scene.notice == nil && scene.titles == ["Desfazer grupo", "Ver conversa", "Continuar"])
        try scene.act(.showConversation)
        #expect(scene.conversation?.isPaused == true && scene.titles == ["Ver terminais", "Continuar"])
        scene.esc()
        #expect(scene.notice == paused)
        scene.click(try #require(team.canvas.notice?.button))
        #expect(await waitUntil { team.looks == [.active] && scene.notice != paused })
        #expect(team.groups.resumed == [id])
    }

    @Test func `the conversation goes along with the questions, and one that waits can be cancelled`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make()
        let id = node.group.id, question = UUID()
        scene.controller.groups.open(id)
        try scene.act(.showConversation)
        #expect(scene.groupPanel?.page.title == "Conversa de Filtros" && scene.conversation?.messages.isEmpty == true)
        team.groups.ledger.apply(team.question(.waiting(.busy), in: id, id: question))
        #expect(scene.groupPanel?.focusOrder == [.cancel(question), .showTerminals, .close])
        try scene.act(.cancel(question))
        #expect(await waitUntil { scene.announcements.last == "Pergunta cancelada." })
        #expect(team.groups.cancelled == [question])
        team.groups.ledger.apply(team.question(.answered("Não.", at: AgentQuestion.at(14, 38), isLate: false), in: id, id: question))
        #expect(scene.conversation?.messages.map(\.text) == ["Alguém mexeu na troca de loja?", "Não."])
        #expect(scene.groupPanel?.focusOrder == [.showTerminals, .close])
        // With something said, to undo asks first.
        try scene.act(.showTerminals)
        try scene.act(.dissolve)
        let dialog = try #require(team.canvas.dialog)
        #expect(dialog.title.text == "Desfazer o grupo Filtros?")
        #expect(dialog.paragraphs.map { $0.label.text } == ["As mensagens na fila são canceladas, e a conversa do grupo é apagada."])
    }

    @Test func `a conversation opens at its end, and stays there as it grows, below why it is paused`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make(), id = node.group.id
        func fill(_ range: ClosedRange<Int>) {
            for number in range {
                var question = team.question(.answered("Não.", at: AgentQuestion.at(14, 38), isLate: false), in: id)
                question.text = String(repeating: "Alguém mexeu nos filtros da vitrine? ", count: number % 3 + 1)
                team.groups.ledger.apply(question)
            }
        }
        func list(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap { list(in: $0) }.first
        }
        var height: CGFloat { team.canvas.groupPanel.flatMap { list(in: $0) }?.documentView?.frame.height ?? 0 }
        // Some rows only say how tall they are after they show, and so once is not enough.
        func isAtEnd() async -> Bool {
            var times = 0
            return await waitUntil {
                scene.window.layoutIfNeeded()
                let shown = team.canvas.groupPanel.flatMap { list(in: $0) }?.documentVisibleRect
                times = shown.map { $0.height > 0 && $0.maxY >= height - 1 } == true ? times + 1 : 0
                return times == 5
            }
        }
        fill(1...12)
        team.groups.change(id) { $0.isPaused = true }
        let tokens = Tokens.of(.light)
        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            scene.controller.groups.open(id)
            try scene.act(.showConversation)
            #expect(await isAtEnd(), "\(size)")
            let before = height
            fill(1...1)
            #expect(await isAtEnd() && height > before + 1, "\(size)")
            // The first line of the reason, and the divider that the messages go by.
            let panel = try #require(team.canvas.groupPanel).frame
            let look = Metrics.WirePanel.of(windowHeight: size.height), group = Metrics.GroupPanel.of(look)
            let reason = Int(look.modal.header + group.top), divider = reason + Int(look.titleAdvance + look.optionNoteAdvance)
            #expect(await waitUntil {
                guard let shot = try? scene.screenshot() else { return false }
                func color(_ x: Int, _ y: Int) -> ColorValue { shot.color(Int(panel.minX) + x, Int(panel.minY) + y) }
                return [30, 200, 400].allSatisfy { color($0, divider).isClose(tokens.dialogBorder) }
                    && (reason..<reason + 18).contains { y in (26..<404).contains { color($0, y).isClose(tokens.warning) } }
            }, "\(size)")
            scene.esc()
        }
    }

    @Test func `closing the last but one tells of the group, and its conversation stays until it is erased`() async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, node = try await team.make(), id = node.group.id
        team.groups.ledger.apply(team.question(.delivered, in: id))
        #expect(try scene.conversationItems().isEmpty)
        team.frames[1].takeKeyboard()
        try #require(team.frames[1].isFocused)
        scene.controller.closeFocused()
        try #require(await waitUntil { team.canvas.dialog != nil })
        #expect(team.canvas.dialog?.note?.text == "O grupo Filtros será desfeito.")
        scene.click(try #require(team.canvas.dialog).confirmButton)
        try #require(await waitUntil { team.canvas.frameViews.count == 1 })
        team.groups.end(id, hasConversation: true)
        #expect(team.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty)
        let ended = "Filtros foi desfeito. A conversa ainda está guardada."
        #expect(scene.notice == ended && team.canvas.notice?.button?.label.text == "Ver conversa")
        let items = try scene.conversationItems()
        #expect(items.map(\.title) == ["Conversa de Filtros"] && scene.window.validateMenuItem(items[0]))
        scene.click(try #require(team.canvas.notice?.button))
        #expect(scene.conversation?.messages.count == 1 && scene.titles == ["Apagar conversa"])
        scene.esc()
        // From then on it is only in the menu.
        #expect(scene.notice != ended && scene.groupPanel == nil)
        _ = scene.window.tryToPerform(try #require(items[0].action), with: items[0])
        #expect(scene.groupPanel?.page.title == "Conversa de Filtros")
        try scene.act(.erase)
        #expect(team.canvas.dialog?.title.text == "Apagar a conversa de Filtros?")
        scene.click(try #require(team.canvas.dialog).cancelButton)
        #expect(scene.conversation != nil && team.groups.erased.isEmpty)
        try scene.act(.erase)
        scene.click(try #require(team.canvas.dialog).confirmButton)
        #expect(await waitUntil { team.groups.erased == [id] && scene.groupPanel == nil })
        #expect(try scene.conversationItems().isEmpty)
    }

    /// Only the conversation of the wire is gone.
    @Test(arguments: [true, false])
    func `closing one with a wire and a group tells of the two`(withTalk: Bool) async throws {
        let team = try await Team([.claudeCode, .claudeCode]), scene = team.scene, id = try await team.make().group.id
        if withTalk { team.groups.ledger.apply(team.question(.delivered, in: id)) }
        let wire = Wire(
            id: UUID(), first: WireEnd(terminal: team.frames[0].id, agent: .claudeCode),
            second: WireEnd(terminal: team.frames[1].id, agent: .claudeCode), firstAsks: true, secondAsks: false
        )
        team.wires.states[wire.id] = WireState(wire: wire, questions: [.sample(team.frames[0].id, .delivered)])
        team.wires.onChange?()
        team.frames[1].takeKeyboard()
        scene.controller.closeFocused()
        try #require(await waitUntil { team.canvas.dialog != nil })
        let note = try #require(team.canvas.dialog?.note?.text)
        #expect(note.hasPrefix("O cabo com o ") && note.hasSuffix(
            " é apagada. O grupo Filtros será desfeito." + (withTalk ? " A conversa dele fica guardada." : "")
        ))
        scene.esc()
        try #require(await waitUntil { team.canvas.dialog == nil })
        // With nothing said in the wire, there is nothing to tell apart.
        team.wires.states[wire.id] = WireState(wire: wire)
        team.wires.onChange?()
        team.frames[1].takeKeyboard()
        scene.controller.closeFocused()
        try #require(await waitUntil { team.canvas.dialog != nil })
        #expect(team.canvas.dialog?.note?.text == "O grupo Filtros será desfeito.")
        scene.esc()
    }

    @Test func `with three inside, closing one says nothing of the group`() async throws {
        let team = try await Team([.claudeCode, .claudeCode, .claudeCode]), scene = team.scene
        try await team.make([0, 1, 2])
        team.frames[1].takeKeyboard()
        scene.controller.closeFocused()
        try #require(await waitUntil { team.canvas.dialog != nil })
        #expect(team.canvas.dialog?.lines.contains { $0.text.contains("Filtros") } == false)
        scene.esc()
        #expect(team.canvas.groupNodes.count == 1)
    }

    // MARK: Size and theme

    @Test(arguments: [Theme.light, .dark])
    func `each page takes the same room in the smallest window, and no notice cuts it`(theme: Theme) async throws {
        let team = try await Team(), scene = team.scene
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        func check(_ page: String) throws {
            let panel = try #require(team.canvas.groupPanel)
            scene.window.layoutIfNeeded()
            #expect(panel.frame == CGRect(x: 190, y: 62, width: 430, height: 352) && panel.model.theme == theme, "\(page)")
        }
        scene.controller.groups.propose(team.ids)
        try check("new")
        let field = try #require(team.canvas.groupPanel?.nameField)
        #expect(field.frame.height == Metrics.GroupPanel.compact.fieldHeight && team.canvas.bounds.contains(team.canvas.convert(field.bounds, from: field)))
        try scene.act(.create)
        try #require(await waitUntil { team.looks == [.active] && scene.groupPanel == nil })
        let id = try #require(team.node).group.id
        #expect(scene.notice == "Grupo Grupo 1 criado. Antigravity ficou ligado de fora.")
        scene.controller.groups.open(id)
        #expect(scene.notice == nil)
        try check("members")
        team.groups.change(id) { $0.isPaused = true }
        try check("paused")
        team.groups.ledger.apply(team.question(.unanswered(.timedOut), in: id))
        try scene.act(.showConversation)
        try check("conversation")
        team.groups.ledger = GroupLedger()
        scene.controller.groups.open(id)
        try check("inactive")
    }

    @Test func `the group panel keeps its width and measures in step across window heights`() async throws {
        let team = try await Team(), scene = team.scene
        for (height, look) in [
            (599, Metrics.WirePanel.compact), (600, .regular), (627, .regular), (628, .regular),
        ] as [(CGFloat, Metrics.WirePanel)] {
            scene.window.setContentSize(CGSize(width: 900, height: height))
            scene.controller.groups.propose(team.ids)
            scene.window.layoutIfNeeded()
            let panel = try #require(team.canvas.groupPanel)
            let field = try #require(panel.nameField)
            #expect(panel.frame.width == look.width && panel.model.look == look, "\(height)")
            #expect(field.frame.height == Metrics.GroupPanel.of(look).fieldHeight, "\(height)")
            scene.esc()
        }
    }

    @Test func `the bar of the selection fits the smallest window with one more button`() throws {
        let scene = Scene(), bar = scene.canvas.arrange.bar
        scene.window.setContentSize(Metrics.minWindow)
        bar.show(count: 100, canUndo: true, canGroup: true)
        bar.place(in: scene.canvas.desk)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.desk.contains(bar.frame))
        for button in [bar.group, bar.align, bar.distribute, bar.undo] {
            #expect(bar.bounds.contains(button.frame) && button.label.frame.width >= button.label.naturalWidth)
        }
    }
}
