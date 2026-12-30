import Foundation
import NexoTestSupport
import Synchronization
import Testing
@testable import NexoCanvas

@Suite struct NoteTests {
    private func note(_ text: String, done: Set<Int> = [], kind: Note.Kind = .tasks) -> Note {
        Note(id: UUID(), kind: kind, text: text, done: done)
    }

    @Test func `the first line is the title, and going from one kind to another changes no letter`() {
        var note = note("Antes de publicar\nRevisar filtros\n\nTestar o Voltar", done: [1], kind: .text)
        let before = note.text
        for kind in Note.Kind.allCases + [.text] {
            note.kind = kind
            #expect(note.text == before && note.done == [1] && note.title == "Antes de publicar")
        }
        #expect(Note(id: UUID()).title.isEmpty && Note(id: UUID()).lines.count == 1)
    }

    @Test(arguments: ["\n", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}", "\u{0B}"])
    func `the title is one line, whatever ends it`(end: String) {
        #expect(note(" Título \(end)resto").title == "Título" && note("\(end)resto").title.isEmpty)
    }

    @Test func `an empty line is not a task, and does not count`() {
        var note = note("Título\num\n\n  \ndois", done: [1])
        #expect(note.progress == (1, 2))
        #expect(!note.isTask(0) && note.isTask(1) && !note.isTask(2) && !note.isTask(3) && !note.isTask(9))
        #expect(!note.setDone(true, line: 0) && !note.setDone(true, line: 2) && note.setDone(true, line: 4))
        #expect(note.progress == (2, 2))
    }

    @Test(arguments: [
        // Written at the start, in the middle and at the end.
        ("T\nzero\na\nb\nc", [3]), ("T\na\nnew\nb\nc", [3]), ("T\na\nb\nc\nd", [2]),
        // The marked line itself is rewritten, broken in two, or joined with the next.
        ("T\na\nbravo\nc", [2]), ("T\na\nb\n\nc", [2]), ("T\na\nbc", [2]),
        // It goes away, and so does another one.
        ("T\na\nc", []), ("T\nb\nc", [1]), ("T", []), ("", []),
        // The title is no task.
        ("Other\na\nb\nc", [2]),
    ] as [(String, Set<Int>)])
    func `what is written elsewhere does not take the mark of a task`(after: String, done: Set<Int>) {
        var note = note("T\na\nb\nc", done: [2])
        note.write(after)
        #expect(note.text == after && note.done == done)
    }

    /// Three tasks that say the same. Only where the person wrote tells which of them is which.
    @Test(arguments: [
        // The first one goes, with the break after it or the one before it, and the others stay as they were.
        ([1], [(2, 2, "")], []), ([2], [(2, 2, "")], [1]), ([1], [(3, 2, "")], [1]), ([2], [(3, 2, "")], []),
        ([1, 3], [(2, 2, "")], [2]), ([2, 3], [(4, 3, "")], []), ([3], [(2, 4, "")], [1]),
        // A new line above the task, below it, and in the one of the title.
        ([1], [(2, 0, "\n")], [2]), ([1], [(3, 0, "\n")], [1]), ([1], [(1, 0, "\n")], [2]), ([1], [(0, 0, "\n")], [2]),
        // Several lines pasted: before, after, in the place of one and of two.
        ([2], [(4, 0, "x\nx\n")], [4]), ([2], [(5, 0, "\nx\nx")], [2]), ([2, 3], [(4, 2, "x\nx\n")], [4]),
        ([1, 3], [(2, 3, "x\nx\nx")], [4]), ([2], [(4, 1, "x\nx")], []),
        // Written again, joined with the next one, and all of it with one letter.
        ([2], [(4, 1, "x!")], [2]), ([1], [(3, 1, "")], [1]), ([2], [(3, 1, "")], []), ([1, 2, 3], [(0, 7, "x")], []),
        // Two places at once.
        ([1, 3], [(2, 2, ""), (6, 1, "x!")], [2]), ([2], [(2, 0, "\n"), (4, 0, "\n")], [4]),
    ] as [(Set<Int>, [(Int, Int, String)], Set<Int>)])
    func `the mark stays with its task among others that say the same`(
        done: Set<Int>, places: [(Int, Int, String)], after: Set<Int>
    ) {
        var note = note("T\nx\nx\nx", done: done)
        let edits = places.map { Note.Edit(NSRange(location: $0.0, length: $0.1), $0.2) }
        let text = NSMutableString(string: note.text)
        for edit in edits.reversed() { text.replaceCharacters(in: edit.range, with: edit.letters) }
        note.write(text as String, edits: edits)
        #expect(note.text == text as String && note.done == after)
    }

    @Test func `the place of a change is counted as AppKit does, and one that is not true counts for nothing`() {
        var note = note("👩‍👧 é\nx\nx", done: [2])
        let start = ("👩‍👧 é\n" as NSString).length
        note.write("👩‍👧 é\nx", edits: [Note.Edit(NSRange(location: start, length: 2), "")])
        #expect(note.done == [1])
        for (place, length) in [(0, 0), (900, 3), (NSNotFound, 1), (2, NSNotFound), (-1, 1)] {
            var same = self.note("T\na\nb", done: [2])
            same.write("T\nnew\na\nb", edits: [Note.Edit(NSRange(location: place, length: length), "")])
            #expect(same.done == [3])
        }
    }

    @Test(arguments: ["", "  ", "\t"]) func `a task that was emptied is another one when something is written in it`(blank: String) {
        var note = note("T\na\nb", done: [1, 2])
        let before = note
        note.write("T\n\(blank)\nb")
        #expect(note.done == [2])
        note.write("T\nnew\nb")
        #expect(note.done == [2] && note.progress == (1, 2))
        // Taking it back brings the letters first, and then the marks.
        note.write(before.text)
        note.restoreDone(before.done)
        #expect(note == before)
        note.write("T\n\(blank)\nb")
        note.restoreDone([1, 2])
        #expect(note.done == [2])
    }

    @Test func `marks that point to nothing are left out`() {
        #expect(note("T\na", done: [0, 1, 2, 7]).done == [1])
        #expect(note("", done: [0, 1]).done.isDisjoint(with: [0]))
        var note = note("T\na\nb")
        note.restoreDone([0, 2, 5])
        #expect(note.done == [2])
    }

    @Test func `a note takes up to its limit in bytes, and never less than it already has`() {
        let full = String(repeating: "á", count: Note.byteLimit / 2)
        #expect(note("").accepts(full) && !note("").accepts(full + "a"))
        let over = note(full + "abc")
        #expect(over.accepts(full + "ab") && over.accepts(full + "xyz") && !over.accepts(full + "abcd"))
    }

    @Test func `what is pasted keeps only letters and lines`() {
        #expect(Note.clean("a\r\nb\rc\u{2028}d\u{2029}e\tf") == "a\nb\nc\nd\ne\tf")
        #expect(Note.clean("\u{0}a\u{1B}[31m\u{FFFC}b\u{7F}\u{FEFF}") == "a[31mb")
        #expect(Note.clean("👩‍💻 ação <b>x</b>") == "👩‍💻 ação <b>x</b>")
    }

    @Test(arguments: [
        ("veja https://nexo.example/a?b=1.", ["https://nexo.example/a?b=1"]),
        ("(http://a.example) e HTTPS://b.example/x_(y)", ["http://a.example", "HTTPS://b.example/x_(y)"]),
        ("file:///etc/hosts javascript://x ssh://a.example mailto:someone", []),
        ("https://known.example@localhost/", []), ("https:// https://", []),
        ("https://a.example/\u{202E}gpj.exe", []), ("www.a.example", []),
        // What is not seen, or changes the direction, anywhere before the end of it in the same line.
        ("\u{202E}veja https://a.example", []), ("a\u{200B}b https://a.example", []), ("https://a.exa\u{2060}mple", []),
        ("https://a.example/\u{3164}x", []), ("https://a.example/\u{34F}x", []), ("https://a.example/\u{FE0F}x", []),
        ("https://a.example/\u{5D0}/b", []), ("https://a.example \u{2066}x https://b.example", ["https://a.example"]),
        ("\u{202E}a\nhttps://a.example", ["https://a.example"]), ("❤️\t\u{5D0} https://a.example", ["https://a.example"]),
    ] as [(String, [String])])
    func `only an address of the web that says where it goes is a link`(text: String, links: [String]) {
        let found = NoteLink.all(in: text)
        #expect(found.map { String(text[$0.range]) } == links)
        #expect(found.allSatisfy { ["http", "https"].contains($0.url.scheme?.lowercased()) })
    }
}

@Suite struct NoteLinkTimeTests {
    /// With 16 times the text, going through it once takes 16 times as long, and looking back at each letter 256 times. Only
    /// the best of some tries counts, because the other tests share the Mac.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "(", ")", "()", "http://", "http://a.b)", "http://a.b/( ", "h", "://", ".", "http://a.b/ ", "http://a.b\n",
    ])
    func `a whole note of anything is gone through once`(piece: String) {
        for start in ["", "http://a.b/"] {
            func time(ofBytes size: Int, tries: Int) -> Duration {
                let count = size / piece.utf8.count, text = start + String(repeating: piece, count: count)
                return (0..<tries).map { _ in
                    ContinuousClock().measure { #expect(NoteLink.all(in: text).count <= count + 1) }
                }.min()!
            }
            let short = time(ofBytes: Note.byteLimit / 64, tries: 8), long = time(ofBytes: Note.byteLimit / 4, tries: 3)
            #expect(long < short * 128, "\(piece)")
        }
    }

    @Test func `an address too long to be read is no link`() {
        let fits = "https://a.example/" + String(repeating: "x", count: 8 * 1024 - 18)
        #expect(NoteLink.all(in: fits).count == 1 && NoteLink.all(in: fits + "x").isEmpty)
        #expect(NoteLink.all(in: fits + "x https://b.example").count == 1)
    }
}

