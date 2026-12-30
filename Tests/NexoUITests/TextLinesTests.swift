import Foundation
@testable import NexoUI
import Testing

@Suite struct TextLinesTests {
    private static let texts = ["", "a", "\n", "title\none\n\ntwo", "é 👩‍💻\n👍🏽 b\n", "\n\n"]

    @Test(arguments: texts)
    func `each line has its letters and its break, and together they are all of the text`(text: String) {
        let lines = TextLines(text), whole = text as NSString
        #expect(lines.count == text.split(separator: "\n", omittingEmptySubsequences: false).count)
        let ranges = (0..<lines.count).map { lines.range(of: $0) }
        #expect(ranges.map { whole.substring(with: $0) }.joined() == text)
        #expect(lines.range(of: 0...lines.count - 1) == NSRange(location: 0, length: whole.length))
    }

    @Test(arguments: texts)
    func `every place is in the line that has it, and the end is in the last one`(text: String) {
        let lines = TextLines(text)
        for line in 0..<lines.count {
            let range = lines.range(of: line)
            for place in range.location..<max(range.location + 1, NSMaxRange(range)) { #expect(lines.line(at: place) == line) }
        }
        #expect(lines.line(at: (text as NSString).length) == lines.count - 1)
    }

    @Test func `a change takes its lines and the ones beside them`() {
        let lines = TextLines("aa\nbb\ncc\ndd\nee")
        #expect(lines.around(NSRange(location: 0, length: 0)) == 0...1)
        #expect(lines.around(NSRange(location: 7, length: 1)) == 1...3)
        #expect(lines.around(NSRange(location: 4, length: 5)) == 0...4)
        #expect(lines.around(NSRange(location: 14, length: 0)) == 3...4)
        // Of a text that got shorter meanwhile.
        #expect(lines.around(NSRange(location: 90, length: 9)) == 3...4)
    }
}
