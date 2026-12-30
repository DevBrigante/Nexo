import Foundation

/// A conversation with the server of a Codex, about what it has. It only asks: what the server asks of whoever is connected, as a
/// permission, is of the person, and gets no answer from here.
///
/// Used by one thread, which it blocks until the deadline at most. After something goes wrong it is of no more use.
final class CodexConnection {
    enum Failure: Error, Equatable {
        case lost, late, invalid
        /// The answer has more than the limit.
        case tooLarge
        /// The server answered with an error.
        case refused(Refusal)
    }

    enum Refusal: Equatable {
        /// It does not know what was asked.
        case unknown
        /// Nothing was said yet in that conversation, and so it is written nowhere.
        case notWritten
        /// It neither has it open nor finds it written.
        case missing
        /// Nothing can be told from this one.
        case other

        /// By what Codex says. There is one code for all of these.
        init(code: Int?, _ text: String) {
            if code == -32601 || text.contains("unknown variant") {
                self = .unknown
            } else if code == -32600, text.contains("is not materialized yet") {
                self = .notWritten
            } else if code == -32600, text.hasPrefix("thread not loaded: ") || text.hasPrefix("no rollout found for thread id ") {
                self = .missing
            } else {
                self = .other
            }
        }
    }

    enum Way {
        /// A WebSocket, as in the socket of the server.
        case webSocket
        /// One message in each line, as in its standard input and output.
        case lines
    }

    struct Server: Equatable {
        let home: String
        let version: (major: Int, minor: Int)?

        static func == (a: Server, b: Server) -> Bool {
            a.home == b.home && a.version?.major == b.version?.major && a.version?.minor == b.version?.minor
        }

        /// From this one on, the server has what is asked here. There is one every week, so what it answers counts more.
        var isChecked: Bool { version.map { $0.major == 0 && $0.minor >= 180 } ?? false }
    }

    private static let smallAnswer = 1 << 20

    let descriptor: Int32
    private let way: Way
    private let deadline: GitCommand.Deadline
    private let stop: GitCommand.Stop
    /// What came, and up to where it was already used.
    private var bytes: [UInt8] = []
    private var used = 0
    private var last = 0

    /// Takes ownership of the descriptor.
    init(_ descriptor: Int32, _ way: Way, until deadline: GitCommand.Deadline, stop: GitCommand.Stop) throws(Failure) {
        self.descriptor = descriptor
        self.way = way
        self.deadline = deadline
        self.stop = stop
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        if way == .webSocket { try shakeHands() }
    }

    deinit { close(descriptor) }

    // MARK: What is asked

    /// The first thing that is said. Nothing else is answered before it. To the server of the person, only after the screen said its
    /// own: see `CodexLink.hasScreen`.
    func hello() throws(Failure) -> Server {
        let answer = try call("initialize", [
            "clientInfo": ["name": "nexo", "title": "Nexo", "version": "1"], "capabilities": ["experimentalApi": true],
        ])
        guard let home = answer["codexHome"] as? String, let agent = answer["userAgent"] as? String else { throw .invalid }
        try send(["method": "initialized"])
        return Server(home: home, version: Self.version(in: agent))
    }

    /// Of `nexo/0.180.0 (Mac OS 26.0; arm64) …`.
    static func version(in agent: String) -> (major: Int, minor: Int)? {
        guard let start = agent.firstIndex(of: "/") else { return nil }
        let numbers = agent[agent.index(after: start)...].prefix { $0 != " " }.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count >= 3, let major = Int(numbers[0]), let minor = Int(numbers[1]), major >= 0, minor >= 0 else { return nil }
        return (major, minor)
    }

