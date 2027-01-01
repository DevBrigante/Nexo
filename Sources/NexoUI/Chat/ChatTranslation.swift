import Foundation
import NexoProtocol

// From what the service says to what the screen shows, and back. Only functions: the same things in always give the same out.

extension ChatDTO.Provider {
    var agent: Agent {
        switch self {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

extension ChatDTO.Permission {
    init(_ choice: ChatPermissionChoice) {
        self = switch choice {
        case .ask: .ask
        case .edits: .acceptEdits
        case .full: .fullAccess
        }
    }

    var choice: ChatPermissionChoice {
        switch self {
        case .ask: .ask
        case .acceptEdits: .edits
        case .fullAccess: .full
        }
    }
}

extension ChatDTO.Reference {
    /// As the screen names it, which is never shown.
    var screenID: String { "\(project?.uuidString ?? "-")/\(id.uuidString)" }

    init?(screenID: String) {
        let parts = screenID.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { return nil }
        if parts[0] == "-" { self.init(id: id, project: nil) } else {
            guard let project = UUID(uuidString: String(parts[0])) else { return nil }
            self.init(id: id, project: project)
        }
    }
}

// MARK: The field

extension ChatAttachedFile {
    init(_ attachment: ChatDTO.Attachment) {
        let kind: Kind = switch attachment.kind {
        case .image: .image
        case .audio: .audio
        case .video: .video
        case .document: attachment.mediaType == "application/pdf" ? .pdf : .code
        case .binary: attachment.mediaType.hasPrefix("model/") ? .model : .other
        }
        self.init(id: attachment.id.uuidString, name: attachment.name, kind: kind, bytes: Int(exactly: attachment.sizeBytes))
    }
}

extension ChatMentionChip {
    init(_ mention: ChatDTO.Mention) {
        switch mention.target {
        case .chat(let chat, let title): self.init(target: .chat(chat.screenID), name: title, offset: mention.utf16Offset)
        case .path(let path, let isFolder):
            let parts = path.split(separator: "/")
            self.init(
                target: isFolder ? .folder(path) : .file(path), name: parts.last.map(String.init) ?? path,
                place: parts.dropLast().joined(separator: "/"), offset: mention.utf16Offset
            )
        }
    }

    /// `nil` for a chat that is not written as one.
    var dto: ChatDTO.Mention? {
        let target: ChatDTO.Mention.Target
        switch self.target {
        case .chat(let id):
            guard let chat = ChatDTO.Reference(screenID: id) else { return nil }
            target = .chat(chat, title: name)
        case .file(let path): target = .path(path, isFolder: false)
        case .folder(let path): target = .path(path, isFolder: true)
        }
        return ChatDTO.Mention(target: target, utf16Offset: offset)
    }
}

extension ChatComposerState {
    init(_ draft: ChatDTO.Draft?) {
        self.init(
            text: draft?.text ?? "", mentions: draft?.mentions.map(ChatMentionChip.init) ?? [],
            attachments: draft?.attachments.map(ChatAttachedFile.init) ?? []
        )
    }

    /// `files` are the ones that the service has a copy of.
    func draft(_ id: UUID, files: [ChatDTO.Attachment]) -> ChatDTO.Draft {
        let known = Dictionary(files.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        return ChatDTO.Draft(
            id: id, text: text, mentions: mentions.compactMap(\.dto), attachments: attachments.compactMap { known[$0.id] }
        )
    }

    /// Whether the person would see the same. Two accents written in two ways are two texts.
    func isSame(as other: ChatComposerState) -> Bool {
        text.utf8.elementsEqual(other.text.utf8) && attachments.map(\.id) == other.attachments.map(\.id)
            && mentions.map(\.target) == other.mentions.map(\.target) && mentions.map(\.offset) == other.mentions.map(\.offset)
    }

    /// The draft changed in the service while the person wrote here. `base` is the last one that both had. Nothing of either is
    /// lost, and what came from there goes first, as in the service.
    static func merged(base: ChatComposerState, mine: ChatComposerState, theirs: ChatComposerState) -> ChatComposerState {
        if mine.isSame(as: base) || mine.isSame(as: theirs) { return theirs }
        if theirs.isSame(as: base) || theirs.isEmpty { return mine }
        var head = theirs
        if !base.text.isEmpty, theirs.text.utf8.count > base.text.utf8.count, theirs.text.hasSuffix(base.text) {
            // What came back goes before what was there, and what was there is in `mine`, as it is now.
            let start = theirs.text.utf16.count - base.text.utf16.count
            head.text = String(theirs.text.dropLast(base.text.count))
            while head.text.hasSuffix("\n") { head.text.removeLast() }
            head.mentions = theirs.mentions.filter { $0.offset < start }
            let gone = Set(base.attachments.map(\.id)).subtracting(mine.attachments.map(\.id))
            head.attachments = theirs.attachments.filter { !gone.contains($0.id) }
        }
        guard !mine.isEmpty else { return head }
        head.takeBack(ChatPersonMessage(text: mine.text, mentions: mine.mentions, attachments: mine.attachments))
        return head
    }
}

// MARK: The conversation

/// What the words of a conversation depend on besides the chat.
struct ChatScene: Equatable, Sendable {
    var agent: Agent
    var home = ""
    /// Where the chat works, when it is known.
    var folder: String?
    /// Without a project, the folder is only of the chat.
    var hasProject = true
}

enum ChatTranslation {
    /// What is asked of the whole conversation once, and not at each entry.
    private struct Facts {
        /// The turns where the agent said or did something.
        var answered: Set<UUID> = []
        var withSubagents: Set<UUID> = []
        /// The place of the last entry of each turn.
        var last: [UUID: Int] = [:]
        var names: [UUID: String] = [:]

        init(_ replica: ChatReplica) {
            for (index, entry) in replica.main.entries.enumerated() {
                guard let turn = entry.turnID else { continue }
                last[turn] = index
                switch entry.item {
                case .message(let message): if message.role != .user { answered.insert(turn) }
                case .activity: answered.insert(turn)
                case .subagent:
                    answered.insert(turn)
                    withSubagents.insert(turn)
                case .compaction: break
                }
            }
            names = ChatTranslation.names(of: replica.subagents)
        }
    }

    /// All but what is still on its way.
    static func items(_ replica: ChatReplica, _ scene: ChatScene) -> [ChatItem] {
        let facts = Facts(replica), entries = replica.main.entries
        var items: [ChatItem] = [], settled = replica.settled[...]
        func addSettled(before sequence: UInt64) {
            while let question = settled.first, question.after < sequence {
                items.append(item(question, facts.names, scene))
                settled.removeFirst()
            }
        }
        for (index, entry) in entries.enumerated() {
            addSettled(before: entry.sequence)
            let turn = entry.turnID.flatMap { replica.turns[$0] }
            if let item = item(entry, turn, facts, replica, scene) { add(item, to: &items) }
            guard let turn, facts.last[turn.id] == index else { continue }
            // The questions of a turn come before the way it ended.
            if index == entries.count - 1 { addSettled(before: .max) }
            if let end = ending(turn, isAnswered: facts.answered.contains(turn.id), replica, scene) { items.append(end) }
        }
        addSettled(before: .max)
        return items
    }

    /// The end of the conversation, which changes at each letter.
    static func liveItems(_ replica: ChatReplica, _ scene: ChatScene, answering: [UUID: String] = [:]) -> [ChatItem] {
        let texts = replica.live.filter { $0.parentID == nil && !$0.text.isEmpty }.map { piece in
            ChatItem(id: piece.messageID.uuidString, body: .agent(piece.isCut ? "…" + piece.text : piece.text))
        }
        guard !replica.questions.isEmpty else { return texts }
        let names = names(of: replica.subagents)
        return texts + replica.questions.map { question in
            let isStopping = replica.turns[question.turnID]?.isStopping == true
            let isSent = question.answer != nil || answering[question.id] != nil
            return ChatItem(id: id(of: question), body: .request(request(
                question, names, scene, state: isStopping ? .stopping : isSent ? .sending : .waiting
            )))
        }
    }

    private static func item(
        _ entry: ChatDTO.Entry, _ turn: ChatDTO.Turn?, _ facts: Facts, _ replica: ChatReplica, _ scene: ChatScene
    ) -> ChatItem? {
        let id = entry.itemID.uuidString
        switch entry.item {
        case .message(let message):
            guard message.role == .user else { return ChatItem(id: id, body: .agent(message.text)) }
            let delivery = turn.map {
                self.delivery($0, isAnswered: facts.answered.contains($0.id), wasStopped: replica.stopped.contains($0.id), scene)
            }
            return ChatItem(id: id, body: .person(ChatPersonMessage(
                text: message.text, mentions: message.mentions.map(ChatMentionChip.init),
                attachments: message.attachments.map(ChatAttachedFile.init), delivery: delivery ?? .sent
            )))
        case .activity(let activity):
            // The subagent has a line of its own.
            if activity.kind == .subagent, facts.withSubagents.contains(activity.turnID) { return nil }
            return body(activity).map { ChatItem(id: id, body: $0) }
        case .subagent(let child):
            return ChatItem(id: id, body: .activity(ChatActivityLine(
                kind: .subagent, state: state(of: child), subject: .name(facts.names[child.id] ?? "")
            )))
        case .compaction(let compaction): return ChatItem(id: id, body: .compaction(line(compaction, replica)))
        }
    }

    /// Whether the agent got it, by what came after it.
    private static func delivery(
        _ turn: ChatDTO.Turn, isAnswered: Bool, wasStopped: Bool, _ scene: ChatScene
    ) -> ChatPersonMessage.Delivery {
        guard !isAnswered else { return .sent }
        switch turn.state {
        case .submitted: return .sending
        case .unknown: return wasStopped ? .sent : .unconfirmed
        case .failed:
            switch turn.failure {
            case .other, .processExited, .protocolViolation, nil: return .failed("O \(scene.agent.displayName) não recebeu a mensagem.")
            case .contextFull, .quota, .limit, .authentication: return .sent
            }
        case .accepted, .running, .completed, .interrupted: return .sent
        }
    }

    private static func body(_ activity: ChatDTO.Activity) -> ChatItem.Body? {
        let state: ChatActivityLine.State = switch activity.state {
        case .pending, .running: .running
        case .completed: .done
        case .failed: .failed
        case .interrupted: .stopped
        case .unknown: .unknown
        }
        let kind: ChatActivityLine.Kind
        switch activity.kind {
        case .thinking: return activity.label.flatMap { $0.isEmpty ? nil : .thinking($0) }
        case .command: kind = .command
        case .fileEdit: kind = .edit
        case .search: kind = .search
        case .tool: kind = .tool
        case .subagent: kind = .subagent
        }
        // The label is the name of the tool, which only says something when the tool is all that is known.
        let name = kind == .tool ? activity.label.flatMap { $0.isEmpty ? nil : $0 } : nil
        return .activity(ChatActivityLine(kind: kind, state: state, subject: name.map { .name($0) } ?? .count(1)))
    }

    /// What was done many times in a row is one line.
    private static func add(_ item: ChatItem, to items: inout [ChatItem]) {
        guard case .activity(let new) = item.body, new.state == .done, case .count(let more) = new.subject,
              let last = items.last, case .activity(var old) = last.body, old.state == .done, old.kind == new.kind,
              case .count(let count) = old.subject else { return items.append(item) }
        old.subject = .count(count + more)
        items[items.count - 1].body = .activity(old)
    }

    // MARK: How a turn ended

    static func id(ofEnd turn: UUID) -> String { "end-\(turn.uuidString)" }

    /// The turn of an item that `items` put at its end.
    static func turn(ofEnd item: String) -> UUID? { item.hasPrefix("end-") ? UUID(uuidString: String(item.dropFirst(4))) : nil }

    private static func ending(
        _ turn: ChatDTO.Turn, isAnswered: Bool, _ replica: ChatReplica, _ scene: ChatScene
    ) -> ChatItem? {
        func item(_ body: ChatItem.Body) -> ChatItem { ChatItem(id: id(ofEnd: turn.id), body: body) }
        func notice(_ kind: ChatNotice.Kind, _ title: String, _ detail: String, _ buttons: [ChatNotice.Button] = []) -> ChatItem {
            // Only the last one can still be answered. The others are what happened.
            item(.notice(ChatNotice(kind: kind, title: title, detail: detail, buttons: replica.turn?.id == turn.id ? buttons : [])))
        }
        let name = scene.agent.displayName
        switch turn.state {
        case .submitted, .accepted, .running, .completed: return nil
        case .interrupted: return item(.stop(.stopped(message: nil)))
        case .unknown:
            if replica.stopped.contains(turn.id) { return item(.stop(.unconfirmed)) }
            guard isAnswered else { return nil }
            return notice(.unknown, "Não deu para confirmar se a resposta terminou.", "Confira o que foi feito antes de pedir de novo.")
        case .failed:
            switch turn.failure {
            case .contextFull:
                // Until something else happens with it.
                let canCompact = replica.capabilities.compacts && replica.context.compaction?.state != .running
                    && replica.main.entries.last?.turnID == turn.id
                return notice(
                    .limit, "Este chat encheu", "A mensagem não foi enviada e continua no campo.",
                    canCompact ? [.init(id: ChatNotice.Button.compact, title: ChatContextState.compact)] : []
                )
            case .quota, .limit: return notice(.limit, "O limite do \(name) chegou ao fim", "A conversa está salva.")
            case .authentication: return notice(.failure, "O \(name) não está conectado", "Entre na conta pelo terminal. A conversa está salva.")
            case .processExited, .protocolViolation, .other, nil:
                guard isAnswered else { return nil }
                return notice(
                    .failure, "O \(name) parou no meio", "A resposta até aqui foi guardada.",
                    [.init(id: ChatNotice.Button.retry, title: ChatTexts.retry)]
                )
            }
        }
    }

    // MARK: Subagents

    /// What each one is for, as the CLI said it. One with no name has a number.
    static func names(of children: [ChatDTO.Subagent]) -> [UUID: String] {
        Dictionary(children.enumerated().map { index, child in
            let texts = [child.task, child.name].map { ChatPlainText.line($0 ?? "", limit: 120) }
            return (child.id, texts.first { !$0.isEmpty } ?? "Subagente \(index + 1)")
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func state(of child: ChatDTO.Subagent) -> ChatActivityLine.State {
        switch child.state {
        case .pending, .running, .waiting: .running
        case .idle, .completed: .done
        case .failed: .failed
        case .stopped: .stopped
        case .unknown: .unknown
        }
    }

    // MARK: Questions

    static func id(of question: ChatDTO.Question) -> String { "question-\(question.id.uuidString)" }

    private static func item(_ settled: ChatReplica.Settled, _ names: [UUID: String], _ scene: ChatScene) -> ChatItem {
        let question = settled.question
        let answer = question.answer.flatMap { id in question.options.first { $0.id == id } }
        let state: ChatQuestion.State = switch settled.outcome {
        case .confirmed:
            switch answer?.kind {
            case .allowOnce: .answered(.allowedOnce)
            case .allowAlways: .answered(.allowedScope(answer?.label ?? ""))
            case .rejectOnce, .rejectAlways: .answered(.refused)
            case .cancel: .cancelled
            // Nobody here knows what was answered.
            case nil: .unconfirmed
            }
        case .cancelled: settled.wasStopped ? .cancelled : .expired
        case .expired: settled.wasStopped ? .cancelled : .expired
        case .unconfirmed: .unconfirmed
        }
        return ChatItem(id: id(of: question), body: .request(request(question, names, scene, state: state)))
    }

    static func request(
        _ question: ChatDTO.Question, _ names: [UUID: String], _ scene: ChatScene, state: ChatQuestion.State
    ) -> ChatQuestion {
        let details = ChatQuestionDetails(question)
        let options = question.options.compactMap { option -> ChatQuestion.Option? in
            switch option.kind {
            case .rejectOnce: .init(id: option.id, kind: .refuse)
            case .allowOnce: .init(id: option.id, kind: .allowOnce)
            case .cancel: .init(id: option.id, kind: .stop)
            // How far they go is not something that Nexo can say for sure.
            case .allowAlways, .rejectAlways: nil
            }
        }
        let asker = question.subagentID.flatMap { names[$0] }
        let place = place(question.workingDirectory, scene)
        return ChatQuestion(
            id: question.id.uuidString, agent: scene.agent, asker: asker, kind: details.kind, lines: details.lines, place: place.text,
            isOutsideProject: place.isOutside, isIncomplete: question.isIncomplete, options: options, state: state
        )
    }

    private static func place(_ folder: String?, _ scene: ChatScene) -> (text: String?, isOutside: Bool) {
        guard let folder, !folder.isEmpty else { return (nil, false) }
        if let root = scene.folder {
            let isInside = folder.utf8.elementsEqual(root.utf8) || folder.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            if !isInside { return (short(folder, home: scene.home), scene.hasProject) }
        }
        return (scene.hasProject ? short(folder, home: scene.home) : "Pasta deste chat", false)
    }

    /// `~/Projetos/app-pedidos`.
    static func short(_ folder: String, home: String) -> String {
        guard !home.isEmpty, folder == home || folder.hasPrefix(home + "/") else { return folder }
        return "~" + folder.dropFirst(home.count)
    }
}

/// What a CLI wants to do, as lines. All that it sent is in them: what has no place of its own goes as it came.
struct ChatQuestionDetails: Equatable {
    var kind: ChatQuestion.Kind
    var lines: [ChatQuestion.Line] = []

    private static let unnamed = "uma ferramenta"

    init(_ question: ChatDTO.Question) {
        var fields = Self.fields(of: question.input)
        func text(_ names: String...) -> String? {
            for name in names { if let value = fields?[name] as? String, !value.isEmpty { return value } }
            return nil
        }
        let tool = question.toolName.flatMap { $0.isEmpty ? nil : $0 } ?? Self.unnamed
        let path = text("file_path", "notebook_path", "path")
        switch question.kind {
        case .command: kind = .command
        case .fileEdit: kind = .change(path.map(Self.name) ?? "arquivos")
        case .access:
            if let site = text("host", "url") { kind = .site(site) } else if path != nil { kind = .read } else { kind = .tool(tool) }
        case .tool, .elicitation: kind = .tool(tool)
        }

        var shown: [String] = []
        func add(_ text: String?) {
            guard let text, !text.isEmpty, !Self.has(text, shown) else { return }
            shown.append(text)
            lines.append(.text(text))
        }
        add(question.command)
        if question.kind == .fileEdit { add(path) }
        addChange(question.changeSummary, isPatch: question.kind == .fileEdit, &shown)
        if question.kind == .fileEdit {
            if let old = fields?["old_string"] as? String { lines.append(.removed(old)) }
            for name in ["new_string", "content"] { if let new = fields?[name] as? String { lines.append(.added(new)) } }
            for name in ["old_string", "new_string", "content"] where fields?[name] is String { fields?[name] = nil }
        }
        guard let fields else {
            add(question.input)
            return
        }
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            if let text = value as? String, Self.has(text, shown) { continue }
            lines.append(.text("\(name): \(Self.written(value))"))
        }
    }

    /// A patch shows what goes and what comes.
    private mutating func addChange(_ text: String?, isPatch: Bool, _ shown: inout [String]) {
        guard let text, !text.isEmpty, !Self.has(text, shown) else { return }
        shown.append(text)
        let parts = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard isPatch, parts.contains(where: { $0.hasPrefix("@@") || $0.hasPrefix("*** ") }) else { return lines.append(.text(text)) }
        lines += parts.map { part in
            if part.hasPrefix("+"), !part.hasPrefix("+++ ") { return .added(String(part.dropFirst())) }
            if part.hasPrefix("-"), !part.hasPrefix("--- ") { return .removed(String(part.dropFirst())) }
            return .text(part)
        }
    }

    /// By bytes: two ways to write an accent may be two files.
    private static func has(_ text: String, _ shown: [String]) -> Bool { shown.contains { $0.utf8.elementsEqual(text.utf8) } }

    private static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }

    private static func fields(of input: String?) -> [String: Any]? {
        guard let input, let object = try? JSONSerialization.jsonObject(with: Data(input.utf8)) else { return nil }
        return object as? [String: Any]
    }

    private static func written(_ value: Any) -> String {
        if let text = value as? String { return text }
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return String(describing: value) }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: Accounts, models and permissions

/// What each account can run, as far as it was read.
struct ChatOffers: Equatable, Sendable {
    enum Reading: Equatable, Sendable {
        case ready(ChatDTO.Catalog)
        case unavailable(ChatDTO.AccountProblem)
    }

    var accounts: ChatDTO.Accounts?
    var catalogs: [UUID: Reading] = [:]
    var usage: [UUID: ChatDTO.AccountUsage] = [:]

    func catalog(_ account: UUID?) -> ChatDTO.Catalog? {
        guard let account, case .ready(let catalog)? = catalogs[account] else { return nil }
        return catalog
    }

    func problem(_ account: UUID?) -> ChatDTO.AccountProblem? {
        guard let account else { return nil }
        if let accounts, let known = accounts.accounts.first(where: { $0.id == account }) {
            if !known.isEnabled { return .disabled }
        } else if accounts != nil { return .unknownAccount }
        if case .unavailable(let problem)? = catalogs[account] { return problem }
        return nil
    }
}

extension ChatTranslation {
    /// The model that the CLI starts with, when nobody chose one.
    static let defaultModel = ""

    private static let levels: [(ChatDTO.Reasoning, String)] = [(.low, "Baixo"), (.medium, "Médio"), (.high, "Alto"), (.extra, "Extra")]

    /// `providers` are the ones that the chat can still change to. `isFixed` when what was said to one account stays with it.
    static func models(
        _ offers: ChatOffers, _ selection: ChatDTO.Selection?, providers: Set<ChatDTO.Provider>, isFixed: Bool, now: Date
    ) -> ChatModelState {
        let all = offers.accounts?.accounts ?? []
        let usable = all.filter { account in
            if account.id == selection?.accountID { return true }
            return account.isEnabled && providers.contains(account.provider) && !isFixed
        }
        let accounts = usable.map { account in
            let isOnly = all.count { $0.provider == account.provider } == 1
            return ChatModelState.Account(
                id: account.id.uuidString, agent: account.provider.agent, name: isOnly ? "" : account.name,
                badge: isOnly ? "" : badge(account.name), usage: offers.usage[account.id].map { usage($0, now: now) } ?? "",
                models: offers.catalog(account.id).map(models) ?? []
            )
        }
        return ChatModelState(
            accounts: accounts, choice: selection.map { selection in
                ChatModelChoice(
                    key: ChatModelKey(account: selection.accountID.uuidString, model: selection.model ?? defaultModel),
                    reasoning: selection.reasoning?.rawValue
                )
            },
            favorites: offers.accounts?.favorites.map { ChatModelKey(account: $0.accountID.uuidString, model: $0.model) } ?? [], canAdd: false
        )
    }

    private static func models(_ catalog: ChatDTO.Catalog) -> [ChatModelState.Model] {
        // Without a list, all that there is to choose is what the CLI does by itself.
        guard let models = catalog.models, !models.isEmpty else { return [.init(id: defaultModel, name: "Modelo padrão")] }
        return models.map { model in
            .init(
                id: model.id, name: model.name,
                levels: levels.compactMap { level, name in
                    model.reasoning.contains(level) ? .init(id: level.rawValue, name: name) : nil
                },
                defaultLevel: model.reasoning.contains(.medium) ? ChatDTO.Reasoning.medium.rawValue : nil
            )
        }
    }

    /// `TR`, of `Trabalho`, and `CP`, of `Conta pessoal`.
    private static func badge(_ name: String) -> String {
        let words = ChatPlainText.line(name).split(whereSeparator: \.isWhitespace)
        let letters = words.count > 1 ? words.prefix(2).map { String($0.prefix(1)) }.joined() : String(words.first?.prefix(2) ?? "")
        return letters.uppercased()
    }

    /// Of the shortest window: `5 h: 38% usado · 2 h 10`.
    static func usage(_ usage: ChatDTO.AccountUsage, now: Date) -> String {
        guard usage.freshness == .current || usage.freshness == .stale,
              let window = usage.windows.filter({ $0.minutes ?? 0 > 0 }).min(by: { $0.minutes ?? 0 < $1.minutes ?? 0 }),
              let minutes = window.minutes, window.usedPercent.isFinite else { return "" }
        let percent = Int(min(100, max(0, window.usedPercent)).rounded())
        let text = "\(minutes >= 1440 ? ChatTexts.count(minutes / 1440, "dia", "dias") : ChatTexts.duration(minutes * 60)): \(percent)% usado"
        guard let reset = window.resetsAt, reset > now else { return text }
        return "\(text) · \(ChatTexts.duration(ChatTexts.seconds(from: now, to: reset)))"
    }

    static func selection(_ choice: ChatModelChoice, after old: ChatDTO.Selection?) -> ChatDTO.Selection? {
        guard let account = UUID(uuidString: choice.key.account) else { return nil }
        return ChatDTO.Selection(
            accountID: account, model: choice.key.model == defaultModel ? nil : choice.key.model,
            reasoning: choice.reasoning.flatMap(ChatDTO.Reasoning.init),
            // Another account starts by asking.
            permission: old?.accountID == account ? old?.permission ?? .ask : .ask
        )
    }

    /// `requested` is what was asked for, and has no answer yet.
    static func permission(
        _ replica: ChatReplica, _ offers: ChatOffers, requested: ChatPermissionChoice?, failure: String?
    ) -> ChatPermissionState {
        let selection = replica.selection
        let proven = offers.catalog(selection.desired?.accountID)?.permissions ?? replica.capabilities.permissions
        let mode = selection.confirmedPermission?.choice ?? .ask
        let wanted = requested ?? (selection.status == .rejected ? nil : selection.desired?.permission.choice)
        var obstacles: [ChatPermissionChoice: ChatPermissionState.Obstacle] = [:]
        for choice in [ChatPermissionChoice.edits, .full] where !proven.contains(ChatDTO.Permission(choice)) { obstacles[choice] = .unproven }
        return ChatPermissionState(
            mode: mode, requested: wanted == mode ? nil : wanted, obstacles: obstacles, failure: failure, hasSettings: false
        )
    }

    /// Only with a measure that makes sense. `isAsked` while the service has not said anything about a request.
    static func context(_ replica: ChatReplica, _ scene: ChatScene, isAsked: Bool) -> ChatContextState? {
        guard let usage = replica.context.usage, usage.total > 0, usage.used >= 0 else { return nil }
        return ChatContextState(
            agent: scene.agent, used: min(usage.used, usage.total), total: usage.total, threshold: usage.threshold,
            compactsByItself: replica.context.autoCompact != false, canCompact: replica.capabilities.compacts,
            isCompacting: isAsked || replica.context.compaction?.state == .running, isBusy: replica.activeTurn != nil
        )
    }

    // MARK: Compaction

    /// Of the one that is going on, or that did not work. One that worked is in the conversation.
    static let compactionID = "compaction"

    static func compaction(_ replica: ChatReplica) -> ChatItem? {
        guard let compaction = replica.context.compaction, compaction.state != .completed else { return nil }
        // After another turn it is no longer what happened last.
        if compaction.state != .running, let turn = replica.turn, turn.id != compaction.turnID, turn.startedAt > compaction.at { return nil }
        return ChatItem(id: compactionID, body: .compaction(line(compaction, replica)))
    }

    private static func line(_ compaction: ChatDTO.Compaction, _ replica: ChatReplica) -> ChatCompactionLine {
        switch compaction.state {
        case .running: .running
        case .completed: .done(before: compaction.before, after: compaction.after)
        case .failed: .failed(canRetry: replica.capabilities.compacts && replica.activeTurn == nil)
        case .unknown: .unconfirmed
        }
    }

    /// The message that waits for it, which the agent did not get yet.
    static func waiting(_ replica: ChatReplica) -> ChatItem? {
        guard let waiting = replica.context.waiting?.message else { return nil }
        let text = ChatComposerState(waiting)
        return ChatItem(id: waiting.id.uuidString, body: .person(ChatPersonMessage(
            text: text.text, mentions: text.mentions, attachments: text.attachments, delivery: .sending
        )))
    }

    static func work(_ replica: ChatReplica, isStopping: Bool) -> ChatWork {
        if let turn = replica.activeTurn { return turn.isStopping || isStopping ? .stopping : .working(since: turn.startedAt) }
        guard replica.summary.isActive else { return .idle }
        let children = replica.subagents.filter(\.isWorking)
        let names = names(of: replica.subagents)
        return children.isEmpty ? .idle : .subagents(children.map { child in
            .init(id: child.id.uuidString, kind: .subagent, name: names[child.id] ?? "", since: child.startedAt)
        })
    }
}

// MARK: Why something did not happen

extension ChatTexts {
    /// What stops every message until somebody does something. Nothing for what may have been only a bad moment.
    static func problem(_ problem: ChatDTO.AccountProblem?, _ agent: Agent) -> String? {
        let name = agent.displayName
        return switch problem {
        case nil, .unknown, .failed: nil
        case .unknownAccount: "Esta conta saiu do Nexo. Escolha outra para enviar."
        case .disabled: "Esta conta está desligada no Nexo. Escolha outra para enviar."
        case .unsupportedProfile, .invalidProfile: "O Nexo não consegue usar esta conta. Escolha outra para enviar."
        case .notInstalled: "O \(name) não está instalado neste Mac."
        case .incompatibleVersion: "O Chat ainda não funciona com esta versão do \(name)."
        case .signedOut: "Entre no \(name) pelo terminal para enviar."
        case .policyBlocked: "A política da organização bloqueou o \(name)."
        }
    }

    static func refusal(_ refusal: ChatDTO.Refusal, _ agent: Agent) -> String {
        let name = agent.displayName
        return switch refusal {
        case .unknownChat: "Este chat não existe mais."
        case .damaged, .unreadable: "O Nexo não conseguiu ler este chat."
        case .newerVersion: "Este chat é de uma versão mais nova do Nexo."
        case .placeUnavailable: "A pasta deste chat não está disponível."
        case .accountRequired: "Escolha um modelo para enviar."
        case .accountUnavailable: "Esta conta não está disponível. Escolha outra."
        case .providerUnavailable: "O \(name) não está disponível neste Mac."
        case .unsupported: "O \(name) ainda não faz isso no Chat."
        case .busy: "O chat ainda está terminando o pedido anterior."
        case .turnActive: "Espere a resposta terminar."
        case .stopUnconfirmed: "Não deu para confirmar se o agente parou."
        case .outdated, .conflict, .confirmationRequired, .alreadySent, .unknownTurn, .unknownQuestion: "O chat mudou. Confira e tente de novo."
        case .mentionUnavailable: "Uma das menções não existe mais. Tire a menção para enviar."
        case .attachmentUnsupported: "O \(name) ainda não recebe esse tipo de anexo no Chat."
        case .fileUnavailable: "O Nexo não conseguiu ler o arquivo."
        case .fileTooLarge: "O arquivo é grande demais."
        case .noRoom: "Não há espaço para mais anexos."
        case .tooLarge: "A mensagem é grande demais."
        case .limitExceeded: "O chat chegou ao limite do que o Nexo guarda."
        case .storageFailed: "O Nexo não conseguiu salvar. Libere espaço no Mac."
        case .nothingToResume: "O \(name) ainda não tem esta conversa."
        case .connectionFailed: "O \(name) não respondeu."
        case .serverUnavailable: "Um servidor MCP deste chat não pode ser usado como está."
        case .serviceUnavailable: "O serviço do Nexo está encerrando."
        case .invalid: "O Nexo não conseguiu fazer isso."
        }
    }
}
