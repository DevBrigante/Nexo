import Foundation

/// A file or a folder that the person mentions, by where it is inside the worktree of the chat. Only the path: Nexo never keeps
/// a copy of what is there.
///
/// It proves how the path is written, and not what the disk has: a link in the middle of it may still lead outside. Whoever sends
/// the message looks at the disk, in `ChatConversation.send`.
public struct ChatPath: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case file, folder
    }

    public let kind: Kind
    /// Exactly as the disk has it, since another way to write the same accent may be another file.
    public let path: String

    public init(_ path: String, kind: Kind) throws(ChatError) {
        guard Self.isInside(path) else { throw .invalidMention }
        self.kind = kind
        self.path = path
    }

    /// By bytes: Swift takes `/` with an accent after it for another character, and the disk does not.
    private static func isInside(_ path: String) -> Bool {
        // A program may take `~` for the folder of the person.
        guard path.utf8.count <= ChatLimits.pathBytes, path.utf8.first != UInt8(ascii: "~"), ChatLimits.isPlain(path),
              !path.unicodeScalars.contains(where: { breaksLine($0) || isInvisible($0) }) else { return false }
        // An empty part is a path from the root, one that ends in `/`, or no path at all.
        return path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && !part.elementsEqual(".".utf8) && !part.elementsEqual("..".utf8)
        }
    }

    private static func breaksLine(_ scalar: Unicode.Scalar) -> Bool { scalar == "\u{2028}" || scalar == "\u{2029}" }

    /// Draws nothing, so two names could look the same.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // They join or part letters in Persian and in the scripts of India, and the first also makes one emoji of many.
        case 0x200D, 0x200C: false
        // The marks around notes between the lines, which Unicode does not count with the others.
        case 0xFFF9...0xFFFB: true
        default: scalar.properties.isDefaultIgnorableCodePoint && !scalar.properties.isVariationSelector
        }
    }

    public static func == (one: Self, other: Self) -> Bool {
        one.kind == other.kind && one.path.utf8.elementsEqual(other.path.utf8)
    }
}

extension ChatPath: Codable {
    private enum CodingKeys: String, CodingKey { case kind, path }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(String.self, forKey: .path), kind: fields.decode(Kind.self, forKey: .kind))
    }

    /// `nil` in a mention of a chat, which says no kind: it is how all of them were before there were paths.
    static func inMention(_ decoder: any Decoder) throws -> ChatPath? {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        return fields.contains(.kind) || fields.contains(.path) ? try ChatPath(from: decoder) : nil
    }
}
