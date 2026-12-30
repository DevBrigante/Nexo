import Foundation
import NexoTestSupport
import Testing
@testable import NexoCanvas

@Suite struct MarkdownTextTests {
    private func text(_ text: String) throws -> MarkdownText { try #require(MarkdownText(Data(text.utf8))) }

    @Test(arguments: [
        "", "\n", "a", "a\n", "a\r\nb\r\n", "a\rb", "a\r\nb\nc\r", "\r\r\n\n", "\u{FEFF}# Título\r\n\r\nação", "\u{FEFF}",
        "e\u{301} é \u{2028} \u{85} \u{0B} \u{FEFF} 👩‍👩‍👧 \u{1B}[31m\t",
    ])
    func `what was not changed goes back byte by byte`(whole: String) throws {
        let data = Data(whole.utf8), read = try #require(MarkdownText(data))
        #expect(read.data == data && read.byteCount == data.count)
        #expect(!read.text.utf8.contains(0x0D) && !read.text.utf8.starts(with: [0xEF, 0xBB, 0xBF]))
        // Written and taken back.
        var changed = read
        let end = NSRange(location: read.text.utf16.count, length: 0)
        changed.write(read.text + "x", edits: [Note.Edit(end, "x")])
        #expect(changed != read && changed.data == data + Data("x".utf8) && changed.byteCount == data.count + 1)
        changed.write(read.text)
        #expect(changed == read && changed.data == data)
    }

    @Test(arguments: [[0xFF, 0xFE, 0x61, 0x00], [0x61, 0x00, 0x62], [0xC3], [0xE1, 0x6C, 0xE1], [0xED, 0xA0, 0x80]] as [[UInt8]])
    func `what is not text is not opened as if it were`(bytes: [UInt8]) {
        #expect(MarkdownText(Data(bytes)) == nil)
    }

    @Test func `a new line ends as the others of the file`() throws {
        var all = try text("a\r\nb\r\n")
        all.write("a\nnew\nb\n", edits: [Note.Edit(NSRange(location: 2, length: 0), "new\n")])
        #expect(all.data == Data("a\r\nnew\r\nb\r\n".utf8))
        var none = try text("a")
        none.write("a\nb")
        #expect(none.data == Data("a\nb".utf8))
        // With all of its lines gone, it still remembers.
        all.write("")
        all.write("x\ny")
        #expect(all.data == Data("x\r\ny".utf8))
    }

    @Test(arguments: [true, false])
    func `where they are not all the same, each line keeps its own`(withEdits: Bool) throws {
        func change(_ range: NSRange, _ letters: String) throws -> String {
            var read = try text("one\r\ntwo\nthree\rfour\r\nfive")
            let whole = NSMutableString(string: read.text)
            whole.replaceCharacters(in: range, with: letters)
            read.write(whole as String, edits: withEdits ? [Note.Edit(range, letters)] : [])
            #expect(read.text == whole as String)
            return String(decoding: read.data, as: UTF8.self)
        }
        #expect(try change(NSRange(location: 0, length: 0), "x").utf8.elementsEqual("xone\r\ntwo\nthree\rfour\r\nfive".utf8))
        // One more after the second, and the second and the third made one.
        // Only who saw it being written knows which line it came out of.
        let split = try change(NSRange(location: 7, length: 0), "\nx")
        #expect(split.utf8.elementsEqual("one\r\ntwo\nx\(withEdits ? "\n" : "\r")three\rfour\r\nfive".utf8))
        #expect(try change(NSRange(location: 5, length: 4), "").utf8.elementsEqual("one\r\nthree\rfour\r\nfive".utf8))
        #expect(try change(NSRange(location: 7, length: 1), " ").utf8.elementsEqual("one\r\ntwo three\rfour\r\nfive".utf8))
        #expect(try change(NSRange(location: 0, length: 23), "x") == "x")
    }

    @Test(arguments: [("a\rb\nc", 2), ("\ra\r\rb\n\nc", 4), ("a\r\nb\rc\nd", 4)])
    func `no line is lost between two that end in other ways`(whole: String, letter: Int) throws {
        for withEdits in [true, false] {
            var read = try text(whole)
            let range = NSRange(location: letter, length: 1), left = NSMutableString(string: read.text)
            #expect(left.substring(with: range) != "\n")
            left.replaceCharacters(in: range, with: "")
            read.write(left as String, edits: withEdits ? [Note.Edit(range, "")] : [])
            let again = try #require(MarkdownText(read.data))
            #expect(again == read && again.text.utf8.elementsEqual((left as String).utf8) && read.byteCount == read.data.count)
            // The rest of the file is as it was.
            #expect(read.data.count == whole.utf8.count)
        }
    }

    @Test func `two lines that say the same are told apart by what was written`() throws {
        var read = try text("a\r\na\n")
        read.write("a\n", edits: [Note.Edit(NSRange(location: 0, length: 2), "")])
        #expect(read.data == Data("a\n".utf8))
        // Edits that lead to something else are left aside.
        read = try text("a\r\nb\nc")
        read.write("a\nb\nc\nd", edits: [Note.Edit(NSRange(location: 90, length: 2), "\n"), Note.Edit(NSRange(location: NSNotFound, length: 1), "")])
        #expect(read.data == Data("a\r\nb\nc\nd".utf8))
    }

    @Test func `with one line left, it is the same as a file that never had another`() throws {
        var one = try text("a\r\nb")
        one.write("a")
        #expect(try one == text("a") && one.data == text("a").data)
        one.write("a\nb")
        #expect(try one == text("a\r\nb") && one != text("a\nb"))
    }

    @Test func `it does not grow past the limit, and one that is already larger may shrink`() throws {
        let line = String(repeating: "a", count: 1023) + "\n"
        let full = try text(String(repeating: line, count: 1024))
        #expect(full.byteCount == MarkdownText.byteLimit)
        #expect(!full.accepts(full.text + "a") && full.accepts(String(full.text.dropLast())))
        // The breaks count as they are in the file.
        let crlf = try text(String(repeating: String(repeating: "a", count: 1022) + "\r\n", count: 1024))
        #expect(!crlf.accepts(crlf.text + "a") && crlf.accepts(String(crlf.text.dropFirst())))
    }

    @Test func `a note leaves as a file with its marks, and without its reminder`() {
        let time = WallTime(year: 2027, month: 1, day: 4, hour: 9, minute: 0)
        var note = Note(
            id: UUID(), kind: .tasks, text: "Antes de publicar\nRevisar filtros\n\nTestar", done: [1], reminder: NoteReminder(at: time)
        )
        #expect(MarkdownText(note).text == "Antes de publicar\n- [x] Revisar filtros\n\n- [ ] Testar")
        note.kind = .reminder
        #expect(MarkdownText(note).text == note.text && MarkdownText(note).data == Data(note.text.utf8))
    }
}
