import AppKit
import NexoCanvas
import NexoProtocol

/// What happened to the places of the terminals. Shows for a moment, and only when there is nothing wrong to tell.
enum LayoutMessage: Equatable, Sendable {
    /// `count` is of the elements that changed.
    case done(LayoutChange.Kind, count: Int = 1, areTerminals: Bool = true)
    case undone(LayoutChange.Kind)
    case redone(LayoutChange.Kind)
    /// By Esc, before the release.
    case resizeCancelled

    var text: String {
        switch self {
        case .done(.move, 1, let areTerminals): "\(areTerminals ? "Terminal" : "Item") reposicionado pelo topo."
        case .done(.move, let count, let areTerminals): "\(ElementCount.text(count, areTerminals: areTerminals)) movidos juntos."
        case .done(.resize, 1, let areTerminals): "\(areTerminals ? "Terminal" : "Item") redimensionado."
        case .done(.resize, let count, let areTerminals):
            "\(ElementCount.text(count, areTerminals: areTerminals)) redimensionados."
        case .done(.align, _, let areTerminals): "\(areTerminals ? "Terminais" : "Itens") alinhados."
        case .done(.distribute, _, let areTerminals): "\(areTerminals ? "Terminais" : "Itens") distribuídos."
        case .undone(.move): "Movimento desfeito."
        case .undone(.resize): "Tamanho desfeito."
        case .undone(.align): "Alinhamento desfeito."
        case .undone(.distribute): "Distribuição desfeita."
        case .redone(.move): "Movimento refeito."
        case .redone(.resize): "Tamanho refeito."
        case .redone(.align): "Alinhamento refeito."
        case .redone(.distribute): "Distribuição refeita."
        case .resizeCancelled: "Tamanho anterior restaurado."
        }
    }

    var action: String? {
        switch self {
        case .done, .redone: "Desfazer"
        case .undone: "Refazer"
        case .resizeCancelled: nil
        }
    }
}

/// What the canvas has to say outside the terminals.
enum CanvasNotice: Equatable, Sendable {
    case update(UpdateNotice)
    case withoutTerminals(running: Bool)
    case shellFailedToOpen
    /// The terminal is there, with its text, waiting for a shell.
    case shellFailedToReopen
    /// With the whole path, and only the name shows.
    case folderMissing(String)
    /// The branch or the folder where the drawing started was another one, or gone, before the release.
    case destinationChanged
    case noService
    case reconnecting
    case serviceStopped
    /// The person agreed to end it, or there was nothing to lose, and it did not answer.
    case otherVersion
    case layoutNotSaved
    /// Of a project that is not the one on the screen.
    case otherLayoutNotSaved(Workspace)
    case textNotSaved
    /// Of a terminal that was closed. The service goes on trying, and it leaves by itself when that works.
    case textNotRemoved
    case newerLayout
    case listNotSaved
    case newerList
    /// The folder the person chose was not opened.
    case listFull
    case alreadyOpen(String)
    case folderLocated(path: String, restored: Bool)
    case damagedLayout
    case placesLost(Int)
    case newerSession
    case unreadableSession
    case terminalsLost(Int)
    /// The branch or the folder of a worktree that is on its way out.
    case removing(String)
    /// The worktree is gone, and this branch of it stays.
    case areaRemoved(branch: String)
    /// Nobody can put it back but the person.
    case removalStopped(StrandedFolder)
    case layout(LayoutMessage)
    case merged(WorktreeCompareRequest)
    /// An agent asked for the work of others while the person was writing, or somewhere else. `project` is the name of the one
    /// where that was, when it is not on the screen.
    case handoffWaiting(HandoffQuestion, project: String?)
    case handoffRefused(HandoffRefusal)
    /// The Codex of this terminal has to be opened in another way to go on with what the other agent did.
    case codexCanContinue(TerminalID, from: Agent)
    /// Another agent asked for what was said to a Codex, and Nexo did not follow that one.
    case codexUnknown(TerminalID, to: Agent)
    /// The same, when opening it in another way would not help.
    case codexUnchecked(TerminalID, to: Agent)
    case commandCopied
    /// The person let go of a wire where it came from.
    case wireToItself
    /// The wire that is already between these two.
    case wireExists(UUID, Agent, Agent)
    case wireDoesNotAnswer(Agent)
    /// To or from a Codex that Nexo does not follow.
    case wireNotLinked
    case wireWithoutAgent
    /// To or from an agent that Nexo only recognizes.
    case wireNotForAgent(Agent)
    /// They took this one away, and these were the two. It may come back while the two of them can be connected.
    case wireApart(CanvasWire, WireRoute, canReconnect: Bool)
    /// They changed their mind before the wire came back.
    case wireStillApart
    /// The person has just connected these two.
    case wireReady(WireRoute)
    /// Too many messages went through this one without the person.
    case wirePaused(UUID, WireRoute)
    /// The service did not answer.
    case wireNotMade, wireNotRemoved, wireNotCancelled, wireNotResumed
    /// The person has just made this one. `outside` is how many were connected to it from outside, and `only` who, when it is one.
    case groupReady(UUID, String, outside: Int, only: String?)
    /// Too many messages went through this one without the person.
    case groupPaused(UUID, String)
    /// They took this terminal out. `who` is how the person tells it from the others. One that only asks was inside because it was there
    /// before, and the service does not let it in again.
    case groupLeft(GroupMember, UUID, String, who: String, canUndo: Bool)
    /// Only one terminal was left in it, and what was said is still there.
    case groupEnded(UUID, String)
    /// The same, and nothing is left of it. `withTalk` when something had been said there.
    case groupGone(String, withTalk: Bool)
    /// The service did not answer.
    case groupNotMade, groupNotChanged, groupNotEnded, groupNotResumed, groupNotErased
    case notes(NoteNotice)
    case markdown(MarkdownNotice)
    /// What the person asked of a chat, and did not happen.
    case chat(String)
    /// This opens in every new terminal, and nothing is asked.
    case opensAlways(TerminalPreset)
    /// They took that back.
    case asksWhatToOpen
    case presetNotSaved
    /// They took it back, and the disk still has it.
    case stillOpens(TerminalPreset)

