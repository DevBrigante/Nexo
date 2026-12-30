import Foundation

/// What the person sees of the fake Codex. Each line is something to do:
///
/// `new <id>` goes to another conversation, `say <text>` says something in it, `turn` leaves a command running, `rest` ends
/// the turn, `ask` calls the tool of Nexo that continues a conversation, `use <tool> <json>` calls another one, `title <id>` only
/// writes the title, and `exit <code>` leaves. Without a server it keeps the conversations by itself.
final class Interface {
    private let settings = Settings(arguments)
    private let address: String?
    private var wire: Wire?
    private var last = 0
    private var conversation: String?

    init() {
        address = arguments.firstIndex(of: "--remote").flatMap { arguments.dropFirst($0 + 1).first }
    }

    func run() -> Never {
        // As the bytes that came, which may not be text.
        let typed = (1..<Int(CommandLine.argc)).map { index in
            let argument = CommandLine.unsafeArgv[index]!
            return (0..<strlen(argument)).map { String(format: "%02x", UInt8(bitPattern: argument[$0])) }.joined()
        }
        Home.log("interface \(getpid()) \(address == nil ? "plain" : "linked") [\(typed.joined(separator: ","))]")
        if address != nil, !connect() { exit(7) }
        print(address == nil ? "=PLAIN=" : "=LINKED=")
        fflush(nil)
        while let line = readLine() {
            let words = line.split(separator: " ", maxSplits: 1).map(String.init), rest = words.count > 1 ? words[1] : ""
            switch words.first {
            case "new":
                conversation = rest
                let folder = FileManager.default.currentDirectoryPath
                if address == nil { Home.keep(rest, in: folder) } else { _ = call("fake/open", ["threadId": rest, "cwd": folder]) }
                writeTitle(rest)
            case "say":
                if address == nil { _ = Home.say(rest, in: conversation ?? "") } else {
                    _ = call("fake/say", ["threadId": conversation ?? "", "text": rest])
                }
            case "turn": _ = call("fake/turn")
            case "ask": print("=ANSWER= \(call("fake/ask")?["text"] as? String ?? "none")")
            case "rest": _ = call("fake/rest")
            case "use":
                let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
                let answer = call("fake/use", ["tool": parts.first ?? "", "arguments": parts.count > 1 ? parts[1] : "{}"])
                print("=ANSWER= \(answer?["text"] as? String ?? "none")")
            case "title": writeTitle(rest)
            case "exit": exit(Int32(rest) ?? 0)
            default: continue
            }
            print("=DONE= \(words[0])")
            fflush(nil)
        }
        exit(0)
    }

    /// Codex cuts it, and only writes it when it is asked to.
    private func writeTitle(_ id: String) {
        guard settings["tui.terminal_title"] == #"["thread-id"]"# else { return }
        print("\u{1B}]0;\(id.prefix(29))...\u{07}", terminator: "")
        fflush(nil)
    }

    // MARK: The server

    /// Another one takes the place of a server that crashes.
    private func connect() -> Bool {
        let path = String((address ?? "").dropFirst("unix://".count))
        for _ in 0..<500 {
            if let descriptor = openSocket(path, { Darwin.connect($0, $1, $2) }) {
                let wire = Wire(input: descriptor, output: descriptor)
                wire.give(Array("GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n".utf8))
                if wire.head() != nil {
                    self.wire = wire
                    return ask("initialize", ["clientInfo": ["name": "codex-tui", "version": "0.180.0"]]) != nil
                }
                close(descriptor)
            }
            usleep(20_000)
        }
        return false
    }

    private func call(_ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        if let answer = ask(method, params) { return answer }
        guard address != nil, connect() else { return nil }
        if let conversation { _ = ask("fake/open", ["threadId": conversation, "cwd": FileManager.default.currentDirectoryPath]) }
        return ask(method, params)
    }

    private func ask(_ method: String, _ params: [String: Any]) -> [String: Any]? {
        guard let wire else { return nil }
        last += 1
        guard wire.say(bytes(["id": last, "method": method, "params": params]), isMasked: true) else { return nil }
        while let message = wire.message(isMasked: false).flatMap(object) {
            if message["id"] as? Int == last { return message["result"] as? [String: Any] ?? [:] }
        }
        return nil
    }
}
