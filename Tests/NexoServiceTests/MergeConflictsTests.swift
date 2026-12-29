import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

@Suite struct MergeConflictsTests {
    private static let tree = String(repeating: "0a", count: 20), blob = String(repeating: "0b", count: 20)

    private static func answer(_ stages: [String], _ messages: [String], end: String = "\0") -> Data {
        Data(([tree] + stages + [""] + messages).joined(separator: "\0").utf8) + Data(end.utf8)
    }

    private static func stages(_ numbers: [Int], mode: String = "100644", _ path: String = "f") -> [String] {
        numbers.map { "\(mode) \(blob) \($0)\t\(path)" }
    }

    private static let contents = ["1", "f", "CONFLICT (contents)", "words"], deletion = ["1", "f", "CONFLICT (modify/delete)", "words"]

    @Test func `each kind is told by the versions that there are and by the reason of Git`() throws {
        let merging = ["2", "f", "g", "Auto-merging", "words"]
        for (numbers, reason, kind) in [
            ([1, 2, 3], Self.contents, ConflictFile.Kind.contents), ([2, 3], Self.contents, .addedInBoth),
            ([1, 2], Self.deletion, .deletedInSource), ([1, 3], Self.deletion, .deletedInTarget),
        ] {
            let found = try #require(MergeConflicts(Self.answer(Self.stages(numbers), merging + reason)))
            #expect(found.tree == Self.tree && found.files.map(\.kind) == [kind] && found.files.map(\.path) == [Data("f".utf8)])
        }
        // A clean one only has the tree.
        #expect(MergeConflicts(Data((Self.tree + "\0").utf8))?.files.isEmpty == true)
    }

    @Test(arguments: [
        // Reasons that are not known, now or in another version of Git, whatever the versions say.
        (stages([1, 2, 3]), ["1", "f", "CONFLICT (binary)", "words"] + contents), (stages([1, 2, 3]), ["1", "f", "CONFLICT (new)", "words"]),
        (stages([1, 2, 3]), contents + ["2", "f", "g", "CONFLICT (rename/delete)", "words"]), (stages([1, 2, 3]), ["1", "f", "contents", "words"]),
        // Versions that say something else.
        (stages([1, 2]), contents), (stages([3]), contents), (stages([1, 2, 3]), deletion), (stages([2]), deletion), (stages([3]), deletion),
        (stages([1, 2, 3], mode: "120000"), contents), (stages([1, 2, 3], mode: "160000"), contents), (stages([1, 2], mode: "120000"), deletion),
        (stages([1, 2]) + stages([3], mode: "120000"), contents), (stages([2]) + stages([3], mode: "100755"), contents),
        (stages([1], mode: "100755") + stages([2]) + stages([3]), contents.dropLast() + ["words", "1", "g"]),
        // One without the other, or twice.
        (stages([1, 2, 3]), []), ([], contents), (stages([1, 2, 3]) + stages([1, 2, 3], "g"), contents), (stages([1, 2, 3]), contents + contents),
        (stages([1, 2, 3]), contents + deletion), (stages([1, 2, 2, 3]), contents), (stages([1, 2, 3, 4]), contents),
        (stages([1, 2]) + stages([1, 2, 3], "g") + stages([3]), contents + ["1", "g"] + contents.dropFirst(2)),
        (stages([1, 2, 3]), ["2", "f", "g"] + contents.dropFirst(2)),
        // Not what Git writes.
        (["100644 \(blob) 1"], contents), (["100644 xyz 1\tf"], contents), (stages([1, 2, 3], ""), contents),
        (stages([1, 2, 3]), ["x"] + contents.dropFirst()), (stages([1, 2, 3]), ["9223372036854775807"] + contents.dropFirst()),
        (stages([1, 2, 3]), ["-1"] + contents.dropFirst()), (stages([1, 2, 3]), ["0", "CONFLICT (contents)", "words"]),
    ] as [([String], [String])])
    func `whatever is not known is no conflict to choose`(stages: [String], messages: [String]) {
        #expect(MergeConflicts(Self.answer(stages, messages)) == nil)
    }

