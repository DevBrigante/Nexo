import Foundation
import NexoCanvas
import Testing
@testable import NexoProtocol
@testable import NexoUI

private let home = "/tmp/sample-user"

@Suite struct GroupRowTests {
    private let a = UUID(), b = UUID(), c = UUID()

    private func source(
        _ terminal: UUID, _ agent: Agent?, _ branch: String? = "feat/filtros", folder: String = "/tmp/sample-user/filtros",
        role: WireRole? = nil, isOutside: Bool = false, isAllowed: Bool? = true
    ) -> GroupRow.Source {
        let byAgent: WireRole = agent == nil ? .noAgent : agent == .antigravity ? .onlyAsks : .asksAndAnswers
        return GroupRow.Source(
            terminal: terminal, agent: agent, role: role ?? byAgent, shell: "zsh", folder: folder, branch: branch,
            isOutside: isOutside, isAllowed: isAllowed
        )
    }

    private func row(_ source: GroupRow.Source) throws -> GroupRow { try #require(GroupRow.all([source], home: home).first) }

    @Test func `each row says who is there, and why it does not take part`() throws {
        let plain = try row(source(a, .claudeCode))
        #expect(plain.name == "Claude Code" && plain.place == "feat/filtros" && plain.note == nil && !plain.needsConfirmation)
        #expect(plain.spokenName == "Claude Code, de feat/filtros")
        let shell = try row(source(a, nil, isAllowed: false))
        #expect(shell.name == "zsh" && shell.note == "Sem agente. Quando um abrir, confirme aqui." && !shell.needsConfirmation)
        let peacock = try row(source(a, .openCode, role: .noAgent, isAllowed: false))
        #expect(peacock.name == "OpenCode" && peacock.note == "O OpenCode ainda não participa de grupos." && !peacock.needsConfirmation)
        let new = try row(source(a, .codex, isAllowed: false))
        #expect(new.note == "Ainda não participa do grupo." && new.needsConfirmation)
        let apart = try row(source(a, .codex, role: .notLinked, isAllowed: false))
        #expect(apart.note == "Não está ligado ao Nexo. Abra de novo e confirme aqui." && !apart.needsConfirmation)
        // The same before and after the person confirms the group.
        for isAllowed in [true, nil] {
            #expect(try row(source(a, .antigravity, isAllowed: isAllowed)).note == "Só pergunta por enquanto. O Antigravity não recebe.")
        }
        // In a group that is not active, one button is for all of them.
        #expect(try !row(source(a, .claudeCode, isAllowed: nil)).needsConfirmation)
    }

    @Test func `one from outside says so in another way when it could be asked`() throws {
        let asker = try row(source(a, .antigravity, isOutside: true))
        #expect(asker.side == "Só pergunta" && asker.note == "Está ligado de fora.")
        let other = try row(source(a, .claudeCode, isOutside: true))
        #expect(other.side == "Ligado de fora" && other.note == nil)
        let new = try row(source(a, .antigravity, isOutside: true, isAllowed: false))
        #expect(new.needsConfirmation && new.note == "Ainda não participa do grupo.")
    }

    @Test func `the folder comes outside Git, and with two that would be the same`() {
        let folder = "/tmp/sample-user/pedidos"
        #expect(GroupRow.all([source(a, .codex, nil, folder: folder)], home: home).map(\.place) == ["pedidos"])
        let twins = GroupRow.all([source(a, .codex), source(b, .codex, folder: folder), source(c, .claudeCode)], home: home)
        #expect(twins.map(\.place) == ["feat/filtros (filtros)", "feat/filtros (pedidos)", "feat/filtros"])
    }

    @Test func `the introduction says who asks whom`() {
        func text(_ inside: [Agent?], _ outside: [Agent] = []) -> String {
            GroupText.introduction(
                inside: GroupRow.all(inside.map { source(UUID(), $0) }, home: home),
                outside: GroupRow.all(outside.map { source(UUID(), $0, isOutside: true) }, home: home)
            )
        }
        #expect(text([.claudeCode, .codex], [.antigravity])
            == "Claude Code e Codex perguntam e respondem entre si. O Antigravity só pergunta.")
        #expect(text([.codex, .codex, nil]) == "Os dois Codex perguntam e respondem entre si.")
        let apart = GroupRow.all([
            source(a, .claudeCode), source(b, .claudeCode, "fix/timeout"), source(c, .codex, role: .notLinked, isAllowed: false),
        ], home: home)
        #expect(GroupText.introduction(inside: apart, outside: []) == "Os dois Claude Code perguntam e respondem entre si.")
        #expect(text([.codex, .codex, .codex]) == "Os 3 Codex perguntam e respondem entre si.")
        #expect(text([.claudeCode, .codex, .codex], [.antigravity, .antigravity])
            == "Claude Code e Codex perguntam e respondem entre si. Os 2 Antigravity só perguntam.")
    }

    @Test func `who left is told by the branch only when there is another one`() {
        let rows = GroupRow.all([source(a, .claudeCode), source(b, .claudeCode, "fix/timeout"), source(c, .codex)], home: home)
        #expect(GroupText.who(rows[1], among: rows) == "Claude Code, de fix/timeout,")
        #expect(GroupText.who(rows[2], among: rows) == "Codex")
    }

    @Test func `an empty name goes back to the suggested one, and a long one is cut`() {
        var draft = GroupDraft(name: " \n", suggestedName: "Grupo 2", inside: [], outside: [])
        #expect(draft.chosenName == "Grupo 2")
        draft.name = " Filtros\u{202E} "
        #expect(draft.chosenName == "Filtros")
        draft.name = String(repeating: "a", count: 200)
        #expect(draft.chosenName.count == AgentGroup.longestName && AgentGroup.longestName == CanvasGroup.longestName)
        #expect(AgentGroup.maxMembers == CanvasGroup.maxMembers && AgentGroup.maxGroups == CanvasGroup.maxGroups)
    }
}