    /// Whether it has everything that Nexo asks for, by asking about a conversation that does not exist.
    func hasWhatIsNeeded() throws(Failure) -> Bool {
        _ = try loaded()
        let nobody = UUID().uuidString.lowercased()
        let asked = [
            ("thread/list", Self.changed(isArchived: false)), ("thread/read", ["threadId": nobody]),
            ("thread/turns/list", Self.turns(of: nobody, limit: 1)),
        ]
        for (method, params) in asked {
            do throws(Failure) {
                _ = try call(method, params)
            } catch .refused(let reason) {
                if reason == .unknown { return false }
            }
        }
        return true
    }

    /// The conversations that are open in it.
    func loaded() throws(Failure) -> [String] {
        var found: [String] = [], cursor: String?
        for _ in 0..<20 {
            let page = try call("thread/loaded/list", cursor.map { ["cursor": $0] } ?? [:])
            guard let ids = page["data"] as? [String] else { throw .invalid }
            found += ids
            cursor = page["nextCursor"] as? String
            if cursor == nil { return found }
        }
        throw .tooLarge
    }

    /// Which one it is, and nothing of what was said in it. Fails with the one of another conversation.
    func about(_ id: String) throws(Failure) -> (folder: String, isEphemeral: Bool) {
        let answer = try call("thread/read", ["threadId": id])
        guard let thread = answer["thread"] as? [String: Any], thread["id"] as? String == id,
              let folder = thread["cwd"] as? String, let isEphemeral = thread["ephemeral"] as? Bool
        else { throw .invalid }
        return (folder, isEphemeral)
    }

    // MARK: Questions of other agents

    /// Whether no turn goes on there, and whether the agent also waits for nothing: neither a permission, nor what the person left in line
    /// for it. After a turn that failed, as without quota, it stays in `systemError` until the next one, which starts all the same.
    func rest(of id: String) throws(Failure) -> (isOver: Bool, isFree: Bool) {
        let answer = try call("thread/read", ["threadId": id])
        guard let thread = answer["thread"] as? [String: Any], thread["id"] as? String == id,
              let status = (thread["status"] as? [String: Any])?["type"] as? String else { throw .invalid }
        guard status == "idle" || status == "systemError" else { return (false, false) }
        return (true, try queued(in: id).isEmpty)
    }

    /// What waits in line there, by its own id and by the one that whoever sent it gave.
    func queued(in id: String) throws(Failure) -> [(item: String, message: String)] {
        guard let all = try call("thread/queue/list", ["threadId": id], limit: CodexServers.largestPage)["data"] as? [[String: Any]] else {
            throw .invalid
        }
        return try all.map { one throws(Failure) in
            guard let item = one["id"] as? String, let message = one["clientUserMessageId"] as? String else { throw .invalid }
            return (item, message)
        }
    }

    /// Puts this at the end of the line, where it only starts with nothing else going on. Nothing is said of the model, of what is
    /// allowed or of the folder, and so they stay as the person left them. A turn asked for directly could get into the middle of
    /// another one.
    func enqueue(_ text: String, as message: String, in id: String) throws(Failure) -> String {
        let answer = try call("thread/queue/add", [
            "threadId": id, "clientUserMessageId": message, "input": [["type": "text", "text": text, "text_elements": [Any]()] as [String: Any]],
        ])
        guard let item = (answer["queuedSubmission"] as? [String: Any])?["id"] as? String else { throw .invalid }
        return item
    }

    /// Fails with a turn going on, and also when this one already started by itself.
    func startQueued(_ item: String, in id: String) throws(Failure) {
        _ = try call("thread/queue/start", ["threadId": id, "queuedSubmissionId": item])
    }

    /// True when it was still in line, and now is nowhere. False when it already started.
    func takeBack(_ item: String, in id: String) throws(Failure) -> Bool {
        guard let wasThere = try call("thread/queue/delete", ["threadId": id, "queuedSubmissionId": item])["deleted"] as? Bool else {
            throw .invalid
        }
        return wasThere
    }

