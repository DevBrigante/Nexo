import Foundation
@testable import NexoStorage
import NexoTestSupport
import Synchronization
import Testing
@testable import NexoCanvas

/// A disk that answers when the test says so.
private final class HeldDisk: Sendable {
    private let state = Mutex<(isHeld: Bool, waiting: [@Sendable () -> Void])>((false, []))
    var waiting: Int { state.withLock { $0.waiting.count } }

    var disk: MarkdownDisk {
        var disk = MarkdownDisk()
        disk.run = { queue, work in
            let isHeld = self.state.withLock { state in
                if state.isHeld { state.waiting.append(work) }
                return state.isHeld
            }
            if !isHeld { queue.async(execute: work) }
        }
        return disk
    }

    func hold() { state.withLock { $0.isHeld = true } }

    func letGo() {
        let waiting = state.withLock { state in
            defer { state = (false, []) }
            return state.waiting
        }
        waiting.forEach { $0() }
    }
}

@MainActor
private final class Desk {
    let base = TestFolder.new("nexo"), folder: String, project = UUID(), id = UUID()
    let clock = ManualClock(), held = HeldDisk()
    var moves: [String] = []
    /// See `MarkdownDisk.writer`.
    var writer: @Sendable (UserFile) -> UserFile = { $0 }
    var drafts: DraftsFolder { DraftsFolder(base: base, project: project) }
    var draft: Draft? { drafts.read()?.drafts[id] }

    init(_ text: String? = "a\r\nb") throws {
        let made = TestFolder.new("project")
        try FileManager.default.createDirectory(at: made.appending(path: "docs"), withIntermediateDirectories: true)
        folder = try UserFile.real(made.path)
        if let text { try put(text) }
    }

    func url(_ name: String = "docs/filters.md") -> URL { URL(filePath: folder).appending(path: name) }
    func put(_ text: String, in name: String = "docs/filters.md") throws { try Data(text.utf8).write(to: url(name), options: .atomic) }
    func text(_ name: String = "docs/filters.md") -> String? { (try? Data(contentsOf: url(name))).map { String(decoding: $0, as: UTF8.self) } }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url("docs").path)) ?? []).sorted() }

    func document(_ draft: Draft? = nil) throws -> MarkdownDocument {
        var disk = held.disk
        disk.writer = writer
        let document = MarkdownDocument(
            id: id, try #require(FileReference("docs/filters.md")), project: { [folder] in folder }, draft: draft, drafts: drafts,
            disk: disk, clock: clock
        )
        document.onMove = { [weak self] in self?.moves.append($0.path) }
        return document
    }

    /// With the file already on the screen.
    func opened(_ draft: Draft? = nil) async throws -> MarkdownDocument {
        let document = try document(draft)
        document.look()
        #expect(await until { document.file != nil && (document.note.base ?? document.note.other != nil || document.note.trouble != nil) })
        return document
    }

    func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<4000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Until somebody waits for the clock, and then as much as they wait.
    func pass(_ time: Duration) async {
        #expect(await until { !clock.waits.isEmpty })
        clock.advance(by: time)
    }

    /// Something changed in the folder, and whoever watches it waits a little before looking.
    func settle(_ condition: () -> Bool) async -> Bool {
        await until {
            if clock.waits.contains(where: { $0 <= .milliseconds(200) }) { clock.advance(by: .milliseconds(200)) }
            return condition()
        }
    }

    func cleanUp() {
        chmod(url("docs").path, 0o700)
        try? FileManager.default.removeItem(atPath: folder)
        try? FileManager.default.removeItem(at: base)
    }
}