@Suite struct GroupMessageTests {
    private let claude = GroupSpeaker(TerminalID(UUID()), .claudeCode), codex = GroupSpeaker(TerminalID(UUID()), .codex)
    private let agy = GroupSpeaker(TerminalID(UUID()), .antigravity, "fix/timeout")

    private func messages(_ question: GroupQuestion, isOver: Bool = false, goneAnyway: Set<UUID> = []) -> [GroupMessage] {
        GroupMessage.all([question], group: "Filtros", isOver: isOver, goneAnyway: goneAnyway)
    }

    @Test func `the answers come below the question, in their order`() {
        let other = GroupSpeaker(TerminalID(UUID()), .claudeCode, "fix/timeout")
        let all = messages(.sample(claude, [
            (codex, .answered("Sim.", at: AgentQuestion.at(14, 41), isLate: false)),
            (other, .answered("Não.", at: AgentQuestion.at(14, 38), isLate: false)),
        ], isToAll: true))
        #expect(all.map(\.sender) == ["Claude Code de feat/filtros para todos", "Claude Code de fix/timeout", "Codex"])
        #expect(all.map(\.time) == ["14:35", "14:38", "14:41"] && all.allSatisfy(\.notes.isEmpty))
        #expect(messages(.sample(claude, [(codex, .delivered)])).map(\.sender) == ["Claude Code para Codex"])
    }

