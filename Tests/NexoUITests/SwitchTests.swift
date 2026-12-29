import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Testing

/// Stands between the window and the service. Counts the text that reaches the window, and may keep the answers to `open`
/// while everything else goes on, or everything, as when the window is late. What it says of a folder always goes through:
/// without it there is no switch.
private actor Relay {
    private(set) var texts: [TerminalID: Int] = [:]
    /// What came from the window: how many times something was typed, and the list was asked for.
    private(set) var inputs = 0, lists = 0
    private var holdsOpen = false
    private var holdsAll = false
    private var asked: Set<Int> = []
    private var askedOfFolders: Set<Int> = []
    private var held: [Frame] = []
    private var near: Channel?
    var isHolding: Bool { !held.isEmpty }

    func hold() { holdsOpen = true }
    func holdAll() { holdsAll = true }
    func isHolding(_ kind: Frame.Kind) -> Bool { held.contains { $0.kind == kind } }

    func snapshots(of id: TerminalID) -> Int { held.count { $0.kind == .snapshot && $0.terminal?.id == id } }

    /// Whether the news that this is the folder of a terminal is here.
    func isHolding(folder: String) -> Bool {
        held.contains { frame in
            guard frame.kind == .control, case .changed(let state)? = try? Message.readEvent(frame.body) else { return false }
            return state.folder == folder
        }
    }

    func release() {
        holdsOpen = false
        holdsAll = false
        held.forEach { near?.send($0) }
        held = []
    }

    /// Only what the service sent before the next snapshot. The rest stays here.
    func releaseUntilSnapshot() {
        let before = held.prefix { $0.kind != .snapshot }
        before.forEach { near?.send($0) }
        held.removeFirst(before.count)
    }

    /// Everything the service sent before the last snapshot of this terminal. The rest stays here.
    func releaseUntilLastSnapshot(of id: TerminalID) {
        guard let last = held.lastIndex(where: { $0.kind == .snapshot && $0.terminal?.id == id }) else { return }
        held[..<last].forEach { near?.send($0) }
        held.removeFirst(last)
    }

    func forgetTexts() { texts = [:] }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        self.near = near
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .input { inputs += 1 }
                if frame.kind == .control, let call = try? Message.readCall(frame.body) {
                    switch call.request {
                    case .open: asked.insert(call.n)
                    case .inspectFolder: askedOfFolders.insert(call.n)
                    case .list: lists += 1
                    default: break
                    }
                }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() {
                if let id = frame.terminal?.id { texts[id, default: 0] += 1 }
                let n = frame.kind == .control ? try? Message.readNumber(frame.body) : nil
                if let n, askedOfFolders.contains(n) {
                    near.send(frame)
                } else if holdsAll {
                    held.append(frame)
                } else if holdsOpen, let n, asked.contains(n) {
                    held.append(frame)
                } else {
                    near.send(frame)
                }
            }
            near.close()
        }
        return windowSide
    }
}

/// Another window with the same terminal, which goes on seeing it.
private actor Watcher {
    private(set) var text = ""

    func receive(_ notice: ServiceNotice) {
        switch notice {
        case .snapshot(_, let bytes), .output(_, let bytes): text += String(decoding: bytes, as: UTF8.self)
        case .event, .disconnected: break
        }
    }
}

/// Keeps whoever comes until it opens.
private actor Gate {
    private var isOpen = false

    func open() { isOpen = true }
    func pass() async { while !isOpen { try? await Task.sleep(for: .milliseconds(10)) } }
}

/// Real folders with the names of the examples.
private struct Folders {
    let base = TestFolder.new("projects")

    func project(_ name: String) throws -> Workspace {
        let folder = base.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Workspace(id: UUID(), folder: folder.path)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: base) }
}

@MainActor
private extension Scene {
    func layout(of project: Workspace) -> LayoutFile { LayoutFile(base: base, id: project.id) }

    func json(of project: Workspace) -> URL { folder.appending(path: "\(project.id.uuidString.lowercased()).json") }

    func savedNodes(of project: Workspace) -> [CanvasNode]? {
        if case .current(let document) = layout(of: project).read() { document.nodes } else { nil }
    }

    func enter(_ project: Workspace) async { await controller.enter(project.id) }

    var focused: TerminalID? { canvas.frameViews.first(where: \.isFocused)?.id }
}

