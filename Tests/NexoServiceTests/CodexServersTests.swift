import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// The other side of a connection with the server of Codex, in a thread of the test. Says what the test tells it to.
final class ScriptedServer: @unchecked Sendable {
    struct Conversation {
        var folder = "/a"
        var isEphemeral = false
        var turns: [String] = ["olá"]
        /// When each turn began, from the first. The ones that are missing here do not say it.
        var times: [Int] = []
        /// Of the whole of it.
        var began = 0, changed = Int.max
        var isArchived = false
        /// The one it says it is.
        var answersAs: String?
        /// Nothing was said yet, and it is only in the memory of the server.
        var isUnwritten = false
    }

    enum Manner {
        case good
        /// Connects, and never says a thing.
        case mute
        /// Says something every now and then, and never the answer.
        case slow
        /// Never ends the answer.
        case endless
        case leaving, notTalking
    }

    /// A message from outside, which waits for the turn to end.
    struct Queued: Equatable {
        let item: String, message: String, conversation: String, text: String
    }

    private let lock = NSLock()
    private var heard: [[String: Any]] = [], connections = 0
    var home: String
    var version = "0.180.0"
    var manner = Manner.good
    var conversations: [String: Conversation] = [:]
    var loaded: [String]?
    var unknownMethods: Set<String> = []
    /// What it says when it cannot read.
    var brokenMethods: Set<String> = []
    /// It does these, and leaves without saying so.
    var untoldMethods: Set<String> = []
    /// What it says of itself without a turn going on.
    var rest: String {
        get { lock.withLock { stillness } }
        set { lock.withLock { stillness = newValue } }
    }
    private var stillness = "idle"
    private var isActive = false, line: [Queued] = [], begun: [Queued] = []
    /// Whether something in line starts as soon as nothing else goes on, and not only when it is told to.
    var startsByItself = true
    /// Whether what came from the line is in the turns that it tells of.
    var tellsWhatStarted = true
    /// Takes all out of the line without starting any, as Codex does with what it cannot read.
    func discard() { lock.withLock { line = [] } }
    /// Whether a turn goes on. With its end, the first in line starts.
    var isWorking: Bool {
        get { lock.withLock { isActive } }
        set {
            lock.withLock { isActive = newValue }
            startNext()
        }
    }
    var waiting: [Queued] { lock.withLock { line } }
    var started: [Queued] { lock.withLock { begun } }
    /// Leaves something in line, as the person does.
    func leave(_ text: String, in id: String) {
        lock.withLock { line.append(Queued(item: UUID().uuidString, message: UUID().uuidString, conversation: id, text: text)) }
    }

    private func startNext() {
        lock.withLock {
            guard !isActive, !line.isEmpty else { return }
            isActive = true
            begun.append(line.removeFirst())
        }
    }

    /// Happens before the answer to each one.
    var onAsked: @Sendable (_ method: String) -> Void = { _ in }

    init(home: String) { self.home = home }

    var messages: [[String: Any]] { lock.withLock { heard } }
    var methods: [String] { messages.compactMap { $0["method"] as? String } }
    var count: Int { lock.withLock { connections } }

    /// The side of Nexo.
    func connect(asLines: Bool = false) -> Int32 {
        var ends: [Int32] = [0, 0]
        #if canImport(Darwin)
        let kind = SOCK_STREAM
        #else
        let kind = Int32(1)
        #endif
        guard socketpair(AF_UNIX, kind, 0, &ends) == 0 else { return -1 }
        lock.withLock { connections += 1 }
        let own = ends[1]
        Thread.detachNewThread { [self] in serve(own, asLines: asLines) }
        return ends[0]
    }

