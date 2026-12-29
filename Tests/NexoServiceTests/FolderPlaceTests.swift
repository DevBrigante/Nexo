import Foundation
@testable import NexoService
import Testing

struct FolderPlaceTests {
    @Test(arguments: [
        ("/a/b", "/a/b", ""), ("/a/b/c d/e", "/a/b", "/c d/e"), ("/a/b", "/", "/a/b"), ("/a/bc", "/a/b", nil), ("/a", "/a/b", nil),
        ("a/b", "/", nil), ("/a//b", "/a", "//b"),
        // For Swift, a mark after a bar makes one character with it. For the disk it is the start of a name.
        ("/a/\u{301}sub", "/a", "/\u{301}sub"), ("/a/\u{301}sub/x", "/a/\u{301}sub", "/x"), ("/\u{301}a", "/", "/\u{301}a"),
        ("/a/\u{301}sub", "/a/sub", nil),
        // The same name in the two ways that an accent is written.
        ("/caf\u{E9}/x", "/cafe\u{301}", "/x"), ("/cafe\u{301}/x", "/caf\u{E9}", "/x"),
    ] as [(String, String, String?)])
    func `where a path is in a folder is told by its names`(path: String, folder: String, rest: String?) {
        #expect(FolderPlace.writtenRest(of: path, in: folder).map { Array($0.utf8) } == rest.map { Array($0.utf8) })
    }

    @Test func `a path is cut at its last bar, whatever comes after it`() {
        #expect(FolderPlace.split("/")?.name == nil)
        for (path, parent, name) in [
            ("/a", "/", "a"), ("/a/b", "/a", "b"), ("/a/\u{301}sub", "/a", "\u{301}sub"), ("/\u{301}a", "/", "\u{301}a"),
        ] {
            let parts = FolderPlace.split(path)
            #expect(parts?.parent == parent && parts.map { Array($0.name.utf8) } == Array(name.utf8))
        }
    }

    @Test func `a path loses its links also when its end is not there`() throws {
        let disk = try Disk(), there = try disk.folder("trees/a"), link = disk.base + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: disk.base + "/trees")
        for (path, resolved) in [
            (link + "/a", there), (link + "/b/\u{301}c", disk.base + "/trees/b/\u{301}c"), (disk.base + "/x", disk.base + "/x"), ("/", "/"),
        ] {
            #expect(FolderPlace.resolved(path) == resolved)
        }
    }
}
