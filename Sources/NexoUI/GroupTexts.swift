import Foundation
import NexoCanvas
import NexoProtocol

/// A terminal in a panel of a group.
struct GroupRow: Equatable, Identifiable {
    let id: UUID
    /// `nil` with only the shell.
    let agent: Agent?
    /// The agent, or the shell.
    let name: String
    /// The branch or, outside Git, the folder. The two of them when another row would be the same.
    var place: String
    let isOutside: Bool
    /// In the place of the button that takes it out.
    var side: String?
    var note: String?
    /// There is an agent in it that the person has not allowed.
    var needsConfirmation = false
    /// The others may ask it.
    var isAsked = false

    /// For VoiceOver.
    var spokenName: String { "\(name), de \(place)" }
}

extension GroupRow {
    /// What the service, or only the canvas, says of a terminal.
    struct Source {
        let terminal: UUID
        let agent: Agent?
        let role: WireRole
        let shell, folder: String
        let branch: String?
        let isOutside: Bool
        /// `nil` while the group is not active, and then no row has a button of its own.
        let isAllowed: Bool?
    }

    static func all(_ sources: [Source], home: String) -> [GroupRow] {
        func name(_ source: Source) -> String { source.agent?.displayName ?? CleanName.clean(source.shell) }
        func branch(_ source: Source) -> String { CleanName.clean(source.branch ?? "") }
        return sources.map { source in
            let folder = ProgramList.name(ofFolder: source.folder, home: home), branch = branch(source)
            let hasTwin = sources.contains {
                $0.terminal != source.terminal && name($0) == name(source) && Self.sameBranch($0, source)
            }
            var row = GroupRow(
                id: source.terminal, agent: source.agent, name: name(source),
                place: branch.isEmpty ? folder : hasTwin ? "\(branch) (\(folder))" : branch, isOutside: source.isOutside
            )
            row.isAsked = source.role == .asksAndAnswers
            row.explain(source)
            return row
        }
    }

    private static func sameBranch(_ a: Source, _ b: Source) -> Bool {
        CleanName.clean(a.branch ?? "") == CleanName.clean(b.branch ?? "")
    }

    private mutating func explain(_ source: Source) {
        if isOutside { side = source.role == .asksAndAnswers ? "Ligado de fora" : source.role == .onlyAsks ? "Só pergunta" : nil }
        switch source.role {
        case .noAgent:
            note = agent == nil ? "Sem agente. Quando um abrir, confirme aqui." : "O \(name) ainda não participa de grupos."
        case .notLinked: note = "Não está ligado ao Nexo. Abra de novo e confirme aqui."
        case .onlyAsks, .asksAndAnswers:
            if source.isAllowed == false {
                note = "Ainda não participa do grupo."
                needsConfirmation = true
            } else if source.role == .onlyAsks {
                note = isOutside ? "Está ligado de fora." : "Só pergunta por enquanto. O \(name) não recebe."
            }
        }
    }
}

/// What the person can do in a panel of a group.
enum GroupAction: Hashable {
    case name
    case create
    /// In the group, or only connected from outside.
    case join(isOutside: Bool)
    case remove(UUID)
    /// The agent that is in this terminal now.
    case confirm(UUID)
    /// A group that is not active.
    case confirmAll
    case dissolve
    case showConversation
    /// Back from the conversation.
    case showTerminals
    case cancel(UUID)
    /// After a pause.
    case goOn
    /// The terminal that is connected from outside.
    case disconnect
    /// The conversation of a group that ended.
    case erase
    case close
}

struct GroupButton: Equatable {
    /// How wide it is, by what it is for: the points change with the height of the window.
    enum Size { case cancel, primary, alone, join, narrow, paused, beside }

    let title: String
    let action: GroupAction
    var size: Size
    var isPrimary = false
}

/// What the panel of a group shows.
enum GroupPage: Equatable {
    case new(GroupDraft)
    case join(GroupJoin)
    case members(GroupMembers)
    case conversation(GroupConversation)

    var title: String {
        switch self {
        case .new: "Agrupar terminais"
        case .join(let join): "Ligar a \(join.group)"
        case .members(let members): members.group
        case .conversation(let conversation):
            switch conversation.kind {
            case .outside: "Conversa"
            case .cutOff: "Ligar a \(conversation.group)"
            case .active, .ended: "Conversa de \(conversation.group)"
            }
        }
    }

    /// For VoiceOver, when it comes.
    var spokenText: String {
        let rest: [String?] = switch self {
        case .new(let draft): [draft.obstacle, draft.error]
        case .join(let join): [join.obstacle, join.error]
        case .members(let members): [members.access == .active ? nil : members.status, members.error]
        case .conversation(let conversation): [conversation.isPaused ? GroupText.paused : conversation.interruption]
        }
        return ([title] + rest.compactMap(\.self)).joined(separator: ". ")
    }
}