    /// Whether one of the last turns has the message that was sent with this id. Nothing else of them is looked at.
    func hasTurn(with message: String, in id: String) throws(Failure) -> Bool {
        // It is almost always in the very last one, and the ones before may be large.
        for limit in [1, 5] {
            let page = try call("thread/turns/list", Self.turns(of: id, limit: limit), limit: CodexServers.largestPage)
            guard let turns = page["data"] as? [[String: Any]] else { throw .invalid }
            let items = turns.flatMap { $0["items"] as? [[String: Any]] ?? [] }
            if items.contains(where: { $0["type"] as? String == "userMessage" && $0["clientId"] as? String == message }) { return true }
        }
        return false
    }

    /// Whether something was said in it, without asking for what.
    func hasStarted(_ id: String) throws(Failure) -> Bool {
        do throws(Failure) {
            var params = Self.turns(of: id, limit: 1)
            params["itemsView"] = "notLoaded"
            return try (call("thread/turns/list", params)["data"] as? [Any])?.isEmpty == false
        } catch .refused(.notWritten) {
            return false
        } catch .refused {
            // There may be something, and whoever reads it hears what is wrong.
            return true
        }
    }

    /// The conversations that changed from this second on, and since when each one is there. The server also says how each one
    /// starts, and that goes nowhere.
    func changed(since: Int64) throws(Failure) -> [(id: String, began: Int64)] {
        var found: [(String, Int64)] = []
        for isArchived in [false, true] {
            var params = Self.changed(isArchived: isArchived), isOver = false
            for _ in 0..<20 where !isOver {
                let page = try call("thread/list", params, limit: CodexServers.largestPage)
                guard let threads = page["data"] as? [[String: Any]] else { throw .invalid }
                for thread in threads {
                    guard let id = thread["id"] as? String, let began = (thread["createdAt"] as? NSNumber)?.int64Value,
                          let changed = (thread["updatedAt"] as? NSNumber)?.int64Value else { throw .invalid }
                    // From here on, all of them are older.
                    guard changed >= since else {
                        isOver = true
                        break
                    }
                    found.append((id, began))
                }
                params["cursor"] = page["nextCursor"] as? String
                if params["cursor"] == nil { isOver = true }
            }
            guard isOver else { throw .tooLarge }
        }
        return found
    }

    /// Of any provider, and of all that a person opens. What one agent asks of another is also in the conversation of the first.
    private static func changed(isArchived: Bool) -> [String: Any] {
        [
            "archived": isArchived, "sortKey": "updated_at", "sortDirection": "desc", "limit": 50, "modelProviders": [String](),
            "sourceKinds": ["cli", "vscode", "exec", "appServer", "unknown"],
        ]
    }

    /// Whether something was asked in this one in these seconds, without looking at what. `nil` when it does not say of all of them
    /// when they were. They come in the order they were written, and the clock may have been set in between: all of them are seen.
    func hasWork(in id: String, _ time: ClosedRange<Int64>) throws(Failure) -> Bool? {
        var params = Self.turns(of: id, limit: 100), isSure = true
        params["itemsView"] = "notLoaded"
        while true {
            let page = try call("thread/turns/list", params)
            guard let turns = page["data"] as? [[String: Any]] else { throw .invalid }
            for turn in turns {
                guard let start = (turn["startedAt"] as? NSNumber)?.int64Value else {
                    isSure = false
                    continue
                }
                if time.contains(start) { return true }
            }
            guard let cursor = page["nextCursor"] as? String else { return isSure ? false : nil }
            params["cursor"] = cursor
        }
    }

    struct Part {
        let page: Data
        let isLast: Bool
        /// Whether there is one turn in it, and whether one was left out.
        let hasTurns: Bool, leftOut: Bool
    }

