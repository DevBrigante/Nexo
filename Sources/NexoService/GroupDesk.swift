import Foundation
import NexoProcess
import NexoProtocol

/// The groups, and what goes by in them. A question to a group is one message, and in each terminal that it is for it is the same as a
/// question that came by a wire: it waits in the same queue, goes by the same way and has the same states.
///
/// What the person allowed is of a process, as in a wire. The terminal stays in the group after it, and whoever comes next in it has
/// nothing until the person says so.
extension WireDesk {
    /// Who is in a terminal, as the service found it now.
    struct Sight: Equatable, Sendable {
        var agent: Agent?
        var role = WireRole.noAgent
        var run: ProcessRun?
    }

    /// A terminal that is about to be in a group. `party` is who the person allows there, when that one can take part.
    struct Comer: Sendable {
        let member: GroupMember
        let party: WireParty?
        let sight: Sight
    }

    struct Seat: Sendable {
        /// What the others call it by. Another one each time that a terminal comes in, or that the person allows someone else there.
        let id = UUID()
        let terminal: TerminalID
        var isOutside: Bool
        /// Who the person allowed, for as long as nobody else came to the terminal.
        var party: WireParty?
        var sight: Sight

        var live: LiveMember {
            let canTakePart = sight.role == .onlyAsks || sight.role == .asksAndAnswers
            return LiveMember(
                terminal: terminal, isOutside: isOutside, agent: sight.agent, role: sight.role,
                isAllowed: canTakePart && party != nil && party?.who.run == sight.run
            )
        }
    }

    struct Circle: Sendable {
        let id: UUID, project: UUID
        let name: String
        var seats: [Seat] = []
        /// Messages since the person last did something. A question counts when it first goes, whoever it is for.
        var row = 0
        /// In the order they were asked.
        var messages: [UUID] = []
        var lastNumber = 0
        /// Only of one that is over, and whose conversation is still here.
        var ended: EndedGroup?

        var inside: Int { seats.count { !$0.isOutside } }
        func seat(of who: HandoffAsker) -> Seat? { seats.first { $0.party?.who == who } }
        /// Whom this one may ask now.
        func receivers(for who: HandoffAsker) -> [Seat] {
            seat(of: who) == nil ? [] : seats.filter { $0.party?.who != who && $0.live.mayBeAsked }
        }
    }

    struct Message: Sendable {
        /// In one of the terminals that it is for. The entry is gone once nothing else may come of it.
        struct Copy: Sendable {
            let entry: UUID
            let seat: UUID
            let party: WireParty
        }

        var question: GroupQuestion
        let asker: WireParty
        let conversation: String
        /// One for each receipt, in the same order.
        let copies: [Copy]
        /// It went to someone, and the brake already knows of it.
        var isCounted = false
        /// The entries whose answer the one who asked already has.
        var heard: Set<UUID> = []

        var isOpen: Bool { question.receipts.contains { $0.state.isOpen } }
        /// What the one who asked may know, without the answers that are withheld from it.
        var forAsker: GroupQuestion {
            var known = question
            for place in known.receipts.indices where known.receipts[place].isWithheld == true {
                known.receipts[place].state = .unanswered(.cut)
                known.receipts[place].isWithheld = nil
            }
            return known
        }
        var bytes: Int {
            question.receipts.reduce(question.text.utf8.count) { sum, receipt in
                if case .answered(let text, _, _) = receipt.state { sum + text.utf8.count } else { sum }
            }
        }
    }

    /// Where a question of an agent goes.
    enum Destination: Equatable, Sendable {
        case wire(UUID)
        case seat(UUID, in: UUID)
        case all(in: UUID)
    }

    // MARK: What there is

    var groups: [LiveGroup] { circles.map(state) }
    /// The ones that are over and still have something to read.
    var endedGroups: [EndedGroup] { past.compactMap(\.ended) }
    /// Of one group, in the order they were asked.
    func questions(ofGroup id: UUID) -> [GroupQuestion] {
        ((circles + past).first { $0.id == id }?.messages ?? []).compactMap { messages[$0]?.question }
    }

