import Foundation
import NexoStorage
import Testing
@testable import NexoCanvas

@Suite struct MarkdownPlaceTests {
    @Test(arguments: ["", "/", "a//b.md", "a/../b.md", "./b.md", "/a/..", "a/", "a\0.md", String(repeating: "a", count: 1025)])
    func `what is not the path of a file is refused`(path: String) { #expect(FileReference(path) == nil) }

    @Test func `inside the project the path is of the project, and only there`() throws {
        func path(_ folder: String, in project: String) -> String? {
            FileReference(UserFile(folder: folder, name: "filters.md"), project: project)?.path
        }
        #expect(path("/work/orders/docs", in: "/work/orders") == "docs/filters.md")
        #expect(path("/work/orders", in: "/work/orders") == "filters.md")
        #expect(path("/work/orders-old", in: "/work/orders") == "/work/orders-old/filters.md")
        #expect(path("/", in: "/work") == "/filters.md" && path("/", in: "/") == "filters.md")
        let outside = try #require(FileReference("/filters.md"))
        #expect(try !outside.isInProject && outside.file(inProject: "/gone") == UserFile(folder: "/", name: "filters.md"))
        let deep = try #require(FileReference("/work/docs/filters.md"))
        #expect(try deep.file(inProject: "/gone").folder == "/work/docs" && deep.name == "filters.md")
        #expect(deep.renamed(to: "new.md")?.path == "/work/docs/new.md" && deep.renamed(to: "../new.md") == nil)
        #expect(FileReference("filters.md")?.renamed(to: "new.md")?.path == "new.md")
    }
}