    /// A part of the conversation, from the newest, as the server gives it, without the turns that began after `end`. One that does
    /// not say when it began is of before only when it was written before one that is: `isBefore` is for the parts that came first.
    func turns(
        of id: String, after cursor: String?, limit: Int, bytes: Int, until end: Int64? = nil, isBefore: Bool = false
    ) throws(Failure) -> Part {
        var params = Self.turns(of: id, limit: limit)
        params["cursor"] = cursor
        var page = try call("thread/turns/list", params, limit: bytes)
        guard var turns = page["data"] as? [Any] else { throw .invalid }
        let count = turns.count
        if let end {
            var kept: [Any] = []
            for turn in turns {
                if let start = ((turn as? [String: Any])?["startedAt"] as? NSNumber)?.int64Value {
                    if start > end { continue }
                } else if kept.isEmpty, !isBefore {
                    throw .invalid
                }
                kept.append(turn)
            }
            turns = kept
            page["data"] = kept
        }
        // Codex does not escape them either, and a page that fit has to fit again for whoever reads it.
        guard let data = try? JSONSerialization.data(withJSONObject: page, options: .withoutEscapingSlashes) else { throw .invalid }
        guard data.count <= bytes else { throw .tooLarge }
        return Part(
            page: data, isLast: page["nextCursor"] as? String == nil, hasTurns: !turns.isEmpty, leftOut: turns.count < count
        )
    }

    private static func turns(of id: String, limit: Int) -> [String: Any] {
        ["threadId": id, "sortDirection": "desc", "itemsView": "full", "limit": limit]
    }

    // MARK: Messages

    private func call(_ method: String, _ params: [String: Any], limit: Int = smallAnswer) throws(Failure) -> [String: Any] {
        last += 1
        try send(["id": last, "method": method, "params": params])
        var left = limit
        while true {
            let message = try receive(limit: left)
            left -= message.count
            guard !isOver else { throw .late }
            guard let answer = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else { throw .invalid }
            // What it tells everyone, and what it asks of the person.
            guard answer["method"] == nil, answer["id"] as? Int == last else { continue }
            if let result = answer["result"] as? [String: Any] { return result }
            guard let error = answer["error"] as? [String: Any] else { throw .invalid }
            throw .refused(Refusal(code: error["code"] as? Int, error["message"] as? String ?? ""))
        }
    }

    private func send(_ message: [String: Any]) throws(Failure) {
        guard let body = try? JSONSerialization.data(withJSONObject: message) else { throw .invalid }
        switch way {
        case .lines: try write(Array(body) + [0x0A])
        case .webSocket: try sendFrame(0x1, Array(body))
        }
    }

    private func receive(limit: Int) throws(Failure) -> Data {
        switch way {
        case .lines: Data(try readLine(limit: limit))
        case .webSocket: Data(try readMessage(limit: limit))
        }
    }

    private func readLine(limit: Int) throws(Failure) -> [UInt8] {
        var looked = used
        while true {
            // Millions of bytes, in a build for tests too.
            let end: Int? = bytes.withUnsafeBytes { all in
                guard let start = all.baseAddress, all.count > looked else { return nil }
                return memchr(start + looked, 0x0A, all.count - looked).map { start.distance(to: $0) }
            }
            if let end {
                guard end - used <= limit else { throw .tooLarge }
                defer { used = end + 1 }
                return Array(bytes[used..<end])
            }
            guard bytes.count - used <= limit else { throw .tooLarge }
            let seen = bytes.count - used
            try readMore()
            looked = used + seen
        }
    }

    // MARK: WebSocket

    private func shakeHands() throws(Failure) {
        let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        let request = """
            GET / HTTP/1.1\r
            Host: localhost\r
            Upgrade: websocket\r
            Connection: Upgrade\r
            Sec-WebSocket-Key: \(key)\r
            Sec-WebSocket-Version: 13\r
            \r

            """
        try write(Array(request.utf8))
        while true {
            let answer = bytes[used...]
            if let end = answer.firstRange(of: Array("\r\n\r\n".utf8)) {
                guard !isOver else { throw .late }
                guard answer.starts(with: Array("HTTP/1.1 101 ".utf8)) else { throw .invalid }
                used = end.upperBound
                return
            }
            guard answer.count <= 8 << 10 else { throw .invalid }
            try readMore()
        }
    }