    var text: String { text(nameLetters: .max) }

    /// With no more than this many letters of the name of the project, which may be long and has words after it.
    func text(nameLetters: Int) -> String {
        func short(_ name: String) -> String { truncateMiddle(CleanName.clean(name), to: nameLetters) }
        func branch(_ name: String) -> String { truncateMiddle(WorktreePresentation.cleanBranch(name), to: nameLetters) }
        return switch self {
        case .update(let notice): notice.text
        case .withoutTerminals(true): "Os programas continuam rodando, sem os terminais."
        case .withoutTerminals(false): "O projeto abriu sem os terminais. Nada foi apagado."
        case .shellFailedToOpen, .shellFailedToReopen: "O Mac não conseguiu abrir o shell configurado."
        case .destinationChanged: "A pasta de destino mudou. Desenhe a área novamente."
        case .noService: "Não foi possível iniciar o serviço do Nexo."
        case .folderMissing(let folder):
            "A pasta \(ProgramList.short(ProgramList.name(ofFolder: folder, home: ""))) não foi encontrada."
        case .reconnecting: "Reconectando…"
        case .serviceStopped: "O serviço parou. Os terminais voltaram com um shell novo."
        case .otherVersion: "Os terminais abertos são de outra versão do Nexo."
        case .layoutNotSaved: "Não foi possível salvar o layout neste Mac."
        case .otherLayoutNotSaved(let project):
            "Não foi possível salvar o layout de \(short(project.name)) neste Mac."
        case .listNotSaved: "Não foi possível salvar a lista de projetos neste Mac."
        case .newerList: "Esta lista de projetos é de uma versão mais nova do Nexo."
        case .listFull: "A pasta não foi aberta. O limite é de mil projetos."
        case .alreadyOpen(let name): "\(short(name)) já está aberto."
        case .folderLocated(_, let restored): restored ? "Pasta localizada. Layout restaurado." : "Pasta localizada."
        case .textNotSaved: "Não foi possível salvar o texto dos terminais neste Mac."
        case .textNotRemoved: "Não foi possível apagar o texto de um terminal fechado."
        case .newerLayout: "Este layout é de uma versão mais nova do Nexo."
        case .damagedLayout: "Não foi possível recuperar o layout. Os terminais ganharam lugares novos."
        case .placesLost(1): "Não foi possível recuperar o lugar de 1 terminal."
        case .placesLost(let count): "Não foi possível recuperar o lugar de \(count) terminais."
        case .newerSession: "Os terminais anteriores são de uma versão mais nova do Nexo."
        case .unreadableSession: "Não foi possível recuperar os terminais anteriores."
        case .terminalsLost(1): "Não foi possível recuperar 1 terminal anterior."
        case .terminalsLost(let count): "Não foi possível recuperar \(count) terminais anteriores."
        case .removing(let name): "Removendo \(truncateMiddle(WorktreePresentation.cleanBranch(name), to: nameLetters))…"
        case .areaRemoved(let branch):
            "Área removida. A branch \(truncateMiddle(WorktreePresentation.cleanBranch(branch), to: nameLetters)) foi mantida."
        case .removalStopped(let stranded):
            "A remoção de \(short(ProgramList.name(ofFolder: stranded.folder, home: ""))) parou no meio\(stranded.state.text)"
        case .layout(let message): message.text
        case .merged(let request):
            "\(branch(request.sourceBranch)) integrada em \(branch(request.targetBranch))."
        case .handoffWaiting(let question, let project?):
            "O \(question.to.displayName) pediu um trabalho em \(short(project))."
        case .handoffWaiting(let question, nil):
            "O \(question.to.displayName) pediu o trabalho \(Agent.list(question.from, "do"))."
        case .handoffRefused(let refusal): refusal.text
        case .codexCanContinue(_, let agent): "O Codex pode continuar o trabalho do \(agent.displayName)."
        case .codexUnknown: "A conversa do Codex não foi reconhecida. Nada foi enviado."
        case .codexUnchecked: "Esta versão do Codex ainda não foi conferida. Nada foi enviado."
        case .commandCopied: "Copiado."
        case .wireToItself: "Escolha outro terminal para conectar."
        case .wireExists(_, let source, let target) where source == target:
            "Os dois \(source.displayName) já estão conectados."
        case .wireExists(_, let source, let target): "\(source.displayName) e \(target.displayName) já estão conectados."
        case .wireDoesNotAnswer(let agent): "O \(agent.displayName) não recebe perguntas pelo cabo."
        case .wireNotLinked: "Este Codex não está ligado ao Nexo. O cabo não foi criado."
        case .wireWithoutAgent: "O cabo só liga terminais com um agente aberto."
        case .wireNotForAgent(let agent): "O \(agent.displayName) ainda não pode ser ligado por cabo."
        case .wireApart(_, let route, _): route.apart
        case .wireStillApart: "Os terminais continuam independentes."
        case .wireNotMade: "Não foi possível conectar os terminais. Tente de novo."
        case .wireNotRemoved: "Não foi possível desconectar os terminais. Tente de novo."
        case .wireNotCancelled: "Não foi possível cancelar a pergunta. Tente de novo."
        case .wireReady(let route): route.ready
        case .wirePaused(_, let route): route.paused
        case .wireNotResumed: "Não foi possível tirar o cabo da pausa. Tente de novo."
        case .groupReady(_, let name, _, let only?): "Grupo \(short(name)) criado. \(only) ficou ligado de fora."
        case .groupReady(_, let name, 0, nil): "Grupo \(short(name)) criado."
        case .groupReady(_, let name, 1, nil): "Grupo \(short(name)) criado. O outro ficou ligado de fora."
        case .groupReady(_, let name, let count, nil): "Grupo \(short(name)) criado. Os outros \(count) ficaram ligados de fora."
        case .groupPaused(_, let name): "\(WireText.maxRow) mensagens sem você. \(short(name)) está em pausa."
        case .groupLeft(_, _, let name, let who, _): "\(who) saiu de \(short(name))."
        case .groupEnded(_, let name): "\(short(name)) foi desfeito. A conversa ainda está guardada."
        case .groupGone(let name, withTalk: false): "O grupo \(short(name)) foi desfeito."
        case .groupGone(let name, withTalk: true): "O grupo \(short(name)) foi desfeito e a conversa, apagada."
        case .groupNotMade: "Não foi possível agrupar os terminais. Tente de novo."
        case .groupNotChanged: "Não foi possível mudar o grupo. Tente de novo."
        case .groupNotEnded: "Não foi possível desfazer o grupo. Tente de novo."
        case .groupNotResumed: "Não foi possível tirar o grupo da pausa. Tente de novo."
        case .groupNotErased: "Não foi possível apagar a conversa. Tente de novo."
        case .notes(let notice): notice.text(short: short)
        case .markdown(let notice): notice.text(short: short)
        case .chat(let problem): problem
        case .opensAlways(.shell): "Os novos terminais abrem só com o shell."
        case .opensAlways(let preset): "Os novos terminais abrem com \(preset.title)."
        case .asksWhatToOpen: "O Nexo volta a perguntar o que abrir."
        case .presetNotSaved: "Não foi possível guardar essa escolha neste Mac."
        case .stillOpens(.shell): "Não foi possível mudar isso. Os terminais ainda abrem só com o shell."
        case .stillOpens(let preset): "Não foi possível mudar isso. Os terminais ainda abrem com \(preset.title)."
        }
    }