    func group(_ id: UUID) -> LiveGroup? { circles.first { $0.id == id }.map(state) }
    /// Every one that this terminal is in.
    func groups(with terminal: TerminalID) -> [LiveGroup] {
        circles.filter { $0.seats.contains { $0.terminal == terminal } }.map(state)
    }
    func isGroup(_ tag: AgentTag) -> Bool { circles.contains { AgentTag(of: $0.id) == tag } }
    func isOfGroup(_ question: UUID) -> Bool { messages[question] != nil }

    private func state(_ circle: Circle) -> LiveGroup {
        LiveGroup(id: circle.id, project: circle.project, name: circle.name, members: circle.seats.map(\.live), isPaused: circle.row >= limits.row)
    }

    private func tell(_ index: Int) { news.append(.group(state(circles[index]))) }

    /// Only the last of what is said of a question.
    private func tell(_ message: UUID) {
        guard let question = messages[message]?.question else { return }
        news.removeAll { if case .groupQuestion(let other) = $0 { other.id == message } else { false } }
        news.append(.groupQuestion(question))
    }

    // MARK: What the person does

    /// All of them, or nothing. The ones of `comers` are as the service found them now, and all of `project`. One that only asks may be
    /// inside: that is how it was in the group that the person confirms again.
    func form(_ group: AgentGroup, in project: UUID, _ comers: [Comer]) -> GroupOutcome {
        if let live = self.group(group.id) { return .done(live) }
        var terminals: Set<TerminalID> = []
        for one in comers where !terminals.insert(one.member.terminal).inserted {
            return .refused(.terminal(one.member.terminal, .sameTerminal))
        }
        let inside = comers.filter { !$0.member.isOutside }
        guard inside.count <= AgentGroup.maxMembers, comers.count - inside.count <= AgentGroup.maxMembers else { return .refused(.full) }
        for one in inside {
            if let denial = twin(of: one, in: group.id) { return .refused(denial) }
        }
        guard inside.count(where: { $0.party?.receives == true }) > 1 else { return .refused(.tooFew) }
        guard circles.count(where: { $0.project == project }) < AgentGroup.maxGroups else { return .refused(.tooMany) }
        erase(group.id)
        var circle = Circle(id: group.id, project: project, name: group.name)
        circle.seats = comers.map(Self.seat)
        circles.append(circle)
        tell(circles.count - 1)
        return .done(state(circle))
    }

    private static func seat(_ comer: Comer) -> Seat {
        Seat(terminal: comer.member.terminal, isOutside: comer.member.isOutside, party: comer.party, sight: comer.sight)
    }

    /// A terminal is inside one group only.
    private func twin(of comer: Comer, in group: UUID) -> GroupDenial? {
        let terminal = comer.member.terminal
        let other = circles.first { $0.id != group && $0.seats.contains { $0.terminal == terminal && !$0.isOutside } }
        return other.map { .inOtherGroup(terminal, group: $0.id) }
    }

    /// Another terminal, or who is now in one that was already there.
    func join(_ id: UUID, _ comer: Comer, on date: Date) -> GroupOutcome {
        guard let index = circles.firstIndex(where: { $0.id == id }) else { return .refused(.gone) }
        let circle = circles[index], isOutside = comer.member.isOutside
        let place = circle.seats.firstIndex { $0.terminal == comer.member.terminal }, before = place.map { circle.seats[$0] }
        if before?.isOutside != isOutside {
            if !isOutside {
                if let denial = twin(of: comer, in: id) { return .refused(denial) }
                guard comer.sight.role != .onlyAsks else { return .refused(.terminal(comer.member.terminal, .cannotReceive)) }
            }
            guard circle.seats.count(where: { $0.isOutside == isOutside }) < AgentGroup.maxMembers else { return .refused(.full) }
            // Going outside, it leaves the others.
            guard before == nil || !isOutside || circle.inside > 2 else { return .refused(.tooFew) }
        }
        guard let place, let before else {
            circles[index].seats.append(Self.seat(comer))
            tell(index)
            return .done(state(circles[index]))
        }
        if let party = comer.party, before.party != party {
            cut(before, as: .left, on: date)
            circles[index].seats[place] = Seat(terminal: before.terminal, isOutside: before.isOutside, party: party, sight: before.sight)
        }
        // Nobody asks it anymore.
        if isOutside, !before.isOutside { cut(before, as: .byPerson(in: id), onlyTo: true, on: date) }
        circles[index].seats[place].isOutside = isOutside
        circles[index].seats[place].sight = comer.sight
        if circles[index].seats[place].live != before.live { tell(index) }
        return .done(state(circles[index]))
    }