    @Test(arguments: [
        (AgentQuestion.State.waiting(.busy), "Esperando. O Codex está ocupado.", WireMessage.Tone.neutral, true),
        (.waiting(.paused), "Esperando. Filtros está em pausa.", .neutral, true),
        (.delivered, "Entregue às 14:36. Esperando a resposta.", .neutral, false),
        (.notDelivered(.wouldGoAround), "Não entregue. O Codex já espera uma resposta que depende do Claude Code.", .failure, false),
        (.notDelivered(.queueFull), "Não entregue. O Codex já tem muitas perguntas na fila.", .failure, false),
        (.notDelivered(.canceled), "Não entregue. Você cancelou.", .neutral, false),
        (.notDelivered(.askerGaveUp), "Não entregue. O Claude Code desistiu da pergunta.", .neutral, false),
        (.notDelivered(.receiverGone), "Não entregue. O Codex foi fechado antes da entrega.", .failure, false),
        (.notDelivered(.groupOver), "Não entregue. O grupo foi desfeito antes da entrega.", .failure, false),
        (.unanswered(.turnEnded), "Entregue às 14:36. O Codex parou sem responder. A resposta ainda pode chegar.", .neutral, false),
    ])
    func `what came of a question`(state: AgentQuestion.State, text: String, tone: WireMessage.Tone, canCancel: Bool) {
        let asked = messages(.sample(claude, [(codex, state)])).first
        #expect(asked?.notes == [GroupMessage.Note(text: text, tone: tone, canCancel: canCancel)])
    }

    @Test func `in a message to all, each one that did not answer has its own line, and one of them cancels`() {
        let other = GroupSpeaker(TerminalID(UUID()), .claudeCode, "fix/timeout")
        let question = GroupQuestion.sample(
            agy, [(claude, .notDelivered(.canceled)), (codex, .waiting(.busy)), (other, .waiting(.paused))], isToAll: true
        )
        #expect(messages(question).first?.notes == [
            .init(text: "Claude Code de feat/filtros: Não entregue. Você cancelou."),
            .init(text: "Esperando. O Codex está ocupado.", canCancel: true),
            .init(text: "Claude Code de fix/timeout: Esperando. Filtros está em pausa."),
        ])
        #expect(messages(question, isOver: true).first?.notes.contains(where: \.canCancel) == false)
    }

    @Test func `one that went before the person cancelled says so, and a late answer needs them`() {
        let question = GroupQuestion.sample(claude, [(codex, .delivered)])
        #expect(messages(question, goneAnyway: [question.id]).first?.notes
            == [.init(text: "Entregue às 14:36, antes do cancelamento.", tone: .warning)])
        let late = GroupQuestion.sample(claude, [(codex, .answered("Sim.", at: AgentQuestion.at(15, 30), isLate: true))])
        #expect(messages(late).last?.notes.first?.text == "Chegou depois de 30 minutos. Peça ao Claude Code para ler a resposta.")
        #expect(messages(late, isOver: true).last?.notes.isEmpty == true)
    }

    @Test(arguments: [true, false], [true, false])
    func `an answer that did not go stays, and says who did not get it`(isLate: Bool, isOver: Bool) {
        let other = GroupSpeaker(TerminalID(UUID()), .claudeCode, "fix/timeout")
        var question = GroupQuestion.sample(
            claude, [(codex, .answered("Sim.", at: AgentQuestion.at(15, 30), isLate: isLate)), (agy, .delivered)], isToAll: true
        )
        question.receipts[0].isWithheld = true
        let shown = messages(question, isOver: isOver)
        #expect(shown.map(\.text) == [question.text, "Sim."] && shown.last?.sender == "Codex")
        #expect(shown.last?.notes == [.init(text: "Não foi entregue ao Claude Code.")])
        // Nothing is said of it below the question.
        #expect(shown.first?.notes.count == 1 && shown.first?.notes.first?.text.contains("Codex") == false)
        // With two that have the same name, it says which one.
        question.receipts[1].to = other
        #expect(messages(question, isOver: isOver).last?.notes == [.init(text: "Não foi entregue ao Claude Code de feat/filtros.")])
    }

    @Test func `from outside, only what that one asked shows`() {
        let mine = GroupQuestion.sample(agy, [(claude, .answered("Não.", at: AgentQuestion.at(14, 41), isLate: false))])
        let all = GroupMessage.all(
            [mine, .sample(claude, [(codex, .delivered)], number: 2)], group: "Filtros", outside: agy.terminal.value
        )
        #expect(all.map(\.sender) == ["Antigravity", "Claude Code"])
    }
}