    /// For VoiceOver, and in the help tag.
    var wholeText: String { if case .handoffRefused(let refusal) = self { refusal.wholeText } else { text } }

    /// About the terminals on the screen, and nothing to tell in another project.
    var isAboutWire: Bool {
        switch self {
        case .wireToItself, .wireExists, .wireDoesNotAnswer, .wireNotLinked, .wireWithoutAgent, .wireNotForAgent, .wireApart,
             .wireStillApart, .wireNotMade, .wireNotRemoved, .wireNotCancelled, .wireReady, .wirePaused, .wireNotResumed: true
        default: false
        }
    }

    /// The same, about a group.
    var isAboutGroup: Bool {
        switch self {
        case .groupReady, .groupPaused, .groupLeft, .groupEnded, .groupGone, .groupNotMade, .groupNotChanged, .groupNotEnded,
             .groupNotResumed, .groupNotErased: true
        default: false
        }
    }

    /// Gone for good when another one takes its place: the wire or the group on the canvas goes on saying it.
    var givesWay: Bool {
        switch self {
        case .wirePaused, .groupPaused: true
        default: false
        }
    }

    /// Of what the person did with a wire or a group before what they do now.
    var isPassing: Bool {
        if case .groupEnded = self { return false }
        return (isAboutWire || isAboutGroup) && !givesWay
    }

