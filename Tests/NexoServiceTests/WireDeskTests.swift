import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import Testing

@Suite struct WireDeskTests {
    private let now = ContinuousClock.now
    private let date = Date(timeIntervalSince1970: 1000)
    private let desk = WireDesk()

    /// Each number is an agent in a terminal of its own.
    private let parties: [WireParty] = (1...8).map { number in
        WireParty(
            who: HandoffAsker(terminal: TerminalID(), order: 1, run: ProcessRun(pid: pid_t(number), seconds: 1, microseconds: 0)),
            agent: number % 2 == 0 ? .codex : .claudeCode
        )
    }
    private var claude: WireParty { parties[0] }
    private var codex: WireParty { parties[1] }

    @discardableResult
    private func connect(
        _ first: WireParty, _ second: WireParty, id: UUID = UUID(), firstAsks: Bool = true, secondAsks: Bool = true, on desk: WireDesk? = nil,
        isPaused: Bool = false
    ) throws -> UUID {
        let wire = Wire(id: id, first: first.end, second: second.end, firstAsks: firstAsks, secondAsks: secondAsks)
        #expect((desk ?? self.desk).connect(wire, first, second) == .connected(LiveWire(wire: wire, isPaused: isPaused)))
        return id
    }

    private func ask(
        _ asker: WireParty, _ text: String = "?", wire: UUID? = nil, at second: Int = 0, on desk: WireDesk? = nil, in conversation: String? = "a",
        to destination: String? = nil
    ) throws -> UUID {
        try (desk ?? self.desk).ask(
            asker.who, in: conversation, to: destination, wire: wire, text: text, on: date, at: now + .seconds(second)
        )
    }

    private func deliver(_ id: UUID, on desk: WireDesk? = nil) {
        #expect((desk ?? self.desk).begin(id, in: "a"))
        (desk ?? self.desk).arrived(id, on: date)
    }

    private func answer(
        _ id: UUID, by party: WireParty, _ text: String = "!", at second: Int = 0, on desk: WireDesk? = nil, in conversation: String? = "a"
    ) throws {
        try (desk ?? self.desk).answer(id, by: party.who, in: conversation, text: text, on: date, at: now + .seconds(second))
    }

    private func state(_ id: UUID, on desk: WireDesk? = nil) -> AgentQuestion.State? {
        (desk ?? self.desk).questions.first { $0.id == id }?.state
    }

    private func refusal(_ reason: AgentRefusal, _ agent: Agent? = nil, _ work: () throws -> Void) {
        #expect(throws: AgentFailure(reason, agent: agent), performing: work)
    }

    // MARK: Wires

    @Test func `only the direction that was allowed asks, and the other one answers`() throws {
        let wire = try connect(claude, codex, secondAsks: false)
        refusal(.notConnected) { _ = try ask(codex) }
        refusal(.notConnected) { _ = try ask(parties[2]) }
        let id = try ask(claude, "qual filtro?")
        #expect(state(id) == .waiting(.busy))
        #expect(desk.next(for: claude.who) == nil && desk.next(for: codex.who)?.question.text == "qual filtro?")
        deliver(id)
        #expect(desk.received(by: codex.who, in: "a").map(\.question.id) == [id] && desk.received(by: claude.who, in: "a").isEmpty)
        // Neither the one who asked nor someone else.
        refusal(.questionUnknown) { try answer(id, by: claude) }
        refusal(.questionUnknown) { try answer(id, by: parties[3]) }
        try answer(id, by: codex, "o de data")
        #expect(desk.asked(id, by: claude.who, in: "a")?.question.state == .answered("o de data", at: date, isLate: false))
        #expect(desk.asked(id, by: codex.who, in: "a") == nil && desk.received(by: codex.who, in: "a").isEmpty)
        #expect(desk.others(than: claude.who) == [.init(id: wire, party: codex, mayAsk: true, mayBeAsked: false)])
        #expect(desk.others(than: codex.who) == [.init(id: wire, party: claude, mayAsk: false, mayBeAsked: true)])
        #expect(desk.others(than: parties[2].who).isEmpty)
    }

