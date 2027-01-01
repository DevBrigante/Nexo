import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

/// Who is not the window of this build, against the service. The program of the tests is the stranger, because the service
/// waits for `fake-peer`.
@Suite(.timeLimit(.minutes(2))) struct ReceptionTests {
    private let factory = Factory()
    private let expected: CodeHash

    init() throws {
        expected = try #require(builtProgram("fake-peer").flatMap(CodeHash.ofFile))
    }

    private func core(idleTimeout: Duration = .seconds(60), onFinish: @escaping @Sendable () -> Void = {}) -> ServiceCore {
        ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: idleTimeout, onFinish: onFinish,
            power: FakePower()
        ) { [factory] _, folder, _, queue throws(NexoError) in
            factory.create(queue, folder: folder)
        } inspectFolder: { await inspector(nil).inspect($0, $1) }
    }

    private func reception(_ core: ServiceCore, limit: Duration = .seconds(30), checkLimit: Duration = .seconds(2)) -> Reception {
        Reception(core: core, gate: StrangerGate(limit: limit), check: PeerCheck(expected: expected, limit: checkLimit))
    }

    private func connect(_ reception: Reception) throws -> Int32 {
        let (windowSide, serviceSide) = try socketPair()
        Task { await reception.receive(serviceSide) }
        return windowSide
    }

    private func isClosed(_ descriptor: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
    }

    /// Everything the service answers to these frames, until it closes or `count` answers have come.
    private func answers(_ reception: Reception, _ frames: [Frame], count: Int) async throws -> [String] {
        let channel = Channel(descriptor: try connect(reception), inputLimit: Frame.serviceToWindowLimit)
        frames.forEach(channel.send)
        var answers: [String] = []
        while answers.count < count, let frame = try await channel.next() {
            answers.append(String(decoding: frame.body, as: UTF8.self))
        }
        channel.close()
        return answers
    }

    @Test func `a stranger gets the version alone, and touches nothing`() async throws {
        let core = core(), reception = reception(core)
        let (window, inbox) = try window(core)
        var states: [TerminalState] = []
        for _ in 0..<2 {
            let state = try await window.request(
                .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
            )
            _ = try await window.request(.attach(state.id), as: TerminalState.self)
            states.append(state)
        }
        let id = states[0].id
        factory.created[0].emit("MARCA-123")
        #expect(await waitUntil { await inbox.text[id]?.contains("MARCA-123") == true })

        // The same bytes with terminals open and without any.
        let hello = #"{"body":{"ok":{"terminals":[],"version":\#(protocolVersion)}},"n":1}"#
        for version in [8, 9, 10, 11, 12, 13, 15, 16, 17, 18, 19, 21, 22, 27, 28, 33, 34, 35, protocolVersion] {
            #expect(try await answers(reception, [Message.encode(.hello(version: version), n: 1)], count: 1) == [hello])
        }
        let integration = WorktreeIntegrationPlan(
            project: "/private/tmp", sourcePath: "/private/tmp/wt", sourceBranch: "feat/a", targetBranch: "main",
            expectedSourceCommit: "", expectedTargetCommit: ""
        )
        let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")
        let requests: [Request] = [
            .inspectLocalFiles(plan), .cancelLocalFiles(request: 1),
            .createWorktreeWithFiles(plan, ticket: UUID(), fileIDs: [UUID()]),
            .list, .attach(id), .detach(id),
            .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid),
            .close(id, evenIfRunning: true), .quit(confirmed: states.map(\.id)), .shutdownService, .systemExit, .clock,
            .appearance(ProtocolTestPalette.palette), .inspect(folder: "/private/tmp"),
            .inspectFolder("/private/tmp", .git(knownCommit: nil)), .resize(id, Grid(columns: 40, rows: 5)),
            .reopen(id, folder: "/private/tmp"),
            .removeWorktree(ticket: UUID()), .dismissStranded(UUID()), .answerHandoff(UUID(), allow: true),
            .inspectRemoval(folder: "/private/tmp", worktree: WorktreeClaim(project: "/private/tmp", identity: ""), projects: []),
            .compareWorktree(WorktreeCompareRequest(
                project: "/private/tmp", sourcePath: "/private/tmp/wt", sourceBranch: "feat/a", targetBranch: "main"
            )),
            .worktreeDiffSummary(WorktreeCompareRequest(
                project: "/private/tmp", sourcePath: "/private/tmp/wt", sourceBranch: "feat/a", targetBranch: "main"
            )),
            .startIntegration(integration),
            .readConflict(ConflictQuery(plan: integration, path: Data("a.txt".utf8))),
            .finishIntegration(ResolvedIntegration(plan: integration, choices: [ConflictChoice(path: Data("a.txt".utf8), side: .target)])),
            .chat(.list(project: nil, after: nil)), .chat(.send(.init(id: UUID(), project: nil), ChatDTO.Draft(text: "echo"))),
            .chat(.compact(.init(id: UUID(), project: nil), operation: UUID())),
            .chat(.setAutoCompact(.init(id: UUID(), project: nil), isOn: false)),
            .chat(.accountUsage(UUID(), refresh: true)), .chat(.skills(.init(id: UUID(), project: nil), refresh: true)),
            .chat(.mcpSettings(nil, nil)),
            .chat(.mcpSettings(.init(id: UUID(), project: nil), .chat(server: UUID(), isOn: false, expecting: UUID()))),
        ]
        for request in requests {
            let refusal = #"{"body":{"error":"versionMismatch"},"n":1}"#
            #expect(try await answers(reception, [Message.encode(request, n: 1)], count: 1) == [refusal])
            // Saying hello first opens no door.
            let both = [try Message.encode(.hello(version: protocolVersion), n: 1), try Message.encode(request, n: 1)]
            #expect(try await answers(reception, both, count: 2) == [hello, refusal])
        }
        let unknown = Frame(kind: .control, body: Data(#"{"n":1,"body":{"nonexistent":{}}}"#.utf8))
        #expect(try await answers(reception, [unknown], count: 1) == [#"{"body":{"error":"unknownRequest"},"n":1}"#])
        // These close the connection, and nothing sent after them is answered.
        let list = try Message.encode(.list, n: 1)
        for kind in [Frame.Kind.input, .output, .snapshot] {
            #expect(try await answers(reception, [Frame(kind: kind, terminal: id, bytes: Data("exit\r".utf8)), list], count: 1).isEmpty)
        }
        #expect(try await answers(reception, [Frame(kind: .control, body: Data("{".utf8)), list], count: 1).isEmpty)

        #expect(factory.created.map(\.typed) == ["", ""] && factory.created.count == 2)
        #expect(!factory.created.contains { $0.terminated })
        #expect(try await window.request(.list, as: Session.self).terminals.map(\.pid) == states.map(\.pid))
        window.sendInput(id, Data("echo ok\r".utf8))
        #expect(await waitUntil { factory.created[0].typed == "echo ok\r" })
    }

    @Test func `the expected window reaches the terminals`() async throws {
        let ownHash = try #require(CodeHash.ofSelf())
        let core = core()
        // Long, because the other tests of the process may hold every thread for a while.
        let check = PeerCheck(expected: ownHash, limit: .seconds(60))
        let reception = Reception(core: core, gate: StrangerGate(), check: check)
        let (windowSide, serviceSide) = try socketPair()
        Task { await reception.receive(serviceSide) }
        // Both sides are this same program.
        #expect(try await check.confirmAsWindow(windowSide) == .sameBuild)
        let client = NexoClient(channel: Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)) { _ in }
        #expect(try await client.request(.list, as: Session.self).terminals.isEmpty)
        client.close()
    }

    @Test func `only so many connections are checked at the same time`() async throws {
        // Longer than this waits, so that it is not the time that closes a connection.
        let reception = reception(core(), checkLimit: .seconds(120))
        // One too many. The service may get to them in any order, so any of them may be the one without a place.
        let silent = try (0...Reception.maxChecks).map { _ in try connect(reception) }
        #expect(await waitUntil { silent.contains { isClosed($0) } })
        // That one was refused because the others hold every place. So the next one closes too, and they stay.
        let late = try connect(reception)
        defer { close(late) }
        #expect(await waitUntil { isClosed(late) })
        #expect(silent.count { isClosed($0) } == 1)
        silent.forEach { close($0) }
        // And then there is room again.
        #expect(try await waitUntil {
            try await answers(reception, [Message.encode(.hello(version: 8), n: 1)], count: 1).count == 1
        })
    }

    @Test func `silence is let go when the check is over`() async throws {
        let silent = try connect(reception(core()))
        defer { close(silent) }
        let start = ContinuousClock.now
        #expect(await waitUntil { isClosed(silent) })
        #expect(ContinuousClock.now - start >= .seconds(1.9))
    }

    private func stranger(_ reception: Reception) async throws -> (channel: Channel, answered: Bool) {
        let channel = Channel(descriptor: try connect(reception), inputLimit: Frame.serviceToWindowLimit)
        channel.send(try Message.encode(.hello(version: 8), n: 1))
        return (channel, try await channel.next() != nil)
    }

    @Test func `only so many strangers stay`() async throws {
        let reception = reception(core(), limit: .seconds(120))
        var strangers: [Channel] = []
        for _ in 0..<StrangerGate.maxConnections {
            let (channel, answered) = try await stranger(reception)
            #expect(answered)
            strangers.append(channel)
        }
        #expect(try await !stranger(reception).answered)
        for channel in strangers {
            channel.send(try Message.encode(.list, n: 2))
            #expect(try await channel.next() != nil)
            channel.close()
        }
        #expect(try await waitUntil { try await stranger(reception).answered })
    }

    @Test func `a stranger does not stay for long`() async throws {
        let start = ContinuousClock.now
        let (channel, answered) = try await stranger(reception(core(), limit: .seconds(1)))
        #expect(answered)
        #expect(try await channel.next() == nil)
        #expect(ContinuousClock.now - start >= .seconds(0.9))
    }

    @Test func `strangers keep neither the service nor the polling going`() async throws {
        let (ended, notify) = AsyncStream.makeStream(of: Void.self)
        let core = core(idleTimeout: .milliseconds(300)) { notify.yield() }
        let reception = reception(core)
        let channel = Channel(descriptor: try connect(reception), inputLimit: Frame.serviceToWindowLimit)
        channel.send(try Message.encode(.hello(version: 8), n: 1))
        _ = try await channel.next()
        await core.start()
        #expect(await core.polling == nil)
        var iterator = ended.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        channel.close()
    }

    @Test func `without a hello, only a service with nothing open ends`() async throws {
        let core = core(), reception = reception(core)
        let (window, _) = try window(core)
        let id = try await window.request(
            .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid),
            as: TerminalState.self
        ).id
        #expect(await reception.endForReplacement() == .notAuthorized)
        #expect(!factory.created[0].terminated)
        #expect(try await window.request(.list, as: Session.self).terminals.map(\.id) == [id])

        #expect(try await window.request(.close(id, evenIfRunning: true), as: CloseResult.self) == .closed)
        #expect(await reception.endForReplacement() == .ended)
    }

    @Test func `every connection still open has to have seen what is running, at its first hello`() async throws {
        let core = core(), gate = StrangerGate(limit: .seconds(120))
        let reception = Reception(core: core, gate: gate, check: PeerCheck(expected: expected))
        let (window, _) = try window(core)
        _ = try await window.request(
            .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid),
            as: TerminalState.self
        )
        let shell = factory.created[0]
        // What was sent before comes first, so an answer in its place also tells that nothing else was: a refusal is not a
        // failure to save.
        let version = #"{"body":{"ok":{"terminals":[],"version":\#(protocolVersion)}},"n":1}"#
        let refusal = #"{"body":{"event":{"replacementRefused":{}}},"n":0}"#
        func next(_ channel: Channel) async throws -> String {
            String(decoding: try await channel.next()?.body ?? Data(), as: UTF8.self)
        }
        func sayHello(_ channel: Channel) async throws -> String {
            channel.send(try Message.encode(.hello(version: 8), n: 1))
            return try await next(channel)
        }

        let (first, servingFirst) = try connect(gate, to: core)
        // A connection that says nothing counts for nothing, and is told nothing.
        #expect(await reception.endForReplacement() == .notAuthorized)
        #expect(try await sayHello(first) == version)
        shell.inForeground = .program(name: "sleep", agent: nil)
        shell.group = 600
        #expect(await reception.endForReplacement() == .notAuthorized)
        #expect(try await next(first) == refusal)
        // Saying it again does not take in what started meanwhile.
        #expect(try await sayHello(first) == version)
        #expect(await reception.endForReplacement() == .notAuthorized)
        #expect(try await next(first) == refusal)

        // The signal does not say which of the two sent it.
        let (second, _) = try connect(gate, to: core)
        defer { second.close() }
        #expect(try await sayHello(second) == version)
        #expect(await reception.endForReplacement() == .notAuthorized)
        #expect(!shell.terminated)
        for channel in [first, second] {
            #expect(try await next(channel) == refusal)
            #expect(try await sayHello(channel) == version)
        }

        first.close()
        await servingFirst.value
        #expect(await reception.endForReplacement() == .ended)
        #expect(shell.terminated)
    }

    @Test func `a failure to save goes only to who said hello`() async throws {
        let core = core(), gate = StrangerGate(limit: .seconds(120))
        let (asking, _) = try connect(gate, to: core), (silent, _) = try connect(gate, to: core)
        defer { for channel in [asking, silent] { channel.close() } }
        asking.send(try Message.encode(.hello(version: 8), n: 1))
        #expect(try await asking.next() != nil)
        // The service has the other one too.
        silent.send(try Message.encode(.list, n: 1))
        #expect(try await silent.next() != nil)

        gate.endFailed()
        #expect(try await asking.next()?.body == Message.encode(.storage(saved: false)).body)
        // What was sent before comes first.
        silent.send(try Message.encode(.hello(version: 8), n: 2))
        let answer = Result<HelloResponse, NexoError>.success(HelloResponse(version: protocolVersion, terminals: []))
        #expect(try await silent.next()?.body == Message.encode(answer, n: 2).body)
    }

    /// The other side does not have to read anything, nor this one to wait.
    @Test func `a connection closed at once is over for the other side right away`() async throws {
        let (far, near) = try socketPair()
        let window = Channel(descriptor: far, inputLimit: Frame.serviceToWindowLimit)
        let service = Channel(descriptor: near, inputLimit: Frame.windowToServiceLimit)
        defer { service.close() }
        window.send(try Message.encode(.hello(version: 8), n: 1))
        #expect(try await service.next() != nil)
        #expect(service.peerIsConnected)
        window.closeNow()
        #expect(!service.peerIsConnected)
        #expect(try await window.next() == nil)
        // By now it may have let go of the descriptor.
        window.closeNow()
    }

    /// The channel reads ahead only so much. What comes after that waits in the system, with the end behind it.
    @Test func `who sent more than was read and closed is not there anymore`() async throws {
        let (far, near) = try socketPair()
        // The channel owns `near`, and this one tells what it has not read.
        let unread = dup(near)
        defer { close(unread) }
        let channel = Channel(descriptor: near, inputLimit: Frame.windowToServiceLimit)
        defer { channel.close() }
        try #require(fcntl(far, F_SETFL, fcntl(far, F_GETFL) | O_NONBLOCK) == 0)
        let ahead = [UInt8](repeating: 0, count: 1 << 20)
        var sent = 0, byte: UInt8 = 0
        // Once it has read all of this, it reads no more until someone asks for a frame.
        try #require(await waitUntil {
            while sent < ahead.count {
                let count = ahead.withUnsafeBytes { send(far, $0.baseAddress! + sent, $0.count - sent, Int32(MSG_NOSIGNAL)) }
                guard count > 0 else { return false }
                sent += count
            }
            return recv(unread, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == EAGAIN
        })
        let last = send(far, &byte, 1, Int32(MSG_NOSIGNAL))
        try #require(last == 1)
        #expect(channel.peerIsConnected)
        close(far)
        #expect(!channel.peerIsConnected)
        // It was still there to be read, so it is not by reading that the end was found.
        #expect(recv(unread, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 1)
    }

    /// Past the check. `serving` ends when the service has let go of the connection.
    private func connect(_ gate: StrangerGate, to core: ServiceCore) throws -> (channel: Channel, serving: Task<Void, Never>) {
        let (windowSide, serviceSide) = try socketPair()
        let serving = Task { await gate.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit), at: core) }
        return (Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit), serving)
    }

    @Test func `a stranger who does not read its answers is let go`() async throws {
        // Longer than this waits, so that it is not the time that closes the connection.
        let reception = reception(core(), limit: .seconds(120))
        let descriptor = try connect(reception)
        defer { close(descriptor) }
        // `send` waits for room even with `MSG_DONTWAIT`, and would hold a thread the service needs to make some.
        try #require(fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0)
        let hello = Array(try Message.encode(.hello(version: 8), n: 1).encoded)
        #expect(try await waitUntil {
            // Many at a time, so that a busy machine gets there too.
            for _ in 0..<500 {
                let sent = send(descriptor, hello, hello.count, Int32(MSG_NOSIGNAL))
                // Without room, the wait between attempts leaves the thread to others.
                if sent < 0 { return errno == EPIPE }
                // Half a frame would have the connection closed for another reason.
                try #require(sent == hello.count)
            }
            return false
        })
    }

    @Test func `the frozen end for a window of another build saves first, and says when it could not`() async throws {
        let home = URL(filePath: try temporaryFolder(), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let service = try DetachedService(home: home, trusting: expected)
        let window = NexoClient(channel: service.confirmed) { _ in }
        _ = try await window.request(.list, as: Session.self)
        let stranger = Inbox()
        var hello: HelloResponse?
        var client: NexoClient!
        // The service gives up on who takes 2 s to say something, as this may on a busy machine.
        while hello == nil {
            client = NexoClient(channel: try await service.connect(expecting: nil)) { await stranger.receive($0) }
            hello = try? await client.hello()
        }
        #expect(client.otherProcess?.pid == service.pid)
        #expect(hello == HelloResponse(version: protocolVersion, terminals: []))

        let folder = ServiceAddress(base: home).folder.path
        // Without the file there is something to write.
        #expect(await waitUntil { unlink(folder + "/terminals.json") == 0 })
        chmod(folder, 0o500)
        kill(service.pid, SIGUSR1)
        #expect(await waitUntil(.seconds(20)) { await stranger.events == [.storage(saved: false)] })
        #expect(service.isRunning)
        #expect(try await window.request(.list, as: Session.self).terminals.isEmpty)

        chmod(folder, 0o700)
        kill(service.pid, SIGUSR1)
        #expect(await waitUntil(.seconds(20)) { !service.isRunning })
        #expect(service.process.exitCode() == 0)
        #expect(FileManager.default.fileExists(atPath: folder + "/terminals.json"))
    }

    @Test func `without a terminal the system does not say what is in front, and that is not an empty list`() throws {
        // This program started it, and it has no terminal.
        let child = try ChildProcess(URL(filePath: "/bin/sleep"), ["60"])
        var children = [pid_t](repeating: 0, count: 1024)
        let count = Int(nexo_children(getpid(), &children, 1024))
        #expect(children.prefix(max(count, 0)).contains(child.pid))
        #expect(throws: NexoError.serviceUnavailable) { try RunningShells.of(service: getpid()) }
        // Never only a part of them.
        #expect(nexo_children(getpid(), &children, 1) == -1)
        // This one started nothing.
        #expect(try RunningShells.of(service: child.pid).isEmpty)
    }

    /// The service runs `git` to look at the folder of a project, and it has no terminal either.
    @Test func `a program the service runs for itself is not a terminal`() async throws {
        let service = try ChildProcess(URL(filePath: "/bin/sh"), ["-c", "/bin/sleep 60; exit"])
        var children = [pid_t](repeating: 0, count: 8)
        let isRunning = await waitUntil {
            nexo_children(service.pid, &children, 8) == 1 && ProgramName.systemName(children[0]) == "sleep"
        }
        try #require(isRunning)
        let helper = children[0]
        #expect(try RunningShells.of(service: service.pid).isEmpty)
        #expect(nexo_parent(helper) == service.pid)
        kill(helper, SIGKILL)
    }

    @Test func `a shell the system fails to tell about is not one that has exited`() throws {
        let child = try ChildProcess(URL(filePath: "/bin/sleep"), ["60"])
        func shells(_ reason: Int32) throws -> [HelloResponse.Summary] {
            try RunningShells.of(service: getpid()) { _ in
                errno = reason
                return -1
            }
        }
        for reason in [EPERM, EIO, ENOMEM] { #expect(throws: NexoError.serviceUnavailable) { try shells(reason) } }
        #expect(try shells(ESRCH).isEmpty)
        #expect(child.exitCode() == nil)
    }

    @Test func `who has exited is told apart, also before anyone notices`() throws {
        let child = try ChildProcess(URL(filePath: "/bin/sleep"), ["60"])
        #expect(nexo_parent(child.pid) == getpid())
        #expect(!ProgramName.hasExited(child.pid))
        // Not through `signal`, which would notice it. From here to `exitCode`, the system still keeps its number.
        kill(child.pid, SIGKILL)
        var parent = nexo_parent(child.pid), reason = errno
        for _ in 0..<1000 where parent >= 0 {
            usleep(10_000)
            parent = nexo_parent(child.pid)
            reason = errno
        }
        #expect(parent == -1 && reason == ESRCH)
        #expect(ProgramName.hasExited(child.pid))
        #expect(child.exitCode() == -SIGKILL)
        parent = nexo_parent(child.pid)
        reason = errno
        #expect(parent == -1 && reason == ESRCH)
    }
}

enum ProtocolTestPalette {
    static let palette = Palette(
        text: ColorValue(0x202124), background: ColorValue(0xFFFFFF), cursor: ColorValue(0x202124),
        ansi: (0..<16).map { ColorValue(UInt32($0)) }
    )
}

/// With real shells, whose processes only the system can list.
@Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: hasPTY, "the system refused to open a PTY"))
struct StrangerWithRealShellTests {
    @Test func `the terminals go on, and the system lists the same the service does`() async throws {
        let home = URL(filePath: try temporaryFolder(), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let expected = try #require(builtProgram("fake-peer").flatMap(CodeHash.ofFile))
        let service = try DetachedService(home: home, trusting: expected)
        let inbox = Inbox()
        let window = NexoClient(channel: service.confirmed) { await inbox.receive($0) }
        #expect(try RunningShells.of(service: service.pid).isEmpty)
        var states: [TerminalState] = []
        defer { for state in states { nexo_signal_session(state.pid, SIGKILL) } }
        for folder in ["/private/tmp", "/"] {
            let state = try await window.request(
                .open(id: TerminalID(), project: UUID(), folder: folder, expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
            )
            _ = try await window.request(.attach(state.id), as: TerminalState.self)
            states.append(state)
        }
        let busy = states[0].id, idle = states[1].id
        window.sendInput(busy, Data("echo MARCA''-123; sleep 600\n".utf8))
        // The service tells the program, and the system tells the same.
        #expect(try await waitUntil {
            try await window.hello().terminals.map(\.program) == ["sleep", nil]
        })
        let told = try await window.hello().terminals
        #expect(try RunningShells.of(service: service.pid) == told)
        // Behind the shell too, and only the question tells it: the state has what is in front.
        window.sendInput(idle, Data("sleep 600 &\n".utf8))
        let other = protocolVersion + 1
        #expect(try await waitUntil {
            try await window.hello(as: other).terminals.map(\.program) == ["sleep", "sleep"]
        })
        let toldBehind = try await window.hello(as: other).terminals
        _ = try await window.hello()
        #expect(try RunningShells.of(service: service.pid) == toldBehind)
        #expect(try await window.request(.list, as: Session.self).terminals.map(\.program) == ["sleep", nil])

        for request in [
            Request.hello(version: protocolVersion), .list, .attach(busy), .close(busy, evenIfRunning: true), .shutdownService,
        ] {
            var answer = ""
            // The service gives up on who takes 2 s to say something, as this may on a busy machine.
            while answer.isEmpty {
                let channel = try await service.connect(expecting: nil)
                channel.send(try Message.encode(request, n: 1))
                answer = String(decoding: try await channel.next()?.body ?? Data(), as: UTF8.self)
                channel.close()
            }
            let isClean = !["MARCA-123", "sleep", "tmp", busy.value.uuidString].contains(where: answer.contains)
            #expect(isClean)
        }
        let typing = try await service.connect(expecting: nil)
        typing.send(Frame(kind: .input, terminal: idle, bytes: Data("exit\r".utf8)))
        #expect(try await typing.next() == nil)

        window.sendInput(idle, Data("echo o''k\n".utf8))
        #expect(await waitUntil { await inbox.text[idle]?.contains("ok\r\n") == true })
        let isUntouched = await inbox.text[idle]?.contains("exit") == false
        #expect(isUntouched)
        #expect(try await window.request(.list, as: Session.self).terminals.map(\.pid) == states.map(\.pid))
    }

    /// The way of a window of another build: a hello, and then the signal with that connection still open.
    @Test func `a program from before the hello ends with the service, and one that started later keeps it`() async throws {
        let home = URL(filePath: try temporaryFolder(), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let expected = try #require(builtProgram("fake-peer").flatMap(CodeHash.ofFile))
        let service = try DetachedService(home: home, trusting: expected)
        let window = NexoClient(channel: service.confirmed) { _ in }
        let state = try await window.request(
            .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
        )
        func sayHello() async throws -> Channel {
            while true {
                let channel = try await service.connect(expecting: nil)
                channel.send(try Message.encode(.hello(version: 8), n: 1))
                // The service gives up on who takes 2 s to say something, as this may on a busy machine.
                if try await channel.next() != nil { return channel }
                channel.close()
            }
        }

        let early = try await sayHello()
        window.sendInput(state.id, Data("sleep 600\n".utf8))
        #expect(try await waitUntil { try await window.hello().terminals.map(\.program) == ["sleep"] })
        service.process.signal(SIGUSR1)
        #expect(await !waitUntil(.seconds(1)) { !service.isRunning })
        #expect(kill(state.pid, 0) == 0)
        early.close()

        let late = try await sayHello()
        defer { late.close() }
        // Again and again, because the service may still have the other connection.
        #expect(await waitUntil {
            service.process.signal(SIGUSR1)
            return !service.isRunning
        })
        #expect(service.process.exitCode() == 0)
        #expect(await waitUntil { kill(state.pid, 0) != 0 })
    }
}
