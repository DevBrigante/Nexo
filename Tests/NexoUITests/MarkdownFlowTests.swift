import AppKit
@testable import NexoCanvas
@testable import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MarkdownFlowTests {
    // MARK: Opening

    @Test func `a file of the project opens from the list, as it is, and only once`() async throws {
        let desk = try await FileDesk(["filters.md": "# Filters\n\n- by date", "docs/map.md": "Map", "plan.txt": "no"])
        let before = try FileManager.default.attributesOfItem(atPath: desk.url("filters.md").path)
        let list = try await desk.list()
        #expect(Set(list.list.rows.map(\.row.name)) == ["filters.md", "map.md"])
        #expect(list.list.rows.first { $0.row.name == "map.md" }?.row.detail == "docs  ·  Alterado agora")
        try #require(list.list.rows.first { $0.row.name == "filters.md" }).onClick?()
        let file = try await desk.arrive()[0]
        #expect(file.text.string == "# Filters\n\n- by date" && file.name.text == "filters.md" && desk.modal == nil)
        #expect(desk.place(file.elementID) == FileReference("filters.md"))

        // From the list it goes to the one that is there.
        let again = try await desk.list()
        let row = try #require(again.list.rows.first { $0.row.name == "filters.md" })
        #expect(row.row.target == .note(file.elementID) && row.row.detail == "Já aberta  ·  Mostrar no canvas")
        row.onClick?()
        #expect(desk.modal == nil && desk.files.count == 1)

        // By another way to the same file, too.
        let shortcut = desk.url("other.md").path
        try FileManager.default.createSymbolicLink(atPath: shortcut, withDestinationPath: desk.url("filters.md").path)
        desk.choose(shortcut)
        try await desk.list().confirmButton.onClick?()
        try #require(await waitUntil { desk.modal == nil })
        #expect(desk.files.count == 1 && desk.notice == "filters.md já está no canvas.")

        // And with two names on the disk it is still one.
        let twin = desk.url("twin.md").path
        try FileManager.default.linkItem(atPath: desk.url("filters.md").path, toPath: twin)
        desk.choose(twin)
        try await desk.list().confirmButton.onClick?()
        try #require(await waitUntil { desk.modal == nil })
        #expect(desk.files.count == 1)

        let after = try FileManager.default.attributesOfItem(atPath: desk.url("filters.md").path)
        #expect(before[.modificationDate] as? Date == after[.modificationDate] as? Date)
        #expect(before[.systemFileNumber] as? Int == after[.systemFileNumber] as? Int)
    }

    @Test func `another folder may be chosen, and what cannot be a note says why`() async throws {
        let desk = try await FileDesk(["empty/plan.txt": "no", "big.md": String(repeating: "a", count: MarkdownText.byteLimit + 1)])
        try Data([0xFF, 0xFE, 0x00]).write(to: desk.url("strange.md"))
        desk.choose(desk.url("empty").path)
        try await desk.list().confirmButton.onClick?()
        try #require(await waitUntil { (desk.modal as? MarkdownListView)?.empty.text == "Nenhuma nota nesta pasta" })

        for (name, reason) in [
            ("big.md", "big.md tem mais de 1 MB, o limite de uma nota."), ("strange.md", "strange.md não é um texto em UTF-8."),
            ("gone.md", "gone.md não foi encontrado."),
        ] {
            let list = try #require(desk.modal as? MarkdownListView)
            desk.choose(desk.url(name).path)
            list.confirmButton.onClick?()
            try #require(await waitUntil { list.problem.text == reason })
            #expect(desk.modal === list && desk.files.isEmpty)
        }
    }

    @Test func `an answer of the disk that comes after the person gave up opens nothing`() async throws {
        let slow = SlowMarkdown(), desk = try await FileDesk(["a.md": "a"], disk: slow.disk)
        let list = try await desk.list()
        slow.hold()
        list.list.rows[0].onClick?()
        try #require(await waitUntil { slow.waiting > 0 })
        list.backButton.onClick?()
        #expect(desk.modal == nil)
        slow.letGo()
        try await slow.settle()
        #expect(desk.files.isEmpty && desk.modal == nil && desk.notice == nil)
    }

    // MARK: Writing

    @Test func `what the person writes goes to the file, and only that`() async throws {
        let desk = try await FileDesk(["a.md": "\u{FEFF}one\r\ntwo\r\n"]), file = try await desk.open("a.md")
        #expect(file.text.string == "one\ntwo\n")
        file.text.setSelectedRange(NSRange(location: 3, length: 0))
        desk.write("!", in: file)
        #expect(desk.text("a.md") == "\u{FEFF}one\r\ntwo\r\n" && file.state.status.text == "Salvando alterações…")
        try await desk.pause()
        try #require(await waitUntil { desk.text("a.md") == "\u{FEFF}one!\r\ntwo\r\n" })
        try #require(await waitUntil { file.state.status == .init(text: "Salvo neste Mac", tone: .saved) })
        #expect(desk.draft?.drafts.isEmpty == true && file.text.selectedRange().location == 4)
    }

    @Test func `a change from outside comes to the screen, where the person was reading`() async throws {
        let lines = (0..<400).map { "line \($0)" }
        let desk = try await FileDesk(["a.md": lines.joined(separator: "\n")]), file = try await desk.open("a.md")
        let clip = file.paper.scrollView.contentView
        func top() throws -> String {
            let row = try #require(file.text.visibleRows().first)
            return file.text.text(of: row.line)
        }
        file.paper.scroll(by: -2000)
        let reading = try top(), place = (file.text.string as NSString).range(of: "line 150")
        #expect(reading != "line 0")
        file.text.setSelectedRange(place)

        try desk.change("a.md", to: (["new"] + lines).joined(separator: "\n"))
        try #require(await waitUntil { file.text.string.hasPrefix("new\n") })
        #expect(try top() == reading)
        #expect((file.text.string as NSString).substring(with: file.text.selectedRange()) == "line 150")
        #expect(desk.notice == nil && file.state.status.text == "Atualizado do disco agora")

        // It got much shorter than where the person was.
        file.paper.scroll(by: -100_000)
        file.text.setSelectedRange(NSRange(location: (file.text.string as NSString).length, length: 0))
        try desk.change("a.md", to: "short")
        try #require(await waitUntil { file.text.string == "short" })
        desk.layout()
        #expect(file.text.lines.count == 1 && file.text.selectedRange() == NSRange(location: 5, length: 0) && clip.bounds.minY == 0)
        desk.write("er", in: file)
        #expect(file.text.string == "shorter")
        try await desk.pause()
        try #require(await waitUntil { desk.text("a.md") == "shorter" })
    }

    @Test func `with an accent on its way the new text of the disk comes whole`() async throws {
        let desk = try await FileDesk(["a.md": "one\ntwo"]), file = try await desk.open("a.md")
        let end = NSRange(location: NSNotFound, length: 0)
        file.text.setSelectedRange(NSRange(location: 7, length: 0))
        file.text.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: end)
        try await desk.pause()
        try #require(await waitUntil { desk.text("a.md") == "one\ntwo´" })
        try #require(await waitUntil { file.state.status.tone == .saved })
        #expect(file.text.hasMarkedText())
        try desk.change("a.md", to: "1")
        try #require(await waitUntil { file.text.string == "1" })
        #expect(!file.text.hasMarkedText())
    }

    // MARK: Two versions

    /// Something is written here, and then something else in the file.
    private func conflict(_ desk: FileDesk) async throws -> MarkdownFrameView {
        let file = try await desk.open("a.md")
        desk.write("mine ", in: file)
        try desk.change("a.md", to: "theirs")
        try #require(await waitUntil { file.state.note.other != nil })
        return file
    }

    private func compare(_ desk: FileDesk) async throws -> MarkdownCompareView {
        try desk.actOnNotice()
        return try #require(desk.modal as? MarkdownCompareView)
    }

    @Test func `with two versions nothing is written until the person chooses`() async throws {
        let desk = try await FileDesk(["a.md": "old"]), file = try await conflict(desk)
        try await desk.pause()
        #expect(desk.notice == "a.md foi alterado fora do Nexo." && desk.text("a.md") == "theirs")
        #expect(file.text.string == "mine old" && desk.draft?.drafts[file.elementID]?.data == Data("mine old".utf8))
        var card = try await compare(desk)
        #expect(card.mine.text.string == "mine old" && card.disk.text.string == "theirs" && !card.isWarning)

        // What they saw is not what is there anymore.
        try desk.put("theirs again", in: "a.md")
        card.keepButton.onClick?()
        #expect(desk.modal == nil)
        try #require(await waitUntil { file.state.note.other != nil })
        #expect(desk.text("a.md") == "theirs again" && file.text.string == "mine old")

        card = try await compare(desk)
        #expect(card.disk.text.string == "theirs again")
        card.keepButton.onClick?()
        try #require(await waitUntil { desk.text("a.md") == "mine old" })
        try #require(await waitUntil { desk.notice == nil && desk.draft?.drafts.isEmpty == true })
    }

    @Test func `the card follows a file that changes while the person decides`() async throws {
        let desk = try await FileDesk(["a.md": "old"]), file = try await conflict(desk), card = try await compare(desk)
        try desk.change("a.md", to: "third")
        try #require(await waitUntil { card.disk.text.string == "third" })
        #expect(card.isWarning && desk.modal === card && card.title.text == "a.md foi alterado fora do Nexo")
        card.diskButton.onClick?()
        try #require(await waitUntil { file.text.string == "third" })
        #expect(desk.text("a.md") == "third" && desk.modal == nil && desk.notice == nil && desk.draft?.drafts.isEmpty == true)
    }

    @Test func `a file that goes away while the person decides has no version to offer`() async throws {
        let desk = try await FileDesk(["a.md": "old"]), file = try await conflict(desk), card = try await compare(desk)
        try FileManager.default.removeItem(at: desk.url("a.md"))
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .missing })
        #expect(desk.modal !== card && desk.notice == "a.md foi movido ou excluído.")
        #expect(file.text.string == "mine old" && desk.draft?.drafts[file.elementID]?.data == Data("mine old".utf8))
    }

    @Test func `what another program wrote just as a window ended is shown, and gets a file of its own`() async throws {
        let id = UUID(), temporary = ".nexo-\(id.uuidString.lowercased()).tmp"
        let desk = try await FileDesk(["a.md": "mine", temporary: "theirs"], placed: [id: "a.md"])
        let file = try await desk.arrive()[0]
        let kept = ".nexo-\(id.uuidString.lowercased()).other"
        try #require(await waitUntil { desk.notice == "a.md foi alterado fora do Nexo." && desk.text(kept) == "theirs" })
        // It is not left behind without the person knowing.
        try desk.pick(.takeOff, in: file)
        try #require(await waitUntil { desk.modal is MarkdownCompareView })
        let card = try #require(desk.modal as? MarkdownCompareView)
        #expect(card.mine.text.string == "mine" && card.disk.text.string == "theirs")
        #expect(card.disk.name.text == "Outra versão" && card.diskButton.label.text == "Usar outra versão")
        card.confirmButton.onClick?()
        let dialog = try #require(desk.modal as? MarkdownNameDialog)
        dialog.field.text = "other.md"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { desk.text("other.md") == "theirs" && desk.text(kept) == nil })
        #expect(desk.text("a.md") == "mine" && file.text.string == "mine" && desk.notice == "Cópia salva em other.md.")
    }

    @Test func `a copy keeps what the person wrote, and the file what it has`() async throws {
        let desk = try await FileDesk(["a.md": "old", "taken.md": "busy"]), file = try await conflict(desk)
        try await compare(desk).confirmButton.onClick?()
        let dialog = try #require(desk.modal as? MarkdownNameDialog)
        dialog.field.text = "taken.md"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { dialog.nameProblem.text == "Já existe uma nota com esse nome." })
        #expect(desk.text("taken.md") == "busy" && file.text.string == "mine old")
        dialog.field.text = "mine.md"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { desk.text("mine.md") == "mine old" && desk.modal == nil })
        try #require(await waitUntil { file.text.string == "theirs" })
        #expect(desk.text("a.md") == "theirs" && desk.notice == "Rascunho salvo em mine.md." && desk.draft?.drafts.isEmpty == true)
        try desk.actOnNotice()
        #expect(desk.revealed == [desk.url("mine.md").path])
    }

    // MARK: A file that went away

    @Test func `the last text of a file that went away stays, and finds its file again`() async throws {
        let desk = try await FileDesk(["a.md": "text"]), file = try await desk.open("a.md")
        try FileManager.default.moveItem(at: desk.url("a.md"), to: desk.url("b.md"))
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .missing })
        #expect(file.text.string == "text" && desk.notice == "a.md foi movido ou excluído." && desk.text("a.md") == nil)
        try desk.actOnNotice()
        #expect(desk.question == "Onde está a.md?")
        desk.choose(desk.url("b.md").path)
        try desk.answer("Localizar arquivo…")
        try #require(await waitUntil { file.state.note.trouble == nil })
        #expect(desk.place(file.elementID) == FileReference("b.md") && file.name.text == "b.md" && desk.text("a.md") == nil)
        desk.write("a ", in: file)
        try await desk.pause()
        try #require(await waitUntil { desk.text("b.md") == "a text" })
    }

    @Test func `a file that is already on the canvas does not take the place of one that went away`() async throws {
        let desk = try await FileDesk(["a.md": "text", "b.md": "text"]), file = try await desk.open("a.md")
        _ = try await desk.open("b.md")
        try FileManager.default.removeItem(at: desk.url("a.md"))
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .missing })
        try desk.pick(.review, in: file)
        desk.choose(desk.url("b.md").path)
        try desk.answer("Localizar arquivo…")
        try #require(await waitUntil { desk.notice == "b.md já está no canvas." })
        #expect(desk.place(file.elementID) == FileReference("a.md") && file.state.note.trouble == .missing)
    }

    @Test func `another file in its place is only taken after the person sees both`() async throws {
        let desk = try await FileDesk(["a.md": "text", "c.md": "other"]), file = try await desk.open("a.md")
        try FileManager.default.removeItem(at: desk.url("a.md"))
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .missing })
        for isTaken in [false, true] {
            try desk.actOnNotice()
            desk.choose(desk.url("c.md").path)
            try desk.answer("Localizar arquivo…")
            try #require(await waitUntil { desk.question == "O arquivo selecionado é diferente" })
            try desk.answer("Comparar versões")
            let card = try #require(desk.modal as? MarkdownCompareView)
            #expect(card.mine.text.string == "text" && card.disk.text.string == "other" && card.keepButton.isHidden)
            isTaken ? card.diskButton.onClick?() : card.closeButton.onClick?()
            #expect(desk.modal == nil && file.name.text == (isTaken ? "c.md" : "a.md"))
        }
        try #require(await waitUntil { file.text.string == "other" })
        #expect(desk.text("c.md") == "other" && desk.place(file.elementID) == FileReference("c.md"))
    }

    // MARK: Another name

    @Test func `a new name is of the file too, and never the one of another`() async throws {
        let desk = try await FileDesk(["a.md": "text", "b.md": "busy"]), file = try await desk.open("a.md")
        try desk.pick(.rename, in: file)
        let dialog = try #require(desk.modal as? MarkdownNameDialog)
        for (name, problem) in [("", "Digite um nome para a nota."), ("x/y.md", "Use um nome sem barras.")] {
            dialog.field.text = name
            dialog.confirmButton.onClick?()
            #expect(dialog.nameProblem.text == problem && desk.modal === dialog)
        }
        dialog.field.text = "b.md"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { dialog.nameProblem.text == "Já existe uma nota com esse nome." })
        #expect(desk.text("a.md") == "text" && desk.text("b.md") == "busy")
        dialog.field.text = "A.md"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { desk.modal == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder).sorted() == ["A.md", "b.md"])
        #expect(file.name.text == "A.md" && desk.place(file.elementID) == FileReference("A.md"))
    }

    // MARK: A note of Nexo

    @Test func `a note becomes a file, and stays a note`() async throws {
        let desk = try await FileDesk(["buy.md": "busy"])
        let note = try desk.placeLocal(Note(id: UUID(), kind: .tasks, text: "Buy\nbread\nmilk", done: [2]))
        try desk.pick(.saveCopy, in: note)
        let dialog = try #require(desk.modal as? MarkdownNameDialog)
        #expect(dialog.field.text == "buy.md")
        #expect(dialog.help.text == "Alterações futuras ficam apenas na nota local.")
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { !dialog.nameProblem.text.isEmpty })
        dialog.field.text = "Shop"
        dialog.confirmButton.onClick?()
        try #require(await waitUntil { desk.modal == nil })
        #expect(desk.text("buy.md") == "busy" && desk.text("Shop.md")?.contains("- [ ] bread\n- [x] milk") == true)
        #expect(note.note.text == "Buy\nbread\nmilk" && note.note.done == [2] && desk.files.isEmpty)
    }

    @Test func `each kind of note offers what it can do`() async throws {
        let desk = try await FileDesk(["a.md": "text"]), file = try await desk.open("a.md")
        typealias Option = NoteOptionsView.Option
        #expect(Option.all(forFile: file.state).map(\.title) == [
            "Abrir em foco", "Renomear…", "Abrir Markdown…", "Remover do canvas",
        ])
        #expect(Option.all(forFile: nil) == [.openMarkdown, .takeOff])
        #expect(Option.all(for: Note(id: UUID()), withFiles: true).suffix(3) == [.saveCopy, .openMarkdown, .delete])
        #expect(!Option.all(for: Note(id: UUID())).contains(.saveCopy))
        try FileManager.default.removeItem(at: desk.url("a.md"))
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .missing })
        #expect(!Option.all(forFile: file.state).contains(.rename))
    }

    // MARK: Off the canvas

    @Test func `off the canvas the file stays, with the last that was written`() async throws {
        let desk = try await FileDesk(["a.md": "text"]), file = try await desk.open("a.md"), id = file.elementID
        desk.write("my ", in: file)
        try desk.pick(.takeOff, in: file)
        try #require(await waitUntil { desk.files.isEmpty })
        #expect(desk.text("a.md") == "my text" && desk.notice == "a.md saiu do canvas. O arquivo foi mantido.")
        #expect(desk.draft?.drafts.isEmpty == true && desk.question == nil)
        try desk.actOnNotice()
        let back = try await desk.arrive()[0]
        #expect(back.elementID == id && back.text.string == "my text")
    }

    @Test func `what only Nexo has is not lost without a question`() async throws {
        let desk = try await FileDesk(["docs/a.md": "text"]), file = try await desk.open("a.md")
        let docs = desk.url("docs").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: docs)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: docs) }
        desk.write("my ", in: file)
        try desk.pick(.takeOff, in: file)
        try #require(await waitUntil { desk.question == "Remover a.md do canvas?" })
        #expect(desk.files.count == 1 && desk.text("docs/a.md") == "text")
        try desk.answer("Voltar")
        #expect(desk.files.count == 1 && file.text.string == "my text")
        #expect(desk.draft?.drafts[file.elementID]?.data == Data("my text".utf8))

        try desk.pick(.takeOff, in: file)
        try #require(await waitUntil { desk.question != nil })
        try desk.answer("Remover")
        #expect(desk.files.isEmpty && desk.text("docs/a.md") == "text" && desk.draft?.drafts.isEmpty == true)
    }

    @Test func `what is said of a file is what happened to it`() async throws {
        let desk = try await FileDesk(["docs/a.md": "text"]), file = try await desk.open("a.md"), docs = desk.url("docs").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: docs)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: docs) }
        desk.look()
        try #require(await waitUntil { file.state.note.trouble == .denied })
        try desk.pick(.takeOff, in: file)
        try #require(await waitUntil { desk.question == "Remover a.md do canvas?" })
        #expect((desk.modal as? DialogView)?.text.text == "Sem permissão para ler o arquivo.")
        let texts = [MarkdownNote.Trouble.missing, .denied, .tooLarge, .notText, .unreadable].map {
            DialogContent.markdownRemoval("a.md", isEdited: false, $0).text
        }
        #expect(Set(texts).count == 5 && texts.filter { $0 == "O arquivo não foi encontrado." }.count == 1)
    }

    // MARK: The end of a window

    @Test func `after a window that ended without warning the person is asked, and the file waits`() async throws {
        let id = UUID(), reference = try #require(FileReference("a.md"))
        let draft = Draft(id: id, file: reference, data: Data("my text".utf8), base: .init(Data("text".utf8)))
        let desk = try await FileDesk(["a.md": "text"], placed: [id: "a.md"], drafts: [draft])
        let file = try await desk.arrive()[0]
        #expect(file.text.string == "my text")
        try #require(await waitUntil { desk.question == "O Nexo fechou inesperadamente" })
        #expect(desk.text("a.md") == "text")
        // Later is fine, and until then the canvas tells of it.
        try desk.answer("Voltar")
        #expect(desk.notice == "Há um rascunho de a.md que não foi salvo.")
        try desk.actOnNotice()
        #expect(desk.question == "O Nexo fechou inesperadamente")
        try desk.answer("Revisar rascunho")
        let card = try #require(desk.modal as? MarkdownCompareView)
        #expect(card.mine.text.string == "my text" && card.disk.text.string == "text" && card.title.text == "Rascunho de a.md")
        #expect(file.state.status.text == "Há um rascunho que não foi salvo.")
        card.keepButton.onClick?()
        try #require(await waitUntil { desk.text("a.md") == "my text" })
        try #require(await waitUntil { desk.draft?.drafts.isEmpty == true })
    }

    @Test func `a draft without a place in the layout gets one`() async throws {
        let id = UUID(), reference = try #require(FileReference("a.md"))
        let draft = Draft(id: id, file: reference, data: Data("my text".utf8), base: .init(Data("text".utf8)), isExpected: true)
        let desk = try await FileDesk(["a.md": "text"], drafts: [draft]), file = try await desk.arrive()[0]
        #expect(file.elementID == id && file.text.string == "my text" && desk.place(id) == reference)
        #expect(desk.question == nil && desk.notice == "Há um rascunho de a.md que não foi salvo.")
    }

    @Test func `leaving saves the files, and what is late or waits for the person is told apart`() async throws {
        let slow = SlowMarkdown(), desk = try await FileDesk(["a.md": "a", "b.md": "b"], disk: slow.disk)
        let a = try await desk.open("a.md")
        desk.write("1", in: a)
        desk.flow.hold()
        #expect(!a.text.isEditable && desk.draft?.drafts[a.elementID]?.isExpected == true)
        #expect(await desk.flow.save(within: .seconds(1)) == .none)
        #expect(desk.text("a.md") == "1a" && desk.draft?.drafts.isEmpty == true)

        // They stay after all, and the disk stops.
        desk.flow.release()
        #expect(a.text.isEditable)
        desk.look()
        try await slow.settle()
        desk.write("2", in: a)
        slow.hold()
        desk.flow.hold()
        let saving = Task { await desk.flow.save(within: .seconds(1)) }
        try #require(await waitUntil { desk.leaving.waits.contains(.seconds(1)) })
        desk.leaving.advance(by: .seconds(1))
        #expect(await saving.value == .late(["a.md"]) && desk.flow.areDraftsSafe)
        slow.letGo()
        desk.flow.release()
        try #require(await waitUntil { desk.text("a.md") == "12a" })

        let b = try await desk.open("b.md")
        desk.write("3", in: b)
        try desk.change("b.md", to: "theirs")
        try #require(await waitUntil { b.state.note.other != nil })
        desk.flow.hold()
        #expect(await desk.flow.save(within: .seconds(1)) == .undecided(["b.md"]))
        #expect(desk.text("b.md") == "theirs" && desk.draft?.drafts[b.elementID]?.data == Data("3b".utf8))
    }

    @Test func `the next window has what this one could not save, without a question by itself`() async throws {
        let first = try await FileDesk(["a.md": "text"]), file = try await first.open("a.md"), id = file.elementID
        first.write("my ", in: file)
        try first.change("a.md", to: "theirs")
        try #require(await waitUntil { file.state.note.other != nil })
        let next = try await FileDesk(after: first), back = try await next.arrive()[0]
        #expect(back.elementID == id && back.text.string == "my text" && next.text("a.md") == "theirs")
        #expect(next.question == nil && next.notice == "Há um rascunho de a.md que não foi salvo.")
    }

    // MARK: In a card of its own

    @Test func `the card writes in the same file, and follows it`() async throws {
        let desk = try await FileDesk(["a.md": "# A\nsee https://example.com"]), file = try await desk.open("a.md")
        try desk.pick(.review, in: file)
        let card = try #require(desk.modal as? MarkdownEditorView)
        #expect(card.title.text == "a.md" && card.paper.text.string == file.text.string && card.status.text == "Salvo neste Mac")
        card.paper.text.setSelectedRange(NSRange(location: 3, length: 0))
        card.paper.text.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(file.text.string == card.paper.text.string && card.status.text == "Salvando alterações…")
        try await desk.pause()
        try #require(await waitUntil { desk.text("a.md") == "# A!\nsee https://example.com" })
        try #require(await waitUntil { card.status.text == "Salvo neste Mac" })
        card.paper.text.clicked(onLink: URL(string: "https://example.com")!, at: 9)
        #expect(desk.openedLinks == [URL(string: "https://example.com")!])

        desk.write("?", in: file)
        try desk.change("a.md", to: "theirs")
        try #require(await waitUntil { card.status.text == "O arquivo foi alterado fora do Nexo." })
        #expect(card.confirmButton.label.text == "Comparar versões" && !card.confirmButton.isHidden)
        card.confirmButton.onClick?()
        #expect(desk.modal is MarkdownCompareView)
    }

    @Test func `a failure shown after the list is laid out appears inside the card without overlapping the rows`() throws {
        let scene = Scene(), view = MarkdownListView(folder: "app / docs", theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        view.show([MarkdownListView.Row(target: .file("/tmp/a.md"), name: "a.md", detail: "Alterado agora")])
        scene.window.layoutIfNeeded()
        #expect(view.problem.text.isEmpty)

        view.fail("Sem permissão para ler a.md.")
        scene.window.layoutIfNeeded()
        let problem = view.problem.frame
        #expect(problem.width > 0 && problem.height > 0)
        #expect(view.card.bounds.contains(problem))
        #expect(!view.list.frame.intersects(problem) && view.list.frame.maxY <= problem.minY)
        #expect(!problem.intersects(view.confirmButton.frame) && !problem.intersects(view.backButton.frame))
    }

    @Test func `the comparison buttons never overlap in narrow windows for any version kind`() {
        let scene = Scene()
        let sizes = [Metrics.minWindow, CGSize(width: 640, height: 599), CGSize(width: 640, height: 600)]
        let kinds: [MarkdownCompareView.Kind] = [.changed, .draft, .beside, .otherFile]
        for size in sizes {
            scene.window.setContentSize(size)
            for kind in kinds {
                let view = MarkdownCompareView(kind, name: "filtros.md", theme: .light) { _ in }
                view.show(mine: "a", disk: "b", isAgain: false)
                scene.canvas.show(dialog: view)
                scene.window.layoutIfNeeded()
                let shown = [view.backButton, view.keepButton, view.confirmButton].filter { !$0.isHidden }
                for button in shown {
                    #expect(view.card.bounds.contains(button.frame), "\(kind) \(size): \(button.label.text)")
                    #expect(!button.frame.intersects(view.hint.frame), "\(kind) \(size): \(button.label.text)")
                    #expect(button.label.frame.width >= button.label.naturalWidth, "\(kind) \(size): \(button.label.text)")
                }
                for first in shown.indices {
                    for second in (first + 1)..<shown.count {
                        #expect(!shown[first].frame.intersects(shown[second].frame), "\(kind) \(size)")
                    }
                }
            }
        }
    }
}

