import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoStorage
@testable import NexoUI
import Synchronization
import Testing

/// How a service of version 7 or 8 is asked to end what the person accepted: first with no terminal, which ends it when
/// nothing is running, and then with the ones that have a program.
func requestsToEnd(_ version: Int, running: [TerminalID]) -> [Request] {
    let looking: [Request] = [.hello(version: version), .clock, .quit(confirmed: [])]
    return running.isEmpty ? looking : looking + [.quit(confirmed: running)]
}

extension [Request] {
    /// The deadlines depend on when the test runs.
    var withoutDeadlines: [Request] {
        map { if case .quit(let confirmed, _, let saving, _) = $0 { .quit(confirmed: confirmed, saving: saving) } else { $0 } }
    }

    /// How many could end the service.
    var endings: Int {
        filter {
            switch $0 {
            case .quit, .shutdownService, .systemExit: true
            default: false
            }
        }.count
    }
}

/// Fake service speaking another protocol version, controllable by tests. As the real ones, it takes `clock` and `quit` only
/// after a hello of its own version.
private actor FakeOtherVersionService {
    static let clock = 1_000
    let version: Int
    private let otherProcess: ProcessToken?
    var terminals: [HelloResponse.Summary]
    /// Of `terminals`, in the same order.
    let ids = (0..<8).map { _ in TerminalID() }
    /// What is open from the moment a request arrives, by its number, from 1.
    private var laterTerminals: [Int: [HelloResponse.Summary]] = [:]
    /// The request with this number waits for its answer.
    private var heldRequest: Int?
    /// The answer to a `quit` that names everything.
    private var quitFailure: NexoError?
    /// Goes out right before each answer to `hello`.
    private var earlyEvent: Event?
    private var isMismatched = true
    var closeOnShutdown = true
    var holdShutdown = false
    /// Receives everything and answers nothing, with the channel open.
    var isSilent = false
    /// The same, only for the request to exit.
    var ignoresShutdown = false
    private(set) var requests: [Request] = []
    private var channels: [Channel] = []
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    /// As a real one, it is of another build. The process is the one of the tests, and nothing may be asked of it.
    init(version: Int = 8, isRecognized: Bool = true, terminals: [HelloResponse.Summary]) {
        self.version = version
        otherProcess = isRecognized ? nil : ProcessToken(pid: getpid(), version: 1)
        self.terminals = terminals
    }

    func setTerminals(_ updated: [HelloResponse.Summary]) {
        terminals = updated
    }

    func setTerminals(_ updated: [HelloResponse.Summary], atRequest number: Int) { laterTerminals[number] = updated }
    func holdRequest(_ number: Int?) { heldRequest = number }
    func sendBeforeHello(_ event: Event) { earlyEvent = event }
    func failQuit(_ failure: NexoError?) { quitFailure = failure }

    /// The ones with a program, as `busy` has them.
    var running: [RunningProgram] {
        zip(ids, terminals).compactMap { id, terminal in
            terminal.program.map { RunningProgram(id: id, program: $0.isEmpty ? nil : $0, folder: terminal.folder) }
        }
    }

    func setCloseOnShutdown(_ value: Bool) {
        closeOnShutdown = value
    }

    func setHoldShutdown(_ value: Bool) {
        holdShutdown = value
    }

    func setSilent(_ value: Bool) {
        isSilent = value
    }

    func setIgnoresShutdown(_ value: Bool) {
        ignoresShutdown = value
    }

    func releaseShutdown() {
        holdShutdown = false
        let waiters = shutdownWaiters
        shutdownWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func crash() {
        channels.forEach { $0.close() }
        channels.removeAll()
    }

    func connect() throws -> Channel {
        let (windowSide, serviceSide) = try TestService.pair(otherProcess: otherProcess)
        channels.append(serviceSide)
        Task {
            while let frame = try? await serviceSide.next(), let call = try? Message.readCall(frame.body) {
                if let request = call.request {
                    requests.append(request)
                    if let later = laterTerminals.removeValue(forKey: requests.count) { terminals = later }
                    while requests.count == heldRequest { try? await Task.sleep(for: .milliseconds(10)) }
                    if isSilent || (ignoresShutdown && [request].endings > 0) { continue }
                    switch request {
                    case .hello(let asked):
                        isMismatched = asked != version
                        if let earlyEvent, let frame = try? Message.encode(earlyEvent) { serviceSide.send(frame) }
                        let response = Result<HelloResponse, NexoError>.success(
                            HelloResponse(version: version, terminals: terminals)
                        )
                        if let reply = try? Message.encode(response, n: call.n) { serviceSide.send(reply) }
                    case .shutdownService:
                        if let reply = try? Message.encode(Result<Done, NexoError>.success(Done()), n: call.n) {
                            serviceSide.send(reply)
                        }
                        if await leave(serviceSide) { return }
                    case .clock where !isMismatched:
                        if let reply = try? Message.encode(Result<Int, NexoError>.success(Self.clock), n: call.n) {
                            serviceSide.send(reply)
                        }
                    case .quit(let confirmed, _, _, _) where !isMismatched:
                        let running = running
                        let result: Result<QuitResult, NexoError> = if !running.allSatisfy({ confirmed.contains($0.id) }) {
                            .success(.busy(running))
                        } else if let quitFailure {
                            .failure(quitFailure)
                        } else {
                            .success(.ended)
                        }
                        if let reply = try? Message.encode(result, n: call.n) { serviceSide.send(reply) }
                        if result == .success(.ended), await leave(serviceSide) { return }
                    default:
                        if let reply = try? Message.encode(Result<Done, NexoError>.failure(.versionMismatch), n: call.n) {
                            serviceSide.send(reply)
                        }
                    }
                }
            }
        }
        return windowSide
    }

    /// True when the connection is closed.
    private func leave(_ channel: Channel) async -> Bool {
        if holdShutdown { await withCheckedContinuation { shutdownWaiters.append($0) } }
        if closeOnShutdown { channel.close() }
        return closeOnShutdown
    }
}

private actor AttachRaceService {
    let changedBeforeAttach: Bool
    private(set) var attachesAnswered = 0

    init(changedBeforeAttach: Bool) {
        self.changedBeforeAttach = changedBeforeAttach
    }

    func connect() throws -> Channel {
        let (windowSide, serviceSide) = try TestService.pair()
        Task {
            var states: [TerminalID: TerminalState] = [:]
            while let frame = try? await serviceSide.next(), let call = try? Message.readCall(frame.body) {
                guard let request = call.request else { continue }
                switch request {
                case .hello:
                    let reply = Result<HelloResponse, NexoError>.success(HelloResponse(version: protocolVersion, terminals: []))
                    if let f = try? Message.encode(reply, n: call.n) { serviceSide.send(f) }
                case .appearance:
                    if let f = try? Message.encode(Result<Done, NexoError>.success(Done()), n: call.n) { serviceSide.send(f) }
                case .list:
                    if let f = try? Message.encode(Result<Session, NexoError>.success(Session(terminals: [])), n: call.n) { serviceSide.send(f) }
                case .inspectFolder(let folder, _):
                    let report = Result<FolderReport, NexoError>.success(.ready(path: folder, git: .none))
                    if let f = try? Message.encode(report, n: call.n) { serviceSide.send(f) }
                case .inspect:
                    if let f = try? Message.encode(Result<FolderInfo, NexoError>.success(FolderInfo(branch: nil)), n: call.n) { serviceSide.send(f) }
                case .open(let id, let project, let folder, _, _, let grid, _):
                    let state = TerminalState(id: id, project: project, pid: 42, folder: folder, branch: nil, shell: "zsh", agent: nil, program: nil, grid: grid)
                    states[id] = state
                    if let f = try? Message.encode(Result<TerminalState, NexoError>.success(state), n: call.n) { serviceSide.send(f) }
                case .attach(let id):
                    guard var state = states[id] else { continue }
                    if changedBeforeAttach {
                        var fresh = state
                        fresh.branch = "fresh"
                        if let event = try? Message.encode(Event.changed(fresh)) { serviceSide.send(event) }
                        state.branch = "stale"
                    } else {
                        state.branch = "from-attach"
                    }
                    if let f = try? Message.encode(Result<TerminalState, NexoError>.success(state), n: call.n) { serviceSide.send(f) }
                    attachesAnswered += 1
                default:
                    if let f = try? Message.encode(Result<Done, NexoError>.success(Done()), n: call.n) { serviceSide.send(f) }
                }
            }
        }
        return windowSide
    }
}

/// The least that `git` takes for a repository.
private func makeGitFolder(_ root: URL, head: String) throws -> URL {
    let git = root.appending(path: ".git", directoryHint: .isDirectory)
    for name in ["objects", "refs"] {
        try FileManager.default.createDirectory(at: git.appending(path: name), withIntermediateDirectories: true)
    }
    try Data((head + "\n").utf8).write(to: git.appending(path: "HEAD"))
    return root
}

// MARK: - S1, S2, S3: Exact stroke drawing, cancellations and reopening small terminals

/// Where the cells of a frame may be.
@MainActor
private func textArea(of frameView: TerminalFrameView) -> CGRect {
    typealias T = Metrics.Terminal
    let bounds = frameView.surface.bounds
    return CGRect(x: T.margin, y: T.topMargin, width: bounds.width - T.margin * 2, height: bounds.height - T.topMargin)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ExactStrokeTests {
    @Test(arguments: [
        (CGPoint(x: 600, y: 400), CGPoint(x: 760, y: 540), CGRect(x: 600, y: 400, width: 160, height: 140), Grid(columns: 15, rows: 2)),
        (CGPoint(x: 760, y: 400), CGPoint(x: 600, y: 540), CGRect(x: 600, y: 400, width: 160, height: 140), Grid(columns: 15, rows: 2)),
        (CGPoint(x: 600, y: 540), CGPoint(x: 760, y: 400), CGRect(x: 600, y: 400, width: 160, height: 140), Grid(columns: 15, rows: 2)),
        (CGPoint(x: 760, y: 540), CGPoint(x: 600, y: 400), CGRect(x: 600, y: 400, width: 160, height: 140), Grid(columns: 15, rows: 2)),
        (CGPoint(x: 100, y: 100), CGPoint(x: 250, y: 700), CGRect(x: 100, y: 100, width: 150, height: 600), Grid(columns: 13, rows: 26)),
        (CGPoint(x: 100, y: 200), CGPoint(x: 900, y: 335), CGRect(x: 100, y: 200, width: 800, height: 135), Grid(columns: 95, rows: 2)),
        (CGPoint(x: 100, y: 76), CGPoint(x: 1100, y: 760), CGRect(x: 100, y: 76, width: 1000, height: 684), Grid(columns: 120, rows: 31)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 610, y: 410), CGRect(x: 600, y: 400, width: 140, height: 130), Grid(columns: 12, rows: 2)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 590, y: 390), CGRect(x: 460, y: 270, width: 140, height: 130), Grid(columns: 12, rows: 2)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 900, y: 430), CGRect(x: 600, y: 400, width: 300, height: 130), Grid(columns: 32, rows: 2)),
        (CGPoint(x: 900, y: 700), CGPoint(x: 1300, y: 900), CGRect(x: 900, y: 634, width: 204, height: 130), Grid(columns: 20, rows: 2)),
    ] as [(CGPoint, CGPoint, CGRect, Grid)])
    func `S1 every stroke in the contract creates the exact frame and grid`(
        start: CGPoint, end: CGPoint, expectedFrame: CGRect, expectedGrid: Grid
    ) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        scene.mouse(.leftMouseDown, start.x, start.y)

        // At 5 pt from the start the preview is already visible at the exact stroke size, without jumping to the minimum.
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        let early = CGPoint(x: start.x + dx / length * 5, y: start.y + dy / length * 5)
        scene.mouse(.leftMouseDragged, early.x, early.y)
        let earlyPreview = try #require(scene.canvas.preview)
        #expect(earlyPreview.frame.width < CanvasElement.terminal.minimumSize.width)
        #expect(earlyPreview.frame.height < CanvasElement.terminal.minimumSize.height)

        scene.mouse(.leftMouseDragged, end.x, end.y)
        let previewFrame = try #require(scene.canvas.preview?.frame)
        #expect(scene.canvas.desk.contains(previewFrame))

        let matchesPreview = previewFrame.width >= CanvasElement.terminal.minimumSize.width
            && previewFrame.height >= CanvasElement.terminal.minimumSize.height
        let previewShot = matchesPreview ? try scene.screenshot() : nil

        scene.mouse(.leftMouseUp, end.x, end.y)
        #expect(scene.canvas.preview == nil)
        #expect(!scene.canvas.isToolActive)
        #expect(scene.canvas.dialog == nil)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = try #require(scene.canvas.frameViews.first)
        scene.window.layoutIfNeeded()
        #expect(frameView.frame == expectedFrame)
        #expect(frameView.state.grid == expectedGrid)

        // Every column and row fits inside the text area of the frame.
        let inside = textArea(of: frameView)
        #expect(inside.contains(frameView.surface.screen.frame))

        if matchesPreview, let previewShot {
            #expect(previewFrame == frameView.frame)
            // The preview and the final frame end on the same points.
            let frameShot = try scene.screenshot()
            let accent = Tokens.of(.light).accent
            let top = CGRect(x: expectedFrame.midX - 10, y: expectedFrame.minY, width: 20, height: 2)
            let bottom = CGRect(x: expectedFrame.midX - 10, y: expectedFrame.maxY - 2, width: 20, height: 2)
            let left = CGRect(x: expectedFrame.minX, y: expectedFrame.midY - 10, width: 2, height: 20)
            let right = CGRect(x: expectedFrame.maxX - 2, y: expectedFrame.midY - 10, width: 2, height: 20)
            for edge in [top, bottom, left, right] {
                #expect(previewShot.has(accent, in: edge))
            }
            let area = expectedFrame, terminal = TerminalPalette.of(.light).background
            for (inside, outside) in [
                (CGPoint(x: area.midX, y: area.minY + 2), CGPoint(x: area.midX, y: area.minY - 1)),
                (CGPoint(x: area.midX, y: area.maxY - 3), CGPoint(x: area.midX, y: area.maxY)),
                (CGPoint(x: area.minX + 2, y: area.midY), CGPoint(x: area.minX - 1, y: area.midY)),
                (CGPoint(x: area.maxX - 3, y: area.midY), CGPoint(x: area.maxX, y: area.midY)),
            ] {
                #expect(frameShot.color(Int(inside.x), Int(inside.y)).isNear(terminal), "\(inside)")
                #expect(!frameShot.color(Int(outside.x), Int(outside.y)).isNear(terminal), "\(outside)")
            }
        }
    }

    @Test func `S2 gestures that create nothing keep existing terminal and layout intact`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let existing = try await scene.open(at: 100, 100)
        let originalFrame = existing.frame
        let originalPID = existing.state.pid
        let originalLayout = try Data(contentsOf: scene.json)

        func verifyUnchanged() throws {
            #expect(scene.canvas.frameViews.count == 1)
            #expect(scene.canvas.frameViews.first?.frame == originalFrame)
            #expect(scene.canvas.frameViews.first?.state.pid == originalPID)
            #expect(scene.service.shells.count == 1)
            #expect(try Data(contentsOf: scene.json) == originalLayout)
        }

        // (a) Click without moving: creates nothing, tool stays on.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 800, 500)
        scene.mouse(.leftMouseUp, 800, 500)
        #expect(scene.canvas.isToolActive)
        try verifyUnchanged()

        // (b) 4 pt drag: creates nothing, tool stays on.
        scene.mouse(.leftMouseDown, 800, 500)
        scene.mouse(.leftMouseDragged, 804, 500)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 804, 500)
        #expect(scene.canvas.isToolActive)
        try verifyUnchanged()

        // (c) Drag and press Esc before releasing: tool turns off.
        scene.mouse(.leftMouseDown, 700, 300)
        scene.mouse(.leftMouseDragged, 900, 500)
        #expect(scene.canvas.preview != nil)
        scene.esc()
        #expect(!scene.canvas.isToolActive && scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 900, 500)
        try verifyUnchanged()

        // (d) Click the button that creates again: tool turns off.
        scene.pickTool()
        #expect(scene.canvas.isToolActive)
        scene.pickTool()
        #expect(!scene.canvas.isToolActive)
        try verifyUnchanged()

        // (e) Resign active while drawing: tool turns off.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 700, 300)
        scene.mouse(.leftMouseDragged, 900, 500)
        #expect(scene.canvas.preview != nil)
        scene.leaveFront()
        #expect(!scene.canvas.isToolActive && scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 900, 500)
        try verifyUnchanged()

        // (f) Drag onto the button that creates and release there: preview hides over it, tool turns off, nothing created.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 800, 400)
        scene.mouse(.leftMouseDragged, 700, 300)
        #expect(scene.canvas.preview != nil)
        scene.mouse(.leftMouseDragged, Scene.icon.x, Scene.icon.y)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, Scene.icon.x, Scene.icon.y)
        #expect(!scene.canvas.isToolActive)
        try verifyUnchanged()

        // (g) Drag onto the button that creates and leave back to (900, 600): preview hides over it and returns at stroke size.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 800, 400)
        scene.mouse(.leftMouseDragged, Scene.icon.x, Scene.icon.y)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseDragged, 900, 600)
        #expect(scene.canvas.preview?.frame == CGRect(x: 800, y: 400, width: 100, height: 200))
        scene.esc()
        scene.mouse(.leftMouseUp, 900, 600)
        try verifyUnchanged()
    }

    @Test func `S3 reopening preserves the smallest terminal and sizes unsaved terminals to fit their grids`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        scene.mouse(.leftMouseDown, 600, 400)
        scene.mouse(.leftMouseDragged, 610, 410)
        scene.mouse(.leftMouseUp, 610, 410)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let small = try #require(scene.canvas.frameViews.first)
        #expect(small.frame == CGRect(x: 600, y: 400, width: 140, height: 130))
        #expect(small.state.grid == Grid(columns: 12, rows: 2))
        let smallPID = small.state.pid

        // Open two more terminals directly on the same service without entries in the layout.
        let client = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { client.close() }
        let hugeID = TerminalID(), tinyID = TerminalID()
        _ = try await client.request(.open(id: hugeID, project: Scene.project, folder: Scene.home, expectedBranch: nil, grid: Grid(columns: 133, rows: 32)), as: TerminalState.self)
        _ = try await client.request(.open(id: tinyID, project: Scene.project, folder: Scene.home, expectedBranch: nil, grid: Grid(columns: 2, rows: 1)), as: TerminalState.self)

        let reopened = await scene.reopen()
        reopened.window.layoutIfNeeded()
        let smallBack = try #require(reopened.canvas.frameView(small.id))
        #expect(smallBack.frame == CGRect(x: 600, y: 400, width: 140, height: 130))
        #expect(smallBack.state.grid == Grid(columns: 12, rows: 2))
        #expect(smallBack.state.pid == smallPID)

        let hugeBack = try #require(reopened.canvas.frameView(hugeID))
        let hugeInside = textArea(of: hugeBack)
        #expect(hugeBack.state.grid == Grid(columns: 133, rows: 32))
        #expect(hugeInside.contains(hugeBack.surface.screen.frame))
        #expect(TerminalFrameView.grid(for: hugeBack.frame.size).columns >= 133)
        #expect(TerminalFrameView.grid(for: hugeBack.frame.size).rows >= 32)

        let tinyBack = try #require(reopened.canvas.frameView(tinyID))
        #expect(tinyBack.frame.size == CGSize(width: 140, height: 130))

        for frameView in reopened.canvas.frameViews {
            #expect(frameView.frame.width >= 140 && frameView.frame.height >= 130)
        }
    }

    @Test func `a terminal smaller than what can be drawn today comes back as it was, without the footer`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let id = try await scene.open().id
        let area = CGRect(x: 600, y: 400, width: 120, height: 110)
        let reopened = try await scene.reopen(with: CanvasDocument(id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: area)]))
        reopened.window.layoutIfNeeded()
        let frameView = try #require(reopened.canvas.frameView(id))
        #expect(frameView.frame == area && frameView.footer.isHidden)
        // The text goes down to the edge.
        #expect(frameView.surface.frame == CGRect(x: 1, y: 56, width: 118, height: 53))
        #expect(frameView.name.frame.maxX <= frameView.closeButton.frame.minX && frameView.enlargeButton.isHidden)
        reopened.click(frameView.closeButton)
        #expect(await waitUntil { reopened.canvas.frameViews.isEmpty })
    }
}

