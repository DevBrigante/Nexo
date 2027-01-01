import Foundation
@testable import NexoUI
import Testing

struct ChatMentionFilesTests {
    @Test(arguments: [
        ".env", "app/.env.local", "config/prod.env", "keys/server.pem", ".ssh/config", ".git/config", "id_ed25519", "web/node_modules/a.js",
        "../outro/a.md", "a//b.md", "nota\u{202E}dm.exe", "", "APP/.ENV",
    ])
    func `what may have a secret, or is not inside, is not offered`(path: String) {
        #expect(!ChatMentionFiles.isOffered(path))
    }

    @Test(arguments: ["README.md", "src/lista de pedidos.tsx", "build/mapa.txt", "src/environment.ts", "família 👨‍👩‍👧.md"])
    func `the other files are`(path: String) {
        #expect(ChatMentionFiles.isOffered(path))
    }

    @Test func `a file keeps the letters that the disk has, and is only of the folder of the chat`() {
        let folders = ["/Volumes/casa/loja", "/private/casa/loja"]
        let name = "cafe\u{301}.md"
        #expect(ChatMentionFiles.inside(folders, "/private/casa/loja/docs/\(name)")?.utf8.elementsEqual("docs/\(name)".utf8) == true)
        #expect(ChatMentionFiles.inside(folders, "/Volumes/casa/loja-antiga/a.md") == nil)
        #expect(ChatMentionFiles.inside(folders, "/Volumes/casa/loja/") == nil)
        #expect(ChatMentionFiles.inside(["/"], "/a.md") == "a.md")
    }

    @Test func `a row has the name of the file, and the folder that it is in`() {
        let rows = ChatMentionFiles.candidates(["src/telas/Pedidos.tsx", ".env", "LEIA.md"])
        #expect(rows.map(\.name) == ["Pedidos.tsx", "LEIA.md"] && rows.map(\.place) == ["src/telas", ""])
        #expect(rows.first?.target == .file("src/telas/Pedidos.tsx"))
    }
}
