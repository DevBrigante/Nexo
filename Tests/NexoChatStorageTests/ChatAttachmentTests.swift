import Foundation
import NexoChat
import NexoChatStorage
import NexoTestSupport
import Testing

@Suite struct ChatAttachmentTests {
    private struct Fixture {
        let chats = ChatFixture()
        let source = TestFolder.new("source")

        init() throws { try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true) }

        func cleanUp() {
            chats.cleanUp()
            try? FileManager.default.removeItem(at: source)
        }

        func file(_ name: String, _ size: Int = 4) throws -> String {
            let url = source.appending(path: name)
            try Data(repeating: 97, count: size).write(to: url)
            return url.path
        }

        func names(_ chat: UUID) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: chats.folder(chat).appending(path: "attachments").path)) ?? []).sorted()
        }
    }

    @Test func copiesTheFileUnderANameOfItsOwn() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), path = try f.file("-rf \"a; b\" é.PDF")
        chmod(path, 0o644)
        let attachment = try f.chats.store.attach(path: path, mediaType: "application/pdf", to: chat.record)
        #expect(attachment.name.hasPrefix("-rf") && attachment.sizeBytes == 4 && attachment.kind == .document)
        #expect(f.names(chat.id) == [attachment.id.uuidString.lowercased() + ".pdf"])
        let copy = try #require(f.chats.store.location(of: attachment, in: chat.record))
        try Data("other".utf8).write(to: URL(filePath: path))
        #expect(try Data(contentsOf: copy) == Data("aaaa".utf8))
        #expect(mode(copy).permissions == 0o600)
        #expect(mode(copy.deletingLastPathComponent()).permissions == 0o700)
        // It is no longer what was attached.
        try Data("longer".utf8).write(to: copy)
        #expect(f.chats.store.location(of: attachment, in: chat.record) == nil)
    }

    @Test func aStrangeNameIsShownPlain() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), path = try f.file("one\ntwo\u{202E}\u{1B}.t;t")
        let attachment = try f.chats.store.attach(path: path, mediaType: "text/plain", to: chat.record)
        #expect(attachment.name == "one two.t;t")
        #expect(f.names(chat.id) == [attachment.id.uuidString.lowercased()])
        #expect(f.chats.store.location(of: attachment, in: chat.record) != nil)
    }

    @Test func refusesWhatIsNotAPlainFile() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), store = f.chats.store, path = try f.file("a.txt")
        let link = f.source.appending(path: "link.txt").path, pipe = f.source.appending(path: "pipe").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
        try #require(mkfifo(pipe, 0o600) == 0)
        for other in [link, pipe, f.source.path] {
            #expect(throws: ChatAttachmentError.notAFile) { try store.attach(path: other, mediaType: "text/plain", to: chat.record) }
        }
        #expect(throws: ChatAttachmentError.missing) { try store.attach(path: path + "x", mediaType: "text/plain", to: chat.record) }
        chmod(path, 0)
        #expect(throws: ChatAttachmentError.denied) { try store.attach(path: path, mediaType: "text/plain", to: chat.record) }
        #expect(f.names(chat.id).isEmpty)
    }

    @Test func refusesPathsThatGoUpAndTypesThatSayNothing() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), store = f.chats.store, path = try f.file("a.txt")
        for other in ["a.txt", "", "/", f.source.path + "/../\(f.source.lastPathComponent)/a.txt", f.source.path + "/./a.txt", path + "/"] {
            #expect(throws: ChatAttachmentError.invalid) { try store.attach(path: other, mediaType: "text/plain", to: chat.record) }
        }
        for type in ["", "text", "../x", "text/plain; a=b", "TEXT/plain"] {
            #expect(throws: ChatAttachmentError.invalid) { try store.attach(path: path, mediaType: type, to: chat.record) }
        }
        // A name from a tampered file reaches nothing outside.
        let forged = ChatAttachment(name: "../../chat.json", mediaType: "text/plain", sizeBytes: 4, kind: .document)
        #expect(store.location(of: forged, in: chat.record) == nil)
        #expect(throws: ChatStorageError.invalid) {
            try store.save(ChatDraft(chatID: chat.id, text: "", attachments: [forged], updatedAt: at(1)), of: chat)
        }
    }

    @Test func limitsEachFileTheChatAndTheProject() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let one = try f.chats.newChat(), two = try f.chats.newChat(), elsewhere = try f.chats.newChat(in: UUID())
        let limits = ChatAttachmentLimits(fileBytes: 10, chatBytes: 15, workspaceBytes: 20, files: 3)
        let store = ChatStore(service: f.chats.service, limits: limits)
        func attach(_ size: Int, _ chat: ChatConversation) throws {
            _ = try store.attach(path: f.file("\(size).txt", size), mediaType: "text/plain", to: chat.record)
        }
        #expect(throws: ChatAttachmentError.fileTooLarge) { try attach(11, one) }
        try attach(10, one)
        #expect(throws: ChatAttachmentError.noRoom) { try attach(6, one) }
        try attach(5, one)
        #expect(throws: ChatAttachmentError.noRoom) { try attach(0, one) }
        #expect(throws: ChatAttachmentError.noRoom) { try attach(6, two) }
        try attach(4, two)
        try attach(0, two)
        try attach(0, two)
        #expect(throws: ChatAttachmentError.noRoom) { try attach(0, two) }
        try attach(10, elsewhere)
        #expect(f.names(one.id).count == 2 && f.names(two.id).count == 3)
    }

    @Test func whatLeavesTheDraftIsDeletedAndWhatWasSentStays() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var chat = try f.chats.newChat()
        let store = f.chats.store
        let sent = try store.attach(path: f.file("sent.txt"), mediaType: "text/plain", to: chat.record)
        let dropped = try store.attach(path: f.file("dropped.txt"), mediaType: "text/plain", to: chat.record)
        var draft = ChatDraft(chatID: chat.id, text: "Look", attachments: [sent, dropped], updatedAt: at(1))
        try store.save(draft, of: chat)
        draft.attachments = [sent]
        try store.save(draft, of: chat)
        #expect(f.names(chat.id).count == 1)
        _ = try chat.send(draft, at: at(2)) { _ in nil }
        try store.save(&chat)
        #expect(store.removeDraft(of: chat))
        #expect(store.location(of: sent, in: chat.record) != nil)
        // A draft that the person gave up.
        try chat.endAbandonedTurns(at: at(3))
        let other = try store.attach(path: f.file("other.txt"), mediaType: "text/plain", to: chat.record)
        try store.save(ChatDraft(chatID: chat.id, text: "", attachments: [other], updatedAt: at(4)), of: chat)
        #expect(store.removeDraft(of: chat))
        #expect(f.names(chat.id).count == 1)
        #expect(store.remove(chat.id, in: sampleWorkspace) == .done)
        #expect(!FileManager.default.fileExists(atPath: f.chats.folder(chat.id).path))
        #expect(throws: ChatAttachmentError.noChat) { try store.attach(path: f.file("a.txt"), mediaType: "text/plain", to: chat.record) }
        #expect(!FileManager.default.fileExists(atPath: f.chats.folder(chat.id).path))
    }

    @Test func orphansGoAwayOnlyWhenEverythingCouldBeRead() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var chat = try f.chats.newChat()
        let store = f.chats.store
        let sent = try store.attach(path: f.file("sent.txt"), mediaType: "text/plain", to: chat.record)
        let kept = try store.attach(path: f.file("kept.txt"), mediaType: "text/plain", to: chat.record)
        _ = try store.attach(path: f.file("orphan.txt"), mediaType: "text/plain", to: chat.record)
        let turn = try chat.send(ChatDraft(chatID: chat.id, text: "Look", attachments: [sent], updatedAt: at(1)), at: at(1)) { _ in nil }
        try store.save(&chat)
        try store.save(ChatDraft(chatID: chat.id, text: "Next", attachments: [kept], updatedAt: at(2)), of: chat)
        for file in [f.chats.turnFile(turn.id, of: chat.id), f.chats.folder(chat.id).appending(path: "draft.json")] {
            let good = try Data(contentsOf: file)
            try Data("{".utf8).write(to: file)
            store.removeLeftovers()
            #expect(f.names(chat.id).count == 3)
            try good.write(to: file)
        }
        store.removeLeftovers()
        #expect(f.names(chat.id).count == 2)
        #expect(store.location(of: sent, in: chat.record) != nil && store.location(of: kept, in: chat.record) != nil)
    }

    @Test(arguments: ["notes.tmp", "UPPER.TMP", ".tmp"]) func anAttachmentThatEndsLikeALeftoverStays(_ name: String) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), store = f.chats.store
        let attachment = try store.attach(path: f.file(name), mediaType: "text/plain", to: chat.record)
        try store.save(ChatDraft(chatID: chat.id, text: "", attachments: [attachment], updatedAt: at(1)), of: chat)
        let leftover = f.chats.folder(chat.id).appending(path: "attachments/.\(UUID().uuidString).tmp")
        try Data("part".utf8).write(to: leftover)
        store.removeLeftovers()
        #expect(store.location(of: attachment, in: chat.record) != nil)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A chat with one message, which has the only mention of the attachment.
    private func sent(_ f: Fixture) throws -> (chat: ChatConversation, draft: ChatDraft, attachment: ChatAttachment, turn: URL) {
        var chat = try f.chats.newChat()
        let attachment = try f.chats.store.attach(path: f.file("sent.txt"), mediaType: "text/plain", to: chat.record)
        let draft = ChatDraft(chatID: chat.id, text: "Look", attachments: [attachment], updatedAt: at(1))
        try f.chats.store.save(draft, of: chat)
        let turn = try chat.send(draft, at: at(2)) { _ in nil }
        try f.chats.store.save(&chat)
        return (chat, draft, attachment, f.chats.turnFile(turn.id, of: chat.id))
    }

    @Test func anOldConversationDoesNotTakeWhatWasSentSince() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.chats.store
        var chat = try f.chats.newChat()
        let old = chat
        let attachment = try store.attach(path: f.file("sent.txt"), mediaType: "text/plain", to: chat.record)
        let draft = ChatDraft(chatID: chat.id, text: "Look", attachments: [attachment], updatedAt: at(1))
        try store.save(draft, of: chat)
        _ = try chat.send(draft, at: at(2)) { _ in nil }
        try store.save(&chat)
        try store.save(ChatDraft(chatID: chat.id, text: "Next", updatedAt: at(3)), of: old)
        #expect(store.location(of: attachment, in: chat.record) != nil)
        try store.save(draft, of: old)
        #expect(store.removeDraft(of: old))
        #expect(store.location(of: attachment, in: chat.record) != nil)
    }

    enum Damage: CaseIterable { case cut, gone, aside }

    @Test(arguments: Damage.allCases) func aTurnThatCannotBeReadKeepsItsAttachments(_ damage: Damage) throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let store = f.chats.store, (chat, _, attachment, turn) = try sent(f)
        switch damage {
        case .cut: try Data("{".utf8).write(to: turn)
        case .gone: try FileManager.default.removeItem(at: turn)
        case .aside: try FileManager.default.moveItem(at: turn, to: URL(filePath: turn.path + ".corrupted"))
        }
        var loaded = try #require(f.chats.load(chat.id))
        #expect(!loaded.recovery.isComplete)
        #expect(store.removeDraft(of: loaded.chat))
        #expect(store.location(of: attachment, in: chat.record) != nil)
        store.removeLeftovers()
        #expect(store.location(of: attachment, in: chat.record) != nil)
        // Nor once the conversation goes on without that turn.
        try f.chats.exchange("One", "Two", in: &loaded.chat)
        store.removeLeftovers()
        #expect(store.location(of: attachment, in: chat.record) != nil)
    }

    @Test func aDraftSetAsideKeepsItsAttachments() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), store = f.chats.store
        let attachment = try store.attach(path: f.file("a.txt"), mediaType: "text/plain", to: chat.record)
        try store.save(ChatDraft(chatID: chat.id, text: "Look", attachments: [attachment], updatedAt: at(1)), of: chat)
        let file = f.chats.folder(chat.id).appending(path: "draft.json")
        try Data(contentsOf: file).dropLast(3).write(to: file)
        try store.save(ChatDraft(chatID: chat.id, text: "Next", updatedAt: at(2)), of: chat)
        store.removeLeftovers()
        #expect(store.location(of: attachment, in: chat.record) != nil)
        #expect(FileManager.default.fileExists(atPath: file.path + ".corrupted"))
    }

    @Test func whatIsWrongInOneChatDoesNotStopTheOthers() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), other = try f.chats.newChat(), path = try f.file("a.txt")
        let folder = f.chats.folder(chat.id).deletingLastPathComponent()
        try Data().write(to: folder.appending(path: UUID().uuidString.lowercased()))
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: UUID().uuidString.lowercased()), withDestinationURL: f.source
        )
        try FileManager.default.createSymbolicLink(
            at: f.chats.folder(other.id).appending(path: "attachments"), withDestinationURL: f.source
        )
        _ = try f.chats.store.attach(path: path, mediaType: "text/plain", to: chat.record)
        #expect(throws: ChatAttachmentError.noPermissionOrSpace) {
            try f.chats.store.attach(path: path, mediaType: "text/plain", to: other.record)
        }
    }

    @Test func filesThatComeTogetherShareTheRoom() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let path = try f.file("a.txt"), store = ChatStore(service: f.chats.service, limits: ChatAttachmentLimits(chatBytes: 12))
        for _ in 0..<10 {
            let chat = try f.chats.newChat()
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                _ = try? store.attach(path: path, mediaType: "text/plain", to: chat.record)
            }
            #expect(f.names(chat.id).count == 3)
        }
    }

    @Test func deletingAChatLeavesWhatALinkPointsTo() throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let chat = try f.chats.newChat(), path = try f.file("a.txt")
        _ = try f.chats.store.attach(path: path, mediaType: "text/plain", to: chat.record)
        try FileManager.default.createSymbolicLink(
            at: f.chats.folder(chat.id).appending(path: "attachments/link"), withDestinationURL: f.source
        )
        #expect(f.chats.store.remove(chat.id, in: sampleWorkspace) == .done)
        #expect(FileManager.default.fileExists(atPath: path))
    }
}