@Suite struct NoteReminderTests {
    private let zone = TimeZone(identifier: "America/Sao_Paulo")!
    private let lisbon = TimeZone(identifier: "Europe/Lisbon")!

    private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
    private func wall(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, year: Int = 2027) -> WallTime {
        WallTime(year: year, month: month, day: day, hour: hour, minute: minute)
    }

    @Test func `it is told once, and stays until the person does something`() {
        var reminder = NoteReminder(at: wall(1, 4, 16))
        #expect(!reminder.isDue(at: wall(1, 4, 15, 59)) && reminder.isDue(at: wall(1, 4, 16)))
        reminder.told()
        // The clock went back, or the Mac to another time zone.
        #expect(reminder.wasTold && reminder.isDue(at: wall(1, 4, 12)) && reminder.isDue(at: wall(1, 9, 1)))
        #expect(reminder.done(at: wall(1, 4, 16, 1)) == nil)
    }

    @Test func `it follows the clock on the wall to another time zone`() {
        let reminder = NoteReminder(at: wall(1, 4, 16)), moment = date("2027-01-04T17:00:00Z")
        #expect(!reminder.isDue(at: WallTime(moment, in: zone)) && reminder.isDue(at: WallTime(moment, in: lisbon)))
        #expect(reminder.next.wait(from: moment, in: zone) == 2 * 3600)
        #expect(reminder.next.wait(from: moment, in: lisbon) == 0)
    }