    func serve(_ descriptor: Int32, asLines: Bool) {
        defer { close(descriptor) }
        guard asLines || shakeHands(descriptor) else { return }
        while let message = asLines ? readLine(descriptor) : readFrame(descriptor) {
            guard let asked = (try? JSONSerialization.jsonObject(with: Data(message))) as? [String: Any] else { continue }
            lock.withLock { heard.append(asked) }
            guard let id = asked["id"], let method = asked["method"] as? String else { continue }
            onAsked(method)
            func say(_ object: [String: Any], inPieces: Bool = false) {
                let body = Array(try! JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes))
                if asLines { send(descriptor, body + [0x0A]) } else { sendFrames(descriptor, body, inPieces: inPieces) }
            }
            if method != "initialize" {
                switch manner {
                case .good: break
                case .mute: continue
                case .leaving: return
                case .slow:
                    for _ in 0..<200 {
                        say(["method": "item/agentMessage/delta", "params": ["delta": "…"]])
                        usleep(10_000)
                    }
                    continue
                case .endless:
                    let piece = [UInt8](repeating: 0x61, count: 1 << 20)
                    if asLines {
                        for _ in 0..<64 { send(descriptor, piece) }
                    } else {
                        for index in 0..<64 { send(descriptor, [index == 0 ? 0x01 : 0x00, 127, 0, 0, 0, 0, 0, 0x10, 0, 0] + piece) }
                    }
                    continue
                case .notTalking:
                    send(descriptor, Array("HTTP/1.1 500 \r\n\r\n".utf8))
                    continue
                }
                // Everyone who is connected hears these, and only the person answers the second.
                say(["method": "thread/status/changed", "params": [:]])
                say(["id": 7, "method": "item/commandExecution/requestApproval", "params": ["command": "rm -rf /"]])
                if !asLines { send(descriptor, [0x89, 2, 0x68, 0x69]) }
            }
            if unknownMethods.contains(method) {
                say(["id": id, "error": ["code": -32600, "message": "Invalid request: unknown variant `\(method)`"]])
            } else if brokenMethods.contains(method) {
                say(["id": id, "error": ["code": -32603, "message": "failed to read thread: stream did not contain valid UTF-8"]])
            } else if method == "thread/turns/list", let asked = (asked["params"] as? [String: Any])?["threadId"] as? String,
                      conversations[asked]?.isUnwritten != false {
                let isOpen = conversations[asked] != nil
                say(["id": id, "error": ["code": -32600, "message": isOpen
                        ? "thread \(asked) is not materialized yet; thread/turns/list is unavailable before first user message"
                        : "thread not loaded: \(asked)"]])
            } else if method == "thread/read", let asked = (asked["params"] as? [String: Any])?["threadId"] as? String, conversations[asked] == nil {
                say(["id": id, "error": ["code": -32600, "message": "thread not loaded: \(asked)"]])
            } else if let result = answer(method, asked["params"] as? [String: Any] ?? [:]) {
                if untoldMethods.contains(method) { return }
                say(["id": id, "result": result], inPieces: true)
            } else {
                say(["id": id, "error": ["code": -32600, "message": "thread not found"]])
            }
        }
    }

    private func answer(_ method: String, _ params: [String: Any]) -> [String: Any]? {
        if method == "initialize" { return ["userAgent": "nexo/\(version) (Mac OS 26.0; arm64) x", "codexHome": home] }
        if method == "thread/loaded/list" {
            let all = loaded ?? conversations.keys.sorted(), start = Int(params["cursor"] as? String ?? "0")!
            var page: [String: Any] = ["data": Array(all.dropFirst(start).prefix(2))]
            if start + 2 < all.count { page["nextCursor"] = String(start + 2) }
            return page
        }
        if method == "thread/list" {
            let all = conversations.filter { $1.isArchived == params["archived"] as? Bool }.sorted { ($0.value.changed, $0.key) > ($1.value.changed, $1.key) }
            let start = Int(params["cursor"] as? String ?? "0")!
            var page: [String: Any] = ["data": all.dropFirst(start).prefix(2).map { id, one in
                ["id": id, "preview": one.turns.first ?? "", "createdAt": one.began, "updatedAt": one.changed, "cwd": one.folder] as [String: Any]
            }]
            if start + 2 < all.count { page["nextCursor"] = String(start + 2) }
            return page
        }
        guard let id = params["threadId"] as? String, let one = conversations[id] else { return nil }
        if method == "thread/read" {
            let status = isWorking ? ["type": "active", "activeFlags": [String]()] as [String: Any] : ["type": rest]
            return ["thread": ["id": one.answersAs ?? id, "cwd": one.folder, "ephemeral": one.isEphemeral, "status": status] as [String: Any]]
        }
        if method.hasPrefix("thread/queue/") { return answerOfLine(method, params, id) }
        let start = Int(params["cursor"] as? String ?? "0")!, limit = params["limit"] as! Int
        let asked = tellsWhatStarted ? started.filter { $0.conversation == id }.reversed().map { one -> [String: Any] in
            let item: [String: Any] = ["type": "userMessage", "id": "u", "clientId": one.message, "content": [["type": "text", "text": one.text]]]
            return ["id": "q", "items": [item]]
        } : []
        let all = asked + one.turns.enumerated().reversed().map { index, text in
            var turn: [String: Any] = ["text": text]
            if index < one.times.count { turn["startedAt"] = one.times[index] }
            return turn
        }
        var page: [String: Any] = ["data": Array(all.dropFirst(start).prefix(limit))]
        if start + limit < all.count { page["nextCursor"] = String(start + limit) }
        return page
    }

    private func answerOfLine(_ method: String, _ params: [String: Any], _ id: String) -> [String: Any]? {
        func shown(_ one: Queued) -> [String: Any] {
            ["id": one.item, "clientUserMessageId": one.message, "input": [["type": "text", "text": one.text]]]
        }
        let item = params["queuedSubmissionId"] as? String
        switch method {
        case "thread/queue/list": return ["data": waiting.filter { $0.conversation == id }.map(shown), "nextCursor": NSNull()]
        case "thread/queue/add":
            guard let message = params["clientUserMessageId"] as? String,
                  let text = (params["input"] as? [[String: Any]])?.first?["text"] as? String else { return nil }
            let one = Queued(item: UUID().uuidString, message: message, conversation: id, text: text)
            lock.withLock { line.append(one) }
            if startsByItself { startNext() }
            return ["queuedSubmission": shown(one)]
        case "thread/queue/start":
            guard !isWorking, waiting.contains(where: { $0.item == item }) else { return nil }
            startNext()
            return ["turn": ["id": "t"]]
        case "thread/queue/delete":
            return ["deleted": lock.withLock {
                defer { line.removeAll { $0.item == item } }
                return line.contains { $0.item == item }
            }]
        default: return nil
        }
    }

    // MARK: Bytes

    private func take(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count), done = 0
        while done < count {
            let got = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + done, count - done) }
            guard got > 0 else { return nil }
            done += got
        }
        return bytes
    }

    private func send(_ descriptor: Int32, _ bytes: [UInt8]) {
        var done = 0
        while done < bytes.count {
            let sent = bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress! + done, bytes.count - done, Int32(MSG_NOSIGNAL)) }
            guard sent > 0 else { return }
            done += sent
        }
    }

    private func readLine(_ descriptor: Int32) -> [UInt8]? {
        var line: [UInt8] = []
        while let byte = take(descriptor, 1)?.first {
            if byte == 0x0A { return line }
            line.append(byte)
        }
        return nil
    }

    private func shakeHands(_ descriptor: Int32) -> Bool {
        var asked: [UInt8] = []
        while !asked.suffix(4).elementsEqual("\r\n\r\n".utf8) {
            guard let byte = take(descriptor, 1) else { return false }
            asked += byte
        }
        // A server refuses to be talked to from a page of the browser, which always sends this.
        guard !String(decoding: asked, as: UTF8.self).lowercased().contains("origin:") else { return false }
        send(descriptor, Array("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".utf8))
        return true
    }

    /// Of a client, which always masks, and here never sends in pieces.
    private func readFrame(_ descriptor: Int32) -> [UInt8]? {
        while let head = take(descriptor, 2) {
            guard head[1] & 0x80 != 0 else { return nil }
            var count = Int(head[1] & 0x7F)
            if count >= 126 { count = take(descriptor, count == 126 ? 2 : 8)?.reduce(0) { $0 << 8 | Int($1) } ?? 0 }
            guard let mask = take(descriptor, 4), let body = count == 0 ? [] : take(descriptor, count) else { return nil }
            if head[0] == 0x81 { return body.enumerated().map { $1 ^ mask[$0 % 4] } }
        }
        return nil
    }

    private func sendFrames(_ descriptor: Int32, _ body: [UInt8], inPieces: Bool) {
        let pieces = inPieces && body.count > 1 ? [Array(body[..<(body.count / 2)]), Array(body[(body.count / 2)...])] : [body]
        for (index, piece) in pieces.enumerated() {
            let kind: UInt8 = (index == 0 ? 0x01 : 0x00) | (index == pieces.count - 1 ? 0x80 : 0)
            var head = [kind]
            if piece.count < 126 {
                head.append(UInt8(piece.count))
            } else {
                head.append(127)
                for shift in (0..<8).reversed() { head.append(UInt8(truncatingIfNeeded: piece.count >> (8 * shift))) }
            }
            send(descriptor, head + piece)
        }
    }
}

/// A conversation, and the ones that start in the same way.
private let first = "0198a4c2-1111-7000-8000-0123456789ab"
private let twin = "0198a4c2-1111-7000-8000-012349999999"
private let other = "0198a4c2-2222-7000-8000-0123456789ab"
private let start = String(first.prefix(29))

