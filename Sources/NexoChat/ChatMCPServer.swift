import Foundation

/// An MCP server that the person added for the chats. Turning one on runs a program or sends data out, so only they do it, and
/// what a project brings in a file of its own is never read.
public struct ChatMCPServer: Equatable, Identifiable, Sendable {
    public enum Scope: Equatable, Sendable {
        case everywhere
        case workspace(UUID)

        fileprivate func overlaps(_ other: Self) -> Bool { self == .everywhere || other == .everywhere || self == other }
    }

    public enum Transport: Equatable, Sendable {
        /// The program and each of its arguments apart. No shell ever reads them.
        case stdio(program: String, arguments: [String])
        case http(url: String, headers: [Header] = [])
        case sse(url: String, headers: [Header] = [])
    }

    /// What goes with each request to a remote server. Its value is always in a variable of the person: none is ever saved.
    public struct Header: Codable, Equatable, Sendable {
        public let name: String
        /// `${NAME}`, alone or after how to sign in, as in `Bearer ${NAME}`.
        public let value: String

        public init(name: String, value: String) throws(ChatConfigurationError) {
            guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,127}/) != nil, value.utf8.count <= 256,
                  let variable = Self.variable(in: value) else { throw .invalidHeader }
            guard !PrivateText.hasSecret(name), !PrivateText.hasSecret(variable) else { throw .privateData }
            self.name = name
            self.value = value
        }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(name: fields.decode(String.self, forKey: .name), value: fields.decode(String.self, forKey: .value))
        }

        /// The name of the variable. Without one, `init` takes no value.
        public var variable: String { Self.variable(in: value) ?? "" }

        private static func variable(in value: String) -> String? {
            value.wholeMatch(of: /(?:(?:Bearer|Basic|Token) )?\$\{([A-Za-z_][A-Za-z0-9_]*)\}/).map { String($0.1) }
        }
    }

    public let id: UUID
    /// The CLIs tell the servers apart by it.
    public let name: String
    public let scope: Scope
    public let transport: Transport
    /// Names of variables that the server needs. Their values stay in the environment of the person.
    public let environment: [String]
    /// All that have to be there for the server to start, also the ones of its headers.
    public var variables: Set<String> {
        switch transport {
        case .stdio: Set(environment)
        case .http(_, let headers), .sse(_, let headers): Set(environment + headers.map(\.variable))
        }
    }
    public var providers: Set<ChatProvider>
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(), name: String, scope: Scope, transport: Transport, environment: [String] = [],
        providers: Set<ChatProvider>, isEnabled: Bool = false
    ) throws(ChatConfigurationError) {
        // A server of Nexo itself has a name that starts like this.
        guard name.wholeMatch(of: /[a-z][a-z0-9_-]{0,47}/) != nil, !name.hasPrefix("nexo") else { throw .invalidName }
        guard !PrivateText.hasSecret(name) else { throw .privateData }
        try Self.check(transport)
        guard environment.count <= 64, Set(environment).count == environment.count,
              environment.allSatisfy({ $0.utf8.count <= 128 && $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil })
        else { throw .invalidVariable }
        guard !environment.contains(where: PrivateText.hasSecret) else { throw .privateData }
        self.id = id
        self.name = name
        self.scope = scope
        self.transport = transport
        self.environment = environment
        self.providers = providers
        self.isEnabled = isEnabled
    }

    private static func check(_ transport: Transport) throws(ChatConfigurationError) {
        switch transport {
        case .stdio(let program, let arguments): try check(program, arguments)
        case .http(let url, let headers), .sse(let url, let headers): try check(url, headers)
        }
    }

    // MARK: Program

    private static func check(_ program: String, _ arguments: [String]) throws(ChatConfigurationError) {
        // A path from the root, or a name to look for in the `PATH`. Anything else depends on where the chat runs.
        let isPath = program.hasPrefix("/")
        guard program.utf8.count <= 4096, ChatLimits.isPlain(program),
              isPath ? !program.split(separator: "/").contains("..") && !program.hasSuffix("/")
                  : program.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._+-]*/) != nil
        else { throw .invalidProgram }
        // A folder may have a space, but not what comes with a whole command line.
        guard !isPath || (!program.contains(/[;|&$`<>"'*?\\]/) && !program.contains(" -")) else { throw .invalidProgram }
        guard arguments.count <= 128, arguments.allSatisfy({ $0.utf8.count <= 4096 && !$0.utf8.contains(0) }) else {
            throw .invalidArgument
        }
        guard !PrivateText.hasSecret(program), !PrivateText.hasSecret(arguments: arguments) else { throw .privateData }
        try checkShell([program] + arguments)
    }

    // MARK: Shell

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish"]

    /// For who pastes a whole command line without thinking, also with a shell that another program starts, as in
    /// `env bash -c`. It is not a barrier: any program of the person can start a shell by itself.
    private static func checkShell(_ words: [String]) throws(ChatConfigurationError) {
        for (index, word) in words.enumerated() {
            // The disk of a Mac takes `BASH` for `bash`.
            let name = word.split(separator: "/").last?.lowercased() ?? "", rest = words[(index + 1)...]
            let readsText = switch name {
            case "env":
                options(rest, withValue: { ["-u", "-C", "-P", "--unset", "--chdir"].contains($0) }).contains {
                    $0.hasPrefix("--s") || (!$0.hasPrefix("--") && $0.contains("S"))
                }
            case "pwsh", "powershell": powerShellReadsText(rest)
            case _ where shells.contains(name):
                options(rest, withValue: {
                    ["--rcfile", "--init-file"].contains($0) || $0.wholeMatch(of: /[-+][A-Za-z]*[oO]/) != nil
                }).contains {
                    $0.hasPrefix("--") ? $0.hasPrefix("--command") || $0.hasPrefix("--init-command")
                        : $0.contains("c") || (name == "fish" && $0.contains("C"))
                }
            default: false
            }
            guard !readsText else { throw .shellCommand }
        }
    }

    /// The ones before the file or the program, which has its own.
    private static func options(_ words: ArraySlice<String>, withValue: (String) -> Bool) -> [String] {
        var options: [String] = [], isValue = false
        for word in words {
            guard !isValue else { isValue = false; continue }
            guard word.hasPrefix("-") || word.hasPrefix("+") else { break }
            options.append(word)
            isValue = withValue(word)
        }
        return options
    }

    /// Its options are whole words, or how they start.
    private static func powerShellReadsText(_ words: ArraySlice<String>) -> Bool {
        for word in words.map({ $0.lowercased() }) {
            guard word.hasPrefix("-"), word.count > 1 else {
                if word.hasSuffix(".ps1") { return false }
                continue
            }
            let option = word.dropFirst()
            if "file".hasPrefix(option) { return false }
            if "command".hasPrefix(option) || "encodedcommand".hasPrefix(option) || option == "ec" { return true }
        }
        return false
    }

    // MARK: Address

    private static func check(_ url: String, _ headers: [Header]) throws(ChatConfigurationError) {
        guard url.utf8.count <= 2048, url.utf8.allSatisfy({ (33...126).contains($0) }), !url.contains(/[$\\"<>`{}]/),
              let parts = URLComponents(string: url), ["https", "http"].contains(parts.scheme?.lowercased()),
              let host = parts.host, !host.isEmpty, parts.fragment == nil
        else { throw .invalidURL }
        let decoded = parts.path.removingPercentEncoding ?? parts.path
        guard parts.user == nil, parts.password == nil, !PrivateText.hasSecret(url), !PrivateText.hasSecret(decoded),
              !(parts.queryItems ?? []).contains(where: {
                  let value = $0.value ?? ""
                  return $0.name.lowercased() == "key" || PrivateText.isSecret(value, of: $0.name) || PrivateText.hasSecret(value)
                      || PrivateText.hasSecretPair(value)
              })
        else { throw .privateData }
        guard headers.count <= 32, Set(headers.map { $0.name.lowercased() }).count == headers.count else { throw .invalidHeader }
        // Their values would be open to the whole network on the way.
        let isLocal = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
        guard headers.isEmpty || isLocal || parts.scheme?.lowercased() == "https" else { throw .invalidURL }
    }
}

