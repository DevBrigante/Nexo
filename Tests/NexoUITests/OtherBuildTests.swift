import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing

/// The window against the real service of another build, in another process. In the place of the socket, a connection arrives
/// through one the service inherits.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct OtherBuildTests {
    private static let title = "Os terminais abertos são de outra versão do Nexo"
    private static let notice = "Os terminais abertos são de outra versão do Nexo."
    private static let notSaved = "Não foi possível salvar o texto dos terminais"

    /// Which side does not recognize the other. A change in the looks alone leaves the service the same.
    enum Difference: CaseIterable { case both, onlyWindow }

    /// Stands for the app on the disk: who the window finds, and what it starts when there is nobody.
    private actor Mac {
        let home: URL
        /// The program of the tests is the window.
        let window: CodeHash
        let service: CodeHash
        /// Of a program that is neither.
        let stranger: CodeHash
        private(set) var current: DetachedService?
        private(set) var started = 0
        /// What the next service answers to. Another build on the disk answers to another window.
        var startsAnotherBuild = false

        init(home: URL) throws {
            self.home = home
            window = try #require(CodeHash.ofSelf())
            service = try #require(builtProgram("nexo-service").flatMap(CodeHash.ofFile))
            stranger = try #require(builtProgram("fake-peer").flatMap(CodeHash.ofFile))
        }

        func start(answeringTo window: CodeHash) throws -> DetachedService {
            let service = try DetachedService(home: home, trusting: window)
            started += 1
            current = service
            return service
        }

        func put(_ service: DetachedService) { current = service }
        func setStartsAnotherBuild(_ value: Bool) { startsAnotherBuild = value }

        /// What the window expects of a service that is not running yet is always the one it starts.
        func connect(_ difference: Difference) async throws -> Channel {
            if current?.isRunning != true { _ = try start(answeringTo: startsAnotherBuild ? stranger : window) }
            let isOld = started == 1 || startsAnotherBuild
            return try await current!.connect(expecting: isOld && difference == .both ? stranger : service)
        }
    }

    /// Stands between the window and the service in the connections that ask it to end, and keeps its answers until released.
    private actor LateAnswer {
        private var keepsAnswers = false
        private var released = false
        private(set) var isHolding = false
        /// The connections with a kept answer that the window has not let go.
        private(set) var openConnections = 0

        /// For the connections that begin from now on.
        func setKeepsAnswers(_ value: Bool) { keepsAnswers = value }
        func release() { released = true }

        func connect(to mac: Mac) async throws -> Channel {
            let keepsAnswers = keepsAnswers
            let far = try await mac.connect(.both)
            guard keepsAnswers else { return far }
            let (windowSide, near) = try TestService.pair(otherProcess: far.otherProcess)
            openConnections += 1
            Task {
                while let frame = try? await near.next() { far.send(frame) }
                openConnections -= 1
            }
            Task {
                while let frame = try? await far.next() {
                    isHolding = true
                    while !released { try? await Task.sleep(for: .milliseconds(10)) }
                    near.send(frame)
                }
                near.close()
            }
            return windowSide
        }
    }

    private final class Shells: Sendable {
        let answer = Mutex<Result<[HelloResponse.Summary], NexoError>>(.success([]))
        /// The system takes this long to say what is open.
        let isHeld = Mutex(false)
        let isReading = Mutex(false)
        /// Takes the place of `answer` once that one was read.
        private let next = Mutex<Result<[HelloResponse.Summary], NexoError>?>(nil)
        private static func list(_ programs: [String?]) -> Result<[HelloResponse.Summary], NexoError> {
            .success(programs.map { .init(program: $0, folder: "/tmp/api") })
        }
        func set(_ programs: [String?]) { answer.withLock { $0 = Self.list(programs) } }
        func set(_ programs: [String?], afterOneRead later: [String?]) {
            next.withLock { $0 = Self.list(later) }
            set(programs)
        }
        func fail() { answer.withLock { $0 = .failure(.serviceUnavailable) } }
        @Sendable func read(_ pid: pid_t) throws(NexoError) -> [HelloResponse.Summary] {
            isReading.withLock { $0 = true }
            while isHeld.withLock({ $0 }) { usleep(10_000) }
            let current = answer.withLock { $0 }
            let later = next.withLock { next in
                defer { next = nil }
                return next
            }
            if let later { answer.withLock { $0 = later } }
            return try current.get()
        }
    }

    /// Lives through the signal that asks a service to end, as the real one does, and tells of each one it got.
    private final class SignalListener {
        let process: ChildProcess
        private let output: Int32
        private var received = ""

        init() throws {
            var ends: [Int32] = [0, 0]
            try #require(pipe(&ends) == 0)
            defer { close(ends[1]) }
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
            output = ends[0]
            // It writes the first letter once the signal does not end it anymore.
            let script = "trap 'printf s >&3' USR1; printf r >&3; while :; do /bin/sleep 0.05; done"
            process = try ChildProcess(URL(filePath: "/bin/sh"), ["-c", script], descriptors: [ends[1]])
        }

        deinit { close(output) }

        /// `r` when it is ready, and then `s` for each signal.
        func heard() -> String {
            var byte: UInt8 = 0
            while read(output, &byte, 1) == 1 { received.append(Character(UnicodeScalar(byte))) }
            return received
        }
    }

    /// With `Scene.project` in the list, as a window that was here before leaves it.
    private func home() throws -> URL {
        let home = TestFolder.new()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try WorkspaceFile(base: home).write(WorkspaceList([Workspace(id: Scene.project, folder: Scene.home)]))
        return home
    }

    /// With `shells`, the test says what the system lists, except in a service this window started and knows.
    private func scene(
        _ mac: Mac, _ difference: Difference = .both, shells: Shells? = nil, versionSwitchTimeout: Duration = .seconds(60)
    ) async -> Scene {
        let scene = Scene(base: mac.home, versionSwitchTimeout: versionSwitchTimeout) { try await mac.connect(difference) }
        if let shells { scene.controller.environment.runningShells = shells.read }
        return scene
    }

    /// For a scene with little time for the switch. It counts for the first list too, and on a busy machine it may be over
    /// before the window has one. Then the person tries again.
    private func questionInShortTime(_ scene: Scene) async throws -> DialogView {
        while true {
            try #require(await waitUntil { scene.canvas.dialog != nil || scene.canvas.notice?.text.text == Self.notice })
            if scene.canvas.dialog != nil { return try await scene.dialog(Self.title) }
            scene.click(try #require(scene.canvas.notice?.button))
        }
    }

    /// A shell of the real service, which it does not end without a window having seen it. The connection keeps it reachable.
    private func openShell(_ client: NexoClient) async throws {
        _ = try await client.request(
            .open(
                id: TerminalID(), project: Scene.project, folder: Scene.home, expectedBranch: nil,
                grid: TerminalFrameView.grid(for: CGSize(width: 540, height: 342))
            ), as: TerminalState.self
        )
    }

    @Test(arguments: Difference.allCases)
    func `with no shell open, the service is replaced without a question`(difference: Difference) async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home)
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, difference)
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(!old.isRunning && old.process.exitCode() == 0)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    @Test func `only one service is replaced without a question`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home)
        let old = try await mac.start(answeringTo: mac.stranger)
        await mac.setStartsAnotherBuild(true)
        let scene = await scene(mac)
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        #expect(dialog.text.text == "Nenhum programa está rodando.")
        #expect(!old.isRunning)
        #expect(await mac.started == 2)

        // Going on asks again, and never by itself.
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { await mac.started == 3 })
        let another = try await scene.dialog(Self.title)
        scene.click(another.buttons[0])
        await start.value
        #expect(scene.quitRequests == 1)
        #expect(await mac.started == 3)
        #expect(await mac.current?.isRunning == true)
    }

    @Test func `the worktrees are not behind the question, whose terminals are not there yet`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let area = AreaDisplay(
            id: UUID(), title: "feat/copia", isDetached: false, folder: "~/loja-copia",
            areaFrame: CGRect(x: 60, y: 160, width: 400, height: 200), isEmpty: false, isHighlighted: false
        )
        scene.canvas.show(areas: [area])
        let view = try #require(scene.canvas.areaViews.first)
        #expect(!view.isHiddenOrHasHiddenAncestor)
        for content in [DialogContent.otherVersion(HelloResponse(version: 7, terminals: []), home: Scene.home), .otherVersionNotSaved] {
            scene.canvas.show(dialog: DialogView(content, theme: .light) { _ in })
            scene.canvas.show(areas: [area])
            #expect(view.isHiddenOrHasHiddenAncestor)
            scene.canvas.show(dialog: nil)
            #expect(!view.isHiddenOrHasHiddenAncestor)
        }
    }

    @Test(arguments: Difference.allCases)
    func `leaving ends nothing, and going on ends the service`(difference: Difference) async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep", nil])
        let old = try await mac.start(answeringTo: mac.stranger)
        let leaving = await scene(mac, difference, shells: shells)
        let first = Task { await leaving.controller.start() }
        var dialog = try await leaving.dialog(Self.title)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("sleep", "api")], by: ==))
        #expect(dialog.secondary.text == "Eles voltam no mesmo lugar, com o texto anterior e um shell novo.")
        #expect(dialog.titles == ["Sair", "Encerrar e continuar"])
        leaving.click(dialog.buttons[0])
        await first.value
        #expect(leaving.quitRequests == 1)
        leaving.controller.shutDown()
        #expect(old.isRunning)

        let scene = await scene(mac, difference, shells: shells)
        let second = Task { await scene.controller.start() }
        dialog = try await scene.dialog(Self.title)
        // Something started meanwhile, so it asks again.
        shells.set(["sleep", "tail"])
        scene.click(dialog.buttons[1])
        #expect(await waitUntil {
            scene.canvas.dialog?.text.text == "Encerrar vai parar:"
                && scene.canvas.dialog?.programItems.map(\.name) == ["sleep", "tail"]
        })
        #expect(old.isRunning)
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        await second.value
        #expect(!old.isRunning && old.process.exitCode() == 0)
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    /// The real service of the tests always has the number of the window.
    @Test(arguments: [
        (9, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (10, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (11, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (12, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (13, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (15, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (protocolVersion + 1, "Este Nexo é mais antigo, e os terminais podem não voltar."),
    ])
    func `a service that checks its windows ends by the signal, whatever its number`(version: Int, ending: String) async throws {
        let program = try ChildProcess(URL(filePath: "/bin/sleep"), ["600"]), fresh = TestService(), shells = Shells()
        shells.set(["npm"])
        let process = ProcessToken(pid: program.pid, version: 0)
        let connections = Mutex(0), requests = Record<Request?>()
        let scene = Scene(service: fresh) {
            let number = connections.withLock { value in
                value += 1
                return value
            }
            // The first one finds it, and the second one asks it to end.
            if number > 2 { return try fresh.connect() }
            let (window, far) = try TestService.pair(otherProcess: process)
            Task {
                while let frame = try? await far.next(), let call = try? Message.readCall(frame.body) {
                    requests.add(call.request)
                    let hello = Result<HelloResponse, NexoError>.success(HelloResponse(version: version, terminals: []))
                    if let answer = try? Message.encode(hello, n: call.n) { far.send(answer) }
                }
            }
            return window
        }
        scene.controller.environment.runningShells = shells.read
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        #expect(
            dialog.text.text == "Encerrar vai parar:"
                && dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("npm", "api")], by: ==)
                && dialog.secondary.text == ending
        )
        #expect(program.exitCode() == nil)

        scene.click(dialog.buttons[1])
        await start.value
        #expect(program.exitCode() == -SIGUSR1)
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(fresh.connections == 1)
        // Nothing else was asked of it.
        let hello = Request.hello(version: protocolVersion)
        #expect(requests.all == [hello, hello])
        scene.controller.shutDown()
    }

    @Test func `when the system does not say what is open, nothing ends`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.fail()
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells)
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == Self.notice)
        #expect(old.isRunning)

        shells.set(["sleep"])
        scene.click(try #require(scene.canvas.notice?.button))
        let dialog = try await scene.dialog(Self.title)
        #expect(scene.canvas.notice == nil)

        // The same between the question and the answer.
        shells.fail()
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { scene.canvas.notice?.text.text == Self.notice })
        #expect(old.isRunning)
        scene.controller.shutDown()
    }

    /// The programs are listed for real, and only the question about the parent of each one fails.
    @Test func `when the system does not say whose a program is, nothing ends`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), program = try ChildProcess(URL(filePath: "/bin/sleep"), ["600"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac)
        scene.controller.environment.runningShells = { _ throws(NexoError) in
            try RunningShells.of(service: getpid()) { _ in
                errno = EPERM
                return -1
            }
        }
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.notice?.text.text == Self.notice)
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
        #expect(await !waitUntil(.milliseconds(500)) { !old.isRunning })
        #expect(program.exitCode() == nil)
        #expect(await mac.started == 1)
        scene.controller.shutDown()
    }

    @Test func `a service the system does not let this window reach is not one that is gone`() async throws {
        // It runs on every Mac, and belongs to another user.
        let service = ProtectedService(
            ProcessToken(pid: 1, version: 0), version: protocolVersion, connect: { throw NexoError.serviceUnavailable },
            runningShells: { _ in [] }, onExit: {}
        )
        defer { service.close() }
        await #expect(throws: NexoError.serviceUnavailable) { try await service.hello() }
    }

    @Test func `a service that does not end is not killed`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells, versionSwitchTimeout: .seconds(1))
        Task { await scene.controller.start() }
        let dialog = try await questionInShortTime(scene)
        old.process.signal(SIGSTOP)
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { scene.canvas.notice?.text.text == Self.notice })
        #expect(scene.canvas.dialog == nil && old.isRunning)
        scene.controller.shutDown()
    }

    /// By then the window has said that the switch failed, and the person may have gone back to work.
    @Test func `an answer that comes after the time is over ends nothing`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells(), late = LateAnswer()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        var limit = 2
        let scene = Scene(base: home, versionSwitchTimeout: .seconds(limit)) { try await late.connect(to: mac) }
        scene.controller.environment.runningShells = shells.read
        let start = Task { await scene.controller.start() }
        while true {
            let dialog = try await questionInShortTime(scene)
            await late.setKeepsAnswers(true)
            scene.click(dialog.buttons[1])
            try #require(await waitUntil { scene.canvas.notice?.text.text == Self.notice })
            // On a busy machine the time may be over before the service was asked anything. The next try has more.
            if await late.isHolding || limit >= 32 { break }
            limit *= 2
            await late.setKeepsAnswers(false)
            scene.controller.environment.versionSwitchTimeout = .seconds(limit)
            scene.click(try #require(scene.canvas.notice?.button))
        }
        try #require(await late.isHolding)
        await start.value
        #expect(await waitUntil { await late.openConnections == 0 })

        await late.release()
        #expect(await !waitUntil(.seconds(1)) { !old.isRunning })
        #expect(await mac.started == 1)
        scene.controller.shutDown()
    }

    @Test func `a window that left while the system was listing the programs ends nothing`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells)
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        shells.isReading.withLock { $0 = false }
        shells.isHeld.withLock { $0 = true }
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { shells.isReading.withLock { $0 } })
        scene.controller.shutDown()
        shells.isHeld.withLock { $0 = false }
        await start.value
        #expect(await !waitUntil(.seconds(1)) { !old.isRunning })
    }

    /// At its answer, the service takes what is open as seen, and would end this too.
    @Test(arguments: [true, false])
    func `what started before the service answered goes to the question`(hadProgram: Bool) async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells(), late = LateAnswer()
        shells.set(hadProgram ? ["sleep"] : [])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = Scene(base: home) { try await late.connect(to: mac) }
        scene.controller.environment.runningShells = shells.read
        // The connection that finds the service gets its answer. The one that asks it to end does not.
        shells.isHeld.withLock { $0 = !hadProgram }
        let start = Task { await scene.controller.start() }
        if hadProgram {
            let dialog = try await scene.dialog(Self.title)
            await late.setKeepsAnswers(true)
            scene.click(dialog.buttons[1])
        } else {
            try #require(await waitUntil { shells.isReading.withLock { $0 } })
            await late.setKeepsAnswers(true)
            shells.isHeld.withLock { $0 = false }
        }
        try #require(await waitUntil { await late.isHolding })
        shells.set(hadProgram ? ["sleep", "tail"] : ["tail"])
        await late.release()

        let question = try await scene.dialog(Self.title)
        #expect(question.text.text == "Encerrar vai parar:")
        #expect(question.programItems.map(\.name) == (hadProgram ? ["sleep", "tail"] : ["tail"]))
        #expect(await !waitUntil(.milliseconds(500)) { !old.isRunning || scene.canvas.dialog !== question })
        scene.click(question.buttons[1])
        await start.value
        #expect(!old.isRunning && scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    @Test func `when the system stops saying what is open after the service answered, nothing ends`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells(), late = LateAnswer()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = Scene(base: home) { try await late.connect(to: mac) }
        scene.controller.environment.runningShells = shells.read
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        await late.setKeepsAnswers(true)
        scene.click(dialog.buttons[1])
        try #require(await waitUntil { await late.isHolding })
        shells.fail()
        await late.release()
        await start.value
        #expect(scene.canvas.dialog == nil && scene.canvas.notice?.text.text == Self.notice)
        #expect(await !waitUntil(.milliseconds(500)) { !old.isRunning })
        scene.controller.shutDown()
    }

    /// Only the service knows of the shell that opens after the window looked for the last time.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `when the service refuses, the question comes back with what is open, and only the person goes on`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        let old = try await mac.start(answeringTo: mac.stranger)
        let client = NexoClient(channel: old.confirmed) { _ in }
        try await openShell(client)
        shells.set([nil])
        let scene = await scene(mac, shells: shells)
        let start = Task { await scene.controller.start() }
        var question = try await scene.dialog(Self.title)
        #expect(question.text.text == "Nenhum programa está rodando.")

        // As many times as it takes, each one after a click.
        for (seen, open, expectedNames) in [
            ([nil], [nil, "tail"], ["tail"]),
            ([nil, "tail"], [nil, "tail", "top"], ["tail", "top"]),
        ] as [([String?], [String?], [String])] {
            shells.isReading.withLock { $0 = false }
            shells.isHeld.withLock { $0 = true }
            scene.click(question.buttons[1])
            // By now the service has answered.
            try #require(await waitUntil { shells.isReading.withLock { $0 } })
            try await openShell(client)
            shells.set(seen, afterOneRead: open)
            shells.isHeld.withLock { $0 = false }

            question = try await scene.dialog(Self.title)
            #expect(question.text.text == "Encerrar vai parar:")
            #expect(question.programItems.map(\.name) == expectedNames)
            #expect(scene.canvas.notice == nil)
            #expect(await !waitUntil(.milliseconds(500)) { !old.isRunning || scene.canvas.dialog !== question })
        }

        client.close()
        scene.click(question.buttons[1])
        await start.value
        #expect(!old.isRunning && old.process.exitCode() == 0)
        #expect(scene.canvas.dialog == nil)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    /// What `race` does when the time is over is to cancel. The signal stays with the service while it is stopped, and by the
    /// time it is read nobody is waiting for it.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `a service that comes back after the window gave up ends nothing`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        let old = try await mac.start(answeringTo: mac.stranger)
        let client = NexoClient(channel: old.confirmed) { _ in }
        try await openShell(client)
        shells.set([nil])
        shells.isHeld.withLock { $0 = true }
        let first = try await mac.connect(.both)
        let service = ProtectedService(
            try #require(first.otherProcess), version: protocolVersion, connect: { try await mac.connect(.both) },
            runningShells: shells.read, onExit: {}
        )
        defer { service.close() }
        first.close()
        let isAsking = Mutex(false)
        let ending = Task {
            await service.end([.init(program: nil, folder: "/tmp/api")], before: .now + .seconds(600)) {
                isAsking.withLock { $0 = true }
                return true
            }
        }
        // The service has answered, and keeps what is open.
        try #require(await waitUntil { shells.isReading.withLock { $0 } })
        old.process.stop()
        shells.isHeld.withLock { $0 = false }
        // The signal goes out right after the window says that it is still there, before anything else runs here.
        try #require(await waitUntil { isAsking.withLock { $0 } })
        ending.cancel()
        old.process.signal(SIGCONT)
        #expect(await ending.value == .kept)

        // The person went on with the terminals.
        try await openShell(client)
        #expect(await !waitUntil(.seconds(1)) { !old.isRunning })
        #expect(try await client.hello().terminals.count == 2)
        #expect(await mac.started == 1)
        client.close()
    }

    /// `program` stands for the service, and the test answers for it at `far`.
    private func fakeService(
        _ program: ChildProcess, _ runningShells: @escaping @Sendable (pid_t) throws(NexoError) -> [HelloResponse.Summary]
    ) throws -> (service: ProtectedService, window: Channel, far: Channel) {
        let process = ProcessToken(pid: program.pid, version: 0)
        let (window, far) = try TestService.pair(otherProcess: process)
        let service = ProtectedService(
            process, version: protocolVersion, connect: { window }, runningShells: runningShells, onExit: {}
        )
        return (service, window, far)
    }

    private func answerHello(_ far: Channel) async throws {
        let hello = try #require(try await far.next())
        let answer = Result<HelloResponse, NexoError>.success(HelloResponse(version: protocolVersion, terminals: []))
        far.send(try Message.encode(answer, n: try Message.readNumber(hello.body)))
    }

    enum Moment: CaseIterable { case hello, reading, waiting }

    /// The notice comes right after, and then the person counts on the terminals.
    @Test(arguments: Moment.allCases)
    func `when the time is over, the service finds the connection closed right away`(moment: Moment) async throws {
        let shells = Shells(), isAsking = Mutex(false)
        shells.isHeld.withLock { $0 = moment == .reading }
        defer { shells.isHeld.withLock { $0 = false } }
        let program = try SignalListener()
        try #require(await waitUntil { program.heard() == "r" })
        let (service, _, far) = try fakeService(program.process, shells.read)
        defer { service.close() }
        let ending = Task {
            await service.end([], before: .now + .seconds(600)) {
                isAsking.withLock { $0 = true }
                return true
            }
        }
        switch moment {
        case .hello: #expect(try await far.next() != nil)
        case .reading:
            try await answerHello(far)
            try #require(await waitUntil { shells.isReading.withLock { $0 } })
        case .waiting:
            try await answerHello(far)
            try #require(await waitUntil { program.heard() == "rs" })
        }
        #expect(far.peerIsConnected)
        ending.cancel()
        #expect(!far.peerIsConnected)
        shells.isHeld.withLock { $0 = false }
        #expect(await ending.value == .kept)
        let hasAsked = isAsking.withLock { $0 }
        #expect(hasAsked == (moment == .waiting))
        #expect(program.heard() == (moment == .waiting ? "rs" : "r"))
        #expect(program.process.exitCode() == nil)
    }

    /// The time is not over yet, and a service that reads the signal late must not find the window there.
    @Test func `when the window leaves after the signal, the service finds the connection closed`() async throws {
        let isWanted = Mutex(true), program = try SignalListener()
        try #require(await waitUntil { program.heard() == "r" })
        let (service, _, far) = try fakeService(program.process) { _ in [] }
        defer { service.close() }
        let ending = Task {
            await service.end([], before: .now + .seconds(600)) { isWanted.withLock { $0 } }
        }
        defer { ending.cancel() }
        try await answerHello(far)
        try #require(await waitUntil { program.heard() == "rs" })
        #expect(far.peerIsConnected)
        isWanted.withLock { $0 = false }
        try #require(await waitUntil { !far.peerIsConnected })
        #expect(await ending.value == .kept)
        #expect(program.heard() == "rs" && program.process.exitCode() == nil)
    }

    /// What came before was the answer to another window, and the service of the next build may say more than this one knows.
    @Test(arguments: [
        (.storage(saved: false), .replacementRefused, .changed(nil)), (.replacementRefused, .storage(saved: false), .notSaved),
    ] as [(Event, Event, OtherServiceEnd)])
    func `only what this window knows and comes after the request is an answer`(
        early: Event, event: Event, result: OtherServiceEnd
    ) async throws {
        let program = try SignalListener()
        try #require(await waitUntil { program.heard() == "r" })
        let (service, _, far) = try fakeService(program.process) { _ in [] }
        defer { service.close() }
        let ending = Task { await service.end([], before: .now + .seconds(600)) { true } }
        // Everything is read in order, so by the answer to the hello the window has this.
        far.send(try Message.encode(early))
        try await answerHello(far)
        try #require(await waitUntil { program.heard() == "rs" })
        far.send(Frame(kind: .control, body: Data(#"{"body":{"event":{"somethingNewer":{}}},"n":0}"#.utf8)))
        far.send(try Message.encode(event))
        #expect(await ending.value == result)
        #expect(program.process.exitCode() == nil)
    }

    /// By then the number may be of another process.
    @Test func `a service that let the connection go gets no signal`() async throws {
        let shells = Shells(), isAsking = Mutex(false)
        shells.isHeld.withLock { $0 = true }
        defer { shells.isHeld.withLock { $0 = false } }
        // The signal would end it.
        let program = try ChildProcess(URL(filePath: "/bin/sleep"), ["600"])
        let (service, window, far) = try fakeService(program, shells.read)
        defer { service.close() }
        let ending = Task {
            await service.end([], before: .now + .seconds(600)) {
                isAsking.withLock { $0 = true }
                return true
            }
        }
        try await answerHello(far)
        try #require(await waitUntil { shells.isReading.withLock { $0 } })
        far.close()
        try #require(await waitUntil { !window.peerIsConnected })
        shells.isHeld.withLock { $0 = false }
        try #require(await waitUntil { isAsking.withLock { $0 } })
        #expect(await !waitUntil(.milliseconds(500)) { program.exitCode() != nil })
        program.signal(SIGKILL)
        #expect(await ending.value == .gone)
    }

    @Test func `a window that left while the list was being read asks nothing`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        shells.isHeld.withLock { $0 = true }
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells)
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { shells.isReading.withLock { $0 } })
        scene.controller.shutDown()
        shells.isHeld.withLock { $0 = false }
        // With a question open, it would not return.
        await start.value
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(old.isRunning)
    }

    @Test func `another process in the place of the service gets no signal`() async throws {
        let home = try home(), otherHome = try self.home()
        defer { for folder in [home, otherHome] { try? FileManager.default.removeItem(at: folder) } }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells)
        Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        let other = try DetachedService(home: otherHome, trusting: mac.stranger)
        await mac.put(other)
        scene.click(dialog.buttons[1])
        // It starts over, and asks about the one that is there now.
        #expect(await waitUntil { scene.canvas.dialog != nil && scene.canvas.dialog !== dialog })
        #expect(scene.canvas.dialog?.title.text == Self.title)
        try await Task.sleep(for: .milliseconds(200))
        #expect(old.isRunning && other.isRunning)
        scene.controller.shutDown()
    }

    @Test func `the question stays when the service lets the connection go, and leaves when the service does`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        let scene = await scene(mac, shells: shells)
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        // By then the window has let go of its connection.
        try await Task.sleep(for: .milliseconds(500))
        #expect(scene.canvas.dialog === dialog && old.isRunning)

        old.process.signal(SIGKILL)
        await start.value
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    @Test func `with the disk full, trying again looks at what is running before ending anything`() async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), shells = Shells()
        shells.set(["sleep"])
        let old = try await mac.start(answeringTo: mac.stranger)
        // The service saves nothing before a window asks for the terminals.
        old.confirmed.send(try Message.encode(.list, n: 1))
        #expect(try await old.confirmed.next() != nil)
        let folder = ServiceAddress(base: home).folder.path
        #expect(await waitUntil { unlink(folder + "/terminals.json") == 0 })
        chmod(folder, 0o500)

        let scene = await scene(mac, shells: shells)
        let start = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).buttons[1])
        var dialog = try await scene.dialog(Self.notSaved)
        #expect(dialog.titles == ["Voltar", "Tentar de novo"])
        #expect(old.isRunning)

        chmod(folder, 0o700)
        shells.set(["sleep", "tail"])
        scene.click(dialog.buttons[1])
        dialog = try await scene.dialog(Self.title)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("sleep", "api"), ("tail", "api")], by: ==))
        #expect(old.isRunning)

        // It fails again, and this time nothing new starts.
        unlink(folder + "/terminals.json")
        chmod(folder, 0o500)
        scene.click(dialog.buttons[1])
        dialog = try await scene.dialog(Self.notSaved)
        chmod(folder, 0o700)
        scene.click(dialog.buttons[1])
        await start.value
        #expect(!old.isRunning && scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await mac.started == 2)
        scene.controller.shutDown()
    }

    enum Back: CaseIterable { case button, esc, closeButton }

    /// The disk has room again by the time of the answer, so asking the service once more would end it. In the first service
    /// nobody was asked yet, and in the second the person had agreed.
    @Test(arguments: Back.allCases, [true, false])
    func `with no shell open and the disk full, going back ends nothing`(way: Back, isFirst: Bool) async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let mac = try Mac(home: home), folder = ServiceAddress(base: home).folder.path
        func fillDisk(of service: DetachedService) async throws {
            // The service saves nothing before a window asks for the terminals.
            service.confirmed.send(try Message.encode(.list, n: 1))
            #expect(try await service.confirmed.next() != nil)
            #expect(await waitUntil { unlink(folder + "/terminals.json") == 0 })
            chmod(folder, 0o500)
        }

        var service = try await mac.start(answeringTo: mac.stranger)
        if isFirst { try await fillDisk(of: service) }
        await mac.setStartsAnotherBuild(!isFirst)
        let scene = await scene(mac)
        let start = Task { await scene.controller.start() }
        if !isFirst {
            let question = try await scene.dialog(Self.title)
            service = try #require(await mac.current)
            try await fillDisk(of: service)
            scene.click(question.buttons[1])
        }
        let failure = try await scene.dialog(Self.notSaved)
        chmod(folder, 0o700)
        switch way {
        case .button: scene.click(failure.buttons[0])
        case .esc: scene.esc()
        case .closeButton: scene.click(failure.closeButton)
        }

        let question = try await scene.dialog(Self.title)
        #expect(question.text.text == "Nenhum programa está rodando.")
        #expect(await !waitUntil(.milliseconds(500)) { !service.isRunning || scene.canvas.dialog !== question })
        scene.click(question.buttons[0])
        await start.value
        #expect(scene.quitRequests == 1 && service.isRunning)
        #expect(await mac.started == (isFirst ? 1 : 2))
    }

    /// The whole way, with real shells and what the system says about them.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), arguments: Difference.allCases)
    func `the terminals come back where they were, with their text and without their programs`(difference: Difference) async throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        // As the system tells it, without links. Not the home of the scene, which shows as `~`.
        let api = home.appending(path: "api")
        try FileManager.default.createDirectory(at: api, withIntermediateDirectories: false)
        let resolved = try #require(realpath(api.path, nil))
        defer { free(resolved) }
        let folder = String(cString: resolved)
        let mac = try Mac(home: home)
        let old = try await mac.start(answeringTo: mac.stranger)
        let text = Mutex("")
        let client = NexoClient(channel: old.confirmed) { notice in
            if case .output(_, let bytes) = notice { text.withLock { $0 += String(decoding: bytes, as: UTF8.self) } }
        }
        let id = TerminalID(), frame = CGRect(x: 200, y: 150, width: 540, height: 342)
        let state = try await client.request(
            .open(id: id, project: Scene.project, folder: folder, expectedBranch: nil, grid: TerminalFrameView.grid(for: frame.size)),
            as: TerminalState.self
        )
        _ = try await client.request(.attach(id), as: TerminalState.self)
        client.sendInput(id, Data("echo MARCA''-123; sleep 600\n".utf8))
        #expect(await waitUntil { text.withLock { $0.contains("MARCA-123") } })
        #expect(await waitUntil { (try? await client.hello().terminals.map(\.program)) == ["sleep"] })
        client.close()

        let document = CanvasDocument(id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame)])
        let leaving = await scene(mac, difference)
        try leaving.layoutFile.write(document)
        let first = Task { await leaving.controller.start() }
        var dialog = try await leaving.dialog(Self.title)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("sleep", "api")], by: ==))
        leaving.click(dialog.buttons[0])
        await first.value
        leaving.controller.shutDown()
        #expect(old.isRunning && kill(state.pid, 0) == 0)

        let scene = await scene(mac, difference)
        let second = Task { await scene.controller.start() }
        dialog = try await scene.dialog(Self.title)
        scene.click(dialog.buttons[1])
        await second.value
        #expect(!old.isRunning)
        #expect(await waitUntil { kill(state.pid, 0) != 0 })
        let frameView = try #require(scene.canvas.frameView(id))
        #expect(scene.canvas.frameViews.count == 1 && frameView.frame == frame)
        // Apart from the macro, which would write the folders of this Mac in the log.
        let isSameFolder = frameView.state.folder == folder
        #expect(isSameFolder && frameView.state.pid != state.pid && frameView.state.pid != 0)
        #expect(await waitUntil { frameView.text.contains("MARCA-123") && frameView.text.contains("Sessão restaurada") })
        #expect(frameView.state.program == nil)
        scene.controller.shutDown()
    }
}