    /// How something that takes a while ended, and not what the person has just done.
    var isResult: Bool {
        switch self {
        case .areaRemoved, .merged: true
        default: false
        }
    }

    enum Tone { case error, warning, neutral, success }

    var tone: Tone {
        switch self {
        case .notes(let notice): notice.tone
        case .markdown(let notice): notice.tone
        case .update(.none), .update(.done): .success
        case .update(.offline), .update(.problem): .error
        case .update: .neutral
        case .folderMissing, .destinationChanged, .removalStopped, .withoutTerminals, .handoffRefused, .codexUnknown,
             .codexUnchecked, .wirePaused, .groupPaused, .chat: .warning
        case .reconnecting, .layout, .alreadyOpen, .removing, .handoffWaiting, .codexCanContinue, .commandCopied,
             .wireToItself, .wireExists, .wireDoesNotAnswer, .wireNotLinked, .wireWithoutAgent, .wireNotForAgent, .wireApart, .wireStillApart,
             .wireReady, .groupReady, .groupLeft, .groupEnded, .groupGone, .opensAlways, .asksWhatToOpen: .neutral
        case .folderLocated, .areaRemoved, .merged: .success
        case .shellFailedToOpen, .shellFailedToReopen, .noService, .serviceStopped, .otherVersion, .layoutNotSaved,
             .otherLayoutNotSaved, .listNotSaved, .newerList, .listFull, .textNotSaved, .textNotRemoved, .newerLayout,
             .damagedLayout, .placesLost, .newerSession, .unreadableSession, .terminalsLost, .wireNotMade, .wireNotRemoved,
             .wireNotCancelled, .wireNotResumed, .groupNotMade, .groupNotChanged, .groupNotEnded, .groupNotResumed,
             .groupNotErased, .presetNotSaved, .stillOpens: .error
        }
    }

    /// Beside the text, so that the color is not the only sign. `nil` when there is nothing to tell apart.
    var icon: Icon? {
        switch tone {
        case .error: .failed
        case .warning: .alert
        case .success: .done
        case .neutral: nil
        }
    }

    /// The person has only this one to bring back what they took off the canvas.
    var isOffer: Bool {
        switch self {
        case .notes(.removed), .notes(.removedMany): true
        case .markdown(let notice): notice.isOffer
        default: false
        }
    }

