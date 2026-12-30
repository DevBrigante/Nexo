import Foundation
import NexoProcess
import NexoProtocol

/// A Codex that was here and whose conversation nobody followed. The person may go back to it later with `nexo codex resume`, and
/// then the server of that one tells when something was asked in each conversation, which is what says whose this time was.
struct UnfollowedCodex: Equatable, Sendable {
    let began: Date
    /// When it was not in front anymore, at the latest.
    let ended: Date
    /// It may have been in one that is written nowhere, and then finding none proves nothing.
    let mayHaveHidden: Bool
    /// Where it kept its conversations. `nil` when the system did not tell.
    var home: String?
    /// The conversations that were known of a Codex after it in this terminal, from the newest. Also the one of who asks.
    var later: [PastConversation]
}

/// All that is asked of the servers at once.
struct UnfollowedWork: Sendable {
    var passages: [UnfollowedCodex]
    /// Of the terminal.
    var folder: String
    /// The conversations of Codex that go anyway.
    var going: Set<String> = []
    /// The ones that are known of other terminals, and while each one was there.
    var elsewhere: [String: [ClosedRange<Date>]] = [:]
}

struct FollowedWork: Equatable, Sendable {
    /// The ones that each passage had.
    var conversations: [Set<String>]
    /// One that stays, and may have been of one of them too.
    var other: OtherCodex?
    /// Nobody can tell of one of them: no Codex after it is known to keep its conversations in the same folder.
    var isMissing = false
}

extension [PastConversation] {
    /// `found` has the conversations that each of `passages` had. The work in one began with the first Codex that was in it.
    func joining(_ passages: [UnfollowedCodex], _ found: [Set<String>]) -> [PastConversation] {
        map { past in
            let own = zip(passages, found).filter { $1.contains(past.id) }.map(\.0.began)
            guard past.agent == .codex, let first = own.min() else { return past }
            var past = past
            past.began = Swift.min(past.began, first)
            past.hasStarted = true
            return past
        }
    }
}

extension CodexServers {
    /// The conversations that each one was in, by the time of what was asked in them. An empty one was open for nothing: no
    /// conversation of that folder of Codex had any work meanwhile. Throws when that cannot be told: a gap is never silent. One of
    /// another folder, or of nobody knows which, holds nothing back, and the person hears that something may be missing.
    func follow(_ work: UnfollowedWork, until deadline: Deadline, stop: Stop) throws(AgentFailure) -> FollowedWork {
        let asking = Asking(work: work, servers: self, deadline: deadline, stop: stop)
        defer { asking.end() }
        var found: [Set<String>] = [], isMissing = false
        for passage in work.passages {
            let own: Set<String>?
            do throws(CodexConnection.Failure) { own = try asking.conversations(of: passage) } catch {
                throw AgentFailure(error == .late ? .notGathered : .conversationUnreadable, agent: .codex)
            }
            if own?.isEmpty != false, !passage.hasKnownHome {
                isMissing = true
                found.append([])
                continue
            }
            guard let own else { throw AgentFailure(.conversationUnknown, agent: .codex) }
            found.append(own)
        }
        // Only now: it refuses nothing, and may take all the time that is left.
        return FollowedWork(
            conversations: found, other: asking.other(than: found) ?? (isMissing ? .possible : nil), isMissing: isMissing
        )
    }

    /// One server for each folder of Codex, for all that is asked.
    private final class Asking {
        private let work: UnfollowedWork
        private let servers: CodexServers
        private let deadline: Deadline
        private let stop: Stop
        private var open: [String: (connection: CodexConnection, reader: ProcessRun?)] = [:]

        init(work: UnfollowedWork, servers: CodexServers, deadline: Deadline, stop: Stop) {
            self.work = work
            self.servers = servers
            self.deadline = deadline
            self.stop = stop
        }

        func end() {
            for reader in open.values.compactMap(\.reader) { CodexServers.end(reader) }
            open = [:]
        }

        /// `nil` when nobody can tell.
        func conversations(of passage: UnfollowedCodex) throws(CodexConnection.Failure) -> Set<String>? {
            let time = passage.time
            var own: Set<String> = [], isSure = !passage.mayHaveHidden, folders: [String: CodexConnection] = [:]
            for past in passage.laterAtHome {
                guard let link = past.codex, let home = link.home else { throw .invalid }
                let connection = try connection(of: link, home)
                folders[home.folder.path] = connection
                do throws(CodexConnection.Failure) {
                    switch try connection.hasWork(in: past.id, time) {
                    case .some(true): own.insert(past.id)
                    case .some(false): break
                    case nil: isSure = false
                    }
                } catch {
                    // One where nothing was said is written nowhere, and only the server that has it open knows of it.
                    guard error == .refused(.notWritten) || error == .refused(.missing) && !past.hasStarted else { throw error }
                }
            }
            if !own.isEmpty { return own }
            guard isSure, !folders.isEmpty else { return nil }
            let known = Set(passage.later.map(\.id))
            for connection in folders.values {
                let others = try connection.changed(since: time.lowerBound)
                for other in others where other.began <= time.upperBound && !known.contains(other.id) {
                    // Someone worked there meanwhile, here or in a terminal that nobody knows. Without the time, that is not known
                    // either.
                    guard try hadWork(other.id, time, connection) == false else { return nil }
                }
            }
            return own
        }