    @Test func `a wire needs two terminals, a direction and someone who receives`() {
        let gemini = WireParty(who: parties[2].who, agent: .antigravity)
        func outcome(_ first: WireParty, _ second: WireParty, _ firstAsks: Bool, _ secondAsks: Bool) -> WireOutcome {
            let wire = Wire(id: UUID(), first: first.end, second: second.end, firstAsks: firstAsks, secondAsks: secondAsks)
            return desk.connect(wire, first, second)
        }
        #expect(outcome(claude, claude, true, true) == .refused(.sameTerminal, terminal: claude.who.terminal))
        #expect(outcome(claude, codex, false, false) == .refused(.nothingAllowed, terminal: nil))
        #expect(outcome(claude, gemini, true, false) == .refused(.cannotReceive, terminal: gemini.who.terminal))
        #expect(outcome(gemini, claude, true, true) == .refused(.cannotReceive, terminal: gemini.who.terminal))
        #expect(desk.wires.isEmpty && desk.takeNews().isEmpty)
        guard case .connected = outcome(gemini, claude, true, false) else {
            Issue.record("Antigravity may ask")
            return
        }
    }

    @Test func `two terminals have one wire, whichever comes first`() throws {
        let wire = try connect(claude, codex)
        let again = Wire(id: UUID(), first: codex.end, second: claude.end, firstAsks: true, secondAsks: false)
        #expect(desk.connect(again, codex, claude) == .exists(wire))
        #expect(desk.wires.map(\.wire.id) == [wire])
    }

    @Test func `there is an end to how many wires there are`() throws {
        var limits = WireDesk.Limits()
        limits.wires = 2
        let desk = WireDesk(limits: limits)
        try connect(parties[0], parties[1], on: desk)
        try connect(parties[2], parties[3], on: desk)
        let wire = Wire(id: UUID(), first: parties[4].end, second: parties[5].end, firstAsks: true, secondAsks: true)
        #expect(desk.connect(wire, parties[4], parties[5]) == .refused(.tooMany, terminal: nil))
    }

    @Test func `with a direction taken away what waited does not go, and what went may still be answered`() throws {
        let wire = try connect(claude, codex)
        let first = try ask(claude), second = try ask(claude)
        deliver(first)
        try connect(claude, codex, id: wire, firstAsks: false)
        #expect(state(first) == .delivered && state(second) == .notDelivered(.notAllowed))
        refusal(.notConnected) { _ = try ask(claude) }
        try answer(first, by: codex)
        #expect(state(first) == .answered("!", at: date, isLate: false))
    }

    @Test func `a wire that is cut takes everything, and says what cannot be taken back`() throws {
        let wire = try connect(claude, codex)
        let answered = try ask(claude), asked = try ask(claude), waiting = try ask(claude)
        deliver(answered)
        try answer(answered, by: codex)
        #expect(desk.begin(asked, in: "a") && desk.isLeaving(asked))
        _ = desk.takeNews()
        #expect(desk.disconnect(wire) == WireCut(alreadyGone: [asked]) && !desk.isLeaving(asked))
        #expect(desk.takeNews() == [.ended(wire, .disconnected, questions: [answered, asked, waiting])])
        #expect(desk.wires.isEmpty && desk.questions.isEmpty && desk.expected.isEmpty)
        // What was on its way gets there, and its answer goes nowhere.
        desk.arrived(asked, on: date)
        refusal(.questionUnknown) { try answer(asked, by: codex) }
        #expect(desk.questions.isEmpty && desk.takeNews().isEmpty)
        #expect(desk.disconnect(wire) == WireCut())
        // Connecting again starts with nothing.
        try connect(claude, codex)
        #expect(desk.received(by: codex.who, in: "a").isEmpty && desk.asked(answered, by: claude.who, in: "a") == nil)
    }

    @Test func `a wire is gone with either of the two, and the others stay`() throws {
        let first = try connect(claude, codex), other = try connect(parties[2], parties[3])
        let id = try ask(claude)
        _ = desk.takeNews()
        desk.end(as: .terminalClosed) { $0.who.terminal == codex.who.terminal }
        #expect(desk.takeNews() == [.ended(first, .terminalClosed, questions: [id])] && desk.wires.map(\.wire.id) == [other])
        desk.end(as: .serviceEnding) { _ in true }
        #expect(desk.wires.isEmpty)
    }

