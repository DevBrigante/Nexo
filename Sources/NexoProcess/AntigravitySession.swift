import Foundation
import NexoProtocol

/// Where Antigravity keeps a conversation. Which one it is in, only its hook tells.
///
/// Nothing of the conversation is read here.
public enum AntigravitySession {
    /// `nil` when there is none, and never when there may be one that cannot be read. The path that comes has no links.
    public static func conversation(_ id: String, home: URL) throws(SessionFailure) -> URL? {
        // It becomes the name of a folder.
        guard UUID(exactly: id) != nil else { throw .unknownFormat }
        guard var folder = try OwnFolder.settings(".gemini", in: home) else { return nil }
        for name in ["antigravity-cli", "brain", id, ".system_generated", "logs"] {
            guard let next = try folder.folder(name) else { return nil }
            folder = next
        }
        return try folder.file("transcript.jsonl")
    }
}