private func frame(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 540, _ height: CGFloat = 342) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct SwitchTests {
    private let folders = Folders()

    /// Two projects, the first one on the screen with two terminals, the second of them in front.
    private func twoProjects(
        _ service: TestService = TestService(), relay: Relay? = nil
    ) async throws -> (scene: Scene, a: Workspace, b: Workspace) {
        let a = try folders.project("app-pedidos"), b = try folders.project("site-pessoal")
        let scene = Scene(service: service, projects: [a, b]) {
            if let relay { try await relay.connect(to: service) } else { try service.connect() }
        }
        await scene.controller.start()
        for area in [frame(100, 100), frame(400, 300)] {
            let count = scene.canvas.frameViews.count
            scene.drawArea(area)
            try #require(await waitUntil { scene.canvas.frameViews.count == count + 1 })
        }
        return (scene, a, b)
    }

    // MARK: There and back

    private nonisolated static let visits: [(CGFloat, Bool)] = [(0.42, false), (1, false), (1.56, false), (1, true)]

    @Test(arguments: visits)
    func `going to another project and back finds everything as it was`(scale: CGFloat, enlarged: Bool) async throws {
        try await goAndComeBack(scale, enlarged, TestService())
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), arguments: visits)
    func `a real shell goes on counting while another project is on the screen`(scale: CGFloat, enlarged: Bool) async throws {
        try await goAndComeBack(scale, enlarged, TestService(realShell: ()))
    }

    private func goAndComeBack(_ scale: CGFloat, _ enlarged: Bool, _ service: TestService) async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects(service)
        let counting = scene.canvas.frameViews[0], front = scene.canvas.frameViews[1], fake = service.shells.first
        // On the header of each one, which brings it to the front with the keyboard.
        scene.click(at: CGPoint(x: 150, y: 117))
        if fake == nil {
            // Without the prompt, which has the name of this Mac, the command fits in a line.
            scene.type("PS1=")
            scene.type("i=0; while true; do echo $((++i)); sleep 0.2; done")
        }
        fake?.emit("1\r\n2\r\n3\r\n")
        scene.click(at: CGPoint(x: 700, y: 317))
        try #require(await waitUntil { (counting.lastLine ?? 0) >= 3 })
        scene.pinch(to: scale, at: CGPoint(x: 300, y: 200))
        scene.scroll(-60, 35)
        if enlarged {
            scene.click(counting.enlargeButton)
            try #require(await waitUntil { counting.columns > 63 })
        }

        let camera = scene.canvas.camera, ids = scene.canvas.frameViews.map(\.id), pids = scene.canvas.frameViews.map(\.state.pid)
        let frames = scene.controller.document.nodes.map(\.frame), grid = Grid(columns: 63, rows: 13)
        #expect(ids == (enlarged ? [front.id, counting.id] : [counting.id, front.id]))
        #expect(camera.scale == scale && camera.origin != .zero)

        let watcher = Watcher(), other = NexoClient(channel: try service.connect()) { await watcher.receive($0) }
        defer { other.close() }
        _ = try await other.request(.attach(counting.id), as: Done.self)
        let last = try #require(counting.lastLine)
        await scene.enter(b)
        #expect(scene.canvas.frameViews.isEmpty && scene.canvas.enlarged == nil && !scene.canvas.toolbar.isHidden)
        #expect(scene.canvas.camera == Camera())
        fake?.emit((last + 1...last + 6).map { "\($0)\r\n" }.joined())
        try #require(await waitUntil { await watcher.text.contains("\(last + 5)\r\n") })
        await scene.enter(a)

        #expect(scene.canvas.camera == camera && scene.canvas.enlarged == nil)
        #expect(scene.canvas.frameViews.map(\.id) == ids && scene.canvas.frameViews.map(\.state.pid) == pids)
        #expect(scene.canvas.frameViews.map(\.frame) == frames)
        #expect(scene.focused == ids.last)
        let back = try #require(scene.canvas.frameView(counting.id))
        // The snapshot comes after the lines printed before the switch, and each one waits for a turn of the main thread,
        // which here all the tests share.
        try #require(await waitUntil(.seconds(120)) { back.lastLine != nil })
        // It went on with nobody looking, and did not start over: the numbers on the screen follow each other.
        let numbers = back.text.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        #expect(try #require(numbers.last) >= last + 5)
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy { $1 == $0 + 1 })
        #expect(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.state.grid == grid && $0.columns == 63 && $0.rows == 13 } })
        #expect(scene.canvas.notice == nil)
        await scene.enter(b)
        #expect(scene.canvas.camera == Camera())
        for id in ids { _ = try await other.request(.close(id, evenIfRunning: true), as: CloseResult.self) }
    }

    @Test func `a terminal without a saved place keeps the grid it has after a switch`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), scene = Scene(projects: [a, b])
        let other = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { other.close() }
        let grid = Grid(columns: 62, rows: 13)
        _ = try await other.request(.open(id: TerminalID(), project: a.id, folder: a.folder, expectedBranch: nil, grid: grid), as: TerminalState.self)
        await scene.controller.start()
        await scene.enter(b)
        await scene.enter(a)
        let back = try #require(scene.canvas.frameViews.first)
        scene.service.shells[0].emit("back")
        try #require(await waitUntil { back.text.contains("back") })
        // By now the window knows it is attached, and any request for another size goes ahead of this one.
        let states = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(states?.terminals.map(\.grid) == [grid] && scene.service.shells[0].resizes == 0)
    }

    @Test func `the grid left by an enlarged terminal is put right even if the project leaves the screen at once`() async throws {
        defer { folders.cleanUp() }
        let (first, a, b) = try await twoProjects()
        let id = first.canvas.frameViews[0].id, client = try #require(first.controller.connection.client)
        _ = try await client.request(.resize(id, Grid(columns: 125, rows: 29)), as: TerminalState.self)
        first.service.crash()
        let scene = Scene(service: first.service, base: first.base)
        await scene.controller.start()
        await scene.enter(b)
        #expect(await waitUntil {
            scene.controller.connection.terminals.first { $0.id == id }?.grid == Grid(columns: 63, rows: 13)
        })
        await scene.enter(a)
        #expect(scene.canvas.frameView(id)?.columns == 63)
    }

    @Test func `after the window shrinks, a project whose terminals would be out of view shows them all`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        scene.scroll(-10, 0)
        let camera = scene.canvas.camera
        await scene.enter(b)
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        await scene.enter(a)
        // Both still show a part of themselves.
        #expect(scene.canvas.camera == camera)

        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        try await scene.open(at: 60, 420)
        scene.scroll(-10, 0)
        await scene.enter(b)
        scene.window.setContentSize(CGSize(width: Metrics.minWindow.width, height: 400))
        scene.window.layoutIfNeeded()
        try #require(scene.canvas.bounds.height < 420)
        await scene.enter(a)
        #expect(scene.canvas.camera != camera)
        #expect(scene.canvas.frameViews.allSatisfy { scene.canvas.bounds.contains(scene.shownFrame($0)) })
    }

    @Test func `a program with a screen of its own is found as it was, and leaves the text of before`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        let shell = scene.service.shells[1], id = scene.canvas.frameViews[1].id
        shell.emit("\r\nbefore-less\r\n\u{1B}[?1049h\u{1B}[H\u{1B}[2Jline 50\r\nline 51")
        try #require(await waitUntil { scene.canvas.frameView(id)?.text.contains("line 51") == true })
        await scene.enter(b)
        await scene.enter(a)
        let back = try #require(scene.canvas.frameView(id))
        try #require(await waitUntil { back.text.contains("line 51") })
        #expect(back.text.hasPrefix("line 50") && !back.text.contains("before-less"))
        shell.emit("\u{1B}[?1049lready")
        try #require(await waitUntil { back.text.contains("ready") })
        #expect(back.text.contains("before-less") && !back.text.contains("line 50"))
    }

    /// The same with the program of the Mac, which draws and moves in its own way.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `less is found where it was, and leaves the text of before`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects(TestService(realShell: ()))
        let id = scene.canvas.frameViews[1].id, pid = scene.canvas.frameViews[1].state.pid
        let file = folders.base.appending(path: "lines.txt")
        try (1...200).map { "line \($0)\n" }.joined().write(to: file, atomically: true, encoding: .utf8)
        func text() -> String { scene.canvas.frameView(id)?.text ?? "" }
        func lines() -> [String] { text().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } }

        // On its header. Without the prompt, which has the name of this Mac, the lines are only what is printed.
        scene.click(at: CGPoint(x: 700, y: 317))
        scene.type("PS1=")
        // The quotes tell what was typed from what was printed.
        scene.type("echo before-''less")
        try #require(await waitUntil { lines().contains("before-less") })
        scene.type("less '\(file.path)'")
        try #require(await waitUntil { lines().first == "line 1" })
        scene.key("50g")
        try #require(await waitUntil { lines().first == "line 50" && lines().contains("line 60") })
        let screen = lines()
        #expect(!screen.contains("before-less"))

        await scene.enter(b)
        await scene.enter(a)
        #expect(await waitUntil { lines() == screen })
        #expect(scene.focused == id)

        scene.key("q")
        try #require(await waitUntil { lines().contains("before-less") })
        #expect(!lines().contains { $0.hasPrefix("line ") })
        scene.type("echo o''k")
        #expect(await waitUntil { lines().contains("ok") })
        #expect(scene.canvas.frameView(id)?.state.pid == pid)
        for state in scene.controller.connection.terminals {
            scene.controller.connection.client?.post(.close(state.id, evenIfRunning: true))
        }
    }

    // MARK: Nothing crosses

    @Test func `each project shows only its own terminals, even without a layout`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        let fromA = scene.canvas.frameViews.map(\.id)
        await scene.enter(b)
        #expect(scene.canvas.frameViews.isEmpty && scene.controller.document.nodes.isEmpty)
        let fromB = try await scene.open(at: 200, 200)
        #expect(scene.service.shells.map(\.folder) == [a.folder, a.folder, b.folder])
        #expect(scene.controller.connection.terminals.map(\.project) == [a.id, a.id, b.id])

        let reopened = await scene.reopen()
        // It is the last one used.
        #expect(reopened.canvas.frameViews.map(\.id) == [fromB.id])
        await reopened.enter(a)
        #expect(reopened.canvas.frameViews.map(\.id) == fromA)
        #expect(reopened.canvas.frameViews.map(\.frame) == [frame(100, 100), frame(400, 300)])
    }

    @Test func `a project out of view sends no text, and gets it all when it comes back`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        for shell in scene.service.shells { shell.emit("before") }
        try #require(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.text.contains("before") } })
        await scene.enter(b)
        // The answer comes after what was sent before it.
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        await relay.forgetTexts()
        for shell in scene.service.shells { shell.emit(" and after") }
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(await relay.texts.isEmpty)
        await scene.enter(a)
        #expect(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.text.contains("before and after") } })
    }

    @Test func `text still on its way from the last visit does not show before the snapshot of this one`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        let shell = scene.service.shells[0], id = scene.canvas.frameViews[0].id
        shell.emit("before")
        try #require(await waitUntil { scene.canvas.frameView(id)?.text.contains("before") == true })
        await relay.holdAll()
        shell.folder = "/private/tmp"
        shell.emit(" late")
        // The service looks at the folder after the text, and tells the window.
        try #require(await waitUntil { await relay.isHolding(.output) })
        try #require(await waitUntil { await relay.isHolding(folder: "/private/tmp") })
        await scene.enter(b)
        await scene.enter(a)
        try #require(await waitUntil { await relay.isHolding(.snapshot) })

        await relay.releaseUntilSnapshot()
        // The window takes everything in order: when it knows the folder, the text has already come.
        try #require(await waitUntil { scene.controller.connection.terminals.first { $0.id == id }?.folder == "/private/tmp" })
        #expect(scene.canvas.frameView(id)?.text.contains("late") == false)
        await relay.release()
        #expect(await waitUntil { scene.canvas.frameView(id)?.text.contains("before late") == true })
    }

    @Test func `a snapshot still on its way from the last visit does not let a paste out in the wrong form`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        let shell = scene.service.shells[0], id = scene.canvas.frameViews[0].id
        await scene.enter(b)
        // The answer comes after everything of the first visit.
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        await relay.holdAll()
        await scene.enter(a)
        try #require(await waitUntil { await relay.snapshots(of: id) == 1 })
        // Only now the shell asks for the pastes to come marked.
        shell.folder = "/private/tmp"
        shell.emit("\u{1B}[?2004hmarked")
        try #require(await waitUntil { await relay.isHolding(folder: "/private/tmp") })
        await scene.enter(b)
        await scene.enter(a)
        try #require(await waitUntil { await relay.snapshots(of: id) == 2 })

        let back = try #require(scene.canvas.frameView(id))
        scene.clipboard.text = "one\ntwo"
        back.surface.screen.paste(self)
        await relay.releaseUntilLastSnapshot(of: id)
        // The window takes everything in order, and the relay too: by then, what the old snapshot let out has gone by.
        try #require(await waitUntil { scene.controller.connection.terminals.first { $0.id == id }?.folder == "/private/tmp" })
        let lists = await relay.lists
        scene.controller.connection.client?.post(.list)
        try #require(await waitUntil { await relay.lists > lists })
        #expect(await relay.inputs == 0)

        await relay.release()
        #expect(await waitUntil { !shell.typed.isEmpty && back.text.contains("marked") })
        #expect(shell.typed == "\u{1B}[200~one\rtwo\u{1B}[201~")
    }

    @Test func `with many switches in a row the last one counts, and only its terminals send text`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        await scene.enter(b)
        let mine = try await scene.open(at: 200, 200)
        await scene.enter(a)
        // Whoever had the keyboard when each letter was typed, and its project.
        var expected = ["", "", ""]
        var switches: [Task<Void, Never>] = []
        for i in 0..<10 {
            let project = i.isMultiple(of: 2) ? a : b
            switches.append(Task.immediate { await scene.enter(project) })
            // Some of the answers of the service come in the middle.
            if i.isMultiple(of: 3) { await Task.yield() }
            let letter = String(UnicodeScalar(UInt8(ascii: "a") + UInt8(i)))
            if let focused = scene.focused, let index = scene.controller.connection.terminals.firstIndex(where: { $0.id == focused }) {
                expected[index] += letter
            }
            scene.key(letter)
        }
        for task in switches { await task.value }

        #expect(scene.canvas.frameViews.map(\.id) == [mine.id] && scene.focused == mine.id)
        try #require(await waitUntil { scene.canvas.frameViews[0].text.hasPrefix("%") })
        // Typed text waits for the snapshot. In a project that left before it came, it goes nowhere.
        let typed = scene.service.shells.map(\.typed)
        #expect(zip(typed, expected).allSatisfy { typed, expected in typed.allSatisfy(expected.contains) })

        // The answer comes after all the requests of the switches.
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        await relay.forgetTexts()
        for shell in scene.service.shells { shell.emit("\r\nto everyone") }
        #expect(await waitUntil { scene.canvas.frameViews[0].text.contains("to everyone") })
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(await Set(relay.texts.keys) == [mine.id])
        #expect(scene.service.shells.allSatisfy { !$0.terminated })
    }

    @Test func `of two choices waiting for the service the last one counts, and going back to the same project is one`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        let first = try #require(scene.controller.connection.client)
        scene.service.crash()
        // It may already be on the next one.
        try #require(await waitUntil { scene.controller.connection.client !== first })
        // Each one starts right away, in this order, and waits for the connection.
        let choices = [b, a].map { project in Task.immediate { await scene.enter(project) } }
        for choice in choices { await choice.value }
        #expect(scene.controller.document.id == a.id)
    }

    @Test func `a terminal asked for before the switch goes to its own project, where it was drawn`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        await scene.enter(b)
        let mine = try await scene.open(at: 200, 200)
        await scene.enter(a)
        await relay.hold()
        scene.drawArea(frame(700, 80, 400, 260))
        try #require(await waitUntil { await relay.isHolding })
        // The service tells the windows about the new terminal before the answer gets here.
        let shell = scene.service.shells[3]
        shell.folder = "/private/tmp"
        try #require(await waitUntil { scene.controller.connection.terminals.contains { $0.folder == "/private/tmp" } })
        await scene.enter(b)
        await scene.enter(a)
        #expect(scene.canvas.frameViews.count == 2)
        await scene.enter(b)

        await relay.release()
        try #require(await waitUntil { scene.savedNodes(of: a)?.count == 3 })
        #expect(scene.canvas.frameViews.map(\.id) == [mine.id] && scene.focused == mine.id)
        #expect(scene.savedNodes(of: a)?.last?.frame == frame(700, 80, 400, 260))
        #expect(scene.savedNodes(of: b)?.map(\.id) == [mine.id.value])

        await scene.enter(a)
        let late = try #require(scene.canvas.frameViews.last)
        #expect(scene.canvas.frameViews.count == 3 && late.frame == frame(700, 80, 400, 260))
        #expect(late.state.pid == shell.pid && late.state.folder == "/private/tmp")
        shell.emit("late")
        #expect(await waitUntil { late.text.contains("late") })
    }

    @Test func `the answer that comes back in the same project shows the terminal once`() async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        await relay.hold()
        scene.drawArea(frame(700, 80, 400, 260))
        try #require(await waitUntil { await relay.isHolding })
        await scene.enter(b)
        await scene.enter(a)
        let inUse = try #require(scene.focused)
        await relay.release()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        #expect(scene.canvas.frameViews.last?.frame == frame(700, 80, 400, 260))
        // It was asked for in another visit, and the keyboard already has an owner in this one.
        #expect(scene.focused == inUse && scene.canvas.frameViews.last?.id != inUse)
    }

    @Test(arguments: [true, false])
    func `a terminal that takes long to open leaves the keyboard with the one clicked meanwhile`(leaving: Bool) async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, a, b) = try await twoProjects(relay: relay)
        let chosen = scene.canvas.frameViews[0].id
        await relay.hold()
        scene.drawArea(frame(700, 80, 400, 260))
        try #require(await waitUntil { await relay.isHolding })
        if leaving {
            await scene.enter(b)
            await scene.enter(a)
        }
        // On its header.
        scene.click(at: CGPoint(x: 150, y: 117))
        try #require(scene.focused == chosen)
        scene.key("a")
        await relay.release()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        // The keyboard goes in the same turn as the frame.
        scene.key("b")
        #expect(scene.focused == chosen)
        #expect(await waitUntil { scene.service.shells[0].typed == "ab" })
        // Typed text waits for the snapshot, which comes before this.
        scene.service.shells.forEach { $0.emit("ready") }
        try #require(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.text.contains("ready") } })
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(scene.service.shells.map(\.typed) == ["ab", "", ""])
        #expect(scene.canvas.frameViews.last?.frame == frame(700, 80, 400, 260))
    }

    @Test func `the tool, the question and the rest of a scroll do not go to the next project`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        scene.pickTool()
        scene.mouse(.leftMouseDown, 30, 600)
        scene.mouse(.leftMouseDragged, 300, 760)
        try #require(scene.canvas.preview != nil)
        await scene.enter(b)
        #expect(!scene.canvas.isToolActive && scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 300, 760)
        #expect(scene.service.shells.count == 2)

        scene.fingers(0, 10, at: CGPoint(x: 50, y: 700), .began)
        await scene.enter(a)
        let camera = scene.canvas.camera
        scene.fingers(0, 40, at: CGPoint(x: 50, y: 700), [], inertia: .changed)
        #expect(scene.canvas.camera == camera)

        scene.service.shells[1].inForeground = .program(name: "sleep", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        await scene.enter(b)
        #expect(scene.canvas.dialog == nil)
        // With no terminal here, a key has nowhere to go.
        scene.key("x")
        await scene.enter(a)
        #expect(scene.canvas.frameViews.allSatisfy { $0.isOutlined == $0.isFocused })
        #expect(scene.service.shells.allSatisfy { !$0.typed.contains("x") && !$0.terminated })
    }

    // MARK: The keyboard behind something else

    enum Above: CaseIterable { case panel, reading, question }

    private func openingCard() -> OpeningHostView {
        OpeningHostView(model: OpeningModel(projectName: "lento", theme: .light) {})
    }

    /// Opens the panel, with the cursor in its field.
    private func openPanel(_ scene: Scene) async throws -> WorkspacePanelHostView {
        scene.window.switchProject(nil)
        let panel = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel.filterField != nil })
        panel.focusFilter()
        return panel
    }

    @Test(arguments: Above.allCases)
    func `a terminal that arrives behind something else leaves the keyboard where it is, and gets it afterwards`(
        above: Above
    ) async throws {
        defer { folders.cleanUp() }
        let relay = Relay()
        let (scene, _, _) = try await twoProjects(relay: relay)
        // Nobody has the keyboard, so that what is typed has nowhere else to go.
        scene.click(at: CGPoint(x: 1050, y: 690))
        try #require(scene.focused == nil)
        await relay.hold()
        scene.drawArea(frame(700, 80, 400, 200))
        try #require(await waitUntil { await relay.isHolding })
        var panel: WorkspacePanelHostView?
        switch above {
        case .panel: panel = try await openPanel(scene)
        case .reading: scene.canvas.show(opening: openingCard())
        case .question:
            scene.picker.answers = [folders.base.path + "/gone"]
            await scene.controller.chooseFolder()
            try #require(scene.canvas.dialog != nil)
        }
        let responder = scene.window.firstResponder
        for letter in ["a", "b"] { scene.key(letter) }

        await relay.release()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        let late = try #require(scene.canvas.frameViews.last)
        for letter in ["c", "d"] { scene.key(letter) }
        #expect(scene.focused == nil && scene.window.firstResponder === responder)
        if let panel { #expect(panel.model.query == "abcd") }
        // Typed text waits for the snapshot, which comes before this.
        scene.service.shells.forEach { $0.emit("ready") }
        try #require(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.text.contains("ready") } })
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })

        if above == .reading { scene.canvas.show(opening: nil) } else { scene.esc() }
        #expect(!scene.canvas.isCovered && scene.focused == late.id)
        scene.key("x")
        #expect(await waitUntil { scene.service.shells[2].typed == "x" })
    }

    @Test func `when the app starts, the panel already open keeps the keyboard`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), service = TestService(), gate = Gate()
        let other = NexoClient(channel: try service.connect()) { _ in }
        defer { other.close() }
        _ = try await other.request(
            .open(id: TerminalID(), project: a.id, folder: a.folder, expectedBranch: nil, grid: Grid(columns: 63, rows: 13)), as: TerminalState.self
        )
        let scene = Scene(service: service, projects: [a]) {
            await gate.pass()
            return try service.connect()
        }
        let starting = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.canSwitchProject })
        let panel = try await openPanel(scene)
        for letter in ["a", "b"] { scene.key(letter) }
        await gate.open()
        await starting.value
        try #require(scene.canvas.frameViews.count == 1)
        for letter in ["c", "d"] { scene.key(letter) }
        #expect(panel.model.query == "abcd" && scene.focused == nil)
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(service.shells[0].typed.isEmpty)
        scene.esc()
        #expect(scene.focused == scene.canvas.frameViews[0].id)
    }

    @Test func `a slow reading that takes the place of the panel does not send the filter to a terminal`() async throws {
        defer { folders.cleanUp() }
        let (scene, _, _) = try await twoProjects()
        let inUse = try #require(scene.focused)
        _ = try await openPanel(scene)
        scene.key("a")
        scene.canvas.show(opening: openingCard())
        #expect(scene.canvas.workspacePanel == nil && scene.focused == nil)
        scene.key("b")
        scene.canvas.show(opening: nil)
        #expect(scene.focused == inUse)
        scene.key("x")
        #expect(await waitUntil { scene.service.shells[1].typed == "x" })
    }

    // MARK: Out of view

    @Test func `what changes in a project out of view is known, and a terminal that ended there does not come back`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        let ids = scene.canvas.frameViews.map(\.id)
        await scene.enter(b)
        func programs() -> [String?] { scene.controller.connection.terminals.map(\.program) }
        #expect(programs() == [nil, nil])
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        #expect(await waitUntil { programs() == ["sleep", nil] })
        scene.service.shells[0].inForeground = .shell
        #expect(await waitUntil { programs() == [nil, nil] })
        scene.service.shells[1].exit()
        #expect(await waitUntil { scene.controller.connection.terminals.map(\.id) == [ids[0]] })
        await scene.enter(a)
        #expect(scene.canvas.frameViews.map(\.id) == [ids[0]])
        #expect(scene.savedNodes(of: a)?.map(\.id) == [ids[0].value])
    }

    @Test func `when the service stops, the terminals of every project come back where they were`() async throws {
        defer { folders.cleanUp() }
        let (scene, a, b) = try await twoProjects()
        await scene.enter(b)
        try await scene.open(at: 200, 200)
        let before = try [a, b].map { try Data(contentsOf: scene.json(of: $0)) }
        scene.service.crash()
        try #require(await waitUntil { scene.service.connections == 2 && scene.controller.connection.terminals.count == 3 })
        #expect(scene.canvas.frameViews.map(\.frame) == [frame(200, 200, 540, 342)])
        await scene.enter(a)
        #expect(scene.canvas.frameViews.map(\.frame) == [frame(100, 100), frame(400, 300)])
        #expect(try [a, b].map { try Data(contentsOf: scene.json(of: $0)) } == before)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceStorageTests {
    private let folders = Folders()

    private func start(_ projects: [Workspace], service: TestService = TestService()) async -> Scene {
        let scene = Scene(service: service, projects: projects)
        await scene.controller.start()
        return scene
    }

    private func list(_ scene: Scene) -> [UUID]? {
        if case .current(let list) = scene.listFile.read() { list.workspaces.map(\.id) } else { nil }
    }

    private func setWritable(_ writable: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: url.path)
    }

    private func retry(_ scene: Scene) throws {
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
    }

    @Test func `the app opens in the last project used`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), c = try folders.project("c")
        let scene = await start([a, b, c])
        #expect(scene.controller.document.id == a.id)
        await scene.enter(c)
        #expect(list(scene) == [c.id, a.id, b.id])
        #expect(await scene.reopen().controller.document.id == c.id)
        // One that is not in the list changes nothing.
        await scene.controller.enter(UUID())
        #expect(scene.controller.document.id == c.id)
    }

    // MARK: What does not save

    @Test func `a layout that fails out of view does not take away the notice of the one on the screen`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("app-pedidos"), b = try folders.project("site-pessoal")
        let scene = await start([a, b])
        try await scene.open(at: 100, 100)
        await scene.enter(b)
        try setWritable(false, scene.folder)
        let id = try await scene.open(at: 200, 200).id
        #expect(scene.canvas.notice?.notice == .layoutNotSaved)
        scene.service.shells[0].exit()
        #expect(await waitUntil { scene.canvas.notice?.notice == .otherLayoutNotSaved(a) })

        try setWritable(true, scene.folder)
        try retry(scene)
        #expect(scene.savedNodes(of: a)?.isEmpty == true)
        #expect(scene.canvas.notice?.notice == .layoutNotSaved)
        try retry(scene)
        #expect(scene.canvas.notice == nil)
        #expect(scene.savedNodes(of: b)?.map(\.id) == [id.value])
    }

    @Test func `a layout that cannot be written does not hold the switch, and trying again writes the right one`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("app-pedidos"), b = try folders.project("site-pessoal")
        let scene = await start([a, b])
        await scene.enter(b)
        scene.scroll(-5, 0)
        await scene.enter(a)
        let inB = try Data(contentsOf: scene.json(of: b))
        try setWritable(false, scene.folder)
        let frameView = try await scene.open(at: 300, 200)
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar o layout neste Mac.")

        await scene.enter(b)
        #expect(scene.controller.document.id == b.id)
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar o layout de app-pedidos neste Mac.")
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
        try retry(scene)
        #expect(scene.canvas.notice?.notice == .otherLayoutNotSaved(a))

        await scene.enter(a)
        #expect(scene.canvas.notice?.notice == .layoutNotSaved)
        await scene.enter(b)
        try setWritable(true, scene.folder)
        try retry(scene)
        #expect(scene.canvas.notice == nil)
        #expect(scene.savedNodes(of: a) == [CanvasNode(terminal: frameView.id.value, frame: frame(300, 200))])
        #expect(try Data(contentsOf: scene.json(of: b)) == inB)
        // Nothing else was hidden behind it.
        await scene.enter(a)
        #expect(scene.canvas.notice == nil)
    }

    @Test func `what could not be written goes to the file on the way out, also of a project out of view`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), scene = await start([a, b])
        try await scene.open(at: 100, 100)
        try setWritable(false, scene.folder)
        try await scene.open(at: 300, 200)
        await scene.enter(b)
        try setWritable(true, scene.folder)
        scene.controller.shutDown()
        #expect(scene.savedNodes(of: a)?.map(\.frame) == [frame(100, 100), frame(300, 200)])
    }

    @Test func `a list that cannot be written does not hold the switch either`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), scene = await start([a, b])
        try setWritable(false, scene.base)
        await scene.enter(b)
        #expect(scene.controller.document.id == b.id)
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar a lista de projetos neste Mac.")
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
        try setWritable(true, scene.base)
        #expect(list(scene) == [a.id, b.id])
        try retry(scene)
        #expect(scene.canvas.notice == nil && list(scene) == [b.id, a.id])
    }

    // MARK: What is wrong in the files

    @Test func `a damaged list gives way to the previous copy`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), first = await start([a, b])
        await first.enter(b)
        first.controller.shutDown()
        let file = first.base.appending(path: "workspaces.json"), broken = Data("{broken".utf8)
        try broken.write(to: file)
        let scene = await first.reopen()
        #expect(scene.controller.list.workspaces.map(\.id) == [a.id, b.id])
        #expect(scene.controller.document.id == a.id)
        #expect(try Data(contentsOf: URL(filePath: file.path + ".corrupted")) == broken)
        #expect(list(scene) == [a.id, b.id])
    }

    @Test func `without a good list the app opens the welcome screen, and the layouts stay`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), first = await start([a, b])
        for project in [a, b] {
            try first.layout(of: project).write(CanvasDocument(
                id: project.id, nodes: [CanvasNode(terminal: UUID(), frame: frame(100, 100))]
            ))
        }
        let layouts = try [a, b].map { try Data(contentsOf: first.json(of: $0)) }
        first.controller.shutDown()
        try? FileManager.default.removeItem(at: first.base.appending(path: "workspaces.json.previous"))
        let text = #"{"version":1,"workspaces":[{"id":"\#(a.id)","folder":"/a"},{"id":"\#(a.id)","folder":"/b"}]}"#
        try Data(text.utf8).write(to: first.base.appending(path: "workspaces.json"))
        let scene = await first.reopen()
        #expect(scene.controller.list.workspaces.isEmpty)
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(scene.canvas.notice == nil && scene.canvas.frameViews.isEmpty)
        #expect(try [a, b].map { try Data(contentsOf: scene.json(of: $0)) } == layouts)
    }

    @Test func `the folder of the project 1001 is refused, and the list goes on being saved`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), new = try folders.project("new")
        let others = (3...1000).map { Workspace(id: UUID(), folder: "/tmp/nexo-absent/\($0)") }
        let scene = await start([a, b] + others)
        // What Git says of the project on the screen arrives on its own time, and goes to the list.
        try #require(await waitUntil { scene.controller.list.workspace(a.id)?.usesGit == false })
        var read = a
        read.usesGit = false
        scene.picker.answers = [new.folder, b.folder]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.notice?.text.text == "A pasta não foi aberta. O limite é de mil projetos.")
        #expect(scene.controller.document.id == a.id)
        #expect(scene.controller.list.workspaces == [read, b] + others)
        #expect(list(scene) == ([a, b] + others).map(\.id))
        #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        try retry(scene)
        #expect(scene.canvas.notice == nil)

        // One that is already there opens, and its new place is saved.
        await scene.controller.chooseFolder()
        #expect(scene.canvas.notice == nil && scene.controller.document.id == b.id)
        #expect(list(scene) == ([b, a] + others).map(\.id))
    }

    @Test(arguments: ["{broken", nil])
    func `a previous list of a newer version stays, whatever happened to the one in use`(current: String?) async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), first = Scene()
        let file = first.base.appending(path: "workspaces.json"), copy = URL(filePath: file.path + ".previous")
        try DataStore(base: first.base, appVersion: DataStore.initialAppVersion).openWindow().close()
        let newer = Data(#"{"version":99,"groups":[]}"#.utf8)
        try newer.write(to: copy)
        if let current { try Data(current.utf8).write(to: file) } else { try FileManager.default.removeItem(at: file) }
        let scene = await first.reopen()
        #expect(scene.canvas.notice?.notice == .newerList)
        scene.picker.answers = [a.folder]
        await scene.controller.chooseFolder()
        #expect(scene.controller.document.id != Scene.project && scene.controller.list.workspaces.map(\.name) == ["a"])
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        #expect(try Data(contentsOf: copy) == newer)
        #expect((try? String(contentsOf: file, encoding: .utf8)) == current)
    }

    /// Two projects with what identifies them. With `hasCopy`, the list before knew only the first one, in another folder.
    private func unreadableList(hasCopy: Bool) throws -> (file: URL, base: URL, a: Workspace, b: Workspace) {
        var a = try folders.project("app-pedidos"), b = try folders.project("site-pessoal")
        let first = Scene(projects: nil)
        if hasCopy { try first.listFile.write(WorkspaceList([Workspace(id: a.id, folder: folders.project("before").folder)])) }
        a.firstCommit = String(repeating: "0a", count: 20)
        b.firstCommit = String(repeating: "0b", count: 20)
        try first.listFile.write(WorkspaceList([b, a]))
        let file = first.base.appending(path: "workspaces.json")
        try DataStore(base: first.base, appVersion: DataStore.initialAppVersion).openWindow().close()
        try #require(chmod(file.path, 0) == 0)
        return (file, first.base, a, b)
    }

    @Test(arguments: [true, false], [true, false])
    func `a list that could not be read for a while is not lost`(hasCopy: Bool, opensMeanwhile: Bool) async throws {
        defer { folders.cleanUp() }
        let (file, base, a, b) = try unreadableList(hasCopy: hasCopy), c = try folders.project("c"), d = try folders.project("d")
        let scene = Scene(base: base)
        await scene.controller.start()
        #expect(scene.controller.list.workspaces.map(\.id) == (hasCopy ? [a.id] : []))
        #expect(scene.canvas.notice?.notice == .listNotSaved)
        if opensMeanwhile {
            scene.picker.answers = [c.folder]
            await scene.controller.chooseFolder()
            #expect(scene.controller.list.workspaces.first?.name == "c")
        }
        try retry(scene)
        #expect(scene.canvas.notice?.notice == .listNotSaved)

        try #require(chmod(file.path, 0o600) == 0)
        try retry(scene)
        #expect(scene.canvas.notice == nil)
        // Without a project on the screen, the ones that are back are in reach.
        let isWelcome = !hasCopy && !opensMeanwhile
        #expect((scene.canvas.welcomeView?.model.mode == .recentOnly(scene.controller.list.workspaces)) == isWelcome)
        scene.picker.answers = [d.folder]
        await scene.controller.chooseFolder()
        scene.controller.shutDown()

        guard case .current(let saved) = scene.listFile.read() else {
            Issue.record("the list is gone")
            return
        }
        #expect(saved.workspaces.map(\.name) == ["d"] + (opensMeanwhile ? ["c"] : []) + ["site-pessoal", "app-pedidos"])
        for project in [a, b] {
            let kept = saved.workspace(project.id)
            #expect(kept?.folder == project.folder && kept?.firstCommit == project.firstCommit)
        }
    }

    @Test func `a project opened while the list could not be read stays, even in the folder of another`() async throws {
        defer { folders.cleanUp() }
        let (file, base, a, b) = try unreadableList(hasCopy: true), scene = Scene(base: base)
        await scene.controller.start()
        // Only the file knows whose folder this is.
        scene.picker.answers = [b.folder]
        await scene.controller.chooseFolder()
        let new = try #require(scene.controller.list.workspaces.first?.id)
        try #require(new != b.id && new != a.id)
        try #require(chmod(file.path, 0o600) == 0)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()

        guard case .current(let saved) = scene.listFile.read() else {
            Issue.record("the list is gone")
            return
        }
        #expect(saved.workspaces.map(\.id) == [new, b.id, a.id])
        #expect(saved.workspace(b.id) == b && saved.workspace(a.id)?.folder == a.folder)
    }

    @Test func `the next terminal starts in the folder of the list that could be read at last`() async throws {
        defer { folders.cleanUp() }
        let (file, base, a, _) = try unreadableList(hasCopy: true), scene = Scene(base: base)
        await scene.controller.start()
        #expect(scene.controller.document.id == a.id)
        try #require(chmod(file.path, 0o600) == 0)
        try retry(scene)
        try await scene.open()
        #expect(scene.service.shells.map(\.folder) == [a.folder])
    }

    @Test func `showing a folder checks the commit in the list that could be read at last`() async throws {
        defer { folders.cleanUp() }
        let (file, base, a, _) = try unreadableList(hasCopy: true), scene = Scene(base: base)
        await scene.controller.start()
        try #require(chmod(file.path, 0o600) == 0)
        scene.picker.answers = [try folders.project("other").folder]
        await scene.controller.locate(a.id)
        #expect(scene.canvas.dialog?.title.text == "Esta pasta é de outro projeto")
        #expect(scene.controller.list.workspace(a.id)?.folder == a.folder)
    }

    /// The copy before does not know the commit, so any folder would do.
    @Test func `without the list nothing is accepted as the new folder of a project`() async throws {
        defer { folders.cleanUp() }
        let (file, base, a, b) = try unreadableList(hasCopy: true), scene = Scene(base: base)
        await scene.controller.start()
        let before = scene.controller.list.workspace(a.id)?.folder
        scene.picker.answers = [b.folder]
        await scene.controller.locate(a.id)
        #expect(scene.picker.questions.isEmpty)
        #expect(scene.canvas.notice?.notice == .listNotSaved)
        #expect(scene.controller.list.workspace(a.id)?.folder == before)

        try #require(chmod(file.path, 0o600) == 0)
        try retry(scene)
        scene.controller.shutDown()
        guard case .current(let saved) = scene.listFile.read() else {
            Issue.record("the list is gone")
            return
        }
        #expect(saved.workspace(a.id)?.folder == a.folder && saved.workspace(a.id)?.firstCommit == a.firstCommit)
        #expect(saved.workspace(b.id) == b)
    }

    @Test func `leaving with a list that cannot be read asks first, and then leaves it alone`() async throws {
        defer { folders.cleanUp() }
        let (file, base, _, _) = try unreadableList(hasCopy: false), scene = Scene(base: base)
        await scene.controller.start()
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Não foi possível salvar o layout")
        // From here on it could be written, and the person says not to.
        try #require(chmod(file.path, 0o600) == 0)
        let before = try Data(contentsOf: file)
        scene.click(dialog.buttons[1])
        #expect(await quitting.value)
        scene.controller.shutDown()
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func `a list of a newer version is not overwritten`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), service = TestService()
        let client = NexoClient(channel: try service.connect()) { _ in }
        defer { client.close() }
        _ = try await client.request(
            .open(id: TerminalID(), project: a.id, folder: a.folder, expectedBranch: nil, grid: Grid(columns: 63, rows: 13)), as: TerminalState.self
        )
        let first = Scene(service: service)
        let file = first.base.appending(path: "workspaces.json"), newer = Data(#"{"version":99,"groups":[]}"#.utf8)
        try DataStore(base: first.base, appVersion: DataStore.initialAppVersion).openWindow().close()
        try newer.write(to: file)
        let scene = await first.reopen()
        #expect(scene.canvas.notice?.text.text == "Esta lista de projetos é de uma versão mais nova do Nexo.")
        #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        await scene.enter(a)
        #expect(scene.canvas.frameViews.count == 1)
        try await scene.open()
        try retry(scene)
        #expect(scene.canvas.notice == nil)
        scene.controller.shutDown()
        #expect(try Data(contentsOf: file) == newer)
    }

    @Test func `a layout of a newer version is said only in its own project`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), first = await start([a, b])
        try await first.open()
        let newer = Data(#"{"version":99}"#.utf8)
        try newer.write(to: first.json(of: b))
        await first.enter(b)
        #expect(first.canvas.notice?.notice == .newerLayout)
        try await first.open()
        await first.enter(a)
        #expect(first.canvas.notice == nil)
        await first.enter(b)
        #expect(first.canvas.notice?.notice == .newerLayout)
        #expect(try Data(contentsOf: first.json(of: b)) == newer)
    }

    // MARK: Projects that were not in the list

    @Test func `the only project of before becomes the first of the list, as it was`() async throws {
        let first = Scene(projects: [Workspace(id: firstProject, folder: Scene.home)])
        await first.controller.start()
        let pid = try await first.open(at: 300, 200).state.pid
        first.pinch(to: 1.56, at: CGPoint(x: 500, y: 400))
        let camera = first.canvas.camera
        first.controller.shutDown()
        for name in try FileManager.default.contentsOfDirectory(atPath: first.base.path) where name.hasPrefix("workspaces") {
            try FileManager.default.removeItem(at: first.base.appending(path: name))
        }

        let scene = await first.reopen()
        // What Git says of it is noted when it answers, which is another matter.
        #expect(scene.controller.list.workspaces.map(\.id) == [firstProject])
        #expect(scene.controller.list.workspaces.map(\.folder) == [Scene.home])
        #expect(list(scene) == [firstProject])
        #expect(scene.canvas.camera == camera)
        #expect(scene.canvas.frameViews.map(\.frame) == [frame(300, 200)] && scene.canvas.frameViews.map(\.state.pid) == [pid])
    }

    @Test func `a live terminal of a project out of the list brings the project back`() async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), lost = try folders.project("lost"), service = TestService()
        let first = await start([lost], service: service)
        try await first.open(at: 300, 200)
        service.shells[0].folder = "/private/tmp"
        first.controller.shutDown()
        try first.listFile.write(WorkspaceList([a]))

        let scene = await first.reopen()
        #expect(scene.controller.document.id == a.id && scene.canvas.frameViews.isEmpty)
        // The project on the screen already has what Git said of it. The one that came back was not read yet.
        #expect(scene.controller.list.workspaces.map(\.id) == [a.id, lost.id])
        #expect(scene.controller.list.workspaces.first?.folder == a.folder)
        #expect(scene.controller.list.workspaces.last == Workspace(id: lost.id, folder: "/private/tmp"))
        #expect(list(scene) == [a.id, lost.id])
        await scene.enter(lost)
        #expect(scene.canvas.frameViews.map(\.frame) == [frame(300, 200)])
    }

    // MARK: Without the service

    @Test(arguments: [true, false])
    func `without the service, or with one of another version, the switch does not happen`(otherVersion: Bool) async throws {
        defer { folders.cleanUp() }
        let a = try folders.project("a"), b = try folders.project("b"), service = TestService(), broken = Broken(otherVersion)
        let scene = Scene(service: service, versionSwitchTimeout: .milliseconds(200), projects: [a, b]) {
            if broken.isOn { try broken.channel() } else { try service.connect() }
        }
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        try scene.layout(of: b).write(CanvasDocument(id: b.id, nodes: [CanvasNode(terminal: UUID(), frame: frame(300, 200))]))
        let before = try [a, b].map { try Data(contentsOf: scene.json(of: $0)) }
        broken.isOn = true
        // The other version does answer, and on a busy machine that may take a while.
        if !otherVersion { scene.controller.environment.timeout = .seconds(2) }
        service.crash()
        // It looks for another by itself, and only once.
        try #require(await waitUntil { scene.canvas.notice?.notice == (otherVersion ? .otherVersion : .noService) })

        for _ in 0..<2 {
            await scene.enter(b)
            #expect(scene.controller.document.id == a.id)
            #expect(scene.canvas.notice?.notice == (otherVersion ? .otherVersion : .noService))
        }
        // As with drawing an area, a choice does not try on its own.
        #expect(broken.attempts == 1)
        scene.controller.shutDown()
        #expect(try [a, b].map { try Data(contentsOf: scene.json(of: $0)) } == before)
        #expect(list(scene) == [a.id, b.id])
    }

    @Test(arguments: [true, false])
    func `updates cannot shut down an unavailable or mismatched service`(otherVersion: Bool) async throws {
        defer { folders.cleanUp() }
        let engine = TestUpdater(), service = TestService(), broken = Broken(otherVersion)
        engine.history.automatic = false
        engine.pause = .download
        let scene = Scene(service: service, versionSwitchTimeout: .milliseconds(200), updates: engine.flow) {
            if broken.isOn { try broken.channel() } else { try service.connect() }
        }
        defer { scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        _ = try await scene.open()
        engine.flow.runMenu()
        scene.click(try await scene.dialog("Nexo 1.2 disponível").confirmButton)
        try #require(await waitUntil { engine.paused })
        broken.isOn = true
        if !otherVersion { scene.controller.environment.timeout = .seconds(2) }
        service.crash()
        try #require(await waitUntil { scene.canvas.notice?.notice == (otherVersion ? .otherVersion : .noService) })
        engine.resume()
        let question = try await scene.dialog("Não foi possível salvar os terminais")
        #expect(question.titles == ["Voltar", "Tentar de novo"])
        #expect(broken.attempts == 1 && engine.installed.isEmpty && scene.quitRequests == 0)
        #expect(service.shells.allSatisfy { !$0.terminated })
    }

    /// Never answers, or answers that it is of another version.
    private final class Broken: @unchecked Sendable {
        private let otherVersion: Bool
        private let lock = NSLock()
        private var ends: [Channel] = []
        private var _isOn = false

        init(_ otherVersion: Bool) { self.otherVersion = otherVersion }

        var isOn: Bool {
            get { lock.withLock { _isOn } }
            set { lock.withLock { _isOn = newValue } }
        }
        var attempts: Int { lock.withLock { ends.count } }

        func channel() throws -> Channel {
            let (windowSide, serviceSide) = try TestService.pair()
            lock.withLock { ends.append(serviceSide) }
            if otherVersion {
                Task {
                    let answer = Result<HelloResponse, NexoError>.success(HelloResponse(version: protocolVersion + 1, terminals: []))
                    guard let hello = try? await serviceSide.next(), let n = try? Message.readNumber(hello.body),
                          let frame = try? Message.encode(answer, n: n) else { return }
                    serviceSide.send(frame)
                }
            }
            return windowSide
        }
    }
}
