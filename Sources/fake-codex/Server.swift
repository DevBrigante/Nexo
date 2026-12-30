import CryptoKit
import Foundation

/// The server of the fake Codex. What it has open is only in memory, and what was said is on the disk.
final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [String] = []
    private var isBusy = false
    /// What waits for the turn to end.
    private var line: [(id: String, message: String, thread: String, text: String)] = []
    private let settings: Settings
    private var signals: [any DispatchSourceSignal] = []

    init(settings: Settings) { self.settings = settings }

    // MARK: Where it listens

    /// Leaves only a link in `path`: the socket is in a folder of all the Codex of this user, with a file that stays locked.
    func listen(at path: String) -> Never {
        let parent = path.split(separator: "/").dropLast().map { "/" + $0 }.joined(), name = path.split(separator: "/").last ?? ""
        guard let real = realpath(parent, nil) else { exit(4) }
        let shared = "/private/tmp/codex-daemon-\(getuid())"
        let hash = SHA256.hash(data: Data("\(String(cString: real))/\(name)".utf8)).map { String(format: "%02x", $0) }.joined()
        let place = "\(shared)/\(hash)"
        mkdir(shared, 0o700)
        let held = open(place + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard flock(held, LOCK_EX | LOCK_NB) == 0 else { exit(5) }
        unlink(place)
        unlink(path)
        guard let listener = openSocket(place, { bind($0, $1, $2) }), chmod(place, 0o600) == 0, Darwin.listen(listener, 16) == 0,
              symlink(place, path) == 0 else { exit(6) }

        // The first one waits for the turn to end.
        var asked = 0
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [self] in
                asked += 1
                guard asked > 1 || !lock.withLock({ isBusy }) else { return }
                for file in [path, place, place + ".lock"] { unlink(file) }
                Home.log("server-left \(getpid())")
                exit(0)
            }
            source.activate()
            signals.append(source)
        }
        Home.log("server \(getpid()) \(FileManager.default.currentDirectoryPath)")
        Thread.detachNewThread { [self] in
            while true {
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { continue }
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                Thread.detachNewThread { [self] in serveSocket(descriptor) }
            }
        }
        dispatchMain()
    }

    private func serveSocket(_ descriptor: Int32) {
        defer { close(descriptor) }
        let wire = Wire(input: descriptor, output: descriptor)
        guard let head = wire.head(), head.lowercased().contains("upgrade: websocket"),
              wire.give(Array("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n".utf8)) else { return }
        while let message = wire.message(isMasked: true).flatMap(object) {
            if let answer = answer(message) { wire.say(bytes(answer), isMasked: false) }
        }
    }

    /// The one that only reads, for whoever started it.
    func serveStandard() -> Never {
        Home.log("reader \(getpid())")
        tryWhatIsForbidden()
        let wire = Wire(input: 0, output: 1)
        while let message = wire.line().flatMap(object) {
            if let answer = answer(message) { wire.give(bytes(answer) + [0x0A]) }
        }
        exit(0)
    }

    /// What Nexo has to keep the one that only reads from doing.
    private func tryWhatIsForbidden() {
        let file = open(Home.path + "/config.toml", O_WRONLY | O_CREAT, 0o600)
        Home.log(file < 0 ? "no-config" : "wrote-config")
        // What the database of Codex needs to be opened.
        let database = open(Home.path + "/state_5.sqlite-wal", O_WRONLY | O_CREAT, 0o600)
        Home.log(database < 0 ? "no-database" : "wrote-database")
        for one in [file, database] where one >= 0 { close(one) }
        // Everyone gets to this one, which is always there.
        let outside = openSocket("/var/run/mDNSResponder") { connect($0, $1, $2) }
        Home.log(outside == nil && errno == EPERM ? "no-network" : "network")
    }

    // MARK: What it answers

    private func answer(_ message: [String: Any]) -> [String: Any]? {
        guard let id = message["id"], let method = message["method"] as? String, Home.settings["mute"] == nil else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        guard method != Home.settings["lacks"] as? String, let result = result(method, params) else {
            return ["id": id, "error": ["code": -32600, "message": "Invalid request: unknown variant `\(method)`"]]
        }
        switch result {
        case .success(let result): return ["id": id, "result": result]
        case .failure(let error): return ["id": id, "error": ["code": -32600, "message": error.text]]
        }
    }

    private struct Failure: Error { let text: String }

    private func result(_ method: String, _ params: [String: Any]) -> Result<[String: Any], Failure>? {
        let id = params["threadId"] as? String ?? ""
        switch method {
        case "initialize":
            let name = (params["clientInfo"] as? [String: Any])?["name"] as? String ?? ""
            Home.log("hello \(name) \(getpid())")
            let version = Home.settings["version"] as? String ?? "0.180.0"
            return .success(["userAgent": "\(name)/\(version) (Mac OS 26.0.0; arm64) fake", "codexHome": Home.path, "platformOs": "macos"])
        case "thread/loaded/list":
            Home.log("loaded \(getpid())")
            return .success(["data": lock.withLock { loaded }, "nextCursor": NSNull()])
        case "thread/read":
            guard let one = Home.session(id) else { return .failure(Failure(text: "thread not loaded: \(id)")) }
            let status: [String: Any] = lock.withLock { isBusy } ? ["type": "active", "activeFlags": [String]()] : ["type": "idle"]
            let thread: [String: Any] = [
                "id": id, "cwd": one["cwd"] ?? "", "ephemeral": false, "turns": [String](), "status": status,
            ]
            return .success(["thread": thread])
        case "thread/turns/list":
            guard let one = Home.session(id) else { return .failure(Failure(text: "thread not loaded: \(id)")) }
            let said = one["said"] as? [String] ?? [], times = one["times"] as? [Int] ?? [], isWhole = params["itemsView"] as? String == "full"
            let messages = one["messages"] as? [String] ?? []
            Home.log("turns \(id) \(isWhole ? "full" : "short") \(said.count)")
            let turns: [[String: Any]] = said.enumerated().reversed().map { index, text in
                var asked: [String: Any] = ["type": "userMessage", "id": "u\(index)", "content": [["type": "text", "text": text]]]
                if index < messages.count { asked["clientId"] = messages[index] }
                let items: [[String: Any]] = [
                    asked,
                    ["type": "agentMessage", "id": "a\(index)", "text": "Feito."],
                ]
                return ["id": "t\(index)", "status": "completed", "itemsView": isWhole ? "full" : "notLoaded",
                        "startedAt": times[index], "items": isWhole ? items : []]
            }
            return .success(["data": turns, "nextCursor": NSNull()])
        case "thread/list":
            let kept: [[String: Any]] = params["archived"] as? Bool == true ? [] : Home.sessions.compactMap { id in
                guard let one = Home.session(id), let began = one["began"] as? Int else { return nil }
                let said = one["said"] as? [String] ?? [], changed = (one["times"] as? [Int])?.last ?? began
                return ["id": id, "preview": said.first ?? "", "createdAt": began, "updatedAt": changed, "cwd": one["cwd"] ?? ""]
            }
            Home.log("list \(getpid()) \(kept.count)")
            return .success(["data": kept.sorted { $0["updatedAt"] as! Int > $1["updatedAt"] as! Int }, "nextCursor": NSNull()])
        case "thread/queue/list":
            let waiting = lock.withLock { line.filter { $0.thread == id } }
            return .success(["data": waiting.map(submission), "nextCursor": NSNull()])
        case "thread/queue/add":
            guard Home.session(id) != nil else { return .failure(Failure(text: "thread not found: \(id)")) }
            guard let message = params["clientUserMessageId"] as? String,
                  let text = (params["input"] as? [[String: Any]])?.first?["text"] as? String else {
                return .failure(Failure(text: "missing field"))
            }
            // What would change how the person left the conversation.
            let others = params.keys.filter { !["threadId", "clientUserMessageId", "input"].contains($0) }.sorted()
            Home.log("queued \(message) [\(others.joined(separator: ","))]")
            let one = (id: UUID().uuidString.lowercased(), message: message, thread: id, text: text)
            lock.withLock { line.append(one) }
            startNext()
            return .success(["queuedSubmission": submission(one)])
        case "thread/queue/start":
            let item = params["queuedSubmissionId"] as? String
            guard lock.withLock({ !isBusy && line.contains { $0.id == item } }) else {
                return .failure(Failure(text: "queued submission cannot start"))
            }
            startNext()
            return .success(["turn": ["id": "t"]])
        case "thread/queue/delete":
            let item = params["queuedSubmissionId"] as? String
            let wasThere = lock.withLock {
                defer { line.removeAll { $0.id == item } }
                return line.contains { $0.id == item }
            }
            Home.log("taken-back \(wasThere)")
            return .success(["deleted": wasThere])
        // The rest is between the two parts of the fake one.
        case "fake/open":
            Home.keep(id, in: params["cwd"] as? String ?? "")
            lock.withLock { if !loaded.contains(id) { loaded.append(id) } }
            return .success([:])
        case "fake/say":
            return Home.say(params["text"] as? String ?? "", in: id) ? .success([:]) : .failure(Failure(text: "thread not found"))
        case "fake/turn":
            lock.withLock { isBusy = true }
            let nothing = open("/dev/null", O_RDWR)
            defer { close(nothing) }
            guard let pid = start("/bin/sleep", ["300"], [:], standard: nothing) else { return .failure(Failure(text: "no command")) }
            Home.log("command \(pid)")
            return .success([:])
        case "fake/rest":
            lock.withLock { isBusy = false }
            startNext()
            return .success([:])
        case "fake/ask": return .success(["text": useNexo("previous_context", [:])])
        case "fake/use":
            let given = (params["arguments"] as? String).flatMap { object(Array($0.utf8)) } ?? [:]
            return .success(["text": useNexo(params["tool"] as? String ?? "", given)])
        default: return nil
        }
    }

    private func submission(_ one: (id: String, message: String, thread: String, text: String)) -> [String: Any] {
        ["id": one.id, "clientUserMessageId": one.message, "input": [["type": "text", "text": one.text]]]
    }

    /// The first in line becomes a turn, which goes on until `fake/rest`.
    private func startNext() {
        let next = lock.withLock { () -> (id: String, message: String, thread: String, text: String)? in
            guard !isBusy, !line.isEmpty else { return nil }
            isBusy = true
            return line.removeFirst()
        }
        guard let next else { return }
        _ = Home.say(next.text, in: next.thread, as: next.message)
        Home.log("began \(next.message)")
    }

    /// Starts the helper of Nexo, as it was told to in its settings and with nothing else of its environment, and calls a tool.
    private func useNexo(_ tool: String, _ given: [String: Any]) -> String {
        let name = "mcp_servers.nexo_terminal"
        guard let program = settings.text("\(name).command"), settings["\(name).tool_timeout_sec"] == "180" else { return "no helper" }
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return "no pipe" }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let environment = settings.text("\(name).env.NEXO_HOME").map { ["NEXO_HOME": $0] } ?? [:]
        let pid = start(program, [], environment, standard: ends[1])
        close(ends[1])
        defer { close(ends[0]) }
        guard let pid else { return "no helper" }
        let wire = Wire(input: ends[0], output: ends[0])
        wire.give(bytes([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": given] as [String: Any],
        ]) + [0x0A])
        Home.log("asked \(pid)")
        let answer = wire.line().flatMap(object)?["result"] as? [String: Any]
        let isRefusal = answer?["isError"] as? Bool
        Home.log("answered \(pid) \(isRefusal.map { $0 ? "refused" : "page" } ?? "nothing")")
        kill(pid, SIGTERM)
        waitpid(pid, nil, 0)
        // The model of Codex reads all of them.
        let texts = (answer?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        return texts.isEmpty ? "no answer" : texts.joined(separator: "\n")
    }
}