    @Test func `the next agent in the terminal has nothing of the one before`() throws {
        let wire = try connect(claude, codex)
        let id = try ask(claude)
        deliver(id)
        let run = ProcessRun(pid: 77, seconds: 2, microseconds: 0)
        let next = WireParty(who: HandoffAsker(terminal: codex.who.terminal, order: 1, run: run), agent: .codex)
        #expect(desk.others(than: next.who).isEmpty && desk.received(by: next.who, in: "a").isEmpty)
        refusal(.questionUnknown) { try answer(id, by: next) }
        _ = desk.takeNews()
        // With the same wire, it starts from nothing too.
        try connect(claude, next, id: wire)
        #expect(desk.questions.isEmpty)
        guard case .ended(wire, .agentChanged, questions: [id])? = desk.takeNews().first else {
            Issue.record("the one before has to end")
            return
        }
    }

    // MARK: Questions

    @Test func `who asks says which one only when there are several`() throws {
        try connect(claude, codex)
        _ = try ask(claude)
        let other = try connect(claude, parties[3])
        refusal(.severalConnected) { _ = try ask(claude) }
        let id = try ask(claude, wire: other)
        #expect(desk.next(for: parties[3].who)?.question.id == id)
        refusal(.notConnected) { _ = try ask(claude, wire: UUID()) }
        refusal(.notConnected) { _ = try ask(parties[4], wire: other) }
    }

    @Test func `a text has something in it, and an end to its size`() throws {
        try connect(claude, codex)
        let largest = String(repeating: "a", count: AgentRequest.maxText)
        refusal(.textEmpty) { _ = try ask(claude, "") }
        refusal(.textTooLong) { _ = try ask(claude, largest + "a") }
        // Bytes, and not letters.
        refusal(.textTooLong) { _ = try ask(claude, String(repeating: "é", count: AgentRequest.maxText / 2 + 1)) }
        let id = try ask(claude, largest)
        deliver(id)
        refusal(.textEmpty) { try answer(id, by: codex, "") }
        refusal(.textTooLong) { try answer(id, by: codex, largest + "a") }
        try answer(id, by: codex, largest)
        refusal(.alreadyAnswered) { try answer(id, by: codex) }
    }

    @Test func `one question at a time, in the order they came`() throws {
        try connect(claude, codex)
        try connect(parties[2], codex)
        let first = try ask(claude), second = try ask(parties[2]), third = try ask(claude)
        #expect(desk.next(for: codex.who)?.question.id == first && !desk.begin(second, in: "a"))
        #expect(desk.begin(first, in: "a") && !desk.begin(first, in: "a") && desk.leaving(to: codex.who) == first)
        // Neither while one is on its way nor while it is being answered.
        #expect(desk.next(for: codex.who) == nil)
        desk.arrived(first, on: date)
        #expect(desk.next(for: codex.who) == nil && desk.isAnswering(codex.who) && desk.leaving(to: codex.who) == nil)
        try answer(first, by: codex)
        #expect(desk.next(for: codex.who)?.question.id == second)
        deliver(second)
        // Without an answer the next one goes all the same.
        desk.endedTurn(codex.who)
        #expect(state(second) == .unanswered(.turnEnded) && desk.next(for: codex.who)?.question.id == third)
        #expect(desk.received(by: codex.who, in: "a").map(\.question.id) == [second])
    }

    @Test func `an answer that comes later is of the same question`() throws {
        try connect(claude, codex)
        let id = try ask(claude)
        deliver(id)
        desk.endedTurn(codex.who)
        try answer(id, by: codex, at: 60)
        #expect(state(id) == .answered("!", at: date, isLate: false))
    }

    @Test func `a question has half an hour, waiting or not`() throws {
        try connect(claude, codex)
        let first = try ask(claude), second = try ask(claude, at: 10)
        deliver(first)
        desk.expire(at: now + .seconds(1799))
        #expect(state(first) == .delivered)
        desk.expire(at: now + .seconds(1800))
        #expect(state(first) == .unanswered(.timedOut) && state(second) == .waiting(.busy))
        desk.expire(at: now + .seconds(1810))
        #expect(state(second) == .notDelivered(.timedOut) && desk.expected.isEmpty)
        // The one that went is answered all the same, and the other one never gets there.
        try answer(first, by: codex, at: 1900)
        #expect(state(first) == .answered("!", at: date, isLate: true))
        refusal(.questionUnknown) { try answer(second, by: codex, at: 1900) }
        #expect(desk.next(for: codex.who) == nil)
    }