    /// `nil` when there is nothing to do but wait: the notice leaves by itself.
    var action: String? {
        switch self {
        case .update(let notice): notice.action
        case .notes(let notice): notice.action
        case .markdown(let notice): notice.action
        case .noService, .otherVersion, .layoutNotSaved, .otherLayoutNotSaved, .listNotSaved, .shellFailedToReopen, .withoutTerminals,
             .stillOpens:
            "Tentar de novo"
        case .folderMissing: "Localizar"
        case .reconnecting, .textNotSaved, .removing, .codexUnchecked, .commandCopied, .wireDoesNotAnswer,
             .wireWithoutAgent, .wireNotForAgent, .wireNotMade, .wireNotRemoved, .wireNotCancelled, .wireReady, .wireNotResumed,
             .groupGone, .groupNotMade, .groupNotChanged, .groupNotEnded, .groupNotResumed, .groupNotErased, .asksWhatToOpen,
             .presetNotSaved, .chat: nil
        // This one says what to do, and stays until the person has read it.
        case .handoffRefused(let refusal): refusal.reason == .toResume ? "Entendi" : nil
        case .handoffWaiting: "Revisar…"
        case .codexCanContinue, .codexUnknown, .wireNotLinked: "Ver como…"
        case .wireExists, .groupEnded: "Ver conversa"
        case .wireApart(_, _, let canReconnect): canReconnect ? "Conectar novamente" : nil
        case .wirePaused, .groupPaused: "Continuar"
        case .groupReady, .opensAlways: "Desfazer"
        case .groupLeft(_, _, _, _, let canUndo): canUndo ? "Desfazer" : nil
        case .shellFailedToOpen, .destinationChanged, .serviceStopped, .textNotRemoved, .newerLayout, .newerList,
             .listFull, .damagedLayout, .placesLost, .newerSession, .unreadableSession, .terminalsLost, .wireToItself,
             .wireStillApart: "Voltar"
        case .alreadyOpen: "Ver projetos"
        case .folderLocated: "Ver pasta"
        case .areaRemoved: "Ver branches"
        case .removalStopped(let stranded): stranded.state == .waiting ? "Ver pasta" : "Dispensar"
        case .merged: "Comparar"
        case .layout(let message): message.action
        }
    }
}

extension StrandedFolder {
    enum State {
        /// Beside where it was, whole.
        case waiting
        /// Back in its place, and Git has something else by its name.
        case notOfGit
        case lost
        /// macOS was taking it there, and did not get to say so.
        case maybeInTrash

        fileprivate var text: String {
            switch self {
            case .waiting: ". A pasta está inteira."
            case .notOfGit: ". O Git não reconhece a pasta."
            case .lost: ", e a pasta não foi localizada."
            case .maybeInTrash: ". A pasta pode estar na Lixeira."
            }
        }
    }

    var state: State {
        guard let place else { return mayBeInTrash ? .maybeInTrash : .lost }
        return place == folder ? .notOfGit : .waiting
    }
}

/// The notices of all the projects, one at a time on the canvas.
@MainActor
final class NoticeBoard {
    /// The person clicked the action of this one.
    var onAction: ((CanvasNotice) -> Void)?
    /// This notice is now visible on the canvas.
    var onShow: ((CanvasNotice) -> Void)?
    /// The one that leaves by itself did, or something took it away.
    var onTemporaryGone: ((CanvasNotice) -> Void)?
    private let canvasView: CanvasView
    private let environment: () -> WindowEnvironment
    /// What needs the person. `LayoutMessage` is apart, because it never covers one of these, nor comes back after one.
    private var notices: [CanvasNotice] = []
    /// A notice covered from the start gets its first announcement when it actually appears.
    private var waitingToAnnounce: [CanvasNotice] = []
    private var batchDepth = 0
    private var needsShow = false
    /// These leave by themselves. Only one at a time.
    private(set) var temporary: CanvasNotice?
    private var temporaryEnd: Task<Void, Never>?
    /// The result that was on the canvas when the person did something with a notice of its own. See `showInterrupted`.
    private(set) var interrupted: CanvasNotice?
    /// How many times the person could take a note back. What they ask for keeps the number, and its answer comes with it.
    private(set) var offers = 0
    /// What came while they could. One at a time, after that.
    private(set) var waiting: [CanvasNotice] = []
    private var message: LayoutMessage?
    /// The terminals `message` offers to undo or redo.
    private var messageElements: Set<UUID> = []
    private var messageEnd: Task<Void, Never>?

    init(canvasView: CanvasView, environment: @escaping () -> WindowEnvironment) {
        self.canvasView = canvasView
        self.environment = environment
    }

    func has(_ notice: CanvasNotice) -> Bool { notices.contains(notice) }
    /// Those that leave by themselves, also the ones that did not show yet.
    var passing: [CanvasNotice] { (temporary.map { [$0] } ?? []) + waiting }