extension ChatMCPServer: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, workspaceID, transport, program, arguments, url, headers, environment, providers, isEnabled
    }

    private enum TransportName: String, Codable { case stdio, http, sse }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let headers = try fields.decodeIfPresent([Header].self, forKey: .headers) ?? []
        let transport: Transport = switch try fields.decode(TransportName.self, forKey: .transport) {
        case .stdio:
            .stdio(program: try fields.decode(String.self, forKey: .program), arguments: try fields.decode([String].self, forKey: .arguments))
        case .http: .http(url: try fields.decode(String.self, forKey: .url), headers: headers)
        case .sse: .sse(url: try fields.decode(String.self, forKey: .url), headers: headers)
        }
        // One that lost where it belongs, or for which agents it is, does not reach more than the person chose.
        try self.init(
            id: fields.decode(UUID.self, forKey: .id), name: fields.decode(String.self, forKey: .name),
            scope: fields.contains(.workspaceID) ? .workspace(fields.decode(UUID.self, forKey: .workspaceID)) : .everywhere,
            transport: transport, environment: fields.decode([String].self, forKey: .environment),
            providers: Set((try? fields.decode([String].self, forKey: .providers))?.compactMap(ChatProvider.init) ?? []),
            isEnabled: (try? fields.decode(Bool.self, forKey: .isEnabled)) ?? false
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        if case .workspace(let workspace) = scope { try fields.encode(workspace, forKey: .workspaceID) }
        switch transport {
        case .stdio(let program, let arguments):
            try fields.encode(TransportName.stdio, forKey: .transport)
            try fields.encode(program, forKey: .program)
            try fields.encode(arguments, forKey: .arguments)
        case .http(let url, let headers):
            try fields.encode(TransportName.http, forKey: .transport)
            try fields.encode(url, forKey: .url)
            try fields.encode(headers, forKey: .headers)
        case .sse(let url, let headers):
            try fields.encode(TransportName.sse, forKey: .transport)
            try fields.encode(url, forKey: .url)
            try fields.encode(headers, forKey: .headers)
        }
        try fields.encode(environment, forKey: .environment)
        try fields.encode(providers.map(\.rawValue).sorted(), forKey: .providers)
        try fields.encode(isEnabled, forKey: .isEnabled)
    }
}

