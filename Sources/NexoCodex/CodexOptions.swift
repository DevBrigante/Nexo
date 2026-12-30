import Foundation

/// What the options of the person ask of Codex, only as far as it matters to link it. They reach Codex exactly as they were typed,
/// and Codex is who complains of a wrong one.
///
/// From the command line of Codex 0.180. An option missing from here passes for one without a value.
public struct CodexOptions: Equatable, Sendable {
    public enum Opening: Equatable, Sendable {
        case linked
        /// One of the options does not work with a server of its own, and the person is told.
        case plain
        /// There is no conversation in the terminal to link, as in `codex login`.
        case unrelated
    }

    public let opening: Opening
    /// The person chose the folder. Otherwise Codex has to be told, because with a server it does not look for itself.
    public let hasFolder: Bool
    /// The settings that the server needs too: Codex does not send them to it, and says nothing about it.
    public let settings: [String]

    private static let takingValue: Set<String> = [
        "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env", "--model", "--local-provider", "--profile",
        "--sandbox", "--cd", "--add-dir", "--env", "--ask-for-approval", "--approvals-reviewer",
    ]
    private static let long: [Character: String] = [
        "c": "--config", "i": "--image", "m": "--model", "p": "--profile", "s": "--sandbox", "C": "--cd", "a": "--ask-for-approval",
        "h": "--help", "V": "--version",
    ]
    /// Codex refuses these with a server, or does something else with them. It only looks at `--local-provider` with `--oss`.
    private static let unlinking: Set<String> = [
        "--add-dir", "--worktree", "--profile", "--remote", "--remote-auth-token-env", "--cloud", "--env", "--oss", "--no-daemon",
    ]
    /// With a server, Codex does not go back to a conversation with other permissions than the ones it had.
    private static let permitting: Set<String> = [
        "--sandbox", "--ask-for-approval", "--approvals-reviewer", "--yolo", "--dangerously-bypass-approvals-and-sandbox",
    ]
    private static let permissions: Set<String> = [
        "approval_policy", "approvals_reviewer", "default_permissions", "sandbox_mode", "sandbox_workspace_write", "permissions",
        "network",
    ]
    /// Nor does it start another one from it.
    private static let approving: Set<String> = ["--approve-for-me", "--not-so-yolo"]
    private static let settingServer: Set<String> = ["--config", "--enable", "--disable"]
    /// The ones that open a conversation in the terminal.
    private static let conversations: Set<String> = ["resume", "fork"]
    private static let commands: Set<String> = [
        "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server", "remote-control", "app", "completion", "update",
        "doctor", "sandbox", "debug", "execpolicy", "queue", "archive", "delete", "unarchive", "migrate-rollouts", "migrate-nfs-db",
        "responses-api-proxy", "exec-server", "features", "tcp-tunnel", "git-credential", "help", "cloud", "cloud-tasks", "apply", "a",
    ]