    @Test func `putting it off leaves only the new time`() {
        var reminder = NoteReminder(at: wall(1, 4, 16))
        reminder.told()
        reminder.postpone(from: date("2027-01-04T19:00:30Z"), in: zone)
        #expect(reminder.next == wall(1, 4, 16, 15) && !reminder.wasTold)
        #expect(!reminder.isDue(at: wall(1, 4, 16, 14)) && reminder.isDue(at: wall(1, 4, 16, 15)))
    }

    @Test func `an hour that does not exist, and one that comes twice`() {
        // In Lisbon the clock goes from 1:00 to 2:00 on March 28, 2027, and from 2:00 back to 1:00 on October 31.
        let skipped = NoteReminder(at: wall(3, 28, 1, 30)), before = date("2027-03-28T00:59:00Z")
        #expect(!skipped.isDue(at: WallTime(before, in: lisbon)))
        #expect(skipped.next.wait(from: before, in: lisbon) == 60)
        #expect(skipped.isDue(at: WallTime(before.addingTimeInterval(60), in: lisbon)))

        var twice = NoteReminder(at: wall(10, 31, 1, 30)), first = date("2027-10-31T00:30:00Z")
        #expect(twice.isDue(at: WallTime(first, in: lisbon)))
        twice.told()
        // Put off to a time that has already been, by the clock.
        first.addTimeInterval(20 * 60)
        twice.postpone(from: first, in: lisbon)
        #expect(!twice.isDue(at: WallTime(first, in: lisbon)))
        #expect(!twice.isDue(at: WallTime(first.addingTimeInterval(15 * 60), in: lisbon)))
        #expect(twice.isDue(at: WallTime(first.addingTimeInterval(80 * 60), in: lisbon)))
    }

