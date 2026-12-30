import Foundation
import NexoStorage
import NexoTestSupport
import Testing
@testable import NexoCanvas

@Suite struct MarkdownListTests {
    private func problem(_ name: String) -> MarkdownName.Problem? {
        do throws(MarkdownName.Problem) {
            _ = try MarkdownName(name)
            return nil
        } catch { return error }
    }

    @Test func `a name says what is wrong with it`() {
        for name in ["", "  ", ".md", " .markdown", ".MD"] { #expect(problem(name) == .empty) }
        for name in ["a/b", "../a.md", "/", "a:b.md"] { #expect(problem(name) == .slash) }
        for name in [".hidden.md", "..", "two\nlines.md", "a\u{202E}dm.exe", "a\0", String(repeating: "é", count: 127)] {
            #expect(problem(name) == .invalid)
        }
        for name in ["a", "with space", "\"q\"; $(x)", "-dash", "👩‍👩‍👧"] { #expect(problem(name) == nil) }
    }

    @Test func `it keeps the extension it had`() throws {
        #expect(try MarkdownName(" notes ").value == "notes.md" && MarkdownName("notes.MD").value == "notes.MD")
        #expect(try MarkdownName("notes", inPlaceOf: "old.markdown").value == "notes.markdown")
        #expect(try MarkdownName("notes.txt", inPlaceOf: "old.md").value == "notes.txt.md")
        #expect(MarkdownName.copy(of: "filtros.md") == "filtros-copia.md" && MarkdownName.copy(of: "a.MARKDOWN") == "a-copia.MARKDOWN")
        #expect(MarkdownName.copy(of: "filtros") == "filtros-copia.md")
    }

    @Test(arguments: [
        ("Retorno à lista", "retorno-a-lista.md"), ("", "nota.md"), ("../../etc: \n", "etc.md"), ("!!!", "nota.md"),
        (String(repeating: "word ", count: 90), String(repeating: "word-", count: 11) + "word.md"),
    ])
    func `a note gets a name from its title`(title: String, name: String) throws {
        #expect(try MarkdownName.of(title) == name && MarkdownName(name).value == name)
    }

    @Test func `lists what is in the folder and below it, without leaving it`() throws {
        let made = TestFolder.new("project"), outside = TestFolder.new("outside"), manager = FileManager.default
        defer { [made, outside].forEach { try? manager.removeItem(at: $0) } }
        for (i, name) in [
            "a.md", "docs/b.MD", "docs/deep/c.markdown", "notes.txt", ".git/d.md", "docs/.e.md", "node_modules/x/f.md", "g.md/h.md",
        ].enumerated() {
            let file = made.appending(path: name)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + i))], ofItemAtPath: file.path)
        }
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data().write(to: outside.appending(path: "private.md"))
        try manager.createSymbolicLink(at: made.appending(path: "link"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: made.appending(path: "link.md"), withDestinationURL: outside.appending(path: "private.md"))
        let list = try MarkdownList(in: made.path)
        #expect(list.entries.map(\.file.name) == ["h.md", "c.markdown", "b.MD", "a.md"] && !list.isPartial)
        #expect(list.entries.map(\.folder) == ["g.md", "docs/deep", "docs", ""])
        #expect(try list.entries[3].identity == list.entries[3].file.identity())
        let short = try MarkdownList(in: made.path, entries: 2)
        #expect(short.entries.map(\.file.name) == ["h.md", "c.markdown"] && short.isPartial)
        #expect(try MarkdownList(in: made.path, looking: 3).isPartial)
        #expect(throws: UserFile.Problem.missing) { try MarkdownList(in: made.path + "/none") }
    }

    @Test func `in the home folder nothing makes the Mac ask, and a folder that the person chose there is looked at`() throws {
        let home = TestFolder.new("home"), manager = FileManager.default
        defer { try? manager.removeItem(at: home) }
        for name in [
            "a.md", "Library/b.md", "Documents/c.md", "Documents/app/Library/d.md", "Downloads/e.md", "app/Documents/f.md",
        ] {
            let file = home.appending(path: name)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        // Not even a look at what it has.
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: home.path + "/Library")
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path + "/Library") }
        func names(_ folder: String) throws -> Set<String> {
            Set(try MarkdownList(in: home.path + folder, home: home.path).entries.map(\.file.name))
        }
        #expect(try names("") == ["a.md", "f.md"] && MarkdownList(in: home.path, home: home.path).isPartial)
        #expect(try names("/Documents") == ["c.md", "d.md"] && names("/Documents/app") == ["d.md"])
        #expect(try MarkdownList(in: home.path + "/..", home: home.path).entries.allSatisfy { !$0.folder.hasSuffix("/Downloads") })
    }
}
