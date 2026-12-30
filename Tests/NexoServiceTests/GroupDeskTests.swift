import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import Testing

@Suite struct GroupDeskTests {
    private let now = ContinuousClock.now
    private let date = Date(timeIntervalSince1970: 1000)
    private let desk = WireDesk()
    private let project = UUID()

    /// Each number is an agent in a terminal of its own. The last ones only ask.
    private let parties: [WireParty] = (1...12).map { number in
        WireParty(
            who: HandoffAsker(terminal: TerminalID(), order: 1, run: ProcessRun(pid: pid_t(number), seconds: 1, microseconds: 0)),
            agent: number > 10 ? .antigravity : number % 2 == 0 ? .codex : .claudeCode
        )
    }
    private var claude: WireParty { parties[0] }
    private var codex: WireParty { parties[1] }
    private var third: WireParty { parties[2] }
    private var gemini: WireParty { parties[10] }

    private func sight(_ party: WireParty) -> WireDesk.Sight {
        .init(agent: party.agent, role: party.receives ? .asksAndAnswers : .onlyAsks, run: party.who.run)
    }

    private func comer(_ party: WireParty, isOutside: Bool = false) -> WireDesk.Comer {
        .init(member: GroupMember(terminal: party.who.terminal, agent: party.agent, isOutside: isOutside), party: party, sight: sight(party))
    }

    /// A terminal where nobody can take part.
    private func empty(_ role: WireRole = .noAgent, _ terminal: TerminalID = TerminalID()) -> WireDesk.Comer {
        let agent: Agent? = role == .notLinked ? .codex : nil
        return .init(member: GroupMember(terminal: terminal, agent: agent), party: nil, sight: .init(agent: agent, role: role))
    }

    private func outcome(_ comers: [WireDesk.Comer], id: UUID = UUID(), in project: UUID? = nil, on desk: WireDesk? = nil) -> GroupOutcome {
        (desk ?? self.desk).form(AgentGroup(id: id, name: "Filtros", members: comers.map(\.member)), in: project ?? self.project, comers)
    }

    @discardableResult
    private func form(_ inside: [WireParty], outside: [WireParty] = [], id: UUID = UUID(), on desk: WireDesk? = nil) throws -> UUID {
        guard case .done(let live) = outcome(inside.map { comer($0) } + outside.map { comer($0, isOutside: true) }, id: id, on: desk) else {
            throw CocoaError(.featureUnsupported)
        }
        #expect(live.id == id && live.members.allSatisfy(\.isAllowed) && live.members.count == inside.count + outside.count)
        return id
    }

    private func seat(_ party: WireParty, in group: UUID, on desk: WireDesk? = nil) throws -> UUID {
        try #require((desk ?? self.desk).circles.first { $0.id == group }?.seats.first { $0.terminal == party.who.terminal }?.id)
    }

    /// To all, without `to`.
    private func ask(
        _ asker: WireParty, _ text: String = "?", to receiver: WireParty? = nil, in group: UUID, on desk: WireDesk? = nil,
        from conversation: String? = "a"
    ) throws -> UUID {
        let desk = desk ?? self.desk
        return try desk.ask(
            asker.who, in: conversation, to: [:], group: group, seat: try receiver.map { try seat($0, in: group, on: desk) }, text: text, on: date,
            at: now
        ) { GroupSpeaker(terminal: $0.who.terminal, agent: $0.agent, folder: "loja", branch: "b\($0.who.run.pid)") }
    }

    /// What is waiting for this one goes. Returns its id there.
    @discardableResult
    private func deliver(to party: WireParty, on desk: WireDesk? = nil) throws -> UUID {
        let desk = desk ?? self.desk, id = try #require(desk.next(for: party.who)).question.id
        #expect(desk.begin(id, in: "a") && desk.mayGo(id))
        desk.arrived(id, on: date)
        return id
    }

    private func answer(_ id: UUID, by party: WireParty, _ text: String = "!", on desk: WireDesk? = nil) throws {
        try (desk ?? self.desk).answer(id, by: party.who, in: "a", text: text, on: date, at: now)
    }

    private func states(_ message: UUID, on desk: WireDesk? = nil) -> [AgentQuestion.State] {
        (desk ?? self.desk).messages[message]?.question.receipts.map(\.state) ?? []
    }

    /// The answers that only the person can read.
    private func withheld(_ message: UUID) -> [Bool] {
        desk.messages[message]?.question.receipts.map { $0.isWithheld == true } ?? []
    }

    /// What the one who asked finds, and nothing of what is withheld.
    private func known(_ message: UUID, by asker: WireParty) -> [AgentQuestion.State] {
        let receipts = desk.askedGroup(message, by: asker.who, in: "a")?.question.receipts ?? []
        #expect(receipts.allSatisfy { $0.isWithheld == nil })
        return receipts.map(\.state)
    }

    private func refusal(_ reason: AgentRefusal, _ agent: Agent? = nil, _ work: () throws -> Void) {
        #expect(throws: AgentFailure(reason, agent: agent), performing: work)
    }

    private func answered(_ text: String = "!") -> AgentQuestion.State { .answered(text, at: date, isLate: false) }

