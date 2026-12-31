import Foundation
@testable import NexoProtocol
import Testing

@Suite(.timeLimit(.minutes(1))) struct HandoffTests {
    private func text(_ frame: Frame) -> String { String(decoding: frame.body, as: UTF8.self) }
    private func request(_ json: String) -> Result<AgentRequest, AgentFailure> {
        AgentMessage.readRequest(Frame(kind: .control, body: Data(json.utf8)))
    }

    /// A helper stays alive through an update, and talks to a service of another version.
    @Test func `the request says its version first of all`() throws {
        #expect(try text(AgentMessage.encode(.previousContext(cursor: nil))) == #"{"previousContext":{},"version":32}"#)
        for cursor in [nil, "v1:3:ab"] {
            let frame = try AgentMessage.encode(.previousContext(cursor: cursor))
            #expect(AgentMessage.readRequest(frame) == .success(.previousContext(cursor: cursor)))
        }
        #expect(request(#"{"version":28,"somethingElse":{}}"#) == .failure(AgentFailure(.versionMismatch)))
        #expect(request(#"{"version":\#(protocolVersion + 1)}"#) == .failure(AgentFailure(.versionMismatch)))
    }

    @Test func `an agent says which conversation it is in with its id alone`() throws {
        let id = try #require(UUID(uuidString: "ABCDEFAB-2222-3333-4444-555555555555"))
        let frame = try AgentMessage.encode(.conversation(id: id, hasStarted: true))
        #expect(text(frame) == #"{"conversation":{"hasStarted":true,"id":"abcdefab-2222-3333-4444-555555555555"},"version":32}"#)
        for hasStarted in [true, false] {
            let request = AgentRequest.conversation(id: id, hasStarted: hasStarted)
            #expect(AgentMessage.readRequest(try AgentMessage.encode(request)) == .success(request))
        }
        #expect(AgentMessage.readRequest(try AgentMessage.encode(.conversation(id: id, hasStarted: true), version: 28))
            == .failure(AgentFailure(.versionMismatch)))
        for id in [
            "", "..", "../abcdefab-2222-3333-4444-5555555555", "abcdefab-2222-3333-4444-55555555555/", "abcdefab-2222-3333-4444-5555555555555",
            "{abcdefab-2222-3333-4444-555555555555}", "abcdefab-2222-3333-4444-555555555555/../..", "abcdefab222233334444555555555555",
        ] {
            #expect(request(#"{"version":32,"conversation":{"id":"\#(id)","hasStarted":true}}"#) == .failure(AgentFailure(.invalidRequest)))
        }
        for told in [#"{}"#, #"{"id":7,"hasStarted":true}"#, #"{"id":"abcdefab-2222-3333-4444-555555555555"}"#, "[]", "null"] {
            #expect(request(#"{"version":32,"conversation":\#(told)}"#) == .failure(AgentFailure(.invalidRequest)))
        }
    }

    /// Foundation takes some of these, and makes another id of them.
    @Test func `an id is its 36 characters, each in its place`() throws {
        let id = "1a2b3c4d-2222-3333-4444-55555555ABCD"
        #expect(UUID(exactly: id) == UUID(uuidString: id) && UUID(exactly: id) != nil)
        for bad in [
            "-1111111-2222-3333-4444-555555555555", "+1111111-2222-3333-4444-555555555555", " 1111111-2222-3333-4444-555555555555",
            "\n1111111-2222-3333-4444-555555555555", "\t1111111-2222-3333-4444-555555555555", "0x111111-2222-3333-4444-555555555555",
            "11111111--222-3333-4444-555555555555", "111111112-222-3333-4444-555555555555", "11111111-2222-3333-4444-55555555555g",
            "11111111-2222-3333-4444-5555555555 5", "11111111-2222-3333-4444-5555555555é", "11111111-2222-3333-4444-55555555555",
            "11111111-2222-3333-4444-5555555555555", "11111111222233334444555555555555----", "",
        ] {
            #expect(UUID(exactly: bad) == nil, "\(bad)")
            let body = #"{"version":\#(protocolVersion),"conversation":{"id":\#(String(decoding: try JSONEncoder().encode(bad), as: UTF8.self)),"hasStarted":true}}"#
            #expect(AgentMessage.readRequest(Frame(kind: .control, body: Data(body.utf8))) == .failure(AgentFailure(.invalidRequest)))
        }
    }

    @Test func `nothing else is a request`() throws {
        let long = String(repeating: "a", count: AgentRequest.maxCursor + 1)
        for json in [
            "", "{", "[]", "{}", #"{"version":"32"}"#, #"{"version":32}"#, #"{"version":32,"previousContext":{"cursor":7}}"#,
            #"{"version":32,"previousContext":{"cursor":""}}"#, #"{"version":32,"previousContext":{"cursor":"\#(long)"}}"#,
            #"{"n":1,"body":{"list":{}}}"#,
        ] {
            #expect(request(json) == .failure(AgentFailure(.invalidRequest)))
        }
        let frame = try AgentMessage.encode(.previousContext(cursor: nil))
        #expect(AgentMessage.readRequest(Frame(kind: .input, body: frame.body)) == .failure(AgentFailure(.invalidRequest)))
        // The largest one fits.
        let largest = try AgentMessage.encode(.previousContext(cursor: String(repeating: "\u{1}", count: AgentRequest.maxCursor)))
        #expect(largest.body.count <= AgentMessage.requestLimit)
    }

    @Test func `what goes between two agents comes back equal, also at its largest`() throws {
        let id = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        // Each one of these takes six bytes on the way.
        let largest = String(repeating: "\u{1}", count: AgentRequest.maxText)
        for request in [
            AgentRequest.connectedAgents, .ask(to: nil, text: "a"), .ask(to: AgentTag(of: id), text: largest), .readAnswer(id), .answer(id, text: ""),
            .answer(id, text: largest), .listen,
        ] {
            let frame = try AgentMessage.encode(request)
            #expect(AgentMessage.readRequest(frame) == .success(request) && frame.body.count <= AgentMessage.requestLimit)
            #expect(AgentMessage.isListening(frame) == (request == .listen) && !AgentMessage.isOfCodex(frame))
        }
        for json in [
            #"{"version":32,"ask":{}}"#, #"{"version":32,"ask":{"to":"x","text":"a"}}"#, #"{"version":32,"readAnswer":{}}"#,
            #"{"version":32,"answer":{"text":"a"}}"#, #"{"version":32,"answer":{"id":"\#(id)"}}"#,
        ] {
            #expect(request(json) == .failure(AgentFailure(.invalidRequest)))
        }
        #expect(!AgentMessage.isListening(AgentMessage.taken) && !AgentMessage.isListening(Frame(kind: .input, body: Data())))
    }

    @Test func `every answer comes back equal, and one of a later version is still a refusal`() throws {
        var answers: [AgentAnswer] = AgentRefusal.allCases.map { .refused($0) }
        answers += [
            .refused(.conversationUnreadable, agent: .claudeCode), .nothingEarlier, .noted, .page(text: "", next: nil, wasCut: false),
            .page(text: "olá\n\"\\\u{1}", next: "p", wasCut: true),
        ]
        let other = ConnectedAgent(id: AgentTag(of: UUID()), agent: .codex, folder: "loja", branch: "feat/a", mayAsk: true, mayBeAsked: false)
        answers += [
            .agents([], questions: []), .agents([other], questions: [ReceivedQuestion(id: UUID(), from: other, text: "?")]), .woken("a\nb"),
            .asked(AskedQuestion(id: UUID(), to: other, state: .waiting(.notListening))),
            .asked(AskedQuestion(id: UUID(), to: other, state: .answered("sim", at: Date(timeIntervalSince1970: 1), isLate: false))),
        ]
        // Each one of these takes six bytes on the way.
        let largest = String(repeating: "\u{1}", count: AgentRequest.maxText), id = UUID()
        answers += [
            .agents([other], groups: [ConnectedGroup(id: AgentTag(of: id), name: "Filtros", agents: [other])], questions: []),
            .askedAll((1..<AgentGroup.maxMembers).map { _ in
                AskedQuestion(id: id, to: other, state: .answered(largest, at: Date(timeIntervalSince1970: 1), isLate: false))
            } + [AskedQuestion(id: id, to: other, state: .notDelivered(.wouldGoAround))]),
        ]
        for answer in answers {
            let frame = try AgentMessage.encode(answer)
            #expect(AgentMessage.readAnswer(frame) == answer && frame.body.count <= AgentMessage.answerLimit)
        }
        func read(_ json: String) -> AgentAnswer? { AgentMessage.readAnswer(Frame(kind: .control, body: Data(json.utf8))) }
        #expect(read(#"{"refused":{"reason":"somethingNew"}}"#) == .refused(.unavailable))
        #expect(read("{}") == nil && read("[") == nil)
    }

    @Test func `an agent is called by eight digits, and by nothing else`() throws {
        let id = try #require(UUID(uuidString: "ABCDEF01-2222-3333-4444-555555555555"))
        #expect(AgentTag(of: id).value == "abcdef01" && AgentTag("ABCDEF01") == AgentTag(of: id))
        for text in ["", "abcdef0", "abcdef012", "abcdefg1", " abcdef0", "abcdef0\n", "ábcdef0", id.uuidString] { #expect(AgentTag(text) == nil) }
    }

    @Test func `the bytes of the question and of its answer`() throws {
        let id = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        #expect(try text(Message.encode(.answerHandoff(id, allow: true), n: 3))
            == #"{"body":{"answerHandoff":{"allow":true,"id":"11111111-2222-3333-4444-555555555555"}},"n":3}"#)
        #expect(try text(Message.encode(.handoffSettled(id)))
            == #"{"body":{"event":{"handoffSettled":{"_0":"11111111-2222-3333-4444-555555555555"}}},"n":0}"#)
        var question = HandoffQuestion(id: id, terminal: TerminalID(id), from: [.codex], to: .antigravity, head: .branch("a"), leftOutBeginning: false)
        #expect(try text(Message.encode(.handoffAsked(question)))
            == #"{"body":{"event":{"handoffAsked":{"_0":{"from":["codex"],"head":{"branch":{"_0":"a"}},"id":"11111111-2222-3333-4444-555555555555","leftOutBeginning":false,"mayMiss":[],"terminal":"11111111-2222-3333-4444-555555555555","to":"antigravity"}}}},"n":0}"#)
        question.mayMiss = [.codex, .antigravity]
        #expect(try text(Message.encode(.handoffAsked(question))).contains(#""leftOutBeginning":false,"mayMiss":["codex","antigravity"],"terminal""#))
        #expect(try Message.readEvent(Message.encode(.handoffAsked(question)).body) == .handoffAsked(question))
        let refusal = HandoffRefusal(terminal: TerminalID(id), from: [.claudeCode], to: .codex, reason: .unknown)
        #expect(try text(Message.encode(.handoffRefused(refusal)))
            == #"{"body":{"event":{"handoffRefused":{"_0":{"from":["claudeCode"],"reason":"unknown","terminal":"11111111-2222-3333-4444-555555555555","to":"codex"}}}},"n":0}"#)
        // Without what was answered, nothing is allowed.
        for json in [#"{"id":"11111111-2222-3333-4444-555555555555"}"#, #"{"allow":true}"#] {
            let call = try Message.readCall(Data(#"{"n":1,"body":{"answerHandoff":\#(json)}}"#.utf8))
            #expect(call.request == nil)
        }
    }

    // MARK: The side of the helper

    /// A service that is this very program, in a socket with a name.
    private func service(_ answer: @escaping @Sendable (Channel) async -> Void) throws -> (address: ServiceAddress, listener: Int32) {
        let address = ServiceAddress(base: URL(filePath: "/tmp/nx-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory))
        try address.prepareFolder()
        let listener = try address.startListeningToAgents()
        Thread.detachNewThread {
            while true {
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { return }
                Task { await answer(Channel(descriptor: descriptor, inputLimit: AgentMessage.requestLimit)) }
            }
        }
        return (address, listener)
    }

    private func end(_ address: ServiceAddress, _ listener: Int32) {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        try? FileManager.default.removeItem(at: address.base)
    }

    private static let hasSocket: Bool = {
        // On CI it is never skipped.
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
        let address = ServiceAddress(base: URL(filePath: "/tmp/nx-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory))
        defer { try? FileManager.default.removeItem(at: address.base) }
        return !address.refusesSocket
    }()

    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"))
    func `the socket of the agents is only of this user, and the helper only believes the service of its app`() async throws {
        let (address, listener) = try service { channel in
            if (try? await channel.next()) != nil, let frame = try? AgentMessage.encode(.nothingEarlier) { channel.send(frame) }
            _ = try? await channel.next()
            channel.close()
        }
        defer { end(address, listener) }
        var info = stat()
        #expect(lstat(address.agentSocketFile.path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600)
        #expect(lstat(address.folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(address.agentSocketFile != address.socketFile)

        let own = try #require(CodeHash.ofSelf()), request = AgentRequest.previousContext(cursor: nil)
        #expect(await AgentDoorClient(address: address, service: own).ask(request, within: .seconds(30)) == .success(.nothingEarlier))
        let other = CodeHash(hex: String(repeating: "ab", count: 20))
        #expect(await AgentDoorClient(address: address, service: other).ask(request, within: .seconds(30)) == .failure(.notConfirmed))
        #expect(await AgentDoorClient(address: address, service: nil).ask(request, within: .seconds(30)) == .failure(.notRunning))
        let nobody = ServiceAddress(base: address.base.appending(path: "nobody"))
        #expect(await AgentDoorClient(address: nobody, service: own).ask(request, within: .seconds(30)) == .failure(.notRunning))
    }

    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"))
    func `whoever waits for a question says that it came, and ends with the service`() async throws {
        let own = try #require(CodeHash.ofSelf())
        let (receipts, receipt) = AsyncStream.makeStream(of: Frame?.self)
        let (address, listener) = try service { channel in
            let asked = (try? await channel.next()).flatMap { try? AgentMessage.readRequest($0).get() }
            if asked == .listen, let frame = try? AgentMessage.encode(.woken("de quem?")) { channel.send(frame) }
            receipt.yield((try? await channel.next()) ?? nil)
            channel.close()
        }
        defer { end(address, listener) }
        #expect(await AgentDoorClient(address: address, service: own).listen() == "de quem?")
        for await one in receipts {
            #expect(one == AgentMessage.taken)
            break
        }

        for answer in [nil, AgentAnswer.noted, .refused(.unrecognized)] {
            let (address, listener) = try service { channel in
                _ = try? await channel.next()
                if let answer, let frame = try? AgentMessage.encode(answer) { channel.send(frame) }
                channel.close()
            }
            defer { end(address, listener) }
            #expect(await AgentDoorClient(address: address, service: own).listen() == nil)
        }
        let nobody = ServiceAddress(base: address.base.appending(path: "nobody"))
        #expect(await AgentDoorClient(address: nobody, service: own).listen() == nil)
    }

    /// Getting there and finding out who answered only block a thread, and nothing else ends them.
    @Test func `the limit is also of the time to get to the service`() async throws {
        let isOver = DispatchSemaphore(value: 0)
        defer { isOver.signal() }
        var door = AgentDoorClient(address: ServiceAddress(base: FileManager.default.temporaryDirectory), service: CodeHash(hex: "ab"))
        door.connect = {
            isOver.wait()
            return -1
        }
        let began = SuspendingClock.now
        #expect(await door.ask(AgentRequest.previousContext(cursor: nil), within: .milliseconds(100)) == .failure(.late))
        #expect(SuspendingClock.now - began < .seconds(20))
    }

    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"))
    func `a service that does not answer, leaves or says something else does not hold the helper`() async throws {
        let own = try #require(CodeHash.ofSelf()), request = AgentRequest.previousContext(cursor: nil)
        func ask(within limit: Duration, _ answer: @escaping @Sendable (Channel) async -> Void) async throws
            -> Result<AgentAnswer, AgentDoorClient.Failure> {
            let (address, listener) = try service(answer)
            defer { end(address, listener) }
            return await AgentDoorClient(address: address, service: own).ask(request, within: limit)
        }
        #expect(try await ask(within: .milliseconds(300)) { _ = try? await $0.next(); _ = try? await $0.next() } == .failure(.late))
        #expect(try await ask(within: .seconds(30)) { $0.close() } == .failure(.lost))
        #expect(try await ask(within: .seconds(30)) { channel in
            channel.send(Frame(kind: .control, body: Data("{}".utf8)))
            _ = try? await channel.next()
            _ = try? await channel.next()
        } == .failure(.lost))
    }
}