@Suite struct GroupLedgerTests {
    private let id = UUID(), project = UUID()
    private let claude = GroupSpeaker(TerminalID(UUID()), .claudeCode), codex = GroupSpeaker(TerminalID(UUID()), .codex)
    private var live: LiveGroup { LiveGroup(id: id, project: project, name: "Filtros", members: []) }

    private func question(_ number: Int, _ state: AgentQuestion.State = .notDelivered(.canceled)) -> GroupQuestion {
        .sample(claude, [(codex, state)], in: id, number: number)
    }

    private func ended(hasConversation: Bool) -> EndedGroup {
        EndedGroup(id: id, project: project, name: "Filtros", reason: .terminalClosed, endedAt: .now, hasConversation: hasConversation)
    }

    @Test func `the questions keep their order, and the oldest ones that are over leave`() {
        var ledger = GroupLedger()
        ledger.apply(question(1))
        #expect(ledger == GroupLedger())
        ledger.apply(live)
        ledger.apply(question(2))
        ledger.apply(question(1, .delivered))
        #expect(ledger.active[id]?.questions.map(\.number) == [1, 2])
        for number in 3...60 { ledger.apply(question(number)) }
        let numbers = ledger.active[id]?.questions.map(\.number) ?? []
        #expect(numbers.count == GroupLedger.kept && numbers.first == 1 && numbers.last == 60 && !numbers.contains(2))
        // The same group again, with a pause.
        var paused = live
        paused.isPaused = true
        ledger.apply(paused)
        #expect(ledger.active[id]?.questions.count == GroupLedger.kept && ledger.active[id]?.live.isPaused == true)
    }

    @Test func `what was said stays with the group that ended, until it is erased`() {
        var ledger = GroupLedger()
        ledger.apply(live)
        ledger.apply(question(1))
        ledger.end(ended(hasConversation: true))
        #expect(ledger.active.isEmpty && ledger.ended[id]?.questions.count == 1)
        // Told again to a window that comes later: the group first, and then its questions.
        var later = GroupLedger()
        later.end(ended(hasConversation: true))
        later.apply(question(1))
        #expect(later.ended[id]?.questions.count == 1)
        later.forget(id)
        #expect(later == GroupLedger())
        ledger.end(ended(hasConversation: false))
        #expect(ledger == GroupLedger())
    }
}

@MainActor
@Suite struct GroupPanelModelTests {
    private let a = UUID(), b = UUID()

    private func row(_ id: UUID, _ name: String, needsConfirmation: Bool = false) -> GroupRow {
        GroupRow(id: id, agent: .codex, name: name, place: "x", isOutside: false, needsConfirmation: needsConfirmation)
    }

    private func model(_ page: GroupPage, _ onAction: @escaping (GroupAction) -> Void = { _ in }) -> GroupPanelModel {
        GroupPanelModel(theme: .light, page: page, onAction: onAction)
    }

    private func members(_ access: GroupMembers.Access) -> GroupPage {
        .members(GroupMembers(
            group: "Filtros", access: access, inside: [row(a, "Claude Code"), row(b, "Codex", needsConfirmation: true)], outside: []
        ))
    }

