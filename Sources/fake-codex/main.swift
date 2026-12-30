import Foundation
import MachO

// Stands for Codex in the tests, with its server, and never goes into the app. It says the same things in the same socket, as
// Codex 0.180 does, and keeps everything in `CODEX_HOME`, which the test makes:
//
// - `sessions/<id>.json`: the folder of a conversation, since when it is there, what was said in it and when.
// - `tmp/log`: a line for everything that the test needs to know of. It is where even the server that only reads can write.
//
// How it behaves is of the program, whatever its folder, in the `fake.json` beside it: `version`, and `lacks`, a method that the
// server does not know. With `mute` it never answers.
//
// The interface does what it reads, one line at a time: see `Interface`.

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--version"] {
    print("codex-cli \(Home.settings["version"] as? String ?? "0.180.0")")
    exit(0)
}
signal(SIGPIPE, SIG_IGN)
if arguments.contains("app-server") {
    let server = Server(settings: Settings(arguments))
    if let index = arguments.firstIndex(of: "--listen"), index + 1 < arguments.count {
        server.listen(at: String(arguments[index + 1].dropFirst("unix://".count)))
    } else {
        server.serveStandard()
    }
}
Interface().run()

/// The folder of this Codex.
enum Home {
    static let path: String = {
        let asked = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
        guard let real = realpath(asked, nil) else { exit(3) }
        defer { free(real) }
        return String(cString: real)
    }()

    static var settings: [String: Any] {
        var program = [CChar](repeating: 0, count: Int(PATH_MAX)), size = UInt32(PATH_MAX)
        guard _NSGetExecutablePath(&program, &size) == 0, let real = realpath(program, nil) else { return [:] }
        defer { free(real) }
        return read(URL(filePath: String(cString: real)).deletingLastPathComponent().appending(path: "fake.json").path) ?? [:]
    }

    static func session(_ id: String) -> [String: Any]? { read("\(path)/sessions/\(id).json") }

    static var sessions: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path + "/sessions")) ?? []).filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
    }

    private static var now: Int { Int(Date().timeIntervalSince1970) }

    static func keep(_ id: String, in folder: String) {
        guard session(id) == nil else { return }
        write(["cwd": folder, "began": now, "said": [String](), "times": [Int](), "messages": [String]()], "sessions/\(id).json")
    }

    /// `message` is the id that whoever sent it gave. The screen gives one of its own to each.
    static func say(_ text: String, in id: String, as message: String = UUID().uuidString.lowercased()) -> Bool {
        guard var one = session(id) else { return false }
        one["said"] = (one["said"] as? [String] ?? []) + [text]
        one["times"] = (one["times"] as? [Int] ?? []) + [now]
        one["messages"] = (one["messages"] as? [String] ?? []) + [message]
        write(one, "sessions/\(id).json")
        return true
    }

    private static func read(_ file: String) -> [String: Any]? {
        FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    }

    static func write(_ object: [String: Any], _ name: String) {
        try? JSONSerialization.data(withJSONObject: object).write(to: URL(filePath: "\(path)/\(name)"), options: .atomic)
    }

    static func log(_ text: String) {
        let file = open("\(path)/tmp/log", O_WRONLY | O_APPEND | O_CREAT, 0o600), line = Array("\(text)\n".utf8)
        guard file >= 0 else { return }
        _ = Darwin.write(file, line, line.count)
        close(file)
    }
}

/// What came with `-c`. As in Codex, a part of it is TOML.
struct Settings {
    private var values: [String: String] = [:]

    init(_ arguments: [String]) {
        for (index, argument) in arguments.enumerated().dropLast() where argument == "-c" || argument == "--config" {
            let parts = arguments[index + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
    }

    /// A JSON text is also one in TOML, for what the tests write.
    func text(_ name: String) -> String? {
        values[name].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) } as? String
    }

    subscript(name: String) -> String? { values[name] }
}

/// The bytes of a connection. Any failure ends it.
struct Wire {
    let input: Int32
    let output: Int32

    func take(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count), done = 0
        while done < count {
            let got = bytes.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress! + done, count - done) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return nil }
            done += got
        }
        return bytes
    }

    @discardableResult func give(_ bytes: [UInt8]) -> Bool {
        var done = 0
        while done < bytes.count {
            let sent = bytes.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + done, bytes.count - done) }
            if sent < 0, errno == EINTR { continue }
            guard sent > 0 else { return false }
            done += sent
        }
        return true
    }

    func line() -> [UInt8]? {
        var line: [UInt8] = []
        while let byte = take(1)?.first {
            if byte == 0x0A { return line }
            line.append(byte)
        }
        return nil
    }

    func head() -> String? {
        var text: [UInt8] = []
        while !text.suffix(4).elementsEqual("\r\n\r\n".utf8) {
            guard let byte = take(1), text.count < 8192 else { return nil }
            text += byte
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// A text message of a WebSocket, whole. The client has to mask what it sends, and the server cannot.
    func message(isMasked: Bool) -> [UInt8]? {
        while let head = take(2) {
            guard (head[1] & 0x80 != 0) == isMasked else { return nil }
            var count = Int(head[1] & 0x7F)
            if count >= 126 { count = take(count == 126 ? 2 : 8)?.reduce(0) { $0 << 8 | Int($1) } ?? 0 }
            let mask = isMasked ? take(4) : [0, 0, 0, 0]
            guard let mask, let body = count == 0 ? [] : take(count) else { return nil }
            if head[0] == 0x81 { return body.enumerated().map { $1 ^ mask[$0 % 4] } }
        }
        return nil
    }

    @discardableResult func say(_ body: [UInt8], isMasked: Bool) -> Bool {
        var frame: [UInt8] = [0x81, isMasked ? 0xFF : 0x7F]
        for shift in (0..<8).reversed() { frame.append(UInt8(truncatingIfNeeded: body.count >> (8 * shift))) }
        if isMasked { frame += [0, 0, 0, 0] }
        return give(frame + body)
    }
}

func object(_ bytes: [UInt8]) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any] }
func bytes(_ object: [String: Any]) -> [UInt8] { (try? JSONSerialization.data(withJSONObject: object)).map(Array.init) ?? [] }

func openSocket(_ path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
    var address = sockaddr_un()
    let text = path.utf8CString
    guard text.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { place in text.withUnsafeBytes { place.copyMemory(from: $0) } }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else {
        close(descriptor)
        return nil
    }
    return descriptor
}

/// With no terminal, as whoever Codex starts to run a command or a tool.
func start(_ program: String, _ arguments: [String], _ environment: [String: String], standard: Int32) -> pid_t? {
    var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }
    posix_spawn_file_actions_adddup2(&actions, standard, 0)
    posix_spawn_file_actions_adddup2(&actions, standard, 1)
    // The server ignores the ones it waits for, and who it starts would ignore them too.
    var all = sigset_t()
    sigfillset(&all)
    posix_spawnattr_setsigdefault(&attributes, &all)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF))
    var words = ([program] + arguments).map { strdup($0) } + [nil], variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (words + variables).forEach { free($0) } }
    var pid: pid_t = 0
    return posix_spawn(&pid, program, &actions, &attributes, &words, &variables) == 0 ? pid : nil
}