    /// Another agent in the terminal of this one.
    private func next(after party: WireParty, _ agent: Agent? = nil) -> WireParty {
        let run = ProcessRun(pid: party.who.run.pid + 100, seconds: 2, microseconds: 0)
        return WireParty(who: HandoffAsker(terminal: party.who.terminal, order: 1, run: run), agent: agent ?? party.agent)
    }

    // MARK: Who is in it

    @Test func `a group takes two that can be asked, and each terminal once and in one group`() throws {
        #expect(outcome([comer(claude)]) == .refused(.tooFew) && outcome([]) == .refused(.tooFew))
        #expect(outcome([comer(claude), empty(), empty(.notLinked)]) == .refused(.tooFew))
        #expect(outcome([comer(claude), comer(codex, isOutside: true)]) == .refused(.tooFew))
        #expect(outcome([comer(claude), comer(gemini)]) == .refused(.tooFew))
        #expect(outcome([comer(claude), comer(codex), comer(claude, isOutside: true)]) == .refused(.terminal(claude.who.terminal, .sameTerminal)))
        #expect(desk.groups.isEmpty && desk.takeNews().isEmpty)
        // One without an agent keeps its place, and the one that only asks is outside.
        let id = UUID(), shell = empty()
        guard case .done(let live) = outcome([comer(claude), comer(codex), shell, comer(gemini, isOutside: true)], id: id) else {
            Issue.record("no group")
            return
        }
        #expect(desk.takeNews() == [.group(live)] && live.project == project && live.name == "Filtros" && !live.isPaused)
        #expect(live.members.map(\.mayAsk) == [true, true, false, true] && live.members.map(\.mayBeAsked) == [true, true, false, false])
        #expect(live.members.allSatisfy { !$0.needsConfirmation })
        #expect(outcome([comer(third), comer(claude)]) == .refused(.inOtherGroup(claude.who.terminal, group: id)))
        #expect(outcome([comer(third), comer(parties[3]), comer(claude, isOutside: true)]) != .refused(.inOtherGroup(claude.who.terminal, group: id)))
        // Again with the same id, nothing changes.
        _ = desk.takeNews()
        #expect(outcome([comer(parties[4]), comer(parties[5])], id: id) == .done(live) && desk.takeNews().isEmpty)
    }

    @Test func `one that only asks stays inside when the person confirms the group again, and nobody asks it`() throws {
        let id = UUID()
        guard case .done(let live) = outcome([comer(claude), comer(gemini), comer(codex)], id: id) else {
            Issue.record("no group")
            return
        }
        #expect(live.members.map(\.isOutside) == [false, false, false] && live.members.map(\.mayAsk) == [true, true, true])
        #expect(live.members.map(\.mayBeAsked) == [true, false, true] && live.members.allSatisfy { !$0.needsConfirmation })
        let own = try ask(gemini, in: id), other = try ask(claude, in: id)
        #expect(states(own).count == 2 && states(other).count == 1)
        // Inside this one, it is in no other.
        #expect(outcome([comer(third), comer(parties[3]), comer(gemini)]) == .refused(.inOtherGroup(gemini.who.terminal, group: id)))
    }