/// Before there is a group. To make it is to allow it.
struct GroupDraft: Equatable {
    var name: String
    /// Of a field that was left empty.
    let suggestedName: String
    var inside: [GroupRow], outside: [GroupRow]
    /// Why they cannot be put together.
    var obstacle: String?
    /// Waiting for the service.
    var isSending = false
    /// How the last try ended.
    var error: String?

    var canCreate: Bool { !isSending && obstacle == nil }

    /// The name that the group gets.
    var chosenName: String {
        let clean = CleanName.withoutControls(name).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? suggestedName : String(clean.prefix(CanvasGroup.longestName))
    }

    /// Who asks whom.
    var introduction: String { GroupText.introduction(inside: inside, outside: outside) }
}

/// The person pulled a wire from a terminal to the node of a group.
struct GroupJoin: Equatable {
    let group: String
    var row: GroupRow
    var way: Way
    /// Why it can only be connected from outside.
    var obstacle: String?
    var isSending = false
    var error: String?

    enum Way: Equatable {
        /// It gets questions, and the person says which of the two it is.
        case either
        /// It only asks, and there is a single way.
        case onlyAsks
    }
}

struct GroupMembers: Equatable {
    enum Access: Equatable {
        case active, paused
        /// The service does not know this group. Nothing goes by until the person allows it again.
        case inactive(canConfirm: Bool)
    }

    let group: String
    var access: Access
    var inside: [GroupRow], outside: [GroupRow]
    var isSending = false
    var error: String?

    var isInactive: Bool { if case .inactive = access { true } else { false } }
    /// Somebody new may be of another company.
    var showsCompany: Bool {
        access == .inactive(canConfirm: true) || !isInactive && (inside + outside).contains(where: \.needsConfirmation)
    }

    /// Above the list, when the group carries nothing.
    var status: String? {
        switch access {
        case .active: nil
        case .paused: GroupText.paused
        case .inactive(let canConfirm): GroupText.interrupted(canConfirm: canConfirm)
        }
    }

    var count: String { GroupText.count(inside.count) }
}

struct GroupConversation: Equatable {
    enum Kind: Equatable {
        case active(isPaused: Bool)
        /// Of a terminal that is connected from outside: what it asked, and what it heard.
        case outside(name: String)
        /// The same terminal, while the group carries nothing.
        case cutOff(name: String, canConfirm: Bool)
        /// The group ended at this time.
        case ended(at: String)
    }

    let group: String
    var kind: Kind
    var messages: [GroupMessage]

    var isPaused: Bool { kind == .active(isPaused: true) }

    /// Who is connected from outside, when it is about that one.
    var outsider: String? {
        switch kind {
        case .outside(let name), .cutOff(let name, _): name
        case .active, .ended: nil
        }
    }

    /// In the place of what was said.
    var interruption: String? {
        if case .cutOff(_, let canConfirm) = kind { GroupText.interrupted(canConfirm: canConfirm) } else { nil }
    }

    var introduction: String? {
        guard case .ended(let time) = kind else { return nil }
        return "O grupo foi desfeito às \(time). A conversa fica no menu Projeto até você apagar ou o Nexo encerrar."
    }

    /// What to do for the first question.
    var hint: String {
        if case .outside(let name) = kind { "Peça ao \(name), no terminal dele, para falar com o grupo." }
        else { "Peça a um dos agentes, no terminal dele, para falar com os outros." }
    }
}

/// One of the group said this.
struct GroupMessage: Equatable, Identifiable {
    struct ID: Hashable {
        let question: UUID
        /// Of an answer, the terminal it came from.
        let answerer: UUID?
    }

    /// What came of it in one of the terminals that it was for.
    struct Note: Equatable {
        let text: String
        var tone = WireMessage.Tone.neutral
        /// Of the whole question, and so only one of its notes has it.
        var canCancel = false
    }

    let id: ID
    let sender, time, text: String
    var notes: [Note] = []

    var spokenName: String { "\(sender), \(time)" }

