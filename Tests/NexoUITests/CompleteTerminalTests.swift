import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

/// Fake service speaking another protocol version, controllable by tests.
private actor FakeOtherVersionService {
    let version: Int
    var terminals: [HelloResponse.Summary]
    var closeOnShutdown = true
    var holdShutdown = false
    /// Receives everything and answers nothing, with the channel open.
    var isSilent = false
    /// The same, only for the request to exit.
    var ignoresShutdown = false
    private(set) var requests: [Request] = []
    private var channels: [Channel] = []
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    init(version: Int = protocolVersion + 1, terminals: [HelloResponse.Summary]) {
        self.version = version
        self.terminals = terminals
    }

    func setTerminals(_ updated: [HelloResponse.Summary]) {
        terminals = updated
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
        let (windowSide, serviceSide) = try TestService.pair()
        channels.append(serviceSide)
        Task {
            while let frame = try? await serviceSide.next(), let call = try? Message.readCall(frame.body) {
                if let request = call.request {
                    requests.append(request)
                    if isSilent || (ignoresShutdown && request == .shutdownService) { continue }
                    switch request {
                    case .hello:
                        let response = Result<HelloResponse, NexoError>.success(
                            HelloResponse(version: version, terminals: terminals)
                        )
                        if let reply = try? Message.encode(response, n: call.n) { serviceSide.send(reply) }
                    case .shutdownService:
                        if let reply = try? Message.encode(Result<Done, NexoError>.success(Done()), n: call.n) {
                            serviceSide.send(reply)
                        }
                        if holdShutdown {
                            await withCheckedContinuation { shutdownWaiters.append($0) }
                        }
                        if closeOnShutdown {
                            serviceSide.close()
                            return
                        }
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
                    if let f = try? Message.encode(Result<[TerminalState], NexoError>.success([]), n: call.n) { serviceSide.send(f) }
                case .inspect:
                    if let f = try? Message.encode(Result<FolderInfo, NexoError>.success(FolderInfo(branch: nil)), n: call.n) { serviceSide.send(f) }
                case .open(let id, let folder, _, let grid):
                    let state = TerminalState(id: id, pid: 42, folder: folder, branch: nil, shell: "zsh", agent: nil, program: nil, grid: grid)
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

private func makeGitFolder(_ root: URL, head: String) throws -> URL {
    let git = root.appending(path: ".git", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
    try Data((head + "\n").utf8).write(to: git.appending(path: "HEAD"))
    return root
}

// MARK: - S1, S2, S3: Exact stroke drawing, cancellations and reopening small terminals

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ExactStrokeTests {
    @Test(arguments: [
        (CGPoint(x: 600, y: 400), CGPoint(x: 760, y: 520), CGRect(x: 600, y: 400, width: 160, height: 120), Grid(columns: 16, rows: 1)),
        (CGPoint(x: 760, y: 400), CGPoint(x: 600, y: 520), CGRect(x: 600, y: 400, width: 160, height: 120), Grid(columns: 16, rows: 1)),
        (CGPoint(x: 600, y: 520), CGPoint(x: 760, y: 400), CGRect(x: 600, y: 400, width: 160, height: 120), Grid(columns: 16, rows: 1)),
        (CGPoint(x: 760, y: 520), CGPoint(x: 600, y: 400), CGRect(x: 600, y: 400, width: 160, height: 120), Grid(columns: 16, rows: 1)),
        (CGPoint(x: 100, y: 100), CGPoint(x: 230, y: 700), CGRect(x: 100, y: 100, width: 130, height: 600), Grid(columns: 12, rows: 26)),
        (CGPoint(x: 100, y: 200), CGPoint(x: 900, y: 315), CGRect(x: 100, y: 200, width: 800, height: 115), Grid(columns: 96, rows: 1)),
        (CGPoint(x: 10, y: 70), CGPoint(x: 1110, y: 770), CGRect(x: 10, y: 70, width: 1100, height: 700), Grid(columns: 133, rows: 32)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 610, y: 410), CGRect(x: 600, y: 400, width: 120, height: 110), Grid(columns: 11, rows: 1)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 590, y: 390), CGRect(x: 480, y: 290, width: 120, height: 110), Grid(columns: 11, rows: 1)),
        (CGPoint(x: 600, y: 400), CGPoint(x: 900, y: 430), CGRect(x: 600, y: 400, width: 300, height: 110), Grid(columns: 33, rows: 1)),
        (CGPoint(x: 900, y: 700), CGPoint(x: 1300, y: 900), CGRect(x: 900, y: 670, width: 220, height: 110), Grid(columns: 23, rows: 1)),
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
        #expect(previewFrame.minY >= CanvasMetrics.topInset)
        #expect(scene.canvas.bounds.contains(previewFrame))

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
        let inside = frameView.surface.bounds.insetBy(dx: Metrics.Terminal.margin, dy: Metrics.Terminal.margin)
        #expect(inside.contains(frameView.surface.screen.frame))

        if matchesPreview, let previewShot {
            #expect(previewFrame == frameView.frame)
            // The borders of preview and final frame fall on the same points.
            let frameShot = try scene.screenshot()
            let blue = Tokens.of(.light).blue
            let border = Tokens.of(.light).frameBorder
            let top = CGRect(x: expectedFrame.midX - 10, y: expectedFrame.minY, width: 20, height: 2)
            let bottom = CGRect(x: expectedFrame.midX - 10, y: expectedFrame.maxY - 2, width: 20, height: 2)
            let left = CGRect(x: expectedFrame.minX, y: expectedFrame.midY - 10, width: 2, height: 20)
            let right = CGRect(x: expectedFrame.maxX - 2, y: expectedFrame.midY - 10, width: 2, height: 20)
            for edge in [top, bottom, left, right] {
                #expect(previewShot.has(blue, in: edge))
                #expect(frameShot.has(border, in: edge) || frameShot.has(blue, in: edge))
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

        // (d) Click toolbar icon again: tool turns off.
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
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(!scene.canvas.isToolActive && scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 900, 500)
        try verifyUnchanged()

        // (f) Drag onto toolbar and release there: preview hides over toolbar, tool turns off, nothing created.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 800, 400)
        scene.mouse(.leftMouseDragged, 700, 300)
        #expect(scene.canvas.preview != nil)
        scene.mouse(.leftMouseDragged, Scene.icon.x, Scene.icon.y)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, Scene.icon.x, Scene.icon.y)
        #expect(!scene.canvas.isToolActive)
        try verifyUnchanged()

        // (g) Drag onto toolbar and leave back to (900, 600): preview hides over toolbar and returns at stroke size.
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

    @Test func `S3 reopening preserves a 120x110 terminal and sizes unsaved terminals to fit their grids`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        scene.mouse(.leftMouseDown, 600, 400)
        scene.mouse(.leftMouseDragged, 610, 410)
        scene.mouse(.leftMouseUp, 610, 410)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let small = try #require(scene.canvas.frameViews.first)
        #expect(small.frame == CGRect(x: 600, y: 400, width: 120, height: 110))
        #expect(small.state.grid == Grid(columns: 11, rows: 1))
        let smallPID = small.state.pid

        // Open two more terminals directly on the same service without entries in the layout.
        let client = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { client.close() }
        let hugeID = TerminalID(), tinyID = TerminalID()
        _ = try await client.request(.open(id: hugeID, folder: Scene.home, expectedBranch: nil, grid: Grid(columns: 133, rows: 32)), as: TerminalState.self)
        _ = try await client.request(.open(id: tinyID, folder: Scene.home, expectedBranch: nil, grid: Grid(columns: 2, rows: 1)), as: TerminalState.self)

        let reopened = await scene.reopen()
        reopened.window.layoutIfNeeded()
        let smallBack = try #require(reopened.canvas.frameView(small.id))
        #expect(smallBack.frame == CGRect(x: 600, y: 400, width: 120, height: 110))
        #expect(smallBack.state.grid == Grid(columns: 11, rows: 1))
        #expect(smallBack.state.pid == smallPID)

        let hugeBack = try #require(reopened.canvas.frameView(hugeID))
        let hugeInside = hugeBack.surface.bounds.insetBy(dx: Metrics.Terminal.margin, dy: Metrics.Terminal.margin)
        #expect(hugeBack.state.grid == Grid(columns: 133, rows: 32))
        #expect(hugeInside.contains(hugeBack.surface.screen.frame))
        #expect(TerminalFrameView.grid(for: hugeBack.frame.size).columns >= 133)
        #expect(TerminalFrameView.grid(for: hugeBack.frame.size).rows >= 32)

        let tinyBack = try #require(reopened.canvas.frameView(tinyID))
        #expect(tinyBack.frame.size == CGSize(width: 120, height: 110))

        for frameView in reopened.canvas.frameViews {
            #expect(frameView.frame.width >= 120 && frameView.frame.height >= 110)
        }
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
        let iconRect = CGRect(x: 13, y: 8, width: 18, height: 18)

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

        // Each agent updates name and icon.
        var agentPixels: [Data] = [shellPixels]
        for (agent, expectedName, expectedColor) in [
            (Agent.claudeCode, "Claude Code", tokens.claude),
            (.codex, "Codex", tokens.blue),
            (.antigravity, "Antigravity", tokens.blue),
        ] as [(Agent, String, ColorValue)] {
            shell.inForeground = .program(name: agent.displayName, agent: agent)
            shell.emit(" ")
            #expect(await waitUntil { frameView.name.text == expectedName })
            let shot = try scene.screenshot(frameView)
            #expect(shot.has(expectedColor, in: iconRect))
            agentPixels.append(try captureIcon())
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
        let root = FileManager.default.temporaryDirectory.appending(path: "nexo-s6-\(UUID())", directoryHint: .isDirectory)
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

    @Test func `fitDestination enforces minimums, middle truncation and drop order`() {
        func check(_ folder: String, _ branch: String?, _ columns: Int, _ expected: (String, String?)?) {
            let result = fitDestination(folder: folder, branch: branch, columns: columns)
            #expect(result?.folder == expected?.0 && result?.branch == expected?.1)
        }
        let f = "~/Projects/nexo"
        check(f, "main", 11, ("~/P…xo", "main"))
        check(f, "feature/login", 11, ("~/…xo", "fe…in"))
        check(f, "feature/login", 10, ("~/Pro…nexo", nil))
        check(f, "main", 9, ("~/Pr…nexo", nil))
        check(f, "main", 5, ("~/…xo", nil))
        check(f, "main", 4, nil)
        check("~", "main", 6, ("~", "main"))
        check("~", "main", 5, ("~", nil))
        check("~", nil, 1, ("~", nil))
        check("~", nil, 0, nil)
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
            footer.frame = CGRect(x: 0, y: 0, width: width, height: 26)
            footer.layout()
            preview.frame = CGRect(x: 0, y: 0, width: width, height: 110)
            preview.layout()
            for (place, folderLabel, branchLabel, margin) in [
                ("footer", footer.folder, footer.branch, Metrics.Footer.rightMargin),
                ("preview", preview.folder, preview.branch, Metrics.TerminalPreview.rightMargin),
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

        for width in [120, 130, 160, 339, 540] as [CGFloat] {
            let area = CGRect(x: 100, y: 100, width: width, height: 160)
            scene.drawArea(area)
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
            let frameView = try #require(scene.canvas.frameViews.first)

            for branch in ["main", "feature/login"] {
                let updated = TerminalState(
                    id: frameView.id, pid: frameView.state.pid, folder: folderPath, branch: branch,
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
                #expect(frameView.enlargeButton.isHidden == (width < 146))
                #expect(frameView.name.frame.width >= 47)
                if !frameView.enlargeButton.isHidden {
                    #expect(frameView.name.frame.maxX <= frameView.enlargeButton.frame.minX)
                    #expect(frameView.enlargeButton.frame.maxX <= frameView.closeButton.frame.minX)
                }
                #expect(!frameView.folder.isHidden && !frameView.branch.isHidden)
                #expect(frameView.folder.frame.maxX < frameView.branch.frame.minX)
                #expect(frameView.branch.frame.maxX <= frameView.bounds.width)

                if width == 120 {
                    if branch == "main" {
                        #expect(frameView.folder.text == "~/P…xo" && frameView.branch.text == "main")
                    } else {
                        #expect(frameView.folder.text == "~/…xo" && frameView.branch.text == "fe…in")
                    }
                } else if width == 540 && branch == "feature/login" {
                    #expect(frameView.folder.text == "~/Projects/nexo" && frameView.branch.text == "feature/login")
                }
            }

            // Clicking the center of X closes this frame even at 120 pt.
            scene.click(frameView.closeButton)
            try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        }

        // Preview sizes from S7 plus zero-axis safety.
        let preview = TerminalPreviewView(theme: .light, folder: "~/Projects/nexo", branch: "feature/login")
        preview.frame = CGRect(x: 0, y: 0, width: 300, height: 35)
        preview.layout()
        #expect(preview.folder.isHidden && preview.branch.isHidden && !preview.showsIcon)

        preview.frame = CGRect(x: 0, y: 0, width: 300, height: 36)
        preview.layout()
        #expect(!preview.folder.isHidden && !preview.branch.isHidden && preview.showsIcon)
        #expect(preview.bounds.contains(preview.folder.frame))
        #expect(preview.bounds.contains(preview.branch.frame))

        preview.frame = CGRect(x: 0, y: 0, width: 20, height: 200)
        preview.layout()
        #expect(preview.folder.isHidden && preview.branch.isHidden && !preview.showsIcon)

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
    @Test func `S8 branch change during stroke refuses to open, while change before stroke or slow inspect opens`() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: "nexo-s8-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: repo) }
        _ = try makeGitFolder(repo, head: "ref: refs/heads/main")

        // (a) Branch changes after the stroke starts -> destinationChanged notice, no shell opened.
        let sceneA = Scene(home: repo.path)
        await sceneA.controller.start()
        sceneA.pickTool()
        sceneA.mouse(.leftMouseDown, 200, 200)
        sceneA.mouse(.leftMouseDragged, 600, 500)
        try #require(await waitUntil { sceneA.canvas.preview?.branch.text == "main" })
        try Data("ref: refs/heads/outra\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        sceneA.mouse(.leftMouseUp, 600, 500)
        try #require(await waitUntil { sceneA.canvas.notice != nil })
        #expect(sceneA.canvas.notice?.text.text == "A pasta de destino mudou. Desenhe a área novamente.")
        #expect(sceneA.canvas.notice?.button?.label.text == "Voltar")
        #expect(sceneA.canvas.frameViews.isEmpty)
        #expect(sceneA.service.shells.isEmpty)
        // Something to do again, not a failure: amber as in the design, and red only for what failed.
        #expect(sceneA.canvas.notice?.text.color == ColorValue(0x9D4A00).ns)
        sceneA.window.appearance = NSAppearance(named: .darkAqua)
        #expect(await waitUntil { sceneA.canvas.notice?.text.color == ColorValue(0xFFBD81).ns })
        sceneA.canvas.show(notice: .shellFailedToOpen)
        #expect(sceneA.canvas.notice?.text.color == Tokens.of(.dark).error.ns)

        // (b) Branch changes while tool is active, BEFORE the stroke starts -> opens without notice, footer shows `outra`.
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        let sceneB = Scene(home: repo.path)
        await sceneB.controller.start()
        sceneB.pickTool()
        // The window already has the answer of the first inspection, and it says `main`.
        try #require(await waitUntil { sceneB.canvas.previewBranch == "main" })
        try Data("ref: refs/heads/outra\n".utf8).write(to: repo.appending(path: ".git/HEAD"))
        sceneB.mouse(.leftMouseDown, 200, 200)
        sceneB.mouse(.leftMouseDragged, 600, 500)
        sceneB.mouse(.leftMouseUp, 600, 500)
        try #require(await waitUntil { sceneB.canvas.frameViews.count == 1 })
        #expect(sceneB.canvas.notice == nil)
        #expect(await waitUntil { sceneB.canvas.frameViews.first?.branch.text == "outra" })

        // (c) Inspect has not answered yet on release -> preview shows only folder and terminal opens.
        let gate = DispatchSemaphore(value: 0)
        let slowGit = LocalGit(timeout: .seconds(5)) { _ in
            gate.wait()
            return "main"
        }
        defer { gate.signal(); gate.signal(); gate.signal() }
        let sceneC = Scene(service: TestService(git: slowGit), home: repo.path)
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

            #expect(cursor(noticeTextPoint) == .crosshair)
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
            let api = try await scene.open(at: 80, 100)
            let filters = try await scene.open(at: 520, 100)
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
            let api = try await scene.open(at: 80, 100)
            let filters = try await scene.open(at: 520, 100)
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
            #expect(scene.canvas.dialog?.text.text == "Claude Code está em execução em filtros.")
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
            #expect(scene.canvas.dialog?.text.text == "Um programa está em execução em api.")
            scene.click(try #require(scene.canvas.dialog?.confirmButton))
            try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
            #expect(scene.service.shells[0].terminated)
        }
    }
}

// MARK: - S11, S12: Service of another version

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OtherVersionTests {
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
        #expect(await old.requests == [.hello(version: protocolVersion), .shutdownService])
        try await scene.open()
        #expect(fresh.shells.count == 1)
    }

    /// What the person finds when updating: the service of the version before, with a terminal or without any.
    @Test(arguments: [true, false], [true, false])
    func `the service of the previous version only ends when the person says so, or with no terminal`(
        hasTerminal: Bool, confirms: Bool
    ) async throws {
        let old = FakeOtherVersionService(
            version: protocolVersion - 1, terminals: hasTerminal ? [.init(program: "npm", folder: "/tmp/api")] : []
        )
        let fresh = TestService()
        let scene = Scene(service: fresh) {
            let isReplaced = await old.requests.contains(.shutdownService)
            return isReplaced ? try fresh.connect() : try await old.connect()
        }
        await scene.controller.start()
        if hasTerminal {
            let dialog = try #require(scene.canvas.dialog)
            #expect(dialog.text.text == "Encerrar vai parar: npm em api.")
            #expect([dialog.cancelButton, dialog.confirmButton].map(\.label.text) == ["Sair", "Encerrar e continuar"])
            #expect(await old.requests == [.hello(version: protocolVersion)])
            scene.click(confirms ? dialog.confirmButton : dialog.cancelButton)
        }
        if hasTerminal && !confirms {
            #expect(scene.quitCount == 1)
            #expect(await old.requests == [.hello(version: protocolVersion)])
            #expect(fresh.connections == 0)
        } else {
            try #require(await waitUntil { fresh.connections == 1 })
            #expect(scene.canvas.dialog == nil && scene.quitCount == 0)
            #expect(await old.requests.last == .shutdownService)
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
        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == "Os terminais abertos são de outra versão do Nexo")
        #expect(dialog.text.text == "Encerrar vai parar: npm em api e vim em web.")
        #expect(dialog.secondary.text == "Os terminais abertos serão fechados.")
        #expect(dialog.cancelButton.label.text == "Sair")
        #expect(dialog.confirmButton.label.text == "Encerrar e continuar")

        // vim exits while its terminal remains open; first click updates text without shutting down.
        await old.setTerminals([
            .init(program: "npm", folder: "/tmp/api"),
            .init(program: nil, folder: "/tmp/web"),
        ])
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { dialog.text.text == "Encerrar vai parar: npm em api." })
        #expect(scene.canvas.dialog === dialog)
        #expect(!(await old.requests).contains(.shutdownService))

        // Second click shuts down the old service and connects to the new one with an empty canvas.
        useOld.withLock { $0 = false }
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.canvas.dialog == nil && fresh.connections == 1 })
        #expect(scene.canvas.frameViews.isEmpty)
        #expect((await old.requests).contains(.shutdownService))
    }

    /// The text names three programs, cuts long names and skips idle shells: in each case it stays the same, and the list
    /// does not.
    @Test(arguments: [
        (3, .init(program: "vim", folder: "/tmp/four")),
        (4, .init(program: nil, folder: "/tmp/five")),
        (0, .init(program: "npm", folder: "/tmp/other/api")),
        (1, .init(program: "abcdefghi-changed-qrstuvwx", folder: "/tmp/web")),
    ] as [(Int, HelloResponse.Summary)])
    func `S11 a list that changed asks again even when the text is the same`(index: Int, change: HelloResponse.Summary) async throws {
        var terminals: [HelloResponse.Summary] = [
            .init(program: "npm", folder: "/tmp/api"),
            .init(program: "abcdefghijklmnopqrstuvwx", folder: "/tmp/web"),
            .init(program: "top", folder: "/tmp/worker"),
            .init(program: "sleep", folder: "/tmp/four"),
        ]
        let old = FakeOtherVersionService(terminals: terminals)
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)
        let shown = "Encerrar vai parar: npm em api, abcdefghi…qrstuvwx em web, top em worker e mais 1."
        #expect(dialog.text.text == shown)

        if index < terminals.count { terminals[index] = change } else { terminals.append(change) }
        #expect(DialogView.describeOtherVersion(terminals, home: Scene.home) == shown)
        await old.setTerminals(terminals)
        useOld.withLock { $0 = false }
        // A click during a check does nothing, so the requests tell how many checks came before the shutdown.
        #expect(await waitUntil {
            if scene.canvas.dialog === dialog { scene.click(dialog.confirmButton) }
            return fresh.connections == 1
        })
        let hello = Request.hello(version: protocolVersion)
        #expect(await old.requests == [hello, hello, hello, .shutdownService])
    }

    @Test func `S11 extra emptying the list before confirm proceeds without a second click`() async throws {
        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        let fresh = TestService()
        let useOld = Mutex(true)
        let scene = Scene(service: fresh) {
            let oldNow = useOld.withLock { $0 }
            return oldNow ? try await old.connect() : try fresh.connect()
        }
        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)

        await old.setTerminals([])
        useOld.withLock { $0 = false }
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.canvas.dialog == nil && fresh.connections == 1 })
        #expect((await old.requests).contains(.shutdownService))
    }

    @Test func `S11c and S11d format five programs with unreadable and long names, and idle shells`() {
        let five: [HelloResponse.Summary] = [
            .init(program: "", folder: "/tmp/api"),
            .init(program: "abcdefghijklmnopqrstuvwx", folder: "/tmp/web"),
            .init(program: "npm", folder: "/tmp/worker"),
            .init(program: "vim", folder: "/tmp/four"),
            .init(program: "top", folder: "/tmp/five"),
        ]
        let text = DialogView.describeOtherVersion(five, home: Scene.home)
        #expect(text == "Encerrar vai parar: um programa em api, abcdefghi…qrstuvwx em web, npm em worker e mais 2.")

        let idle: [HelloResponse.Summary] = [
            .init(program: nil, folder: "/tmp/a"),
            .init(program: nil, folder: "/tmp/b"),
        ]
        #expect(DialogView.describeOtherVersion(idle, home: Scene.home) == "Nenhum programa está rodando.")

        // The version dialog fits without overlaps even in the smallest window with three max-length items.
        let dialog = DialogView.otherVersion(terminals: five, home: Scene.home, theme: .light, onCancel: {}, onConfirm: {})
        dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
        dialog.layout()
        #expect(dialog.bounds.contains(dialog.card.frame))
        #expect(dialog.title.frame.maxX <= dialog.closeButton.frame.minX)
        #expect(dialog.secondary.frame.minY >= dialog.text.frame.maxY)
        #expect(dialog.secondary.frame.maxY <= dialog.confirmButton.frame.minY)
        #expect(dialog.cancelButton.frame.maxX < dialog.confirmButton.frame.minX)
        #expect(dialog.confirmButton.label.naturalWidth <= dialog.confirmButton.frame.width)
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

        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)
        #expect(scene.window.firstResponder === dialog.cancelButton)

        // (d) Return does not confirm or shut down.
        scene.key("\r", code: 36)
        #expect(scene.canvas.dialog === dialog)
        #expect(scene.quitCount == 0)

        switch trigger {
        case .button: scene.click(dialog.cancelButton)
        case .esc: scene.esc()
        case .closeX: scene.click(dialog.closeButton)
        }
        #expect(scene.quitCount == 1)
        #expect(await old.requests == [.hello(version: protocolVersion)])
        #expect(try Data(contentsOf: scene.json) == layoutBefore)
    }

    @Test func `S12e timeout turns into retryable notice that re-checks the old service`() async throws {
        // Default timeout matches the contract (10 s).
        let defaultEnv = CanvasController.Environment(
            connect: { try TestService().connect() },
            layoutFile: LayoutFile(base: FileManager.default.temporaryDirectory, id: UUID()),
            project: UUID(), home: Scene.home, clipboard: FakeClipboard()
        )
        #expect(defaultEnv.versionSwitchTimeout == .seconds(10))

        let old = FakeOtherVersionService(terminals: [.init(program: "npm", folder: "/tmp/api")])
        await old.setCloseOnShutdown(false)
        let scene = Scene(versionSwitchTimeout: .milliseconds(150)) { try await old.connect() }
        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)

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
        await scene.controller.start()
        let dialog = try #require(scene.canvas.dialog)

        await old.setSilent(true)
        scene.click(dialog.confirmButton)
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
        // Nothing was asked to exit, because nobody knows what is running now.
        let hello = Request.hello(version: protocolVersion)
        #expect(await old.requests == [hello, hello])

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
        let start = Task { await scene.controller.start() }
        if hasTerminal {
            await start.value
            scene.click(try #require(scene.canvas.dialog?.confirmButton))
        }
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(await old.requests.last == .shutdownService)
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
        await scene1.controller.start()
        try #require(scene1.canvas.dialog != nil)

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
        await scene2.controller.start()
        let dialog2 = try #require(scene2.canvas.dialog)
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
        let hello = Request.hello(version: protocolVersion)
        #expect(await old2.requests == [hello, hello, .shutdownService])
    }
}
