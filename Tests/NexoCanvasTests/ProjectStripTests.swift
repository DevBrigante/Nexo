import Foundation
import Testing
@testable import NexoCanvas

struct ProjectStripTests {
    private func project(_ folder: String) -> Workspace { Workspace(id: UUID(), folder: folder) }
    private func names(_ list: [Workspace], open: UUID?) -> [String] { ProjectStrip.projects(of: list, open: open).map(\.name) }

    @Test func `going from one project to another moves no name`() {
        var list = WorkspaceList(["/p/vendas", "/p/app 10", "/p/app 2", "/p/Blog"].map(project))
        for id in list.workspaces.map(\.id) {
            list.touch(id)
            #expect(names(list.workspaces, open: id) == ["app 2", "app 10", "Blog", "vendas"])
        }
    }

    @Test func `it has the five used last and always the open one`() {
        let list = ["g", "f", "e", "d", "c", "b", "a"].map { project("/p/\($0)") }
        #expect(names(list, open: list[0].id) == ["c", "d", "e", "f", "g"])
        #expect(names(list, open: list[6].id) == ["a", "d", "e", "f", "g"])
        #expect(names(list, open: nil) == ["c", "d", "e", "f", "g"])
        #expect(names([], open: UUID()).isEmpty)
    }

    @Test func `two projects with the same name keep their places`() {
        let list = [project("/y/api"), project("/x/api")]
        #expect(ProjectStrip.projects(of: list, open: nil).map(\.folder) == ["/x/api", "/y/api"])
        #expect(ProjectStrip.projects(of: list.reversed(), open: nil).map(\.folder) == ["/x/api", "/y/api"])
    }

    @Test(arguments: [
        (width: 340, open: 0, [0, 1, 2]), (width: 339, open: 0, [0, 1]), (width: 339, open: 2, [0, 2]),
        (width: 219, open: 1, [1]), (width: 40, open: 2, [2]),
    ] as [(width: CGFloat, open: Int, [Int])])
    func `the last ones leave first, and the open one never does`(width: CGFloat, open: Int, kept: [Int]) {
        #expect(ProjectStrip.fitting([100, 110, 110], open: open, gap: 10, in: width) == kept)
    }
}