    private func sendFrame(_ kind: UInt8, _ body: [UInt8]) throws(Failure) {
        // The last bit of the second byte says that what comes is masked.
        var frame: [UInt8] = [0x80 | kind]
        let sizeBytes: Int
        switch body.count {
        case ..<126:
            frame.append(0x80 + UInt8(body.count))
            sizeBytes = 0
        case ..<(1 << 16):
            frame.append(0x80 + 126)
            sizeBytes = 2
        default:
            frame.append(0x80 + 127)
            sizeBytes = 8
        }
        for index in (0..<sizeBytes).reversed() { frame.append(UInt8(truncatingIfNeeded: body.count >> (8 * index))) }
        let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        frame += mask
        for (index, byte) in body.enumerated() { frame.append(byte ^ mask[index % 4]) }
        try write(frame)
    }

    /// One whole message, which may come in many frames.
    private func readMessage(limit: Int) throws(Failure) -> [UInt8] {
        var message: [UInt8] = [], hasStarted = false
        while true {
            let head = try take(2)
            let kind = head[0] & 0x0F, isLast = head[0] & 0x80 != 0
            var count = Int(head[1] & 0x7F)
            // The server never hides what it sends, and has nothing else to say in the other bits.
            guard head[1] & 0x80 == 0, head[0] & 0x70 == 0 else { throw .invalid }
            if count == 126 {
                count = try take(2).reduce(0) { $0 << 8 | Int($1) }
            } else if count == 127 {
                let size = try take(8)
                guard size[0] < 0x80 else { throw .invalid }
                count = size.reduce(0) { $0 << 8 | Int($1) }
            }
            guard count <= limit - message.count else { throw .tooLarge }
            let body = try take(count)
            switch kind {
            case 0x0 where hasStarted, 0x1 where !hasStarted, 0x2 where !hasStarted:
                hasStarted = true
                message += body
                if isLast { return message }
            case 0x8: throw .lost
            case 0x9: try sendFrame(0xA, body)
            case 0xA: break
            default: throw .invalid
            }
        }
    }

    // MARK: Bytes

    private func take(_ count: Int) throws(Failure) -> [UInt8] {
        while bytes.count - used < count { try readMore() }
        defer { used += count }
        return Array(bytes[used..<(used + count)])
    }

    private func readMore() throws(Failure) {
        if used > 0 {
            bytes.removeFirst(used)
            used = 0
        }
        while true {
            let (count, reason) = withUnsafeTemporaryAllocation(byteCount: 256 << 10, alignment: 1) { buffer in
                let count = read(descriptor, buffer.baseAddress!, buffer.count), reason = errno
                if count > 0 { bytes.append(contentsOf: buffer[..<count]) }
                return (count, reason)
            }
            if count > 0 { return }
            guard count < 0, reason == EAGAIN || reason == EINTR else { throw .lost }
            try wait(for: POLLIN)
        }
    }

    private func write(_ message: [UInt8]) throws(Failure) {
        var rest = message[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            if count > 0 {
                rest = rest.dropFirst(count)
                continue
            }
            guard count < 0, errno == EAGAIN || errno == EINTR else { throw .lost }
            try wait(for: POLLOUT)
        }
    }

    /// What comes from here on is not an answer anymore, also when it is already there to be read.
    private var isOver: Bool { deadline.remaining() <= 0 || stop.isAsked }

    /// In small steps: whoever asked may give up.
    private func wait(for event: Int32) throws(Failure) {
        let left = deadline.remaining()
        guard !isOver else { throw .late }
        var wait = pollfd(fd: descriptor, events: Int16(event), revents: 0)
        _ = poll(&wait, 1, Int32(max(min(left * 1000, 100), 0).rounded(.up)))
    }
}
