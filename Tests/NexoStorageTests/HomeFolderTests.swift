import Foundation
@testable import NexoStorage
import NexoTestSupport
import Testing

@Suite struct HomeFolderTests {
    @Test func `only from the home folder, or from above it, there is something not to look into`() throws {
        let made = TestFolder.new("mac"), manager = FileManager.default
        defer { try? manager.removeItem(at: made) }
        let home = made.path + "/people/ana"
        try manager.createDirectory(atPath: home + "/Documents/app", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: made.path + "/people/ana-old", withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: made.path + "/link", withDestinationPath: home)
        func closed(_ folder: String) -> Set<String> { HomeFolder.closedFolders(from: made.path + folder, home: home) }
        let names: Set<String> = ["Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
        #expect(closed("/people/ana") == names && closed("/link") == names)
        #expect(closed("/people") == Set(names.map { "ana/" + $0 }))
        #expect(HomeFolder.closedFolders(from: "/", home: home).allSatisfy { $0.contains("/people/ana/") && !$0.hasPrefix("/") })
        for other in ["/people/ana/Documents", "/people/ana/Documents/app", "/people/ana-old"] { #expect(closed(other).isEmpty) }
        func path(_ folder: String) -> String? { HomeFolder.path(of: made.path + folder, from: home) }
        #expect(path("/link/Documents/app") == "Documents/app" && path("/people/ana") == "" && path("/people/ana-old") == nil)
    }
}