    @Test func `an answer that is not whole is no answer`() {
        let whole = Self.answer(Self.stages([1, 2, 3]), Self.contents)
        #expect(MergeConflicts(whole) != nil)
        #expect(MergeConflicts(Self.answer(Self.stages([1, 2, 3]), Self.contents, end: "")) == nil)
        for count in 0..<whole.count where count != Self.tree.count + 1 { #expect(MergeConflicts(whole.prefix(count)) == nil) }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ConflictRegionsTests {
    private static let target = String(repeating: "a1", count: 20), source = String(repeating: "b2", count: 20)
    private static let start = "<<<<<<< \(target)\n", end = ">>>>>>> \(source)\n"

    private func text(_ marked: String, _ target: String, _ source: String) -> ConflictText? {
        ConflictRegions(
            marked: Data(marked.utf8), target: Data(target.utf8), source: Data(source.utf8), targetCommit: Self.target, sourceCommit: Self.source
        )?.text
    }

    @Test func `the parts give each side back`() {
        #expect(text("x\n\(Self.start)m\n=======\n\(Self.end)y\n", "x\nm\ny\n", "x\ny\n") == ConflictText(segments: [
            .common(["x"]), .conflict(target: ["m"], source: []), .common(["y"]),
        ]))
        // With the names that each side gives to the file.
        #expect(text("<<< \(Self.target):a\nm\n===\ns\n>>> \(Self.source):b\n", "m\n", "s") == ConflictText(
            segments: [.conflict(target: ["m"], source: ["s"])], sourceEndsWithoutNewline: true
        ))
        // Safe to show, and the two sides are never the same on the screen.
        #expect(text("\(Self.start)\tm\u{202E}\u{1B}\n=======\ns\n\(Self.end)", "\tm\u{202E}\u{1B}\n", "s\n")
            == ConflictText(segments: [.conflict(target: ["    m"], source: ["s"])]))
        #expect(text("\(Self.start)a\u{200B}\u{1B}\n=======\na\n\(Self.end)", "a\u{200B}\u{1B}\n", "a\n")
            == ConflictText(segments: [.conflict(target: ["a\u{FFFD}␛"], source: ["a"])]))
    }

    @Test(arguments: [
        // One of the sides is not what the marks say: more, less, or another thing.
        ("\(start)m\n=======\ns\n\(end)", "m\nz\n", "s\n"), ("\(start)m\n=======\ns\n\(end)", "", "s\n"), ("\(start)m\n=======\ns\n\(end)", "m\n", "z\n"),
        ("x\n\(start)m\n=======\ns\n\(end)", "m\n", "s\n"), ("\(start)m\n=======\ns\n\(end)y\n", "m\ny\n", "s\n"),
        // Only the last line of a side may have a line break that is not its own.
        ("\(start)m\n=======\ns\n\(end)y\n", "my\n", "s\ny\n"), ("x\n\(start)m\n=======\ns\n\(end)", "x\nm\n", "xs\n"),
        ("\(start)m\n\n=======\ns\n\(end)", "m", "s\n"), ("x\n", "x", "x"),
        // Without a conflict, or with one that does not end.
        ("x\n", "x\n", "x\n"), ("", "", ""), ("\(start)m\n=======\ns\n", "m\n", "s\n"), ("\(start)m\ns\n\(end)", "m\n", "s\n"),
        ("\(start)m\n=======\ns\n>>>>>>>> \(source)\n", "m\n", "s\n"), ("\(start)m\n========\ns\n\(end)", "m\n", "s\n"),
        // It would still have a mark of this merge.
        ("x\n\(start)m\n=======\ns\n\(end)", "x\n\(start)m\n", "x\ns\n"), ("\(start)m\n=======\ns\n\(end)", "m\n", "s\n\(end)"),
        // Not a text.
        ("\(start)m\0\n=======\ns\n\(end)", "m\0\n", "s\n"),
    ])
    func `what is not certain is not shown`(marked: String, target: String, source: String) {
        #expect(text(marked, target, source) == nil)
    }

    @Test func `a line that looks like a mark is told by the sides, and one that could be either is not`() {
        let line = "=======\n"
        #expect(text(Self.start + "m\n" + line + line + "s\n" + Self.end, "m\n", line + "s\n")
            == ConflictText(segments: [.conflict(target: ["m"], source: ["=======", "s"])]))
        #expect(text(Self.start + "m\n" + line + line + "s\n" + Self.end, "m\n" + line, "s\n")
            == ConflictText(segments: [.conflict(target: ["m", "======="], source: ["s"])]))
        #expect(ConflictRegions(
            marked: Data((Self.start + line + line + line + Self.end).utf8), target: Data(line.utf8), source: Data(line.utf8),
            targetCommit: Self.target, sourceCommit: Self.source
        )?.parts == [.conflict(target: 1..<2, source: 3..<4)])
        // Here the first one could be the mark, and the second one too.
        #expect(text(Self.start + line + line + Self.end + line, line + line, line) == nil)
        // Looking for the right one of thousands ends soon.
        let many = String(repeating: line, count: 19_000)
        #expect(text(Self.start + many + line + many + "s\n" + Self.end, many, many + "s\n") == nil)
    }

    @Test func `a deletion shows what is left`() {
        #expect(ConflictRegions.text(ofDeletion: .deletedInSource, left: Data("a\nb".utf8))
            == ConflictText(segments: [.conflict(target: ["a", "b"], source: [])], targetEndsWithoutNewline: true))
        #expect(ConflictRegions.text(ofDeletion: .deletedInTarget, left: Data("a\n".utf8))
            == ConflictText(segments: [.conflict(target: [], source: ["a"])]))
        for left in [Data([0]), Data([0xFF]), Data(repeating: 0x61, count: ConflictLimits.versionBytes + 1)] {
            #expect(ConflictRegions.text(ofDeletion: .deletedInTarget, left: left) == nil)
        }
    }
}