    /// What was said stays, and says what came of each question.
    func leave(_ id: UUID, _ terminal: TerminalID, on date: Date) -> GroupLeaving {
        guard let index = circles.firstIndex(where: { $0.id == id }),
              let place = circles[index].seats.firstIndex(where: { $0.terminal == terminal }) else { return .left(WireCut()) }
        let seat = circles[index].seats[place]
        guard seat.isOutside || circles[index].inside > 2 else { return .wouldEnd }
        let gone = cut(seat, as: .byPerson(in: id), on: date)
        circles[index].seats.remove(at: place)
        tell(index)
        return .left(WireCut(alreadyGone: gone))
    }

    func dissolve(_ id: UUID, on date: Date) -> WireCut {
        guard let index = circles.firstIndex(where: { $0.id == id }) else { return WireCut() }
        let circle = circles.remove(at: index)
        let gone = circle.messages.filter { messages[$0]?.copies.contains { entries[$0.entry].map(Self.isGone) == true } == true }
        drop(circle.messages)
        news.append(.groupEnded(ending(of: circle, .dissolved, date), questions: circle.messages))
        return WireCut(alreadyGone: gone)
    }

    /// What was said in one that is over.
    func erase(_ id: UUID) {
        guard let index = past.firstIndex(where: { $0.id == id }) else { return }
        drop(past.remove(at: index).messages)
        news.append(.groupErased(id))
    }

    private func drop(_ gone: [UUID]) {
        for id in gone {
            messages.removeValue(forKey: id)?.copies.forEach { entries[$0.entry] = nil }
            news.removeAll { if case .groupQuestion(let question) = $0 { question.id == id } else { false } }
        }
    }

    private func ending(of circle: Circle, _ reason: GroupEnding, _ date: Date) -> EndedGroup {
        EndedGroup(
            id: circle.id, project: circle.project, name: circle.name, reason: reason, endedAt: date,
            hasConversation: reason == .terminalClosed && !circle.messages.isEmpty
        )
    }

    func goOn(group id: UUID) -> Bool {
        guard let index = circles.firstIndex(where: { $0.id == id }) else { return false }
        restart(circle: index)
        return true
    }

    func restart(circle index: Int) {
        let wasPaused = state(circles[index]).isPaused
        circles[index].row = 0
        if wasPaused { tellPause(circle: index) }
    }

    func countMessage(circle index: Int) {
        let wasPaused = state(circles[index]).isPaused
        circles[index].row += 1
        if state(circles[index]).isPaused != wasPaused { tellPause(circle: index) }
    }

    private func tellPause(circle index: Int) {
        tell(index)
        tellReason(in: circles[index].id)
    }

    // MARK: What happens in the terminals

    /// Who is there now. With another agent, the one that the person allowed is out for good, also if it comes back.
    func see(_ terminal: TerminalID, _ sight: Sight, on date: Date) {
        for index in circles.indices {
            guard let place = circles[index].seats.firstIndex(where: { $0.terminal == terminal }) else { continue }
            let before = circles[index].seats[place]
            guard before.sight != sight else { continue }
            circles[index].seats[place].sight = sight
            if let run = sight.run, let party = before.party, party.who.run != run { takeAway(place, in: index, on: date) }
            if circles[index].seats[place].live != before.live { tell(index) }
        }
    }

    /// The terminals stay, and what these had there is over.
    func revoke(on date: Date, where isOver: (WireParty) -> Bool) {
        for index in circles.indices {
            for (place, seat) in circles[index].seats.enumerated() where seat.party.map(isOver) == true {
                takeAway(place, in: index, on: date)
                if circles[index].seats[place].live != seat.live { tell(index) }
            }
        }
    }

    private func takeAway(_ place: Int, in index: Int, on date: Date) {
        cut(circles[index].seats[place], as: .left, on: date)
        circles[index].seats[place].party = nil
    }