    @Test func `the buttons are the ones of each screen`() {
        func buttons(_ page: GroupPage) -> [String] { model(page).buttons.map { "\($0.title) \($0.size)\($0.isPrimary ? "*" : "")" } }
        var draft = GroupDraft(name: "", suggestedName: "Grupo 1", inside: [], outside: [])
        #expect(buttons(.new(draft)) == ["Cancelar cancel", "Agrupar primary*"])
        draft.obstacle = GroupText.tooFew
        #expect(buttons(.new(draft)) == ["Cancelar cancel"])
        var join = GroupJoin(group: "Filtros", row: row(a, "Claude Code"), way: .either)
        #expect(buttons(.join(join)) == ["Cancelar narrow", "Só ligar narrow", "Entrar no grupo join*"])
        join.obstacle = "x"
        #expect(buttons(.join(join)) == ["Cancelar cancel", "Só ligar join*"])
        join = GroupJoin(group: "Filtros", row: row(a, "Antigravity"), way: .onlyAsks)
        #expect(buttons(.join(join)) == ["Cancelar cancel", "Ligar join*"])
        #expect(buttons(members(.active)) == ["Desfazer grupo alone", "Ver conversa primary*"])
        #expect(buttons(members(.paused)) == ["Desfazer grupo paused", "Ver conversa beside", "Continuar beside*"])
        #expect(buttons(members(.inactive(canConfirm: true))) == ["Desfazer grupo alone", "Confirmar primary*"])
        #expect(buttons(members(.inactive(canConfirm: false))) == ["Desfazer grupo alone"])
        func conversation(_ kind: GroupConversation.Kind) -> GroupPage {
            .conversation(GroupConversation(group: "Filtros", kind: kind, messages: []))
        }
        #expect(buttons(conversation(.active(isPaused: false))) == ["Ver terminais alone"])
        #expect(buttons(conversation(.active(isPaused: true))) == ["Ver terminais alone", "Continuar primary*"])
        #expect(buttons(conversation(.outside(name: "Antigravity"))) == ["Desconectar alone"])
        for canConfirm in [true, false] {
            let page = conversation(.cutOff(name: "Antigravity", canConfirm: canConfirm))
            #expect(buttons(page) == ["Remover cabo alone", "Ver terminais primary*"])
        }
        #expect(buttons(conversation(.ended(at: "14:52"))) == ["Apagar conversa alone"])
    }

    @Test func `the keyboard goes through the rows, and says the terminal of each one`() {
        var done: [GroupAction] = [], said: [String] = []
        let model = model(members(.active)) { done.append($0) }
        model.onAnnounce = { said.append($0) }
        #expect(model.focusOrder == [.remove(a), .remove(b), .confirm(b), .dissolve, .showConversation, .close])
        model.activateFocused()
        #expect(done.isEmpty)
        for _ in 0..<3 { model.moveFocus(step: 1) }
        model.activateFocused()
        #expect(done == [.confirm(b)] && said == ["Tirar Claude Code, de x", "Tirar Codex, de x", "Confirmar Codex, de x"])
        // While the service does not answer, all there is to do is to leave.
        guard case .members(var sending) = model.page else { return }
        sending.isSending = true
        model.page = .members(sending)
        #expect(model.focusOrder == [.close] && !model.showsFocusRing)
    }

    @Test func `return in the name goes to the button, and does not press it`() {
        var done: [GroupAction] = [], editing: [Bool] = []
        let model = model(.new(GroupDraft(name: "Grupo 1", suggestedName: "Grupo 1", inside: [], outside: []))) { done.append($0) }
        model.onEditName = { editing.append($0) }
        model.moveFocus(step: 1)
        #expect(model.isFocused(.name) && editing == [true])
        model.rename(to: "Filtros")
        model.activateFocused()
        #expect(done.isEmpty && model.isFocused(.name))
        model.confirmName()
        #expect(done.isEmpty && model.isFocused(.create) && editing == [true, false])
        model.activateFocused()
        #expect(done == [.create])
        guard case .new(let draft) = model.page else { return }
        #expect(draft.chosenName == "Filtros")
    }

    @Test func `what stands above the list, and when the companies are told of`() {
        func page(_ access: GroupMembers.Access, isNew: Bool = false) -> GroupMembers {
            GroupMembers(group: "Filtros", access: access, inside: [row(a, "Codex", needsConfirmation: isNew)], outside: [])
        }
        #expect(page(.active).status == nil && !page(.active).showsCompany && page(.active, isNew: true).showsCompany)
        #expect(page(.paused).status == "Em pausa, depois de 10 mensagens sem você.")
        #expect(page(.inactive(canConfirm: true)).status == "O grupo foi interrompido. Confirme de novo.")
        #expect(page(.inactive(canConfirm: true)).showsCompany && !page(.inactive(canConfirm: false)).showsCompany)
        #expect(GroupPage.members(page(.paused)).spokenText == "Filtros. Em pausa, depois de 10 mensagens sem você.")
    }
}
