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
    /// The conversations that were known of a Codex after it in this terminal, from the newest. Also the one of who asks.
    var later: [PastConversation]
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
    /// conversation of that folder had any work meanwhile. Throws when that cannot be told: a gap is never silent.
    func conversations(
        of passages: [UnfollowedCodex], until deadline: Deadline, stop: Stop
    ) throws(AgentFailure) -> [Set<String>] {
        let asking = Asking(servers: self, deadline: deadline, stop: stop)
        defer { asking.end() }
        var found: [Set<String>] = []
        for passage in passages {
            let own: Set<String>?
            do throws(CodexConnection.Failure) { own = try asking.conversations(of: passage) } catch {
                throw AgentFailure(error == .late ? .notGathered : .conversationUnreadable, agent: .codex)
            }
            guard let own else { throw AgentFailure(.conversationUnknown, agent: .codex) }
            found.append(own)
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
            // The server only tells the seconds.
            let from = Int64(passage.began.timeIntervalSince1970.rounded(.down))
            let time = from...max(from, Int64(passage.ended.timeIntervalSince1970.rounded(.up)))
            var own: Set<String> = [], isSure = !passage.mayHaveHidden, folders: [String: CodexConnection] = [:]
            for past in passage.later {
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
                    // Nothing of it was written yet.
                    guard case .refused = error else { throw error }
                }
            }
            if !own.isEmpty { return own }
            guard isSure, !folders.isEmpty else { return nil }
            let known = Set(passage.later.map(\.id))
            for connection in folders.values {
                let others = try connection.changed(since: time.lowerBound)
                for other in others where other.began <= time.upperBound && !known.contains(other.id) {
                    do throws(CodexConnection.Failure) {
                        // Someone worked there meanwhile, here or in another terminal. Without the time, that is not known either.
                        guard try connection.hasWork(in: other.id, time) == false else { return nil }
                    } catch {
                        guard case .refused = error else { throw error }
                        return nil
                    }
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
