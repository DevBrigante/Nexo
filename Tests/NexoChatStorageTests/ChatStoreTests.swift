import Foundation
import NexoChat
import NexoChatStorage
import NexoStorage
import NexoTestSupport
import Synchronization
import Testing

private let newer = Data(#"{"version":2,"content":{}}"#.utf8)

@Suite struct ChatStoreTests {
    @Test func savesAndReadsBackClosedToOthers() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        try f.exchange("One", "Two /\n\"é😺\"", in: &chat)
        try f.exchange("Three", "Four", in: &chat)
        let loaded = try #require(f.load(chat.id))
        #expect(loaded.chat == chat)
        #expect(loaded.recovery.isComplete)
        try f.store.save(ChatDraft(chatID: chat.id, text: "Later", updatedAt: at(3)), of: chat)
        #expect(mode(f.service).permissions == 0o700)
        for mode in f.modes() { #expect(mode.permissions == (mode.kind == S_IFDIR ? 0o700 : 0o600)) }
        #expect(!f.files().isEmpty)
    }

    @Test func keepsTheChoicesOfTheChat() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        chat.update {
            $0.use(account: "account-1")
            $0.permissionMode = .fullAccess
            $0.modelId = "model-1"
            $0.reasoningEffort = "high"
            $0.rename("Mine")
        }
        try f.store.save(&chat)
        #expect(try #require(f.load(chat.id)).chat.record == chat.record)
        #expect(f.store.index(of: sampleWorkspace)?.records == [chat.record])
        // The identity is where it is saved.
        let before = chat
        chat.update { $0 = ChatRecord(workspaceID: UUID(), worktreePath: "/", provider: .codex, title: "", createdAt: at(0)) }
        #expect(chat == before)
    }

    @Test(arguments: [0, 900]) func whereTheCLICompactedIsKeptWithoutWritingTheTurnsAgain(_ impossible: Int) throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let turn = try f.exchange("One", "Two", in: &chat)
        // As the files of before there were any.
        #expect(!String(decoding: try Data(contentsOf: f.chatFile(chat.id)), as: UTF8.self).contains("compactions"))
        let before = try Data(contentsOf: f.turnFile(turn, of: chat.id))
        #expect(try chat.apply(.compactionUpdated(ChatCompaction(origin: .manual, state: .completed, before: 150_000)), at: at(3)))
        try f.store.save(&chat)
        #expect(try Data(contentsOf: f.turnFile(turn, of: chat.id)) == before)
        let loaded = try #require(f.load(chat.id))
        #expect(loaded.chat == chat && loaded.chat.compactions.count == 1 && loaded.recovery.isComplete)
        // What no Nexo writes is damage, and the copy of before is whole.
        try edit(f.chatFile(chat.id)) { content in
            var marks = content["compactions"] as? [[String: Any]] ?? []
            marks[0]["sequence"] = impossible
            content["compactions"] = marks
        }
        let recovered = try #require(f.load(chat.id))
        #expect(recovered.recovery.usedPrevious && recovered.chat.compactions.isEmpty && recovered.chat.turns == chat.turns)
    }

    @Test(arguments: ["unknown", "", nil]) func aPermissionThatSaysNothingAsks(_ value: String?) throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        chat.update { $0.permissionMode = .fullAccess }
        try f.store.save(&chat)
        try edit(f.chatFile(chat.id)) { content in
            var record = content["record"] as? [String: Any] ?? [:]
            record["permissionMode"] = value
            content["record"] = record
        }
        #expect(f.load(chat.id)?.chat.record.permissionMode == .ask)
    }

    @Test func damageNeverBringsBackWhatThePersonHadAllowed() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        chat.update { $0.permissionMode = .fullAccess }
        try f.store.save(&chat)
        chat.update { $0.permissionMode = .ask }
        try f.store.save(&chat)
        try Data("{".utf8).write(to: f.chatFile(chat.id))
        let loaded = try #require(f.load(chat.id))
        #expect(loaded.recovery.usedPrevious)
        #expect(loaded.chat.record.permissionMode == .ask)
        #expect(f.store.index(of: sampleWorkspace)?.records.map(\.permissionMode) == [.ask])
    }

    @Test(arguments: ["", "{", #"{"version":1}"#, #"{"version":0,"content":{}}"#, "\u{FEFF}[]"])
    func aDamagedChatComesFromTheCopyAndGoesOn(_ damage: String) throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        try f.exchange("One", "Two", in: &chat)
        try f.exchange("Three", "Four", in: &chat)
        try Data(damage.utf8).write(to: f.chatFile(chat.id))
        let files = f.files()
        var loaded = try #require(f.load(chat.id))
        #expect(loaded.recovery.usedPrevious && loaded.recovery.lostTurns.isEmpty)
        #expect(f.files() == files)
        // The turns tell how far it had gone.
        #expect(loaded.chat.lastSequence == 4)
        try f.exchange("Five", "Six", in: &loaded.chat)
        let again = try #require(f.load(chat.id))
        #expect(again.recovery.isComplete)
        #expect(again.chat.entries().map(\.sequence) == [1, 2, 3, 4, 5, 6])
        #expect(try Data(contentsOf: f.folder(chat.id).appending(path: "chat.json.corrupted")) == Data(damage.utf8))
    }

    @Test func aDamagedTurnTakesOnlyItselfAwayAndKeepsItsNumbers() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let first = try f.exchange("One", "Two", in: &chat)
        let last = try f.exchange("Three", "Four", in: &chat)
        let other = try f.newChat(title: "Other")
        for name in ["", ".previous"] {
            let file = URL(filePath: f.turnFile(last, of: chat.id).path + name)
            // Cut halfway.
            if let bytes = try? Data(contentsOf: file) { try bytes.prefix(bytes.count / 2).write(to: file) }
        }
        var loaded = try #require(f.load(chat.id))
        #expect(loaded.recovery.lostTurns == [last])
        #expect(loaded.chat.turns.map(\.id) == [first])
        #expect(loaded.chat.point?.sequence == 4)
        try f.exchange("Five", "Six", in: &loaded.chat)
        // A mention made before still ends where it did.
        #expect(f.load(chat.id)?.chat.entries(through: 4).map(\.sequence) == [1, 2])
        #expect(f.load(other.id)?.chat == other)
        #expect(f.store.index(of: sampleWorkspace)?.records.count == 2)
    }

    @Test func aFileOfAnotherChatOrWithImpossibleNumbersIsDamage() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let turn = try f.exchange("One", "Two", in: &chat)
        let file = f.turnFile(turn, of: chat.id), good = try Data(contentsOf: file)
        #expect(!FileManager.default.fileExists(atPath: file.path + ".previous"))
        for (key, value) in [("sequence", 0), ("sequence", 9), ("changedAt", UInt64.max)] as [(String, UInt64)] {
            try edit(file) { content in
                var entries = content["entries"] as? [[String: Any]] ?? []
                entries[0][key] = value
                content["entries"] = entries
            }
            #expect(f.load(chat.id)?.recovery.lostTurns == [turn])
            try good.write(to: file)
        }
        #expect(f.load(chat.id)?.recovery.isComplete == true)
        let other = try f.newChat()
        try FileManager.default.copyItem(at: f.folder(chat.id).appending(path: "turns"), to: f.folder(other.id).appending(path: "turns"))
        #expect(f.load(other.id)?.recovery.lostTurns == [turn])
        try FileManager.default.removeItem(at: f.folder(other.id).appending(path: "chat.json"))
        try FileManager.default.copyItem(at: f.chatFile(chat.id), to: f.chatFile(other.id))
        #expect(f.store.read(other.id, in: sampleWorkspace) == .damaged)
        #expect(f.store.index(of: sampleWorkspace)?.damaged == [other.id])
    }

    @Test func aNewerVersionStaysAsItIs() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let turn = try f.exchange("One", "Two", in: &chat)
        let file = f.turnFile(turn, of: chat.id), good = try Data(contentsOf: file)
        try newer.write(to: file)
        #expect(f.store.read(chat.id, in: sampleWorkspace) == .newerVersion)
        try good.write(to: file)
        try newer.write(to: f.chatFile(chat.id))
        let files = f.files()
        #expect(f.store.read(chat.id, in: sampleWorkspace) == .newerVersion)
        #expect(f.store.index(of: sampleWorkspace)?.newer == [chat.id])
        #expect(throws: ChatStorageError.newerVersion) { try f.store.save(&chat) }
        #expect(f.store.remove(chat.id, in: sampleWorkspace) == .newerVersion)
        #expect(f.files() == files)
    }

    @Test func aLinkIsNeverFollowed() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let chat = try f.newChat()
        let outside = f.service.deletingLastPathComponent().appending(path: "outside")
        try FileManager.default.moveItem(at: f.chatFile(chat.id), to: outside)
        try FileManager.default.createSymbolicLink(at: f.chatFile(chat.id), withDestinationURL: outside)
        let bytes = try Data(contentsOf: outside)
        #expect(f.store.read(chat.id, in: sampleWorkspace) == .damaged)

        // The same for the folder of a chat.
        let second = try f.newChat()
        let folder = f.service.deletingLastPathComponent().appending(path: "folder")
        try FileManager.default.moveItem(at: f.folder(second.id), to: folder)
        try FileManager.default.createSymbolicLink(at: f.folder(second.id), withDestinationURL: folder)
        #expect(f.store.read(second.id, in: sampleWorkspace) == .unreadable)
        var copy = second
        #expect(throws: ChatStorageError.noPermissionOrSpace) { try f.store.save(&copy) }
        #expect(f.store.remove(second.id, in: sampleWorkspace) == .unreadable)
        #expect(try Data(contentsOf: outside) == bytes)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "chat.json").path))
    }

    @Test func anOldCopyNeverWinsOverWhatThePersonDid() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        var old = try #require(f.load(chat.id)).chat
        chat.update { $0.rename("Mine") }
        try f.store.save(&chat)
        old.update { $0.suggest(title: "Late") }
        #expect(throws: ChatStorageError.outdated) { try f.store.save(&old) }
        #expect(f.load(chat.id)?.chat.record.title == "Mine")
        var reread = try #require(f.load(chat.id)).chat
        reread.update { $0.suggest(title: "Late") }
        try f.store.save(&reread)
        #expect(f.load(chat.id)?.chat.record.title == "Mine")
        // Nor does it bring back a chat that is gone.
        #expect(f.store.remove(chat.id, in: sampleWorkspace) == .done)
        #expect(throws: ChatStorageError.missing) { try f.store.save(&reread) }
        #expect(throws: ChatStorageError.missing) { try f.store.save(ChatDraft(chatID: chat.id, text: "a", updatedAt: at(1)), of: reread) }
        #expect(f.files().isEmpty)
    }

    @Test func anOldCopyDoesNotWinWhenTheChatIsDamaged() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        var old = try #require(f.load(chat.id)).chat
        chat.update { $0.rename("Mine") }
        try f.store.save(&chat)
        try Data("{".utf8).write(to: f.chatFile(chat.id))
        let files = f.files()
        old.update { $0.suggest(title: "Late") }
        #expect(throws: ChatStorageError.outdated) { try f.store.save(&old) }
        #expect(f.files() == files)
        // Whoever reads what was left goes on from there.
        var recovered = try #require(f.load(chat.id)).chat
        try f.store.save(&recovered)
        #expect(try #require(f.load(chat.id)).recovery.isComplete)
    }

    @Test func anOldCopyDoesNotBringBackFullAccess() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        chat.update { $0.permissionMode = .fullAccess }
        try f.store.save(&chat)
        try Data("{".utf8).write(to: f.chatFile(chat.id))
        var recovered = try #require(f.load(chat.id)).chat, second = recovered
        try f.store.save(&recovered)
        #expect(throws: ChatStorageError.outdated) { try f.store.save(&chat) }
        #expect(throws: ChatStorageError.outdated) { try f.store.save(&second) }
        #expect(f.load(chat.id)?.chat.record.permissionMode == .ask)
    }

    @Test func aChatFromTheOlderCopyHasNoAccount() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        for account in ["account-1", "account-2"] {
            chat.update { $0.use(account: account) }
            try f.store.save(&chat)
        }
        try Data("{".utf8).write(to: f.chatFile(chat.id))
        #expect(try #require(f.load(chat.id)).chat.record.providerAccountId == nil)
        #expect(f.store.index(of: sampleWorkspace)?.records.map(\.providerAccountId) == [nil])
    }

    @Test func onlyOneOfTheCopiesSavedTogetherWins() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let chat = try f.newChat(), store = f.store, wins = Mutex(0)
        for round in 0..<20 {
            let copy = try #require(f.load(chat.id)).chat
            DispatchQueue.concurrentPerform(iterations: 8) { number in
                var mine = copy
                mine.update { $0.rename("\(round) \(number)") }
                if (try? store.save(&mine)) != nil { wins.withLock { $0 += 1 } }
            }
        }
        #expect(wins.withLock { $0 } == 20)
        #expect(try #require(f.load(chat.id)).recovery.isComplete)
    }

    @Test func aFailedWriteCanBeTriedAgain() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        try f.exchange("One", "Two", in: &chat)
        let turns = f.folder(chat.id).appending(path: "turns")
        chmod(turns.path, 0o500)
        #expect(throws: ChatStorageError.noPermissionOrSpace) { try f.exchange("Three", "Four", in: &chat) }
        #expect(f.load(chat.id)?.chat.turns.count == 1)
        chmod(turns.path, 0o700)
        try f.store.save(&chat)
        #expect(f.load(chat.id)?.chat == chat)
    }

    @Test func aMentionGoesOnlyAsFarAsTheDisk() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        #expect(ChatConversation(record: try f.newChat().record).point == nil)
        var chat = try f.newChat()
        try f.exchange("One", "Two", in: &chat)
        let turns = f.folder(chat.id).appending(path: "turns")
        chmod(turns.path, 0o500)
        #expect(throws: ChatStorageError.noPermissionOrSpace) { try f.exchange("Three", "Four", in: &chat) }
        chmod(turns.path, 0o700)
        #expect(chat.lastSequence == 4 && chat.point?.sequence == 2)
        // The service ends here. What comes next has other numbers.
        var loaded = try #require(f.load(chat.id))
        #expect(loaded.recovery.missingTurns == 1)
        try f.exchange("Five", "Six", in: &loaded.chat)
        #expect(loaded.chat.entries().map(\.sequence) == [1, 2, 5, 6])
        #expect(loaded.chat.point?.sequence == 6)
        #expect(throws: ChatStorageError.outdated) { try f.store.save(&chat) }
    }

    @Test func theIndexIsOfEachProject() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let workspace = UUID()
        var old = try f.newChat(title: "Old")
        let new = try f.newChat(title: "New"), other = try f.newChat(title: "Other", in: workspace)
        try f.exchange("One", "Two", in: &old)
        #expect(f.store.index(of: sampleWorkspace)?.records.map(\.id) == [old.id, new.id])
        #expect(f.store.index(of: workspace)?.records == [other.record])
        #expect(f.store.index(of: UUID()) == ChatIndex())
        #expect(f.store.workspaces() == [sampleWorkspace, workspace])
        chmod(f.folder(old.id).deletingLastPathComponent().path, 0)
        #expect(f.store.index(of: sampleWorkspace) == nil)
        chmod(f.folder(old.id).deletingLastPathComponent().path, 0o700)
    }

    @Test func nothingOfACommandReachesTheDisk() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        var adapter = ChatAdapter(chatID: chat.id, provider: .codex)
        func take(_ exchange: ChatExchange) throws { for event in exchange.events { try chat.apply(event, at: at(5)) } }
        try take(adapter.apply(.open(cwd: "/workspace/example", sessionID: nil, resume: false)))
        try take(adapter.receive(Data(#"{"id":1,"result":{"userAgent":"example"}}"#.utf8)))
        try take(adapter.receive(Data(#"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#.utf8)))
        let turn = try chat.send(ChatDraft(chatID: chat.id, text: "Run it", updatedAt: at(1)), at: at(1)) { _ in nil }
        try take(adapter.apply(.send(turn: turn, text: "Run it")))
        for line in [
            #"{"id":3,"result":{"turn":{"id":"turn-1","status":"inProgress","items":[]}}}"#,
            #"{"method":"item/started","params":{"threadId":"thread-1","turnId":"turn-1","item":{"type":"commandExecution","id":"c","command":"print PRIVATE","status":"inProgress"}}}"#,
            #"{"method":"item/commandExecution/outputDelta","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"c","delta":"PRIVATE"}}"#,
            #"{"id":9,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"c","command":"print PRIVATE"}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"turn-1","item":{"type":"commandExecution","id":"c","command":"print PRIVATE","aggregatedOutput":"PRIVATE","status":"completed"}}}"#,
        ] {
            try take(adapter.receive(Data(line.utf8)))
            try f.store.save(&chat)
        }
        #expect(chat.record.nativeSessionID == "thread-1")
        #expect(chat.entries().contains { if case .activity(let item) = $0.item { item.kind == .command } else { false } })
        #expect(f.load(chat.id)?.chat == chat)
        for data in f.files().values { #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE")) }
    }

    @Test func leftoversGoAwayAndNothingElse() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        try f.exchange("One", "Two", in: &chat)
        let files = f.files()
        let removed = f.folder(chat.id).deletingLastPathComponent().appending(path: ".removed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        for folder in [f.folder(chat.id), f.folder(chat.id).appending(path: "turns"), removed] {
            try Data("part".utf8).write(to: folder.appending(path: ".\(UUID().uuidString).tmp"))
        }
        f.store.removeLeftovers()
        #expect(f.files() == files)
        #expect(!FileManager.default.fileExists(atPath: removed.path))
    }
}

@Suite struct ChatDraftTests {
    private func mention(_ offset: Int) -> ChatDraft.Mention {
        let target = ChatDraft.Mention.Chat(targetChatID: UUID(), targetWorkspaceID: sampleWorkspace, snapshotTitle: "Other")
        return ChatDraft.Mention(target: .chat(target), utf16Offset: offset)
    }

    @Test func aDraftIsApartFromTheConversation() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        #expect(f.store.readDraft(of: chat) == .missing)
        var draft = ChatDraft(chatID: chat.id, text: "See ", mentions: [mention(4)], updatedAt: at(1))
        try f.store.save(draft, of: chat)
        draft.text += "more"
        try f.store.save(draft, of: chat)
        #expect(f.store.readDraft(of: chat) == .current(draft))
        #expect(f.load(chat.id)?.chat == chat)
        // A damaged conversation does not take the draft, and the other way around.
        let turn = try f.exchange("One", "Two", in: &chat)
        try Data("{".utf8).write(to: f.turnFile(turn, of: chat.id))
        #expect(f.store.readDraft(of: try #require(f.load(chat.id)).chat) == .current(draft))
        #expect(f.store.removeDraft(of: chat))
        #expect(f.store.readDraft(of: chat) == .missing)
        #expect(!f.files().keys.contains { $0.contains("draft") })
    }

    @Test func aFailedWriteKeepsTheDraft() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let chat = try f.newChat()
        let draft = ChatDraft(chatID: chat.id, text: "Kept", updatedAt: at(1))
        try f.store.save(draft, of: chat)
        chmod(f.folder(chat.id).path, 0o500)
        let changed = ChatDraft(id: draft.id, chatID: chat.id, text: "Changed", updatedAt: at(2))
        #expect(throws: ChatStorageError.noPermissionOrSpace) { try f.store.save(changed, of: chat) }
        chmod(f.folder(chat.id).path, 0o700)
        let long = ChatDraft(chatID: chat.id, text: String(repeating: "x", count: ChatLimits.draftBytes + 1), updatedAt: at(2))
        #expect(throws: ChatStorageError.invalid) { try f.store.save(long, of: chat) }
        #expect(f.store.readDraft(of: chat) == .current(draft))
    }

    @Test func aCrashWhileSendingNeitherLosesNorRepeats() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let draft = ChatDraft(chatID: chat.id, text: "Send me", updatedAt: at(1))
        try f.store.save(draft, of: chat)
        _ = try chat.send(draft, at: at(2)) { _ in nil }
        // It ended before the conversation was saved.
        #expect(f.store.readDraft(of: try #require(f.load(chat.id)).chat) == .current(draft))
        try f.store.save(&chat)
        // It ended before the draft was removed.
        let loaded = try #require(f.load(chat.id)).chat
        #expect(loaded.hasMessage(draft.id))
        #expect(f.store.readDraft(of: loaded) == .missing)
        #expect(throws: ChatStorageError.alreadySent) { try f.store.save(draft, of: loaded) }
        let next = ChatDraft(chatID: chat.id, text: "Next", updatedAt: at(3))
        try f.store.save(next, of: loaded)
        #expect(f.store.readDraft(of: loaded) == .current(next))
    }

    @Test func aBadMentionDoesNotTakeTheText() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let chat = try f.newChat(), good = mention(1)
        try f.store.save(ChatDraft(chatID: chat.id, text: "Text", mentions: [good, mention(2)], updatedAt: at(1)), of: chat)
        let file = f.folder(chat.id).appending(path: "draft.json")
        try edit(file) { content in
            var mentions = content["mentions"] as? [[String: Any]] ?? []
            mentions[1]["utf16Offset"] = -3
            content["mentions"] = mentions
        }
        let damaged = try Data(contentsOf: file)
        guard case .partial(let draft) = f.store.readDraft(of: chat) else { return #expect(Bool(false)) }
        #expect(draft.text == "Text" && draft.mentions == [good])
        try f.store.save(draft, of: chat)
        #expect(f.store.readDraft(of: chat) == .current(draft))
        #expect(try Data(contentsOf: URL(filePath: file.path + ".corrupted")) == damaged)
        try newer.write(to: file)
        #expect(f.store.readDraft(of: chat) == .newerVersion)
        #expect(throws: ChatStorageError.newerVersion) { try f.store.save(draft, of: chat) }
        #expect(!f.store.removeDraft(of: chat))
    }

    private func pathMention(_ path: String, kind: ChatPath.Kind = .file) throws -> ChatDraft.Mention {
        ChatDraft.Mention(target: .path(try ChatPath(path, kind: kind)), utf16Offset: 0)
    }

    @Test func aMentionedPathStaysInTheDraftAndInTheMessage() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let mentions = [try pathMention("Notes/cafe\u{301}.txt"), mention(4), try pathMention("Sources", kind: .folder)]
        let draft = ChatDraft(chatID: chat.id, text: "See ", mentions: mentions, updatedAt: at(1))
        try f.store.save(draft, of: chat)
        #expect(f.store.readDraft(of: chat) == .current(draft))
        let sent = ChatDraft(id: draft.id, chatID: chat.id, text: "See ", mentions: [mentions[0], mentions[2]], updatedAt: at(1))
        _ = try chat.send(sent, at: at(2), point: { _ in nil }, kind: \.kind)
        try f.store.save(&chat)
        #expect(f.load(chat.id)?.chat == chat)
        #expect(chat.point?.sequence == 1)
        #expect(f.store.readDraft(of: chat) == .missing)
    }

    /// Of a file changed by hand: the draft loses that mention alone, and a message that was sent is not made up.
    @Test func aTamperedPathNeverLeavesTheWorktree() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let good = try pathMention("Sources", kind: .folder), bad = try pathMention("README")
        let draft = ChatDraft(chatID: chat.id, text: "See ", mentions: [good, bad], updatedAt: at(1))
        try f.store.save(draft, of: chat)
        for path in ["/etc/hosts", "../other", "a\nb", String(repeating: "x", count: ChatLimits.pathBytes + 1)] {
            try edit(f.folder(chat.id).appending(path: "draft.json")) { content in
                var mentions = content["mentions"] as? [[String: Any]] ?? []
                mentions[1]["path"] = path
                content["mentions"] = mentions
            }
            guard case .partial(let read) = f.store.readDraft(of: chat) else { return #expect(Bool(false)) }
            #expect(read.text == "See " && read.mentions == [good])
        }
        let turn = try chat.send(draft, at: at(2), point: { _ in nil }, kind: \.kind)
        try f.store.save(&chat)
        for file in [f.turnFile(turn.id, of: chat.id), URL(filePath: f.turnFile(turn.id, of: chat.id).path + ".previous")]
        where FileManager.default.fileExists(atPath: file.path) {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains(#""README""#))
            try Data(text.replacingOccurrences(of: #""README""#, with: #""../README""#).utf8).write(to: file)
        }
        let loaded = try #require(f.load(chat.id))
        #expect(loaded.chat.turns.isEmpty && loaded.recovery.lostTurns == [turn.id])
    }

    /// The turn goes back to how it was one write before, with the same message, and the conversation says so.
    @Test func aTamperedPathInAMessageBringsBackTheTurnOfBefore() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        var chat = try f.newChat()
        let draft = ChatDraft(chatID: chat.id, text: "See ", mentions: [try pathMention("README")], updatedAt: at(1))
        var turn = try chat.send(draft, at: at(2), point: { _ in nil }, kind: \.kind)
        try f.store.save(&chat)
        let before = chat.turns
        try turn.transition(to: .failed)
        try chat.apply(.turnChanged(turn), at: at(3))
        try f.store.save(&chat)
        let file = f.turnFile(turn.id, of: chat.id)
        let text = try String(contentsOf: file, encoding: .utf8)
        let tampered = Data(text.replacingOccurrences(of: #""README""#, with: #""../README""#).utf8)
        try tampered.write(to: file)

        var loaded = try #require(f.load(chat.id))
        #expect(loaded.chat.turns == before && loaded.chat.activeTurn?.state == .submitted)
        #expect(loaded.recovery.usedPrevious && loaded.recovery.lostTurns.isEmpty && loaded.recovery.missingTurns == 0)
        #expect(try Data(contentsOf: file) == tampered)
        // The next write of that turn puts the bad file aside, and does not lose it.
        var again = try #require(loaded.chat.activeTurn)
        try again.transition(to: .unknown)
        try loaded.chat.apply(.turnChanged(again), at: at(4))
        try f.store.save(&loaded.chat)
        #expect(try Data(contentsOf: URL(filePath: file.path + ".corrupted")) == tampered)
        #expect(f.load(chat.id)?.chat.turns.first?.turn.state == .unknown)
    }

    @Test func aDraftFromBeforePathsIsRead() throws {
        let f = ChatFixture()
        defer { f.cleanUp() }
        let chat = try f.newChat(), id = UUID(), mentionID = UUID(), other = UUID()
        let file = f.folder(chat.id).appending(path: "draft.json")
        try Data("""
        {"content":{"attachments":[],"chatID":"\(chat.id)","id":"\(id)","mentions":[{"id":"\(mentionID)","snapshotTitle":"Other",\
        "targetChatID":"\(other)","targetWorkspaceID":"\(sampleWorkspace)","utf16Offset":4}],"text":"See ","updatedAt":0},"version":1}
        """.utf8).write(to: file)
        let target = ChatDraft.Mention.Chat(targetChatID: other, targetWorkspaceID: sampleWorkspace, snapshotTitle: "Other")
        let draft = ChatDraft(
            id: id, chatID: chat.id, text: "See ", mentions: [ChatDraft.Mention(id: mentionID, target: .chat(target), utf16Offset: 4)],
            updatedAt: Date(timeIntervalSinceReferenceDate: 0)
        )
        #expect(f.store.readDraft(of: chat) == .current(draft))
        let before = try Data(contentsOf: file)
        try f.store.save(draft, of: chat)
        #expect(try Data(contentsOf: file) == before)
    }
}