    /// Each answer below its question, in the order they came. With `outside`, only what this terminal asked. `goneAnyway` are the
    /// ones that went before the person could cancel them.
    static func all(
        _ questions: [GroupQuestion], group: String, outside: UUID? = nil, isOver: Bool = false, goneAnyway: Set<UUID> = []
    ) -> [GroupMessage] {
        let mine = questions.filter { outside == nil || $0.from.terminal.value == outside }
        let names = GroupNames(mine.flatMap { [$0.from] + $0.receipts.map(\.to) })
        return mine.flatMap { question in
            let asker = names.name(of: question.from), only = question.receipts.count == 1 ? question.receipts.first : nil
            let target = question.isToAll ? " para todos" : only.map { " para \(names.name(of: $0.to))" } ?? ""
            var asked = GroupMessage(
                id: ID(question: question.id, answerer: nil), sender: outside == nil ? asker + target : asker,
                time: WireText.time(question.askedAt), text: WireText.clean(question.text)
            )
            var answers: [(date: Date, message: GroupMessage)] = []
            for receipt in question.receipts {
                let answerer = names.name(of: receipt.to)
                if case .answered(let text, let date, let isLate) = receipt.state {
                    var answer = GroupMessage(
                        id: ID(question: question.id, answerer: receipt.to.terminal.value), sender: answerer,
                        time: WireText.time(date), text: WireText.clean(text)
                    )
                    if receipt.isWithheld == true {
                        answer.notes = [Note(text: "Não foi entregue ao \(asker).")]
                    } else if isLate, !isOver {
                        answer.notes = [Note(text: "Chegou depois de 30 minutos. Peça ao \(asker) para ler a resposta.")]
                    }
                    answers.append((date, answer))
                } else {
                    let hasLeft = receipt.state == .delivered && goneAnyway.contains(question.id)
                    asked.notes.append(note(
                        of: receipt, asker: asker, answerer: answerer, group: group, isAlone: only != nil, hasLeft: hasLeft
                    ))
                }
            }
            if !isOver, let first = question.receipts.filter({ !$0.state.isAnswer }).firstIndex(where: { $0.state.isWaiting }) {
                asked.notes[first].canCancel = true
            }
            return [asked] + answers.sorted { $0.date < $1.date }.map(\.message)
        }
    }

    private static func note(
        of receipt: GroupReceipt, asker: String, answerer: String, group: String, isAlone: Bool, hasLeft: Bool
    ) -> Note {
        let sentAt = receipt.deliveredAt ?? .now
        var note: Note
        if hasLeft {
            note = Note(text: "Entregue às \(WireText.time(sentAt)), antes do cancelamento.", tone: .warning)
        } else {
            let (text, tone) = WireText.outcome(
                of: receipt.state, sentAt: sentAt, asker: WireName(asker), answerer: WireName(answerer), receipt.to.agent,
                paused: group
            )
            note = Note(text: text ?? "", tone: tone)
        }
        // Of a message to all, each line says whose it is.
        if !isAlone, !note.text.contains(answerer) { note = Note(text: "\(answerer): \(note.text)", tone: note.tone) }
        return note
    }
}

private extension AgentQuestion.State {
    var isWaiting: Bool { if case .waiting = self { true } else { false } }
    var isAnswer: Bool { if case .answered = self { true } else { false } }
}

/// What each one is called in a conversation: by the agent, and by its place when two of them have the same one.
struct GroupNames {
    private var names: [GroupSpeaker: String] = [:]

    init(_ speakers: [GroupSpeaker]) {
        let all = Set(speakers)
        func branch(_ speaker: GroupSpeaker) -> String { CleanName.clean(speaker.branch ?? "") }
        for speaker in all {
            let agent = speaker.agent.displayName, folder = CleanName.clean(speaker.folder), branch = branch(speaker)
            let others = all.filter { $0.agent == speaker.agent && $0.terminal != speaker.terminal }
            let place = branch.isEmpty ? folder
                : others.contains { CleanName.clean($0.branch ?? "") == branch } ? "\(branch) (\(folder))" : branch
            names[speaker] = others.isEmpty || place.isEmpty ? agent : "\(agent) de \(place)"
        }
    }

    func name(of speaker: GroupSpeaker) -> String { names[speaker] ?? speaker.agent.displayName }
}

enum GroupText {
    static let company = "As mensagens vão para a empresa de cada agente, inclusive uma senha colada na conversa."
    static let paused = WireText.paused
    static let tooFew = "Um grupo precisa de dois agentes que recebam perguntas."
    static let howToConfirm = "Para confirmar, abra em dois terminais agentes que recebam perguntas."
    static let howToAdd = "Para incluir outro, puxe um cabo dele até o grupo."
    static let agentChanged = "Um dos agentes mudou. Confirme de novo."
    static let outside = "Fica ligado ao grupo, de fora."
    static let tooManyGroups = "O limite é de \(CanvasGroup.maxGroups) grupos por projeto. Desfaça um para criar outro."
    static let tooManyMembers = "O limite é de \(CanvasGroup.maxMembers) terminais por grupo."
    static let gone = "Este grupo não existe mais."

    static func interrupted(canConfirm: Bool) -> String { "O grupo foi interrompido.\(canConfirm ? " Confirme de novo." : "")" }

    static func count(_ terminals: Int) -> String { terminals == 1 ? "1 terminal" : "\(terminals) terminais" }

    static func refused(by name: String) -> String { "O \(name) não aceitou a conexão. Nada foi enviado." }

    static func isInOther(_ name: String, _ group: String, toJoin: Bool = false) -> String {
        "\(name) já está em \(group). Tire-o de lá \(toJoin ? "para entrar" : "antes")."
    }