    @Test func `only a question that waits can be cancelled`() throws {
        try connect(claude, codex)
        let first = try ask(claude), second = try ask(claude)
        #expect(desk.cancel(second) && state(second) == .notDelivered(.canceled) && !desk.cancel(second))
        #expect(desk.begin(first, in: "a") && !desk.cancel(first))
        desk.arrived(first, on: date)
        #expect(!desk.cancel(first) && !desk.cancel(UUID()) && state(first) == .delivered)
        #expect(!desk.cancel(first, as: .askerGaveUp) && state(first) == .delivered)
        let last = try ask(claude)
        #expect(desk.cancel(last, as: .askerGaveUp) && state(last) == .notDelivered(.askerGaveUp))
    }

    @Test func `one that comes back waits again, and one that was lost does not`() throws {
        try connect(claude, codex)
        let first = try ask(claude), second = try ask(claude)
        #expect(desk.begin(first, in: "a"))
        desk.returned(first)
        #expect(state(first) == .waiting(.busy) && desk.next(for: codex.who)?.question.id == first)
        #expect(desk.begin(first, in: "a"))
        desk.lost(first, on: date)
        #expect(state(first) == .unanswered(.notConfirmed) && desk.next(for: codex.who)?.question.id == second)
        // It had got there after all.
        try answer(first, by: codex)
        #expect(state(first) == .answered("!", at: date, isLate: false))
    }

    @Test func `one that comes back without permission does not wait again`() throws {
        let wire = try connect(claude, codex)
        let id = try ask(claude)
        #expect(desk.begin(id, in: "a"))
        try connect(claude, codex, id: wire, firstAsks: false)
        #expect(state(id) == .waiting(.busy))
        desk.returned(id)
        #expect(state(id) == .notDelivered(.notAllowed))
    }

    /// The answer may be faster than who says that the question got there.
    @Test func `an answer to a question on its way says that it arrived`() throws {
        try connect(claude, codex)
        let id = try ask(claude)
        refusal(.questionUnknown) { try answer(id, by: codex) }
        #expect(desk.begin(id, in: "a"))
        try answer(id, by: codex)
        desk.arrived(id, on: date + 5)
        #expect(state(id) == .answered("!", at: date, isLate: false) && desk.questions.first?.deliveredAt == date)
    }

    @Test func `what was for one conversation does not go to another`() throws {
        try connect(claude, codex)
        desk.isIn("a", codex.who)
        let first = try ask(claude), second = try ask(claude)
        desk.isIn("a", codex.who)
        deliver(first)
        desk.isIn("a", codex.who)
        #expect(state(first) == .delivered)
        desk.isIn("b", codex.who)
        #expect(state(first) == .unanswered(.conversationChanged) && state(second) == .notDelivered(.conversationChanged))
        let third = try ask(claude)
        desk.isIn("b", codex.who)
        #expect(desk.next(for: codex.who)?.question.id == third)
        #expect(!desk.begin(third, in: "a") && desk.begin(third, in: "b"))
    }

    @Test func `a question is for the conversation that was there when it was asked, or for the first one after that`() throws {
        try connect(claude, codex)
        // Nobody looked at it before the other agent went to another one.
        let known = try ask(claude, to: "a")
        #expect(!desk.begin(known, in: "b"))
        desk.isIn("b", codex.who)
        #expect(state(known) == .notDelivered(.conversationChanged))
        let early = try ask(claude)
        desk.hold(for: codex.who, .notListening)
        desk.isIn("b", codex.who)
        #expect(state(early) == .waiting(.notListening) && desk.next(for: codex.who)?.question.id == early)
        desk.isIn("a", codex.who)
        #expect(state(early) == .notDelivered(.conversationChanged) && desk.next(for: codex.who) == nil)
    }