// MARK: - S5, S6, S7: Header agents, footer branch/folder and narrow layouts

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct FrameContentTests {
    @Test(arguments: Theme.allCases)
    func `S5 header shows agent icon and name, ignores terminal title, and returns to shell`(theme: Theme) async throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        let shell = scene.service.shells[0]
        let tokens = Tokens.of(theme)
        let iconRect = CGRect(x: 20, y: 15, width: 26, height: 26)

        func captureIcon() throws -> Data {
            let shot = try scene.screenshot(frameView)
            var bytes = Data()
            for y in Int(iconRect.minY)..<Int(iconRect.maxY) {
                for x in Int(iconRect.minX)..<Int(iconRect.maxX) {
                    let c = shot.color(x, y)
                    bytes.append(contentsOf: [c.r, c.g, c.b])
                }
            }
            return bytes
        }

        // Shell initially.
        #expect(frameView.name.text == "zsh")
        let shellShot = try scene.screenshot(frameView)
        #expect(shellShot.has(tokens.blue, in: iconRect))
        let shellPixels = try captureIcon()

        // Each agent updates name and full-color artwork icon (not tinted blue like the shell).
        var agentPixels: [Data] = [shellPixels]
        for (agent, expectedName) in [
            (Agent.claudeCode, "Claude Code"),
            (.codex, "Codex"),
            (.antigravity, "Antigravity"),
        ] as [(Agent, String)] {
            shell.inForeground = .program(name: agent.displayName, agent: agent)
            shell.emit(" ")
            #expect(await waitUntil { frameView.name.text == expectedName })
            let shot = try scene.screenshot(frameView)
            #expect(!shot.has(tokens.blue, in: iconRect))
            let pixels = try captureIcon()
            #expect(pixels != shellPixels)
            agentPixels.append(pixels)
        }
        // All four header icons look distinct.
        #expect(Set(agentPixels).count == 4)

        // Unknown programs and OSC title changes never change the header from the shell.
        shell.inForeground = .program(name: "npm", agent: nil)
        shell.emit("\u{1B}]0;Codex\u{07}\u{1B}]2;Claude Code\u{07}Claude Code")
        #expect(await waitUntil { frameView.name.text == "zsh" })

        shell.inForeground = .shell
        shell.emit(" ")
        #expect(await waitUntil { frameView.name.text == "zsh" })
    }

    @Test func `S6 footer tracks folder, branch, subfolder, worktree, detached HEAD, non-git and hostile names`() async throws {
        let root = TestFolder.new("s6")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let nexo = try makeGitFolder(root.appending(path: "nexo", directoryHint: .isDirectory), head: "ref: refs/heads/main")
        let src = nexo.appending(path: "src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)

        // Worktree pointing via relative gitdir.
        let wtGit = nexo.appending(path: ".git/worktrees/nexo-fix", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: wtGit, withIntermediateDirectories: true)
        try Data("ref: refs/heads/fix/timeout\n".utf8).write(to: wtGit.appending(path: "HEAD"))
        let worktree = root.appending(path: "nexo-fix", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: ../nexo/.git/worktrees/nexo-fix\n".utf8).write(to: worktree.appending(path: ".git"))

        let commit = "1234567" + String(repeating: "0", count: 33)
        let detached = try makeGitFolder(root.appending(path: "solto", directoryHint: .isDirectory), head: commit)
        let plain = root.appending(path: "docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let hostile = try makeGitFolder(
            root.appending(path: "hostile", directoryHint: .isDirectory),
            head: "ref: refs/heads/feat/\u{202E}evil\u{07}name"
        )

        let scene = Scene(home: root.path)
        await scene.controller.start()
        let frameView = try await scene.open()
        let shell = scene.service.shells[0]

        func moveTo(_ url: URL, folder expectedFolder: String, branch expectedBranch: String?) async throws {
            shell.folder = url.path
            shell.emit(" ")
            try #require(await waitUntil {
                frameView.folder.text == expectedFolder
                    && (expectedBranch == nil ? frameView.branch.isHidden : (!frameView.branch.isHidden && frameView.branch.text == expectedBranch))
            })
        }

        try await moveTo(nexo, folder: "~/nexo", branch: "main")
        // Branch switch in the same folder.
        try Data("ref: refs/heads/feature/login\n".utf8).write(to: nexo.appending(path: ".git/HEAD"))
        shell.emit(" ")
        #expect(await waitUntil { frameView.branch.text == "feature/login" })

        try await moveTo(src, folder: "~/nexo/src", branch: "feature/login")
        try await moveTo(worktree, folder: "~/nexo-fix", branch: "fix/timeout")
        try await moveTo(detached, folder: "~/solto", branch: "1234567")
        try await moveTo(plain, folder: "~/docs", branch: nil)
        try await moveTo(hostile, folder: "~/hostile", branch: "feat/evilname")
    }

    @Test func `attach applies state only when no live changed event arrived first`() async throws {
        // (1) Branch arrives in the `attach` response with no `.changed` event -> footer updates.
        // (2) A `.changed` event arrives before `attach` responds -> late `attach` does not overwrite it.
        for changedBeforeAttach in [false, true] {
            let service = AttachRaceService(changedBeforeAttach: changedBeforeAttach)
            let scene = Scene { try await service.connect() }
            await scene.controller.start()
            scene.drawArea()
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
            let frameView = try #require(scene.canvas.frameViews.first)
            let expected = changedBeforeAttach ? "fresh" : "from-attach"
            #expect(await waitUntil { frameView.branch.text == expected })
            // The service answers in order: once a request sent after the first `attach` was answered shows on the canvas,
            // the response to that `attach` has been handled too.
            try #require(await waitUntil { await service.attachesAnswered == 1 })
            scene.drawArea(CGRect(x: 100, y: 100, width: 200, height: 150))
            try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
            #expect(frameView.branch.text == expected)
        }
    }

    @Test func `the folder and the branch share a line, and the branch goes first`() throws {
        let font = Fonts.preview, folder = "~/Projects/nexo", branch = "feature/login"
        func share(_ folder: String, _ branch: String, keepsBranch: Bool = false, in room: CGFloat) -> [CGFloat]? {
            shareDestination(folder: folder, branch: branch, keepsBranch: keepsBranch, gap: 10, in: room, font: font)
                .map { [$0.folder, $0.branch] }
        }
        let least = [shortestWidth(folder, font), shortestWidth(branch, font)], room = least[0] + least[1] + 10
        #expect(share(folder, branch, in: room) == least)
        #expect(share(folder, branch, in: room - 1) == nil)
        #expect(share(folder, branch, keepsBranch: true, in: room) == nil)
        #expect(share("", branch, in: 400) == nil)
        // Two long ones get the same, and one that needs less leaves the rest to the other.
        let long = String(repeating: "exportar-", count: 20)
        #expect(share("~/" + long, long, in: 210) == [100, 100])
        let short = try #require(share("~", long, in: 210))
        #expect(short[0] < 20 && short[0] + short[1] == 200)
    }

    /// What a label draws at its width is what it would draw with room to spare: nothing cut at the end.
    private func drawsWhole(_ label: TextLabel) throws -> Bool {
        func image(_ width: CGFloat) throws -> Data {
            let copy = TextLabel(label.text, font: label.font, color: .black)
            copy.frame = CGRect(x: 0, y: 0, width: width, height: label.frame.height)
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 450, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 1800, bitsPerPixel: 32
            ))
            let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = context
            copy.draw(copy.bounds)
            context.flushGraphics()
            return Data(bytes: try #require(rep.bitmapData), count: 1800 * 20)
        }
        return try image(label.frame.width) == image(label.frame.width + 40)
    }

    @Test(arguments: ["main", "fix/timeout", "feature/login", "feature/a-branch-longer-than-any-frame-shows"])
    func `S7 a shortened folder or branch never loses its end, at any width`(branch: String) throws {
        let footer = FrameFooter(folder: Scene.home + "/Projects/nexo", branch: branch, home: Scene.home, theme: .light)
        let preview = TerminalPreviewView(theme: .light, folder: "~/Projects/nexo", branch: branch)
        for width in 120...400 {
            footer.frame = CGRect(x: 0, y: 0, width: width, height: 34)
            footer.layout()
            preview.frame = CGRect(x: 0, y: 0, width: width, height: 110)
            preview.layout()
            for (place, folderLabel, branchLabel, margin) in [
                ("footer", footer.folder, footer.branch, Metrics.Footer.rightMargin),
                ("preview", preview.folder, preview.branch, Metrics.TerminalPreview.margin),
            ] {
                #expect(try drawsWhole(folderLabel), "\(place), \(width): \(folderLabel.text)")
                guard !branchLabel.isHidden else { continue }
                #expect(try drawsWhole(branchLabel), "\(place), \(width): \(branchLabel.text)")
                #expect(folderLabel.frame.maxX < branchLabel.frame.minX, "\(place), \(width)")
                #expect(branchLabel.frame.maxX <= CGFloat(width) - margin, "\(place), \(width)")
            }
        }
    }

    @Test func `S7 narrow frames and previews truncate cleanly, never cover X, and keep full tooltip and accessibility`() async throws {
        let home = Scene.home
        let folderPath = home + "/Projects/nexo"
        let scene = Scene(home: home)
        await scene.controller.start()

        for width in [140, 150, 172, 339, 540] as [CGFloat] {
            let area = CGRect(x: 100, y: 100, width: width, height: 160)
            scene.drawArea(area)
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
            let frameView = try #require(scene.canvas.frameViews.first)

            for branch in ["main", "feature/login"] {
                let updated = TerminalState(
                    id: frameView.id, project: Scene.project, pid: frameView.state.pid, folder: folderPath, branch: branch,
                    shell: "zsh", agent: .claudeCode, program: "Claude Code", grid: frameView.state.grid
                )
                frameView.update(updated)
                scene.window.layoutIfNeeded()

                #expect(frameView.name.text == "Claude Code")
                #expect(frameView.name.accessibilityValue() as? String == "Claude Code")
                #expect(frameView.folder.accessibilityValue() as? String == "~/Projects/nexo")
                #expect(frameView.branch.accessibilityValue() as? String == branch)
                #expect(frameView.footer.toolTip?.contains("~/Projects/nexo") == true)
                #expect(frameView.footer.toolTip?.contains(branch) == true)

                // No overlaps among header name, close button, footer folder and footer branch.
                #expect(frameView.name.frame.maxX <= frameView.closeButton.frame.minX)
                // The icon that enlarges gives its place to the name before the name says nothing.
                #expect(frameView.enlargeButton.isHidden == (width < 171.5))
                #expect(frameView.name.frame.width >= 42)
                if !frameView.enlargeButton.isHidden {
                    #expect(frameView.name.frame.maxX <= frameView.enlargeButton.frame.minX)
                    #expect(frameView.enlargeButton.frame.maxX <= frameView.closeButton.frame.minX)
                }
                #expect(!frameView.folder.isHidden && !frameView.branch.isHidden)
                #expect(frameView.folder.frame.maxX < frameView.branch.frame.minX)
                #expect(frameView.branch.frame.maxX <= frameView.bounds.width)

                if width == 140 {
                    if branch == "main" {
                        #expect(frameView.folder.text == "~/P…xo" && frameView.branch.text == "main")
                    } else {
                        #expect(frameView.folder.text == "~/…xo" && frameView.branch.text == "fe…in")
                    }
                } else if width == 540 && branch == "feature/login" {
                    #expect(frameView.folder.text == "~/Projects/nexo" && frameView.branch.text == "feature/login")
                }
            }

            // Clicking the center of X closes this frame even in the smallest one.
            scene.click(frameView.closeButton)
            try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        }

        // Preview sizes from S7 plus zero-axis safety.
        let preview = TerminalPreviewView(theme: .light, folder: "~/Projects/nexo", branch: "feature/login")
        for (height, showsName, showsFolder) in [(51, false, false), (52, true, false), (79, true, false), (80, true, true)] {
            preview.frame = CGRect(x: 0, y: 0, width: 300, height: height)
            preview.layout()
            #expect(preview.showsName == showsName && preview.folder.isHidden != showsFolder, "\(height)")
            #expect(preview.branch.isHidden != showsFolder, "\(height)")
        }
        #expect(preview.bounds.contains(preview.name.frame) && preview.name.frame.maxY <= preview.folder.frame.minY)
        #expect(preview.bounds.contains(preview.folder.frame))
        #expect(preview.bounds.contains(preview.branch.frame))

        preview.frame = CGRect(x: 0, y: 0, width: 20, height: 200)
        preview.layout()
        #expect(preview.folder.isHidden && preview.branch.isHidden && !preview.showsName)

        // Zero width or height draws without crashing.
        for size in [CGSize(width: 5, height: 0), CGSize(width: 0, height: 50), .zero] {
            preview.frame = CGRect(origin: .zero, size: size)
            preview.layout()
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 10, pixelsHigh: 10, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            preview.cacheDisplay(in: CGRect(x: 0, y: 0, width: 10, height: 10), to: rep)
        }
    }
}