/// All the servers of the person, for every project.
public struct ChatMCPServers: Equatable, Sendable {
    static let maximum = 128

    public private(set) var servers: [ChatMCPServer] = []

    public init() {}

    public mutating func add(_ server: ChatMCPServer) throws(ChatConfigurationError) {
        guard servers.count < Self.maximum else { throw .limitExceeded }
        guard !servers.contains(where: { $0.id == server.id || Self.collide($0, server) }) else { throw .duplicate }
        servers.append(server)
    }

    /// The one with the same id becomes this one, or is added.
    public mutating func save(_ server: ChatMCPServer) throws(ChatConfigurationError) {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return try add(server) }
        guard !servers.contains(where: { $0.id != server.id && Self.collide($0, server) }) else { throw .duplicate }
        servers[index] = server
    }

    public mutating func remove(_ id: UUID) { servers.removeAll { $0.id == id } }

    /// What a chat of this project gives to its CLI.
    public func enabled(in workspace: UUID, for provider: ChatProvider) -> [ChatMCPServer] {
        servers.filter { $0.isEnabled && $0.providers.contains(provider) && $0.scope.overlaps(.workspace(workspace)) }
    }

    /// No chat can have two servers with the same name.
    private static func collide(_ one: ChatMCPServer, _ other: ChatMCPServer) -> Bool {
        one.name == other.name && one.scope.overlaps(other.scope)
    }

    /// For what comes from an older copy: the person may have turned off since then what it runs.
    package mutating func turnOff() {
        for index in servers.indices { servers[index].isEnabled = false }
    }
}