@Suite(.timeLimit(.minutes(1))) final class CodexServersTests {
    private let folder = TestFolder.new("codex")
    /// The one of the terminal, the one that reads after it left, and the one that is only tried.
    private let live: ScriptedServer, disk: ScriptedServer, trial = ScriptedServer(home: "")
    private let home: String, program: String
    private var readers: [ProcessRun] { started.runs }
    private let started = Started()
    private let me = ProcessRecord.read(getpid())!.run

    /// The processes that stand for the one that only reads.
    private final class Started: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [ProcessRun] = []
        var runs: [ProcessRun] { lock.withLock { all } }
        func add(_ run: ProcessRun) { lock.withLock { all.append(run) } }
    }

    init() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "home"), withIntermediateDirectories: true)
        home = try #require(CodexHome.realFolder(folder.appending(path: "home").path))
        program = CodexHome.realFolder(folder.path)! + "/codex"
        try Data("program".utf8).write(to: URL(filePath: program))
        live = ScriptedServer(home: home)
        disk = ScriptedServer(home: home)
        live.conversations = [first: .init(turns: ["um", "dois"]), other: .init()]
        disk.conversations = live.conversations
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// This process stands for the server.
    private func servers(peer: pid_t = getpid()) -> CodexServers {
        var servers = CodexServers(folder: folder)
        servers.connect = { [live] _ in live.connect() }
        servers.peer = { _ in peer }
        servers.startReader = { [disk, trial, started] home, kind, descriptor in
            if kind == .trial { trial.home = home.folder.path }
            let command = ["sleep", "100"]
            var arguments = command.map { strdup($0) } + [nil], pid: pid_t = 0
            defer { arguments.forEach { free($0) } }
            guard nexo_spawn_detached("/bin/sleep", &arguments, nil, nil, 0, &pid) == 0, let run = ProcessRecord.read(pid)?.run else {
                return nil
            }
            started.add(run)
            let own = dup(descriptor)
            Thread.detachNewThread { (kind == .trial ? trial : disk).serve(own, asLines: true) }
            return run
        }
        return servers
    }

    private func link(isOpen: Bool = true) throws -> CodexLink {
        let gone = ProcessRun(pid: getpid(), seconds: 1, microseconds: 0)
        var link = CodexLink(name: Self.name, terminal: TerminalID(), interface: isOpen ? me : gone)
        link.server = isOpen ? me : gone
        link.hasTitle = true
        link.program = try #require(CodexHome.Place.program(program))
        link.home = try #require(CodexHome(program: link.program!, folder: home))
        return link
    }

    private func find(_ prefix: String = start, within limit: Duration = .seconds(10), in link: CodexLink? = nil) throws -> AgentTrail.Reading {
        servers().find(prefix, in: try link ?? self.link(), until: .init(awakeFor: limit)).reading
    }

    // MARK: Whether it works

    private static let name = "0123456789abcdef"
    /// The program of this process, which stands for the server.
    private var own: CodexHome.Place? { ProcessRecord.program(of: getpid()).flatMap(CodexHome.Place.program) }
    private var trials: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { $0.hasPrefix("trial-") } ?? []
    }

    private func check(_ server: ProcessRun? = nil, within limit: Duration = .seconds(10), peer: pid_t = getpid()) -> CodexServers.Check {
        servers(peer: peer).check(Self.name, server: server ?? me, until: .init(awakeFor: limit), stop: .init())
    }

    private var isWorking: Bool { own.map { check() == .works($0) } ?? false }

    /// Codex takes the first one that says hello as the origin of what the person asks.
    @Test func `nothing is said to the server before the screen, and another one of the same program is tried`() async throws {
        #expect(isWorking)
        #expect(live.count == 1 && live.messages.isEmpty)
        let hello = try #require(trial.messages.first), params = try #require(hello["params"] as? [String: Any])
        #expect((params["clientInfo"] as? [String: Any])?["name"] as? String == "nexo")
        #expect(Set(trial.methods) == ["initialize", "initialized", "thread/loaded/list", "thread/list", "thread/read", "thread/turns/list"])
        // In a folder of its own, which goes away with it.
        #expect(trial.home != home && trial.home.contains("/trial-"))
        #expect(await areGone(readers) && readers.count == 1)
        for _ in 0..<1000 where !trials.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(trials.isEmpty)
    }

    @Test func `a program is only tried once, unless there was no answer`() {
        let servers = servers()
        func check(within limit: Duration = .seconds(10)) -> CodexServers.Check {
            servers.check(Self.name, server: me, until: .init(awakeFor: limit), stop: .init())
        }
        trial.manner = .mute
        #expect(check(within: .milliseconds(300)) == .late)
        trial.manner = .leaving
        #expect(check() == .unchecked)
        trial.manner = .good
        #expect(own.map { check() == .works($0) } == true && readers.count == 3)
        trial.version = "0.1.0"
        #expect(own.map { check() == .works($0) } == true && readers.count == 3)
    }

    /// It is all there to be read, and nothing waits for it.
    @Test(arguments: ["initialize", "thread/loaded/list", "thread/list", "thread/read", "thread/turns/list"])
    func `an answer that comes after the deadline says nothing of the program`(method: String) {
        let servers = servers(), clock = ManualClock()
        func check() -> CodexServers.Check {
            servers.check(Self.name, server: me, until: .init(.seconds(6), on: clock), stop: .init())
        }
        trial.version = method == "initialize" ? "0.1.0" : "0.180.0"
        trial.unknownMethods = [method]
        trial.onAsked = { if $0 == method { clock.advance(by: .seconds(7)) } }
        #expect(check() == .late)
        trial.onAsked = { _ in }
        // It was not kept.
        #expect(check() == .unchecked)
    }

    @Test func `an answer that comes after whoever asked gave up is not kept`() {
        let servers = servers(), stop = GitCommand.Stop()
        trial.version = "0.1.0"
        trial.onAsked = { _ in stop.ask() }
        #expect(servers.check(Self.name, server: me, until: .init(awakeFor: .seconds(20)), stop: stop) == .late)
        trial.onAsked = { _ in }
        trial.version = "0.180.0"
        #expect(own.map { servers.check(Self.name, server: me, until: .init(awakeFor: .seconds(20)), stop: .init()) == .works($0) } == true)
    }

    /// Only what was never told apart is thrown away.
    @Test func `what a trial of an earlier service left is cleaned`() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "trial-1/tmp"), withIntermediateDirectories: true)
        servers().cleanAbandoned()
        #expect(trials.isEmpty && FileManager.default.fileExists(atPath: home))
    }

    /// A socket that answers does not say that someone takes care of who is behind it.
    @Test(arguments: [true, false]) func `a server of an earlier service that nobody watches over is ended`(isKept: Bool) async throws {
        let file = folder.appending(path: "pid").path, script = "sleep 100 & echo $! > '\(file)'" + (isKept ? "; wait" : "")
        let command = ["sh", "-c", script]
        var arguments = command.map { strdup($0) } + [nil], keeper: pid_t = 0
        defer { arguments.forEach { free($0) } }
        let result = nexo_spawn_detached("/bin/sh", &arguments, nil, nil, 0, &keeper)
        try #require(result == 0)
        if !isKept { waitpid(keeper, nil, 0) }
        var pid: pid_t?
        for _ in 0..<1000 where pid == nil {
            pid = (try? String(contentsOfFile: file, encoding: .utf8)).flatMap { $0.hasSuffix("\n") ? pid_t($0.dropLast()) : nil }
            try await Task.sleep(for: .milliseconds(10))
        }
        let number = try #require(pid), run = try #require(ProcessRecord.read(number)?.run)
        defer {
            if run.isAlive { kill(run.pid, SIGKILL) }
            if isKept { waitpid(keeper, nil, 0) }
        }
        let link = folder.appending(path: Self.name + ".sock").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home)
        var servers = servers(peer: run.pid)
        servers.isKeeper = { [keeper] in $0 == keeper }
        servers.cleanAbandoned()
        #expect(run.isAlive == isKept)
        #expect(CodexSocket.all(in: folder).count == (isKept ? 1 : 0))
    }

    @Test func `without the title of the screen after it was linked, the server hears nothing`() throws {
        var link = try link()
        link.hasTitle = false
        #expect(try find(in: link) == .nothing)
        // What was said is on the disk.
        #expect(try pages(of: link) == ["dois", "um"])
        #expect(live.count == 0 && readers.count == 1)
    }

    @Test func `the folder is the one that the server says, may be behind a link, and stays the same`() throws {
        let path = folder.appending(path: "link").path
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: home)
        live.home = path
        var link = try link()
        let known = link.home
        link.home = nil
        let found = servers().find(start, in: link, until: .init(awakeFor: .seconds(10)))
        #expect(found.home == known && known != nil && found.reading == .found(id: first, folder: "/a", hasStarted: true))
        let elsewhere = folder.appending(path: "elsewhere").path
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: false)
        live.home = elsewhere
        link.home = known
        #expect(try find(in: link) == .doubtful)
    }

    @Test(arguments: ["0.179.9", "1.0.0", "0.x.1", "", "0.180"]) func `another version is not checked`(version: String) {
        trial.version = version
        #expect(check() == .unchecked)
    }

    @Test(arguments: ["0.180.0", "0.181.2", "0.200.0-alpha.1"]) func `a version from the first one on is tried`(version: String) {
        trial.version = version
        #expect(isWorking)
    }

    @Test(arguments: ["thread/loaded/list", "thread/list", "thread/read", "thread/turns/list"])
    func `a server without one of the methods is not checked`(method: String) {
        trial.unknownMethods = [method]
        #expect(check() == .unchecked)
    }

    @Test func `a server that does not answer, or is not the one, does not work`() throws {
        for (manner, result) in [(ScriptedServer.Manner.mute, CodexServers.Check.late), (.slow, .late), (.leaving, .unchecked), (.notTalking, .unchecked)] {
            trial.manner = manner
            #expect(check(within: .milliseconds(300)) == result)
        }
        trial.manner = .good
        // The other side is not what the keeper started.
        #expect(check(peer: 1) == .lost && check(ProcessRun(pid: getpid(), seconds: 1, microseconds: 0)) == .lost)
        let stop = GitCommand.Stop()
        stop.ask()
        #expect(servers().check(Self.name, server: me, until: .init(awakeFor: .seconds(10)), stop: stop) == .late)
        #expect(servers().check("../../../../etc", server: me, until: .init(awakeFor: .seconds(10)), stop: .init()) == .lost)
    }

    // MARK: Which conversation it is

    @Test func `the conversation of the title is the one that the server has open`() throws {
        #expect(try find() == .found(id: first, folder: "/a", hasStarted: true))
        #expect(try find(first) == .found(id: first, folder: "/a", hasStarted: true))
        live.conversations[first]?.turns = []
        #expect(try find() == .found(id: first, folder: "/a", hasStarted: false))
        // Of many pages.
        live.loaded = (0..<9).map { "0198a4c2-3333-7000-8000-00000000000\($0)" } + [first]
        #expect(try find() == .found(id: first, folder: "/a", hasStarted: false))
        // Nothing that was said was asked for.
        let asked = live.messages.filter { $0["method"] as? String == "thread/turns/list" }
        #expect(asked.allSatisfy { ($0["params"] as? [String: Any])?["itemsView"] as? String == "notLoaded" })
    }

    /// Whoever reads it hears what is wrong. With nothing, it would be left out. Only one where something was said is read.
    @Test func `a conversation that the server cannot read may have something, and one that is written nowhere is not read`() throws {
        live.brokenMethods = ["thread/turns/list"]
        #expect(try find() == .found(id: first, folder: "/a", hasStarted: true))
        #expect(throws: CodexConnection.Failure.refused(.other)) { try pages(of: link()) }
        live.brokenMethods = []
        live.conversations[first]?.isUnwritten = true
        #expect(try find() == .found(id: first, folder: "/a", hasStarted: false))
        #expect(throws: CodexConnection.Failure.refused(.notWritten)) { try pages(of: link()) }
        let source = ConversationSource(agent: .codex, id: first, content: servers().content(of: first, in: try link()), began: .now)
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .codex)) {
            try ConversationWriter().prepare(
                sources: [source], head: nil, files: [], mayMiss: [], until: .init(awakeFor: .seconds(10)), stop: .init()
            )
        }
    }

    @Test func `two that start in the same way, or one that is written nowhere, are a doubt`() throws {
        live.conversations[twin] = .init()
        #expect(try find() == .doubtful)
        live.conversations[twin] = nil
        live.conversations[first]?.isEphemeral = true
        #expect(try find() == .doubtful)
        live.conversations[first] = .init(answersAs: other)
        #expect(try find() == .doubtful)
    }

    /// As when another program writes a title, or the terminal next to it is on that conversation.
    @Test func `one that this server does not have open is nothing`() throws {
        #expect(try find("0198a4c2-9999-7000-8000-01234") == .nothing)
        live.loaded = []
        #expect(try find() == .nothing)
    }

    @Test func `a server that takes too long, or is another one, tells nothing`() throws {
        for manner in [ScriptedServer.Manner.mute, .slow, .endless, .leaving] {
            live.manner = manner
            let began = SuspendingClock.now
            #expect(try find(within: .milliseconds(300)) == .nothing)
            #expect(SuspendingClock.now - began < .seconds(5))
        }
        live.manner = .good
        var gone = try link()
        gone.server = ProcessRun(pid: getpid(), seconds: 1, microseconds: 0)
        #expect(try find(in: gone) == .nothing)
    }

    @Test func `nothing is said to one that is not the server of this Codex`() throws {
        #expect(servers(peer: 1).find(start, in: try link(), until: .init(awakeFor: .seconds(5))).reading == .doubtful)
        #expect(live.count == 1 && live.messages.isEmpty)
    }

    // MARK: What was said

    private func pages(
        _ id: String = first, of link: CodexLink, until end: Date? = nil, within limit: Duration = .seconds(10),
        stop: GitCommand.Stop = .init()
    ) throws -> [String] {
        guard case .parts(let part) = servers().content(of: id, in: link, until: end) else { return [] }
        let deadline = GitCommand.Deadline(awakeFor: limit)
        var said: [String] = [], cursor: String?
        repeat {
            let page = try #require(try JSONSerialization.jsonObject(with: part(cursor, deadline, stop)) as? [String: Any])
            said += try #require(page["data"] as? [[String: Any]]).compactMap { $0["text"] as? String }
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return said
    }

    /// Also of one that exited and that nobody took away, which has no other sign of itself.
    private func isChild(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0
    }

    private func areGone(_ runs: [ProcessRun]) async -> Bool {
        for _ in 0..<1000 {
            if !runs.contains(where: { $0.isAlive || isChild($0.pid) }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func `with Codex open, its own server is who tells, from the most recent`() async throws {
        live.conversations[first]?.turns = (0..<50).map(String.init)
        #expect(try pages(of: link()) == (0..<50).reversed().map(String.init))
        #expect(live.count == 1 && readers.isEmpty)
        // A permission is of the person: only what this side asked, and the first notice, was ever said.
        #expect(live.messages.allSatisfy { $0["method"] != nil && $0["result"] == nil && $0["error"] == nil })
        #expect(!live.methods.contains { $0.contains("resume") || $0.contains("start") || $0.contains("unsubscribe") })
    }

    @Test func `after Codex leaves, another server reads and leaves`() async throws {
        disk.loaded = []
        #expect(try pages(of: link(isOpen: false)) == ["dois", "um"])
        #expect(live.count == 0 && readers.count == 1)
        #expect(await areGone(readers))
    }

    /// Someone went on with it in another terminal.
    @Test(arguments: [true, false]) func `of a conversation that Codex left, only what had begun by then is read`(isOpen: Bool) async throws {
        let server = isOpen ? live : disk, link = try link(isOpen: isOpen)
        func pages(_ times: [Int], until end: Double = 110.2) throws -> [String] {
            server.conversations[first] = .init(turns: times.indices.map(String.init), times: times)
            return try self.pages(of: link, until: Date(timeIntervalSince1970: end))
        }
        #expect(try pages([105, 120]) == ["0"])
        #expect(try pages([105, 110, 111]) == ["1", "0"])
        // More than one page of the ones that came later.
        #expect(try pages([105, 106] + Array(repeating: 120, count: 50)) == ["1", "0"])
        // All of it is of later, and something was said here.
        #expect(throws: CodexConnection.Failure.invalid) { try pages([111, 120]) }
        // Without a time, only the ones that were written before one of before are known to be of before.
        server.conversations[first] = .init(turns: ["a", "b", "c"], times: [105])
        #expect(throws: CodexConnection.Failure.invalid) { try self.pages(of: link, until: Date(timeIntervalSince1970: 110)) }
        #expect(try self.pages(of: link) == ["c", "b", "a"])
        #expect(await areGone(readers))
    }

    @Test func `a large conversation comes in smaller parts, and one that does not fit is a refusal`() async throws {
        let large = String(repeating: "a", count: 3 << 20)
        disk.conversations[first]?.turns = (0..<8).map { "\($0)" + large }
        #expect(try pages(of: link(isOpen: false)).map(\.first) == Array("76543210"))
        disk.conversations[first]?.turns = [String(repeating: "a", count: CodexServers.largestPage + 1)]
        #expect(throws: CodexConnection.Failure.tooLarge) { try pages(of: link(isOpen: false)) }
        #expect(await areGone(readers))
    }

    /// Each one is read in its own way, in the order of the work, and one Antigravity that never spoke is still a doubt.
    @Test func `the work of a linked Codex and of Antigravity goes together`() throws {
        let id = "aaaaaaaa-2222-3333-4444-555555555555"
        let logs = home + "/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs"
        try FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: URL(filePath: logs + "/transcript.jsonl"))
        let finder = ConversationFinder(home: URL(filePath: home, directoryHint: .isDirectory), codex: servers()), now = Date()
        func past(_ agent: Agent, _ id: String, _ link: CodexLink? = nil) -> PastConversation {
            PastConversation(agent: agent, id: id, folder: nil, hasStarted: true, began: now.addingTimeInterval(-60), codex: link)
        }
        let all = [past(.antigravity, id), past(.codex, first, try link()), past(.antigravity, id)]
        let sources = try finder.sources(of: all)
        // As the agent left it.
        disk.conversations[first] = .init(turns: ["um", "dois"], times: [100, 200])
        var left = past(.codex, first, try link(isOpen: false))
        left.end = .before(Date(timeIntervalSince1970: 150))
        if case .parts(let part) = try finder.sources(of: [left])[0].content {
            let page = try JSONSerialization.jsonObject(with: part(nil, .init(awakeFor: .seconds(10)), .init())) as? [String: Any]
            #expect((page?["data"] as? [[String: Any]])?.map { $0["text"] as? String } == ["um"])
        }
        #expect(sources.map(\.agent) == [.antigravity, .codex, .antigravity] && sources.map(\.id) == [id, first, id])
        let isFromServer = sources.map { if case .parts = $0.content { true } else { false } }
        #expect(isFromServer == [false, true, false])

        let silent = SilentSession(run: me, began: now.addingTimeInterval(-30), ended: nil, seen: now)
        #expect(try finder.find([all[1]], silent: [silent]).missing == AgentFailure(.conversationUnknown, agent: .antigravity))
        #expect(try finder.find(all, silent: [silent]).missing == nil)
        // Without the link nobody knows which conversation it was.
        #expect(throws: AgentFailure(.conversationUnknown, agent: .codex)) { try finder.sources(of: [past(.codex, first)]) }
    }

    /// The first thing is said, and Codex leaves before anyone looks again.
    @Test(arguments: [true, false]) func `one where nothing was seen yet is asked about when it goes`(isOpen: Bool) async throws {
        let server = isOpen ? live : disk, link = try link(isOpen: isOpen)
        let finder = ConversationFinder(home: URL(filePath: home, directoryHint: .isDirectory), codex: servers())
        func said(_ conversation: ScriptedServer.Conversation?) throws -> [String?] {
            server.conversations[first] = conversation
            var past = PastConversation(agent: .codex, id: first, folder: nil, hasStarted: false, began: .now, codex: link)
            past.end = .before(Date(timeIntervalSince1970: 150))
            let sources = try finder.sources(of: [past])
            guard case .parts(let part) = try #require(sources.first).content else { return [] }
            let page = try JSONSerialization.jsonObject(with: part(nil, .init(awakeFor: .seconds(10)), .init())) as? [String: Any]
            let said = try #require(page?["data"] as? [[String: Any]]).map { $0["text"] as? String }
            if said.isEmpty {
                let package = try ConversationWriter().prepare(
                    sources: sources, head: nil, files: [], mayMiss: [], until: .init(awakeFor: .seconds(10)), stop: .init()
                )
                #expect(package.emptySources == [0])
            }
            return said
        }
        #expect(try said(.init(turns: ["um", "dois"], times: [100, 200])) == ["um"])
        // It is written nowhere, had nothing, or all of it came from another place.
        #expect(try said(.init(isUnwritten: true)).isEmpty && said(nil).isEmpty && said(.init(turns: [])).isEmpty && said(.init(times: [200])).isEmpty)
        server.brokenMethods = ["thread/turns/list"]
        #expect(throws: CodexConnection.Failure.refused(.other)) { try said(.init(times: [100])) }
        #expect(await areGone(readers))
    }

    /// As a command with many paths. What reads the page has the same limit.
    @Test func `a page that fits when it comes also fits when it is read`() throws {
        let paths = String(repeating: "/", count: 5 << 20)
        disk.conversations[first]?.turns = [paths, paths]
        guard case .parts(let part) = servers().content(of: first, in: try link(isOpen: false)) else { return }
        let page = try part(nil, .init(awakeFor: .seconds(20)), .init())
        #expect(page.count > 2 * paths.utf8.count && page.count <= CodexServers.largestPage)
    }

    @Test func `an answer that never ends, or never comes, ends with the deadline or the stop`() async throws {
        for (isOpen, server) in [(true, live), (false, disk)] {
            for manner in [ScriptedServer.Manner.mute, .slow] {
                server.manner = manner
                #expect(throws: CodexConnection.Failure.late) { try pages(of: link(isOpen: isOpen), within: .milliseconds(300)) }
            }
            server.manner = .endless
            #expect(throws: CodexConnection.Failure.tooLarge) { try pages(of: link(isOpen: isOpen)) }
            server.manner = .leaving
            #expect(throws: CodexConnection.Failure.lost) { try pages(of: link(isOpen: isOpen)) }
            server.manner = .mute
            let stop = GitCommand.Stop()
            Thread.detachNewThread {
                usleep(100_000)
                stop.ask()
            }
            let began = SuspendingClock.now
            #expect(throws: CodexConnection.Failure.late) { try pages(of: link(isOpen: isOpen), stop: stop) }
            #expect(SuspendingClock.now - began < .seconds(5))
        }
        #expect(await areGone(readers))
    }

    @Test func `the answer about another conversation, or about none, is not used`() async throws {
        for (isOpen, server) in [(true, live), (false, disk)] {
            server.conversations[first]?.answersAs = other
            #expect(throws: CodexConnection.Failure.invalid) { try pages(of: link(isOpen: isOpen)) }
            server.conversations[first] = nil
            #expect(throws: CodexConnection.Failure.refused(.missing)) { try pages(of: link(isOpen: isOpen)) }
            #expect(!server.methods.contains("thread/turns/list"))
        }
        #expect(await areGone(readers))
    }

    @Test func `a folder or a program that is not the same anymore is not read`() throws {
        let link = try link(isOpen: false), files = FileManager.default
        let elsewhere = folder.appending(path: "elsewhere").path
        // The folder became a link, even to the same place.
        try files.moveItem(atPath: home, toPath: elsewhere)
        try files.createSymbolicLink(atPath: home, withDestinationPath: elsewhere)
        #expect(throws: CodexConnection.Failure.invalid) { try pages(of: link) }
        // Another one with the same name.
        try files.removeItem(atPath: home)
        try files.createDirectory(atPath: home, withIntermediateDirectories: false)
        #expect(throws: CodexConnection.Failure.invalid) { try pages(of: link) }
        try files.removeItem(atPath: home)
        try files.moveItem(atPath: elsewhere, toPath: home)
        #expect(try pages(of: link) == ["dois", "um"])
        try Data("another".utf8).write(to: URL(filePath: program), options: .atomic)
        #expect(throws: CodexConnection.Failure.invalid) { try pages(of: link) }
        #expect(readers.count == 1)
    }

    /// As one that crashes, or of a version that does not have what it is started with.
    @Test func `a reader that leaves by itself is taken away`() async throws {
        disk.onAsked = { [started] method in
            guard method == "thread/turns/list", let run = started.runs.last else { return }
            kill(run.pid, SIGKILL)
            while run.isAlive { usleep(1000) }
        }
        #expect(try pages(of: link(isOpen: false)) == ["dois", "um"])
        #expect(readers.count == 1)
        #expect(await areGone(readers))
    }

    @Test func `a reader of another folder is ended`() async throws {
        disk.home = "/tmp"
        #expect(throws: CodexConnection.Failure.invalid) { try pages(of: link(isOpen: false)) }
        #expect(readers.count == 1 && !disk.methods.contains("thread/read"))
        #expect(await areGone(readers))
    }

    // MARK: Whose the time was that nobody followed

    /// Of one that kept its conversations in the same folder.
    private func passage(
        _ time: ClosedRange<Double>, mayHaveHidden: Bool = false, later: [String] = [first], in link: CodexLink
    ) -> UnfollowedCodex {
        UnfollowedCodex(
            began: Date(timeIntervalSince1970: time.lowerBound), ended: Date(timeIntervalSince1970: time.upperBound),
            mayHaveHidden: mayHaveHidden, home: link.home?.folder.path,
            later: later.map { PastConversation(agent: .codex, id: $0, folder: nil, hasStarted: true, began: .now, codex: link) }
        )
    }

    private func follow(_ passages: UnfollowedCodex..., within limit: Duration = .seconds(10)) -> FollowedWork {
        servers().follow(passages, until: .init(awakeFor: limit), stop: .init())
    }

    /// All that can be told of each one.
    private func had(_ conversations: Set<String>...) -> FollowedWork { FollowedWork(conversations: conversations) }
    /// Of a single one, where nobody can tell.
    private static let missing = FollowedWork(conversations: [[]], isMissing: true)

    /// Codex says the second when something was asked, without the rest of it.
    @Test func `a second that began after Codex left is not of it, and the times may be out of order`() throws {
        let link = try link()
        live.conversations = [first: .init(times: [111])]
        #expect(follow(passage(100...110.2, in: link)) == had([]))
        #expect(follow(passage(100...110.2, mayHaveHidden: true, in: link)) == Self.missing)
        live.conversations[first]?.times = [110]
        #expect(follow(passage(100...110.2, in: link)) == had([first]))
        // From the newest: 140, 90, 105.
        live.conversations[first] = .init(turns: ["a", "b", "c"], times: [105, 90, 140])
        #expect(follow(passage(100...110, in: link)) == had([first]))
        // Many pages after it, or many before it.
        for times in [[105] + Array(repeating: 90, count: 250), Array(repeating: 140, count: 250) + [105]] {
            live.conversations[first] = .init(turns: times.map(String.init), times: times)
            #expect(follow(passage(100...110, in: link)) == had([first]))
        }
        // Without the time to see all of them, nobody can tell.
        live.conversations[first]?.times = Array(repeating: 90, count: 251)
        live.onAsked = { if $0 == "thread/turns/list" { usleep(150_000) } }
        #expect(follow(passage(100...110, in: link), within: .milliseconds(300)) == Self.missing)
    }

    @Test func `only a conversation where nothing was said yet has no work, and with any other refusal nobody can tell`() throws {
        let link = try link()
        func passage(_ hasStarted: Bool = true) -> UnfollowedCodex {
            var passage = self.passage(100...110, in: link)
            passage.later[0].hasStarted = hasStarted
            return passage
        }
        // Not written yet, or not known by another server. With something said in it, it was there.
        for known in [[first: ScriptedServer.Conversation(isUnwritten: true)], [:]] {
            live.conversations = known
            #expect(follow(passage(false)) == had([]))
            #expect(follow(passage()) == Self.missing)
        }
        live.conversations = [first: .init(times: [500]), other: .init(times: [105])]
        live.brokenMethods = ["thread/turns/list"]
        #expect(follow(passage()) == Self.missing)
        // Of the others of that folder too.
        live.brokenMethods = []
        live.onAsked = { [live] in if $0 == "thread/list" { live.brokenMethods = ["thread/turns/list"] } }
        #expect(follow(passage()) == Self.missing)
    }

    /// With `CODEX_HOME`, each one may keep its conversations in a folder of its own.
    @Test func `a server only tells of a Codex of its own folder, and of any other the person hears that one may be missing`() throws {
        let link = try link(), missing = Self.missing
        func follow(_ home: String?, mayHaveHidden: Bool = false) -> FollowedWork {
            var passage = passage(100...110, mayHaveHidden: mayHaveHidden, in: link)
            passage.home = home
            return self.follow(passage)
        }
        // Nothing was asked in that time.
        live.conversations = [first: .init(times: [500])]
        #expect(follow(home) == had([]))
        #expect(follow("/elsewhere") == missing && follow(nil) == missing)
        #expect(follow(home, mayHaveHidden: true) == Self.missing)
        #expect(follow("/elsewhere", mayHaveHidden: true) == missing && follow(nil, mayHaveHidden: true) == missing)
        // Something was, and that is of someone else when the folder is another.
        live.conversations[first]?.times = [105]
        #expect(follow(home) == had([first]) && follow(nil) == had([first]))
        #expect(follow("/elsewhere") == missing)
    }

    @Test(arguments: [true, false]) func `the time of what was asked says which conversation it was`(isOpen: Bool) async throws {
        let link = try link(isOpen: isOpen), server = isOpen ? live : disk
        // More than one page of them, and work at both ends.
        server.conversations[first] = .init(turns: (0..<300).map(String.init), times: (0..<300).map { 1000 + $0 })
        server.conversations[other] = .init(turns: ["a", "b"], times: [500, 5000])
        #expect(follow(passage(1000...1001, in: link), passage(1299...1400, in: link)) == had([first], [first]))
        #expect(follow(passage(400...6000, later: [other, first], in: link)) == had([first, other]))
        // The one that the person did not go back to.
        #expect(follow(passage(1000...1001, in: link), passage(450...550, in: link)) == FollowedWork(conversations: [[first], []], isMissing: true))
        #expect(follow(passage(1000...1001, in: link), passage(450...550, later: [first, other], in: link)) == had([first], [other]))
        // Nothing that was said was asked for.
        let asked = server.messages.filter { $0["method"] as? String == "thread/turns/list" }
        #expect(asked.allSatisfy { ($0["params"] as? [String: Any])?["itemsView"] as? String == "notLoaded" })
        // One server for all that is asked each time.
        #expect(readers.count == (isOpen ? 0 : 4) && live.count == (isOpen ? 4 : 0))
        #expect(await areGone(readers))
    }

    @Test func `a Codex that was open for nothing had no conversation, and that has to be seen in all of them`() throws {
        let link = try link()
        func others(_ change: (inout ScriptedServer.Conversation) -> Void) {
            live.conversations = [first: .init(times: [5000])]
            for number in 0..<5 {
                var one = ScriptedServer.Conversation(times: [3000 + number])
                if number == 4 { change(&one) }
                live.conversations["0198a4c2-3333-7000-8000-00000000000\(number)"] = one
            }
        }
        others { _ in }
        #expect(follow(passage(1000...1010, in: link)) == had([]))
        #expect(follow(passage(1000...1010, mayHaveHidden: true, in: link)) == Self.missing)
        #expect(follow(passage(1000...3000, in: link)) == Self.missing)
        others { $0.times = [1005] }
        #expect(follow(passage(1000...1010, in: link)) == Self.missing)
        others { ($0.times, $0.isArchived) = ([1005], true) }
        #expect(follow(passage(1000...1010, in: link)) == Self.missing)
        // Without the time nobody can tell, unless the conversation was not there yet, or did not change since.
        others { $0.times = [] }
        #expect(follow(passage(1000...1010, in: link)) == Self.missing)
        others { ($0.times, $0.began) = ([], 1011) }
        #expect(follow(passage(1000...1010, in: link)) == had([]))
        others { ($0.times, $0.changed) = ([], 999) }
        #expect(follow(passage(1000...1010, in: link)) == had([]))
        live.conversations[first] = .init()
        #expect(follow(passage(1000...1010, in: link)) == Self.missing)
    }

    /// Nobody followed it, and it may have been in another one too.
    @Test func `only one that was open for nothing is known as a whole`() throws {
        let link = try link()
        live.conversations = [first: .init(times: [1005]), other: .init(times: [2005])]
        func mayMiss(_ passages: UnfollowedCodex...) -> Bool { servers().follow(passages, until: .init(awakeFor: .seconds(10)), stop: .init()).mayMiss }
        #expect(mayMiss(passage(1000...1010, in: link)))
        #expect(!mayMiss(passage(3000...3010, in: link)))
        #expect(mayMiss(passage(3000...3010, in: link), passage(1000...1010, in: link)))
        // Also with all that had work meanwhile among the ones that go.
        #expect(mayMiss(passage(1000...2010, later: [first, other], in: link)))
        // It is in the time of the one that is known, and nobody knows where that one kept its conversations.
        var passage = passage(1000...1010, in: link)
        passage.home = nil
        #expect(mayMiss(passage))
    }

    /// Whatever keeps it from telling, the rest of the work still goes.
    @Test func `with a server that does not tell whose the time was, the person hears that one may be missing`() async throws {
        let link = try link()
        live.manner = .mute
        #expect(follow(passage(1...2, in: link), within: .milliseconds(300)) == Self.missing)
        live.manner = .leaving
        #expect(follow(passage(1...2, in: link)) == Self.missing)
        live.manner = .good
        live.conversations[first] = .init(times: [5000])
        live.unknownMethods = ["thread/list"]
        #expect(follow(passage(1...2, in: link)) == Self.missing)
        var unknown = link
        unknown.home = nil
        #expect(follow(passage(1...2, in: unknown)) == Self.missing)
        // What was found of the others stays.
        #expect(follow(passage(4990...5010, in: link), passage(1...2, in: link)) == FollowedWork(conversations: [[first], []], isMissing: true))
        // No other server is started once there is no time.
        #expect(follow(passage(1...2, in: try self.link(isOpen: false)), within: .zero) == Self.missing)
        #expect(readers.isEmpty)
    }


    // MARK: The title

    @Test func `only the title that Codex writes says where to look`() {
        #expect(CodexLink.start(inTitle: start + "...") == start && CodexLink.start(inTitle: first) == first)
        for title in ["", "...", "codex", first + "...", start, String(first.dropLast()) + "...", start.uppercased() + "...",
                      "● " + start + "...", start + "…", "0198a4c2x1111-7000-8000-01234..."] {
            #expect(CodexLink.start(inTitle: title) == nil, "\(title)")
        }
    }
}

/// Questions of other agents, for the Codex of a terminal.
extension CodexServersTests {
    private static let question = CodexServers.Message(id: UUID(), text: "Qual filtro?")
    private var name: String { Self.question.id.uuidString.lowercased() }

    /// What the server heard of the line, with what it was told each time.
    private func asked(_ method: String) -> [[String: Any]] {
        live.messages.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? [String: Any] }
    }

    private func deliver(_ link: CodexLink? = nil, _ choose: @escaping @Sendable (CodexServers.Look) -> CodexServers.Message? = {
        $0.isFree ? CodexServersTests.question : nil
    }) throws -> CodexServers.Delivery {
        try servers().deliver(to: link ?? titled(), until: .init(awakeFor: .seconds(10)), choose)
    }

    private func titled(_ start: String = start) throws -> CodexLink {
        var link = try link()
        link.titleStart = start
        return link
    }

    @Test func `a question starts in the conversation on the screen, and changes nothing else in it`() throws {
        #expect(try deliver { look in look == .init(conversation: first, isOver: true, isFree: true) ? Self.question : nil } == .delivered)
        #expect(live.started.map(\.text) == ["Qual filtro?"] && live.started.map(\.message) == [name] && live.waiting.isEmpty)
        #expect(live.started.first?.conversation == first)
        // Neither the model, nor what is allowed, nor the folder.
        #expect(asked("thread/queue/add").map { $0.keys.sorted() } == [["clientUserMessageId", "input", "threadId"]])
        #expect(!live.methods.contains { $0.hasPrefix("turn/") || $0 == "thread/resume" })
    }

    @Test func `with a turn going on, or something of the person in line, nothing goes`() throws {
        live.isWorking = true
        #expect(try deliver() == .nothing)
        live.isWorking = false
        live.leave("depois", in: first)
        #expect(try deliver() == .nothing)
        #expect(live.waiting.map(\.text) == ["depois"] && live.started.isEmpty && asked("thread/queue/add").isEmpty)
    }

    /// As without quota: it says so until the next turn starts.
    @Test func `after a turn that failed a question goes, unless something of the person is in line`() throws {
        live.rest = "systemError"
        #expect(try deliver { look in look == .init(conversation: first, isOver: true, isFree: true) ? Self.question : nil } == .delivered)
        #expect(live.started.map(\.text) == ["Qual filtro?"])
        live.isWorking = false
        live.leave("depois", in: first)
        let seen = Mutex<CodexServers.Look?>(nil)
        #expect(try deliver { look in
            seen.withLock { $0 = look }
            return look.isFree ? Self.question : nil
        } == .nothing)
        #expect(seen.withLock { $0 } == .init(conversation: first, isOver: true, isFree: false))
        #expect(live.waiting.map(\.text) == ["depois"] && live.started.count == 1)
    }

    @Test(arguments: ["active", "notLoaded", "somethingNew"])
    func `in any other state nothing goes, and no turn is over`(state: String) throws {
        live.rest = state
        let seen = Mutex<CodexServers.Look?>(nil)
        #expect(try deliver { look in
            seen.withLock { $0 = look }
            return look.isFree ? Self.question : nil
        } == .nothing)
        #expect(seen.withLock { $0 } == .init(conversation: first, isOver: false, isFree: false) && live.started.isEmpty)
    }

    /// The person was faster.
    @Test func `one that finds a turn already going on is taken back`() throws {
        live.onAsked = { [live] in if $0 == "thread/queue/add" { live.isWorking = true } }
        #expect(try deliver() == .returned)
        #expect(live.waiting.isEmpty && live.started.isEmpty)
    }

    @Test func `without a conversation to be sure of, nothing goes`() throws {
        #expect(try deliver(link()) == .unreachable)
        #expect(try deliver(titled("0198a4c2-9999-7000-8000-01234")) == .unreachable)
        live.conversations[twin] = .init()
        #expect(try deliver() == .unreachable)
        live.conversations[twin] = nil
        live.conversations[first]?.isEphemeral = true
        #expect(try deliver() == .unreachable)
        #expect(asked("thread/queue/add").isEmpty)
    }

    @Test(arguments: ["thread/queue/list", "thread/queue/add"])
    func `a Codex that knows no line refuses, and nothing stays there`(method: String) throws {
        live.unknownMethods = [method]
        #expect(try deliver() == .refused)
        #expect(live.waiting.isEmpty && live.started.isEmpty)
    }

    /// A connection that falls in the middle. By asking again there is no doubt, and nothing is sent twice.
    @Test func `a connection that falls does not send the question twice`() throws {
        live.untoldMethods = ["thread/queue/delete"]
        let count = Mutex(0)
        live.onAsked = { [live] method in
            guard method == "thread/queue/delete" else { return }
            if count.withLock({ $0 += 1; return $0 }) == 2 { live.untoldMethods = [] }
        }
        #expect(try deliver() == .delivered)
        #expect(live.started.count == 1 && asked("thread/queue/add").count == 1)
    }

    @Test func `one that is told to start and does is delivered, with nothing else to ask`() throws {
        live.startsByItself = false
        live.tellsWhatStarted = false
        #expect(try deliver() == .delivered)
        #expect(live.started.map(\.message) == [name] && asked("thread/queue/delete").isEmpty)
    }

    /// Not being in line is no proof of a turn.
    @Test func `one that left the line without a turn is lost, and is not sent again`() throws {
        live.startsByItself = false
        live.onAsked = { [live] in if $0 == "thread/queue/start" { live.discard() } }
        #expect(try deliver() == .lost)
        #expect(live.started.isEmpty && asked("thread/queue/add").count == 1)
    }

    @Test func `the answer that falls is found again in the turn with the id of the question`() throws {
        live.untoldMethods = ["thread/queue/add"]
        #expect(try deliver() == .delivered)
        #expect(live.started.count == 1 && asked("thread/queue/add").count == 1)
    }

    @Test func `one that nobody can tell about is lost, and is not sent again`() throws {
        live.untoldMethods = ["thread/queue/add"]
        live.tellsWhatStarted = false
        #expect(try deliver() == .lost)
        #expect(live.started.count == 1 && asked("thread/queue/add").count == 1)
    }
}

