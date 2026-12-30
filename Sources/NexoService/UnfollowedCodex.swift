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

struct FollowedWork: Equatable, Sendable {
    /// The ones that each passage had.
    var conversations: [Set<String>] = []
    /// Nobody can tell of one of them: no Codex after it is known to keep its conversations in the same folder.
    var isMissing = false
    /// Nexo did not see any of these, and only the ones that had nothing are known as a whole. The person hears of it.
    var mayMiss: Bool { isMissing || conversations.contains { !$0.isEmpty } }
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
    func follow(_ passages: [UnfollowedCodex], until deadline: Deadline, stop: Stop) throws(AgentFailure) -> FollowedWork {
        let asking = Asking(servers: self, deadline: deadline, stop: stop)
        defer { asking.end() }
        var found = FollowedWork()
        for passage in passages {
            let own: Set<String>?
            do throws(CodexConnection.Failure) { own = try asking.conversations(of: passage) } catch {
                throw AgentFailure(error == .late ? .notGathered : .conversationUnreadable, agent: .codex)
            }
            if own?.isEmpty != false, !passage.hasKnownHome {
                found.isMissing = true
                found.conversations.append([])
                continue
            }
            guard let own else { throw AgentFailure(.conversationUnknown, agent: .codex) }
            found.conversations.append(own)
        }
        return found
    }

    /// One server for each folder of Codex, for all that is asked.
    private final class Asking {
        private let servers: CodexServers
        private let deadline: Deadline
        private let stop: Stop
        private var open: [String: (connection: CodexConnection, reader: ProcessRun?)] = [:]

        init(servers: CodexServers, deadline: Deadline, stop: Stop) {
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
                    guard !past.hasStarted, error == .refused(.notWritten) || error == .refused(.missing) else { throw error }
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
                    guard try connection.hasWork(in: other.id, time) == false else { return nil }
                }
            }
            return own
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
    /// All the seconds that it touches, and none that began after it.
    fileprivate var time: ClosedRange<Int64> { began.second...max(began, ended).second }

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
