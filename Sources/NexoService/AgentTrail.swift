import Foundation
import NexoProcess
import NexoProtocol

/// A conversation of an earlier agent of the terminal. Only which one it is: nothing that was said in it is kept.
struct PastConversation: Equatable, Sendable {
    enum End: Equatable, Sendable {
        /// The agent is still there. All of it counts.
        case open
        /// When the agent left. Of Codex, whose server says when each turn began.
        case before(Date)
        /// How far the file went when the agent left. `nil` when there was none.
        case at(SessionMark?)
    }

    let agent: Agent
    let id: String
    /// Where the agent was.
    let folder: String?
    /// Something was said in it, and there has to be a file.
    var hasStarted: Bool
    var began: Date
    /// Of Codex: how it was opened, which is how to read it.
    var codex: CodexLink?
    var end = End.open
}

/// A conversation that the Antigravity of another terminal said was its own, and for how long. It may be of someone else before
/// and after that.
struct ConversationClaim: Equatable, Sendable {
    let id: String
    let from: Date
    var to = Date.distantFuture

    func explains(_ trace: AntigravitySession.Trace) -> Bool { id == trace.id && from <= trace.changed && trace.changed <= to }

    func until(_ end: Date) -> ConversationClaim { ConversationClaim(id: id, from: from, to: min(to, end)) }
}

/// An Antigravity that was here for a while and never said a conversation. It had none, or its hook did not run: only the disk can
/// tell.
struct SilentSession: Equatable, Sendable {
    let agent: Agent
    let run: ProcessRun
    /// The earliest that something of it may be, which is no time at all when the clock was set back.
    let began: Date
    /// The first look that found it gone. `nil` while it is there.
    let ended: Date?
    /// When it was first seen here.
    let seen: Date
    /// Whether it is enough that the person goes back to the conversation and then to who asks. By then who asks now is one of the
    /// earlier ones, and its own conversation has to be known. An Antigravity would only leave the one it is in.
    var canGoBack = true
    /// The conversations that changed meanwhile and nobody explained, when that was already looked at.
    var traces: [AntigravitySession.Trace]?
    var claims: [ConversationClaim] = []
}

/// An agent that left, and of which something has to be seen in the disk before anyone else goes on with it.
struct LeftAgent: Equatable, Sendable {
    let run: ProcessRun
    /// `nil` for one that never said any.
    let conversation: PastConversation?
    let began: Date
    let gone: Date
}

/// Which conversation an agent has, and since when at the latest.
struct ConversationUse: Equatable, Sendable {
    let agent: Agent
    let id: String
    let from: Date
    /// The first look that found the agent gone.
    let to: Date?
}

/// The agents that were in the foreground of one terminal, in order, and the conversation of each one. Only in memory, for as
/// long as the terminal is open.
struct AgentTrail: Sendable {
    /// What was found out about the conversation of an agent that is running.
    enum Reading: Equatable, Sendable {
        /// Without a `folder` when the agent does not say where it is, and its conversations are not kept by folder.
        case found(id: String, folder: String?, hasStarted: Bool)
        /// Not there yet, not there anymore, or half written: it says nothing against what is already known.
        case nothing
        /// It is there, and does not hold.
        case doubtful
    }

    /// What the disk had when an agent left.
    enum Ending: Equatable, Sendable {
        /// `nil` when there was no file.
        case file(SessionMark?)
        /// Of one that said nothing: the conversations that may have changed while it was there.
        case silent([AntigravitySession.Trace])
    }

    static let limit = 32
    /// Whoever leaves before this and never had a conversation only ran a command, as `claude --version`.
    static let shortest = Duration.seconds(5)
    /// Whoever is there for this long was opened to be used.
    static let settling = Duration.seconds(2)
    /// Past this, what an agent says is not of someone else for sure.
    private static let maxClaims = 1000

