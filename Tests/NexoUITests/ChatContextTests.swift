import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

struct ChatContextTests {
    private let turn = UUID()

    private func context(_ used: Int, of total: Int = 1_000_000, at threshold: Int? = 367_000, _ agent: Agent = .claudeCode) -> ChatContextState {
        ChatContextState(agent: agent, used: used, total: total, threshold: threshold)
    }

    private func replica(_ context: ChatDTO.Context, turns: [ChatDTO.Turn] = [], entries: [ChatDTO.Entry] = [], compacts: Bool = true) -> ChatReplica {
        let chat = ChatDTO.Reference(id: UUID(), project: nil), date = Date(timeIntervalSince1970: 0)
        return ChatReplica(ChatDTO.Snapshot(
            epoch: UUID(), revision: 1,
            summary: .init(chat: chat, provider: .claudeCode, title: "Chat", isTitleManual: false, createdAt: date, updatedAt: date, isActive: false),
            page: .init(entries: entries, turns: turns, hasMore: false, revision: 1), turn: turns.last, live: [], questions: [],
            draft: .init(revision: UUID(), draft: nil),
            selection: .init(revision: UUID(), desired: nil, confirmedPermission: nil, status: .confirmed),
            capabilities: .init(readsContext: true, compacts: compacts), connection: .closed, continuity: .new, isStorageFailing: false,
            recovery: nil, context: context
        ))
    }

    private func compaction(_ state: ChatDTO.Compaction.State, before: Int? = nil, after: Int? = nil, at second: Double = 200) -> ChatDTO.Compaction {
        .init(id: UUID(), turnID: nil, origin: .manual, state: state, before: before, after: after, failure: nil, at: .init(timeIntervalSince1970: second))
    }

    @Test(arguments: [
        (0, "0"), (980, "980"), (1_499, "1 mil"), (123_400, "123 mil"), (999_600, "1 milhão"), (1_000_000, "1 milhão"),
        (1_240_000, "1,2 milhão"), (2_000_000, "2 milhões"),
    ])
    func `tokens are counted as people say them`(count: Int, text: String) { #expect(ChatTexts.tokens(count) == text) }

    @Test func `the words and the colour say the same about how close it is`() {
        #expect(context(123_000).level == .normal)
        #expect(context(123_000).percent == "12% usado" && context(123_000).amount == "123 mil de 1 milhão")
        #expect(context(123_000).explanation == "O Claude compacta sozinho perto de 367 mil.")
        #expect(context(300_000).level == .warning)
        #expect(context(300_000).explanation == "Perto de compactar. O Claude faz isso sozinho em 367 mil.")
        #expect(context(340_000).explanation == "Vai compactar em breve. O Claude faz isso sozinho em 367 mil.")
        #expect(context(123_000).spoken == "Contexto, 12% usado, 123 mil de 1 milhão. Compacta sozinho perto de 367 mil.")
    }

    @Test func `without a place to compact the window of the model is the measure`() {
        let codex = context(218_000, of: 272_000, at: nil, .codex)
        #expect(codex.mark == nil && codex.level == .warning)
        #expect(codex.explanation == "Perto de encher. O Codex compacta sozinho quando precisa.")
        #expect(context(10, of: 100, at: nil, .antigravity).explanation == "O Antigravity compacta sozinho perto do limite.")
        // One that makes no sense is as none.
        #expect(context(10, of: 100, at: 500).mark == nil)
    }

    @Test func `who keeps everything is told that the chat stops`() {
        var state = context(340_000)
        state.compactsByItself = false
        #expect(state.mark == nil && state.level == .normal)
        #expect(state.explanation == "Compactar sozinho está desligado. Se encher, este chat para até você compactar.")
    }

    @Test func `there is no ring without a measure that makes sense`() {
        let scene = ChatScene(agent: .claudeCode), now = Date()
        func state(_ usage: ChatDTO.ContextUsage?) -> ChatContextState? { ChatTranslation.context(replica(.init(usage: usage)), scene, isAsked: false) }
        #expect(state(nil) == nil)
        #expect(state(.init(used: 1, total: 0, threshold: nil, readAt: now)) == nil)
        #expect(state(.init(used: -1, total: 10, threshold: nil, readAt: now)) == nil)
        #expect(state(.init(used: 20, total: 10, threshold: nil, readAt: now))?.use == 1)
    }

    @Test func `each way that a compaction goes has its own words`() {
        func line(_ compaction: ChatDTO.Compaction, compacts: Bool = true) -> ChatItem.Body? {
            ChatTranslation.compaction(replica(.init(compaction: compaction), compacts: compacts))?.body
        }
        #expect(line(compaction(.running)) == .compaction(.running))
        #expect(line(compaction(.failed)) == .compaction(.failed(canRetry: true)))
        #expect(line(compaction(.failed), compacts: false) == .compaction(.failed(canRetry: false)))
        #expect(line(compaction(.unknown)) == .compaction(.unconfirmed))
        // This one is an entry of the conversation.
        #expect(line(compaction(.completed)) == nil)
        #expect(ChatCompactionLine.done(before: 352_000, after: 41_000).text == "Contexto compactado · 352 mil → 41 mil")
        #expect(ChatCompactionLine.done(before: 352_000, after: nil).text == "Contexto compactado")
    }

    @Test func `one that failed is forgotten once the conversation goes on`() {
        let later = ChatPieces.turn(turn, .completed, at: 300)
        #expect(ChatTranslation.compaction(replica(.init(compaction: compaction(.failed)), turns: [later])) == nil)
        #expect(ChatTranslation.compaction(replica(.init(compaction: compaction(.running)), turns: [later])) != nil)
    }

    @Test func `a full chat only offers to compact while that is possible and nothing came after`() {
        let scene = ChatScene(agent: .claudeCode), full = ChatPieces.turn(turn, .failed, .contextFull)
        let message = ChatPieces.message("Oi", turn: turn, at: 1)
        func buttons(_ replica: ChatReplica) -> [String] {
            ChatTranslation.items(replica, scene).flatMap { item -> [String] in
                if case .notice(let notice) = item.body { notice.buttons.map(\.title) } else { [] }
            }
        }
        #expect(buttons(replica(.init(), turns: [full], entries: [message])) == ["Compactar"])
        #expect(buttons(replica(.init(), turns: [full], entries: [message], compacts: false)) == [])
        #expect(buttons(replica(.init(compaction: compaction(.running)), turns: [full], entries: [message])) == [])
        let done = ChatDTO.Entry(sequence: 2, changedAt: 2, item: .compaction(compaction(.completed, before: 9000, after: 1000)))
        #expect(buttons(replica(.init(), turns: [full], entries: [message, done])) == [])
    }
}