    /// Holds screen updates and deferred announcements until a project switch finishes updating its notices.
    func batch(_ work: () -> Void) {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0, needsShow {
                needsShow = false
                show()
            }
        }
        work()
    }

    /// Of the one that is waiting for the person to say where the folder is.
    var missingFolder: String? {
        notices.lazy.compactMap { if case .folderMissing(let folder) = $0 { folder } else { nil } }.first
    }

    /// A program ending updates this notice in place, underneath any newer problem.
    func showRecovery(running: Bool?) {
        let next = running.map { CanvasNotice.withoutTerminals(running: $0) }
        if let index = notices.firstIndex(where: { if case .withoutTerminals = $0 { true } else { false } }) {
            guard notices[index] != next else { return }
            if let next { notices[index] = next } else { notices.remove(at: index) }
            show()
            if let next, notices.last == next { announce(next) }
        } else if let next {
            notify(next)
        }
    }

    /// The same notice, about what changed around it, in its place in the stack. Nobody hears of it again.
    func update(_ notice: CanvasNotice, to next: CanvasNotice) {
        guard notice != next else { return }
        if let index = waiting.firstIndex(of: notice) { waiting[index] = next }
        guard let index = notices.firstIndex(of: notice) else { return }
        notices[index] = next
        if temporary == notice { temporary = next }
        if let waiting = waitingToAnnounce.firstIndex(of: notice) { waitingToAnnounce[waiting] = next }
        show()
    }

    /// Keep progress in its place in the stack. A new byte count must not cover an action or interrupt VoiceOver.
    func showUpdate(_ next: UpdateNotice?) {
        if let index = notices.firstIndex(where: { if case .update(let item) = $0 { item.action != nil } else { false } }),
           case .update(let previous) = notices[index] {
            guard previous != next else { return }
            if let next, previous.isProgress, next.isProgress {
                notices[index] = .update(next)
                if previous.text != next.text { show() }
                if case .downloading = previous, case .checking = next { environment().announce(next.text) }
                return
            }
            notices.remove(at: index)
            waitingToAnnounce.removeAll { $0 == .update(previous) }
            if next == nil { show() }
        }
        if let next { notify(.update(next)) }
    }

    private var hasProgress: Bool {
        notices.contains { if case .update(let item) = $0 { item.isProgress } else { false } }
    }

    /// The one with which the person can take a note back now. For a note without a file there is no other way.
    private var offer: CanvasNotice? { temporary.flatMap { $0.isOffer && has($0) ? $0 : nil } }

    /// The most recent notice shows. The others come back when it leaves. While the person can take a note back, only the
    /// answer to what they did after that shows before it ends. See `notifyInTurn` for `asked`.
    func notify(_ notice: CanvasNotice, asked: Int? = nil) {
        let wasShown = notices.last == notice
        dropMessage()
        notices.removeAll { $0 == notice || $0.givesWay }
        // The update remains available from the menu while the project or service still needs attention.
        if case .update(.available) = notice, let index = notices.firstIndex(where: {
            switch $0 {
            case .withoutTerminals, .noService: true
            default: false
            }
        }) {
            notices.insert(notice, at: index)
            if !waitingToAnnounce.contains(notice) { waitingToAnnounce.append(notice) }
            return show()
        }
        if asked != offers, let offer, offer != notice, let index = notices.firstIndex(of: offer) {
            notices.insert(notice, at: index)
            if !waitingToAnnounce.contains(notice) { waitingToAnnounce.append(notice) }
            return show()
        }
        notices.append(notice)
        show()
        guard !wasShown else { return }
        if hasProgress, notice.action == nil {
            if !waitingToAnnounce.contains(notice) { waitingToAnnounce.append(notice) }
        } else {
            announce(notice)
        }
    }

    /// Comes back when `other` leaves, unless something else took its place by then. The person had already heard of it.
    func put(_ notice: CanvasNotice, under other: CanvasNotice) {
        // One that waits has its place over the offer.
        guard !has(notice), let over = waiting.contains(other) ? offer : other,
              let index = notices.firstIndex(of: over) else { return }
        notices.insert(notice, at: index)
        show()
    }

    private func announce(_ notice: CanvasNotice) {
        if notice.tone == .error {
            environment().announceError(notice.wholeText)
        } else {
            environment().announce(notice.wholeText)
        }
    }

    /// It leaves by itself after a while, or when another of these comes. A result that leaves for what the person has just done
    /// comes back later.
    func notifyForAMoment(_ notice: CanvasNotice) {
        let result = temporary.flatMap { $0.isResult && !notice.isResult ? $0 : nil } ?? interrupted
        dismissTemporary()
        interrupted = result == notice ? nil : result
        waiting.removeAll { $0 == notice }
        if notice.isOffer { offers += 1 }
        temporary = notice
        notify(notice)
    }

    /// The same, for what came by itself, or is the answer to what the person did when `offers` was `asked`. If they removed a
    /// note after that, it waits until they can no longer take it back.
    func notifyInTurn(_ notice: CanvasNotice, asked: Int?) {
        guard offer != nil, asked != offers else { return notifyForAMoment(notice) }
        if !waiting.contains(notice) { waiting.append(notice) }
    }

    /// In its own turn: what took the other away may have something to say first.
    private func showWaiting() {
        guard !waiting.isEmpty else { return }
        Task { [weak self] in
            guard let self, temporary == nil, !waiting.isEmpty else { return }
            let next = waiting.removeFirst(), paused = notices.filter(\.givesWay)
            notifyForAMoment(next)
            for notice in paused { put(notice, under: next) }
        }
    }

    private func startTimer() {
        let environment = environment()
        let duration = temporary?.isOffer == true ? environment.removedNoteDuration : environment.noticeDuration
        temporaryEnd = Task { [weak self, clock = environment.noticeClock] in
            try? await clock.sleep(for: duration)
            if !Task.isCancelled { self?.dismissTemporary() }
        }
    }

    func dismiss(_ notice: CanvasNotice) { dismiss { $0 == notice } }

    func dismiss(where isIncluded: (CanvasNotice) -> Bool) {
        notices.removeAll(where: isIncluded)
        waitingToAnnounce.removeAll(where: isIncluded)
        waiting.removeAll(where: isIncluded)
        if let interrupted, isIncluded(interrupted) { self.interrupted = nil }
        show()
        guard let temporary, !has(temporary) else { return }
        self.temporary = nil
        temporaryEnd?.cancel()
        temporaryEnd = nil
        onTemporaryGone?(temporary)
        showWaiting()
    }

    func dismissTemporary() {
        if let temporary { dismiss(temporary) }
    }

    /// Another project comes to the screen, and these are about what was there. The result of looking for updates is not.
    func leaveProject() {
        waiting.removeAll { if case .update = $0 { false } else { true } }
        dismissTemporary()
    }

    /// What was said of a wire or a group has nothing to add to what the person does now. What went wrong, and they have not
    /// seen, still waits.
    func dismissPassing() {
        let unseen = waiting.filter { $0.tone == .error || $0.tone == .warning }
        dismiss { $0.isPassing && !unseen.contains($0) }
    }

    /// With its action, and all of its time. The canvas knows when. False when there is none.
    func showInterrupted() -> Bool {
        guard let interrupted else { return false }
        notifyForAMoment(interrupted)
        return true
    }

    // MARK: Message about the layout

    /// With a notice on the canvas, only VoiceOver tells.
    func tell(_ replacement: LayoutMessage, about elements: Set<UUID> = []) {
        dropMessage()
        environment().announce(replacement.text)
        guard notices.isEmpty else { return }
        message = replacement
        messageElements = elements
        show()
        messageEnd = Task { [weak self, duration = environment().noticeDuration, clock = environment().noticeClock] in
            try? await clock.sleep(for: duration)
            if !Task.isCancelled { self?.dropMessage() }
        }
    }

    func dropMessage() {
        messageEnd?.cancel()
        messageEnd = nil
        messageElements = []
        guard message != nil else { return }
        message = nil
        show()
    }

    /// Without this element, what it offers would be about something else.
    func dropMessage(about element: UUID) {
        if messageElements.contains(element) { dropMessage() }
    }

    private func show() {
        if batchDepth > 0 {
            needsShow = true
            return
        }
        let progress = hasProgress
        let current = progress ? notices.last(where: { $0.action != nil }) : notices.last ?? message.map(CanvasNotice.layout)
        if let temporary, has(temporary) {
            if temporary.action == nil, current != temporary, progress || waitingToAnnounce.contains(temporary) {
                temporaryEnd?.cancel()
                temporaryEnd = nil
            } else if temporaryEnd == nil {
                startTimer()
            }
        }
        canvasView.show(notice: current) { [weak self] in
            if let current { self?.onAction?(current) }
        }
        if let current { onShow?(current) }
        if let current, let index = waitingToAnnounce.firstIndex(of: current) {
            waitingToAnnounce.remove(at: index)
            announce(current)
        }
    }
}

