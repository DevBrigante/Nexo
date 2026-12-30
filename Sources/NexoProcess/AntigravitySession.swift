import Foundation
import NexoProtocol

/// Where Antigravity keeps a conversation. Which one it is in, only its hook tells.
///
/// Nothing of the conversation is read here.
public enum AntigravitySession {
    /// When there was something in a conversation. Not which one it is: a time is no way to choose one.
    public struct Trace: Equatable, Sendable {
        let born: Date
        let changed: Date

        /// Only the last change shows. One that was already there by then may also have changed in that time, and again later.
        public func mayBelong(from start: Date, to end: Date) -> Bool { start > end || (changed >= start && born <= end) }
    }

    /// To look at all of them takes a few calls to the system for each one.
    static let maxConversations = 5000
    private static let logs = [".system_generated", "logs"], file = "transcript.jsonl"

    /// `nil` when there is none, and never when there may be one that cannot be read. The path that comes has no links.
    public static func conversation(_ id: String, home: URL) throws(SessionFailure) -> SessionFile? {
        try conversation(id, home: home, isOwn: { $0.st_uid == getuid() })
    }

    static func conversation(_ id: String, home: URL, isOwn: @escaping OwnFolder.Ownership) throws(SessionFailure) -> SessionFile? {
        // It becomes the name of a folder.
        guard let id = UUID(exactly: id) else { throw .unknownFormat }
        guard let settings = try OwnFolder.settings(".gemini", in: home, isOwn: isOwn) else { return nil }
        return try folder(["antigravity-cli", "brain", id.uuidString.lowercased()] + logs, in: settings)?.file(file)
    }

    /// Of every conversation where there is something. Throws when one of them cannot be seen, and also when Antigravity left
    /// nothing at all: then its files are in another place.
    public static func traces(home: URL, limit: Int? = nil) throws(SessionFailure) -> [Trace] {
        guard let settings = try OwnFolder.settings(".gemini", in: home), let own = try settings.folder("antigravity-cli")
        else { throw .missing }
        guard let brain = try own.folder("brain") else { return [] }
        var traces: [Trace] = []
        for name in try brain.contents(limit: limit ?? maxConversations) where !brain.hasFile(name) {
            guard let info = try folder([name] + logs, in: brain)?.status(of: file), info.st_size > 0 else { continue }
            traces.append(Trace(born: date(info.st_birthtimespec), changed: date(info.st_mtimespec)))
        }
        return traces
    }

    /// `nil` when one of them is not there.
    private static func folder(_ names: [String], in first: OwnFolder) throws(SessionFailure) -> OwnFolder? {
        var folder = first
        for name in names {
            guard let next = try folder.folder(name) else { return nil }
            folder = next
        }
        return folder
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}
