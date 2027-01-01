import Foundation
import NexoProtocol

/// All that the screen of a chat shows. Whoever owns the chat makes it, and the screen only draws it and asks for things
/// with `ChatScreenAction`. Nothing here knows about a CLI, a file or the service.
struct ChatViewState: Equatable, Sendable {
    var agent: Agent
    /// While nothing was written, below "Por onde começamos?": the project and the branch.
    var place = ""
    var items: [ChatItem] = []
    var work = ChatWork.idle
    var models = ChatModelState()
    var permission = ChatPermissionState()
    var composer = ChatComposerState()
    /// Another number when the chat, and not the person, puts something else in the field: a draft that was kept, a message
    /// that came back, or nothing after one was sent. With the same number the screen keeps what is being written, and takes
    /// from `composer` only the attachments and what is wrong with a mention.
    var composerVersion = 0
    /// What the search of the open `@` found.
    var mentionResults: ChatMentionResults?
    var context: ChatContextState?
    /// A message waits for the context to be compacted, and another one cannot go before it.
    var hasWaiting = false
    /// There is more of the conversation before the first item.
    var hasOlder = false
    /// Why nothing can be sent now, whatever is in the field, as when the agent is not connected.
    var unavailable: String?

    /// What stops a message from being sent. `isMenuOpen` is of any list or menu of the screen.
    func sendBlock(isMenuOpen: Bool = false) -> ChatSendBlock? {
        if work.holdsSending { return .answering }
        if isMenuOpen { return .menuOpen }
        if hasWaiting { return .compacting }
        if let unavailable { return .unavailable(unavailable) }
        return composer.block
    }

    /// What Esc does in the field, with nothing open over it. `written` is what is there now, which may be newer than `composer`.
    func escapeStops(_ written: ChatComposerState) -> Bool { written.isEmpty && work.canStop }

    var hasOpenRequest: Bool {
        items.contains { if case .request(let request) = $0.body { request.isOpen } else { false } }
    }

    /// A message goes back to the field only with the agent stopped.
    func canEdit(_ message: ChatPersonMessage) -> Bool { message.canGoBack && work == .idle }
}

/// What the person asks for. The screen changes nothing on its own: it waits for the next state.
enum ChatScreenAction: Equatable, Sendable {
    /// The field is empty again when the next state has another version. A second one with the same version is the same
    /// message, and has to be dropped.
    case send(ChatComposerState, version: Int)
    /// Of the draft. For it to be kept.
    case draftChanged(ChatComposerState)
    case stop
    /// The question about it was not asked yet.
    case editFrom(item: String)
    /// What did not work, in this item: a notice, an activity, or a stop that nobody confirmed.
    case retry(item: String)
    /// One of the buttons of a notice.
    case notice(item: String, button: String)
    case answer(request: String, option: String)
    case openMention(ChatMentionChip.Target)
    case openAttachment(item: String, attachment: String)
    case openWaiting(String)
    case findMentions(ChatMentionQuery)
    case endMentionSearch
    /// The person wants to choose files. The screen that has the window opens the panel.
    case chooseAttachments
    case removeAttachment(String)
    /// The text of the clipboard was too long, or something else did not fit.
    case refused(ChatRefusal)
    case choose(ChatModelChoice)
    case setFavorite(ChatModelKey, Bool)
    case addAccount
    case setPermission(ChatPermissionChoice)
    case openPermissionSettings
    /// The start of what is here is close to showing.
    case loadOlder
    case compact
    /// The message that waits goes back to the field.
    case cancelWaiting
}

enum ChatRefusal: Equatable, Sendable {
    case textTooLong, tooManyMentions
}

/// A piece of the conversation, in the order in which it is read.
struct ChatItem: Equatable, Identifiable, Sendable {
    enum Body: Equatable, Sendable {
        case person(ChatPersonMessage)
        case agent(String)
        case thinking(String)
        case activity(ChatActivityLine)
        case change(ChatFileChange)
        case request(ChatQuestion)
        case notice(ChatNotice)
        case stop(ChatStop)
        case compaction(ChatCompactionLine)
    }

    let id: String
    var body: Body
}

struct ChatPersonMessage: Equatable, Sendable {
    enum Delivery: Equatable, Sendable {
        case sent, sending
        /// Nobody knows whether the agent got it. It is never sent again by itself.
        case unconfirmed
        case failed(String)
    }

    var text: String
    var mentions: [ChatMentionChip] = []
    var attachments: [ChatAttachedFile] = []
    var delivery = Delivery.sent
    /// The conversation can go back to before it. Only where that was proved for this agent.
    var canGoBack = false
}

/// How an answer that the person stopped ended.
enum ChatStop: Equatable, Sendable {
    /// `message` is the one that may go back to the field.
    case stopped(message: String?)
    case unconfirmed
    case goingBack
    case didNotGoBack
}

struct ChatFileChange: Equatable, Sendable {
    /// Inside the project.
    var path: String
    var added: Int?
    var removed: Int?

    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// A line about something that the agent does.
struct ChatActivityLine: Equatable, Sendable {
    enum Kind: Equatable, Sendable, CaseIterable { case command, read, search, edit, tool, message, chat, subagent }
    enum State: Equatable, Sendable, CaseIterable { case running, done, failed, stopped, unknown }

    enum Subject: Equatable, Sendable {
        case name(String)
        case count(Int)
    }

    var kind: Kind
    var state: State
    var subject: Subject?
    /// Read and then looked for this, in one line.
    var search: String?
    /// To whom a message went.
    var target: String?
    var seconds: Int?
    var canRetry = false
}

struct ChatNotice: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case limit, failure, offline, unknown }

    struct Button: Equatable, Sendable {
        /// Of one that does it again.
        static let retry = "retry"
        static let compact = "compact"

        let id: String
        var title: String
    }

    var kind: Kind
    var title: String
    var detail = ""
    /// The last one is the one that goes on.
    var buttons: [Button] = []
}

/// What goes on above the field.
enum ChatWork: Equatable, Sendable {
    struct Waiting: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable { case chat, command, subagent }
        let id: String
        var kind: Kind
        var name: String
        var since: Date?
    }

    case idle
    case working(since: Date, waitsFor: [Waiting] = [])
    /// The person asked it to stop, and the agent did not confirm yet.
    case stopping
    /// The answer ended, and these go on. A message can be sent.
    case subagents([Waiting])

    var holdsSending: Bool {
        switch self {
        case .working, .stopping: true
        case .idle, .subagents: false
        }
    }

    var canStop: Bool { if case .working = self { true } else { false } }

    var waiting: [Waiting] {
        switch self {
        case .working(_, let waiting), .subagents(let waiting): waiting
        case .idle, .stopping: []
        }
    }
}