    fileprivate struct Entry: Sendable {
        let agent: Agent
        let run: ProcessRun
        let began: Date
        let first: ContinuousClock.Instant
        var last: ContinuousClock.Instant
        /// Since when it is not in front, by the first look that did not find it there.
        var ended: Date?
        /// The first look that found that the process had exited. It may be a while after the other one.
        var gone: Date?
        /// `nil` until the disk was looked at after that.
        var ending: Ending?
        var wasLookedAt = false
        /// With `/clear` the same process goes to another one, and only the last one counts.
        var conversation: (id: String, folder: String?, hasStarted: Bool)?
        /// Since when at the latest it is in this one, and when that was last seen.
        var since: Date
        var confirmed: Date?
        /// The ones that an agent of another terminal had at the same time. What each one said is mixed in the file.
        var shared: Set<String> = []
        /// The ones that its hook said, in order. The last one has no end while nothing says that it left it.
        var claims: [ConversationClaim] = []
        /// When its hook last said the one that is known.
        var heard: Date?
        /// Another one that was said and is a doubt, since when at the latest it may be there and when that hook started.
        var other: (id: String, from: Date, start: Date)?
        /// When the last hook started, of the ones whose order is known, and whether that was at the end of a turn.
        var said: (start: Date, hasStarted: Bool)?
        var isDoubtful = false
        /// It asked for something here, and only does it in a conversation.
        var isTalking = false
        /// Of Codex: where it keeps its conversations. `nil` when the system did not tell.
        var home: String?
        var wasHomeRead = false
    }

    private var entries: [Entry] = []
    /// The first ones made room for others.
    private(set) var hasLostOldest = false
    /// The last look at the clock, and at one that nobody sets.
    private var clock: (date: Date, now: ContinuousClock.Instant)?
    /// The clock was set back, and a time up to this one may be of before or after that.
    private var unsure: Date?

    /// Without this, a hook from before the clock was set back would pass for the last one.
    private mutating func look(_ date: Date, _ now: ContinuousClock.Instant) {
        if let clock {
            let expected = clock.date.addingTimeInterval((now - clock.now) / .seconds(1))
            // A short way back shows only in two looks that are closer than that.
            if date < expected.addingTimeInterval(-1) || date < clock.date { unsure = max(unsure ?? expected, expected) }
        }
        clock = (date, now)
    }

    mutating func note(_ seen: SeenAgent, at date: Date, _ now: ContinuousClock.Instant) {
        look(date, now)
        if entries.last?.run == seen.run {
            entries[entries.count - 1].last = now
            entries[entries.count - 1].isBack()
            return
        }
        if let i = entries.firstIndex(where: { $0.run == seen.run }) {
            // It was suspended, and is back.
            var entry = entries.remove(at: i)
            entry.last = now
            entry.isBack()
            entries.append(entry)
            return
        }
        entries.append(Entry(agent: seen.agent, run: seen.run, began: date, first: now, last: now, since: seen.run.start))
        if entries.count > Self.limit {
            entries.removeFirst()
            hasLostOldest = true
        }
    }

    /// Who is in front now, if anyone. The others may have left.
    mutating func see(
        _ inFront: ProcessRun?, at date: Date, _ now: ContinuousClock.Instant, isAlive: (ProcessRun) -> Bool = { $0.isAlive }
    ) {
        look(date, now)
        for i in entries.indices where entries[i].run != inFront {
            if entries[i].ended == nil { entries[i].ended = date }
            if entries[i].gone == nil, !isAlive(entries[i].run) { entries[i].gone = date }
        }
    }

    /// The ones that left and nobody looked at yet. `again` also has the ones where that failed.
    mutating func leftAgents(shortest: Duration = shortest, again: Bool = false) -> [LeftAgent] {
        entries.indices.compactMap { i in
            let entry = entries[i]
            guard let gone = entry.gone, entry.ending == nil, again || !entry.wasLookedAt, entry.isInFile,
                  entry.conversation != nil || isSilent(entry, shortest) else { return nil }
            entries[i].wasLookedAt = true
            let (began, ended) = time(of: entry)
            return LeftAgent(
                run: entry.run, conversation: whole(entry), began: began, gone: entry.conversation == nil ? ended ?? gone : gone
            )
        }
    }

    mutating func settle(_ left: LeftAgent, _ ending: Ending) {
        guard let i = entries.firstIndex(where: { $0.run == left.run }), entries[i].gone != nil,
              entries[i].conversation?.id == left.conversation?.id else { return }
        entries[i].ending = ending
    }

    /// Asked once, while it is there: nobody tells it later, and it does not change.
    func needsHome(of run: ProcessRun) -> Bool { entries.contains { $0.run == run && $0.agent == .codex && !$0.wasHomeRead } }