    /// The terminal is not there anymore. A group with only one left is over, and what was said in it stays.
    func close(_ terminal: TerminalID, on date: Date) {
        for index in circles.indices.reversed() {
            guard let place = circles[index].seats.firstIndex(where: { $0.terminal == terminal }) else { continue }
            cut(circles[index].seats[place], as: .left, on: date)
            circles[index].seats.remove(at: place)
            guard circles[index].inside < 2 else {
                tell(index)
                continue
            }
            circles[index].seats.forEach { cut($0, as: .groupOver, on: date) }
            var circle = circles.remove(at: index)
            let ended = ending(of: circle, .terminalClosed, date)
            news.append(.groupEnded(ended, questions: circle.messages))
            guard ended.hasConversation else { continue }
            circle.ended = ended
            past.append(circle)
            let old = past.filter { $0.project == circle.project }.dropLast(limits.ended)
            old.forEach { erase($0.id) }
        }
    }

    private enum Cut {
        /// What was answered and is still on its way back stops too: what the person allows counts when it is delivered.
        case byPerson(in: UUID)
        /// The one there left, or its terminal closed.
        case left
        /// Another terminal closed, and there is no group without it.
        case groupOver
    }

    /// Ends what this one asked and what it was asked, and nobody answers any of it anymore. Returns what had already gone, and had no
    /// answer.
    @discardableResult
    private func cut(_ seat: Seat, as reason: Cut, onlyTo: Bool = false, on date: Date) -> [UUID] {
        var changed: [UUID] = [], gone: [UUID] = []
        for entry in inOrder {
            guard let route = entry.route, route.to == seat.id || !onlyTo && route.from == seat.id else { continue }
            if Self.isGone(entry), !gone.contains(route.message) { gone.append(route.message) }
            let state: AgentQuestion.State? = switch entry.question.state {
            // Nobody can take it back, and it may still get there.
            case .waiting where entry.isLeaving: .unanswered(.notConfirmed)
            case .waiting:
                switch reason {
                case .byPerson: .notDelivered(.notAllowed)
                case .left: .notDelivered(route.to == seat.id ? .receiverGone : .askerGone)
                case .groupOver: .notDelivered(.groupOver)
                }
            case .delivered, .unanswered(.turnEnded), .unanswered(.timedOut): .unanswered(.cut)
            case .unanswered, .answered, .notDelivered: nil
            }
            if let state {
                write(state, entry.isLeaving ? date : entry.question.deliveredAt, entry)
                if !changed.contains(route.message) { changed.append(route.message) }
            }
            entries[entry.question.id] = nil
        }
        if case .byPerson(let group) = reason {
            changed += withhold(from: seat.terminal, in: group, onlyTo: onlyTo).filter { !changed.contains($0) }
        }
        changed.forEach(tell)
        return gone
    }

    /// Withholds the answers of this terminal that did not get to who asked, and without `onlyTo` also the ones to it. The person goes on
    /// reading them. By the terminal, because who answered may have left it before. Returns the messages.
    private func withhold(from terminal: TerminalID, in group: UUID, onlyTo: Bool) -> [UUID] {
        (circles.first { $0.id == group }?.messages ?? []).filter { id in
            guard let message = messages[id] else { return false }
            let isAsker = !onlyTo && message.asker.who.terminal == terminal
            let places = message.copies.indices.filter { place in
                let copy = message.copies[place], receipt = message.question.receipts[place]
                guard case .answered = receipt.state, receipt.isWithheld != true else { return false }
                return (isAsker || copy.party.who.terminal == terminal) && !message.heard.contains(copy.entry)
            }
            for place in places { messages[id]?.question.receipts[place].isWithheld = true }
            return !places.isEmpty
        }
    }

    /// It went, or was about to, and has no answer.
    private static func isGone(_ entry: Entry) -> Bool {
        entry.isLeaving || !entry.isWaiting && !entry.isAnswered && entry.question.deliveredAt != nil
    }

    // MARK: Questions