    @Test func `there is an end to how many are in a group, and to how many groups there are`() throws {
        #expect(outcome(parties[..<9].map { comer($0) }) == .refused(.full))
        let id = try form(Array(parties[..<8]))
        #expect(desk.join(id, comer(parties[8]), on: date) == .refused(.full))
        guard case .done(let live) = desk.join(id, comer(parties[8], isOutside: true), on: date) else {
            Issue.record("there is room outside")
            return
        }
        #expect(live.members.count == 9 && live.members.last?.isOutside == true)
        let many = WireDesk()
        func pair() -> [WireDesk.Comer] {
            (0..<2).map { _ in
                comer(WireParty(who: HandoffAsker(terminal: TerminalID(), order: 1, run: claude.who.run), agent: .claudeCode))
            }
        }
        for _ in 0..<AgentGroup.maxGroups { #expect(outcome(pair(), on: many) != .refused(.tooMany)) }
        #expect(outcome(pair(), on: many) == .refused(.tooMany) && outcome(pair(), in: UUID(), on: many) != .refused(.tooMany))
    }

    @Test func `one from outside comes in, and goes out only when two stay`() throws {
        let id = try form([claude, codex], outside: [third, gemini])
        #expect(desk.join(id, comer(gemini), on: date) == .refused(.terminal(gemini.who.terminal, .cannotReceive)))
        #expect(desk.join(id, comer(claude, isOutside: true), on: date) == .refused(.tooFew))
        #expect(desk.join(id, comer(third), on: date) == .done(try #require(desk.group(id))))
        #expect(desk.group(id)?.members.map(\.mayBeAsked) == [true, true, true, false])
        let asked = try ask(claude, to: codex, in: id), own = try ask(codex, to: third, in: id)
        #expect(desk.join(id, comer(codex, isOutside: true), on: date) == .done(try #require(desk.group(id))))
        // Nobody asks it anymore, and what it asked goes on.
        #expect(states(asked) == [.notDelivered(.notAllowed)] && states(own) == [.waiting(.busy)])
        #expect(desk.join(UUID(), comer(codex), on: date) == .refused(.gone))
        try form([parties[4], parties[5]])
        #expect(desk.join(id, comer(parties[4]), on: date) == .refused(.inOtherGroup(parties[4].who.terminal, group: desk.groups[1].id)))
    }

    // MARK: Asking

    @Test func `each one may ask any of the others, and one from outside is never asked`() throws {
        let id = try form([claude, codex, third], outside: [gemini])
        for (asker, count) in [(claude, 2), (codex, 2), (gemini, 3)] {
            let found = desk.circles(of: asker.who)
            #expect(found.map(\.id) == [id] && found[0].others.count == count)
            #expect(!found[0].others.contains { $0.party == gemini || $0.party == asker })
        }
        refusal(.notConnected) { _ = try ask(claude, to: gemini, in: id) }
        refusal(.notConnected) { _ = try ask(claude, to: claude, in: id) }
        refusal(.notConnected) { _ = try ask(parties[3], in: id) }
        let one = try ask(gemini, "qual?", to: codex, in: id)
        let entry = try deliver(to: codex)
        #expect(desk.next(for: claude.who) == nil && desk.next(for: third.who) == nil)
        let received = desk.received(by: codex.who, in: "a")
        #expect(received.map(\.question.text) == ["qual?"] && received[0].from.speaker?.agent == .antigravity && !received[0].from.mayAsk)
        for other in [gemini, claude] { refusal(.questionUnknown) { try answer(entry, by: other) } }
        try answer(entry, by: codex, "essa")
        let asked = try #require(desk.askedGroup(one, by: gemini.who, in: "a"))
        #expect(asked.question.receipts.map(\.state) == [answered("essa")] && !asked.question.isToAll && asked.to.map(\.party) == [codex])
        for (who, conversation) in [(claude, "a"), (codex, "a"), (gemini, "b"), (gemini, nil)] as [(WireParty, String?)] {
            #expect(desk.askedGroup(one, by: who.who, in: conversation) == nil)
        }
    }

    @Test func `who is called by a tag is only who has it, and nobody is taken for another`() throws {
        let id = try form([claude, codex, third], outside: [gemini])
        let tag = AgentTag(of: try seat(codex, in: id)), all = AgentTag(of: id)
        #expect(try desk.destination(tag, for: claude.who) == .seat(try seat(codex, in: id), in: id))
        #expect(try desk.destination(all, for: gemini.who) == .all(in: id) && desk.isGroup(all) && !desk.isGroup(tag))
        #expect(desk.receivers(at: .all(in: id), for: gemini.who) == [claude, codex, third])
        refusal(.severalConnected) { _ = try desk.destination(nil, for: claude.who) }
        for (tag, who) in [(tag, codex), (tag, parties[3]), (all, parties[3]), (AgentTag(of: try seat(gemini, in: id)), claude)] {
            refusal(.notConnected) { _ = try desk.destination(tag, for: who.who) }
        }
        // With only one to ask, there is nothing to choose. The group itself is never chosen without saying so.
        let pair = try form([parties[3], parties[4]])
        #expect(try desk.destination(nil, for: parties[3].who) == .seat(try seat(parties[4], in: pair), in: pair))
        // By a wire and by the group it is still only one, and the wire is what the person made for these two.
        let wire = Wire(id: UUID(), first: parties[3].end, second: parties[4].end, firstAsks: true, secondAsks: false)
        #expect(desk.connect(wire, parties[3], parties[4]) == .connected(LiveWire(wire: wire)))
        #expect(try desk.destination(nil, for: parties[3].who) == .wire(wire.id))
        let place = try seat(parties[4], in: pair)
        #expect(try desk.destination(AgentTag(of: place), for: parties[3].who) == .seat(place, in: pair))
        // The other one may not ask by it.
        #expect(try desk.destination(nil, for: parties[4].who) == .seat(try seat(parties[3], in: pair), in: pair))
        let far = Wire(id: UUID(), first: parties[3].end, second: parties[5].end, firstAsks: true, secondAsks: false)
        #expect(desk.connect(far, parties[3], parties[5]) == .connected(LiveWire(wire: far)))
        refusal(.severalConnected) { _ = try desk.destination(nil, for: parties[3].who) }
        // Two that begin the same.
        let twins = WireDesk(), ids = ["2222", "3333"].compactMap { UUID(uuidString: "abcdefab-\($0)-3333-4444-555555555555") }
        for (id, party) in zip(ids, [codex, third]) {
            let wire = Wire(id: id, first: claude.end, second: party.end, firstAsks: true, secondAsks: true)
            #expect(twins.connect(wire, claude, party) == .connected(LiveWire(wire: wire)))
        }
        refusal(.severalConnected) { _ = try twins.destination(AgentTag(of: ids[0]), for: claude.who) }
    }

    @Test func `a question to all has a state for each, and only what waits is cancelled`() throws {
        let id = try form([claude, codex, third, parties[3]])
        _ = desk.takeNews()
        let message = try ask(claude, "alguém mexeu?", in: id)
        let question = try #require(desk.messages[message]?.question)
        #expect(desk.takeNews() == [.groupQuestion(question)] && question.isToAll && question.number == 1)
        #expect(question.receipts.map(\.to.terminal) == [codex, third, parties[3]].map(\.who.terminal) && question.from.branch == "b1")
        let first = try deliver(to: codex)
        try deliver(to: third)
        try answer(first, by: codex, "eu")
        #expect(desk.cancel(message) && !desk.cancel(message))
        #expect(states(message) == [answered("eu"), .delivered, .notDelivered(.canceled)] && desk.next(for: parties[3].who) == nil)
        // Who asked may give up too, and what went stays.
        let left = try ask(gemini, in: try form([parties[4], parties[5]], outside: [gemini]))
        try deliver(to: parties[4])
        #expect(desk.cancel(left, as: .askerGaveUp) && states(left) == [.delivered, .notDelivered(.askerGaveUp)])
        // One of them is not the question, for who cancels.
        let other = try ask(claude, in: id)
        #expect(!desk.cancel(try #require(desk.next(for: codex.who)).question.id) && states(other)[0] == .waiting(.busy))
        #expect(desk.questions.isEmpty && desk.questions(ofGroup: id).map(\.number) == [1, 2])
    }

    @Test func `one that cannot get it does not stop the others`() throws {
        let id = try form([claude, codex, third, parties[3]])
        // Codex waits for Claude Code, through the third one.
        _ = try ask(codex, to: third, in: id)
        _ = try ask(third, to: claude, in: id)
        for _ in 0..<5 { _ = try ask(claude, to: parties[3], in: id) }
        refusal(.wouldGoAround, .codex) { _ = try ask(claude, to: codex, in: id) }
        refusal(.queueFull, .codex) { _ = try ask(claude, to: parties[3], in: id) }
        let message = try ask(claude, in: id)
        #expect(states(message) == [.notDelivered(.wouldGoAround), .notDelivered(.wouldGoAround), .notDelivered(.queueFull)])
        #expect(desk.messages[message]?.isOpen == false)
        // With its answer, nobody waits for Claude Code anymore.
        try answer(try deliver(to: claude), by: claude)
        let next = try ask(claude, in: id)
        #expect(states(next) == [.waiting(.busy), .waiting(.busy), .notDelivered(.queueFull)])
        desk.refused(by: third.who)
        #expect(states(next) == [.waiting(.busy), .notDelivered(.refused), .notDelivered(.queueFull)])
    }

    /// By a wire one way and by the group the other way, it is still a circle.
    @Test func `nobody asks who waits for it, by wires and groups together`() throws {
        let id = try form([claude, codex])
        let one = Wire(id: UUID(), first: codex.end, second: third.end, firstAsks: true, secondAsks: false)
        let other = Wire(id: UUID(), first: third.end, second: claude.end, firstAsks: true, secondAsks: false)
        #expect(desk.connect(one, codex, third) == .connected(LiveWire(wire: one)))
        #expect(desk.connect(other, third, claude) == .connected(LiveWire(wire: other)))
        let first = try desk.ask(codex.who, in: "a", to: nil, wire: one.id, text: "?", on: date, at: now)
        let message = try ask(claude, to: codex, in: id)
        refusal(.wouldGoAround, .claudeCode) { _ = try desk.ask(third.who, in: "a", to: nil, wire: other.id, text: "?", on: date, at: now) }
        #expect(desk.cancel(message) && desk.cancel(first))
        // The other way around.
        _ = try desk.ask(codex.who, in: "a", to: nil, wire: one.id, text: "?", on: date, at: now)
        _ = try desk.ask(third.who, in: "a", to: nil, wire: other.id, text: "?", on: date, at: now)
        refusal(.wouldGoAround, .codex) { _ = try ask(claude, to: codex, in: id) }
        #expect(states(try ask(codex, in: id)) == [.waiting(.busy)])
    }

    @Test func `what is asked needs a text, a conversation and someone to hear it`() throws {
        let id = try form([claude, codex])
        refusal(.textEmpty) { _ = try ask(claude, "", in: id) }
        refusal(.textTooLong) { _ = try ask(claude, String(repeating: "a", count: AgentRequest.maxText + 1), in: id) }
        for conversation in [nil, ""] { refusal(.askerUnknown) { _ = try ask(claude, in: id, from: conversation) } }
        desk.see(codex.who.terminal, .init(), on: date)
        refusal(.nobodyInGroup) { _ = try ask(claude, in: id) }
        #expect(desk.messages.isEmpty && desk.expected.isEmpty)
    }

    // MARK: The brake

    @Test func `a question to all counts once, and each answer counts`() throws {
        var limits = WireDesk.Limits()
        limits.row = 5
        let desk = WireDesk(limits: limits), id = try form([claude, codex, third, parties[3]], outside: [gemini], on: desk)
        func isPaused() -> Bool? { desk.group(id)?.isPaused }
        let message = try ask(claude, in: id, on: desk)
        let entries = try [codex, third, parties[3]].map { try deliver(to: $0, on: desk) }
        #expect(desk.circles[0].row == 1)
        for (entry, party) in zip(entries, [codex, third, parties[3]]) { try answer(entry, by: party, on: desk) }
        #expect(desk.circles[0].row == 4 && isPaused() == false)
        // The one from outside counts too.
        let last = try ask(gemini, to: codex, in: id, on: desk)
        let entry = try deliver(to: codex, on: desk)
        #expect(isPaused() == true && states(message, on: desk).allSatisfy { $0 == answered() })
        // A new one waits, and an answer goes by.
        let held = try ask(codex, in: id, on: desk)
        #expect(states(held, on: desk) == Array(repeating: .waiting(.paused), count: 3) && desk.next(for: third.who) == nil)
        try answer(entry, by: codex, on: desk)
        #expect(states(last, on: desk) == [answered()])
        // Also in the terminal of the one from outside.
        desk.personActed(in: gemini.who.terminal)
        #expect(isPaused() == false && states(held, on: desk) == Array(repeating: .waiting(.busy), count: 3))
        #expect(desk.goOn(group: id) && !desk.goOn(group: UUID()))
    }

    @Test func `a question to all that began to go also gets to the rest of them`() throws {
        var limits = WireDesk.Limits()
        limits.row = 1
        let desk = WireDesk(limits: limits), id = try form([claude, codex, third], on: desk)
        let message = try ask(claude, in: id, on: desk), next = try ask(claude, in: id, on: desk)
        try deliver(to: codex, on: desk)
        #expect(desk.group(id)?.isPaused == true && states(message, on: desk) == [.delivered, .waiting(.busy)])
        #expect(states(next, on: desk) == [.waiting(.paused), .waiting(.paused)])
        try answer(try deliver(to: third, on: desk), by: third, on: desk)
        #expect(states(message, on: desk) == [.delivered, answered()] && desk.next(for: third.who) == nil)
        #expect(desk.goOn(group: id) && desk.next(for: third.who) != nil)
    }

    // MARK: Someone else in the terminal

    @Test func `another agent in the terminal has nothing of the one before, until the person says so`() throws {
        let id = try form([claude, codex, third, parties[3]]), old = try seat(codex, in: id), new = next(after: codex)
        let delivered = try ask(claude, to: codex, in: id), entry = try deliver(to: codex)
        let waiting = try ask(third, to: codex, in: id), own = try ask(codex, to: parties[3], in: id)
        _ = desk.takeNews()
        desk.see(codex.who.terminal, sight(new), on: date)
        #expect(states(delivered) == [.unanswered(.cut)] && states(waiting) == [.notDelivered(.receiverGone)])
        #expect(states(own) == [.notDelivered(.askerGone)] && desk.next(for: parties[3].who) == nil && desk.next(for: new.who) == nil)
        let member = try #require(desk.group(id)?.members[1])
        #expect(!member.isAllowed && member.needsConfirmation && member.agent == .codex && !member.mayBeAsked)
        #expect(desk.takeNews().contains(.group(try #require(desk.group(id)))))
        // It neither asks, nor is asked, nor reads or answers what was of the other.
        #expect(desk.circles(of: new.who).isEmpty && desk.received(by: new.who, in: "a").isEmpty)
        for who in [new, codex] {
            refusal(.notConnected) { _ = try ask(who, in: id) }
            refusal(.questionUnknown) { try answer(entry, by: who) }
            #expect(desk.askedGroup(own, by: who.who, in: "a") == nil)
        }
        #expect(states(try ask(claude, in: id)).count == 2)
        // Going back to the first one is not a yes either.
        desk.see(codex.who.terminal, sight(codex), on: date)
        #expect(desk.group(id)?.members[1].isAllowed == false)
        desk.see(codex.who.terminal, sight(new), on: date)
        #expect(desk.join(id, comer(new), on: date) == .done(try #require(desk.group(id))) && desk.group(id)?.members[1].isAllowed == true)
        #expect(desk.received(by: new.who, in: "a").isEmpty && desk.askedGroup(own, by: new.who, in: "a") == nil)
        refusal(.questionUnknown) { try answer(entry, by: new) }
        // And whoever knew the other one by its tag does not get this one.
        #expect(try seat(codex, in: id) != old)
        refusal(.notConnected) { _ = try desk.destination(AgentTag(of: old), for: claude.who) }
    }

    @Test func `an agent that only asks stays inside, and is not asked`() throws {
        let id = try form([claude, codex, third]), new = next(after: codex, .antigravity)
        desk.see(codex.who.terminal, sight(new), on: date)
        guard case .done(let live) = desk.join(id, comer(new), on: date) else {
            Issue.record("it was inside")
            return
        }
        #expect(live.members[1].mayAsk && !live.members[1].mayBeAsked && !live.members[1].isOutside)
        #expect(states(try ask(claude, in: id)).count == 1)
        #expect(states(try ask(new, in: id)).count == 2)
    }

    /// With Control-Z, for one.
    @Test func `an agent that is not in front keeps what the person allowed`() throws {
        let id = try form([claude, codex])
        desk.see(codex.who.terminal, .init(), on: date)
        #expect(desk.group(id)?.members[1].isAllowed == false && desk.group(id)?.members[1].needsConfirmation == false)
        desk.see(codex.who.terminal, sight(codex), on: date)
        #expect(desk.group(id)?.members[1].isAllowed == true)
        desk.revoke(on: date) { $0 == codex }
        #expect(desk.group(id)?.members[1].needsConfirmation == true)
    }

    @Test func `who comes later gets nothing of what was said`() throws {
        let id = try form([claude, codex])
        let before = try ask(claude, "antes", in: id)
        #expect(desk.join(id, comer(third), on: date) == .done(try #require(desk.group(id))))
        #expect(desk.next(for: third.who) == nil && desk.received(by: third.who, in: "a").isEmpty && states(before).count == 1)
        #expect(desk.askedGroup(before, by: third.who, in: "a") == nil && !desk.expected.contains(third))
        #expect(states(try ask(claude, "depois", in: id)).count == 2)
        #expect(desk.next(for: third.who)?.question.text == "depois")
    }

    // MARK: The end

    @Test func `taking one out cuts all that is of it, and nothing else`() throws {
        let id = try form([claude, codex, third], outside: [gemini])
        let first = try ask(claude, in: id)
        try deliver(to: codex)
        let own = try ask(codex, to: third, in: id), outside = try ask(gemini, to: codex, in: id)
        #expect(desk.leave(id, codex.who.terminal, on: date) == .left(WireCut(alreadyGone: [first])))
        #expect(states(first) == [.unanswered(.cut), .waiting(.busy)] && states(own) == [.notDelivered(.notAllowed)])
        #expect(states(outside) == [.notDelivered(.notAllowed)] && desk.next(for: codex.who) == nil && !desk.isAnswering(codex.who))
        #expect(desk.next(for: third.who)?.question.text == "?" && desk.questions(ofGroup: id).count == 3)
        refusal(.notConnected) { _ = try ask(codex, in: id) }
        // With only one left, the person has to say it.
        #expect(desk.leave(id, third.who.terminal, on: date) == .wouldEnd && desk.group(id)?.members.count == 3)
        for _ in 0..<2 { #expect(desk.leave(id, gemini.who.terminal, on: date) == .left(WireCut())) }
        // Back again, it has nothing of before.
        #expect(desk.join(id, comer(codex), on: date) == .done(try #require(desk.group(id))))
        #expect(desk.next(for: codex.who) == nil && desk.received(by: codex.who, in: "a").isEmpty)
    }

    /// The person allows it for when it is delivered, and not for when it was written.
    @Test func `the answer of one that is taken out does not go when who asked did not get it yet`() throws {
        let id = try form([claude, codex, third]), message = try ask(claude, in: id)
        try answer(try deliver(to: codex), by: codex, "sai")
        try answer(try deliver(to: third), by: third, "fica")
        desk.hide([id])
        // With nobody to see it, nothing gets to who asked.
        desk.heard(message)
        _ = desk.takeNews()
        #expect(desk.leave(id, codex.who.terminal, on: date) == .left(WireCut()))
        // The person goes on reading it.
        #expect(states(message) == [answered("sai"), answered("fica")] && withheld(message) == [true, false])
        #expect(desk.takeNews().contains(.groupQuestion(try #require(desk.messages[message]).question)))
        desk.hide([])
        #expect(desk.isReady(message))
        #expect(known(message, by: claude) == [.unanswered(.cut), answered("fica")])
        // It got only the other one, and together again nothing goes either.
        desk.heard(message)
        #expect(desk.join(id, comer(codex), on: date) == .done(try #require(desk.group(id))))
        #expect(known(message, by: claude) == [.unanswered(.cut), answered("fica")])
        // It is told only once.
        _ = desk.takeNews()
        #expect(desk.leave(id, codex.who.terminal, on: date) == .left(WireCut()))
        #expect(withheld(message) == [true, false])
        #expect(!desk.takeNews().contains { if case .groupQuestion = $0 { true } else { false } })
    }

    @Test func `an answer that who asked already has stays, and one that waits for the others does not`() throws {
        let id = try form([claude, codex, third, parties[3]]), first = try ask(claude, to: codex, in: id)
        try answer(try deliver(to: codex), by: codex, "chegou")
        desk.heard(first)
        // To all, and the others have not answered.
        let second = try ask(claude, in: id)
        try answer(try deliver(to: codex), by: codex, "não chegou")
        #expect(!desk.isReady(second))
        #expect(desk.leave(id, codex.who.terminal, on: date) == .left(WireCut()))
        #expect(states(first) == [answered("chegou")] && withheld(first) == [false] && known(first, by: claude) == [answered("chegou")])
        // The person had already read it.
        #expect(states(second) == [answered("não chegou"), .waiting(.busy), .waiting(.busy)] && withheld(second) == [true, false, false])
        #expect(known(second, by: claude) == [.unanswered(.cut), .waiting(.busy), .waiting(.busy)])
    }

    @Test func `who asked and was taken out does not find the answers when it comes back`() throws {
        let id = try form([claude, codex, third]), message = try ask(claude, to: codex, in: id)
        try answer(try deliver(to: codex), by: codex)
        #expect(desk.leave(id, claude.who.terminal, on: date) == .left(WireCut()))
        #expect(states(message) == [answered()] && withheld(message) == [true])
        #expect(desk.join(id, comer(claude), on: date) == .done(try #require(desk.group(id))))
        #expect(known(message, by: claude) == [.unanswered(.cut)])
    }

    @Test func `one that the person puts outside, or whose agent had left, answers nothing either`() throws {
        let id = try form([claude, codex, third, parties[3]])
        let first = try ask(claude, to: codex, in: id), second = try ask(codex, to: third, in: id)
        try answer(try deliver(to: codex), by: codex)
        try answer(try deliver(to: third), by: third)
        // What it asked is still its own.
        #expect(desk.join(id, comer(codex, isOutside: true), on: date) == .done(try #require(desk.group(id))))
        #expect(states(first) == [answered()] && withheld(first) == [true] && known(first, by: claude) == [.unanswered(.cut)])
        #expect(states(second) == [answered()] && withheld(second) == [false] && known(second, by: codex) == [answered()])
        let last = try ask(claude, to: third, in: id)
        try answer(try deliver(to: third), by: third)
        // An agent that leaves by itself takes nothing back. The person does.
        desk.see(third.who.terminal, sight(next(after: third)), on: date)
        #expect(withheld(last) == [false] && known(last, by: claude) == [answered()])
        #expect(desk.leave(id, third.who.terminal, on: date) == .left(WireCut()))
        #expect(states(last) == [answered()] && states(second) == [answered()] && withheld(last) == [true] && withheld(second) == [true])
        #expect(known(last, by: claude) == [.unanswered(.cut)] && known(second, by: codex) == [.unanswered(.cut)])
    }

    @Test func `what is about to go does not go when it is cut, and nobody says that it did not`() throws {
        let id = try form([claude, codex, third]), message = try ask(claude, in: id)
        let entry = try #require(desk.next(for: codex.who)).question.id
        #expect(desk.begin(entry, in: "a") && desk.mayGo(entry))
        #expect(desk.leave(id, codex.who.terminal, on: date) == .left(WireCut(alreadyGone: [message])) && !desk.mayGo(entry))
        desk.arrived(entry, on: date)
        desk.returned(entry)
        #expect(states(message)[0] == .unanswered(.notConfirmed) && desk.next(for: codex.who) == nil)
        refusal(.questionUnknown) { try answer(entry, by: codex) }
    }

    @Test func `dissolving takes everything, and says what had already gone`() throws {
        let id = try form([claude, codex]), answered = try ask(claude, in: id)
        try answer(try deliver(to: codex), by: codex)
        let gone = try ask(claude, in: id), entry = try deliver(to: codex), waiting = try ask(claude, in: id)
        _ = desk.takeNews()
        #expect(desk.dissolve(id, on: date) == WireCut(alreadyGone: [gone]) && desk.dissolve(id, on: date) == WireCut())
        let ended = EndedGroup(id: id, project: project, name: "Filtros", reason: .dissolved, endedAt: date, hasConversation: false)
        #expect(desk.takeNews() == [.groupEnded(ended, questions: [answered, gone, waiting])])
        #expect(desk.groups.isEmpty && desk.endedGroups.isEmpty && desk.messages.isEmpty && desk.entries.isEmpty)
        refusal(.questionUnknown) { try answer(entry, by: codex) }
        #expect(desk.askedGroup(answered, by: claude.who, in: "a") == nil)
        // The same one again starts with nothing.
        try form([claude, codex], id: id)
        #expect(desk.questions(ofGroup: id).isEmpty && desk.received(by: codex.who, in: "a").isEmpty)
    }

    @Test func `with only one terminal left the group is over, and what was said stays until it is erased`() throws {
        let id = try form([claude, codex, third], outside: [gemini])
        let said = try ask(claude, in: id)
        try answer(try deliver(to: codex), by: codex, "eu")
        let outside = try ask(gemini, to: claude, in: id)
        desk.close(third.who.terminal, on: date)
        #expect(desk.group(id)?.members.count == 3 && states(said) == [answered("eu"), .notDelivered(.receiverGone)])
        let both = try ask(gemini, in: id)
        _ = desk.takeNews()
        desk.close(codex.who.terminal, on: date)
        let ended = EndedGroup(id: id, project: project, name: "Filtros", reason: .terminalClosed, endedAt: date, hasConversation: true)
        #expect(desk.groups.isEmpty && desk.endedGroups == [ended] && desk.expected.isEmpty)
        #expect(desk.takeNews().last == .groupEnded(ended, questions: [said, outside, both]))
        // Nobody took anything from who asked: what was asked of the ones that stayed has nowhere to go by.
        #expect(desk.questions(ofGroup: id).map(\.id) == [said, outside, both] && states(outside) == [.notDelivered(.groupOver)])
        #expect(states(both) == [.notDelivered(.groupOver), .notDelivered(.receiverGone)])
        // Who asked reads what came of it, and nobody asks there anymore.
        #expect(desk.askedGroup(said, by: claude.who, in: "a")?.to.map(\.mayAsk) == [false, false])
        #expect(desk.askedGroup(said, by: next(after: claude).who, in: "a") == nil)
        refusal(.notConnected) { _ = try ask(claude, in: id) }
        refusal(.notConnected) { _ = try desk.destination(AgentTag(of: id), for: claude.who) }
        desk.erase(id)
        desk.erase(id)
        #expect(desk.takeNews() == [.groupErased(id)] && desk.endedGroups.isEmpty && desk.messages.isEmpty)
    }

    @Test func `a group where nothing was said leaves nothing, and the oldest ones that are over leave`() throws {
        var limits = WireDesk.Limits()
        limits.ended = 2
        let desk = WireDesk(limits: limits)
        func end(saying isSaid: Bool) throws -> UUID {
            let id = try form([claude, codex], on: desk)
            if isSaid { _ = try ask(claude, in: id, on: desk) }
            _ = desk.takeNews()
            desk.close(codex.who.terminal, on: date)
            return id
        }
        let silent = try end(saying: false)
        guard case .groupEnded(let ended, questions: [])? = desk.takeNews().last else {
            Issue.record("it has to be told")
            return
        }
        #expect(ended.id == silent && !ended.hasConversation && desk.endedGroups.isEmpty)
        let ids = try (0..<3).map { _ in try end(saying: true) }
        #expect(desk.endedGroups.map(\.id) == Array(ids[1...]) && desk.takeNews().last == .groupErased(ids[0]) && desk.messages.count == 2)
    }

    // MARK: Nobody to see it

    @Test func `without a window nothing goes, and the time goes on`() throws {
        let id = try form([claude, codex, third])
        let message = try ask(claude, in: id), entry = try deliver(to: codex)
        #expect(desk.begin(try #require(desk.next(for: third.who)).question.id, in: "a"))
        let leaving = try #require(desk.leaving(to: third.who))
        desk.hide([id])
        #expect(!desk.mayGo(leaving))
        desk.returned(leaving)
        #expect(desk.next(for: third.who) == nil && states(message)[1] == .waiting(.busy))
        refusal(.noWindow) { _ = try ask(claude, to: codex, in: id) }
        // What had already gone may still be answered, and nobody hears of it yet.
        try answer(entry, by: codex)
        desk.expire(at: now + .seconds(1799))
        #expect(states(message) == [answered(), .waiting(.busy)] && !desk.isReady(message))
        desk.expire(at: now + .seconds(1800))
        #expect(states(message) == [answered(), .notDelivered(.timedOut)] && !desk.isReady(message))
        desk.hide([])
        #expect(desk.isReady(message) && desk.next(for: third.who) == nil && desk.group(id)?.members.count == 3)
        _ = try ask(claude, to: third, in: id)
        #expect(desk.next(for: third.who) != nil)
    }

    // MARK: A group and a wire

    @Test func `two of the same group may have a wire, and each question goes once and by its own way`() throws {
        let id = try form([claude, codex])
        let wire = Wire(id: UUID(), first: claude.end, second: codex.end, firstAsks: true, secondAsks: false)
        #expect(desk.connect(wire, claude, codex) == .connected(LiveWire(wire: wire)))
        #expect(try desk.destination(nil, for: claude.who) == .wire(wire.id))
        #expect(try desk.destination(AgentTag(of: wire.id), for: claude.who) == .wire(wire.id))
        let all = try ask(claude, "a todos", in: id)
        #expect(desk.entries.count == 1 && desk.questions.isEmpty)
        let entry = try deliver(to: codex)
        let single = try desk.ask(claude.who, in: "a", to: nil, wire: wire.id, text: "pelo cabo", on: date, at: now)
        #expect(desk.next(for: codex.who) == nil && desk.questions(ofGroup: id).count == 1)
        try answer(entry, by: codex)
        #expect(desk.next(for: codex.who)?.question.id == single && states(all) == [answered()])
        // The brake and the permission of one are not the ones of the other.
        #expect(desk.circles[0].row == 2 && desk.wires == [LiveWire(wire: wire)])
        refusal(.notConnected) { _ = try desk.ask(codex.who, in: "a", to: nil, wire: wire.id, text: "?", on: date, at: now) }
        let kept = try ask(claude, in: id)
        #expect(desk.disconnect(wire.id) == WireCut() && states(kept) == [.waiting(.busy)] && desk.next(for: codex.who)?.question.text == "?")
        #expect(desk.connect(wire, claude, codex) == .connected(LiveWire(wire: wire)))
        let last = try desk.ask(claude.who, in: "a", to: nil, wire: wire.id, text: "?", on: date, at: now)
        _ = desk.dissolve(id, on: date)
        #expect(desk.wires.count == 1 && desk.next(for: codex.who)?.question.id == last)
    }

    // MARK: What is kept

    @Test func `the oldest questions that are over leave, whole`() throws {
        var limits = WireDesk.Limits()
        limits.kept = 2
        limits.row = 100
        let desk = WireDesk(limits: limits), id = try form([claude, codex, third], on: desk)
        let open = try ask(claude, in: id, on: desk), cancelled = try ask(claude, in: id, on: desk)
        #expect(desk.cancel(cancelled))
        let last = try ask(claude, in: id, on: desk)
        #expect(desk.questions(ofGroup: id).map(\.id) == [open, last] && desk.entries.count == 4)
        #expect(desk.questions(ofGroup: id).map(\.number) == [1, 3])
    }
}
