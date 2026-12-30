import Foundation
import NexoProcess
import NexoProtocol

/// One conversation that goes, already found.
struct ConversationSource: Sendable {
    enum Content: Sendable {
        /// Looked for again as it is opened.
        case file(SessionFile)
        /// Of an agent that has no file to read, and answers about itself. Each part comes as the agent gives it, from the most
        /// recent, and the cursor comes in the one before. Blocks its thread, and has to end by the deadline and as soon as the
        /// stop is asked for: an agent that does not answer would keep the place of others. Then it throws `CancellationError`.
        case parts(@Sendable (_ cursor: String?, GitCommand.Deadline, GitCommand.Stop) throws -> Data)
    }

    let agent: Agent
    let id: String
    let content: Content
    var began: Date
    /// A turn ended in it, and then nothing to read is a failure.
    var hasSpeech = false
}

struct HandoffFile: Equatable, Sendable {
    let path: String
    let isCommitted: Bool
}

/// What Git tells of the folder of a terminal. Outside a repository there is nothing to tell.
struct FolderChanges: Equatable, Sendable {
    var head: HandoffHead?
    var files: [HandoffFile] = []
    /// False when there are more files than these.
    var isWhole = true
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
    /// It did not fit, and the text only has the most recent part. The person hears of it in the question.
    var leftOutBeginning: Bool
    /// What the text says of it, which the question repeats.
    var head: HandoffHead?
    /// The sources where nothing was said, by their place. They are not in the text.
    var emptySources: Set<Int> = []
    /// The text says it, and the question too.
    var otherCodex: OtherCodex?
    /// The part after a cursor, with at most so many bytes. `nil` when there is no such place. Only from memory, and all of them
    /// together have at most 256 KiB of what was said.
    var page: @Sendable (_ cursor: String?, _ limit: Int) -> HandoffPage?
}

/// Reads the conversations and writes the text. `NexoHandoff` is who does it, and the service only knows this: a conversation
/// that cannot be read is a refusal, and never a gap.
protocol HandoffWriting: Sendable {
    /// All that goes in the text: what was said, from the oldest to the newest, where the folder is and the names of the
    /// files that changed. Blocks its thread, maybe for some seconds. No other part of a conversation is asked for past the
    /// deadline, or after the stop, which is `notGathered`. Throws `conversationUnreadable`, with the agent it is of.
    func prepare(
        sources: [ConversationSource], head: HandoffHead?, files: [HandoffFile], other: OtherCodex?,
        until deadline: GitCommand.Deadline, stop: GitCommand.Stop
    ) throws(AgentFailure) -> HandoffPackage
}