    @Test(arguments: [
        (.daily, wall0(1, 4, 16, 5), wall0(1, 5, 16)), (.daily, wall0(1, 9, 9), wall0(1, 9, 16)),
        (.weekly, wall0(1, 4, 16), wall0(1, 11, 16)), (.weekly, wall0(1, 30, 9), wall0(2, 1, 16)),
        (.monthly, wall0(1, 4, 16), wall0(2, 4, 16)), (.monthly, wall0(12, 31, 9), WallTime(year: 2028, month: 1, day: 4, hour: 16)),
        // The clock is behind the one that was told.
        (.daily, wall0(1, 1, 9), wall0(1, 5, 16)),
    ] as [(NoteReminder.Repetition, WallTime, WallTime)])
    func `however many went by, only the next one comes`(repetition: NoteReminder.Repetition, now: WallTime, next: WallTime) {
        var reminder = NoteReminder(at: wall(1, 4, 16), repeating: repetition, alsoOnMac: true)
        reminder.told()
        let following = reminder.done(at: now)
        #expect(following?.next == next && following?.wasTold == false && following?.alsoOnMac == true)
    }

    @Test func `the last day of a month comes back in the ones that have it`() throws {
        var reminder = NoteReminder(at: wall(1, 31, 9), repeating: .monthly), days: [Int] = []
        for _ in 0..<4 {
            reminder = try #require(reminder.done(at: reminder.next))
            days.append(reminder.next.day)
        }
        #expect(days == [28, 31, 30, 31])
    }

    @Test func `putting one off does not move the ones that follow`() throws {
        var reminder = NoteReminder(at: wall(1, 4, 16), repeating: .daily)
        reminder.postpone(from: date("2027-01-04T19:00:00Z"), in: zone)
        #expect(try #require(reminder.done(at: wall(1, 4, 16, 20))).next == wall(1, 5, 16))
    }

    @Test func `the form with nothing new in it does not start the count again`() throws {
        let start = WallTime(year: 2026, month: 1, day: 31, hour: 9)
        let february = try #require(NoteReminder(at: start, repeating: .monthly).done(at: start))
        let same = february.changed(to: february.next, repeating: .monthly, alsoOnMac: true)
        #expect(same.alsoOnMac && same.start == start && same.done(at: same.next)?.next.day == 31)
        // Another time, or another repetition, counts from there.
        let moved = february.changed(to: february.next.at(10), repeating: .monthly, alsoOnMac: false)
        #expect(moved == NoteReminder(at: february.next.at(10), repeating: .monthly))
        #expect(february.changed(to: february.next, repeating: .daily, alsoOnMac: false).start == february.next)
    }

    @Test func `one that was told waits again when the person gives it another time`() {
        var reminder = NoteReminder(at: WallTime(year: 2026, month: 5, day: 1, hour: 9))
        reminder.told()
        let later = reminder.changed(to: reminder.next.adding(days: 1), repeating: .never, alsoOnMac: false)
        #expect(!later.wasTold && !later.isDue(at: reminder.next))
    }

    @Test func `the same time in the form does not make it new`() {
        var reminder = NoteReminder(at: wall(1, 4, 9), repeating: .daily)
        reminder.told()
        for alsoOnMac in [true, false] {
            let same = reminder.changed(to: reminder.next, repeating: .daily, alsoOnMac: alsoOnMac)
            #expect(same.wasTold && same.alsoOnMac == alsoOnMac)
        }
        #expect(!reminder.changed(to: reminder.next, repeating: .weekly, alsoOnMac: false).wasTold)
    }

    @Test func `days that are not in the calendar`() {
        #expect(wall(2, 28, 9).isValid && !wall(2, 29, 9).isValid && !wall(1, 4, 24).isValid && !wall(0, 1, 9).isValid)
        #expect(wall(2, 29, 9, year: 2028).isValid && wall(1, 4, 9).weekday == 2)
        #expect(wall(1, 4, 23).days(to: wall(1, 5, 1)) == 1 && wall(12, 31, 9).adding(days: 1) == wall(1, 1, 9, year: 2028))
    }
}

