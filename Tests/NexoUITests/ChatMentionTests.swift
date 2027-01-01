import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

struct ChatMentionTests {
    private func query(_ text: String) -> ChatMentionQuery? { .find(in: text, caret: text.utf16.count) }

    private func chat(_ name: String) -> ChatMentionCandidate {
        .init(target: .chat(name), name: name, place: "app-pedidos", agent: .codex)
    }

    private func file(_ name: String) -> ChatMentionCandidate { .init(target: .file("src/\(name)"), name: name, place: "src") }

    @Test func `an at sign opens only at the start of a word`() {
        #expect(query("@") == ChatMentionQuery(start: 0, text: ""))
        #expect(query("🙂 veja @pai") == ChatMentionQuery(start: 8, text: "pai"))
        #expect(query("(@pai")?.text == "pai" && query("a\n@b")?.start == 2 && query("\u{FFFC}@b")?.text == "b")
        #expect(query("ana@exemplo") == nil && query("sem nada") == nil && query("") == nil)
        #expect(query("@a\nb") == nil && query("@a\u{FFFC}b") == nil)
        #expect(query("@" + String(repeating: "a", count: 200)) == nil)
        #expect(ChatMentionQuery.find(in: "@painel", caret: 3)?.text == "pa")
        #expect(ChatMentionQuery.find(in: "@a", caret: 50) == nil)
    }

    @Test func `the part of the name that was written stands out`() {
        #expect(ChatMentionQuery(start: 0, text: "acao").match(in: "Botão de Ação") == NSRange(location: 9, length: 4))
        #expect(ChatMentionQuery(start: 0, text: "src/Lis").match(in: "Lista.tsx") == NSRange(location: 0, length: 3))
        #expect(ChatMentionQuery(start: 0, text: "").match(in: "Lista") == nil)
    }

    @Test func `chats and files share the room of the list`() {
        let chats = (0..<10).map { chat("Chat \($0)") }, files = (0..<10).map { file("Tela\($0).tsx") }
        func counts(
            _ query: String, _ chats: [ChatMentionCandidate], _ files: [ChatMentionCandidate], looking: Bool = false
        ) -> [Int] {
            let shown = ChatMentionResults(query: query, chats: chats, files: files, isLookingForFiles: looking).shown
            return [shown.chats.count, shown.files.count]
        }
        #expect(counts("", chats, files) == [3, 3])
        #expect(counts("t", chats, files) == [3, 5])
        #expect(counts("t", [], files) == [0, 8])
        #expect(counts("t", chats, []) == [8, 0])
        #expect(counts("t", chats, [], looking: true) == [3, 0])
        #expect(counts("t", chats, Array(files.prefix(2))) == [6, 2])
        #expect(counts("src/", chats, files) == [0, 8])
    }

    private func open(_ text: String, chats: [ChatMentionCandidate] = [], files: [ChatMentionCandidate] = []) -> ChatMentionSession {
        var session = ChatMentionSession()
        session.type(text)
        session.show(ChatMentionResults(query: session.query?.text ?? "", chats: chats, files: files))
        return session
    }

    @Test func `the keys go around and files that arrive do not move them`() {
        var session = ChatMentionSession()
        session.type("@")
        #expect(session.isOpen && session.rows.isEmpty)
        session.move(1)
        session.show(ChatMentionResults(query: "", chats: [chat("A"), chat("B")], isLookingForFiles: true))
        #expect(session.markedRow?.name == "A")
        session.move(1)
        #expect(session.markedRow?.name == "B")
        session.show(ChatMentionResults(query: "", chats: [chat("A"), chat("B")], files: [file("C.tsx")]))
        #expect(session.markedRow?.name == "B" && session.footer?.text == "O agente vai poder ler a conversa inteira.")
        session.move(1)
        #expect(session.markedRow?.name == "C.tsx" && session.footer?.text == "O agente recebe o caminho e pode ler o arquivo.")
        session.move(1)
        #expect(session.markedRow?.name == "A")
        session.move(-1)
        #expect(session.markedRow?.name == "C.tsx")
    }

    @Test func `old results are not of the new text`() {
        var session = open("@p", chats: [chat("Painel")])
        #expect(session.rows.count == 1)
        session.type("@pe")
        #expect(session.isOpen && session.current == nil && session.rows.isEmpty && session.markedRow == nil)
    }

    @Test func `escape closes it until the text changes`() {
        var session = open("@p", chats: [chat("Painel")])
        session.dismiss()
        #expect(!session.isOpen)
        session.update(field: "@p", caret: 2, isTyping: true)
        #expect(!session.isOpen)
        session.type("@pa")
        #expect(session.isOpen)
        session.dismiss()
        session.type("")
        session.type("@pa")
        #expect(session.isOpen)
    }

    @Test func `a space goes on with the search only while something is found`() {
        var session = open("@tela", chats: [chat("Tela de pedidos")])
        session.type("@tela ")
        #expect(session.isOpen)
        session.show(ChatMentionResults(query: "tela "))
        session.type("@tela x")
        session.show(ChatMentionResults(query: "tela x"))
        #expect(session.isOpen && session.current?.isEmpty == true)
        session.type("@tela x ")
        #expect(!session.isOpen)
        // The rest is only text.
        session.type("@tela x e")
        #expect(!session.isOpen)
        session.type("@tela x e @")
        #expect(session.isOpen)
    }

    @Test func `moving the cursor opens nothing`() {
        var session = ChatMentionSession()
        session.update(field: "@painel", caret: 4, isTyping: false)
        #expect(!session.isOpen)
        session = open("@pa", chats: [chat("Painel")])
        session.update(field: "@pa oi", caret: 6, isTyping: false)
        #expect(session.isOpen)
        session.update(field: "oi @pa", caret: 1, isTyping: false)
        #expect(!session.isOpen)
    }

    @Test func `voiceover reads the row and its place`() {
        var row = chat("Painel")
        row.statusText = "Sua vez"
        #expect(row.spoken(at: 0, of: 3) == "Painel, app-pedidos, Sua vez, 1 de 3")
        #expect(file("Lista.tsx").spoken(at: 2, of: 3) == "Arquivo, Lista.tsx, src, 3 de 3")
    }
}

private extension ChatMentionSession {
    mutating func type(_ text: String) { update(field: text, caret: text.utf16.count, isTyping: true) }
}