    mutating func knowHome(_ home: String?, of run: ProcessRun) {
        guard needsHome(of: run), let i = entries.firstIndex(where: { $0.run == run }) else { return }
        entries[i].wasHomeRead = true
        entries[i].home = home
    }

    /// Of this process. `nil` when it is in none that is known.
    func use(of run: ProcessRun) -> ConversationUse? {
        entries.first { $0.run == run }.flatMap { entry in
            entry.conversation.map { ConversationUse(agent: entry.agent, id: $0.id, from: entry.since, to: entry.gone) }
        }
    }

    /// Whether an agent here had this conversation at the same time. From then on nobody can tell who said what in it.
    mutating func share(_ use: ConversationUse) -> Bool {
        var isShared = false
        for i in entries.indices where entries[i].agent == use.agent && entries[i].conversation?.id == use.id
            && entries[i].since < use.to ?? .distantFuture && use.from < entries[i].gone ?? .distantFuture {
            entries[i].shared.insert(use.id)
            isShared = true
        }
        return isShared
    }

    mutating func share(_ id: String, of run: ProcessRun) {
        if let i = entries.firstIndex(where: { $0.run == run }) { entries[i].shared.insert(id) }
    }

    var claims: [ConversationClaim] {
        entries.flatMap { entry in entry.claims.map { $0.until(entry.gone ?? .distantFuture) } }
    }

    func has(_ run: ProcessRun) -> Bool { entries.contains { $0.run == run } }

    mutating func heard(from run: ProcessRun) {
        if let i = entries.firstIndex(where: { $0.run == run }) { entries[i].isTalking = true }
    }

    /// The conversation that is known is not the one there anymore, and nobody knows yet which one is.
    mutating func leftConversation(of run: ProcessRun, unless id: (String) -> Bool) {
        guard let i = entries.firstIndex(where: { $0.run == run }), let known = entries[i].conversation, !id(known.id) else { return }
        entries[i].isDoubtful = true
    }

    /// Whose work this one could go on with: the last other agent that did some here. `nil` for one that has just come, which may
    /// be only a command. An Antigravity that said no conversation did none that could be sent, however long it was here.
    func work(before run: ProcessRun) -> Agent? {
        guard let i = entries.firstIndex(where: { $0.run == run }), entries[i].last - entries[i].first >= Self.settling else { return nil }
        let agent = entries[i].agent
        return entries[..<i].last {
            $0.agent != agent && ($0.conversation?.hasStarted ?? ($0.agent != .antigravity && $0.last - $0.first >= Self.shortest))
        }?.agent
    }

    mutating func know(_ reading: Reading, of run: ProcessRun, at date: Date = .now) {
        guard let i = entries.firstIndex(where: { $0.run == run }) else { return }
        switch reading {
        case .found(let id, let folder, let hasStarted):
            // The file may leave the disk later, and then something is missing.
            let hadStarted = entries[i].conversation.map { $0.id == id && $0.hasStarted } ?? false
            if let known = entries[i].conversation, known.id != id {
                // It went there after it was last seen in the other one.
                entries[i].since = entries[i].confirmed ?? entries[i].since
                entries[i].ending = nil
                entries[i].wasLookedAt = false
            }
            entries[i].conversation = (id, folder, hasStarted || hadStarted)
            entries[i].confirmed = date
            entries[i].isDoubtful = false
        case .nothing: break
        case .doubtful: entries[i].isDoubtful = true
        }
    }