/// The whole window, up to its last question.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MarkdownQuitTests {
    @Test func `leaving with two versions asks, and the next window still has both`() async throws {
        let desk = try await FileDesk(["a.md": "text"]), file = try await desk.open("a.md"), scene = desk.scene
        desk.write("my ", in: file)
        try desk.change("a.md", to: "theirs")
        try #require(await waitUntil { file.state.note.other != nil })

        var quitting = scene.startQuitting(), dialog = try await scene.dialog("Sair sem salvar a.md?")
        #expect(!file.text.isEditable)
        scene.click(dialog.buttons[0])
        #expect(await quitting.value == false)
        #expect(file.text.isEditable && file.text.string == "my text" && desk.text("a.md") == "theirs")

        quitting = scene.startQuitting()
        dialog = try await scene.dialog("Sair sem salvar a.md?")
        scene.click(dialog.buttons[1])
        #expect(await quitting.value)
        #expect(desk.text("a.md") == "theirs" && desk.draft?.drafts[file.elementID]?.isExpected == true)
        let next = try await FileDesk(after: desk), back = try await next.arrive()[0]
        #expect(back.elementID == file.elementID && next.text("a.md") == "theirs")
        #expect(back.text.string == "my text" && back.state.note.other?.text.text == "theirs" && next.question == nil)
    }

    @Test func `leaving puts in the file what was just written, without a question`() async throws {
        let desk = try await FileDesk(["a.md": "text"]), file = try await desk.open("a.md")
        desk.write("my ", in: file)
        #expect(await desk.scene.controller.quit())
        #expect(desk.text("a.md") == "my text" && desk.draft?.drafts.isEmpty == true)
    }

    @Test func `when the Mac turns off nothing is asked, and the draft has what the disk did not take`() async throws {
        let slow = SlowMarkdown(), desk = try await FileDesk(["a.md": "text"], disk: slow.disk)
        let file = try await desk.open("a.md"), clock = ManualClock()
        desk.scene.controller.environment.systemExitClock = clock
        try await slow.settle()
        slow.hold()
        desk.write("my ", in: file)
        let quitting = Task { await desk.scene.controller.quit(systemExit: true) }
        try #require(await waitUntil { desk.draft?.drafts[file.elementID]?.isExpected == true })
        // The service ends by itself, and only the file is waited for.
        let limit = desk.scene.controller.environment.systemExitLimit
        try #require(await waitUntil { slow.waiting > 0 && clock.waits.contains(limit) })
        clock.advance(by: limit)
        #expect(await quitting.value && desk.question == nil && desk.text("a.md") == "text")
        slow.letGo()
    }

    @Test func `when the Mac turns off as an update is saving, a draft has what was just written`() async throws {
        let engine = TestUpdater(), slow = SlowMarkdown()
        engine.history.automatic = false
        let desk = try await FileDesk(["a.md": "text"], disk: slow.disk, updates: engine.flow), controller = desk.scene.controller
        defer {
            slow.letGo()
            controller.shutDown()
            engine.clean()
        }
        let file = try await desk.open("a.md")
        try await slow.settle()
        slow.hold()
        let edit = ContinuousClock.now
        engine.flow.now = { edit }
        desk.write("my ", in: file)
        engine.flow.runMenu()
        desk.scene.click(try await desk.scene.dialog("Nexo 1.2 disponível").confirmButton)
        // With a recent edit the update waits for the person to start the installation.
        let ready = try await desk.scene.notice("O Nexo 1.2 está pronto para instalar.")
        desk.scene.click(try #require(ready.button))
        // The update waits for the file, and the Mac does not wait for the update.
        try #require(await waitUntil { slow.waiting > 0 && desk.leaving.waits.contains(.seconds(2)) })
        try #require(engine.flow.isEnding)
        controller.environment.systemExitLimit = .zero
        #expect(await controller.quit(systemExit: true) && desk.text("a.md") == "text" && engine.installed.isEmpty)
        let draft = try #require(desk.draft?.drafts[file.elementID])
        #expect(draft.data == Data("my text".utf8) && draft.isExpected)
    }

    @Test func `Delete removes a selected Markdown frame from the canvas while keeping its file on disk`() async throws {
        let desk = try await FileDesk(["a.md": "hello"]), file = try await desk.open("a.md")
        desk.scene.esc()
        #expect(!file.isFocused && file.isSelected && desk.scene.window.firstResponder === desk.scene.canvas)

        desk.scene.key("\u{7F}", code: 51)
        try #require(await waitUntil { desk.files.isEmpty })
        #expect(FileManager.default.fileExists(atPath: desk.url("a.md").path))
        #expect(desk.text("a.md") == "hello")
        #expect(desk.notice == "a.md saiu do canvas. O arquivo foi mantido.")
    }
}

/// A disk that answers when the test says so.
final class SlowMarkdown: Sendable {
    private let state = Mutex<(isHeld: Bool, waiting: [@Sendable () -> Void])>((false, []))
    private let running = Mutex(0)
    var waiting: Int { state.withLock { $0.waiting.count } }

    var disk: MarkdownDisk {
        var disk = MarkdownDisk()
        disk.run = { queue, work in
            self.running.withLock { $0 += 1 }
            let counted: @Sendable () -> Void = {
                work()
                self.running.withLock { $0 -= 1 }
            }
            let isHeld = self.state.withLock { state in
                if state.isHeld { state.waiting.append(counted) }
                return state.isHeld
            }
            if !isHeld { queue.async(execute: counted) }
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

    /// Everything that was asked has an answer, and whoever asked went on.
    @MainActor
    func settle() async throws {
        try #require(await waitUntil { self.running.withLock { $0 } == 0 })
        for _ in 0..<20 { await Task.yield() }
    }
}