        /// Whether another conversation of the same folder had work during the passages that are known, `found` being what each one
        /// had. The person hears of it, and so what is not known here holds nothing back.
        func other(than found: [Set<String>]) -> OtherCodex? {
            var isPossible = false
            for (passage, own) in zip(work.passages, found) where !own.isEmpty {
                let time = passage.time, going = work.going.union(passage.later.map(\.id))
                let folders = Set([work.folder] + passage.later.filter { own.contains($0.id) }.compactMap(\.folder))
                for home in Set(passage.laterAtHome.compactMap { $0.codex?.home?.folder.path }) {
                    guard let connection = open[home]?.connection else { continue }
                    do throws(CodexConnection.Failure) {
                        for other in try connection.changed(since: time.lowerBound)
                        where other.began <= time.upperBound && !going.contains(other.id) {
                            if let folder = other.folder, !folders.contains(where: { Self.isSame($0, folder) }) { continue }
                            switch try hadWork(other.id, time, connection) {
                            case .some(true):
                                guard other.folder == nil else { return .known }
                                isPossible = true
                            case .some(false): break
                            case nil: isPossible = true
                            }
                        }
                    } catch { isPossible = true }
                }
            }
            return isPossible ? .possible : nil
        }

        /// Out of the time that it is known to have been in another terminal. `nil` when nobody can tell.
        private func hadWork(
            _ id: String, _ time: ClosedRange<Int64>, _ connection: CodexConnection
        ) throws(CodexConnection.Failure) -> Bool? {
            var isSure = true
            for part in time.without((work.elsewhere[id] ?? []).map(\.inSeconds)) {
                do throws(CodexConnection.Failure) {
                    switch try connection.hasWork(in: id, part) {
                    case .some(true): return true
                    case .some(false): break
                    case nil: isSure = false
                    }
                } catch {
                    guard error == .refused(.notWritten) else { throw error }
                }
            }
            return isSure ? false : nil
        }

        /// The same folder has more than one name, as with a link or in other letters.
        private static func isSame(_ one: String, _ other: String) -> Bool {
            guard one != other else { return true }
            var a = stat(), b = stat()
            return stat(one, &a) == 0 && stat(other, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
        }

        private func connection(of link: CodexLink, _ home: CodexHome) throws(CodexConnection.Failure) -> CodexConnection {
            if let known = open[home.folder.path] { return known.connection }
            if link.interface.isAlive, link.hasScreen {
                let connection = try servers.open(link, until: deadline, stop: stop).0
                open[home.folder.path] = (connection, nil)
                return connection
            }
            let (connection, reader) = try servers.openReader(link, until: deadline, stop: stop)
            open[home.folder.path] = (connection, reader)
            return connection
        }
    }
}

extension UnfollowedCodex {
    fileprivate var time: ClosedRange<Int64> { (began...max(began, ended)).inSeconds }

    /// Without the ones that are kept in another folder: what was asked there was asked of another Codex.
    fileprivate var laterAtHome: [PastConversation] {
        guard let home else { return later }
        return later.filter { past in past.codex?.home.map { $0.folder.path == home } ?? true }
    }

    fileprivate var hasKnownHome: Bool { home != nil && !laterAtHome.isEmpty }
}

extension Date {
    /// The server tells no less than that.
    var second: Int64 { Int64(timeIntervalSince1970.rounded(.down)) }
}

extension ClosedRange<Date> {
    /// All the seconds that it touches, and none that began after it.
    fileprivate var inSeconds: ClosedRange<Int64> { lowerBound.second...upperBound.second }
}

extension ClosedRange<Int64> {
    /// What is left of it, in order.
    func without(_ others: [ClosedRange<Int64>]) -> [ClosedRange<Int64>] {
        others.reduce([self]) { parts, other in
            parts.flatMap { part -> [ClosedRange<Int64>] in
                guard part.overlaps(other) else { return [part] }
                var left: [ClosedRange<Int64>] = []
                if part.lowerBound < other.lowerBound { left.append(part.lowerBound...(other.lowerBound - 1)) }
                if part.upperBound > other.upperBound { left.append((other.upperBound + 1)...part.upperBound) }
                return left
            }
        }
    }
}