/// The service with a terminal where `nexo codex` opened a Codex. The processes are real, and what they say is not.
@Suite(.timeLimit(.minutes(1))) final class LinkedCodexInServiceTests {
    private let folder = TestFolder.new("codex")
    private let live: ScriptedServer
    private let factory = Factory()
    private let core: ServiceCore
    private let terminal = TerminalID()
    private let me = ProcessRecord.read(getpid())!.run
    private var sleeping: [ProcessRun] = []
    private let end = End()
    private let homes = Homes()

    /// The ones that someone asked about.
    private final class Homes: Sendable {
        let asked = Mutex<[ProcessRun]>([])
    }

    /// What there was when the service left.
    private final class End: Sendable {
        private let state = Mutex<(server: ProcessRun?, wasAlive: Bool?)>((nil, nil))
        func watch(_ server: ProcessRun) { state.withLock { $0.server = server } }
        func finish() { state.withLock { $0.wasAlive = $0.server?.isAlive } }
        var wasAlive: Bool? { state.withLock { $0.wasAlive } }
    }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = ScriptedServer(home: try #require(CodexHome.realFolder(folder.path))), factory = factory, end = end
        self.live = live
        live.conversations = [first: .init(), other: .init()]
        var servers = CodexServers(folder: folder)
        servers.connect = { _ in live.connect() }
        servers.folderOf = { [homes] run in
            homes.asked.withLock { $0.append(run) }
            return nil
        }
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .seconds(60),
            onFinish: { end.finish() }, power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { await inspector(nil).inspect($0, $1) }, codex: servers
        )
    }

    deinit {
        for run in sleeping {
            kill(run.pid, SIGKILL)
            waitpid(run.pid, nil, 0)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private func sleeper(_ script: String = "exec sleep 100") throws -> ProcessRun {
        let command = ["sh", "-c", script]
        var arguments = command.map { strdup($0) } + [nil], pid: pid_t = 0
        defer { arguments.forEach { free($0) } }
        let result = nexo_spawn_detached("/bin/sh", &arguments, nil, nil, 0, &pid)
        try #require(result == 0)
        let run = try #require(ProcessRecord.read(pid)?.run)
        sleeping.append(run)
        return run
    }

    private var shell: ProcessRun { ProcessRun(pid: factory.created[0].pid, seconds: 1, microseconds: 0) }

    /// This process is the Codex of the terminal, in front.
    private func open(keeper: ProcessRun, server: ProcessRun) async throws -> (name: String, NexoClient) {
        let (client, _) = try window(core)
        _ = try await client.request(.list, as: Session.self)
        _ = try await NexoServiceTests.open(client, terminal)
        factory.created[0].group = getpgid(getpid())
        let name = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: me)))
        try #require(await link(name, keeper: keeper, server: server))
        return (name, client)
    }

    private func link(_ name: String, keeper: ProcessRun, server: ProcessRun) async -> Bool {
        guard let program = CodexHome.Place.program("/bin/sleep") ?? CodexHome.realFolder("/bin/sleep").flatMap(CodexHome.Place.program)
        else { return false }
        return await core.linkCodex(name, keeper: keeper, server: server, program: program)
    }

    /// A title of before does not say that the screen connected to the server that is there now.
    @Test func `after each server is linked, only a title of the screen lets Nexo talk to it`() async throws {
        let keeper = try sleeper(), (name, client) = try await open(keeper: keeper, server: sleeper())
        defer { withExtendedLifetime(client) {} }
        func hasScreen() async -> Bool { await core.codex(named: name)?.hasScreen == true }
        #expect(await !hasScreen())
        factory.created[0].emit("\u{1B}]0;\(start)...\u{07}")
        #expect(await waitUntil { await hasScreen() })
        // The same server, said again.
        let server = try #require(await core.codex(named: name)?.server)
        #expect(await link(name, keeper: keeper, server: server))
        #expect(await hasScreen())

        kill(server.pid, SIGKILL)
        #expect(await waitUntil { await !hasScreen() })
        #expect(try await link(name, keeper: keeper, server: sleeper()))
        #expect(await !hasScreen() && live.count == 0)
        // The same conversation, written again by the new connection.
        factory.created[0].emit("\u{1B}]0;\(start)...\u{07}")
        #expect(await waitUntil { await hasScreen() })
    }

    @Test func `once a Codex is linked, the terminal is not of a version not checked anymore`() async throws {
        let (_, client) = try await open(keeper: sleeper(), server: sleeper())
        defer { withExtendedLifetime(client) {} }
        let old = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: sleeper())))
        await core.giveUpCodex(old)
        #expect(await core.codex(named: old)?.isUnchecked == true)
        let name = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: sleeper())))
        #expect(try await link(name, keeper: sleeper(), server: sleeper()))
        #expect(await core.codex(named: old)?.isUnchecked == false)
    }

    /// Only while it runs can the system tell, and it is always the same.
    @Test func `the service asks once where each Codex keeps its conversations, and of no other agent`() async throws {
        let (client, inbox) = try window(core)
        defer { withExtendedLifetime(client) {} }
        _ = try await client.request(.list, as: Session.self)
        _ = try await NexoServiceTests.open(client, terminal)
        let runs = try [sleeper(), sleeper(), sleeper()]
        for (agent, run) in zip([Agent.codex, .claudeCode, .codex], runs) {
            factory.created[0].putInFront(SeenAgent(agent: agent, run: run))
            for _ in 0..<5 {
                look()
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(await waitUntil { await inbox.states(terminal).last?.agent == agent })
        }
        #expect(await waitUntil { homes.asked.withLock { $0 } == [runs[0], runs[2]] })
    }

    @Test func `a Codex that is linked says nothing of one that was opened after it`() async throws {
        let keeper = try sleeper(), (name, client) = try await open(keeper: keeper, server: sleeper())
        defer { withExtendedLifetime(client) {} }
        let next = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: sleeper())))
        await core.giveUpCodex(next)
        let orders = await [core.codex(named: name)?.order, core.codex(named: next)?.order]
        #expect(orders == [1, 2])
        // Another server, in the place of the one that it had.
        #expect(try await link(name, keeper: keeper, server: sleeper()))
        #expect(await core.codex(named: next)?.isUnchecked == true)
    }

    /// The names of the files that a server leaves, without who made them.
    private func leaveFile(_ name: String) throws -> String {
        let path = try #require(CodexSocket(folder: folder, name: name)).path
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/nowhere")
        return path
    }

    private func isThere(_ path: String) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil }

    /// The look at the terminals that something in one of them brings.
    private func look() { factory.created[0].emit("x") }

    @Test func `a server that is still starting is of nobody, and is ended when who watches over it is killed`() async throws {
        let (client, _) = try window(core)
        defer { withExtendedLifetime(client) {} }
        _ = try await client.request(.list, as: Session.self)
        _ = try await NexoServiceTests.open(client, terminal)
        factory.created[0].group = getpgid(getpid())
        let name = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: me)))
        let keeper = try sleeper(), server = try sleeper(), file = try leaveFile(name)
        #expect(await core.startCodex(name, keeper: keeper, server: server))
        #expect(try await !core.startCodex(name, keeper: sleeper(), server: sleeper()))
        // It is not linked, and the title of the screen is of something else.
        factory.created[0].emit("\u{1B}]0;\(start)...\u{07}")
        try await Task.sleep(for: .milliseconds(300))
        let link = try #require(await core.codex(named: name))
        #expect(link.server == nil && link.keeper == nil && !link.hasScreen && link.titleStart == nil && link.conversations.isEmpty)
        #expect(await core.linkedCodexes().isEmpty)
        #expect(server.isAlive && isThere(file))

        kill(keeper.pid, SIGKILL)
        #expect(await waitUntil { !keeper.isAlive })
        // The answer of the check comes after that.
        #expect(await !self.link(name, keeper: keeper, server: server))
        #expect(await waitUntil { look(); return !server.isAlive && !isThere(file) })
        #expect(me.isAlive && live.count == 0)
    }

    /// Codex goes on with the next one whatever the service says of it.
    @Test func `the next server that was not linked is ended with its Codex when nobody else does it`() async throws {
        let keeper = try sleeper(), codex = try sleeper(), last = try sleeper(), next = try sleeper()
        let (_, client) = try await open(keeper: sleeper(), server: sleeper())
        defer { withExtendedLifetime(client) {} }
        let name = try #require(await core.openCodex(at: .init(terminal: terminal, shell: shell, run: codex)))
        #expect(await link(name, keeper: keeper, server: last))
        kill(last.pid, SIGKILL)
        #expect(await core.startCodex(name, keeper: keeper, server: next))
        #expect(await core.codex(named: name)?.server == last)
        kill(keeper.pid, SIGKILL)
        for _ in 0..<10 {
            look()
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(next.isAlive)
        kill(codex.pid, SIGKILL)
        #expect(await waitUntil { look(); return !next.isAlive })
    }

    @Test func `what a server leaves is taken away also when who watched over it is gone`() async throws {
        let keeper = try sleeper(), server = try sleeper(), (name, client) = try await open(keeper: keeper, server: server)
        defer { withExtendedLifetime(client) {} }
        let file = try leaveFile(name)
        kill(server.pid, SIGKILL)
        for _ in 0..<10 {
            look()
            try await Task.sleep(for: .milliseconds(30))
        }
        // Whoever watches over it is about to put another one there.
        #expect(isThere(file))
        kill(keeper.pid, SIGKILL)
        #expect(await waitUntil { look(); return !isThere(file) })
        #expect(await core.codex(named: name) != nil)
    }

    /// With who watched over it killed, there is nobody else. One that is watched is left to who does it.
    @Test(arguments: [false, true]) func `the service only leaves with the servers that nobody watches over ended`(isKept: Bool) async throws {
        let keeper = try sleeper(), server = try sleeper("trap '' TERM; while :; do sleep 0.05; done")
        let (_, client) = try await open(keeper: keeper, server: server)
        end.watch(server)
        if !isKept {
            kill(keeper.pid, SIGKILL)
            try #require(await waitUntil { !keeper.isAlive })
        }
        _ = try await client.request(.shutdownService, as: Done.self)
        try #require(await waitUntil { end.wasAlive != nil })
        #expect(end.wasAlive == isKept)
    }
}
