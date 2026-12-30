import Foundation
@testable import NexoStorage
import Testing
@testable import NexoCanvas

@Suite struct MarkdownNoteTests {
    private typealias Read = Result<UserFile.Version, UserFile.Problem>

    private func read(_ text: String, isWritable: Bool = true) -> Read {
        .success(UserFile.Version(data: Data(text.utf8), identity: UserFile.Identity(stat()), isWritable: isWritable))
    }

    private func note(_ text: String, written: String? = nil) -> MarkdownNote {
        var note = MarkdownNote()
        note.take(read(text))
        if let written { _ = note.write(written) }
        return note
    }

    @Test func `nothing is saved before the person writes, nor when they take it back`() {
        var note = note("a\r\n")
        #expect(!note.isEdited && note.toSave == nil && !note.needsDraft && note.mayWrite)
        let isOther = note.write("a\n")
        #expect(!isOther && note.toSave == nil)
        let wrote = note.write("ab\n")
        #expect(wrote && note.needsDraft)
        #expect(note.toSave?.expected.data == Data("a\r\n".utf8) && note.toSave?.new.data == Data("ab\r\n".utf8))
        let tookBack = note.write("a\n")
        #expect(tookBack && !note.isEdited && !note.needsDraft && note.toSave == nil)
    }

    @Test func `a file that changed while nobody was writing shows what it has now`() {
        var note = note("a")
        note.take(read("b"))
        #expect(note.text?.text == "b" && note.wasUpdated && note.toSave == nil && note.conflict == nil)
        // Read again, as after the window comes back.
        note.take(read("b"))
        #expect(note.wasUpdated)
        let wrote = note.write("bc")
        #expect(wrote && !note.wasUpdated)
    }

    @Test func `with something written both versions stay until the person chooses`() throws {
        var note = note("a", written: "mine")
        note.take(read("theirs"))
        #expect(note.conflict == .outside && note.toSave == nil && note.needsDraft)
        #expect(note.text?.text == "mine" && note.other?.text.text == "theirs")
        note.take(read("theirs"))
        #expect(note.conflict == .outside)
        let seen = try #require(note.other?.text)
        note.take(read("later"))
        #expect(note.conflict == .again && note.other?.text.text == "later")
        // The answer was about something else.
        let took = note.takeOther(seen: seen)
        #expect(!took)
        let didKeep = note.keepText(seen: seen)
        #expect(!didKeep && note.text?.text == "mine")
        // They can go on writing.
        let wrote = note.write("mine too")
        #expect(wrote && note.toSave == nil)
        var kept = note, taken = note
        let keptMine = kept.keepText(seen: MarkdownText("later"))
        #expect(keptMine)
        let tookTheirs = taken.takeOther(seen: MarkdownText("later"))
        #expect(tookTheirs)
        #expect(kept.toSave?.expected.text == "later" && kept.toSave?.new.text == "mine too" && kept.conflict == nil)
        #expect(taken.text?.text == "later" && taken.toSave == nil && !taken.needsDraft)
        // The other side gave up, or wrote the same.
        var back = note, same = note
        back.take(read("a"))
        same.take(read("mine too"))
        #expect(back.conflict == nil && back.toSave?.new.text == "mine too")
        #expect(same.conflict == nil && same.toSave == nil && !same.isEdited)
    }

    @Test func `what was written during a save goes in the next one`() {
        var note = note("a", written: "ab")
        let wrote = note.write("abc")
        #expect(wrote)
        let mustRead = note.saved(read("ab"))
        #expect(!mustRead)
        #expect(note.isEdited && note.toSave?.expected.text == "ab" && note.toSave?.new.text == "abc")
        let mustReadAgain = note.saved(read("abc"))
        #expect(!mustReadAgain && !note.isEdited && !note.needsDraft)
    }

    @Test(arguments: [(UserFile.Problem.noSpace, MarkdownNote.Failure.noSpace), (.failed, .failed), (.readOnly, .readOnly)])
    func `what the disk refused stays on the screen and is tried again`(problem: UserFile.Problem, failure: MarkdownNote.Failure) {
        var note = note("a", written: "mine")
        let mustRead = note.saved(.failure(problem))
        #expect(mustRead == (problem == .readOnly))
        #expect(note.failure == failure && note.text?.text == "mine" && note.needsDraft)
        // The file still looks open to changes, and the failure is not forgotten for that.
        note.take(read("a"))
        #expect(note.failure == failure && note.toSave != nil)
        let mustReadLater = note.saved(read("mine"))
        #expect(!mustReadLater && note.failure == nil && note.toSave == nil)
    }

