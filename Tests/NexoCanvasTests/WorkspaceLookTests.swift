import Foundation
@testable import NexoCanvas
import NexoTestSupport
import Testing

/// The name, the symbol and the color a person gives to a project, and the projects they take away from the list.
struct WorkspaceLookTests {
    private static let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// With these other fields, as JSON.
    private func workspace(_ fields: String = "", folder: String = "/tmp/loja") throws -> Workspace {
        let json = #"{"id":"\#(Self.id.uuidString)","folder":"\#(folder)"\#(fields.isEmpty ? "" : "," + fields)}"#
        return try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
    }

    private func fields(_ workspace: Workspace) throws -> [String: Any] {
        let encoder = JSONEncoder()
        return try #require(try JSONSerialization.jsonObject(with: encoder.encode(workspace)) as? [String: Any])
    }

    // MARK: The file

    @Test func `a project from before there was a look has the name of its folder, and is written the same`() throws {
        let old = try workspace(#""usesGit":true,"branch":"main""#)
        #expect(old.look == WorkspaceLook() && old.name == "loja" && old.usesGit == true && old.branch == "main")
        #expect(try Set(fields(old).keys) == ["id", "folder", "usesGit", "branch"])
    }

    @Test(arguments: WorkspaceSymbol.emojis.map(WorkspaceSymbol.emoji) + WorkspaceIcon.allCases.map(WorkspaceSymbol.icon))
    func `every symbol comes back from the file`(symbol: WorkspaceSymbol) throws {
        for accent in WorkspaceAccent.allCases {
            var project = try workspace()
            project.look = WorkspaceLook(displayName: "Minha loja", symbol: symbol, accentColor: accent)
            let again = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(project))
            #expect(again == project && again.name == "Minha loja" && again.symbol == symbol && again.accentColor == accent)
        }
    }

    @Test func `a symbol is written with what it is`() throws {
        var project = try workspace()
        project.look.symbol = .emoji("🍕")
        #expect(try fields(project)["symbol"] as? [String: String] == ["emoji": "🍕"])
        project.look = WorkspaceLook(symbol: .icon(.box), accentColor: .lagoon)
        #expect(try fields(project)["symbol"] as? [String: String] == ["icon": "box"])
        #expect(try fields(project)["accentColor"] as? String == "lagoon")
    }

    @Test(arguments: [
        #""symbol":"🍕""#, #""symbol":{}"#, #""symbol":{"emoji":""}"#, #""symbol":{"emoji":"a"}"#, #""symbol":{"emoji":"7"}"#,
        #""symbol":{"emoji":"🍕🍕"}"#, #""symbol":{"emoji":"🍕 "}"#, #""symbol":{"icon":"skull"}"#, #""symbol":{"icon":7}"#,
        #""symbol":{"command":"/bin/sh"}"#, #""symbol":[1]"#, #""symbol":null"#,
        ##""accentColor":"#FF0000""##, #""accentColor":3"#, #""accentColor":null"#, #""accentColor":{}"#,
        #""displayName":7"#, #""displayName":"""#, #""displayName":"  \n ""#, #""displayName":"\u0000\u202E""#, #""displayName":null"#,
    ])
    func `what is wrong in a look counts as not chosen, and the project stays`(field: String) throws {
        let project = try workspace(field)
        #expect(project.look == WorkspaceLook() && project.name == "loja" && project.id == Self.id)
    }