// MARK: - S8, S9, S10: Destination change, notices with tool active, closing only the chosen terminal

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct DestinationNoticeCloseTests {
    /// Reads the branch from the disk, and notes what each look found.
    private func git(noting looks: Record<String?>) -> LocalGit {
        LocalGit(timeout: .seconds(30)) { folder in
            let branch = LocalGit.readHead(of: folder)
            looks.add(branch)
            return branch
        }
    }

    @Test func `S8 branch change during stroke refuses to open, while change before stroke or slow inspect opens`() async throws {
        let repo = TestFolder.new("s8")
        defer { try? FileManager.default.removeItem(at: repo) }
        _ = try makeGitFolder(repo, head: "ref: refs/heads/main")

        // (a) Branch changes after the stroke starts -> destinationChanged notice, no shell opened.
        let looksA = Record<String?>()
        let sceneA = Scene(service: TestService(git: git(noting: looksA)), home: repo.path)
        await sceneA.controller.start()
        sceneA.pickTool()
        // The preview says `main` since the project opened, so only the looks themselves tell that they are over.
        try #require(await waitUntil { looksA.all == ["main"] })
        sceneA.mouse(.leftMouseDown, 200, 200)
        sceneA.mouse(.leftMouseDragged, 600, 500)
        // The one of the stroke.
        try #require(await waitUntil { looksA.all == ["main", "main"] })
        #expect(await waitUntil { sceneA.canvas.preview?.branch.text == "main" })
        try Data("ref: refs/heads/outra\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        sceneA.mouse(.leftMouseUp, 600, 500)
        try #require(await waitUntil { sceneA.canvas.notice != nil })
        #expect(sceneA.canvas.notice?.text.text == "A pasta de destino mudou. Desenhe a área novamente.")
        #expect(sceneA.canvas.notice?.button?.label.text == "Voltar")
        #expect(sceneA.canvas.frameViews.isEmpty)
        #expect(sceneA.service.shells.isEmpty)
        // The last one is of the service, before it opens.
        #expect(looksA.all == ["main", "main", "outra"])
        // Something to do again, not a failure: amber as in the design, and red only for what failed.
        #expect(sceneA.canvas.notice?.tint == ColorValue(0x835200))
        sceneA.window.appearance = NSAppearance(named: .darkAqua)
        #expect(await waitUntil { sceneA.canvas.notice?.tint == ColorValue(0xFFC56B) })
        sceneA.canvas.show(notice: .shellFailedToOpen)
        #expect(sceneA.canvas.notice?.tint == Tokens.of(.dark).error)

        // (b) Branch changes while tool is active, BEFORE the stroke starts -> opens without notice, footer shows `outra`.
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        let looksB = Record<String?>()
        let sceneB = Scene(service: TestService(git: git(noting: looksB)), home: repo.path)
        await sceneB.controller.start()
        sceneB.pickTool()
        try #require(await waitUntil { looksB.all == ["main"] })
        try Data("ref: refs/heads/outra\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        sceneB.mouse(.leftMouseDown, 200, 200)
        sceneB.mouse(.leftMouseDragged, 600, 500)
        sceneB.mouse(.leftMouseUp, 600, 500)
        try #require(await waitUntil { sceneB.canvas.frameViews.count == 1 })
        #expect(sceneB.canvas.notice == nil)
        // The one of the stroke already found the new branch.
        #expect(Array(looksB.all.prefix(2)) == ["main", "outra"])
        #expect(await waitUntil { sceneB.canvas.frameViews.first?.branch.text == "outra" })

        // (c) Inspect has not answered yet on release -> preview shows only folder and terminal opens.
        let gate = DispatchSemaphore(value: 0)
        let slowGit = LocalGit(timeout: .seconds(1)) { _ in
            gate.wait()
            return "main"
        }
        defer { gate.signal(); gate.signal(); gate.signal() }
        let service = TestService(git: slowGit, inspectFolder: { folder, _ in .ready(path: folder, git: .notChecked) })
        let sceneC = Scene(service: service, home: repo.path)
        await sceneC.controller.start()
        sceneC.pickTool()
        sceneC.mouse(.leftMouseDown, 200, 200)
        sceneC.mouse(.leftMouseDragged, 600, 500)
        let preview = try #require(sceneC.canvas.preview)
        #expect(preview.folder.text == "~")
        #expect(preview.branch.isHidden)
        sceneC.mouse(.leftMouseUp, 600, 500)
        try #require(await waitUntil { sceneC.canvas.frameViews.count == 1 })
        #expect(sceneC.canvas.notice == nil)
    }

    @Test func `a branch that changes during the stroke is noticed even when the first look answers after the release`() async throws {
        let gate = DispatchSemaphore(value: 0), looks = Mutex(0)
        defer { gate.signal() }
        // The first look is of the tool, the second of the stroke, and the third of the service before it opens.
        let git = LocalGit(timeout: .seconds(30)) { _ in
            let look = looks.withLock { value in
                value += 1
                return value
            }
            if look == 2 { gate.wait() }
            return look <= 2 ? "main" : "outra"
        }
        let service = TestService(git: git, inspectFolder: { folder, _ in .ready(path: folder, git: .notChecked) })
        let scene = Scene(service: service)
        await scene.controller.start()
        scene.pickTool()
        try #require(await waitUntil { looks.withLock { $0 } == 1 })
        scene.mouse(.leftMouseDown, 200, 200)
        scene.mouse(.leftMouseDragged, 600, 500)
        try #require(await waitUntil { looks.withLock { $0 } == 2 })
        scene.mouse(.leftMouseUp, 600, 500)
        gate.signal()
        try #require(await waitUntil { scene.canvas.notice != nil || !scene.canvas.frameViews.isEmpty })
        #expect(scene.canvas.notice?.text.text == "A pasta de destino mudou. Desenhe a área novamente.")
        #expect(service.shells.isEmpty && scene.canvas.frameViews.isEmpty)
    }

    @Test func `a stroke whose look the service did not answer opens nothing in the next one`() async throws {
        let gate = DispatchSemaphore(value: 0), looks = Mutex(0), hasStopped = Mutex(false)
        defer { gate.signal() }
        let git = LocalGit(timeout: .seconds(30)) { _ in
            let look = looks.withLock { value in
                value += 1
                return value
            }
            if look == 2 { gate.wait() }
            return "main"
        }
        let inspectFolder: FolderInspecting = { folder, _ in .ready(path: folder, git: .notChecked) }
        let stopped = TestService(git: git, inspectFolder: inspectFolder)
        let next = TestService(firstPID: 2000, inspectFolder: inspectFolder)
        let scene = Scene(service: next) {
            try hasStopped.withLock { $0 } ? next.connect() : stopped.connect()
        }
        await scene.controller.start()
        scene.pickTool()
        try #require(await waitUntil { looks.withLock { $0 } == 1 })
        scene.mouse(.leftMouseDown, 200, 200)
        scene.mouse(.leftMouseDragged, 600, 500)
        try #require(await waitUntil { looks.withLock { $0 } == 2 })
        scene.mouse(.leftMouseUp, 600, 500)
        hasStopped.withLock { $0 = true }
        stopped.crash()
        try #require(await waitUntil { next.connections == 1 && scene.controller.connection.client != nil })

        // Drawing again opens this one, and only this one.
        try await scene.open()
        #expect(next.shells.count == 1 && stopped.shells.isEmpty && scene.canvas.frameViews.count == 1)
    }

    @Test func `S9 notice buttons keep hand cursor and respond with tool active, while the rest of the notice draws`() async throws {
        let scene = Scene()
        await scene.controller.start()

        func cursor(_ point: CGPoint) -> NSCursor {
            scene.window.sendEvent(scene.pointer(.mouseMoved, point))
            return NSCursor.current
        }

        // First with "Tentar de novo" (noService / layoutNotSaved), then with "Voltar" (destinationChanged).
        for noticeKind in [CanvasNotice.noService, .destinationChanged] {
            var clicks = 0
            scene.canvas.show(notice: noticeKind) { clicks += 1 }
            scene.window.layoutIfNeeded()
            if !scene.canvas.isToolActive { scene.pickTool() }
            let notice = try #require(scene.canvas.notice)
            let button = try #require(notice.button)
            let buttonCenter = scene.center(button)
            let noticeTextPoint = CGPoint(x: notice.frame.minX + 30, y: notice.frame.midY)

            #expect(cursor(buttonCenter) == .pointingHand)
            scene.click(button)
            #expect(clicks == 1)
            #expect(scene.canvas.preview == nil)
            #expect(scene.canvas.frameViews.isEmpty)
            #expect(scene.canvas.isToolActive)

            #expect(cursor(noticeTextPoint) == Cursors.drawing)
        }

        // Starting a drag on the notice text (outside the button) draws a 200×150 area and creates the terminal.
        let notice = try #require(scene.canvas.notice)
        let start = CGPoint(x: notice.frame.minX + 30, y: notice.frame.midY)
        scene.mouse(.leftMouseDown, start.x, start.y)
        scene.mouse(.leftMouseDragged, start.x + 200, start.y - 150)
        #expect(scene.canvas.preview?.frame == CGRect(x: start.x, y: start.y - 150, width: 200, height: 150))
        scene.mouse(.leftMouseUp, start.x + 200, start.y - 150)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(scene.canvas.frameViews.first?.frame == CGRect(x: start.x, y: start.y - 150, width: 200, height: 150))
    }

    @Test func `S10 X, Cmd+W and exit close only the chosen terminal and ask for agent or unknown foreground`() async throws {
        // Free shell: X, Cmd+W, exit each close only the chosen one.
        for method in ["x", "cmdW", "exit"] {
            let scene = Scene()
            await scene.controller.start()
            let api = try await scene.open(at: 100, 100)
            let filters = try await scene.open(at: 540, 100)
            scene.service.shells[0].emit("\r\napi-kept")
            try #require(await waitUntil { api.text.contains("api-kept") })
            let apiPID = api.state.pid, apiFrame = api.frame

            switch method {
            case "x": scene.click(filters.closeButton)
            case "cmdW": scene.window.closeTerminal(nil)
            default: scene.service.shells[1].exit()
            }
            try #require(await waitUntil { scene.canvas.frameViews.map(\.id) == [api.id] })
            #expect(scene.canvas.dialog == nil)
            #expect(api.state.pid == apiPID && api.frame == apiFrame && api.text.contains("api-kept"))

            let reopened = await scene.reopen()
            #expect(reopened.canvas.frameViews.map(\.id) == [api.id])
            #expect(reopened.canvas.frameViews.first?.state.pid == apiPID)
        }

        // Agent in filtros and unknown foreground in api: both X and Cmd+W ask with the exact text.
        for useShortcut in [false, true] {
            let scene = Scene()
            await scene.controller.start()
            let api = try await scene.open(at: 100, 100)
            let filters = try await scene.open(at: 540, 100)
            scene.service.shells[0].folder = Scene.home + "/projects/api"
            scene.service.shells[0].inForeground = .unknown
            scene.service.shells[1].folder = Scene.home + "/projects/filtros"
            scene.service.shells[1].inForeground = .program(name: "Claude Code", agent: .claudeCode)
            scene.service.shells[0].emit(" ")
            scene.service.shells[1].emit(" ")
            try #require(await waitUntil { filters.name.text == "Claude Code" && api.name.text == "zsh" })

            // Close filtros (agent).
            if useShortcut { scene.window.closeTerminal(nil) } else { scene.click(filters.closeButton) }
            try #require(await waitUntil { scene.canvas.dialog != nil })
            #expect(scene.canvas.dialog?.text.text == "Claude Code está em execução na pasta filtros.")
            scene.click(try #require(scene.canvas.dialog?.cancelButton))
            #expect(scene.canvas.dialog == nil && !scene.service.shells[1].terminated)

            if useShortcut { scene.window.closeTerminal(nil) } else { scene.click(filters.closeButton) }
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.click(try #require(scene.canvas.dialog?.confirmButton))
            try #require(await waitUntil { scene.canvas.frameViews.map(\.id) == [api.id] })
            #expect(scene.service.shells[1].terminated && !scene.service.shells[0].terminated)

            // Now close api (unknown foreground).
            scene.mouse(.leftMouseDown, 120, 160)
            scene.mouse(.leftMouseUp, 120, 160)
            if useShortcut { scene.window.closeTerminal(nil) } else { scene.click(api.closeButton) }
            try #require(await waitUntil { scene.canvas.dialog != nil })
            #expect(api.name.text == "zsh")
            #expect(scene.canvas.dialog?.text.text == "Um programa está em execução na pasta api.")
            scene.click(try #require(scene.canvas.dialog?.confirmButton))
            try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
            #expect(scene.service.shells[0].terminated)
        }
    }
}

// MARK: - S11, S12: Service of another version

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OtherVersionSwitchTests {
    private static let title = "Os terminais abertos são de outra versão do Nexo"

    /// It goes on until the question is answered.
    private func start(_ scene: Scene) async throws -> DialogView {
        Task { await scene.controller.start() }
        return try await scene.dialog(Self.title)
    }

    @Test(arguments: ["space", "escape", "close", "button", "quit"])
    func newerData(action: String) async throws {
        let service = FakeOtherVersionService(version: protocolVersion + 1, terminals: [.init(program: "demo", folder: "/demo")])
        let scene = Scene { try await service.connect() }
        let folder = PrivateFolder(scene.base)
        try folder.write("data-version.json", Data(#"{"version":99}"#.utf8))
        try folder.write("workspaces.json", Data([0xff]))
        try folder.write(".pending.tmp", Data([1]))
        let before = Set(folder.names())
        let starting = Task { await scene.controller.start() }
        let dialog = try await scene.dialog("Estes dados são de uma versão mais nova")
        #expect(scene.canvas.frameViews.isEmpty && scene.canvas.toolbar.isHidden)
        #expect(dialog.buttons.map(\.label.text) == ["Encerrar"])
        #expect(scene.window.firstResponder === dialog.buttons[0])
        scene.key("\r", code: 36)
        #expect(scene.canvas.dialog === dialog)
        switch action {
        case "space": scene.key(" ", code: 49)
        case "escape": scene.esc()
        case "close": scene.click(dialog.closeButton)
        case "quit": #expect(await scene.controller.quit())
        default: scene.click(dialog.buttons[0])
        }
        await starting.value
        #expect(scene.quitRequests == (action == "quit" ? 0 : 1))
        if action != "quit" { #expect(await scene.controller.quit()) }
        scene.controller.shutDown()
        #expect(await service.requests.isEmpty)
        #expect(await service.running.count == 1)
        #expect(Set(folder.names()) == before)
        #expect(folder.read("workspaces.json", limit: 4) == .data(Data([0xff])))
    }

    @Test func newerListBeforeInitialMarker() async throws {
        let scene = Scene(), folder = PrivateFolder(scene.base)
        let newer = Data(#"{"version":99}"#.utf8)
        try folder.write("workspaces.json", newer)
        let starting = Task { await scene.controller.start() }
        let dialog = try await scene.dialog("Estes dados são de uma versão mais nova")
        scene.click(dialog.cancelButton)
        await starting.value
        #expect(scene.quitRequests == 1 && scene.service.connections == 0)
        #expect(folder.read("workspaces.json", limit: newer.count) == .data(newer))
        #expect(folder.read("data-version.json", limit: 1) == .missing)
    }

    @Test(arguments: [true, false])
    func initialDataWithLiveService(sameBuild: Bool) async throws {
        let current = TestService()
        let old = FakeOtherVersionService(version: protocolVersion, isRecognized: false, terminals: [])
        let scene = Scene(service: current) { sameBuild ? try current.connect() : try await old.connect() }
        let lock = try DataStore(base: scene.base, appVersion: "0.1.0").openService()
        defer { try? lock.close() }
        try FileManager.default.removeItem(at: scene.base.appending(path: "data-version.json"))
        scene.controller.environment.connectIfRunning = { throw NexoError.serviceUnavailable }
        scene.controller.environment.runningShells = { _ throws(NexoError) in [.init(program: "demo", folder: "/demo")] }
        let starting = Task { await scene.controller.start() }
        if !sameBuild {
            let dialog = try await scene.dialog(Self.title)
            scene.click(dialog.cancelButton)
        }
        await starting.value
        #expect(scene.controller.list.workspaces.count == 1)
        #expect(scene.quitRequests == (sameBuild ? 0 : 1))
        #expect(current.connections == (sameBuild ? 1 : 0))
        #expect(await old.requests.endings == 0)
        #expect(PrivateFolder(scene.base).names().contains("data-version.json"))
        scene.controller.shutDown()
    }

    @Test(arguments: [true, false])
    func openingDataNotice(denied: Bool) async throws {
        let scene = Scene()
        scene.controller.environment.openData = { _, _, _ in
            throw denied ? DataStore.Problem.accessDenied : DataStore.Problem.unreadable
        }
        let starting = Task { await scene.controller.start() }
        let dialog = try await scene.dialog("Não foi possível abrir os dados do Nexo")
        #expect(dialog.text.text == (denied ? "O Nexo não tem acesso à pasta dos dados." : "O Nexo não conseguiu ler a pasta dos dados."))
        #expect(scene.window.firstResponder === dialog.cancelButton)
        #expect(dialog.buttons.map(\.label.text) == ["Encerrar", "Tentar de novo"])
        scene.esc()
        await starting.value
        #expect(scene.quitRequests == 1 && scene.service.connections == 0)
    }

    @Test func dataOpeningRetry() async throws {
        let scene = Scene()
        let problems = Mutex<[DataStore.Problem]>([.openingNoSpace, .noSpace, .noAccess, .other])
        scene.controller.environment.openData = { base, version, willCapture in
            if let problem = problems.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw problem }
            return try DataStore(base: base, appVersion: version).openWindow(willCapture: willCapture)
        }
        let starting = Task { await scene.controller.start() }
        let opening = try await scene.dialog("Não foi possível abrir os dados do Nexo")
        #expect(opening.text.text == "Falta espaço neste Mac.")
        #expect(opening.secondary.text == "Libere espaço e tente de novo.")
        #expect(opening.buttons.map(\.label.text) == ["Encerrar", "Tentar de novo"])
        #expect(scene.window.firstResponder === opening.cancelButton)
        scene.click(opening.confirmButton)
        for (text, note) in [
            ("Falta espaço neste Mac.", "Libere espaço e tente de novo."),
            ("O Nexo não tem acesso à pasta dos dados.", "Confira a permissão da pasta e tente de novo."),
            ("Os dados continuam como estavam.", "Tente de novo."),
        ] {
            let dialog = try await scene.dialog("Não foi possível guardar uma cópia dos dados")
            #expect(scene.service.connections == 0 && scene.canvas.frameViews.isEmpty)
            #expect(dialog.text.text == text && dialog.note?.text == note)
            #expect(dialog.buttons.map(\.label.text) == ["Encerrar", "Tentar de novo"])
            #expect(scene.window.firstResponder === dialog.cancelButton)
            scene.click(dialog.confirmButton)
        }
        await starting.value
        #expect(scene.service.connections == 1 && scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(scene.quitRequests == 0)
    }

    @Test(arguments: [true, false])
    func serviceDuringUpgrade(exiting: Bool) async throws {
        let scene = Scene(), clock = ManualClock()
        let lock = try DataStore(base: scene.base, appVersion: "0.1.0").openService()
        defer { try? lock.close() }
        let silent = FakeOtherVersionService(terminals: [])
        await silent.setSilent(true)
        scene.controller.environment.silenceClock = clock
        scene.controller.environment.openData = { base, _, willCapture in
            try DataStore(base: base, appVersion: "0.2.0", format: 2).openWindow(willCapture: willCapture)
        }
        scene.controller.environment.connectIfRunning = {
            if exiting { throw NexoError.serviceUnavailable }
            return try await silent.connect()
        }
        let starting = Task { await scene.controller.start() }
        if exiting {
            try #require(await waitUntil { clock.waits == [.milliseconds(100)] })
            #expect(scene.canvas.notice == nil)
            try lock.close()
            clock.advance(by: .milliseconds(100))
        } else {
            try #require(await waitUntil { await silent.requests.count == 1 && clock.waits == [.seconds(3)] })
            #expect(scene.canvas.notice == nil)
            clock.advance(by: .seconds(3))
        }
        await starting.value
        #expect(scene.service.connections == (exiting ? 1 : 0))
        if exiting {
            #expect(scene.canvas.notice == nil)
        } else {
            #expect(scene.canvas.notice?.notice == .otherVersion)
            let quitting = scene.startQuitting()
            scene.click(try await scene.dialog("O serviço do Nexo não respondeu").cancelButton)
            #expect(await quitting.value == false)
            #expect(await silent.requests.endings == 0)
        }
        scene.controller.shutDown()
    }

    @Test func quitWhileCapturing() async throws {
        let scene = Scene(), gate = DispatchSemaphore(value: 0), writes = Mutex(0)
        defer { gate.signal() }
        scene.controller.environment.openData = { base, _, willCapture in
            var store = DataStore(base: base, appVersion: "0.2.0", format: 2)
            store.disk.write = { file, bytes in
                guard writes.withLock({ $0 += 1; return $0 }) == 1 else { throw DataStore.Problem.other }
                guard gate.wait(timeout: .now() + .seconds(30)) == .success else { throw DataStore.Problem.other }
                try file.write(contentsOf: bytes)
            }
            return try store.openWindow(willCapture: willCapture)
        }
        let starting = Task { await scene.controller.start() }
        try #require(await waitUntil { writes.withLock { $0 } == 1 })
        #expect(await scene.controller.quit())
        gate.signal()
        await starting.value
        #expect(writes.withLock { $0 } == 1)
        #expect(scene.service.connections == 0 && scene.canvas.dialog == nil)
        #expect(!PrivateFolder(scene.base).names().contains("data-version.json"))
        #expect(scene.controller.list.workspaces.isEmpty)
        scene.controller.shutDown()
    }

    @Test func serviceBeforeUpgrade() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "demo", folder: "/demo")])
        let scene = Scene()
        let folder = PrivateFolder(scene.base)
        let lock = try DataStore(base: scene.base, appVersion: "0.1.0").openService()
        scene.controller.environment.openData = { base, _, willCapture in
            try DataStore(base: base, appVersion: "0.2.0", format: 2).openWindow(willCapture: willCapture)
        }
        scene.controller.environment.connectIfRunning = { try await old.connect() }
        try folder.write(".pending.tmp", Data())
        let starting = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        #expect(scene.service.connections == 0 && folder.names().contains(".pending.tmp"))
        #expect(await old.requests == [.hello(version: protocolVersion)])
        try lock.close()
        scene.click(dialog.confirmButton)
        await starting.value
        #expect(await old.requests.endings > 0)
        #expect(scene.service.connections == 1 && !folder.names().contains(".pending.tmp"))
    }

    @Test func `S11a empty old-version service is replaced without asking`() async throws {
        let old = FakeOtherVersionService(terminals: [])
        let fresh = TestService()
        let phase = Mutex(0)
        let scene = Scene(service: fresh) {
            let useOld = phase.withLock { value in
                defer { value += 1 }
                return value == 0
            }
            return useOld ? try await old.connect() : try fresh.connect()
        }
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice == nil)
        let hello = Request.hello(version: protocolVersion)
        #expect(await old.requests.withoutDeadlines == [hello] + requestsToEnd(8, running: []))
        try await scene.open()
        #expect(fresh.shells.count == 1)
    }

    /// What the person finds when updating: a service from before the check between window and service, with a terminal or
    /// without any. It gets neither the theme nor a request for the terminals.
    @Test(arguments: [7, 8], [(true, true), (true, false), (false, true)])
    func `the service of a previous version only ends when the person says so, or with no terminal`(
        version: Int, _ choice: (hasTerminal: Bool, confirms: Bool)
    ) async throws {
        let (hasTerminal, confirms) = choice
        let old = FakeOtherVersionService(
            version: version, isRecognized: false, terminals: hasTerminal ? [.init(program: "npm", folder: "/tmp/api")] : []
        )
        let fresh = TestService()
        let scene = Scene(service: fresh) {
            let isReplaced = await old.requests.endings > 0
            return isReplaced ? try fresh.connect() : try await old.connect()
        }
        // It goes on only after the answer.
        let starting = Task { await scene.controller.start() }
        if hasTerminal {
            let dialog = try await scene.dialog("Os terminais abertos são de outra versão do Nexo")
            #expect(dialog.text.text == "Encerrar vai parar:")
            #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("npm", "api")], by: ==))
            #expect(dialog.secondary.text == "Eles voltam no mesmo lugar, com o texto anterior e um shell novo.")
            #expect([dialog.cancelButton, dialog.confirmButton].map(\.label.text) == ["Sair", "Encerrar e continuar"])
            #expect(await old.requests == [.hello(version: protocolVersion)])
            scene.click(confirms ? dialog.confirmButton : dialog.cancelButton)
        }
        if hasTerminal && !confirms {
            await starting.value
            #expect(scene.quitRequests == 1)
            #expect(await old.requests == [.hello(version: protocolVersion)])
            #expect(fresh.connections == 0)
        } else {
            await starting.value
            #expect(fresh.connections == 1)
            #expect(scene.canvas.dialog == nil && scene.quitRequests == 0)
            let hello = Request.hello(version: protocolVersion)
            let running = await old.running.map(\.id)
            #expect(running.count == (hasTerminal ? 1 : 0))
            #expect(await old.requests.withoutDeadlines == [hello] + requestsToEnd(version, running: running))
            // It gives up by itself at the same moment as the window, in its own clock.
            let deadlines = await old.requests.compactMap { request -> Int? in
                if case .quit(_, _, _, let until) = request { until } else { nil }
            }
            #expect(deadlines.count == (hasTerminal ? 2 : 1) && Set(deadlines).count == 1)
            let now = FakeOtherVersionService.clock
            #expect(deadlines.allSatisfy { $0 > now && $0 <= now + 60_000 })
        }
    }

    @Test func `S11b changed program list updates dialog text before shutting down on second click`() async throws {
        let old = FakeOtherVersionService(terminals: [
            .init(program: "npm", folder: "/tmp/api"),
            .init(program: "vim", folder: "/tmp/web"),
        ])
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        let dialog = try await start(scene)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("npm", "api"), ("vim", "web")], by: ==))
        #expect(dialog.secondary.text == "Eles voltam no mesmo lugar, com o texto anterior e um shell novo.")
        #expect(dialog.cancelButton.label.text == "Sair")
        #expect(dialog.confirmButton.label.text == "Encerrar e continuar")

        // vim exits while its terminal remains open; first click updates text without shutting down.
        await old.setTerminals([
            .init(program: "npm", folder: "/tmp/api"),
            .init(program: nil, folder: "/tmp/web"),
        ])
        scene.click(dialog.confirmButton)
        #expect(await waitUntil {
            scene.canvas.dialog?.text.text == "Encerrar vai parar:"
                && scene.canvas.dialog?.programItems.map(\.name) == ["npm"]
        })
        #expect(await old.requests.endings == 0)

        // Second click shuts down the old service and connects to the new one with an empty canvas.
        useOld.withLock { $0 = false }
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        #expect(await waitUntil { scene.canvas.dialog == nil && fresh.connections == 1 })
        #expect(scene.canvas.frameViews.isEmpty)
        #expect(await old.requests.endings > 0)
    }

    /// The text names six programs, cuts long names and skips idle shells: in each case it stays the same, and the list
    /// does not.
    @Test(arguments: [
        (6, .init(program: "vim", folder: "/tmp/seven")),
        (7, .init(program: nil, folder: "/tmp/eight")),
        (0, .init(program: "npm", folder: "/tmp/other/api")),
        (1, .init(program: "abcdefghijklmnopqrstuvwxyz-changed", folder: "/tmp/web")),
    ] as [(Int, HelloResponse.Summary)])
    func `S11 a list that changed asks again even when the text is the same`(index: Int, change: HelloResponse.Summary) async throws {
        var terminals: [HelloResponse.Summary] = [
            .init(program: "npm", folder: "/tmp/api"),
            .init(program: "abcdefghijklmnopqrstuvwxyz", folder: "/tmp/web"),
            .init(program: "top", folder: "/tmp/worker"),
            .init(program: "sleep", folder: "/tmp/four"),
            .init(program: "less", folder: "/tmp/five"),
            .init(program: "man", folder: "/tmp/six"),
            .init(program: "ssh", folder: "/tmp/seven"),
        ]
        let old = FakeOtherVersionService(terminals: terminals)
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        let dialog = try await start(scene)
        let shown = "Encerrar vai parar:"
        #expect(dialog.text.text == shown)
        #expect(dialog.programItems.count == 7)

        if index < terminals.count { terminals[index] = change } else { terminals.append(change) }
        let changed = HelloResponse(version: old.version, terminals: terminals)
        #expect(DialogContent.otherVersion(changed, home: Scene.home).text == shown)
        await old.setTerminals(terminals)
        useOld.withLock { $0 = false }
        // The question leaves during a check, so the requests tell how many checks came before the end.
        #expect(await waitUntil {
            if let dialog = scene.canvas.dialog { scene.click(dialog.confirmButton) }
            return fresh.connections == 1
        })
        let running = await old.running.map(\.id)
        #expect(await old.requests.withoutDeadlines
            == [.hello(version: protocolVersion), .hello(version: 8), .hello(version: protocolVersion)]
            + requestsToEnd(8, running: running))
    }

    @Test func `S11 extra emptying the list before confirm proceeds without a second click`() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        let dialog = try await start(scene)

        await old.setTerminals([])
        useOld.withLock { $0 = false }
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.canvas.dialog == nil && fresh.connections == 1 })
        #expect(await old.requests.withoutDeadlines == [.hello(version: protocolVersion)] + requestsToEnd(8, running: []))
    }

    enum ExitTrigger: CaseIterable {
        case button, esc, closeX
    }

    @Test(arguments: ExitTrigger.allCases)
    func `S12a-c Sair, Esc and X quit without touching the old service or layout`(trigger: ExitTrigger) async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let scene = Scene { try await old.connect() }
        let document = CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: UUID(), frame: CGRect(x: 200, y: 150, width: 540, height: 342)),
        ])
        try scene.layoutFile.write(document)
        let layoutBefore = try Data(contentsOf: scene.json)

        let dialog = try await start(scene)
        #expect(scene.window.firstResponder === dialog.cancelButton)

        // (d) Return does not confirm or shut down.
        scene.key("\r", code: 36)
        #expect(scene.canvas.dialog === dialog)
        #expect(scene.quitRequests == 0)

        switch trigger {
        case .button: scene.click(dialog.cancelButton)
        case .esc: scene.esc()
        case .closeX: scene.click(dialog.closeButton)
        }
        #expect(await waitUntil { scene.quitRequests == 1 })
        #expect(await old.requests == [.hello(version: protocolVersion)])
        #expect(try Data(contentsOf: scene.json) == layoutBefore)
    }

    @Test func `S12e timeout turns into retryable notice that re-checks the old service`() async throws {
        // Default timeout matches the contract (10 s).
        let defaultEnv = WindowEnvironment(
            connect: { try TestService().connect() }, base: TestFolder.new(), home: Scene.home,
            clipboard: FakeClipboard(), secureInput: FakeSecureInput(), folderPicker: FakeFolderPicker()
        )
        #expect(defaultEnv.versionSwitchTimeout == .seconds(10))

        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.setCloseOnShutdown(false)
        let scene = Scene(versionSwitchTimeout: .milliseconds(150)) { try await old.connect() }
        let dialog = try await start(scene)

        scene.click(dialog.confirmButton)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")

        // Clicking "Tentar de novo" checks again and brings the dialog back while the old service still has the terminal.
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.notice == nil)
    }

    @Test func `S12e an old service that stops answering the second check turns into the retryable notice`() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let scene = Scene(versionSwitchTimeout: .milliseconds(150)) { try await old.connect() }
        let dialog = try await start(scene)

        await old.setSilent(true)
        scene.click(dialog.confirmButton)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        // Nothing was asked to exit, because nobody knows what is running now.
        #expect(await old.requests == [.hello(version: protocolVersion), .hello(version: 8)])

        await old.setSilent(false)
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.notice == nil)
    }

    /// With a terminal the person confirms in the dialog. Without one the switch starts by itself.
    @Test(arguments: [true, false])
    func `S12e an old service that ignores the request to exit turns into the retryable notice`(hasTerminal: Bool) async throws {
        let old = FakeOtherVersionService(terminals: hasTerminal ? [.init(program: "npm", folder: "/tmp/api")] : [])
        await old.setIgnoresShutdown(true)
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh, versionSwitchTimeout: .seconds(1)) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        if hasTerminal {
            scene.click(try await start(scene).confirmButton)
        } else {
            Task { await scene.controller.start() }
        }
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(await old.requests.withoutDeadlines == [.hello(version: protocolVersion)] + requestsToEnd(8, running: []))
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")

        useOld.withLock { $0 = false }
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { fresh.connections == 1 })
        try await scene.open()
        #expect(scene.canvas.notice == nil)
        #expect(fresh.shells.count == 1)
    }

    @Test func `S12f and S12g old service crashing reconnects automatically, and drawing during switch creates nothing`() async throws {
        // (f) Old service crashes on its own while dialog is open -> dialog disappears and connects to new service.
        let old1 = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let fresh1 = TestService()
        let useOld1 = Mutex(true)
        let scene1 = Scene(service: fresh1) {
            let isOld = useOld1.withLock { $0 }
            return isOld ? try await old1.connect() : try fresh1.connect()
        }
        _ = try await start(scene1)

        useOld1.withLock { $0 = false }
        await old1.crash()
        #expect(await waitUntil { scene1.canvas.dialog == nil && fresh1.connections == 1 })

        // (g) Drawing while replacement is underway sends no open request and creates no frame.
        let old2 = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old2.setHoldShutdown(true)
        let fresh2 = TestService()
        let useOld2 = Mutex(true)
        let scene2 = Scene(service: fresh2) {
            let isOld = useOld2.withLock { $0 }
            return isOld ? try await old2.connect() : try fresh2.connect()
        }
        let dialog2 = try await start(scene2)
        useOld2.withLock { $0 = false }
        scene2.click(dialog2.confirmButton)
        try #require(await waitUntil { scene2.canvas.dialog == nil })

        // Try drawing while the old service is still shutting down.
        scene2.drawArea(CGRect(x: 200, y: 200, width: 400, height: 300))
        await old2.releaseShutdown()
        try #require(await waitUntil { fresh2.connections == 1 })
        #expect(scene2.canvas.frameViews.isEmpty)
        // An area drawn after the switch opens, and no other ever asked for a terminal.
        let opened = try await scene2.open(at: 100, 100)
        #expect(scene2.canvas.frameViews.map(\.id) == [opened.id])
        #expect(fresh2.shells.count == 1)
        let running = await old2.running.map(\.id)
        #expect(await old2.requests.withoutDeadlines
            == [.hello(version: protocolVersion)] + requestsToEnd(8, running: running))
    }

    /// The program starts after the window looked for the last time: before the first `quit` or between the two. Only the
    /// service sees it.
    @Test(arguments: [7, 8], [4, 5])
    func `what only a previous version saw running goes to the question`(version: Int, request: Int) async throws {
        let npm = HelloResponse.Summary(program: "npm", folder: "/tmp/api")
        let vim = HelloResponse.Summary(program: "vim", folder: "/tmp/web")
        let old = FakeOtherVersionService(version: version, terminals: [npm])
        await old.setTerminals([npm, vim], atRequest: request)
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        let starting = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).confirmButton)
        #expect(await waitUntil {
            scene.canvas.dialog?.text.text == "Encerrar vai parar:"
                && scene.canvas.dialog?.programItems.map(\.name) == ["npm", "vim"]
        })
        // It looked again, and nothing else is asked before the click.
        let hello = Request.hello(version: protocolVersion), ids = old.ids
        let refused: [Request] = [hello] + Array(requestsToEnd(version, running: [ids[0]]).prefix(request - 1)) + [hello]
        #expect(await old.requests.withoutDeadlines == refused)
        #expect(scene.canvas.notice == nil)

        useOld.withLock { $0 = false }
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        await starting.value
        #expect(fresh.connections == 1 && scene.canvas.dialog == nil)
        #expect(await old.requests.withoutDeadlines == refused + requestsToEnd(version, running: Array(ids[..<2])))
    }

    /// The same program in another folder, or another one in the same terminal.
    @Test(arguments: [("npm", "/tmp/web"), ("vim", "/tmp/api"), ("", "/tmp/api")])
    func `a previous version has to name the programs the person accepted`(program: String, folder: String) async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.setTerminals([.init(program: program, folder: folder)], atRequest: 4)
        let scene = Scene { try await old.connect() }
        scene.click(try await start(scene).confirmButton)
        #expect(await waitUntil { await old.requests.count == 5 && scene.canvas.dialog != nil })
        #expect(await old.requests.last == .hello(version: protocolVersion))
        #expect(await old.requests.endings == 1)
        scene.controller.shutDown()
    }

    @Test func `a previous version that got the request too late ends nothing, and the person may try again`() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.failQuit(.tooLate)
        let scene = Scene { try await old.connect() }
        scene.click(try await start(scene).confirmButton)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        let requests = await old.requests
        #expect(requests.endings == 2 && !requests.contains(.shutdownService))

        scene.click(try #require(scene.canvas.notice?.button))
        _ = try await scene.dialog(Self.title)
        #expect(scene.canvas.notice == nil)
        #expect(await old.requests.endings == 2)
        scene.controller.shutDown()
    }

    /// While the service answers the hello, the clock or the first `quit`.
    @Test(arguments: [2, 3, 4])
    func `a window that left asks nothing else of a previous version`(request: Int) async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.holdRequest(request)
        let scene = Scene { try await old.connect() }
        let starting = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).confirmButton)
        try #require(await waitUntil { await old.requests.count == request })
        scene.controller.shutDown()
        await old.holdRequest(nil)
        await starting.value
        let asked = await old.requests
        #expect(asked.count == request && asked.endings == (request == 4 ? 1 : 0))
    }

    /// The service answers only after the window left: something else is open, or the text could not be saved.
    @Test(arguments: [true, false])
    func `a window that left does not ask about the answer of a previous version`(changed: Bool) async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let request = changed ? 2 : 5
        if changed { await old.setTerminals([.init(program: "vim", folder: "/tmp/api")], atRequest: request) }
        await old.failQuit(.storageFailed)
        await old.holdRequest(request)
        let scene = Scene { try await old.connect() }
        let starting = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).confirmButton)
        try #require(await waitUntil { await old.requests.count == request })
        scene.controller.shutDown()
        await old.holdRequest(nil)
        // With a question open, it would not return.
        await starting.value
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await old.requests.endings == (changed ? 0 : 2))
    }

    /// It may come before the window knows of which version the service is.
    @Test func `what a previous version could not save is not told as of this one`() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.sendBeforeHello(.storage(saved: false))
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        let starting = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        #expect(scene.canvas.notice == nil)
        useOld.withLock { $0 = false }
        scene.click(dialog.confirmButton)
        await starting.value
        #expect(fresh.connections == 1 && scene.canvas.notice == nil)
    }

    /// The first one says it and closes before it tells its version, so the notice may only be of the second.
    @Test(arguments: [true, false])
    func `what this version could not save is told as soon as its list arrives`(isSecondFailing: Bool) async throws {
        let connections = Mutex(0)
        let scene = Scene {
            let number = connections.withLock { value in
                value += 1
                return value
            }
            let (windowSide, serviceSide) = try TestService.pair()
            Task {
                let failure = try Message.encode(.storage(saved: false))
                if number == 1 {
                    _ = try await serviceSide.next()
                    serviceSide.send(failure)
                    return serviceSide.close()
                }
                while let frame = try await serviceSide.next() {
                    let call = try Message.readCall(frame.body)
                    switch call.request {
                    case .hello:
                        let hello = HelloResponse(version: protocolVersion, terminals: [])
                        serviceSide.send(try Message.encode(Result<HelloResponse, NexoError>.success(hello), n: call.n))
                    case .list:
                        let session = Session(terminals: [])
                        serviceSide.send(try Message.encode(Result<Session, NexoError>.success(session), n: call.n))
                        if isSecondFailing { serviceSide.send(failure) }
                    case .inspectFolder(let folder, _):
                        let report = Result<FolderReport, NexoError>.success(.ready(path: folder, git: .none))
                        serviceSide.send(try Message.encode(report, n: call.n))
                    case .inspect:
                        let info = Result<FolderInfo, NexoError>.success(FolderInfo(branch: nil))
                        serviceSide.send(try Message.encode(info, n: call.n))
                    default:
                        serviceSide.send(try Message.encode(Result<Done, NexoError>.success(Done()), n: call.n))
                    }
                }
            }
            return windowSide
        }
        await scene.controller.start()
        let count = connections.withLock { $0 }
        #expect(count == 2)
        let text = "Não foi possível salvar o texto dos terminais neste Mac."
        if isSecondFailing {
            #expect(await waitUntil { scene.canvas.notice?.text.text == text })
        } else {
            #expect(scene.canvas.notice == nil)
        }
        scene.controller.shutDown()
    }

    /// With nothing open there is no question, so the last look is the only one.
    @Test func `a terminal that opens before the end stays in the versions that cannot check it`() async throws {
        let npm = HelloResponse.Summary(program: "npm", folder: "/tmp/api"), hello = Request.hello(version: protocolVersion)
        let old = FakeOtherVersionService(version: 6, terminals: [])
        await old.setTerminals([npm], atRequest: 2)
        let scene = Scene { try await old.connect() }
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        #expect(await old.requests == [hello, hello])

        let newer = FakeOtherVersionService(version: 8, terminals: [])
        await newer.setTerminals([npm], atRequest: 2)
        let other = Scene { try await newer.connect() }
        let dialog = try await start(other)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("npm", "api")], by: ==))
        // During the question the service has nothing to tell this window.
        #expect(await waitUntil { await newer.requests == [hello, .hello(version: 8), hello] })
        other.controller.shutDown()
    }
}