    /// The agent says by itself which one it is in, and that may come before anyone saw it in front. It does not change who was
    /// there last: one that is in the background speaks too.
    ///
    /// What counts is when each `hook` started, and not when it got here: one with more to read comes after a later one. One that
    /// cannot be put in order, or that nobody listened to, leaves a doubt until a later one.
    ///
    /// The end of a turn may also start its hook after the person went to another conversation. By itself it takes nobody out of the
    /// one that is known, and is a doubt: the next one of either of the two tells. The start of a conversation is where the agent is
    /// from then on, also when it leaves a doubt.
    mutating func hear(
        _ id: String, hasStarted: Bool, by hook: ProcessRun, isListening: Bool = true, from seen: SeenAgent, at date: Date,
        _ now: ContinuousClock.Instant
    ) {
        look(date, now)
        if !entries.contains(where: { $0.run == seen.run }) { note(seen, at: date, now) }
        guard let i = entries.firstIndex(where: { $0.run == seen.run }) else { return }
        let start = hook.start, isSame = entries[i].conversation?.id == id
        if isSame, hasStarted { entries[i].conversation?.hasStarted = true }
        // From before the clock went back, and nobody saw that.
        if start > date { unsure = max(unsure ?? start, start) }
        var isOrdered = true
        if let unsure, start <= unsure {
            isOrdered = false
        } else if let last = entries[i].said, start <= last.start {
            // The start of a conversation may come after the end of a turn of the one before, which is what counted.
            guard start == last.start || !hasStarted && last.hasStarted else { return }
            isOrdered = false
        }
        // Nothing goes to the file before the first thing that is sent, and the hook runs right then. Without that hook, it may have
        // been there since the one before.
        let from = hasStarted ? entries[i].said?.start ?? seen.run.start : start
        let again = entries[i].other.flatMap { $0.id == id ? $0 : nil }
        if start > entries[i].said?.start ?? .distantPast { entries[i].said = (start, hasStarted) }
        let isSure = isOrdered && isListening
        guard hasStarted ? isSure && (isSame || entries[i].conversation == nil || again != nil) : isSure || !isSame else {
            entries[i].other = isSame ? nil : again ?? (id, from, start)
            if !isSame { entries[i].doubt() }
            return
        }
        know(.found(id: id, folder: nil, hasStarted: hasStarted), of: seen.run, at: start)
        if !isSame {
            entries[i].since = again?.from ?? from
            entries[i].endClaim(at: hasStarted ? entries[i].heard : start)
        }
        if isOrdered, entries[i].claims.count < Self.maxClaims { entries[i].claim(id, from: again?.start ?? start) }
        entries[i].heard = date
        entries[i].other = nil
        if !isSure { entries[i].doubt() }
    }

    /// From the oldest to the newest, each conversation once, where it was last used. Without the one of who asks, whose
    /// processes are `chain`, also when it was already open before in this terminal. Throws when it cannot tell all of them:
    /// what is left out in silence would pass for nothing. The ones of `silent` and of `unfollowed` are not here.
    ///
    /// Each one goes up to where it was when its last agent here left. Someone may have gone on with it in another place.
    func conversations(before chain: [ProcessRun], shortest: Duration = shortest) throws(AgentFailure) -> [PastConversation] {
        let asking = entries.last { chain.contains($0.run) }
        var found: [PastConversation] = []
        for entry in entries.reversed() where !chain.contains(entry.run) {
            guard let conversation = entry.conversation, !entry.isDoubtful else {
                if isQuiet(entry), entry.agent == .antigravity || entry.last - entry.first < shortest { continue }
                if unfollowed(entry) != nil { continue }
                throw AgentFailure(.conversationUnknown, agent: entry.agent)
            }
            if let asking, asking.agent == entry.agent, asking.conversation?.id == conversation.id { continue }
            if let i = found.firstIndex(where: { $0.agent == entry.agent && $0.id == conversation.id }) {
                // The work in it began with the first of them.
                found[i].began = entry.began
                if conversation.hasStarted { found[i].hasStarted = true }
                continue
            }
            guard !entry.shared.contains(conversation.id), let past = past(entry) else {
                throw AgentFailure(.conversationUnreadable, agent: entry.agent)
            }
            found.append(past)
        }
        return found.reversed()
    }

    /// The ones that nobody can tell apart from an Antigravity whose hook did not run. One that was seen to have had nothing is not
    /// a doubt anymore, whatever changes later. Nor is what was in the conversation of who asks when that one got there.
    func silent(before chain: [ProcessRun], shortest: Duration = shortest) -> [SilentSession] {
        let asking = entries.last { chain.contains($0.run) }, known = asking.flatMap { $0.isDoubtful ? nil : $0.conversation?.id }
        let isAntigravity = asking?.agent == .antigravity
        return entries.filter { !chain.contains($0.run) && isSilent($0, shortest) }.compactMap { entry in
            var traces: [AntigravitySession.Trace]?
            if case .silent(let seen) = entry.ending { traces = seen }
            if isAntigravity, let asking { traces?.removeAll { $0.id == known && $0.changed <= asking.since } }
            guard traces?.isEmpty != true else { return nil }
            let (began, ended) = time(of: entry)
            return SilentSession(
                agent: entry.agent, run: entry.run, began: began, ended: ended, seen: entry.began,
                canGoBack: known != nil && !isAntigravity, traces: traces
            )
        }
    }