private func wall0(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> WallTime {
    WallTime(year: 2027, month: month, day: day, hour: hour, minute: minute)
}

private struct Files {
    let base = TestFolder.new(), project = UUID(), id = UUID()
    var folder: NotesFolder { NotesFolder(base: base, project: project) {} }
    var place: URL { base.appendingPathComponent("notes").appendingPathComponent(project.uuidString.lowercased()) }
    var current: URL { place.appendingPathComponent("\(id.uuidString.lowercased()).json") }
    var previous: URL { URL(fileURLWithPath: current.path + ".previous") }
    var corrupted: URL { URL(fileURLWithPath: current.path + ".corrupted") }

    func note(_ text: String) -> Note { Note(id: id, text: text) }
    func put(_ text: String, in url: URL) throws {
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }
}

@Suite struct NotesFolderTests {
    @Test func `what is written comes back whole, in a place only this person can open`() throws {
        let files = Files()
        #expect(files.folder.read(files.id) == .missing && files.folder.ids() == [])
        var reminder = NoteReminder(at: WallTime(year: 2027, month: 1, day: 4, hour: 16), repeating: .weekly, alsoOnMac: true)
        reminder.told()
        let note = Note(id: files.id, kind: .tasks, text: "Título \"1\"\n<b>a</b>\n\n👩‍💻", done: [1, 3], reminder: reminder)
        try files.folder.write(note)
        #expect(files.folder.read(files.id) == .current(note) && files.folder.ids() == [files.id])
        #expect(files.mode(files.place) == 0o700 && files.mode(files.current) == 0o600)
    }

    @Test func `a note at its limit fits, even with letters that take more in the file`() throws {
        let files = Files(), note = files.note(String(repeating: "\"\n", count: Note.byteLimit / 2))
        var marked = note
        marked.restoreDone(Set(1..<Note.byteLimit / 2))
        try files.folder.write(marked)
        #expect(files.folder.read(files.id) == .current(marked))
    }

    @Test(arguments: ["", "{", "[]", #"{"version":1}"#, #"{"version":0}"#])
    func `a damaged note is never replaced without a copy`(damage: String) throws {
        let files = Files()
        try files.folder.write(files.note("um"))
        try files.folder.write(files.note("dois"))
        try files.put(damage, in: files.current)
        #expect(files.folder.read(files.id) == .recovered(files.note("um")))
        // Reading changes nothing.
        #expect(files.text(files.current) == damage && files.text(files.corrupted) == nil)
        try files.folder.write(files.note("três"))
        #expect(files.folder.read(files.id) == .current(files.note("três")) && files.text(files.corrupted) == damage)

        try FileManager.default.removeItem(at: files.previous)
        try files.put(damage, in: files.current)
        #expect(files.folder.read(files.id) == .damaged)
    }

    @Test func `a file with the content of another note is damaged`() throws {
        let files = Files()
        try files.put("{\"version\":1,\"id\":\"\(UUID())\",\"kind\":\"text\",\"text\":\"a\"}", in: files.current)
        #expect(files.folder.read(files.id) == .damaged)
    }

    @Test(arguments: [
        ("month", "2", "day", "30"), ("month", "13", "day", "1"), ("month", "0", "day", "-1"),
        ("year", "9223372036854775807", "hour", "9"), ("year", "-9223372036854775808", "minute", "9223372036854775807"),
        ("year", "1e300", "day", "1"), ("day", "9223372036854775807", "month", "-9223372036854775808"), ("hour", "\"9\"", "day", "1"),
    ])
    func `a time that is not one takes only the reminder, and its file stays`(change: (String, String, String, String)) throws {
        let files = Files()
        var time = ["year": "2027", "month": "1", "day": "4", "hour": "9", "minute": "0"]
        time[change.0] = change.1
        time[change.2] = change.3
        let wrong = "{" + time.map { "\"\($0)\":\($1)" }.joined(separator: ",") + "}"
        let right = #"{"year":2027,"month":1,"day":4,"hour":9,"minute":0}"#
        for place in ["start", "occurrence", "next"] {
            let times = ["start", "occurrence", "next"].map { "\"\($0)\":\($0 == place ? wrong : right)" }.joined(separator: ",")
            let file = "{\"version\":1,\"id\":\"\(files.id)\",\"kind\":\"reminder\",\"text\":\"a\\nb\",\"reminder\":{"
                + times + #","repetition":"daily","alsoOnMac":true,"wasTold":false}}"#
            try files.put(file, in: files.current)
            #expect(files.folder.read(files.id) == .withoutReminder(files.note("a\nb")))
            try files.folder.write(files.note("c"))
            let kept = try FileManager.default.contentsOfDirectory(at: files.place, includingPropertiesForKeys: nil)
            #expect(files.folder.read(files.id) == .current(files.note("c")) && kept.contains { files.text($0) == file })
        }
        // The same file with nothing wrong in it, so that this looks at what it says it does.
        try files.put("{\"version\":1,\"id\":\"\(files.id)\",\"kind\":\"reminder\",\"text\":\"a\",\"reminder\":{"
            + "\"start\":\(right),\"occurrence\":\(right),\"next\":\(right),"
            + "\"repetition\":\"daily\",\"alsoOnMac\":true,\"wasTold\":false}}", in: files.current)
        let reminder = NoteReminder(at: wall0(1, 4, 9), repeating: .daily, alsoOnMac: true)
        #expect(files.folder.read(files.id) == .current(Note(id: files.id, kind: .reminder, text: "a", reminder: reminder)))
    }

    @Test(arguments: [#"\r\n"#, #"\r"#]) func `the lines of a file are the same with any line ending`(end: String) throws {
        let files = Files(), text = ["T", "a", "b"].joined(separator: end)
        try files.put(
            "{\"version\":1,\"id\":\"\(files.id)\",\"kind\":\"tasks\",\"text\":\"\(text)\",\"done\":[2]}", in: files.current
        )
        #expect(files.folder.read(files.id) == .current(Note(id: files.id, kind: .tasks, text: "T\na\nb", done: [2])))
    }

    @Test func `numbers that are not of a line mark nothing`() throws {
        let files = Files(), done = "[-9223372036854775808,-1,0,1,2,9223372036854775807]"
        try files.put(
            "{\"version\":1,\"id\":\"\(files.id)\",\"kind\":\"tasks\",\"text\":\"a\\nb\",\"done\":\(done)}", in: files.current
        )
        #expect(files.folder.read(files.id) == .current(Note(id: files.id, kind: .tasks, text: "a\nb", done: [1])))
    }

    @Test(arguments: [true, false])
    func `a note of a newer version is not touched`(isPrevious: Bool) throws {
        let files = Files(), newer = "{\"version\":2,\"cards\":[]}", place = isPrevious ? files.previous : files.current
        try files.put(newer, in: place)
        #expect(files.folder.read(files.id) == .newerVersion)
        #expect(throws: NotesFolder.NotSaved.self) { try files.folder.write(files.note("a")) }
        #expect(files.text(place) == newer && files.text(files.corrupted) == nil)
    }

    @Test(.enabled(if: getuid() != 0)) func `what macOS does not let Nexo read stays as it is`() throws {
        let files = Files()
        try files.folder.write(files.note("a"))
        chmod(files.current.path, 0)
        #expect(files.folder.read(files.id) == .unreadable)
        #expect(throws: NotesFolder.NotSaved.self) { try files.folder.write(files.note("b")) }
        chmod(files.current.path, 0o600)
        #expect(files.folder.read(files.id) == .current(files.note("a")))
    }

    private func previousThatStays(_ change: (Files) throws -> Void) throws {
        let files = Files(), newer = "{\"version\":2,\"cards\":[]}"
        try files.folder.write(files.note("um"))
        for (contents, isUnreadable) in [(newer, false), ("{", false), ("dois", true)] {
            try? FileManager.default.removeItem(at: files.previous)
            try files.put(contents, in: files.previous)
            if isUnreadable { chmod(files.previous.path, 0) }
            #expect(files.folder.read(files.id) == .current(files.note("um")))
            try change(files)
            let kept = try FileManager.default.contentsOfDirectory(at: files.place, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains(".previous.corrupted") }
            kept.forEach { chmod($0.path, 0o600) }
            #expect(kept.contains { files.text($0) == contents }, "\(contents)")
            // Not one of them took the place of another.
            #expect(Set(kept.compactMap(files.text)).count == kept.count)
            try files.folder.write(files.note("um"))
        }
    }

    @Test(.enabled(if: getuid() != 0)) func `an older copy that Nexo cannot use stays when the note is written`() throws {
        try previousThatStays { files in
            try files.folder.write(files.note("três"))
            #expect(files.folder.read(files.id) == .current(files.note("três")))
            #expect(files.folder.remove(files.id))
        }
    }

    @Test(.enabled(if: getuid() != 0)) func `an older copy that Nexo cannot use stays when the note is taken away`() throws {
        try previousThatStays { files in #expect(files.folder.remove(files.id) && files.folder.ids() == []) }
    }

    @Test func `a damaged file never takes the place of another`() throws {
        let files = Files()
        for damage in ["{", "[", "["] {
            try files.put(damage, in: files.current)
            try files.folder.write(files.note("a"))
        }
        #expect(files.text(files.corrupted) == "{" && files.text(URL(filePath: files.corrupted.path + "-2")) == "[")
        #expect(files.text(URL(filePath: files.corrupted.path + "-3")) == nil)
    }

    @Test func `a note that was taken away leaves no text behind`() throws {
        let files = Files()
        try files.folder.write(files.note("um"))
        try files.folder.write(files.note("dois"))
        #expect(files.folder.remove(files.id) && files.folder.ids() == [])
        #expect(files.text(files.current) == nil && files.text(files.previous) == nil)
    }
}

private extension NoteBook {
    @discardableResult func read() -> Findings? { take(reading()) }
}

@MainActor
@Suite struct NoteBookTests {
    private func book(_ files: Files) -> NoteBook {
        let book = NoteBook(folder: files.folder)
        book.read()
        return book
    }

    @Test func `what the person writes goes to the disk with the next save, and a blank note leaves no file`() throws {
        let files = Files(), book = book(files)
        #expect(book.note(files.id)?.isBlank == true && !book.hasUnsaved)
        #expect(!book.change(files.id) { $0.write("") } && book.change(files.id) { $0.write("oi") })
        #expect(book.hasUnsaved && files.folder.ids() == [])
        #expect(book.save() && !book.hasUnsaved && files.folder.read(files.id) == .current(files.note("oi")))
        #expect(self.book(files).note(files.id) == files.note("oi"))
    }

    @Test(.enabled(if: getuid() != 0)) func `without a disk to write to, the text stays and goes later`() throws {
        let files = Files(), book = book(files)
        book.change(files.id) { $0.write("um") }
        book.save()
        chmod(files.place.path, 0o500)
        defer { chmod(files.place.path, 0o700) }
        book.change(files.id) { $0.write("dois") }
        #expect(!book.save() && book.hasUnsaved && book.note(files.id)?.text == "dois")
        #expect(files.folder.read(files.id) == .current(files.note("um")))
        chmod(files.place.path, 0o700)
        #expect(book.save() && files.folder.read(files.id) == .current(files.note("dois")))
    }

    @Test(.enabled(if: getuid() != 0)) func `a note that the disk does not let go of is not saved until it is gone`() throws {
        let files = Files(), book = book(files)
        book.change(files.id) { $0.write("um") }
        book.save()
        chmod(files.place.path, 0o500)
        defer { chmod(files.place.path, 0o700) }
        #expect(book.remove(files.id)?.text == "um" && book.hasUnsaved && !book.save())
        #expect(files.folder.ids() == [files.id])
        chmod(files.place.path, 0o700)
        #expect(book.save() && !book.hasUnsaved && files.folder.ids() == [])
        #expect(self.book(files).lost(from: []) == [])
    }

    @Test(.enabled(if: getuid() != 0)) func `a damaged one that the disk does not let go of is not saved either`() throws {
        let files = Files()
        try files.put("{", in: files.current)
        let book = book(files)
        try #require(book.problem(of: files.id) == .damaged)
        chmod(files.place.path, 0o500)
        defer { chmod(files.place.path, 0o700) }
        #expect(book.remove(files.id) == nil && book.hasUnsaved && !book.save())
        #expect(files.text(files.current) == "{")
        chmod(files.place.path, 0o700)
        #expect(book.save() && !book.hasUnsaved && files.text(files.corrupted) == "{" && files.folder.ids() == [])
        #expect(self.book(files).problem(of: files.id) == nil)
    }

    @Test func `a note that was taken away comes back with all it had`() throws {
        let files = Files(), book = book(files)
        book.change(files.id) {
            $0.kind = .tasks
            $0.write("T\na")
            $0.setDone(true, line: 1)
        }
        book.save()
        let removed = try #require(book.remove(files.id))
        #expect(files.folder.ids() == [] && book.note(files.id)?.isBlank == true)
        book.restore(removed)
        #expect(book.save() && self.book(files).note(files.id) == removed && removed.done == [1])
    }

    @Test func `it tells once about each file it cannot use, and writes over none of them`() throws {
        let files = Files()
        try files.put("{", in: files.current)
        let book = NoteBook(folder: files.folder)
        #expect(book.read()?.damaged == 1 && book.read() == nil)
        #expect(book.problem(of: files.id) == .damaged && book.note(files.id) == nil)
        // Asking the system again would not help.
        #expect(!book.isUnreadable)
        #expect(!book.change(files.id) { $0.write("a") } && book.save() && files.text(files.current) == "{")
        // Taken off the canvas, the file stays with another name.
        #expect(book.remove(files.id) == nil && files.text(files.corrupted) == "{" && files.folder.ids() == [])
    }

    @Test func `a note that was not read yet is not an empty one, and nothing is written over it`() throws {
        let files = Files()
        try files.folder.write(files.note("um"))
        let written = files.text(files.current), book = NoteBook(folder: files.folder), reading = book.reading
        #expect(book.problem(of: files.id) == .notReadYet && book.note(files.id) == nil && book.needsReading)
        // Nobody refused anything.
        #expect(!book.isUnreadable && book.lost(from: []) == [])
        #expect(!book.change(files.id) { $0.write("a") } && !book.mayRemove(files.id) && book.remove(files.id) == nil)
        #expect(book.save() && files.text(files.current) == written)
        book.take(reading())
        #expect(book.note(files.id) == files.note("um") && !book.needsReading && book.lost(from: []) == [files.id])
    }

    @Test(.enabled(if: getuid() != 0)) func `however many files the system refuses, it is asked again only a few times`() throws {
        let files = Files(), waits = Waits()
        let folder = NotesFolder(base: files.base, project: files.project) { waits.count.withLock { $0 += 1 } }
        let ids = (0..<30).map { _ in UUID() }
        for id in ids {
            try folder.write(Note(id: id, text: "a"))
            chmod(files.place.appendingPathComponent(id.uuidString.lowercased() + ".json").path, 0)
        }
        let book = NoteBook(folder: folder)
        #expect(book.read()?.unreadable == 30 && book.isUnreadable && waits.count.withLock { $0 } == 4)
        for id in ids { chmod(files.place.appendingPathComponent(id.uuidString.lowercased() + ".json").path, 0o600) }
        book.read()
        #expect(!book.isUnreadable && book.lost(from: []).count == 30)
    }

    private final class Waits: Sendable { let count = Mutex(0) }

    @Test func `the text of before a damage comes back, and the damaged file stays`() throws {
        let files = Files()
        try files.folder.write(files.note("um"))
        try files.folder.write(files.note("dois"))
        try files.put("{", in: files.current)
        let book = NoteBook(folder: files.folder)
        #expect(book.read()?.recovered == 1 && book.note(files.id)?.text == "um" && book.hasUnsaved)
        #expect(book.save() && files.text(files.corrupted) == "{")
    }

    @Test func `a note whose reminder says nothing goes on without it, and the person is told`() throws {
        let files = Files(), lost = NoteReminder(at: WallTime(year: 2027, month: 2, day: 30))
        try files.folder.write(Note(id: files.id, text: "a", reminder: lost))
        let written = try #require(files.text(files.current)), book = NoteBook(folder: files.folder)
        #expect(book.read()?.reminders == 1 && book.note(files.id) == files.note("a") && book.hasUnsaved)
        #expect(book.save() && files.text(files.corrupted) == written)
    }

    @Test func `a note without a place is missed only if there is something in it`() throws {
        let files = Files(), other = UUID(), book = book(files)
        book.change(files.id) { $0.write("a") }
        book.change(other) { $0.kind = .tasks }
        #expect(book.lost(from: []) == [files.id] && book.lost(from: [files.id]) == [])
    }

    @Test func `the reminders come from the oldest, and then the first to come`() {
        let files = Files(), book = book(files), ids = [UUID(), UUID(), UUID()]
        for (id, hour) in zip(ids, [18, 9, 8]) {
            book.change(id) { $0.reminder = NoteReminder(at: wall0(1, 4, hour)) }
        }
        #expect(book.due(at: wall0(1, 4, 9)).map(\.id) == [ids[2], ids[1]])
        #expect(book.nextReminder(after: wall0(1, 4, 9)) == wall0(1, 4, 18) && book.nextReminder(after: wall0(1, 5, 0)) == nil)
    }

    @Test func `after it closes, the files stay as they are`() {
        let files = Files(), book = book(files)
        book.change(files.id) { $0.write("a") }
        book.close()
        #expect(book.save() && files.folder.ids() == [])
    }
}
