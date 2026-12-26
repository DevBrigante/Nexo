import Foundation

public enum Request: Equatable, Sendable {
    /// `hello` and `shutdownService` never change format: they are what different versions still understand of each other.
    case hello(version: Int)
    case shutdownService
    case list
    case appearance(Palette)
    /// Answers `FolderInfo`.
    case inspect(folder: String)
    /// Repeating the same id returns the terminal that already exists. With an `expectedBranch`, opens only if the folder
    /// is still on it.
    case open(id: TerminalID, folder: String, expectedBranch: String?, grid: Grid)
    /// Answers the state of now: a change between `open` and this request was told to nobody.
    case attach(TerminalID)
    case resize(TerminalID, Grid)
    case close(TerminalID, evenIfRunning: Bool)
    /// Saves, and then ends the shells and the service. Nothing ends if a program is running in a terminal that is not in
    /// `confirmed`, or if saving fails. Without `saving`, the disk keeps what it already had. After `until`, in the `clock`
    /// of the service, nothing ends either: the person may have been told that it did not answer, and stayed.
    case quit(confirmed: [TerminalID], saving: Bool = true, until: Int? = nil)
    /// Milliseconds that only mean something to this service. They go on while the Mac sleeps.
    case clock
    /// The Mac is shutting down, restarting or logging out: the same as `quit`, without asking about programs. A shell that
    /// has just exited may have been closed by the Mac, and comes back too.
    case systemExit
    /// A new shell for a terminal that only shows its text.
    case reopen(TerminalID, folder: String)
}

/// Response to `hello`, with a frozen format.
public struct HelloResponse: Equatable, Sendable {
    public struct Summary: Equatable, Sendable {
        public var program: String?
        public var folder: String

        public init(program: String?, folder: String) {
            self.program = program
            self.folder = folder
        }
    }

    public var version: Int
    public var terminals: [Summary]

    public init(version: Int, terminals: [Summary]) {
        self.version = version
        self.terminals = terminals
    }
}

// Hand-written coding: the format must not depend on what the compiler generates.

private struct Key: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) {
        stringValue = name
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}

extension Request: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard container.allKeys.count == 1, let name = container.allKeys.first else { throw NexoError.unknownRequest }
        func payload() throws -> KeyedDecodingContainer<Key> {
            try container.nestedContainer(keyedBy: Key.self, forKey: name)
        }
        func id(_ payload: KeyedDecodingContainer<Key>) throws -> TerminalID {
            try payload.decode(TerminalID.self, forKey: Key("id"))
        }

        switch name.stringValue {
        case "hello":
            self = .hello(version: try payload().decode(Int.self, forKey: Key("version")))
        case "shutdownService":
            self = .shutdownService
        case "list":
            self = .list
        case "appearance":
            self = .appearance(try payload().decode(Palette.self, forKey: Key("palette")))
        case "inspect":
            self = .inspect(folder: try payload().decode(String.self, forKey: Key("folder")))
        case "open":
            let payload = try payload()
            self = .open(
                id: try id(payload),
                folder: try payload.decode(String.self, forKey: Key("folder")),
                expectedBranch: try payload.decodeIfPresent(String.self, forKey: Key("expectedBranch")),
                grid: try payload.decode(Grid.self, forKey: Key("grid"))
            )
        case "attach":
            self = .attach(try id(payload()))
        case "resize":
            let payload = try payload()
            self = .resize(try id(payload), try payload.decode(Grid.self, forKey: Key("grid")))
        case "close":
            let payload = try payload()
            self = .close(
                try id(payload),
                evenIfRunning: try payload.decode(Bool.self, forKey: Key("evenIfRunning"))
            )
        case "quit":
            let payload = try payload()
            self = .quit(
                confirmed: try payload.decode([TerminalID].self, forKey: Key("confirmed")),
                saving: try payload.decode(Bool.self, forKey: Key("saving")),
                until: try payload.decodeIfPresent(Int.self, forKey: Key("until"))
            )
        case "clock":
            self = .clock
        case "systemExit":
            self = .systemExit
        case "reopen":
            let payload = try payload()
            self = .reopen(try id(payload), folder: try payload.decode(String.self, forKey: Key("folder")))
        default:
            throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }

        switch self {
        case .hello(let version):
            var payload = payload("hello")
            try payload.encode(version, forKey: Key("version"))
        case .shutdownService:
            _ = payload("shutdownService")
        case .list:
            _ = payload("list")
        case .appearance(let palette):
            var payload = payload("appearance")
            try payload.encode(palette, forKey: Key("palette"))
        case .inspect(let folder):
            var payload = payload("inspect")
            try payload.encode(folder, forKey: Key("folder"))
        case .open(let id, let folder, let expectedBranch, let grid):
            var payload = payload("open")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encodeIfPresent(expectedBranch, forKey: Key("expectedBranch"))
            try payload.encode(grid, forKey: Key("grid"))
        case .attach(let id):
            var payload = payload("attach")
            try payload.encode(id, forKey: Key("id"))
        case .resize(let id, let grid):
            var payload = payload("resize")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(grid, forKey: Key("grid"))
        case .close(let id, let evenIfRunning):
            var payload = payload("close")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(evenIfRunning, forKey: Key("evenIfRunning"))
        case .quit(let confirmed, let saving, let until):
            var payload = payload("quit")
            try payload.encode(confirmed, forKey: Key("confirmed"))
            try payload.encode(saving, forKey: Key("saving"))
            try payload.encodeIfPresent(until, forKey: Key("until"))
        case .clock:
            _ = payload("clock")
        case .systemExit:
            _ = payload("systemExit")
        case .reopen(let id, let folder):
            var payload = payload("reopen")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(folder, forKey: Key("folder"))
        }
    }
}

extension HelloResponse: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        version = try container.decode(Int.self, forKey: Key("version"))
        var list = try container.nestedUnkeyedContainer(forKey: Key("terminals"))
        terminals = []
        while !list.isAtEnd {
            let item = try list.nestedContainer(keyedBy: Key.self)
            terminals.append(Summary(
                program: try item.decodeIfPresent(String.self, forKey: Key("program")),
                folder: try item.decode(String.self, forKey: Key("folder"))
            ))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(version, forKey: Key("version"))
        var list = container.nestedUnkeyedContainer(forKey: Key("terminals"))
        for terminal in terminals {
            var item = list.nestedContainer(keyedBy: Key.self)
            try item.encodeIfPresent(terminal.program, forKey: Key("program"))
            try item.encode(terminal.folder, forKey: Key("folder"))
        }
    }
}