    /// With `/clear`, for one, the same process goes to a conversation that knows nothing of what was asked before.
    @Test func `another conversation of who got a question neither sees it nor answers it`() throws {
        try connect(claude, codex)
        let id = try ask(claude)
        deliver(id)
        desk.isIn("b", codex.who)
        #expect(desk.received(by: codex.who, in: "b").isEmpty && desk.received(by: codex.who, in: nil).isEmpty)
        refusal(.questionUnknown) { try answer(id, by: codex, in: "b") }
        refusal(.questionUnknown) { try answer(id, by: codex, in: nil) }
        #expect(state(id) == .unanswered(.conversationChanged))
        // The person went back to the one that got it, and a late answer of it still counts.
        #expect(desk.received(by: codex.who, in: "a").map(\.question.id) == [id])
        try answer(id, by: codex, at: 1800, in: "a")
        #expect(state(id) == .answered("!", at: date, isLate: true))
    }

    @Test func `only the conversation that asked reads the answer`() throws {
        try connect(claude, codex)
        let id = try ask(claude)
        deliver(id)
        try answer(id, by: codex)
        #expect(desk.asked(id, by: claude.who, in: "b") == nil && desk.asked(id, by: claude.who, in: nil) == nil)
        #expect(desk.asked(id, by: claude.who, in: "a")?.question.state == .answered("!", at: date, isLate: false))
    }

    @Test func `what another conversation asked does not go anymore, and what already went goes on`() throws {
        try connect(claude, codex)
        let first = try ask(claude), second = try ask(claude)
        deliver(first)
        desk.isIn("b", claude.who)
        #expect(state(first) == .delivered && state(second) == .notDelivered(.conversationChanged))
        #expect(desk.next(for: codex.who) == nil && desk.askers(of: codex.who).isEmpty)
    }