final class NoticeView: NSView {
    private(set) var notice: CanvasNotice
    let text: TextLabel
    let button: ActionButton?
    private var tokens: Tokens
    private let face: SurfaceView
    private lazy var icon = FaceView { [unowned self] in drawIcon() }
    private var isArriving = false

    init(_ notice: CanvasNotice, theme: Theme, onAction: @escaping () -> Void) {
        self.notice = notice
        tokens = .of(theme)
        text = TextLabel(notice.text, font: Fonts.control, color: tokens.text.ns)
        text.accessibleText = notice.wholeText
        button = notice.action.map { ActionButton($0, style: .notice, theme: theme) }
        face = SurfaceView(.menu, theme: theme)
        super.init(frame: .zero)
        if notice.wholeText != notice.text { toolTip = notice.wholeText }
        for view in [face, icon, text] { addSubview(view) }
        if let button {
            button.onClick = onAction
            addSubview(button)
        }
    }

    /// Preserve the button and its mouse tracking through progress events.
    func updateProgress(_ next: CanvasNotice?) -> Bool {
        guard case .update(let previous) = notice, previous.isProgress,
              case .update(let progress) = next, progress.isProgress else { return false }
        notice = .update(progress)
        text.text = progress.text
        text.accessibleText = progress.text
        needsLayout = true
        return true
    }