@MainActor @Suite struct MarkdownDocumentTests {
    @Test func `opening, watching and closing never touch the file`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        var before = stat(), after = stat()
        chmod(desk.url().path, 0o640)
        lstat(desk.url().path, &before)
        let document = try await desk.opened()
        await document.save().value
        document.isHeld = true
        await document.save().value
        document.close(forgetting: true)
        lstat(desk.url().path, &after)
        #expect(before.st_ino == after.st_ino && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
        #expect(before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec)
        #expect(desk.names == ["filters.md"] && desk.draft == nil && desk.text() == "a\r\nb")
    }

    @Test func `what is written goes to the file a little after, through a draft that then leaves`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        desk.held.hold()
        #expect(document.write("a\nbc") && desk.draft == nil && desk.text() == "a\r\nb")
        await desk.pass(.seconds(1))
        #expect(await desk.until { desk.held.waiting == 1 })
        #expect(document.isSaving && desk.draft?.data == Data("a\r\nbc".utf8) && desk.text() == "a\r\nb")
        // The person goes on writing meanwhile.
        #expect(document.write("a\nbcd"))
        desk.held.letGo()
        #expect(await desk.until { !document.isSaving })
        #expect(desk.text() == "a\r\nbc" && desk.draft?.data == Data("a\r\nbcd".utf8) && document.note.isEdited)
        #expect(await desk.until {
            desk.clock.advance(by: .seconds(1))
            return desk.text() == "a\r\nbcd"
        })
        #expect(await desk.until { !document.note.isEdited && desk.draft == nil })
        #expect(desk.names == ["filters.md"] && document.note.conflict == nil)
    }

    @Test func `somebody who never stops writing also has it saved`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        var text = "a\nb"
        for _ in 0..<10 {
            text += "x"
            document.write(text)
            // The one of before was cancelled, and the first one goes on.
            #expect(await desk.until { desk.text() != "a\r\nb" || desk.clock.waits.contains { $0 == .seconds(1) } })
            desk.clock.advance(by: .milliseconds(600))
        }
        #expect(await desk.until { desk.text() != "a\r\nb" })
    }

    @Test func `a change from outside comes to the screen, also when the file goes and comes back`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        for text in ["one", "two", "three"] {
            try desk.put(text)
            #expect(await desk.settle { document.note.text?.text == text })
            #expect(document.note.wasUpdated && desk.draft == nil)
        }
        try FileManager.default.removeItem(at: desk.url())
        #expect(await desk.settle { document.note.trouble == .missing })
        #expect(document.note.text?.text == "three" && desk.draft?.data == Data("three".utf8) && desk.draft?.base == nil)
        try desk.put("four")
        #expect(await desk.settle { document.note.trouble == nil })
        #expect(document.note.text?.text == "four" && desk.draft == nil && desk.text() == "four")
    }

    @Test func `with nobody touching the file nothing runs, and after it leaves nobody watches it`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        #expect(desk.clock.waits.isEmpty)
        document.rest()
        try desk.put("theirs")
        try await Task.sleep(for: .milliseconds(50))
        #expect(desk.clock.waits.isEmpty && document.note.text?.text == "a\nb")
        // Back on the screen.
        document.look()
        #expect(await desk.until { document.note.text?.text == "theirs" })
        document.close()
        try desk.put("later")
        document.look()
        try await Task.sleep(for: .milliseconds(50))
        #expect(desk.clock.waits.isEmpty && document.note.text?.text == "theirs")
    }

    @Test func `a change that comes before the save is not written over`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        document.write("mine")
        document.rest()
        try desk.put("theirs")
        await document.save().value
        #expect(desk.text() == "theirs" && document.note.conflict == .outside && document.note.other?.text.text == "theirs")
        #expect(desk.draft?.data == Data("mine".utf8) && desk.names == ["filters.md"])
        await document.save().value
        #expect(desk.text() == "theirs")
        #expect(!document.keepText(seen: MarkdownText("a\nb")) && document.keepText(seen: MarkdownText("theirs")))
        await document.save().value
        #expect(desk.text() == "mine" && desk.draft == nil && document.note.conflict == nil)
    }

    @Test func `the version of the disk may take the place of what was written, and only when it is chosen`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        document.write("mine")
        try desk.put("theirs")
        #expect(await desk.settle { document.note.conflict == .outside })
        let made = await desk.held.disk.create(try #require(document.note.text), "filters-copy.md", in: desk.url("docs").path)
        #expect(try made.get().name == "filters-copy.md" && desk.text("docs/filters-copy.md") == "mine")
        #expect(await desk.held.disk.create(MarkdownText("x"), "filters-copy.md", in: desk.url("docs").path) == .failure(.taken))
        #expect(document.takeOther(seen: MarkdownText("theirs")))
        await document.save().value
        #expect(desk.text() == "theirs" && desk.draft == nil && document.note.text?.text == "theirs")
    }

    @Test func `what a closed folder refuses stays in the draft, and goes when it can`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        document.write("mine")
        chmod(desk.url("docs").path, 0o500)
        await document.save().value
        #expect(document.note.failure == .readOnly && document.note.isReadOnly && !document.mayWrite)
        #expect(desk.text() == "a\r\nb" && desk.draft?.data == Data("mine".utf8) && document.note.text?.text == "mine")
        chmod(desk.url("docs").path, 0o700)
        document.look()
        #expect(await desk.until {
            desk.clock.advance(by: .seconds(1))
            return desk.text() == "mine"
        })
        #expect(await desk.until { desk.draft == nil && document.mayWrite })
    }

    @Test func `with the disk full it tries again, and the draft waits`() async throws {
        let desk = try Desk(), isFull = Mutex(true), tries = Mutex(0)
        defer { desk.cleanUp() }
        desk.writer = { file in
            guard isFull.withLock({ $0 }) else { return file }
            tries.withLock { $0 += 1 }
            var full = file
            full.disk.write = { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
            return full
        }
        let document = try await desk.opened()
        // Nobody tells of the folder.
        document.rest()
        document.write("mine")
        await document.save().value
        #expect(document.note.failure == .noSpace && desk.text() == "a\r\nb" && desk.draft?.data == Data("mine".utf8))
        #expect(desk.names == ["filters.md"] && document.mayWrite)
        #expect(await desk.until { desk.clock.waits == [.seconds(10)] })
        // What it left in the folder for a moment does not make it try again sooner.
        var reads = 0
        document.onChange = { reads += 1 }
        document.look()
        #expect(await desk.until { reads > 0 })
        desk.clock.advance(by: .seconds(2))
        try await Task.sleep(for: .milliseconds(50))
        #expect(tries.withLock { $0 } == 1)
        isFull.withLock { $0 = false }
        desk.clock.advance(by: .seconds(10))
        #expect(await desk.until { desk.text() == "mine" && desk.draft == nil && document.note.failure == nil })
    }

    @Test func `the draft of a window that ended waits for the person`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let first = try await desk.opened()
        first.write("mine")
        desk.held.hold()
        first.save()
        let draft = try #require(desk.draft)
        #expect(!draft.isExpected && draft.base == Draft.Digest(Data("a\r\nb".utf8)))
        // As if it had ended here, halfway through the save.
        first.close()
        try desk.put("min", in: "docs/.nexo-\(desk.id.uuidString.lowercased()).tmp")
        let other = MarkdownDocument(
            id: desk.id, draft.file, project: { [folder = desk.folder] in folder }, draft: draft, drafts: desk.drafts, clock: desk.clock
        )
        #expect(other.note.text?.text == "mine")
        other.look()
        #expect(await desk.until { other.note.other != nil })
        #expect(other.note.conflict == .restored(byAccident: true) && desk.text() == "a\r\nb" && desk.names == ["filters.md"])
        #expect(desk.draft == draft && !other.note.isChangedOutside)
        #expect(other.keepText(seen: try #require(other.note.other?.text)))
        await other.save().value
        #expect(desk.text() == "mine" && desk.draft == nil)
    }

    @Test func `a window that ended just after the save leaves the version before it nowhere`() async throws {
        let desk = try Desk("mine")
        defer { desk.cleanUp() }
        let temporary = "docs/.nexo-\(desk.id.uuidString.lowercased()).tmp", file = try #require(FileReference("docs/filters.md"))
        try desk.put("old", in: temporary)
        let draft = Draft(id: desk.id, file: file, data: Data("mine".utf8), base: .init(Data("old".utf8)))
        try desk.drafts.write(draft)
        let document = try await desk.opened(draft)
        #expect(await desk.until { desk.names == ["filters.md"] && desk.draft == nil })
        #expect(document.note.conflict == nil && document.note.text?.text == "mine")
    }

    @Test func `a draft kept because the file is only to read does not say that the file changed`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let first = try await desk.opened()
        first.write("mine")
        chmod(desk.url().path, 0o400)
        first.isHeld = true
        await first.save().value
        first.close()
        let draft = try #require(desk.draft), second = try await desk.opened(draft)
        #expect(draft.isExpected && second.note.conflict == .restored(byAccident: false) && !second.note.isChangedOutside)
        try desk.put("theirs")
        #expect(await desk.settle { second.note.isChangedOutside } && second.note.conflict == .again)
        let third = try await desk.opened(draft)
        #expect(third.note.conflict == .restored(byAccident: false) && third.note.isChangedOutside)
    }

    @Test(arguments: [("a\rb\nc", "a\n\nc"), ("ab", "a\rb"), ("ab", "\u{FEFF}ab")])
    func `what was saved once is not saved again`(before: String, written: String) async throws {
        let desk = try Desk(before)
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        document.write(written)
        await document.save().value
        let read = try #require(MarkdownText(Data(contentsOf: desk.url())))
        #expect(!document.note.isEdited && document.note.text == read && desk.draft == nil && desk.names == ["filters.md"])
        #expect(await desk.settle { document.note.base?.identity == (try? document.file?.identity()) && desk.clock.waits.isEmpty })
        #expect(read.text.utf8.count { $0 == 0x0A } == written.utf8.count { $0 == 0x0A || $0 == 0x0D })
    }

    /// The file has what this window saved, and beside it is what another program had written just before. `kept` is where that
    /// waits for the person.
    private func interrupted(_ desk: Desk, file: String = "mine", beside: String) throws -> (draft: Draft, kept: String) {
        let temporary = "docs/.nexo-\(desk.id.uuidString.lowercased()).tmp"
        try desk.put(file)
        try desk.put(beside, in: temporary)
        let reference = try #require(FileReference("docs/filters.md"))
        let draft = Draft(id: desk.id, file: reference, data: Data("mine".utf8), base: .init(Data("old".utf8)))
        try desk.drafts.write(draft)
        return (draft, "docs/.nexo-\(desk.id.uuidString.lowercased()).other")
    }

    @Test(arguments: ["theirs", "mi", ""])
    func `what another program wrote as a window ended waits for the person, also in the next ones`(theirs: String) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, kept) = try interrupted(desk, beside: theirs)
        for draft in [draft, nil] {
            let document = try await desk.opened(draft)
            #expect(document.note.conflict == .beside && document.note.other?.text.text == theirs)
            #expect(document.note.isChangedOutside && !document.note.isEdited && desk.draft == nil)
            #expect(desk.text(kept) == theirs && desk.text() == "mine" && desk.names.count == 2)
            document.close()
        }
        let taking = try await desk.opened()
        #expect(taking.takeOther(seen: MarkdownText(theirs)))
        #expect(await desk.until { desk.names == ["filters.md"] } && desk.text() == theirs)
        await taking.save().value
        #expect(taking.note.conflict == nil && taking.note.text?.text == theirs && desk.draft == nil)
    }

    @Test func `an earlier version of what the person was writing is not of another program`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, _) = try interrupted(desk, file: "old", beside: "earlier"), document = try await desk.opened(draft)
        #expect(document.note.conflict == .restored(byAccident: true) && !document.note.isChangedOutside)
        #expect(desk.names == ["filters.md"] && desk.text() == "old" && desk.draft == draft)
    }

    @Test func `the person may leave what another program wrote, and then it is nowhere`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, _) = try interrupted(desk, beside: "theirs"), document = try await desk.opened(draft)
        // They go on writing, and something else happens in the folder.
        #expect(document.write("mine too"))
        try desk.put("other", in: "docs/other.md")
        #expect(await desk.settle { desk.clock.waits.isEmpty || document.note.toSave != nil })
        await document.save().value
        #expect(document.note.conflict == .beside && desk.text() == "mine" && desk.draft != nil)
        #expect(document.keepText(seen: MarkdownText("theirs")))
        await document.save().value
        #expect(await desk.until { desk.names == ["filters.md", "other.md"] } && desk.text() == "mine too")
        #expect(document.note.conflict == nil)
    }

    @Test func `with the person writing and leaving before they choose, what another program wrote is still there`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (first, kept) = try interrupted(desk, beside: "theirs")
        var draft: Draft? = first
        for text in ["mine too", "mine again"] {
            let document = try await desk.opened(draft)
            if document.note.conflict != .beside {
                // The draft comes first, and then the other one.
                #expect(document.keepText(seen: try #require(document.note.other?.text)))
                #expect(await desk.until { document.note.conflict == .beside })
            }
            #expect(document.note.other?.text.text == "theirs" && document.write(text))
            document.isHeld = true
            await document.save().value
            document.close()
            draft = try #require(desk.draft)
            #expect(draft?.data == Data(text.utf8) && desk.text(kept) == "theirs")
        }
        let last = try await desk.opened(draft)
        #expect(desk.text(kept) == "theirs")
        #expect(last.keepText(seen: try #require(last.note.other?.text)))
        #expect(await desk.until { last.note.conflict == .beside } && last.takeOther(seen: MarkdownText("theirs")))
        #expect(await desk.until { desk.names == ["filters.md"] } && desk.text() == "theirs")
    }

    @Test func `with a draft that could not be saved, what another program wrote is still there`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, kept) = try interrupted(desk, file: "later", beside: "theirs")
        desk.writer = { file in
            var file = file
            file.disk.write = { _, _ in throw POSIXError(.ENOSPC) }
            return file
        }
        let document = try await desk.opened(draft)
        #expect(document.keepText(seen: MarkdownText("later")))
        #expect(await desk.until { document.note.failure == .noSpace } && desk.text() == "later")
        document.isHeld = true
        await document.save().value
        document.close()
        desk.writer = { $0 }
        let again = try #require(desk.draft), next = try await desk.opened(again)
        #expect(again.base == .init(Data("later".utf8)) && desk.text(kept) == "theirs")
        #expect(next.keepText(seen: MarkdownText("later")))
        #expect(await desk.until { next.note.conflict == .beside } && desk.text() == "mine")
        #expect(next.note.other?.text.text == "theirs")
    }

    @Test func `a second one waits for the first`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, kept) = try interrupted(desk, beside: "second")
        try desk.put("first", in: kept)
        let document = try await desk.opened(draft)
        #expect(document.note.other?.text.text == "first" && document.keepText(seen: MarkdownText("first")))
        #expect(await desk.until { document.note.other?.text.text == "second" } && desk.text(kept) == "second")
        #expect(document.keepText(seen: MarkdownText("second")))
        #expect(await desk.until { desk.names == ["filters.md"] } && desk.text() == "mine")
    }

    @Test func `with the file changed too, the person decides one thing at a time`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let (draft, kept) = try interrupted(desk, file: "later", beside: "theirs"), document = try await desk.opened(draft)
        #expect(document.note.conflict == .restored(byAccident: true) && document.note.isChangedOutside)
        #expect(document.keepText(seen: MarkdownText("later")))
        #expect(await desk.until { document.note.conflict == .beside } && desk.text() == "mine")
        #expect(document.note.other?.text.text == "theirs" && desk.text(kept) == "theirs")
        #expect(document.keepText(seen: MarkdownText("theirs")))
        #expect(await desk.until { desk.names == ["filters.md"] } && desk.text() == "mine")
    }

    @Test(arguments: [false, true])
    func `a folder that goes away and comes back, as with another branch, is seen without the person`(whole: Bool) async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened(), manager = FileManager.default
        for text in ["one", "two"] {
            try manager.removeItem(atPath: whole ? desk.folder : desk.url("docs").path)
            #expect(await desk.settle { document.note.trouble == .missing })
            try manager.createDirectory(at: desk.url("docs"), withIntermediateDirectories: true)
            try desk.put(text)
            #expect(await desk.settle { document.note.trouble == nil && document.note.text?.text == text })
        }
        #expect(document.note.conflict == nil && desk.draft == nil)
    }

    @Test func `what somebody has with the name of the new version stays, and the file is saved all the same`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened(), temporary = ".nexo-\(desk.id.uuidString.lowercased()).tmp"
        try desk.put("theirs", in: "docs/" + temporary)
        document.write("mine")
        await document.save().value
        #expect(desk.text() == "mine" && desk.text("docs/" + temporary) == "theirs" && desk.names == [temporary, "filters.md"])
        #expect(desk.draft == nil && document.note.failure == nil)
    }

    @Test func `what was being read when the person left the project is not watched`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try desk.document()
        desk.held.hold()
        document.look()
        #expect(await desk.until { desk.held.waiting == 1 })
        document.rest()
        desk.held.letGo()
        #expect(await desk.until { document.note.text != nil })
        try desk.put("theirs")
        try await Task.sleep(for: .milliseconds(50))
        #expect(desk.clock.waits.isEmpty && document.note.text?.text == "a\nb")
    }

    @Test func `one that the person left on purpose is told apart, and stays so until they choose`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let first = try await desk.opened()
        first.write("mine")
        first.isHeld = true
        #expect(!first.write("more") && desk.draft?.isExpected == true)
        first.close()
        let draft = try #require(desk.draft)
        let second = try await desk.opened(draft)
        #expect(second.note.conflict == .restored(byAccident: false))
        await second.save().value
        #expect(desk.draft == draft && desk.text() == "a\r\nb")
        // The person stayed after all.
        let third = try await desk.opened(draft)
        #expect(third.takeOther(seen: try #require(third.note.other?.text)))
        third.write("again")
        third.isHeld = true
        third.isHeld = false
        #expect(desk.draft?.isExpected == false)
    }

    @Test func `a new name is the same file, and never the one of another`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        try desk.put("theirs", in: "docs/other.md")
        document.write("mine")
        #expect(await document.rename(to: "other.md") == .taken)
        #expect(await document.rename(to: "a/b.md") == .badName)
        #expect(document.reference.name == "filters.md" && desk.moves.isEmpty && desk.text("docs/other.md") == "theirs")
        #expect(await document.rename(to: "Filters.md") == nil)
        #expect(desk.moves == ["docs/Filters.md"] && desk.names == ["Filters.md", "other.md"])
        #expect(desk.draft?.file.path == "docs/Filters.md")
        await document.save().value
        #expect(desk.text("docs/Filters.md") == "mine" && desk.draft == nil && desk.names.count == 2)
        // Its changes are still told.
        try desk.put("later", in: "docs/Filters.md")
        #expect(await desk.settle { document.note.text?.text == "later" })
    }

    @Test func `a file that moved is found by what it has, and another one waits for the person`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        let document = try await desk.opened()
        document.write("mine")
        try FileManager.default.moveItem(at: desk.url(), to: desk.url("moved.md"))
        #expect(await desk.settle { document.note.trouble == .missing })
        try desk.put("another", in: "other.md")
        #expect(await document.locate(desk.url("other.md").path) { _, _ in nil } == .other(MarkdownText("another")))
        #expect(document.note.trouble == .missing && document.note.text?.text == "mine" && desk.moves.isEmpty)
        #expect(await document.locate(desk.url("none.md").path) { _, _ in nil } == .failed(.missing))
        #expect(!document.takeCandidate(seen: MarkdownText("another")))
        let known = desk.project
        #expect(await document.locate(desk.url("moved.md").path) { _, _ in known } == .open(known))
        #expect(await document.locate(desk.url("moved.md").path) { _, _ in nil } == .found)
        #expect(desk.moves == ["moved.md"] && document.note.trouble == nil)
        await document.save().value
        #expect(desk.text("moved.md") == "mine" && desk.text("other.md") == "another" && desk.draft == nil)
        // The person takes the other one, after seeing both.
        #expect(await document.locate(desk.url("other.md").path) { _, _ in nil } == .other(MarkdownText("another")))
        #expect(document.takeCandidate(seen: MarkdownText("another")))
        #expect(document.note.text?.text == "another" && desk.moves == ["moved.md", "other.md"])
        await document.save().value
        #expect(desk.text("moved.md") == "mine" && desk.text("other.md") == "another")
    }

    @Test func `a disk that stopped answering holds nothing else`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        desk.held.hold()
        let document = try desk.document()
        document.look()
        document.look()
        #expect(await desk.until { desk.held.waiting == 1 })
        #expect(document.note == MarkdownNote() && !document.mayWrite)
        // The note leaves the canvas before the answer.
        document.close(forgetting: true)
        desk.held.letGo()
        try await Task.sleep(for: .milliseconds(30))
        #expect(document.note == MarkdownNote() && desk.draft == nil)
    }

    @Test func `the file that the person chose is followed to where it really is`() async throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        #expect(symlink(desk.url().path, desk.url("link.md").path) == 0)
        let disk = desk.held.disk, opened = try await disk.open(desk.url("link.md").path, project: desk.folder).get()
        #expect(opened.reference.path == "docs/filters.md" && opened.read.data == Data("a\r\nb".utf8))
        let outside = try await disk.open(desk.url("link.md").path, project: desk.url("docs").path + "/none").get()
        #expect(outside.reference.path == desk.url().path && !outside.reference.isInProject)
    }
}
