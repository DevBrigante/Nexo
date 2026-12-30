import Foundation
import NexoProtocol

/// One conversation that goes, already found in the disk.
struct ConversationSource: Equatable, Sendable {
    let agent: Agent
    let id: String
    let file: URL
    let began: Date
}

struct HandoffFile: Equatable, Sendable {
    let path: String
    let isCommitted: Bool
}

/// All that goes in the text: what was said, the branch and the names of the files that changed.
struct HandoffContents: Sendable {
    /// From the oldest to the newest.
    var sources: [ConversationSource]
    var branch: String?
    var files: [HandoffFile]
}

struct HandoffPage: Equatable, Sendable {
    var text: String
    /// Where the next page starts. `nil` in the last one.
    var next: String?
    /// Something that belongs here is in no page.
    var wasCut: Bool
}

/// The text that the person allows to go, whole and in memory. Whatever is said or changes after it was made is not in it. It
/// never goes to the disk.
struct HandoffPackage: Sendable {
    static let limit = 256 << 10

    /// In bytes of UTF-8.
    var size: Int
    /// It did not fit, and the text only has the most recent part. The person hears of it in the question.
    var leftOutBeginning: Bool
    /// The part after a cursor, with at most so many bytes. `nil` when there is no such place. Only from memory.
    var page: @Sendable (_ cursor: String?, _ limit: Int) -> HandoffPage?
}

/// Reads the conversations and writes the text. `NexoHandoff` is who does it, and the service only knows this: a conversation
/// that cannot be read is a refusal, and never a gap.
protocol HandoffWriting: Sendable {
    /// Blocks its thread, maybe for some seconds. Throws `conversationUnreadable`, with the agent it is of.
    func prepare(_ contents: HandoffContents) throws(AgentFailure) -> HandoffPackage
}