    private func drawIcon() {
        notice.icon?.draw(in: CGRect(origin: .zero, size: CGSize(width: Metrics.Notice.icon, height: Metrics.Notice.icon)), color: tint.ns)
    }

    /// Of the icon.
    var tint: ColorValue {
        switch notice.tone {
        case .error: tokens.error
        case .warning: tokens.warning
        case .neutral: tokens.text
        case .success: tokens.success
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        text.color = tokens.text.ns
        face.theme = theme
        icon.needsDisplay = true
        button?.apply(theme)
    }

    private var textX: CGFloat {
        typealias A = Metrics.Notice
        return A.padding + (notice.icon == nil ? 0 : A.icon + A.iconGap)
    }

    /// From the end of the text to the right edge.
    private var afterText: CGFloat {
        typealias A = Metrics.Notice
        return button.map { A.actionGap + $0.label.naturalWidth + Metrics.Button.smallPadding * 2 + A.actionEnd } ?? A.padding
    }

    func place(in area: CGRect, bottomInset: CGFloat = Metrics.Notice.bottomInset) {
        typealias A = Metrics.Notice
        text.text = notice.text
        let limit = min(A.maxWidth, area.width - A.margin * 2)
        func wanted() -> CGFloat { textX + text.naturalWidth + afterText }
        // In a narrow window smaller letters come before a text without its end.
        for font in [Fonts.control, Fonts.notice, Fonts.tip] {
            text.font = font
            if wanted() <= limit { break }
        }
        let width = min(wanted(), limit)
        frame = CGRect(
            x: (area.midX - width / 2).rounded(), y: area.maxY - bottomInset - A.height,
            width: width, height: A.height
        )
        needsLayout = true
    }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isArriving = window != nil
    }

    /// Once, with its layer alone: nothing is drawn again.
    private func arrive() {
        guard isArriving, !bounds.isEmpty else { return }
        isArriving = false
        let isStill = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func animate(_ path: String, from start: CGFloat) {
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = start
            animation.duration = isStill ? Metrics.Motion.reduced : Metrics.Motion.notice
            layer?.add(animation, forKey: path)
        }
        animate("opacity", from: 0)
        if !isStill { animate("transform.translation.y", from: Metrics.Notice.rise) }
    }

    override func layout() {
        super.layout()
        arrive()
        typealias A = Metrics.Notice
        face.frame = bounds
        icon.frame = CGRect(x: A.padding, y: (bounds.height - A.icon) / 2, width: A.icon, height: A.icon)
        if let button {
            // The button takes the full height and the space beside it, to be easy to hit.
            let shown = button.label.naturalWidth + Metrics.Button.smallPadding * 2
            let width = A.actionGap + shown + A.actionEnd, above = (bounds.height - Metrics.Button.smallHeight) / 2
            button.frame = CGRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
            button.margins = NSEdgeInsets(top: above, left: A.actionGap, bottom: above, right: A.actionEnd)
        }
        text.place(x: textX, midY: bounds.midY, width: max(0, bounds.width - textX - afterText))
        // The name gives way, and not the words after it.
        text.text = notice.text
        var letters = text.text.count
        while text.naturalWidth > text.frame.width + Metrics.Text.slack, letters > 1 {
            letters -= 1
            text.text = notice.text(nameLetters: letters)
        }
    }
}