    @Test func `one wrong part leaves the others`() throws {
        let project = try workspace(#""displayName":"Loja","symbol":{"icon":"skull"},"accentColor":"rose""#)
        #expect(project.look == WorkspaceLook(displayName: "Loja", accentColor: .rose))
    }

    @Test func `the list comes back whole, with the look and with what was taken away`() throws {
        let base = TestFolder.new(), file = WorkspaceFile(base: base)
        defer { try? FileManager.default.removeItem(at: base) }
        var list = WorkspaceList(["/tmp/a", "/tmp/b"].map { Workspace(id: UUID(), folder: $0) })
        let (a, b) = (list.workspaces[0].id, list.workspaces[1].id)
        list.setLook(WorkspaceLook(displayName: "Primeiro", symbol: .icon(.star), accentColor: .sun), of: a)
        list.setLook(WorkspaceLook(symbol: .emoji("🚀")), of: b)
        list.remove(b)
        try file.write(list)
        guard case .current(var read) = file.read() else {
            Issue.record("the list was refused")
            return
        }
        #expect(read == list && read.workspaces.map(\.name) == ["Primeiro"])
        read.bringBack(b, in: "/tmp/b")
        #expect(read.workspace(at: "/tmp/b")?.id == b && read.workspace(b)?.symbol == .emoji("🚀"))
    }

    @Test(arguments: [#""removed":7"#, #""removed":[{"id":"x"}]"#, #""removed":[{"id":"\#(id)","folder":"tmp"}]"#, #""removed":null"#])
    func `what is wrong in the ones taken away does not spoil the list`(removed: String) throws {
        let base = TestFolder.new(), file = WorkspaceFile(base: base)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let text = #"{"version":1,"workspaces":[{"id":"\#(UUID())","folder":"/tmp/a"}],\#(removed)}"#
        try Data(text.utf8).write(to: base.appending(path: "workspaces.json"))
        guard case .current(let list) = file.read() else {
            Issue.record("the list was refused")
            return
        }
        #expect(list.workspaces.map(\.folder) == ["/tmp/a"] && list.removed == nil)
    }

    @Test(arguments: [
        #"{"id":"x","folder":"/tmp/x"}"#, #"{"id":"\#(id)"}"#, #"{"id":"\#(id)","folder":7}"#, #"{"id":"\#(id)","folder":"tmp"}"#,
        "{}", "[]", "7", #""x""#, "null",
    ])
    func `a wrong one among the ones taken away takes only itself`(wrong: String) throws {
        let base = TestFolder.new(), file = WorkspaceFile(base: base)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let first = #"{"id":"\#(UUID())","folder":"/tmp/b","displayName":"Diário","symbol":{"emoji":"🌿"},"accentColor":"grass"}"#
        let last = #"{"id":"\#(UUID())","folder":"/tmp/c"}"#
        for removed in [[wrong, first, last], [first, wrong, last], [first, last, wrong], [wrong, first, wrong, last]] {
            let entries = removed.joined(separator: ",")
            let text = #"{"version":1,"workspaces":[{"id":"\#(UUID())","folder":"/tmp/a"}],"removed":[\#(entries)]}"#
            try Data(text.utf8).write(to: base.appending(path: "workspaces.json"))
            guard case .current(let list) = file.read() else {
                Issue.record("the list was refused")
                return
            }
            #expect(list.workspaces.map(\.folder) == ["/tmp/a"] && list.removed?.map(\.folder) == ["/tmp/b", "/tmp/c"])
            let look = WorkspaceLook(displayName: "Diário", symbol: .emoji("🌿"), accentColor: .grass)
            #expect(list.removed?.first?.look == look && list.removed?.last?.look == WorkspaceLook())
        }
    }

    // MARK: The name

    @Test(arguments: [
        ("Loja", "Loja"), ("  Loja   da\tAna \n", "Loja da Ana"), ("a\u{0}b\u{1B}[31m", "ab[31m"), ("\u{202E}abc\u{200B}", "abc"),
        ("açaí 🍕", "açaí 🍕"), ("", nil), (" \n ", nil), ("\u{200B}\u{FEFF}", nil),
    ] as [(String, String?)])
    func `a name has one line and only what is seen`(text: String, clean: String?) {
        #expect(WorkspaceLook.cleanName(text) == clean)
    }

    @Test func `a long name ends at the limit, and marks without end do not make it heavier`() throws {
        #expect(WorkspaceLook.cleanName(String(repeating: "á", count: 500)) == String(repeating: "á", count: 60))
        let heavy = "ab" + String(repeating: "\u{301}", count: 100_000) + "c"
        #expect(WorkspaceLook.cleanName(heavy) == "a")
    }

    @Test func `the name of the folder is not a name of its own, and goes on changing with it`() throws {
        var project = try workspace()
        project.look.displayName = "loja"
        #expect(project.displayName == nil)
        project.folder = "/tmp/mercado"
        #expect(project.name == "mercado")
        project.look.displayName = "Compras"
        #expect(project.name == "Compras" && project.folderName == "mercado")
        #expect(WorkspaceList([project]).matching("compras") == [project])
        #expect(WorkspaceList([project]).matching("mercado") == [project])
    }

    @Test func `a look that changes nothing is plain`() throws {
        let project = try workspace()
        for look in [WorkspaceLook(), WorkspaceLook(displayName: "loja"), WorkspaceLook(displayName: "  ")] {
            #expect(look.isPlain(for: project))
        }
        for look in [WorkspaceLook(displayName: "Loja 2"), WorkspaceLook(symbol: .icon(.box)), WorkspaceLook(accentColor: .sky)] {
            #expect(!look.isPlain(for: project))
        }
    }

    // MARK: The emoji

    @Test(arguments: ["🍕", "❤️", "👩‍👩‍👧‍👦", "🇧🇷", "👍🏽", "1️⃣"])
    func `one drawing is an emoji`(text: String) {
        #expect(WorkspaceSymbol.isEmoji(text))
    }

    @Test(arguments: ["", "a", "1", "#", "🍕🍕", "🍕a", " ", "\u{FE0F}", "é"])
    func `anything else is not`(text: String) {
        #expect(!WorkspaceSymbol.isEmoji(text))
    }

    @Test func `an emoji without end is not one, and nothing puts it in a project`() throws {
        let heavy = "🍕" + String(repeating: "\u{200D}🍕", count: 1000)
        #expect(!WorkspaceSymbol.isEmoji(heavy))
        var project = try workspace()
        project.look.symbol = .emoji(heavy)
        #expect(project.symbol == nil)
    }

    // MARK: The list

    @Test func `one that was taken away comes back with its folder, as it was, and only once`() throws {
        var list = WorkspaceList(["/tmp/a", "/tmp/b"].map { Workspace(id: UUID(), folder: $0) })
        let a = list.workspaces[0].id, look = WorkspaceLook(displayName: "Meu", symbol: .icon(.leaf), accentColor: .grass)
        list.setLook(look, of: a)
        list.remove(a)
        list.remove(a)
        #expect(list.workspaces.map(\.folder) == ["/tmp/b"] && list.removed?.map(\.id) == [a])
        #expect(list.removedWorkspaces(at: "//tmp/a").map(\.id) == [a])
        list.bringBack(a, in: "/tmp/a")
        #expect(list.workspaces.first?.look == look && list.removed == nil && list.workspaces.count == 2)
    }

    /// The folder may have another project now, or Git may not have said which one it is.
    @Test func `opening its folder does not bring back one that was taken away, which stays for later`() throws {
        let base = TestFolder.new(), file = WorkspaceFile(base: base)
        defer { try? FileManager.default.removeItem(at: base) }
        var list = WorkspaceList([Workspace(id: UUID(), folder: "/tmp/a")])
        let a = list.workspaces[0].id
        list.remove(a)
        let other = list.open(folder: "/tmp/a").id
        #expect(other != a && list.workspaces.map(\.id) == [other] && list.removed?.map(\.id) == [a])
        try file.write(list)
        guard case .current(var read) = file.read() else {
            Issue.record("the list was refused")
            return
        }
        #expect(read == list)
        read.remove(other)
        #expect(read.removedWorkspaces(at: "/tmp/a").map(\.id) == [other, a])
        read.bringBack(a, in: "/tmp/b")
        #expect(read.workspaces.map(\.id) == [a] && read.workspace(a)?.folder == "/tmp/b" && read.removed?.map(\.id) == [other])
    }

    @Test func `a terminal that is still alive brings its project back`() throws {
        var list = WorkspaceList([Workspace(id: UUID(), folder: "/tmp/a")])
        let a = list.workspaces[0].id
        list.setLook(WorkspaceLook(accentColor: .violet), of: a)
        list.remove(a)
        list.adopt(a, folder: "/tmp/elsewhere")
        #expect(list.workspaces.map(\.folder) == ["/tmp/a"] && list.workspaces[0].accentColor == .violet && list.removed == nil)
    }

    @Test func `the order by name does not depend on which was used last`() throws {
        var list = WorkspaceList(["/tmp/c", "/tmp/b 10", "/tmp/b 2"].map { Workspace(id: UUID(), folder: $0) })
        list.setLook(WorkspaceLook(displayName: "A primeira"), of: list.workspaces[0].id)
        for id in list.workspaces.map(\.id) {
            list.touch(id)
            #expect(ProjectStrip.byName(list.workspaces).map(\.name) == ["A primeira", "b 2", "b 10"])
        }
    }
}
