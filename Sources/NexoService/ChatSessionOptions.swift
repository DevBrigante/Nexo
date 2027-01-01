import Foundation
import NexoChat
import NexoChatStorage

/// What the person chose for the next sessions of one chat. It goes to the disk with the file of the session, and has no value of a
/// variable.
struct ChatSessionOptions: Codable, Equatable, Sendable {
    /// Another one in each change.
    private(set) var revision = UUID()
    /// Out of the ones that are on in the list of the person. A new one in the list is also of this chat.
    private(set) var excludedServers: [UUID] = []

    /// `known` is the list of the person: what is not there anymore does not stay here.
    mutating func set(_ server: UUID, isOn: Bool, known: Set<UUID>) {
        excludedServers.removeAll { $0 == server || !known.contains($0) }
        if !isOn { excludedServers.append(server) }
        revision = UUID()
    }
}

/// The MCP servers of one process, with the value of each variable that they need. It lives only as long as the process, and whoever
/// prints it sees no value.
struct ChatSessionTools: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let none = Self(servers: .none, variables: [:])

    let servers: ChatSessionServers
    /// Only what some of the servers asked for by its name.
    private let variables: [String: String]

    /// What the process gets. Nothing of a server takes the place of what is of the CLI or of the account.
    func environment(over base: [String: String]) -> [String: String] { variables.merging(base) { $1 } }

    var description: String { "ChatSessionTools(\(servers.servers.count) servers)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }

    /// What the chat uses, and why the rest stays out.
    struct Choice: Equatable, Sendable {
        struct Use: Equatable, Sendable {
            let server: UUID
            let isOn: Bool
            let problem: ChatSessionServers.Problem?
        }

        /// `nil` when the next session would not be what the person chose.
        let tools: ChatSessionTools?
        let uses: [Use]
    }

    private static let valueBytes = 32 << 10

    /// What this CLI does not take stays out, and the chat goes on. What it takes and cannot start as it is stops the next session: the
    /// person counts on it.
    static func choose(
        from list: ChatServersSnapshot, _ options: ChatSessionOptions, in workspace: UUID, for provider: ChatProvider,
        proven: Set<ChatMCPServer.Transport.Kind>, variable: (String) -> String?
    ) -> Choice {
        var chosen: [ChatMCPServer] = [], values: [String: String] = [:], uses: [Choice.Use] = [], isStopped = false
        for server in list.servers.enabled(in: workspace, for: provider) {
            guard !options.excludedServers.contains(server.id) else {
                uses.append(.init(server: server.id, isOn: false, problem: nil))
                continue
            }
            var problem = ChatSessionServers.problem(of: server, for: provider, proven: proven)
            if problem == nil {
                var found: [String: String] = [:]
                for name in variables(of: server) {
                    if isReserved(name, for: provider) {
                        problem = .reservedVariable
                    } else if let value = variable(name), !value.isEmpty, value.utf8.count <= valueBytes, !value.utf8.contains(0) {
                        found[name] = value
                    } else if problem == nil {
                        problem = .missingVariable
                    }
                }
                if problem == nil {
                    chosen.append(server)
                    values.merge(found) { $1 }
                } else {
                    isStopped = true
                }
            }
            uses.append(.init(server: server.id, isOn: true, problem: problem))
        }
        // Nobody knows what the person has on.
        switch list.revision.source {
        case .damaged, .unreadable, .newerVersion: isStopped = true
        case .current, .partial, .recovered, .missing: break
        }
        let servers = isStopped ? nil : try? ChatSessionServers(chosen, for: provider)
        return Choice(tools: servers.map { ChatSessionTools(servers: $0, variables: values) }, uses: uses)
    }

    /// One that is elsewhere gets only its headers. What else its entry asks for would be of the CLI alone.
    private static func variables(of server: ChatMCPServer) -> Set<String> {
        switch server.transport {
        case .stdio: server.variables
        case .http(_, let headers), .sse(_, let headers): Set(headers.map(\.variable))
        }
    }

    private static let reservedNames: Set<String> = [
        "HOME", "PATH", "LANG", "SHELL", "USER", "LOGNAME", "TMPDIR", "ENV", "BASH_ENV", "ZDOTDIR", "NODE_OPTIONS", "NODE_EXTRA_CA_CERTS",
        "PYTHONSTARTUP", "PYTHONPATH", "RUBYOPT", "PERL5OPT", "DISABLE_AUTO_COMPACT", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "RUST_LOG",
    ]
    private static let reservedStarts = ["DYLD_", "LD_", "NEXO_", "LC_", "XDG_", "OTEL_", "MCP_", "GIT_"]

    /// The CLI reads its environment before any server does. The ones of its own would change who pays, where the messages go or what
    /// it may do.
    private static func isReserved(_ name: String, for provider: ChatProvider) -> Bool {
        let name = name.uppercased(), own = switch provider {
        case .claudeCode: ["ANTHROPIC_", "CLAUDE"]
        case .codex: ["OPENAI_", "CODEX_"]
        case .antigravity: ["ANTIGRAVITY_", "AGY_", "GEMINI_", "GOOGLE_"]
        }
        return reservedNames.contains(name) || (reservedStarts + own).contains(where: name.hasPrefix)
    }
}
