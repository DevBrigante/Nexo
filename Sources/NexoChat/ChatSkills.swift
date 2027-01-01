import Foundation

/// A skill or a command that the CLI says it takes in this folder. Nexo never opens the file of one.
public struct ChatSkillOffer: Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case skill, command }

    public enum Source: String, Codable, Sendable {
        case project, personal, system
        /// The CLI did not say.
        case other
    }

    public let name: String
    public let title: String?
    public let description: String
    public let argumentHint: String?
    public let kind: Kind
    public let source: Source
    public let isEnabled: Bool
    /// What goes in the message to use it.
    public let invocation: String

    public var id: String { invocation }

    /// `nil` for a name that a message could not carry as one word.
    fileprivate init?(
        name: String, mark: String, title: String? = nil, description: String? = nil, argumentHint: String? = nil, kind: Kind, source: Source,
        isEnabled: Bool = true
    ) {
        guard name.utf8.count <= 128, name.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_.:\/-]*/) != nil, !PrivateText.hasSecret(name) else { return nil }
        self.name = name
        self.title = title
        self.description = description ?? ""
        self.argumentHint = argumentHint
        self.kind = kind
        self.source = source
        self.isEnabled = isEnabled
        invocation = mark + name
    }
}

public struct ChatSkillList: Equatable, Sendable {
    static let maximum = 512

    public private(set) var offers: [ChatSkillOffer] = []
    /// The CLI told of more than what is here.
    public private(set) var isIncomplete = false

    fileprivate mutating func add(_ offer: ChatSkillOffer?) {
        guard let offer, offers.count < Self.maximum, !offers.contains(where: { $0.id == offer.id }) else {
            isIncomplete = true
            return
        }
        offers.append(offer)
    }

    // MARK: From each CLI

    /// Of `skills/list`. `nil` when it does not tell of this folder.
    static func codex(_ result: WireObject, folder: String) -> Self? {
        guard let places = result["data"] as? [WireObject], places.count <= 16,
              let place = places.first(where: { $0["cwd"] as? String == folder }), let skills = place["skills"] as? [WireObject] else { return nil }
        var list = Self()
        list.isIncomplete = (place["errors"] as? [Any])?.isEmpty == false
        for skill in skills.prefix(maximum + 1) {
            let source: ChatSkillOffer.Source = switch skill["scope"] as? String {
            case "repo": .project
            case "user": .personal
            case "system", "admin": .system
            default: .other
            }
            let interface = skill["interface"] as? WireObject
            list.add((skill["name"] as? String).flatMap {
                ChatSkillOffer(
                    name: $0, mark: "$", title: Wire.label(interface?["displayName"], limit: 128),
                    description: Wire.label(interface?["shortDescription"], limit: 1024) ?? Wire.label(skill["shortDescription"], limit: 1024)
                        ?? Wire.label(skill["description"], limit: 1024),
                    kind: .skill, source: source, isEnabled: Wire.flag(skill["enabled"]) ?? true
                )
            })
        }
        return list
    }

    /// Of the answer to `initialize`, where skills and commands come together.
    static func claude(_ response: WireObject?) -> Self? {
        (response?["commands"] as? [WireObject]).map { commands in
            list(commands) { command in Wire.flag(command["builtin"]) == true ? .system : .other }
        }
    }

    /// Of `available_commands_update`, which comes when the CLI wants.
    static func acp(_ update: WireObject) -> Self? {
        (update["availableCommands"] as? [WireObject]).map { list($0) { _ in .other } }
    }

    private static func list(_ commands: [WireObject], source: (WireObject) -> ChatSkillOffer.Source) -> Self {
        var list = Self()
        for command in commands.prefix(maximum + 1) {
            let hint = command["argumentHint"] ?? (command["input"] as? WireObject)?["hint"]
            list.add((command["name"] as? String).flatMap {
                ChatSkillOffer(
                    name: $0, mark: "/", description: Wire.label(command["description"], limit: 1024), argumentHint: Wire.label(hint, limit: 256),
                    kind: .command, source: source(command)
                )
            })
        }
        return list
    }
}