    static func onlyReceivesWhileWorking(_ name: String) -> String {
        "O \(name) só recebe respostas enquanto está trabalhando. Por isso, fica ligado de fora."
    }

    /// Without the ones inside that nobody can ask yet: with only the shell, or with an agent that Nexo does not follow.
    static func introduction(inside: [GroupRow], outside: [GroupRow]) -> String {
        let agents = inside.filter(\.isAsked).map(\.name), names = unique(agents)
        var sentences: [String] = []
        if agents.count > 1 {
            let who = names.count > 1 ? list(names) : agents.count == 2 ? "Os dois \(names[0])" : "Os \(agents.count) \(names[0])"
            sentences.append("\(who) perguntam e respondem entre si.")
        }
        let askers = outside.map(\.name), kinds = unique(askers)
        if askers.count == 1 {
            sentences.append("O \(askers[0]) só pergunta.")
        } else if !askers.isEmpty {
            sentences.append("\(kinds.count > 1 ? list(kinds) : "Os \(askers.count) \(kinds[0])") só perguntam.")
        }
        return sentences.joined(separator: " ")
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }
    }

    private static func list(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " e \(names[names.count - 1])"
    }

    /// Who left or came: with the place only when another one of the group has the same agent.
    static func who(_ row: GroupRow, among others: [GroupRow]) -> String {
        others.contains { $0.id != row.id && $0.name == row.name } ? "\(row.name), de \(row.place)," : row.name
    }

    /// The same, after an article.
    static func named(_ row: GroupRow, among others: [GroupRow]) -> String {
        others.contains { $0.id != row.id && $0.name == row.name } ? "\(row.name) de \(row.place)" : row.name
    }

    /// In the question about a terminal that is about to close. `sayingItKeeps` is for right below what is lost with a wire, which could
    /// seem to be about the conversation of the group too.
    static func ends(_ group: String, sayingItKeeps: Bool = false) -> String {
        let ends = "O grupo \(truncateMiddle(CleanName.withoutControls(group), to: Metrics.GroupPanel.titleLetters)) será desfeito."
        return sayingItKeeps ? "\(ends) A conversa dele fica guardada." : ends
    }

    fileprivate static func outsideLeaves(_ outside: [GroupRow]) -> String? {
        switch outside.count {
        case 0: nil
        case 1: "O cabo do \(outside[0].name) até o grupo também sai."
        default: "Os \(outside.count) cabos de fora até o grupo também saem."
        }
    }

    fileprivate static let lost = "As mensagens na fila são canceladas, e a conversa do grupo é apagada."
}

extension DialogContent {
    private static func aboutGroup(title: String, _ text: String, _ rest: [String?], button: String) -> DialogContent {
        DialogContent(
            paragraphs: rest.compactMap { $0.map { .support($0) } }, title: title, text: text,
            buttons: [
                Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
                Button(title: button, style: .destructive, width: Metrics.WirePanel.questionWidth),
            ]
        )
    }

    private static func title(dissolving group: String) -> String {
        "Desfazer o grupo \(truncateMiddle(group, to: Metrics.GroupPanel.titleLetters))?"
    }

    /// With `isActive`, something may wait in it or have been said.
    static func dissolving(_ group: String, inside: Int, outside: [GroupRow], isActive: Bool) -> DialogContent {
        var content = aboutGroup(
            title: title(dissolving: group),
            "Os \(GroupText.count(inside)) continuam abertos, com o que estiver rodando.",
            [GroupText.outsideLeaves(outside), isActive ? GroupText.lost : nil], button: "Desfazer grupo"
        )
        content.spokenTitle = "Desfazer o grupo \(group)?"
        return content
    }

    /// Only `last` would be left without this one.
    static func dissolving(
        _ group: String, without row: GroupRow, leaving last: GroupRow, outside: [GroupRow], isActive: Bool
    ) -> DialogContent {
        let both = [row, last], open = "Os dois terminais continuam abertos."
        var content = aboutGroup(
            title: title(dissolving: group),
            "Sem o \(GroupText.named(row, among: both)), sobra só o \(GroupText.named(last, among: both)).",
            [isActive ? "\(open) \(GroupText.lost)" : open, GroupText.outsideLeaves(outside)], button: "Desfazer grupo"
        )
        content.spokenTitle = "Desfazer o grupo \(group)?"
        return content
    }

    static func erasing(conversationOf group: String) -> DialogContent {
        var content = aboutGroup(
            title: "Apagar a conversa de \(truncateMiddle(group, to: Metrics.GroupPanel.titleLetters))?",
            "Ela é apagada e não volta.", [], button: "Apagar conversa"
        )
        content.spokenTitle = "Apagar a conversa de \(group)?"
        return content
    }
}
