import Foundation
import Testing
@testable import NexoCanvas

@Suite struct MarkdownLookTests {
    @Test(arguments: [
        ("# Título", MarkdownLook.title), ("#Título", .plain), ("## Parte", .plain), ("", .plain), ("#", .plain), (" # a", .plain),
        ("- [x] pronto", .done), ("  * [X] pronto\n", .done), ("- [x]", .done), ("- [x]\n", .done), ("- [ ] falta", .plain),
        ("- [x](https://a.b)", .plain), ("[x] a", .plain), ("- ", .plain), ("- [", .plain),
    ])
    func `a line looks like what it is`(line: String, look: MarkdownLook) {
        let text = "é\n\(line)" as NSString
        #expect(MarkdownLook(of: NSRange(location: 2, length: text.length - 2), in: text) == look)
    }

    @Test(arguments: [
        ("abc", "abXc"), ("abc", ""), ("", "abc"), ("aaa", "aa"), ("aa", "aaa"), ("one\ntwo", "one\nthree\ntwo"),
        ("👩🏽", "👩🏿"), ("a👍b", "a👎b"), ("👍", "👍👍"), ("👍👎", "👎"), ("e\u{301}", "é"), ("x👍", "x"),
    ])
    func `only the part that changed goes`(old: String, new: String) throws {
        let change = try #require(TextChange(from: old, to: new))
        var text = Array(old.utf16)
        text.replaceSubrange(change.range.location..<NSMaxRange(change.range), with: change.letters.utf16)
        #expect(text == Array(new.utf16) && !change.letters.contains("\u{FFFD}"))
        #expect(TextChange(from: new, to: new) == nil)
    }

    @Test func `a place stays with its letters`() throws {
        let change = try #require(TextChange(from: "one\ntwo\nthree", to: "one\nnew line\nthree"))
        #expect([0, 4, 8, 13].map(change.moved) == [0, 4, 13, 18])
        #expect(change.moved(6) >= 4 && change.moved(6) <= 13)
    }

    @Test func `the lines that are only in one of the two`() {
        func between(_ a: String, _ b: String) -> [Set<Int>] {
            let lines = LineDifference.between(a, b)
            return [lines.a, lines.b]
        }
        #expect(between("a\nb\nc", "a\nB\nc") == [[1], [1]])
        #expect(between("a\nb\nc", "a\nb\nc") == [[], []])
        #expect(between("a\nb\nc\nd", "x\na\nc\nd\ny") == [[1], [0, 4]])
        #expect(between("", "a\nb") == [[0], [0, 1]])
        // Too many to go through one by one.
        let long = (0..<3000).map { "a\($0)" }.joined(separator: "\n"), other = (0..<3000).map { "b\($0)" }.joined(separator: "\n")
        #expect(between("t\n" + long, "t\n" + other).map(\.count) == [3000, 3000])
    }
}
