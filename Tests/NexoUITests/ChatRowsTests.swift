import CoreGraphics
import Foundation
@testable import NexoUI
import Testing

struct ChatRowsTests {
    @Test func `an answer is text and code, and nothing in it is a link or a page`() {
        let first = "Veja <b>isto</b> [aqui](https://exemplo.test) ![x](https://exemplo.test/x.png)"
        let text = first + "\n\n```swift\nlet a = 1\n\n~~~\n```\n\nPronto."
        #expect(ChatBlocks.split(text) == [
            .text(first),
            .code(language: "swift", "let a = 1\n\n~~~"), .text("Pronto."),
        ])
        #expect(ChatBlocks.split("a\n~~~~\n```\nb\n~~~\n~~~~~") == [.text("a"), .code(language: "", "```\nb\n~~~")])
        // While it arrives.
        #expect(ChatBlocks.split("```sh\nnpm") == [.code(language: "sh", "npm")])
        #expect(ChatBlocks.split("um ``` no meio") == [.text("um ``` no meio")])
        #expect(ChatBlocks.split("\n\n").isEmpty)
    }

    @Test func `a long answer is cut in rows and loses nothing`() {
        let all: [String] = (0..<600).map { "Linha \($0) com ação e 🙂" }
        let lines = all.joined(separator: "\n")
        let pieces = ChatRows.pieces(lines)
        #expect(pieces.count > 3 && pieces.joined(separator: "\n") == lines)
        #expect(pieces.allSatisfy { $0.utf8.count <= ChatRows.textLimit })
        let words = String(repeating: "palavra 🙂 ", count: 900)
        #expect(ChatRows.pieces(words).joined() == words)
        for run in [String(repeating: "é🙂", count: 3_000), "a" + String(repeating: "\u{301}", count: 9_000)] {
            let pieces = ChatRows.pieces(run)
            #expect(pieces.joined() == run)
            #expect(pieces.allSatisfy { $0.utf8.count <= ChatRows.textLimit })
        }
        // A line that ends early does not leave a row almost empty.
        #expect(ChatRows.pieces("a\n" + String(repeating: "b", count: 6_000))[0].utf8.count == ChatRows.textLimit)
        #expect(ChatRows.pieces("") == [""])
    }

    @Test func `the rows of an item have their own names and join`() {
        let rows = ChatRows.make(ChatItem(id: "a", body: .agent(String(repeating: "linha\n", count: 1_500) + "```\nx\n```")))
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(!rows[0].isContinuation && rows[1].isContinuation && !rows[rows.count - 1].isContinuation)
        #expect(ChatRows.make(ChatItem(id: "b", body: .agent(""))).isEmpty)
        #expect(ChatRows.make(ChatItem(id: "c", body: .stop(.goingBack))).count == 1)
        #expect(ChatRows.make(ChatItem(id: "d", body: .thinking("```\nx"))).map(\.content) == [.thinking("```\nx")])
    }

    @Test func `a message that may not have gone says so below it and never goes alone`() throws {
        let sent = ChatRows.make(ChatItem(id: "a", body: .person(.init(text: "oi"))))
        #expect(sent.count == 1)
        let rows = ChatRows.make(ChatItem(id: "a", body: .person(.init(text: "oi", delivery: .unconfirmed))))
        guard case .item(.notice(let notice))? = rows.last?.content else {
            Issue.record("no notice")
            return
        }
        #expect(rows.count == 2 && notice.title == "Não deu para confirmar se a mensagem foi enviada.")
        #expect(notice.buttons == [.init(id: "retry", title: "Enviar de novo")])
    }

    @Test func `an answer without an end stops being shown and says so`() {
        let rows = ChatRows.make(ChatItem(id: "a", body: .agent(String(repeating: "é", count: ChatRows.itemLimit))))
        #expect(rows.last?.content == .text("O resto desta resposta é longo demais para mostrar aqui."))
    }

    private func code(_ text: String) -> ChatCode? {
        let answer = "```\n" + text + "\n```"
        guard case .code(let code)? = ChatRows.make(ChatItem(id: "a", body: .agent(answer))).first?.content else { return nil }
        return code
    }

    @Test func `long code shows its start and keeps all of it`() throws {
        let lines: [String] = (0..<300).map { "linha \($0)" }
        let text = lines.joined(separator: "\n")
        let long = try #require(code(text))
        #expect(long.hiddenLines == 180 && long.text == text && long.shown.hasSuffix("linha 119"))
        let line = String(repeating: "x", count: 90_000)
        let wide = try #require(code("\(line)\ny"))
        #expect(wide.shown.count < 5_000)
        #expect(wide.shown.hasSuffix("…"))
        #expect(wide.hiddenLines == 1)
    }

    @Test func `a very long message shows its start`() {
        let text = String(repeating: "palavra ", count: 2_000)
        let mentions = [("A", 8), ("B", 15_000)].map { ChatMentionChip(target: .chat($0.0), name: $0.0, offset: $0.1) }
        let message = ChatPersonMessage(text: text, mentions: mentions)
        let bubble = ChatRows.bubble(message)
        #expect(bubble.isCut && bubble.text.hasSuffix("…") && bubble.mentions.map(\.name) == ["A"])
        #expect(!ChatRows.bubble(ChatPersonMessage(text: "oi")).isCut)
    }
}

struct ChatListLayoutTests {
    private func id(_ index: Int) -> ChatRow.ID { .init(item: "\(index)", part: 0) }

    private func layout(_ count: Int, height: CGFloat = 40) -> ChatListLayout {
        var layout = ChatListLayout(top: 20, bottom: 10)
        layout.setRows((0..<count).map { .init(id: id($0), gap: $0 == 0 ? 0 : 10, height: height) }, keeping: [])
        return layout
    }

    @Test func `only the rows that show are found`() {
        let layout = layout(10_000)
        // The rows, the gaps between them and the margins.
        let height: CGFloat = 400_000 + 99_990 + 30
        #expect(layout.height == height)
        #expect(layout.frame(0) == 20...60)
        #expect(layout.frame(1) == 70...110)
        #expect(layout.rows(from: 0, to: 10) == 0..<0)
        #expect(layout.rows(from: 65, to: 100) == 1..<2)
        #expect(layout.rows(from: 60, to: 130) == 0..<3)
        #expect(layout.rows(from: 1e9, to: 2e9).isEmpty)
        #expect(ChatListLayout().rows(from: 0, to: 900).isEmpty)
    }

    @Test func `what is on the screen stays when a height above it is known`() throws {
        var layout = layout(100)
        let anchor = try #require(layout.anchor(at: 2_000))
        layout.measure([(3, 140), (4, 10)])
        #expect(layout.offset(of: anchor) == 2_070)
        layout.measure([(90, 400)])
        #expect(layout.offset(of: anchor) == 2_070)
    }

    @Test func `a row keeps its height only while it is the same`() {
        var layout = layout(3)
        layout.measure([(0, 100), (1, 100), (2, 100)])
        layout.setRows((0..<4).map { .init(id: id($0), gap: 0, height: 25) }, keeping: [id(0), id(2), id(3)])
        #expect(layout.rows.map(\.height) == [100, 25, 100, 25])
        #expect(layout.rows.map(\.isMeasured) == [true, false, true, false])
        #expect(layout.height == 280)
        layout.forgetHeights()
        #expect(layout.rows.allSatisfy { !$0.isMeasured } && layout.height == 280)
        layout.setRows([], keeping: [])
        #expect(layout.height == 30 && layout.anchor(at: 5) == nil)
    }
}
