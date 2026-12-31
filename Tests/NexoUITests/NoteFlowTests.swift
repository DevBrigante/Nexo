import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

private final class FakeMacNotifications: MacNotifications {
    var allows = true
    private(set) var questions = 0
    private(set) var titles: [String] = []

    func allow() async -> Bool {
        questions += 1
        return allows
    }

    var onPost: (() -> Void)?

    func post(title: String) {
        titles.append(title)
        onPost?()
    }
}

/// The disk answers only when the test says so.
private actor SlowDisk {
    private var isSlow = true
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func read(_ read: @Sendable () -> NotesReading) async -> NotesReading {
        if isSlow { await withCheckedContinuation { waiting.append($0) } }
        return read()
    }

    func answer() {
        isSlow = false
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// What comes next is another thing that the person did. The undo itself closes the group when the turn of the run loop ends, and
/// takes nothing else in that turn if the test closes it before.
@MainActor
private func pause(_ history: UndoManager) async throws {
    await withCheckedContinuation { next in RunLoop.main.perform { next.resume() } }
    try #require(await waitUntil { history.groupingLevel == 0 })
}

/// A window with the notes of the app, and with clocks that only the test moves.
@MainActor
private final class NoteDesk {
    let scene: Scene
    let mac = FakeMacNotifications()
    let saving = ManualClock(), waiting = ManualClock()
    private(set) var openedLinks: [URL] = []
    static let zone = TimeZone(identifier: "America/Sao_Paulo")!
    var zone = NoteDesk.zone
    /// A Monday, at 10:00 in `zone`.
    var now = Date(timeIntervalSince1970: 1_799_067_600)
    static let area = CGRect(x: 300, y: 200, width: 320, height: 240)

    /// With `previous`, it closes and this one opens on the same files, `later` seconds after. `written` is what the disk of a
    /// new one has. It comes with everything read, unless the disk is slow.
    init(
        after previous: NoteDesk? = nil, later: TimeInterval = 0, projects: [Workspace]? = nil,
        written: [(project: UUID, note: Note)] = [], disk: SlowDisk? = nil
    ) async {
        previous?.scene.controller.shutDown()
        if let previous {
            now = previous.now.addingTimeInterval(later)
            scene = Scene(service: previous.scene.service, base: previous.scene.base, elementTypes: [NoteFrameView.type])
        } else {
            scene = Scene(
                projects: projects ?? [Workspace(id: Scene.project, folder: Scene.home)], elementTypes: [NoteFrameView.type]
            )
        }
        for (project, note) in written { try! NotesFolder(base: scene.base, project: project).write(note) }
        if let disk { scene.controller.environment.readNotes = { await disk.read($0) } }
        scene.controller.environment.noteSaveClock = saving
        scene.controller.environment.reminderClock = waiting
        scene.controller.environment.macNotifications = mac
        scene.controller.environment.now = { [weak self] in self?.now ?? .distantPast }
        scene.controller.environment.timeZone = { [weak self] in self?.zone ?? .gmt }
        scene.controller.environment.openLink = { [weak self] in
            self?.openedLinks.append($0)
            return true
        }
        await scene.controller.start()
        if disk == nil { _ = await waitUntil { !self.scene.controller.notes.isReading } }
    }

    var notes: [NoteFrameView] { scene.canvas.elementViews.compactMap { $0 as? NoteFrameView } }
    /// Whether the next stroke is a note.
    var isDrawing: Bool { scene.canvas.tool == NoteFrameView.element }
    func pickTool() { scene.pickTool(NoteFrameView.element) }
    var due: DueReminderView? { scene.canvas.dueReminder }
    var wall: WallTime { WallTime(now, in: zone) }
    var folder: NotesFolder { NotesFolder(base: scene.base, project: Scene.project) }
    var notice: String? { scene.canvas.notice?.text.text }

    func onDisk(_ id: UUID) -> Note? {
        if case .current(let note) = folder.read(id) { note } else { nil }
    }

    /// With the button and the pointer, as the person does.
    @discardableResult
    func draw(_ area: CGRect = NoteDesk.area) throws -> NoteFrameView {
        pickTool()
        scene.mouse(.leftMouseDown, area.minX, area.minY)
        scene.mouse(.leftMouseDragged, area.maxX, area.maxY)
        scene.mouse(.leftMouseUp, area.maxX, area.maxY)
        scene.window.layoutIfNeeded()
        return try #require(notes.last)
    }

    func write(_ text: String, in note: NoteFrameView) {
        note.text.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        scene.window.layoutIfNeeded()
    }

    /// From the dots of the note.
    func pick(_ option: NoteOptionsView.Option, in note: NoteFrameView) throws {
        note.dotsButton.onClick?()
        let options = try #require(scene.canvas.modal as? NoteOptionsView)
        try #require(options.rows.first { $0.option == option }).onClick?()
        scene.window.layoutIfNeeded()
    }

    func actOnNotice() throws {
        try #require(scene.canvas.notice?.button).onClick?()
        scene.window.layoutIfNeeded()
    }

    var reminderDialog: ReminderDialog? { scene.canvas.modal as? ReminderDialog }

    /// The form is open, and gets this time.
    func remind(in minutes: Int) throws {
        let dialog = try #require(reminderDialog), time = wall.adding(minutes: minutes)
        dialog.day.text = ReminderText.day(time, now: wall)
        dialog.time.text = ReminderText.time(time)
        dialog.confirmButton.onClick?()
        try #require(reminderDialog == nil)
    }

    /// The clock on the wall goes on, or back, and the window looks at it again.
    func pass(minutes: Double) {
        now.addTimeInterval(minutes * 60)
        scene.controller.notes.checkReminders()
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct NoteFlowTests {
    // MARK: On the canvas

    @Test func `a note is born from a stroke, with its size, and a click makes none`() async throws {
        let desk = await NoteDesk(), scene = desk.scene
        scene.click(at: Scene.icon)
        let items = try #require(scene.canvas.createMenu).items
        #expect(items.map(\.text.text) == ["Terminal", "Nota", "Cabo", "Worktree"] && items[1].isEnabled)
        scene.click(items[1])
        #expect(desk.isDrawing && scene.canvas.createButton.accessibilityValue() as? String == "Nota")
        scene.click(at: CGPoint(x: 400, y: 400))
        #expect(desk.notes.isEmpty)
        if scene.canvas.isToolActive { desk.pickTool() }
        // The one of the terminal is above it.
        for isOn in [true, false] {
            scene.pickTool()
            #expect((scene.canvas.tool == .terminal) == isOn && !desk.isDrawing)
        }

        let note = try desk.draw()
        #expect(desk.notes.count == 1 && note.isFocused && scene.window.firstResponder === note.text)
        #expect(scene.canvas.convert(note.bounds, from: note) == NoteDesk.area && !desk.isDrawing)
        #expect(note.name.text == "Sem título" && !note.paper.placeholder.isHidden)
        // Nothing for the service, and nothing on the disk before there is something to keep.
        #expect(scene.service.shells.isEmpty && scene.controller.notes.save() && desk.folder.ids() == [])
    }

    @Test func `the layout has the place of a note, and never its text`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("segredo", in: note)
        #expect(desk.scene.controller.notes.save())
        let layout = try String(contentsOf: desk.scene.json, encoding: .utf8)
        #expect(layout.contains(note.elementID.uuidString) && !layout.contains("segredo"))
        #expect(desk.onDisk(note.elementID)?.text == "segredo")
    }

    @Test func `the tools of a note show only while the keyboard is in it`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        #expect(desk.scene.canvas.elementTools === note.tools)
        #expect(note.tools.frame.minY >= NoteDesk.area.maxY && desk.scene.canvas.desk.contains(note.tools.frame))
        desk.scene.esc()
        #expect(desk.scene.canvas.elementTools == nil && !note.isFocused && note.isSelected)
    }

    // MARK: Text

    @Test func `what is written goes to the disk after a pause, and comes back`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Antes de publicar", in: note)
        #expect(desk.onDisk(note.elementID) == nil && note.name.text == "Nota" && note.paper.placeholder.isHidden)
        try #require(await waitUntil { desk.saving.waits == [.seconds(1), .seconds(5)] })
        desk.saving.advance(by: .seconds(1))
        try #require(await waitUntil { desk.onDisk(note.elementID)?.text == "Antes de publicar" })

        // Closing does not wait for the pause.
        desk.write("\nRevisar", in: note)
        let again = await NoteDesk(after: desk)
        #expect(again.notes.map(\.text.string) == ["Antes de publicar\nRevisar"])
    }

    @Test func `who never stops writing has it on the disk every five seconds`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        for letter in 0...5 {
            desk.write("\(letter)", in: note)
            // The pause starts again with each one, and the limit does not.
            let left = Duration.milliseconds(5000 - letter * 900)
            try #require(await waitUntil { desk.saving.waits == [.seconds(1), left].sorted() })
            #expect(desk.onDisk(note.elementID) == nil)
            if letter < 5 { desk.saving.advance(by: .milliseconds(900)) }
        }
        desk.saving.advance(by: .milliseconds(500))
        #expect(await waitUntil { desk.onDisk(note.elementID)?.text == "012345" })
    }

    // MARK: Reading

    @Test func `a slow disk holds only its notes, which are not empty nor may be written`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), id = note.elementID, disk = SlowDisk()
        desk.write("um", in: note)
        // One of them lost its place.
        let lost = Note(id: UUID(), text: "perdida")
        let again = await NoteDesk(after: desk, written: [(Scene.project, lost)], disk: disk)
        let waiting = try #require(again.notes.first), before = again.scene.controller.notes
        #expect(again.notes.count == 1 && waiting.problem == .notReadYet && !waiting.text.isEditable)
        let hint = waiting.paper.placeholder
        #expect(hint.text == "Abrindo a nota…" && !hint.isHidden && hint.color == Tokens.of(.light).noteFaint.ns)
        #expect(waiting.paper.message.isHidden && waiting.dotsButton.isHidden)
        again.write("por cima", in: waiting)
        waiting.onAction?(.write("por cima"))
        #expect(before.save() && again.onDisk(id)?.text == "um" && again.notice == nil)
        // The terminals do not wait for it.
        try await again.scene.open(at: 650, 450)

        await disk.answer()
        try #require(await waitUntil { !before.isReading })
        #expect(hint.isHidden && hint.text == "Escreva uma nota…")
        #expect(waiting.problem == nil && waiting.text.string == "um" && waiting.text.isEditable && again.notes.count == 2)
        #expect(Set(again.notes.map(\.text.string)) == ["um", "perdida"])
    }

    @Test(arguments: [true, false])
    func `a search that was open finds the notes when the disk answers`(isReadable: Bool) async throws {
        let first = await NoteDesk(), note = try first.draw(), id = note.elementID, disk = SlowDisk()
        first.write("Compras\npapel", in: note)
        first.scene.controller.shutDown()
        let file = first.scene.base.appending(
            path: "notes/\(Scene.project.uuidString.lowercased())/\(id.uuidString.lowercased()).json"
        )
        if !isReadable {
            try Data("{".utf8).write(to: file)
            try? FileManager.default.removeItem(at: URL(filePath: file.path + ".previous"))
        }
        let desk = await NoteDesk(after: first, disk: disk), scene = desk.scene
        try #require(scene.controller.openSearchPanel())
        let panel = try #require(scene.canvas.searchPanel)
        func titles() -> [String] { panel.model.items.filter { $0.target == .element(id) }.map(\.title) }
        #expect(titles() == ["Nota sendo aberta"])
        await disk.answer()
        try #require(await waitUntil { !scene.controller.notes.isReading })
        #expect(scene.canvas.searchPanel === panel && titles() == [isReadable ? "Compras" : "Nota que não pôde ser lida"])
        panel.model.query = "papel"
        #expect(panel.model.results.map(\.target) == (isReadable ? [.element(id)] : []))
    }

    @Test func `the app may leave before the disk answers`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), id = note.elementID, disk = SlowDisk()
        desk.write("um", in: note)
        let again = await NoteDesk(after: desk, disk: disk)
        let waiting = try #require(again.notes.first), notes = again.scene.controller.notes
        #expect(await again.scene.controller.quit())
        try #require(notes.isReading)
        await disk.answer()
        // The late answer comes all the way, and nobody is there for it.
        try #require(await waitUntil { !notes.isReading })
        #expect(waiting.problem == .notReadYet && waiting.text.string.isEmpty && again.onDisk(id)?.text == "um")
    }

    @Test func `each project has its notes, and tells of its reminders from the other one`() async throws {
        let other = Workspace(id: UUID(), folder: "/private/var"), start = Date(timeIntervalSince1970: 1_799_067_600)
        let reminder = NoteReminder(at: WallTime(start, in: NoteDesk.zone).adding(minutes: 10), alsoOnMac: true)
        let far = Note(id: UUID(), kind: .reminder, text: "Longe", reminder: reminder)
        let desk = await NoteDesk(
            projects: [Workspace(id: Scene.project, folder: Scene.home), other], written: [(other.id, far)]
        )
        let near = try desk.draw(), notes = desk.scene.controller.notes
        desk.write("Perto", in: near)
        desk.pass(minutes: 10)
        #expect(desk.mac.titles == ["Longe"] && desk.due?.content.note == far.id && desk.notes.count == 1)
        #expect(desk.due?.content.place.hasPrefix("var") == true)

        await desk.scene.controller.enter(other.id)
        try #require(await waitUntil { desk.notes.map(\.elementID) == [far.id] })
        let shown = try #require(desk.notes.first)
        #expect(shown.text.string == "Longe" && shown.note.reminder?.wasTold == true)
        shown.onAction?(.write("Longe daqui"))
        #expect(notes.save())
        let folder = NotesFolder(base: desk.scene.base, project: other.id)
        #expect(folder.ids() == [far.id] && desk.folder.ids() == [near.elementID])
        if case .current(let note) = folder.read(far.id) { #expect(note.text == "Longe daqui") } else { Issue.record("not there") }
        #expect(desk.onDisk(near.elementID)?.text == "Perto")
    }

    /// As when somebody copies the files of one to the other. The folders have the same name too.
    @Test func `a note with the same id in two projects is two notes`() async throws {
        let start = Date(timeIntervalSince1970: 1_799_067_600), time = WallTime(start, in: NoteDesk.zone).adding(minutes: 10)
        let projects = ["/private/var", "/var"].map { Workspace(id: UUID(), folder: $0) }, id = UUID()
        let note = Note(id: id, kind: .reminder, text: "Ligar", reminder: NoteReminder(at: time, alsoOnMac: true))
        let desk = await NoteDesk(projects: projects, written: projects.map { ($0.id, note) })
        try #require(await waitUntil { desk.notes.count == 1 })
        let shown = try #require(desk.notes.first), here = try #require(shown.project)
        let there = projects.map(\.id).first { $0 != here }
        func onDisk(_ project: UUID?) -> Note? {
            let folder = project.map { NotesFolder(base: desk.scene.base, project: $0) }
            return if case .current(let note)? = folder?.read(id) { note } else { nil }
        }
        desk.write(" para a gráfica", in: shown)
        desk.pass(minutes: 10)
        #expect(shown.note.text != "Ligar" && desk.mac.titles.count == 2)
        // One card after the other, each one of its own project.
        var answered: [UUID] = []
        for _ in projects {
            let card = try #require(desk.due), before = shown.note
            answered.append(card.content.project)
            card.doneButton.onClick?()
            #expect(shown.note.text == before.text && shown.text.string == before.text)
            #expect((shown.note.reminder == nil) == answered.contains(here))
        }
        #expect(desk.due == nil && Set(answered) == Set(projects.map(\.id)))
        #expect(desk.scene.controller.notes.save())
        #expect(onDisk(here)?.text == shown.note.text && onDisk(there)?.text == "Ligar" && onDisk(there)?.reminder == nil)
    }

    @Test func `two reminders of the same minute are both told, and answered one after the other`() async throws {
        let start = Date(timeIntervalSince1970: 1_799_067_600), time = WallTime(start, in: NoteDesk.zone).adding(minutes: 10)
        let both = ["Um", "Dois"].map {
            Note(id: UUID(), kind: .reminder, text: $0, reminder: NoteReminder(at: time, alsoOnMac: true))
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let desk = await NoteDesk(written: both.map { (Scene.project, $0) })
        desk.pass(minutes: 10)
        #expect(desk.mac.titles == both.map(\.text) && desk.due?.content.note == both[0].id)
        try #require(desk.due).doneButton.onClick?()
        #expect(desk.due?.content.note == both[1].id)
        try #require(desk.due).doneButton.onClick?()
        #expect(desk.due == nil && desk.mac.titles.count == 2)
        #expect(both.allSatisfy { desk.onDisk($0.id)?.text == $0.text && desk.onDisk($0.id)?.reminder == nil })
    }

    @Test func `a due reminder does not take or accept keyboard focus from the active terminal`() async throws {
        let start = Date(timeIntervalSince1970: 1_799_067_600), time = WallTime(start, in: NoteDesk.zone).adding(minutes: 10)
        let note = Note(id: UUID(), kind: .reminder, text: "Ligar para a gráfica", reminder: NoteReminder(at: time))
        let desk = await NoteDesk(written: [(Scene.project, note)])
        try await desk.scene.open(at: 650, 450)
        let terminal = try #require(desk.scene.canvas.frameViews.first)
        terminal.takeKeyboard()
        try #require(terminal.isFocused)

        desk.pass(minutes: 10)
        let due = try #require(desk.due)
        #expect(terminal.isFocused)
        for button in [due.laterButton, due.doneButton] {
            #expect(!button.takesKeyboard && !button.acceptsFirstResponder)
        }
        #expect(terminal.isFocused)
    }

    @Test func `what is pasted is only letters, and one that does not fit changes nothing`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.scene.clipboard.text = "um\r\ndois\u{07}"
        note.text.paste(nil)
        #expect(note.text.string == "um\ndois")
        #expect(note.text.readablePasteboardTypes == [.string])
        desk.scene.clipboard.text = String(repeating: "x", count: Note.byteLimit)
        note.text.paste(nil)
        #expect(note.text.string == "um\ndois" && note.note.text == "um\ndois")
        #expect(desk.notice?.hasPrefix("Esta nota chegou ao limite") == true)
    }

    @Test func `the undo of the menu is of the text while the keyboard is in it`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("um", in: note)
        desk.scene.window.undoLayout(nil)
        #expect(note.text.string == "" && note.note.text == "" && desk.notes.count == 1)
        desk.scene.window.redoLayout(nil)
        #expect(note.text.string == "um" && note.note.text == "um")
    }

    @Test func `a link shows where it goes, and opens only with a click`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Ver\nhttps://example.com/a e file:///tmp/a", in: note)
        let storage = try #require(note.text.textStorage), text = storage.string as NSString
        let link = text.range(of: "https://example.com/a").location, file = text.range(of: "file:").location
        let url = try #require(storage.attribute(.link, at: link, effectiveRange: nil) as? URL)
        #expect(storage.attribute(.toolTip, at: link, effectiveRange: nil) as? String == "https://example.com/a")
        #expect(storage.attribute(.link, at: file, effectiveRange: nil) == nil && desk.openedLinks.isEmpty)
        note.text.clicked(onLink: url, at: link)
        #expect(desk.openedLinks == [url])
    }

    @Test(arguments: Theme.allCases)
    func `selected text has one color, and a link keeps its line`(theme: Theme) async throws {
        let desk = await NoteDesk(), note = try desk.draw(), tokens = Tokens.of(theme)
        desk.write("Ver\nhttps://example.com/a", in: note)
        note.apply(theme)
        let selected = note.text.selectedTextAttributes, storage = try #require(note.text.textStorage)
        #expect(selected[.foregroundColor] as? NSColor == tokens.noteText.ns)
        #expect(selected[.backgroundColor] as? NSColor == tokens.noteSelection.ns)
        // These would go over the ones of the selection.
        #expect(note.text.linkTextAttributes?[.foregroundColor] == nil && selected[.underlineStyle] == nil)
        let link = storage.attributes(at: 4, effectiveRange: nil)
        #expect(link[.foregroundColor] as? NSColor == tokens.noteLink.ns)
        #expect(link[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue)
        #expect(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil)
    }

    // MARK: Tasks

    @Test func `a list counts its tasks, tells when all are done, and may take that back`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Publicar\num\ndois", in: note)
        note.tools.buttons[1].onClick?()
        desk.scene.window.layoutIfNeeded()
        #expect(note.note.kind == .tasks && note.name.text == "Tarefas" && note.text.string == "Publicar\num\ndois")
        #expect(note.paper.boxes.count == 2 && note.paper.count.text == "0 / 2")
        #expect(note.paper.boxes.map { $0.accessibilityLabel() } == ["um", "dois"])
        for i in 0...1 { note.paper.boxes[i].onClick?() }
        #expect(note.note.done == [1, 2] && note.paper.count.text == "2 / 2" && note.paper.boxes.allSatisfy(\.isDone))
        #expect(desk.notice == ReminderText.allDone(2))
        try desk.actOnNotice()
        #expect(note.note.done == [1])

        // The marks wait for the list to come back.
        try desk.pick(.convert(to: .text), in: note)
        #expect(note.paper.boxes.isEmpty && note.note.done == [1])
        try desk.pick(.convert(to: .tasks), in: note)
        #expect(note.paper.boxes.map(\.isDone) == [true, false])
    }

    @Test func `the button of the list starts a new line, and Command Return marks the one with the keyboard`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Lista\num", in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        note.paper.addButton.onClick?()
        #expect(note.text.string == "Lista\num\n" && note.text.currentLine == 2)
        // The empty one has a box to show where the task goes, which does nothing yet.
        #expect(note.paper.boxes.map(\.isEnabled) == [true, false])
        desk.write("dois", in: note)
        desk.scene.window.toggleNoteTask(nil)
        #expect(note.note.done == [2])
    }

    @Test func `a task that was emptied loses its mark, and the undo brings back both`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), history = try #require(note.text.undoManager)
        desk.write("Lista\num", in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        try #require(note.paper.boxes.first).onClick?()
        try #require(note.note.done == [1])
        for selected in [NSRange(location: 6, length: 2), NSRange(location: 8, length: 0)] {
            note.text.setSelectedRange(selected)
            // One letter at a time when nothing is selected.
            for _ in 0..<(selected.length > 0 ? 1 : 2) {
                try await pause(history)
                note.text.deleteBackward(nil)
            }
            #expect(note.text.string == "Lista\n" && note.note.done.isEmpty)
            try await pause(history)
            history.undo()
            #expect(!note.text.isBlank(1) && note.note.done == [1])
            try await pause(history)
            history.redo()
            #expect(note.text.isBlank(1) && note.note.done.isEmpty)
            try await pause(history)
            while note.text.string != "Lista\num", history.canUndo { history.undo() }
            #expect(note.note.done == [1])
        }
    }

    @Test func `among tasks that say the same, the mark stays with the one it was put on, there and back`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), history = try #require(note.text.undoManager)
        desk.write("T\nx\nx", in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        try #require(note.paper.boxes.first).onClick?()
        try #require(note.note.done == [1])
        desk.scene.clipboard.text = "x\nx\n"
        let changes: [(place: NSRange, does: () -> Void, text: String, done: Set<Int>)] = [
            (NSRange(location: 2, length: 2), { note.text.deleteBackward(nil) }, "T\nx", []),
            (NSRange(location: 4, length: 1), { note.text.deleteBackward(nil) }, "T\nx\n", [1]),
            (NSRange(location: 2, length: 0), { note.text.insertNewline(nil) }, "T\n\nx\nx", [2]),
            (NSRange(location: 2, length: 0), { note.text.paste(nil) }, "T\nx\nx\nx\nx", [3]),
            (NSRange(location: 4, length: 0), { note.text.paste(nil) }, "T\nx\nx\nx\nx", [1]),
        ]
        for change in changes {
            try await pause(history)
            note.text.setSelectedRange(change.place)
            change.does()
            #expect(note.note.text == change.text && note.note.done == change.done)
            try await pause(history)
            history.undo()
            #expect(note.note.text == "T\nx\nx" && note.note.done == [1])
            try await pause(history)
            history.redo()
            #expect(note.note.text == change.text && note.note.done == change.done)
            try await pause(history)
            history.undo()
            #expect(note.note.text == "T\nx\nx" && note.note.done == [1])
        }
    }

    @Test func `a list that gets much shorter while it is scrolled has the boxes of what is left`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), history = try #require(note.text.undoManager)
        let short = "Lista\ntarefa 1\ntarefa 2", long = "Lista\n" + (1...60).map { "tarefa \($0)" }.joined(separator: "\n")
        desk.write(long, in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        let start = (short as NSString).length, end = (long as NSString).length
        func scrollToEnd() { note.text.scrollRangeToVisible(NSRange(location: end, length: 0)) }
        scrollToEnd()
        try #require(note.text.visibleRect.minY > 0)
        try await pause(history)
        note.text.setSelectedRange(NSRange(location: start, length: end - start))
        note.text.deleteBackward(nil)
        #expect(note.note.text == short && note.paper.boxes.count == 2)
        try await pause(history)
        history.undo()
        #expect(note.note.text == long && !note.paper.boxes.isEmpty)
        // Also when the change does not come from the keyboard.
        scrollToEnd()
        try #require(note.text.visibleRect.minY > 0)
        note.paper.show(Note(id: note.note.id, kind: .tasks, text: short), problem: nil)
        // The window lays it out before it draws.
        note.paper.layoutSubtreeIfNeeded()
        #expect(note.text.string == short && note.paper.boxes.count == 2)
    }

    enum WayIn: CaseIterable { case newLine, text, click }

    @Test(arguments: WayIn.allCases)
    func `a terminal that takes time to open does not take the keyboard of a note`(way: WayIn) async throws {
        let desk = await NoteDesk(), note = try desk.draw(), scene = desk.scene
        desk.write("Lista\num", in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        scene.click(at: Scene.empty)
        try #require(!note.isFocused)
        scene.service.holdsOpening = true
        scene.drawArea(CGRect(x: 650, y: 450, width: 300, height: 200))
        switch way {
        case .newLine: note.paper.addButton.onClick?()
        // As VoiceOver does.
        case .text: scene.window.makeFirstResponder(note.text)
        case .click: note.text.onClick?()
        }
        #expect(note.isFocused && scene.window.firstResponder === note.text)
        scene.service.gate.signal()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(note.isFocused && scene.window.firstResponder === note.text)
        #expect(scene.canvas.frameViews.filter(\.isFocused).isEmpty)
        desk.write("dois", in: note)
        #expect(note.note.text.contains("dois") && scene.service.shells.map(\.typed) == [""])
    }

    /// Nothing but the keys says where the person wants to go on.
    @Test(arguments: [true, false])
    func `whoever goes on typing keeps the keyboard when a terminal opens`(inNote: Bool) async throws {
        let desk = await NoteDesk(), scene = desk.scene, first = try await scene.open(at: 100, 100)
        let note = try desk.draw(CGRect(x: 700, y: 100, width: 320, height: 240)), shell = try #require(scene.service.shells.last)
        if !inNote { scene.click(first.surface) }
        scene.key("a")
        scene.service.holdsOpening = true
        scene.drawArea(CGRect(x: 650, y: 500, width: 300, height: 200))
        scene.key("b")
        scene.service.gate.signal()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        scene.key("c")
        #expect(note.isFocused == inNote && first.isFocused != inNote)
        #expect(note.text.string == (inNote ? "abc" : "") && note.note.text == note.text.string)
        // What was typed before would have arrived first.
        for frameView in scene.canvas.frameViews {
            scene.click(frameView.surface)
            scene.key("z")
        }
        let shells = scene.service.shells
        #expect(await waitUntil { shells.allSatisfy { $0.typed.hasSuffix("z") } })
        #expect(shell.typed == (inNote ? "z" : "abcz") && shells.filter { $0 !== shell }.map(\.typed) == ["z"])
    }

    @Test func `the count starts at the same place until it no longer fits there`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), width = NoteDesk.area.width
        desk.write((0...12).map(String.init).joined(separator: "\n"), in: note)
        try desk.pick(.convert(to: .tasks), in: note)
        let count = note.paper.count
        #expect(count.text == "0 / 12" && count.frame.minX == min(width - 60, width - 20 - count.naturalWidth))
        #expect(note.paper.addButton.frame.maxX <= count.frame.minX)
        note.paper.text.selectAll(nil)
        desk.write("Lista\num\ndois\ntrês", in: note)
        #expect(count.text == "0 / 3" && count.frame.minX == min(width - 60, width - 20 - count.naturalWidth))
    }

    @Test func `the menu bar marks a task only from a line that is one`() async throws {
        let menu = try #require(NexoApp.menu(hasNotes: true).item(withTitle: "Nota")?.submenu)
        let item = try #require(menu.item(withTitle: "Marcar ou desmarcar tarefa"))
        #expect(item.keyEquivalent == "\r" && item.keyEquivalentModifierMask == .command)
        let desk = await NoteDesk(), note = try desk.draw(), window = desk.scene.window
        desk.write("Lista\num", in: note)
        #expect(!window.validateMenuItem(item))
        try desk.pick(.convert(to: .tasks), in: note)
        window.makeFirstResponder(note.text)
        #expect(window.validateMenuItem(item))
        note.text.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!window.validateMenuItem(item))
        window.toggleNoteTask(nil)
        #expect(note.note.done.isEmpty)
    }

    @Test func `an empty note has its hint beside the insertion point`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), hint = note.paper.placeholder
        // The first line is a title. The smaller hint is centered beside its insertion point.
        let start = note.paper.convert(note.text.textContainerOrigin, from: note.text)
        let font = try #require(note.text.typingAttributes[.font] as? NSFont)
        let middle = hint.baseline - (hint.font.ascender + hint.font.descender) / 2
        #expect(hint.frame.minX == 29 && hint.frame.minX - start.x == 9)
        #expect(abs(middle - start.y - Fonts.naturalLineHeight(of: font) / 2) <= 0.5)
        #expect(abs(note.paper.frame.minY + hint.baseline - 66.4) <= 0.5)
    }

    // MARK: Out of the canvas

    @Test func `a note that was removed comes back with its text and its place`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), id = note.elementID
        desk.write("um", in: note)
        #expect(desk.scene.controller.notes.save())
        let node = desk.scene.controller.document.nodes
        try desk.pick(.delete, in: note)
        #expect(desk.notes.isEmpty && desk.folder.ids() == [] && desk.notice == "Nota removida do canvas.")
        try desk.actOnNotice()
        #expect(desk.notes.map(\.elementID) == [id] && desk.notes.first?.text.string == "um")
        #expect(desk.scene.controller.document.nodes == node && desk.scene.controller.notes.save())
        #expect(desk.onDisk(id)?.text == "um")
    }

    @Test func `a note that the layout lost gets another place`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("um", in: note)
        desk.scene.controller.shutDown()
        try desk.scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: []))
        let again = await NoteDesk(after: desk)
        #expect(again.notes.map(\.elementID) == [note.elementID] && again.notes.first?.text.string == "um")
    }

    @Test(.enabled(if: getuid() != 0), arguments: [true, false])
    func `a layout that stays as it is does not keep a note out of the canvas`(isNewer: Bool) async throws {
        let desk = await NoteDesk(), note = try desk.draw(), file = desk.scene.json
        desk.write("um", in: note)
        desk.scene.controller.shutDown()
        if isNewer { try Data(#"{"version":999,"places":[]}"#.utf8).write(to: file) }
        let contents = try Data(contentsOf: file)
        if !isNewer { chmod(file.path, 0) }
        defer { chmod(file.path, 0o600) }
        var last = desk
        for _ in 0..<2 {
            last = await NoteDesk(after: last)
            let found = try #require(last.notes.first)
            #expect(last.notes.count == 1 && found.elementID == note.elementID && found.text.string.contains("um"))
            #expect(last.scene.canvas.bounds.intersects(last.scene.canvas.convert(found.bounds, from: found)))
            // It is there to be used, as any other.
            last.write(" e dois", in: found)
            #expect(last.scene.controller.notes.save() && last.onDisk(note.elementID)?.text == found.text.string)
        }
        last.scene.controller.shutDown()
        chmod(file.path, 0o600)
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test func `a damaged file stays, and its note says so`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), id = note.elementID
        desk.write("um", in: note)
        desk.scene.controller.shutDown()
        let files = desk.scene.base.appending(path: "notes/\(Scene.project.uuidString.lowercased())")
        let file = files.appending(path: "\(id.uuidString.lowercased()).json")
        try Data("{".utf8).write(to: file)
        try? FileManager.default.removeItem(at: URL(filePath: file.path + ".previous"))

        let again = await NoteDesk(after: desk), damaged = try #require(again.notes.first)
        #expect(!damaged.text.isEditable && damaged.paper.message.text.contains("danificado"))
        #expect(damaged.toolsBelow == nil && again.scene.controller.notes.save())
        #expect(try Data(contentsOf: file) == Data("{".utf8))
    }

    /// Nexo does not know which project is which, and gives the folder another id each time. One that has a terminal alive
    /// keeps the id it had, with its notes.
    @Test(arguments: [true, false])
    func `with a list of projects of a newer version no note is made or changed, and the person knows why`(
        hasTerminal: Bool
    ) async throws {
        let first = await NoteDesk(), drawn = try first.draw()
        first.write("Lista\num", in: drawn)
        if hasTerminal { try await first.scene.open(at: 100, 400) }
        first.scene.controller.shutDown()
        let list = first.scene.base.appending(path: "workspaces.json"), newer = Data(#"{"version":99,"groups":[]}"#.utf8)
        try newer.write(to: list)

        let desk = await NoteDesk(after: first), scene = desk.scene
        #expect(scene.canvas.notice?.notice == .newerList)
        scene.picker.answers = [Scene.home]
        await scene.controller.chooseFolder()
        let project = scene.controller.document.id
        try #require((project == Scene.project) == hasTerminal)
        try #require(await waitUntil { desk.notes.count == (hasTerminal ? 1 : 0) && !scene.controller.notes.isReading })
        func isTold() -> Bool {
            defer { scene.canvas.notice?.button?.onClick?() }
            return scene.canvas.notice?.notice == .newerList
        }
        _ = isTold()
        try #require(scene.canvas.notice == nil)
        desk.pickTool()
        #expect(!desk.isDrawing && !scene.canvas.isToolActive && isTold())
        // It is only about the notes.
        scene.pickTool()
        #expect(scene.canvas.tool == .terminal)
        scene.pickTool()

        if let note = desk.notes.first {
            #expect(note.text.string == "Lista\num" && !note.text.isEditable)
            desk.write("mais", in: note)
            note.onAction?(.write("mais"))
            #expect(scene.canvas.notice == nil)
            for action in [.show(.tasks), .setDone(true, line: 1), .showOptions(fromKeyboard: false)] as [NoteFrameView.Action] {
                note.onAction?(action)
                #expect(isTold() && scene.canvas.modal == nil && note.note.text == "Lista\num" && note.note.kind == .text)
            }
        }
        #expect(await scene.controller.quit())
        #expect(NotesFolder(base: scene.base, project: project).ids() == (hasTerminal ? [drawn.elementID] : []))
        #expect(desk.onDisk(drawn.elementID)?.text == "Lista\num")
        #expect(try Data(contentsOf: list) == newer)
    }

    // MARK: Disk

    @Test func `without a disk the text stays, and leaving asks first`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), blocker = desk.scene.base.appending(path: "notes")
        try? FileManager.default.removeItem(at: blocker)
        try Data().write(to: blocker)
        desk.write("um", in: note)
        #expect(!desk.scene.controller.notes.save() && note.text.string == "um")
        #expect(try await desk.scene.notice("Não foi possível salvar as notas neste Mac.").button?.label.text == "Tentar de novo")

        let quitting = desk.scene.startQuitting(), dialog = try await desk.scene.dialog("Não foi possível salvar as notas")
        #expect(dialog.titles == ["Voltar", "Sair sem salvar", "Tentar de novo"])
        desk.scene.click(dialog.buttons[0])
        #expect(await quitting.value == false)
        #expect(note.text.string == "um" && note.text.isEditable)

        try FileManager.default.removeItem(at: blocker)
        #expect(await desk.scene.controller.quit())
        #expect(desk.onDisk(note.elementID)?.text == "um")
    }

    @Test(.enabled(if: getuid() != 0)) func `a note that the disk does not let go of holds the exit as text does`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), id = note.elementID
        desk.write("um", in: note)
        try #require(desk.scene.controller.notes.save())
        let files = desk.scene.base.appending(path: "notes/\(Scene.project.uuidString.lowercased())").path
        chmod(files, 0o500)
        defer { chmod(files, 0o700) }
        try desk.pick(.delete, in: note)
        #expect(desk.notes.isEmpty && !desk.scene.controller.notes.save() && desk.folder.ids() == [id])
        let quitting = desk.scene.startQuitting(), dialog = try await desk.scene.dialog("Não foi possível salvar as notas")
        chmod(files, 0o700)
        desk.scene.click(dialog.buttons[2])
        #expect(await quitting.value && desk.folder.ids() == [])
    }

    @Test(.enabled(if: getuid() != 0)) func `so does a damaged one, which has no way back`() async throws {
        let first = await NoteDesk(), id = try first.draw().elementID
        first.write("um", in: try #require(first.notes.first))
        first.scene.controller.shutDown()
        let files = first.scene.base.appending(path: "notes/\(Scene.project.uuidString.lowercased())")
        let file = files.appending(path: "\(id.uuidString.lowercased()).json")
        try Data("{".utf8).write(to: file)
        try? FileManager.default.removeItem(at: URL(filePath: file.path + ".previous"))
        let desk = await NoteDesk(after: first), note = try #require(desk.notes.first)
        try #require(note.problem == .damaged)
        chmod(files.path, 0o500)
        defer { chmod(files.path, 0o700) }
        try desk.pick(.delete, in: note)
        #expect(desk.notes.isEmpty && desk.scene.canvas.notice?.button == nil && !desk.scene.controller.notes.save())
        let quitting = desk.scene.startQuitting(), dialog = try await desk.scene.dialog("Não foi possível salvar as notas")
        chmod(files.path, 0o700)
        desk.scene.click(dialog.buttons[2])
        #expect(await quitting.value && desk.folder.ids() == [])
        #expect(try Data(contentsOf: URL(filePath: file.path + ".corrupted")) == Data("{".utf8))
    }

    @Test func `nothing is written once the app is leaving, and all of it is again if the person stays`() async throws {
        let desk = await NoteDesk(), note = try desk.draw(), scene = desk.scene
        desk.write("Ligar", in: note)
        try desk.pick(.addReminder, in: note)
        try desk.remind(in: 10)
        try await scene.open(at: 650, 450)
        try #require(scene.service.shells.last).inForeground = .program(name: "npm", agent: nil)
        let quitting = scene.startQuitting(), dialog = try await scene.dialog("Encerrar o Nexo?")
        // It is all on the disk by now, and stays the same until the end.
        let saved = try #require(desk.onDisk(note.elementID))
        #expect(saved.text == "Ligar" && !note.text.isEditable)
        desk.write("\nmais", in: note)
        scene.window.undoLayout(nil)
        note.onAction?(.write("outro"))
        desk.pass(minutes: 10)
        #expect(note.note == saved && note.text.string == "Ligar" && desk.due == nil && scene.controller.notes.save())
        #expect(desk.onDisk(note.elementID) == saved)

        scene.click(dialog.buttons[0])
        #expect(await quitting.value == false)
        // The reminder that came meanwhile, too.
        #expect(note.text.isEditable && desk.due != nil)
        desk.write("\nmais", in: note)
        #expect(note.note.text.contains("mais") && scene.controller.notes.save())
    }

    @Test func `a note does not hold the exit`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("um", in: note)
        #expect(await desk.scene.controller.quit())
        #expect(desk.scene.canvas.dialog == nil && desk.onDisk(note.elementID)?.text == "um")
    }

    // MARK: Reminders

    private func remindedDesk(in minutes: Int = 10) async throws -> (NoteDesk, NoteFrameView) {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Ligar para a gráfica", in: note)
        note.tools.buttons[2].onClick?()
        try desk.remind(in: minutes)
        return (desk, note)
    }

    @Test func `a reminder comes once, waits for the person, and stays told after the window reopens`() async throws {
        let (desk, note) = try await remindedDesk()
        #expect(note.note.kind == .reminder && note.paper.reminder.text == "Hoje às 10:10" && desk.due == nil)
        desk.pass(minutes: 9)
        #expect(desk.due == nil)
        desk.pass(minutes: 1)
        let card = try #require(desk.due), place = desk.scene.canvas.bounds
        #expect(card.title.text == "Ligar para a gráfica" && card.time.text == "10:10" && place.contains(card.frame))
        #expect(desk.scene.announcements.filter { $0 == "Lembrete: Ligar para a gráfica" }.count == 1)
        // The clock goes back, and on again.
        for minutes in [-60, 55, 10] as [Double] { desk.pass(minutes: minutes) }
        #expect(desk.due === card && desk.scene.announcements.filter { $0.hasPrefix("Lembrete:") }.count == 1)
        // The person did not ask for it on the Mac.
        #expect(desk.mac.titles.isEmpty && desk.mac.questions == 0 && desk.scene.service.shells.isEmpty)

        let again = await NoteDesk(after: desk)
        #expect(again.due != nil && !again.scene.announcements.contains { $0.hasPrefix("Lembrete:") })
    }

    /// With this one on the Mac too.
    private func postedDesk() async throws -> (NoteDesk, NoteFrameView) {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Ligar", in: note)
        try desk.pick(.addReminder, in: note)
        try #require(desk.reminderDialog).box.onClick?()
        try #require(await waitUntil { desk.reminderDialog?.confirmButton.isEnabled == true })
        try desk.remind(in: 10)
        return (desk, note)
    }

    @Test func `the disk knows that a reminder was told before anybody hears of it`() async throws {
        let (desk, note) = try await postedDesk()
        var known: [Bool?] = []
        desk.mac.onPost = { [weak desk] in known.append(desk?.onDisk(note.elementID)?.reminder?.wasTold) }
        desk.pass(minutes: 10)
        #expect(desk.mac.titles == ["Ligar"] && known == [true])
        // The clock goes back, and the form is saved with nothing new in it.
        desk.pass(minutes: -5)
        note.paper.reminder.onClick?()
        try #require(desk.reminderDialog).confirmButton.onClick?()
        try #require(desk.reminderDialog == nil)
        desk.pass(minutes: 6)
        #expect(desk.mac.titles == ["Ligar"])
        let again = await NoteDesk(after: desk)
        #expect(again.due != nil && again.mac.titles.isEmpty)
    }

    /// In Lisbon, on October 31, 2027, it is 1:59 and then 1:00.
    @Test func `the form that was open when the reminder came does not bring it twice`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.zone = try #require(TimeZone(identifier: "Europe/Lisbon"))
        desk.now = try Date("2027-10-31T00:50:00Z", strategy: .iso8601)
        desk.write("Ligar", in: note)
        try desk.pick(.addReminder, in: note)
        try #require(desk.reminderDialog).box.onClick?()
        try #require(await waitUntil { desk.reminderDialog?.confirmButton.isEnabled == true })
        try desk.remind(in: 5)
        try #require(note.note.reminder?.next == WallTime(year: 2027, month: 10, day: 31, hour: 1, minute: 55))
        note.paper.reminder.onClick?()
        let dialog = try #require(desk.reminderDialog)
        desk.pass(minutes: 5)
        #expect(desk.mac.titles == ["Ligar"] && desk.reminderDialog === dialog)
        desk.pass(minutes: 15)
        try #require((desk.wall.hour, desk.wall.minute) == (1, 10))
        dialog.confirmButton.onClick?()
        try #require(desk.reminderDialog == nil)
        #expect(note.note.reminder?.wasTold == true && desk.due != nil)
        desk.pass(minutes: 45)
        #expect(desk.wall.minute == 55 && desk.mac.titles == ["Ligar"])
        #expect(desk.scene.announcements.filter { $0.hasPrefix("Lembrete:") }.count == 1)
    }

    @Test(.enabled(if: getuid() != 0)) func `without a disk a reminder is told all the same, once in this window`() async throws {
        let (desk, _) = try await postedDesk()
        let files = desk.scene.base.appending(path: "notes/\(Scene.project.uuidString.lowercased())").path
        chmod(files, 0o500)
        defer { chmod(files, 0o700) }
        desk.pass(minutes: 10)
        desk.pass(minutes: 1)
        #expect(desk.mac.titles == ["Ligar"] && desk.due != nil && !desk.scene.controller.notes.save())
        // Whoever closes it like this hears of it again.
        let again = await NoteDesk(after: desk)
        #expect(again.due != nil && again.scene.announcements.filter { $0.hasPrefix("Lembrete:") }.count == 1)
    }

    @Test func `one that came while Nexo was closed shows when it comes back`() async throws {
        let (desk, _) = try await remindedDesk()
        let again = await NoteDesk(after: desk, later: 3 * 24 * 60 * 60)
        #expect(again.due?.title.text == "Ligar para a gráfica")
        #expect(again.scene.announcements.filter { $0.hasPrefix("Lembrete:") }.count == 1)
    }

    @Test func `putting it off leaves one time, and done may be taken back`() async throws {
        let (desk, note) = try await remindedDesk()
        desk.pass(minutes: 10)
        try #require(desk.due).laterButton.onClick?()
        #expect(desk.due == nil && desk.notice == "Novo horário definido para 10:25.")
        desk.pass(minutes: 14)
        #expect(desk.due == nil)
        desk.pass(minutes: 1)
        try #require(desk.due).doneButton.onClick?()
        #expect(desk.due == nil && note.note.reminder == nil && note.paper.reminder.isHidden)
        #expect(desk.onDisk(note.elementID)?.reminder == nil && desk.notice == "Lembrete concluído.")
        try desk.actOnNotice()
        #expect(desk.due != nil && note.note.reminder != nil)
    }

    @Test func `the window waits for the next reminder without looking all the time`() async throws {
        let (desk, _) = try await remindedDesk()
        try #require(await waitUntil { desk.waiting.waits == [.seconds(600)] })
        desk.now.addTimeInterval(600)
        desk.waiting.advance(by: .seconds(600))
        #expect(await waitUntil { desk.due != nil })
    }

    @Test(arguments: [true, false])
    func `macOS is asked only when the person wants it, and its refusal turns the box off`(allows: Bool) async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.mac.allows = allows
        desk.write("Título\nresto do texto", in: note)
        try desk.pick(.addReminder, in: note)
        let dialog = try #require(desk.reminderDialog)
        #expect(desk.mac.questions == 0 && !dialog.box.isOn)
        dialog.box.onClick?()
        #expect(!dialog.confirmButton.isEnabled)
        try #require(await waitUntil { dialog.confirmButton.isEnabled })
        #expect(desk.mac.questions == 1 && dialog.box.isOn == allows && dialog.refusal.text.isEmpty == allows)
        try desk.remind(in: 10)
        #expect(note.note.reminder?.alsoOnMac == allows)
        desk.pass(minutes: 10)
        // Only the title.
        #expect(desk.mac.titles == (allows ? ["Título"] : []) && desk.due != nil)
    }

    @Test func `a title leaves the note as one line, without what is not seen`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.scene.clipboard.text = "\u{200B} \u{202E}Ligar\u{200B} para\u{2028}resto"
        note.text.paste(nil)
        note.tools.buttons[2].onClick?()
        try #require(desk.reminderDialog).box.onClick?()
        try #require(await waitUntil { desk.reminderDialog?.confirmButton.isEnabled == true })
        try desk.remind(in: 10)
        desk.pass(minutes: 10)
        #expect(desk.mac.titles == ["Ligar para"] && desk.due?.title.text == "Ligar para")
        #expect(note.searchItem(in: nil)?.title == "Ligar para")
        #expect(desk.scene.announcements.contains("Lembrete: Ligar para"))
    }

    @Test func `a time that was, or that is not one, does not leave the form`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        try desk.pick(.addReminder, in: note)
        let dialog = try #require(desk.reminderDialog)
        for (day, time, field) in [("hoje", "9:00", dialog.time), ("hoje", "25:00", dialog.time), ("nunca", "9:00", dialog.day)] {
            (dialog.day.text, dialog.time.text) = (day, time)
            dialog.confirmButton.onClick?()
            #expect(desk.reminderDialog === dialog && field.isWrong && !dialog.problem.text.isEmpty, "\(day) \(time)")
        }
        dialog.backButton.onClick?()
        #expect(desk.reminderDialog == nil && note.note.reminder == nil && note.note.kind == .text)
    }

    // MARK: Options

    /// The rows that show the ring of the keyboard.
    private func ringed(_ options: NoteOptionsView) -> [Int] {
        options.rows.indices.filter { i in options.rows[i].subviews.contains { $0 is FocusOutline && !$0.isHidden } }
    }

    @Test func `the ring of the options waits for the keyboard`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        note.dotsButton.onClick?()
        let clicked = try #require(desk.scene.canvas.modal as? NoteOptionsView)
        #expect(ringed(clicked) == [])
        // Return has nothing to choose yet.
        desk.scene.key("\r", code: 36)
        #expect(desk.scene.canvas.modal === clicked && note.note.kind == .text)
        desk.scene.key("\t", code: 48)
        #expect(ringed(clicked) == [0])
        desk.scene.esc()
        #expect(desk.scene.canvas.modal == nil)

        note.onAction?(.showOptions(fromKeyboard: true))
        #expect(ringed(try #require(desk.scene.canvas.modal as? NoteOptionsView)) == [0])
    }

    @Test func `the X of the options is where the dialogs have it`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        note.dotsButton.onClick?()
        desk.scene.window.layoutIfNeeded()
        let options = try #require(desk.scene.canvas.modal as? NoteOptionsView), place = options.closeButton.frame
        // An icon of 19 points, at 24 from the right and in line with the title.
        #expect(place.midX == options.card.bounds.width - 33.5 && place.midY == 27)
        desk.scene.click(options.closeButton)
        #expect(desk.scene.canvas.modal == nil && desk.notes.count == 1)
    }

    @Test func `a removed note may come back for longer than any other notice stays`() async throws {
        let clock = ManualClock(), desk = await NoteDesk(), note = try desk.draw()
        desk.scene.controller.environment.noticeClock = clock
        desk.write("um", in: note)
        try desk.pick(.delete, in: note)
        try #require(await waitUntil { clock.waits == [.seconds(10)] })
        try desk.actOnNotice()
        #expect(desk.notes.count == 1)
    }

    @Test func `nothing of a note stays in memory after it leaves`() {
        /// The ones that are still there when nobody has the view anymore.
        func left(_ make: () -> (view: NSView, parts: [NSView])) -> Int {
            var seen: [() -> NSView?] = []
            autoreleasepool {
                let (view, parts) = make()
                seen = ([view] + parts).map { view in { [weak view] in view } }
            }
            return seen.count { $0() != nil }
        }
        #expect(left {
            let options = NoteOptionsView([.addReminder, .delete], isFromKeyboard: false, theme: .light, anchor: { .zero }) { _ in }
            return (options, options.rows + [options.closeButton])
        } == 0)
        #expect(left {
            let tools = NoteTools(theme: .light)
            return (tools, tools.buttons)
        } == 0)
        #expect(left {
            let node = CanvasNode(id: UUID(), kind: NoteFrameView.element.kind, frame: NoteDesk.area)
            let note = NoteFrameView(node, .light)
            note.show(Note(id: node.id, kind: .tasks, text: "Lista\num"), now: WallTime(year: 2027, month: 1, day: 4))
            return (note, [note.paper, note.tools] + note.tools.buttons + note.paper.buttons)
        } == 0)
    }

    // MARK: Around it

    @Test func `the options have only what works in this version`() {
        let id = UUID()
        #expect(NoteOptionsView.Option.all(for: Note(id: id)).map(\.title)
            == ["Converter em tarefas", "Adicionar lembrete", "Excluir nota"])
        #expect(NoteOptionsView.Option.all(for: nil).map(\.title) == ["Excluir nota"])
    }

    @Test func `the menu bar has the options of the note in use, only where there are notes`() async throws {
        #expect(NexoApp.menu().item(withTitle: "Nota") == nil)
        let item = try #require(NexoApp.menu(hasNotes: true).item(withTitle: "Nota")?.submenu?.items.first)
        let desk = await NoteDesk()
        #expect(!desk.scene.window.validateMenuItem(item))
        try desk.draw()
        #expect(desk.scene.window.validateMenuItem(item))
        desk.scene.window.showNoteOptions(nil)
        #expect(desk.scene.canvas.modal is NoteOptionsView)
        desk.scene.esc()
        #expect(desk.scene.canvas.modal == nil && desk.notes.count == 1)
    }

    @Test func `the search finds a note by its title and by what is in it`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("Compras\npapel", in: note)
        let item = try #require(note.searchItem(in: "main"))
        #expect(item.title == "Compras" && item.subtitleLeading == "main" && item.searchableContext == "Compras\npapel")
        #expect(item.action == .element(note.elementID))
    }

    @Test func `a reminder that says nothing is told as one that will not come`() {
        #expect(NoteNotice.remindersLost(1).text(short: { $0 }) == "Um lembrete não pôde ser lido e não vai avisar.")
        #expect(NoteNotice.remindersLost(12).text(short: { $0 }) == "12 lembretes não puderam ser lidos e não vão avisar.")
    }

    @Test func `every notice about the notes shows whole in the smallest window`() throws {
        let scene = Scene()
        scene.window.setContentSize(Metrics.minWindow)
        for notice in [
            NoteNotice.removed, .removedMany(12), .tasksDone(12), .reminderDone, .reminderRemoved, .postponed("10:25"), .damagedRemoved, .recovered(1),
            .recovered(12), .damaged(1), .damaged(12), .remindersLost(1), .remindersLost(12), .unreadable, .newer, .full, .notSaved,
            .linkNotOpened,
        ] {
            scene.canvas.show(notice: .notes(notice))
            scene.window.layoutIfNeeded()
            let shown = try #require(scene.canvas.notice)
            #expect(scene.canvas.bounds.contains(shown.frame) && shown.text.frame.width >= shown.text.naturalWidth, "\(notice)")
            #expect((shown.button != nil) == (notice.action != nil), "\(notice)")
        }
    }

    @Test func `Delete removes a selected note with undo and keeps editing while typing inside it`() async throws {
        let desk = await NoteDesk(), note = try desk.draw()
        desk.write("abc", in: note)
        #expect(note.isFocused)

        // Inside the note text, Delete edits text and never deletes the note.
        desk.scene.key("\u{7F}", code: 51)
        #expect(desk.notes.count == 1 && note.text.string == "ab")

        // Leaving the note selects it on the canvas; Delete removes it through NoteFlow with undo.
        desk.scene.esc()
        #expect(!note.isFocused && note.isSelected && desk.scene.window.firstResponder === desk.scene.canvas)
        desk.scene.key("\u{7F}", code: 51)
        #expect(desk.notes.isEmpty && desk.notice == "Nota removida do canvas.")
        desk.scene.click(try #require(desk.scene.canvas.notice?.button))
        #expect(desk.notes.count == 1 && desk.notes[0].text.string == "ab")
    }

    @Test func `Delete removes multiple selected notes together and one Undo restores them all`() async throws {
        let desk = await NoteDesk()
        let first = try desk.draw(CGRect(x: 200, y: 180, width: 260, height: 200))
        desk.write("primeira", in: first)
        let second = try desk.draw(CGRect(x: 520, y: 180, width: 260, height: 200))
        desk.write("segunda", in: second)
        let ids = [first.elementID, second.elementID]

        desk.scene.canvas.arrange.onSelect?(Set(ids))
        #expect(first.isSelected && second.isSelected && desk.scene.window.firstResponder === desk.scene.canvas)

        desk.scene.key("\u{7F}", code: 51)
        #expect(desk.notes.isEmpty && desk.notice == "2 notas removidas do canvas.")
        #expect(desk.scene.canvas.notice?.notice == .notes(.removedMany(2)) && CanvasNotice.notes(.removedMany(2)).isOffer)

        desk.scene.click(try #require(desk.scene.canvas.notice?.button))
        #expect(desk.notes.map(\.elementID) == ids)
        #expect(desk.notes.map(\.text.string) == ["primeira", "segunda"])
    }
}
