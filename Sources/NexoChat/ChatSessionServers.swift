import Foundation

/// The MCP servers that one process of a CLI gets: the ones that the person chose for the chat, and no other. What a project or the
/// configuration of the CLI brings stays out.
///
/// Nothing here has the value of a variable: each CLI is told its name, and finds it in its own environment.
public struct ChatSessionServers: Equatable, Sendable {
    public enum Problem: String, Error, Codable, Sendable {
        /// The CLI has no way to take it without a value in the open.
        case unsupported
        /// Nobody saw this version take one of these.
        case unproven
        /// A variable that it needs is not in the environment of Nexo.
        case missingVariable
        /// A variable that it needs is one that changes the CLI or the account.
        case reservedVariable
        /// This CLI only takes a program by its whole path.
        case programPath
        /// The configuration of the CLI has another one with this name.
        case nameTaken
    }

    package static let maximum = 32
    private static let maximumBytes = 64 << 10

    package let servers: [ChatMCPServer]
    package static let none = Self()

    private init() { servers = [] }

    /// Only with what `problem` let through.
    package init(_ servers: [ChatMCPServer], for provider: ChatProvider) throws(ChatError) {
        guard servers.allSatisfy({ Self.problem(of: $0, for: provider, proven: Set(ChatMCPServer.Transport.Kind.allCases)) == nil }) else {
            throw .unsupported
        }
        // Always in the same order, so that the same ones are never another choice.
        self.servers = servers.sorted { $0.name < $1.name }
        guard servers.count <= Self.maximum, Set(servers.map(\.name)).count == servers.count,
              let size = try? Wire.encode(["servers": claudeServers]).count, size <= Self.maximumBytes else { throw .limitExceeded }
    }

    package static func problem(
        of server: ChatMCPServer, for provider: ChatProvider, proven: Set<ChatMCPServer.Transport.Kind>
    ) -> Problem? {
        switch (provider, server.transport) {
        case (.claudeCode, _), (.codex, .stdio): break
        case (.codex, .http(_, let headers)):
            guard headers.allSatisfy({ $0.isWhole || $0.isBearer }) else { return .unsupported }
        case (.codex, .sse): return .unsupported
        case (.antigravity, let transport):
            // It takes only values, and they would go through its standard input.
            guard server.variables.isEmpty else { return .unsupported }
            if case .stdio(let program, _) = transport, !program.hasPrefix("/") { return .programPath }
        }
        return proven.contains(server.transport.kind) ? nil : .unproven
    }

    // MARK: Claude Code

    private var claudeServers: WireObject {
        servers.reduce(into: [:]) { object, server in
            func remote(_ type: String, _ url: String, _ headers: [ChatMCPServer.Header]) -> WireObject {
                ["type": type, "url": url, "headers": Dictionary(headers.map { ($0.name, $0.value) }) { $1 }]
            }
            object[server.name] = switch server.transport {
            case .stdio(let program, let arguments):
                [
                    "type": "stdio", "command": program, "args": arguments,
                    "env": Dictionary(server.environment.map { ($0, "${\($0)}") }) { $1 },
                ] as WireObject
            case .http(let url, let headers): remote("http", url, headers)
            case .sse(let url, let headers): remote("sse", url, headers)
            }
        }
    }

    /// Also without any server: this is what keeps the ones of the project out, and its hooks.
    package var claudeArguments: [String] {
        let config = (try? Wire.encode(["mcpServers": claudeServers])).map { String(decoding: $0.dropLast(), as: UTF8.self) } ?? #"{"mcpServers":{}}"#
        return ["--strict-mcp-config", "--mcp-config", config, "--settings", #"{"disableAllHooks":true}"#]
    }

    // MARK: Codex

    /// For the whole process. Its servers are of each conversation, in `codexConfiguration`.
    package static let codexArguments = ["hooks", "plugins", "apps"].flatMap { ["-c", "features.\($0)=false"] }

    /// `configured` has the names of the servers in the configuration of the CLI, and each one is turned off. `nil` when one of them has
    /// the name of one of these: the two would become one.
    func codexConfiguration(besides configured: Set<String>) -> WireObject? {
        guard configured.isDisjoint(with: servers.map(\.name)) else { return nil }
        var object: WireObject = configured.reduce(into: [:]) { $0[$1] = ["enabled": false] }
        for server in servers {
            switch server.transport {
            case .stdio(let program, let arguments):
                object[server.name] = ["command": program, "args": arguments, "env_vars": server.environment, "enabled": true] as WireObject
            case .http(let url, let headers), .sse(let url, let headers):
                var fields: WireObject = ["url": url, "enabled": true]
                if let bearer = headers.first(where: \.isBearer) { fields["bearer_token_env_var"] = bearer.variable }
                let whole = headers.filter(\.isWhole)
                if !whole.isEmpty { fields["env_http_headers"] = Dictionary(whole.map { ($0.name, $0.variable) }) { $1 } }
                object[server.name] = fields
            }
        }
        return object
    }

    // MARK: Antigravity

    /// `nil` when the CLI did not say that it takes one of these.
    func acpServers(advertised: WireObject?) -> [WireObject]? {
        var list: [WireObject] = []
        for server in servers {
            switch server.transport {
            case .stdio(let program, let arguments):
                list.append(["name": server.name, "command": program, "args": arguments, "env": [String]()])
            case .http(let url, _), .sse(let url, _):
                let kind = server.transport.kind.rawValue
                guard Wire.flag(advertised?[kind]) == true else { return nil }
                list.append(["type": kind, "name": server.name, "url": url, "headers": [String]()])
            }
        }
        return list
    }
}

extension ChatMCPServer.Transport {
    public enum Kind: String, CaseIterable, Codable, Sendable { case stdio, http, sse }

    public var kind: Kind {
        switch self {
        case .stdio: .stdio
        case .http: .http
        case .sse: .sse
        }
    }
}

extension ChatMCPServer.Header {
    /// Nothing but the variable.
    fileprivate var isWhole: Bool { value.hasPrefix("$") }
    fileprivate var isBearer: Bool { name.lowercased() == "authorization" && value.hasPrefix("Bearer ") }
}

extension ChatAdapter {
    // MARK: Opening with them

    /// Before the conversation starts, which ones the CLI would bring by itself. Nothing of their configuration is kept.
    mutating func readCodexServers(into exchange: inout ChatExchange) throws {
        guard let opening else { throw ChatError.malformedLine }
        try request(.configuration, "config/read", ["cwd": opening.cwd, "includeLayers": false], into: &exchange)
    }

    /// Without a good answer nobody knows what would run, and the session does not open.
    mutating func codexConfigured(_ result: WireObject?, into exchange: inout ChatExchange) throws {
        let config = result?["config"] as? WireObject, found = config?["mcp_servers"]
        guard let servers, config != nil, found == nil || found is NSNull || found is WireObject else { return exchange.append(try disconnect()) }
        let names = Set((found as? WireObject ?? [:]).keys)
        guard names.count <= 256, let configuration = servers.codexConfiguration(besides: names) else {
            serverNamesTaken = names.intersection(servers.servers.map(\.name))
            return exchange.append(try disconnect())
        }
        try openCodexThread(servers: configuration, into: &exchange)
    }
}