    /// The one that this agent calls by `tag`, among the ones that it may ask now. With two that look the same, nobody can tell which one it
    /// means.
    ///
    /// Without it, the only agent that there is, however many ways lead to it. By a wire when there is one: the person made it for these
    /// two, and the group for all that are in it.
    func destination(_ tag: AgentTag?, for who: HandoffAsker) throws(AgentFailure) -> Destination {
        let wired = others(than: who).filter(\.mayAsk)
        guard let tag else {
            let seats = circles.flatMap { circle in
                circle.receivers(for: who).map { (party: $0.party, place: Destination.seat($0.id, in: circle.id)) }
            }
            guard let one = wired.first.map({ Destination.wire($0.id) }) ?? seats.first?.place else { throw AgentFailure(.notConnected) }
            guard Set(wired.map(\.party) + seats.compactMap(\.party)).count == 1 else { throw AgentFailure(.severalConnected) }
            return one
        }
        var found: [(id: UUID, place: Destination)] = wired.map { ($0.id, .wire($0.id)) }
        for circle in circles where circle.seat(of: who) != nil {
            found += circle.receivers(for: who).map { ($0.id, .seat($0.id, in: circle.id)) }
            found.append((circle.id, .all(in: circle.id)))
        }
        found.removeAll { AgentTag(of: $0.id) != tag }
        guard let one = found.first else { throw AgentFailure(.notConnected) }
        guard found.count == 1 else { throw AgentFailure(.severalConnected) }
        return one.place
    }

    func receivers(at destination: Destination, for who: HandoffAsker) -> [WireParty] {
        switch destination {
        case .wire(let id): others(than: who).filter { $0.id == id }.map(\.party)
        case .seat(let seat, let id): receivers(in: id, for: who).filter { $0.id == seat }.compactMap(\.party)
        case .all(let id): receivers(in: id, for: who).compactMap(\.party)
        }
    }

    private func receivers(in id: UUID, for who: HandoffAsker) -> [Seat] { circles.first { $0.id == id }?.receivers(for: who) ?? [] }

    /// As in a wire. `seat` is `nil` for a question to all: then each one goes or not by itself, and one that cannot get it does not stop
    /// the others. `speak` says how each one is shown, also after it left.
    func ask(
        _ who: HandoffAsker, in conversation: String?, to destinations: [HandoffAsker: String], group: UUID, seat: UUID?, text: String,
        on date: Date, at now: ContinuousClock.Instant, speak: (WireParty) -> GroupSpeaker
    ) throws(AgentFailure) -> UUID {
        guard let index = circles.firstIndex(where: { $0.id == group }), let from = circles[index].seat(of: who), let asker = from.party else {
            throw AgentFailure(.notConnected)
        }
        let seats = circles[index].receivers(for: who).filter { seat == nil || $0.id == seat }
        guard !seats.isEmpty else { throw AgentFailure(seat == nil ? .nobodyInGroup : .notConnected) }
        guard isSeen(group) else { throw AgentFailure(.noWindow) }
        guard let conversation, !conversation.isEmpty else { throw AgentFailure(.askerUnknown) }
        guard !text.isEmpty else { throw AgentFailure(.textEmpty) }
        guard text.utf8.count <= AgentRequest.maxText else { throw AgentFailure(.textTooLong) }

        let message = UUID(), number = circles[index].lastNumber + 1
        let first = AgentQuestion.State.waiting(state(circles[index]).isPaused ? .paused : .busy)
        var copies: [Message.Copy] = [], receipts: [GroupReceipt] = [], going: [Entry] = []
        for one in seats {
            guard let party = one.party else { continue }
            var state = first
            if waits(party.who, for: who) {
                if seat != nil { throw AgentFailure(.wouldGoAround, agent: party.agent) }
                state = .notDelivered(.wouldGoAround)
            } else if isFull(party.who, in: group) {
                if seat != nil { throw AgentFailure(.queueFull, agent: party.agent) }
                state = .notDelivered(.queueFull)
            }
            let question = AgentQuestion(id: UUID(), wire: group, number: number, from: who.terminal, text: text, askedAt: date, state: state)
            copies.append(Message.Copy(entry: question.id, seat: one.id, party: party))
            receipts.append(GroupReceipt(to: speak(party), state: state))
            guard state.isOpen else { continue }
            lastNumber += 1
            going.append(Entry(
                question: question, from: asker, to: party, number: lastNumber, end: now + limits.time, asker: conversation,
                conversation: destinations[party.who], route: Entry.Route(message: message, from: from.id, to: one.id)
            ))
        }
        for entry in going { entries[entry.question.id] = entry }
        messages[message] = Message(
            question: GroupQuestion(
                id: message, group: group, number: number, from: speak(asker), text: text, askedAt: date, isToAll: seat == nil, receipts: receipts
            ), asker: asker, conversation: conversation, copies: copies
        )
        circles[index].lastNumber = number
        circles[index].messages.append(message)
        tell(message)
        trim(circle: index, except: message)
        return message
    }

