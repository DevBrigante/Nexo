import Foundation
@testable import NexoChat
import Testing

private let mentionID = "55555555-5555-4555-8555-555555555555"
private let otherChat = "66666666-6666-4666-8666-666666666666"
private let workspace = "44444444-4444-4444-8444-444444444444"

/// As they were written before a mention could be of a file.
private let oldDraftMention = """
{"id":"\(mentionID)","snapshotTitle":"Other","targetChatID":"\(otherChat)","targetWorkspaceID":"\(workspace)","utf16Offset":2}
"""
private let oldSentMention = """
{"id":"\(mentionID)","snapshotTitle":"Other","targetChatID":"\(otherChat)","targetWorkspaceID":"\(workspace)","throughSequence":7,"utf16Offset":2}
"""

private func decode<Value: Decodable>(_ json: String, as type: Value.Type = Value.self) throws -> Value {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

private func json(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func pathMention(_ path: String, kind: ChatPath.Kind = .file, at offset: Int = 0) throws -> ChatDraft.Mention {
    ChatDraft.Mention(target: .path(try ChatPath(path, kind: kind)), utf16Offset: offset)
}

@Suite struct ChatPathTests {
    @Test(arguments: [
        "README", "Sources/App/main.swift", ".gitignore", "..hidden/...", "a b/it's \"here\".txt", "caf\u{E9}", "cafe\u{301}", "dir/~",
        "a\\b", "\u{1F469}\u{200D}\u{1F4BB}.txt", "\u{2764}\u{FE0F}.txt", "\u{845B}\u{E0100}", "\u{645}\u{6CC}\u{200C}\u{62E}", " a ", "-rf",
    ])
    func acceptsWhatIsInsideTheWorktree(_ path: String) throws {
        for kind in [ChatPath.Kind.file, .folder] {
            let value = try ChatPath(path, kind: kind)
            #expect(value.path.utf8.elementsEqual(path.utf8) && value.kind == kind)
            let read = try decode(json(value), as: ChatPath.self)
            #expect(read == value && read.path.utf8.elementsEqual(path.utf8))
        }
    }

    @Test(arguments: [
        // From the root, or from the folder of the person.
        "/", "/etc/hosts", "//etc", "/\u{301}etc", "~", "~/notes", "~other/notes",
        // Out of the worktree, or with more than one way to write it.
        "..", "../other", "a/../../other", "a/..", ".", "./a", "a/./b", "a//b", "a/", "a//", "", "..//\u{301}a",
        // What would change how the text around it looks, or break the line.
        "a\0b", "a\nb", "a\r\nb", "a\tb", "a\u{1B}[31m", "a\u{7F}", "a\u{85}b", "a\u{2028}b", "a\u{2029}b", "a\u{202E}txt.exe", "a\u{2066}b",
        "a\u{200F}b",
        // What draws nothing.
        "a\u{AD}b", "a\u{34F}b", "a\u{3164}b", "a\u{180E}b", "a\u{200B}b", "a\u{2060}b", "a\u{2063}b", "a\u{FEFF}b", "\u{FEFF}a", "a\u{FFF9}b", "a\u{FFFA}b",
        "a\u{FFFB}b", "a\u{E0061}b",
    ])
    func refusesEverythingElse(_ path: String) throws {
        #expect(throws: ChatError.invalidMention) { try ChatPath(path, kind: .file) }
        #expect(throws: ChatError.invalidMention) { try ChatPath(path, kind: .folder) }
        // Also from a tampered file.
        let fields: [String: Any] = ["id": mentionID, "kind": "file", "path": path, "utf16Offset": 0]
        let data = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: ChatError.invalidMention) { try JSONDecoder().decode(ChatDraft.Mention.self, from: data) }
        #expect(throws: ChatError.invalidMention) { try JSONDecoder().decode(ChatMention.self, from: data) }
    }

    @Test func theLimitIsInBytes() throws {
        #expect(throws: Never.self) { try ChatPath(String(repeating: "x", count: ChatLimits.pathBytes), kind: .file) }
        #expect(throws: ChatError.invalidMention) { try ChatPath(String(repeating: "x", count: ChatLimits.pathBytes + 1), kind: .file) }
        #expect(throws: ChatError.invalidMention) { try ChatPath(String(repeating: "\u{E9}", count: ChatLimits.pathBytes / 2 + 1), kind: .file) }
    }

    /// Swift says that both texts are the same, and on some disks they are two files.
    @Test func anotherWayToWriteAnAccentIsAnotherPath() throws {
        #expect(try ChatPath("caf\u{E9}", kind: .file) != ChatPath("cafe\u{301}", kind: .file))
        #expect(try ChatPath("a", kind: .file) != ChatPath("a", kind: .folder))
    }

    @Test func whatWasWrittenBeforeIsStillTheSame() throws {
        let draft = try decode(oldDraftMention, as: ChatDraft.Mention.self), sent = try decode(oldSentMention, as: ChatMention.self)
        let chat = try #require(UUID(uuidString: otherChat)), project = try #require(UUID(uuidString: workspace))
        #expect(draft.target == .chat(.init(targetChatID: chat, targetWorkspaceID: project, snapshotTitle: "Other")))
        #expect(sent.target == .chat(.init(targetChatID: chat, targetWorkspaceID: project, throughSequence: 7, snapshotTitle: "Other")))
        #expect(draft.utf16Offset == 2 && sent.utf16Offset == 2)
        #expect(draft.id.uuidString == mentionID && sent.id.uuidString == mentionID)
        // A mention of a chat is also still written like that.
        #expect(try json(draft) == oldDraftMention)
        #expect(try json(sent) == oldSentMention)
    }

    @Test func aPathIsWrittenWithoutAnythingOfAChat() throws {
        let written = #"{"id":"\#(mentionID)","kind":"folder","path":"Sources/App","utf16Offset":3}"#
        #expect(try json(decode(written, as: ChatDraft.Mention.self)) == written)
        #expect(try json(decode(written, as: ChatMention.self)) == written)
    }

    @Test(arguments: [
        #""kind":"link","path":"a""#, #""kind":null,"path":"a""#, #""path":"a""#, #""kind":"file""#, #""kind":"file","path":null"#, "",
        // Never taken for the chat next to it.
        #""kind":"other","targetChatID":"\#(otherChat)","targetWorkspaceID":"\#(workspace)","throughSequence":1,"snapshotTitle":"Other""#,
    ])
    func aTargetThatSaysNothingIsRefused(_ target: String) {
        let written = #"{"id":"\#(mentionID)","utf16Offset":0\#(target.isEmpty ? "" : ",")\#(target)}"#
        #expect(throws: (any Error).self) { try decode(written, as: ChatDraft.Mention.self) }
        #expect(throws: (any Error).self) { try decode(written, as: ChatMention.self) }
    }
}

@Suite struct ChatPathSendingTests {
    private func conversation() -> ChatConversation {
        ChatConversation(record: ChatRecord(
            id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder, provider: .codex, title: "Sample",
            createdAt: Date(timeIntervalSince1970: 0)
        ))
    }

    private func draft(_ mentions: [ChatDraft.Mention]) -> ChatDraft {
        ChatDraft(chatID: sampleChat, text: "See ", mentions: mentions, updatedAt: Date(timeIntervalSince1970: 1))
    }

    @Test func theMessageKeepsOnlyThePath() throws {
        var chat = conversation()
        let file = try pathMention("Sources/main.swift", at: 4), folder = try pathMention("Sources", kind: .folder)
        let pending = draft([file, folder])
        var asked: [String] = []
        _ = try chat.send(pending, at: Date(timeIntervalSince1970: 2), point: { _ in nil }, kind: { path in
            asked.append(path.path)
            return path.path == "Sources" ? .folder : .file
        })
        #expect(asked == ["Sources/main.swift", "Sources"])
        guard case .message(let message) = try #require(chat.entries().first).item else { return #expect(Bool(false)) }
        #expect(message.text == "See ")
        #expect(message.mentions.map(\.id) == [file.id, folder.id])
        #expect(message.mentions.map(\.target) == [
            .path(try ChatPath("Sources/main.swift", kind: .file)), .path(try ChatPath("Sources", kind: .folder)),
        ])
        #expect(message.mentions.map(\.utf16Offset) == [4, 0])
        #expect(chat.turns[0].isValid(in: chat.id))
        #expect(try JSONDecoder().decode(ChatConversation.Turn.self, from: JSONEncoder().encode(chat.turns[0])) == chat.turns[0])
    }

    /// Gone, a link, or a folder where the file was: for all of them nothing is sent.
    @Test func nothingIsSentWithoutWhatWasMentioned() throws {
        var chat = conversation()
        let before = chat, date = Date(timeIntervalSince1970: 2)
        let file = draft([try pathMention("a")]), folder = draft([try pathMention("a", kind: .folder)])
        #expect(throws: ChatError.invalidMention) { try chat.send(file, at: date, point: { _ in nil }, kind: { _ in nil }) }
        #expect(throws: ChatError.invalidMention) { try chat.send(file, at: date, point: { _ in nil }, kind: { _ in .folder }) }
        #expect(throws: ChatError.invalidMention) { try chat.send(folder, at: date, point: { _ in nil }, kind: { _ in .file }) }
        // Who does not look at the disk sends no path.
        #expect(throws: ChatError.invalidMention) { try chat.send(file, at: date) { _ in nil } }
        #expect(chat == before)
    }

    @Test func aPathCountsAndStandsInTheTextLikeAChat() throws {
        #expect(try !pathMention("a", at: 5).isValid(in: "See "))
        #expect(try !pathMention("a", at: -1).isValid(in: "See "))
        #expect(throws: ChatError.invalidMention) { try ChatMention(target: .path(ChatPath("a", kind: .file)), utf16Offset: -1) }
        let many = try (0..<ChatLimits.mentionsPerMessage).map { try pathMention("\($0)") }
        #expect(draft(many).isValid)
        #expect(try !draft(many + [pathMention("one-more")]).isValid)
    }
}