    @Test func `a file closed to changes only shows, until it is opened again`() {
        var note = note("a", written: "mine")
        let mustRead = note.saved(.failure(.readOnly))
        #expect(mustRead)
        note.take(read("a", isWritable: false))
        #expect(note.isReadOnly && !note.mayWrite && note.toSave == nil && note.needsDraft)
        let wrote = note.write("more")
        #expect(!wrote)
        note.take(read("a"))
        #expect(note.failure == nil && note.toSave?.new.text == "mine")
        let wroteLater = note.write("more")
        #expect(wroteLater)
    }

    @Test(arguments: [
        (UserFile.Problem.missing, MarkdownNote.Trouble.missing), (.denied, .denied), (.tooLarge, .tooLarge), (.failed, .unreadable),
    ])
    func `a file that cannot be read takes nothing from the screen`(problem: UserFile.Problem, trouble: MarkdownNote.Trouble) {
        for written in [nil, "mine"] {
            var note = note("a", written: written)
            note.take(.failure(problem))
            #expect(note.trouble == trouble && note.text?.text == written ?? "a" && note.needsDraft && note.toSave == nil)
            #expect(note.isEdited == (written != nil))
            note.take(read("a"))
            #expect(note.trouble == nil && note.needsDraft == (written != nil))
        }
        var new = MarkdownNote()
        new.take(.failure(problem))
        #expect(new.text == nil && new.trouble == trouble && !new.mayWrite && !new.needsDraft)
    }

    @Test func `what became something else than text keeps the last text`() {
        var note = note("a")
        note.take(.success(UserFile.Version(data: Data([0xFF, 0]), identity: UserFile.Identity(stat()), isWritable: true)))
        #expect(note.trouble == .notText && note.text?.text == "a" && !note.mayWrite && note.toSave == nil && note.needsDraft)
    }

    @Test(arguments: [true, false])
    func `a draft from another window waits for the person, whatever the file has`(byAccident: Bool) {
        for disk in ["a", "theirs"] {
            var note = MarkdownNote(MarkdownText("mine"), byAccident: byAccident)
            #expect(note.needsDraft && note.toSave == nil && !note.mayWrite)
            note.take(read(disk))
            note.take(read(disk))
            #expect(note.conflict == .restored(byAccident: byAccident) && note.toSave == nil && note.other?.text.text == disk)
            var later = note
            later.take(read("later"))
            later.take(read("later"))
            #expect(later.conflict == .again && later.toSave == nil && later.text?.text == "mine")
            let kept = note.keepText(seen: MarkdownText(disk))
            #expect(kept && note.toSave?.expected.text == disk && note.mayWrite)
        }
        // It had arrived after all.
        var note = MarkdownNote(MarkdownText("mine"), byAccident: byAccident)
        note.take(read("mine"))
        #expect(note.conflict == nil && !note.needsDraft)
    }

    @Test(arguments: [true, false])
    func `only a file that changed is said to have changed`(isAsDraftLeftIt: Bool) {
        var note = MarkdownNote(MarkdownText("mine"), byAccident: true)
        note.take(read("a"), isAsDraftLeftIt: isAsDraftLeftIt)
        // Read again, nobody compares it with what the draft had.
        note.take(read("a"))
        #expect(note.conflict == .restored(byAccident: true) && note.isChangedOutside == !isAsDraftLeftIt)
        note.take(read("later"))
        #expect(note.conflict == .again && note.isChangedOutside)
    }

    @Test func `nothing of a file that is not there now may be chosen`() {
        var note = note("a")
        _ = note.write("mine")
        note.take(read("theirs"))
        note.take(.failure(.missing))
        let took = note.takeOther(seen: MarkdownText("theirs")), kept = note.keepText(seen: MarkdownText("theirs"))
        #expect(!took && !kept && note.text?.text == "mine" && note.needsDraft)
    }

    @Test func `the last text of a file that went away gives its place when the file is back`() {
        var note = MarkdownNote(MarkdownText("last"), byAccident: nil)
        note.take(.failure(.missing))
        #expect(note.trouble == .missing && note.text?.text == "last" && note.needsDraft && !note.isEdited)
        note.take(read("back"))
        #expect(note.text?.text == "back" && note.conflict == nil && note.toSave == nil && !note.needsDraft)
    }

    @Test func `two ways of writing the same letter are not the same file`() {
        var note = note("e\u{301}")
        let wrote = note.write("é")
        #expect(wrote && note.isEdited)
        note.take(read("é"))
        #expect(!note.isEdited)
    }
}