    /// Only for the ones that it still waits for. False when there is none.
    func cancel(message id: UUID, as reason: AgentQuestion.Undelivered) -> Bool {
        let waiting = (messages[id]?.copies ?? []).compactMap { entries[$0.entry] }.filter { $0.isWaiting && !$0.isLeaving }
        for entry in waiting { settle(entry.question.id, .notDelivered(reason)) }
        return !waiting.isEmpty
    }

    /// A question that this one asked, in the conversation that it is in, with who each receipt is of. Also in a group that is over
    /// because a terminal closed.
    func askedGroup(_ id: UUID, by who: HandoffAsker, in conversation: String?) -> (question: GroupQuestion, to: [Other])? {
        guard let message = messages[id], message.asker.who == who, Self.isSame(message.conversation, conversation),
              let circle = (circles + past).first(where: { $0.id == message.question.group }), let own = circle.seat(of: who) else { return nil }
        return (message.forAsker, zip(message.copies, message.question.receipts).map { copy, receipt in
            let isThere = circle.ended == nil && circle.receivers(for: who).contains { $0.id == copy.seat }
            return Other(
                id: copy.seat, party: copy.party, mayAsk: isThere, mayBeAsked: isThere && own.live.mayBeAsked, speaker: receipt.to
            )
        })
    }

    /// The one who asked got all that there is of this one now, and nobody can take that back.
    func heard(_ id: UUID) {
        guard let message = messages[id], isSeen(message.question.group) else { return }
        for (copy, receipt) in zip(message.copies, message.question.receipts) {
            if case .answered = receipt.state, receipt.isWithheld != true { messages[id]?.heard.insert(copy.entry) }
        }
    }

    /// Who asked, for who got it.
    func asker(of entry: Entry) -> Other? {
        guard let route = entry.route, let message = messages[route.message],
              let circle = circles.first(where: { $0.id == entry.question.wire }) else { return nil }
        return Other(
            id: route.from, party: entry.from, mayAsk: circle.receivers(for: entry.to.who).contains { $0.id == route.from }, mayBeAsked: true,
            speaker: message.question.from
        )
    }

    /// The groups of this one, with whom it may ask in each.
    func circles(of who: HandoffAsker) -> [(id: UUID, name: String, others: [Other])] {
        circles.compactMap { circle in
            guard let own = circle.seat(of: who) else { return nil }
            return (circle.id, circle.name, circle.receivers(for: who).compactMap { seat in
                seat.party.map { Other(id: seat.id, party: $0, mayAsk: true, mayBeAsked: own.live.mayBeAsked) }
            })
        }
    }

    /// Whose question this is, for what the other agent reads.
    func group(of question: AgentQuestion) -> (name: String, isToAll: Bool)? {
        guard let route = entries[question.id]?.route, let message = messages[route.message],
              let circle = circles.first(where: { $0.id == question.wire }) else { return nil }
        return (circle.name, message.question.isToAll)
    }

    // MARK: What came of it

    /// Without telling it.
    private func write(_ state: AgentQuestion.State, _ deliveredAt: Date?, _ entry: Entry) {
        guard let route = entry.route, let place = messages[route.message]?.copies.firstIndex(where: { $0.entry == entry.question.id }) else { return }
        messages[route.message]?.question.receipts[place].state = state
        messages[route.message]?.question.receipts[place].deliveredAt = deliveredAt
    }

    func settled(_ entry: Entry, _ route: Entry.Route) {
        write(entry.question.state, entry.question.deliveredAt, entry)
        tell(route.message)
        if let index = circles.firstIndex(where: { $0.id == entry.question.wire }) { trim(circle: index, except: route.message) }
    }

    /// As in a wire, with whole messages.
    private func trim(circle index: Int, except changed: UUID) {
        while true {
            let all = circles[index].messages.compactMap { messages[$0] }
            guard all.count > limits.kept || all.reduce(0, { $0 + $1.bytes }) > limits.keptBytes, let oldest = all.first(where: { message in
                message.question.id != changed && !message.isOpen && !message.copies.contains { entries[$0.entry]?.isLeaving == true }
            }) else { return }
            drop([oldest.question.id])
            circles[index].messages.removeAll { $0 == oldest.question.id }
        }
    }
}
