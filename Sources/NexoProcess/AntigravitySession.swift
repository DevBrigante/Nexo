import Foundation
import NexoProtocol

/// Where Antigravity keeps a conversation. Which one it is in, only its hook tells.
///
/// Nothing of the conversation is read here.
public enum AntigravitySession {
    /// When there was something in a conversation. A time is no way to choose one: `id` is only to leave out the ones that are known
    /// to be of someone else.
    public struct Trace: Equatable, Sendable {
        public let id: String
        let born: Date
        public let changed: Date

        /// Only the last change shows. One that was already there by then may also have changed in that time, and again later.
        public func mayBelong(from start: Date, to end: Date) -> Bool { start > end || (changed >= start && born <= end) }
    }

    /// To look at all of them takes a few calls to the system for each one.
    static let maxConversations = 5000
    /// Of a file that Antigravity keeps for itself, in bytes.
    private static let maxSettings = 1 << 20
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

    /// Of every conversation where there is something. Throws when one of them cannot be seen, when `isOver` before the end, and also
    /// when Antigravity left nothing at all: then its files are in another place.
    public static func traces(
        home: URL, limit: Int? = nil, isOver: () -> Bool = { false }
    ) throws(SessionFailure) -> [Trace] {
        guard let settings = try OwnFolder.settings(".gemini", in: home), let own = try settings.folder("antigravity-cli")
        else { throw .missing }
        guard let brain = try own.folder("brain") else { return [] }
        var traces: [Trace] = []
        for name in try brain.folders(limit: limit ?? maxConversations, isOver: isOver) {
            guard !isOver() else { throw .unreadable }
            guard let info = try folder([name] + logs, in: brain)?.status(of: file), info.st_size > 0 else { continue }
            traces.append(Trace(id: name.lowercased(), born: Date(info.st_birthtimespec), changed: Date(info.st_mtimespec)))
        }
        return traces
    }

    /// Whether one that opens now runs the hook of this plugin, and so tells its conversation. False also when that cannot be seen.
    public static func hasHook(of plugin: String, home: URL) -> Bool {
        func object(_ name: String, in folder: OwnFolder) throws -> [String: Any]? {
            guard try folder.status(of: name) != nil else { return nil }
            let data = try folder.contents(of: name, limit: maxSettings)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw SessionFailure.unknownFormat }
            return object
        }
        do {
            guard let config = try OwnFolder.settings(".gemini", in: home)?.folder("config"),
                  let installed = try folder(["plugins", plugin], in: config), try object("hooks.json", in: installed)?[plugin] != nil,
                  let imports = try object("import_manifest.json", in: config)?["imports"] as? [[String: Any]],
                  imports.contains(where: { $0["name"] as? String == plugin }) else { return false }
            // The person may have turned it off there.
            let choices = try object("config.json", in: config), entry = (choices?["plugins"] as? [String: Any])?[plugin] as? [String: Any]
            return (choices?["disabledPlugins"] as? [String])?.contains(plugin) != true
                && entry?["enabled"] as? Bool != false && entry?["disabled"] as? Bool != true
        } catch {
            return false
        }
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
}