    /// Whatever conversation the process went to would read the answer.
    @Test(arguments: [Agent.claudeCode, .codex, .antigravity])
    func `without knowing in what conversation it is, no agent asks`(agent: Agent) throws {
        let asker = WireParty(who: parties[2].who, agent: agent)
        try connect(asker, claude, secondAsks: false)
        _ = desk.takeNews()
        for conversation in [nil, ""] { refusal(.askerUnknown) { _ = try ask(asker, in: conversation) } }
        #expect(desk.questions.isEmpty && desk.takeNews().isEmpty && desk.expected.isEmpty)
        // As soon as it is known.
        let id = try ask(asker)
        deliver(id)
        try answer(id, by: claude)
        #expect(desk.asked(id, by: asker.who, in: "a") != nil)
        for conversation in ["b", nil] { #expect(desk.asked(id, by: asker.who, in: conversation) == nil) }
        // Who has no wire hears that, and not of its conversation.
        refusal(.notConnected) { _ = try ask(parties[3], in: nil) }
    }

    /// The title of Codex only has room for the start of the id.
    @Test func `the start of a conversation is enough to know it`() throws {
        try connect(codex, claude)
        let id = try ask(codex, in: "0198a4c2-1111")
        desk.isIn("0198a4c2-1111-7000", codex.who)
        #expect(state(id) == .waiting(.busy) && desk.asked(id, by: codex.who, in: "0198a4c2-1111-7000") != nil)
        desk.isIn("0198a4c2-2222", codex.who)
        #expect(state(id) == .notDelivered(.conversationChanged))
    }

    @Test func `the reason for waiting is told once`() throws {
        try connect(claude, codex)
        let id = try ask(claude)
        _ = desk.takeNews()
        desk.hold(for: codex.who, .busy)
        #expect(desk.takeNews().isEmpty)
        desk.hold(for: codex.who, .notListening)
        desk.hold(for: codex.who, .notListening)
        #expect(desk.takeNews() == [.question(try #require(desk.questions.first))] && state(id) == .waiting(.notListening))
        #expect(desk.begin(id, in: "a"))
        desk.hold(for: codex.who, .busy)
        #expect(desk.takeNews().isEmpty)
    }

    @Test func `an agent that takes nothing gets nothing, also of the others`() throws {
        try connect(claude, codex)
        try connect(parties[2], codex)
        let first = try ask(claude), second = try ask(parties[2])
        #expect(desk.begin(first, in: "a"))
        desk.refused(by: codex.who)
        #expect(state(first) == .notDelivered(.refused) && state(second) == .notDelivered(.refused) && desk.expected.isEmpty)
    }

    // MARK: Limits

    @Test func `no agent waits for one that waits for it, also through others`() throws {
        try connect(claude, codex)
        let there = try ask(claude)
        refusal(.wouldGoAround, .claudeCode) { _ = try ask(codex) }
        try connect(codex, parties[2])
        try connect(parties[2], claude)
        _ = try ask(codex, wire: desk.others(than: codex.who).last?.id)
        refusal(.wouldGoAround, .claudeCode) { _ = try ask(parties[2], wire: desk.others(than: parties[2].who).last?.id) }
        deliver(there)
        try answer(there, by: codex)
        // Nobody waits for that one anymore.
        _ = try ask(parties[2], wire: desk.others(than: parties[2].who).last?.id)
    }

    // MARK: The pause

    /// A desk where the wires pause after this many messages.
    private func desk(row: Int, time: Duration = .seconds(1800)) -> WireDesk {
        var limits = WireDesk.Limits()
        limits.row = row
        limits.time = time
        return WireDesk(limits: limits)
    }

    private func exchange(on desk: WireDesk? = nil) throws {
        let id = try ask(claude, on: desk)
        deliver(id, on: desk)
        try answer(id, by: codex, on: desk)
    }

    @Test func `after ten messages what is asked waits for the person`() throws {
        try connect(claude, codex)
        try connect(parties[2], parties[3])
        for _ in 0..<4 { try exchange() }
        let last = try ask(claude)
        deliver(last)
        #expect(desk.wires.map(\.isPaused) == [false, false])
        _ = desk.takeNews()
        try answer(last, by: codex)
        let paused = try #require(desk.wires.first)
        #expect(paused.isPaused && desk.takeNews().contains(.wire(paused)))
        let held = try ask(claude, "e agora?")
        #expect(state(held) == .waiting(.paused) && desk.next(for: codex.who) == nil && !desk.begin(held, in: "a"))
        // Whatever the agent does, it is the person that it waits for.
        desk.hold(for: codex.who, .notListening)
        #expect(state(held) == .waiting(.paused))
        // In another terminal, they say nothing of this one.
        desk.personActed(in: parties[2].who.terminal)
        #expect(state(held) == .waiting(.paused))
        desk.personActed(in: codex.who.terminal)
        #expect(desk.wires.map(\.isPaused) == [false, false] && state(held) == .waiting(.busy))
        #expect(desk.next(for: codex.who)?.question.id == held)
    }

    /// An answer is not another subject, and a question that did not go yet is.
    @Test func `in a pause an answer still goes by, and what was asked before it waits`() throws {
        let desk = desk(row: 1)
        try connect(claude, codex, on: desk)
        let first = try ask(claude, on: desk), second = try ask(claude, on: desk)
        #expect(!desk.wires[0].isPaused)
        _ = desk.takeNews()
        deliver(first, on: desk)
        #expect(desk.wires[0].isPaused && state(second, on: desk) == .waiting(.paused))
        let told = desk.takeNews().compactMap { if case .question(let question) = $0 { question } else { nil } }
        #expect(told.map(\.id) == [first, second] && told.map(\.state) == [.delivered, .waiting(.paused)])
        try answer(first, by: codex, on: desk)
        #expect(state(first, on: desk) == .answered("!", at: date, isLate: false) && desk.next(for: codex.who) == nil)
    }

    @Test func `what waited goes in its order, and only up to the next pause`() throws {
        let desk = desk(row: 2)
        let wire = try connect(claude, codex, on: desk)
        try exchange(on: desk)
        let held = try (0..<5).map { _ in try ask(claude, on: desk) }
        // The end of the line is the same.
        refusal(.queueFull, .codex) { _ = try ask(claude, on: desk) }
        for (index, id) in held.enumerated() {
            #expect(desk.next(for: codex.who) == nil && held[index...].allSatisfy { state($0, on: desk) == .waiting(.paused) })
            #expect(desk.goOn(wire) && desk.next(for: codex.who)?.question.id == id)
            deliver(id, on: desk)
            try answer(id, by: codex, on: desk)
            #expect(desk.wires[0].isPaused)
        }
        #expect(!desk.goOn(UUID()))
        #expect(desk.questions.map(\.number) == Array(1...6))
    }

    @Test func `a pause in one wire does not hold the others that go to the same agent`() throws {
        let desk = desk(row: 2)
        try connect(claude, codex, on: desk)
        try connect(parties[2], codex, on: desk)
        try exchange(on: desk)
        for _ in 0..<5 { _ = try ask(claude, on: desk) }
        let other = try ask(parties[2], on: desk)
        #expect(state(other, on: desk) == .waiting(.busy) && desk.next(for: codex.who)?.question.id == other)
        deliver(other, on: desk)
        #expect(desk.questions.filter { $0.id == other }.map(\.number) == [1])
    }

    @Test func `what waits for the person can be cancelled, and has the same half hour`() throws {
        let desk = desk(row: 2)
        try connect(claude, codex, on: desk)
        try exchange(on: desk)
        let canceled = try ask(claude, on: desk), late = try ask(claude, on: desk)
        #expect(desk.cancel(canceled) && state(canceled, on: desk) == .notDelivered(.canceled))
        desk.expire(at: now + .seconds(1799))
        #expect(state(late, on: desk) == .waiting(.paused))
        desk.expire(at: now + .seconds(1800))
        #expect(state(late, on: desk) == .notDelivered(.timedOut))
        desk.personActed(in: claude.who.terminal)
        #expect(desk.next(for: codex.who) == nil)
    }

    @Test func `the end of a pause gives nothing back to who has no permission anymore`() throws {
        let desk = desk(row: 2)
        let wire = try connect(claude, codex, on: desk)
        try exchange(on: desk)
        let first = try ask(claude, on: desk)
        try connect(claude, codex, id: wire, firstAsks: false, on: desk, isPaused: true)
        #expect(state(first, on: desk) == .notDelivered(.notAllowed))
        desk.end(as: .agentChanged) { $0 == codex }
        #expect(!desk.goOn(wire) && desk.questions.isEmpty && desk.next(for: codex.who) == nil)
        refusal(.notConnected) { _ = try ask(claude, on: desk) }
    }

    /// A late answer can bring the pause while the next question is on its way.
    @Test func `one that comes back during a pause waits for the person too`() throws {
        let desk = desk(row: 2)
        try connect(claude, codex, on: desk)
        let first = try ask(claude, on: desk), second = try ask(claude, on: desk)
        deliver(first, on: desk)
        desk.endedTurn(codex.who)
        #expect(desk.begin(second, in: "a"))
        try answer(first, by: codex, on: desk)
        #expect(desk.wires[0].isPaused && state(second, on: desk) == .waiting(.busy))
        desk.returned(second)
        #expect(state(second, on: desk) == .waiting(.paused) && desk.next(for: codex.who) == nil)
    }

    @Test func `a question that nobody knows whether it arrived counts, and one that did not go does not`() throws {
        let desk = desk(row: 1)
        try connect(claude, codex, on: desk)
        let id = try ask(claude, on: desk)
        #expect(desk.begin(id, in: "a"))
        desk.returned(id)
        #expect(!desk.wires[0].isPaused && desk.begin(id, in: "a"))
        desk.lost(id, on: date)
        #expect(desk.wires[0].isPaused)
    }

    @Test func `there is an end to how many wait for the same agent`() throws {
        try connect(claude, codex)
        try connect(parties[2], codex)
        for _ in 0..<4 { _ = try ask(claude) }
        let last = try ask(parties[2])
        refusal(.queueFull, .codex) { _ = try ask(claude) }
        #expect(desk.cancel(last))
        _ = try ask(claude)
    }

    @Test func `an agent that does not stop is held, and only that one`() {
        var limits = WireDesk.Limits()
        limits.requests = 3
        let desk = WireDesk(limits: limits), terminal = claude.who.terminal
        for _ in 0..<3 { #expect(desk.admit(terminal, at: now)) }
        #expect(!desk.admit(terminal, at: now + .seconds(59)) && desk.admit(codex.who.terminal, at: now))
        #expect(desk.admit(terminal, at: now + .seconds(60)))
        desk.forget(terminal)
        for _ in 0..<3 { #expect(desk.admit(terminal, at: now + .seconds(60))) }
    }

    @Test func `the oldest ones that are over give their place`() throws {
        var limits = WireDesk.Limits()
        limits.kept = 3
        limits.keptBytes = 100
        limits.row = 100
        let desk = WireDesk(limits: limits)
        try connect(claude, codex, on: desk)
        // This one stays for as long as it is open.
        let open = try ask(claude, on: desk)
        deliver(open, on: desk)
        var over: [UUID] = []
        for _ in 0..<4 {
            let id = try ask(claude, on: desk)
            #expect(desk.cancel(id))
            over.append(id)
        }
        #expect(desk.questions.map(\.id) == [open] + over.suffix(2))
        try answer(open, by: codex, String(repeating: "a", count: 90), on: desk)
        #expect(desk.questions.count == 3)
        // A large one takes the place of the others, and stays for whoever asked.
        let large = try ask(claude, String(repeating: "b", count: 95), on: desk)
        deliver(large, on: desk)
        try answer(large, by: codex, String(repeating: "c", count: 95), on: desk)
        #expect(desk.questions.map(\.id) == [large])
    }

    // MARK: Nobody to see it

    @Test func `without a window nothing goes, and the time goes on`() throws {
        let wire = try connect(claude, codex)
        let answered = try ask(claude)
        deliver(answered)
        let leaving = try ask(claude), waiting = try ask(claude)
        desk.endedTurn(codex.who)
        #expect(desk.begin(leaving, in: "a"))
        desk.hide([wire])
        #expect(!desk.mayGo(leaving))
        desk.returned(leaving)
        #expect(desk.next(for: codex.who) == nil)
        refusal(.noWindow) { _ = try ask(claude) }
        // What had already gone may still be answered, and nobody hears of it yet.
        try answer(answered, by: codex)
        #expect(state(answered)?.isOpen == false && !desk.isReady(answered))
        desk.expire(at: now + .seconds(1799))
        #expect(state(leaving)?.isOpen == true && state(waiting)?.isOpen == true)
        desk.expire(at: now + .seconds(1800))
        #expect(state(leaving) == .notDelivered(.timedOut) && state(waiting) == .notDelivered(.timedOut))
        #expect(!desk.isReady(leaving))
        desk.hide([])
        #expect(desk.isReady(answered) && desk.isReady(leaving) && desk.wires.map(\.wire.id) == [wire])
        #expect(desk.next(for: codex.who) == nil)
        let next = try ask(claude)
        #expect(desk.next(for: codex.who)?.question.id == next && !desk.isReady(next))
    }

    @Test func `an answer that waited for a window is gone with the wire, also when the same two are connected again`() throws {
        let wire = try connect(claude, codex), answered = try ask(claude)
        deliver(answered)
        desk.hide([wire])
        try answer(answered, by: codex)
        #expect(desk.disconnect(wire) == WireCut())
        desk.hide([])
        #expect(!desk.isReady(answered) && desk.asked(answered, by: claude.who, in: "a") == nil)
        _ = try connect(claude, codex)
        #expect(desk.asked(answered, by: claude.who, in: "a") == nil)
    }

    /// The oldest of all is the one that just got what everyone waited for.
    @Test func `a late answer to an old question is not thrown away to make room`() throws {
        var limits = WireDesk.Limits()
        limits.keptBytes = 100
        limits.row = 100
        let desk = WireDesk(limits: limits)
        try connect(claude, codex, on: desk)
        let old = try ask(claude, on: desk)
        deliver(old, on: desk)
        desk.endedTurn(codex.who)
        let new = try ask(claude, String(repeating: "b", count: 50), on: desk)
        deliver(new, on: desk)
        try answer(new, by: codex, on: desk)
        try answer(old, by: codex, String(repeating: "a", count: 90), on: desk)
        #expect(desk.questions.map(\.id) == [old])
        #expect(state(old, on: desk) == .answered(String(repeating: "a", count: 90), at: date, isLate: false))
    }
}