    /// All the time there is, when the clock was set back meanwhile.
    private func time(of entry: Entry) -> (began: Date, ended: Date?) {
        let began = min(entry.began, entry.run.start)
        if let unsure, unsure >= began { return (.distantPast, .distantFuture) }
        return (began, entry.gone)
    }

    /// `nil` without a conversation, and for one that left and nobody can tell up to where it went: its file could not be seen right
    /// after that, or the clock was set back and the times say nothing.
    private func past(_ entry: Entry) -> PastConversation? {
        guard var past = whole(entry) else { return nil }
        guard let gone = entry.gone else { return past }
        guard entry.isInFile else {
            guard time(of: entry).ended == gone else { return nil }
            past.end = .before(gone)
            return past
        }
        guard case .file(let mark) = entry.ending else { return nil }
        past.end = .at(mark)
        return past
    }

    private func whole(_ entry: Entry) -> PastConversation? {
        entry.conversation.map {
            PastConversation(agent: entry.agent, id: $0.id, folder: $0.folder, hasStarted: $0.hasStarted, began: entry.began)
        }
    }

    /// The ones that only a Codex that was linked after them can tell of.
    func unfollowed(before chain: [ProcessRun], shortest: Duration = shortest) -> [UnfollowedCodex] {
        entries.filter { entry in
            !chain.contains(entry.run) && (entry.conversation == nil || entry.isDoubtful)
                && !(isQuiet(entry) && entry.last - entry.first < shortest)
        }.compactMap(unfollowed)
    }

    /// `nil` when there is none after it, or when the clock was set meanwhile: the time would be of something else.
    private func unfollowed(_ entry: Entry) -> UnfollowedCodex? {
        guard entry.agent == .codex, let i = entries.firstIndex(where: { $0.run == entry.run }), i + 1 < entries.count else { return nil }
        let next = entries[i + 1]
        guard abs(next.began.timeIntervalSince(entry.began) - (next.first - entry.first) / .seconds(1)) < 2 else { return nil }
        var later: [PastConversation] = []
        for one in entries[(i + 1)...].reversed() where one.agent == .codex && !one.isDoubtful {
            guard let known = one.conversation, !later.contains(where: { $0.id == known.id }) else { continue }
            later.append(PastConversation(agent: .codex, id: known.id, folder: known.folder, hasStarted: known.hasStarted, began: one.began))
        }
        guard !later.isEmpty else { return nil }
        return UnfollowedCodex(
            began: min(entry.began, entry.run.start), ended: min(entry.ended ?? next.began, next.began), mayHaveHidden: !isQuiet(entry),
            home: entry.home, later: later
        )
    }

    /// While each Codex was here, and its conversation, when that is known.
    func codexes(until now: Date) -> [(run: ProcessRun, conversation: String?, time: ClosedRange<Date>)] {
        entries.filter { $0.agent == .codex }.map { entry in
            let began = min(entry.began, entry.run.start)
            return (entry.run, entry.isDoubtful ? nil : entry.conversation?.id, began...max(began, entry.ended ?? now))
        }
    }

    private func isQuiet(_ entry: Entry) -> Bool { entry.conversation == nil && !entry.isDoubtful && !entry.isTalking }

    private func isSilent(_ entry: Entry, _ shortest: Duration) -> Bool {
        entry.agent == .antigravity && isQuiet(entry) && entry.last - entry.first >= shortest
    }
}

private extension AgentTrail.Entry {
    /// Codex answers about its conversations by itself.
    var isInFile: Bool { agent != .codex }

    /// It may be in another conversation by now.
    mutating func doubt() {
        isDoubtful = true
        endClaim(at: heard)
    }

    mutating func claim(_ id: String, from start: Date) {
        if let last = claims.last, last.id == id, last.to == .distantFuture { return }
        claims.append(ConversationClaim(id: id, from: start))
    }

    mutating func endClaim(at date: Date?) {
        guard let last = claims.indices.last, claims[last].to == .distantFuture else { return }
        claims[last].to = max(claims[last].from, date ?? claims[last].from)
    }

    /// Whoever is in front did not leave.
    mutating func isBack() {
        ended = nil
        gone = nil
        ending = nil
        wasLookedAt = false
    }
}
