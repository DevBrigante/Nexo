import Foundation

/// The drawings a project may have instead of an emoji. The window draws them.
public enum WorkspaceIcon: String, Codable, CaseIterable, Sendable {
    case box, chart, book, graduation, leaf, folder, terminal, star, globe, gear, bolt, heart
}

/// The colors a project may have. Which color each one is depends on the theme, and only the window knows.
public enum WorkspaceAccent: String, Codable, CaseIterable, Sendable {
    case sky, lagoon, grass, sun, clay, rose, violet
}

/// What tells a project from the others at a glance.
public enum WorkspaceSymbol: Hashable, Sendable {
    /// A single one. See `isEmoji`.
    case emoji(String)
    case icon(WorkspaceIcon)

    /// The ones to choose from. The file may have any other.
    public static let emojis = ["🍕", "🛒", "🚀", "🎨", "🧪", "📊", "📚", "🎓", "🌿", "🏠", "🎧", "🔧"]

    /// The longest ones, with people joined together, have fewer bytes than this. Marks piled on a letter have no end.
    private static let emojiBytes = 64

    /// One letter that shows as a drawing, and nothing else.
    public static func isEmoji(_ text: String) -> Bool {
        guard text.count == 1, text.utf8.count <= emojiBytes, let first = text.unicodeScalars.first else { return false }
        // Digits also belong to the emojis, and are only drawn as one with this sign after them.
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && text.unicodeScalars.contains("\u{FE0F}"))
    }

    var isValid: Bool { if case .emoji(let text) = self { Self.isEmoji(text) } else { true } }
}

/// In the file it is `{"emoji": "🍕"}` or `{"icon": "box"}`.
extension WorkspaceSymbol: Codable {
    private enum Key: String, CodingKey { case emoji, icon }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        if let text = try fields.decodeIfPresent(String.self, forKey: .emoji) {
            guard Self.isEmoji(text) else {
                throw DecodingError.dataCorruptedError(forKey: .emoji, in: fields, debugDescription: "Not an emoji.")
            }
            self = .emoji(text)
        } else {
            self = .icon(try fields.decode(WorkspaceIcon.self, forKey: .icon))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        switch self {
        case .emoji(let text): try fields.encode(text, forKey: .emoji)
        case .icon(let icon): try fields.encode(icon, forKey: .icon)
        }
    }
}

/// How the person sees a project, besides its folder.
public struct WorkspaceLook: Equatable, Sendable {
    /// `nil` for the name of the folder.
    public var displayName: String?
    public var symbol: WorkspaceSymbol?
    public var accentColor: WorkspaceAccent?

    public init(displayName: String? = nil, symbol: WorkspaceSymbol? = nil, accentColor: WorkspaceAccent? = nil) {
        self.displayName = displayName
        self.symbol = symbol
        self.accentColor = accentColor
    }

    /// Whether it changes nothing in a project that has just come to the list.
    public func isPlain(for workspace: Workspace) -> Bool {
        let name = displayName.flatMap(Self.cleanName)
        return symbol == nil && accentColor == nil && (name == nil || name == workspace.folderName)
    }

    /// Longer ones say nothing more, and the letters may carry marks without end.
    public static let nameLetters = 60
    private static let nameBytes = 480

    /// In one line, without what is not seen or turns the text around. `nil` when nothing is left.
    public static func cleanName(_ text: String) -> String? {
        var clean = "", isAfterSpace = false
        for character in text {
            guard !character.isWhitespace else {
                isAfterSpace = !clean.isEmpty
                continue
            }
            let seen = String(String.UnicodeScalarView(character.unicodeScalars.filter(isSeen)))
            guard !seen.isEmpty else { continue }
            let next = clean + (isAfterSpace ? " " : "") + seen
            guard next.count <= nameLetters, next.utf8.count <= nameBytes else { break }
            (clean, isAfterSpace) = (next, false)
        }
        return clean.isEmpty ? nil : clean
    }

    private static func isSeen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate: false
        default: true
        }
    }
}
