import Foundation

public enum Request: Equatable, Sendable {
    /// `hello` and `shutdownService` never change format: they are what different versions still understand of each other.
    case hello(version: Int)
    case shutdownService
    case list
    case appearance(Palette)
    /// Repeating the same id returns the terminal that already exists.
    case open(id: TerminalID, project: UUID, folder: String, grid: Grid)
    /// From here on the window gets the text of this terminal, starting with a snapshot.
    case attach(TerminalID)
    /// Ends `attach`. The terminal goes on. Does nothing to one that is not attached.
    case detach(TerminalID)
    case resize(TerminalID, Grid)
    case close(TerminalID, evenIfRunning: Bool)
    /// The answer is a `FolderReport`, and may take as long as the disk and Git do. Everything else goes on meanwhile.
    case inspectFolder(String, FolderCheck)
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

struct Key: CodingKey {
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

extension KeyedDecodingContainer<Key> {
    /// Of a value that is a name with its payload, as in `{"list":{}}`.
    func onlyName() throws -> String {
        guard allKeys.count == 1, let name = allKeys.first else { throw NexoError.unknownRequest }
        return name.stringValue
    }
}

extension Request: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        func payload() throws -> KeyedDecodingContainer<Key> {
            try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        func id(_ payload: KeyedDecodingContainer<Key>) throws -> TerminalID {
            try payload.decode(TerminalID.self, forKey: Key("id"))
        }

        switch name {
        case "hello":
            self = .hello(version: try payload().decode(Int.self, forKey: Key("version")))
        case "shutdownService":
            self = .shutdownService
        case "list":
            self = .list
        case "appearance":
            self = .appearance(try payload().decode(Palette.self, forKey: Key("palette")))
        case "open":
            let payload = try payload()
            self = .open(
                id: try id(payload),
                project: try payload.decode(UUID.self, forKey: Key("project")),
                folder: try payload.decode(String.self, forKey: Key("folder")),
                grid: try payload.decode(Grid.self, forKey: Key("grid"))
            )
        case "attach":
            self = .attach(try id(payload()))
        case "detach":
            self = .detach(try id(payload()))
        case "resize":
            let payload = try payload()
            self = .resize(try id(payload), try payload.decode(Grid.self, forKey: Key("grid")))
        case "close":
            let payload = try payload()
            self = .close(
                try id(payload),
                evenIfRunning: try payload.decode(Bool.self, forKey: Key("evenIfRunning"))
            )
        case "inspectFolder":
            let payload = try payload()
            self = .inspectFolder(
                try payload.decode(String.self, forKey: Key("folder")),
                try payload.decode(FolderCheck.self, forKey: Key("check"))
            )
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
        case .open(let id, let project, let folder, let grid):
            var payload = payload("open")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(project, forKey: Key("project"))
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encode(grid, forKey: Key("grid"))
        case .attach(let id):
            var payload = payload("attach")
            try payload.encode(id, forKey: Key("id"))
        case .detach(let id):
            var payload = payload("detach")
            try payload.encode(id, forKey: Key("id"))
        case .resize(let id, let grid):
            var payload = payload("resize")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(grid, forKey: Key("grid"))
        case .close(let id, let evenIfRunning):
            var payload = payload("close")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(evenIfRunning, forKey: Key("evenIfRunning"))
        case .inspectFolder(let folder, let check):
            var payload = payload("inspectFolder")
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encode(check, forKey: Key("check"))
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
