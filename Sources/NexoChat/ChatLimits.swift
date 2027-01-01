import Foundation

/// What a chat may hold. The service refuses what is over, and a saved file that passes any of these is not one of ours.
public enum ChatLimits {
    public static let messageBytes = Wire.textLimit
    /// More than a message takes: what the person wrote is kept even when it cannot be sent as it is.
    public static let draftBytes = 1 << 20
    /// Of all the text of a turn: what an adapter lets in, and the message of the person.
    public static let turnBytes = ChatAdapter.maximumTurnBytes + messageBytes
    public static let entriesPerTurn = 8192
    public static let subagentsPerTurn = 128
    static let subagentTailBytes = 8 << 10
    static let subagentHistoryBytes = 2 << 20
    static let subagentHistoryEntries = 4096
    static let subagentTurnBytes = subagentHistoryBytes + subagentsPerTurn * ((16 << 10) + subagentTailBytes)
    static let subagentTurnEntries = subagentHistoryEntries + subagentsPerTurn * 2
    public static let turnsPerChat = 10_000
    public static let chatsPerWorkspace = 5_000
    public static let attachmentsPerMessage = 32
    public static let mentionsPerMessage = 32
    /// Of the path of a mentioned file, inside the worktree.
    public static let pathBytes = 1024
    public static let titleBytes = 200
    /// Of the ones that are kept. The oldest ones give their place.
    static let compactionsPerChat = 1000
    public static let fileNameBytes = 255

    /// Of a sequence. Far from the end of `UInt64`, so that one from a tampered file never overflows.
    package static let lastNumber: UInt64 = 1 << 53

    static func isName(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 256 && isPlain(text)
    }

    static func isPlain(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 32 && !(127...159).contains($0.value) }
            && Wire.withoutControls(text) == text
    }

    static func cut(_ text: String, toBytes limit: Int) -> String {
        var cut = "", bytes = 0
        for character in text {
            bytes += character.utf8.count
            guard bytes <= limit else { break }
            cut.append(character)
        }
        return cut
    }
}

extension ChatAttachment {
    /// The name is only for showing. The file of Nexo has another, made from the id.
    package var isValid: Bool { Self.isFileName(name) && Self.isMediaType(mediaType) }

    package static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= ChatLimits.fileNameBytes && ![".", ".."].contains(name) && !name.contains("/")
            && ChatLimits.isPlain(name)
    }

    /// A name from the disk, without what could change how the text around it looks. `nil` when nothing is left.
    package static func cleanName(_ name: String) -> String? {
        let plain = String(Wire.withoutControls(name).map { $0.isNewline || $0 == "\t" ? " " : $0 })
        let cut = ChatLimits.cut(plain, toBytes: ChatLimits.fileNameBytes)
        return isFileName(cut) ? cut : nil
    }

    package static func isMediaType(_ type: String) -> Bool {
        type.utf8.count <= 127 && type.wholeMatch(of: /[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*/) != nil
    }

    /// `mediaType` says what it is, whatever the name says.
    package static func kind(of mediaType: String) -> Kind {
        switch mediaType.prefix(while: { $0 != "/" }) {
        case "image": .image
        case "audio": .audio
        case "video": .video
        case "text": .document
        default: ["application/pdf", "application/json"].contains(mediaType) ? .document : .binary
        }
    }
}