    public init(_ arguments: [String]) {
        var command: String?, found: Set<String> = [], settings: [String] = [], changed: [Setting] = []
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            if argument == "--" { break }
            guard Self.isOption(argument) else {
                // Codex looks for it also after what to say. What comes after the command is of the command.
                if command == nil, Self.commands.contains(argument) || Self.conversations.contains(argument) || argument == "agents" {
                    command = argument
                }
                continue
            }
            var (name, value) = Self.split(argument)
            if name == "--image" {
                // It takes everything up to the next option.
                if value == nil { rest = rest.drop { !Self.isOption($0) } }
            } else if value == nil, Self.takingValue.contains(name) {
                value = rest.popFirst()
            }
            found.insert(name)
            if Self.settingServer.contains(name), let value { settings += [name, value] }
            if name == "--config", let value { changed.append(Setting(value)) }
        }
        hasFolder = found.contains("--cd")
        self.settings = settings
        let isRefused = switch command {
        case "resume":
            !found.isDisjoint(with: Self.permitting.union(Self.approving)) || changed.contains { Self.permissions.contains($0.name) }
        case "fork": !found.isDisjoint(with: Self.approving)
        default: false
        }
        opening = if !found.isDisjoint(with: ["--help", "--version"]) || command.map(Self.commands.contains) == true {
            .unrelated
        } else if !found.isDisjoint(with: Self.unlinking) || command == "agents" || isRefused || changed.contains(where: \.isUnlinking) {
            .plain
        } else {
            .linked
        }
    }

    /// What came with `-c`, as `sandbox_workspace_write.writable_roots=["/tmp"]`. Codex takes the name as it is, and only what comes
    /// after the `=` is TOML, which is not read here.
    private struct Setting {
        /// Up to the first dot.
        let name: String
        /// It says where else Codex may write, which of a server only its own settings do, or what goes in the title, which is how
        /// Nexo knows the conversation. A whole table may have that inside, written in many ways: at worst, the plain one opens.
        let isUnlinking: Bool

        private static let unlinking = ["sandbox_workspace_write": "writable_roots", "tui": "terminal_title"]

        init(_ text: String) {
            let path = (text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            name = path.first ?? ""
            isUnlinking = Self.unlinking[name].map { path.count == 1 || path[1] == $0 } ?? false
        }
    }

    // By the bytes, as Codex does: a mark at the start of a value joins the letter before it.

    private static func isOption(_ argument: String) -> Bool { argument.utf8.first == 0x2D && argument.utf8.count > 1 }

    /// The long name, and the value that comes in the same argument.
    private static func split(_ argument: String) -> (name: String, value: String?) {
        let bytes = argument.utf8
        if bytes.starts(with: "--".utf8) {
            guard let equals = bytes.firstIndex(of: 0x3D) else { return (argument, nil) }
            return (String(argument[..<equals]), String(argument[bytes.index(after: equals)...]))
        }
        let letters = bytes.dropFirst(), value = letters.dropFirst()
        guard let letter = letters.first, let name = long[Character(UnicodeScalar(letter))] else { return (argument, nil) }
        return (name, value.isEmpty ? nil : String(Substring(value.first == 0x3D ? value.dropFirst() : value)))
    }
}

/// How Codex and its server are started. Everything here is for that run alone, and nothing is written in the folder of Codex.
public enum CodexLaunch {
    /// A name of our own: over a server of the person with the same name, Codex would mix the settings of the two.
    static let helperName = "nexo_terminal"
    /// The person has 140 seconds to answer, and the reading comes before.
    static let toolSeconds = 180
    /// The start of the title says which conversation is on the screen, and the person never sees it: Nexo shows no title.
    static let title = #"tui.terminal_title=["thread-id"]"#

    /// Before the options of the person, and without the name of the program. `folder` is `nil` when they chose one.
    static func interface(address: String, folder: String?) -> [String] {
        ["--remote", address, "-c", title] + (folder.map { ["-C", $0] } ?? [])
    }

    /// The tool is there, and the person is asked before it is used the first time: nothing here approves it for them.
    static func server(address: String, settings: [String], helper: String, home: String?) -> [String] {
        var own = ["command=\(quoted(helper))", "tool_timeout_sec=\(toolSeconds)"]
        if let home { own.append("env.NEXO_HOME=\(quoted(home))") }
        return settings + own.flatMap { ["-c", "mcp_servers.\(helperName).\($0)"] } + ["app-server", "--listen", address]
    }

    /// As TOML writes a text.
    static func quoted(_ text: String) -> String {
        "\"" + text.unicodeScalars.map { scalar in
            switch scalar {
            case "\"", "\\": "\\\(scalar)"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: String(format: "\\u%04X", scalar.value)
            default: String(scalar)
            }
        }.joined() + "\""
    }

    /// The first `codex` of the `PATH`, as a shell finds it.
    static func find(_ name: String = "codex", in path: String?, from folder: String) -> String? {
        for part in (path ?? "").split(separator: ":", omittingEmptySubsequences: false) {
            let place = part.isEmpty ? folder : part.hasPrefix("/") ? String(part) : "\(folder)/\(part)"
            let program = place.hasSuffix("/") ? place + name : "\(place)/\(name)"
            var info = stat()
            if stat(program, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(program, X_OK) == 0 { return program }
        }
        return nil
    }
}
