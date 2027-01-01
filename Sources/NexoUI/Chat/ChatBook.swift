import Foundation
import NexoProtocol

/// The chats of the window: the lists of them, and the one that is open. Everything that it does goes to the service, and what the
/// service says is what counts.
@MainActor
final class ChatBook {
    /// What the words of a chat depend on, which only the window knows.
    struct Place: Equatable {
        var folder: String?
        /// The project and the branch.
        var text = ""
    }

    private(set) var library = ChatLibrary() { didSet { if library != oldValue { onLibrary?() } } }
    private(set) var open: ChatController? {
        didSet {
            oldValue?.onChange = nil
            oldValue?.onScreen = nil
            onOpen?()
        }
    }
    private(set) var link = ChatLink.connecting

    var onLibrary: (() -> Void)?
    /// Another chat is open, or none.
    var onOpen: (() -> Void)?
    /// The one that is open has something else to show.
    var onChange: (() -> Void)?
    var onScreen: ((ChatScreenAction) -> Void)?
    /// Something that the person asked for did not happen.
    var onProblem: ((String) -> Void)?
    var place: (UUID?) -> Place = { _ in Place() }

    private let ask: ChatController.Ask
    private let timing: ChatController.Timing
    private let home: String
    /// The projects of the window, and the home without one at the end.
    private var homes: [UUID?] = [nil]
    /// The person uses the chats. Until then nobody asks the service about them.
    private var isInUse = false
    /// The homes whose chats came at least once.
    private var known: Set<UUID?> = []
    private var reading: [UUID?: Int] = [:]
    private var readTasks: [UUID?: Task<Void, Never>] = [:]
    private var readings = 0
    /// Of the last time that the person asked for a chat. What an older one answers opens nothing.
    private var turn = 0
    private static let pageLimit = 20

    init(home: String, timing: ChatController.Timing = .init(), ask: @escaping ChatController.Ask) {
        self.home = home
        self.timing = timing
        self.ask = ask
    }

    // MARK: The service

    func linkChanged(to link: ChatLink) {
        guard link != self.link else { return }
        self.link = link
        reading = [:]
        readTasks.values.forEach { $0.cancel() }
        readTasks.removeAll()
        open?.linkChanged(to: link)
        if link == .connected, isInUse { refresh() }
    }

    func receive(_ update: ChatDTO.Update) {
        if case .summary(let summary) = update.change, homes.contains(summary.chat.project) { library.know(summary) }
        open?.receive(update)
    }

    /// The projects of the window are others.
    func projectsChanged(to projects: [UUID]) {
        let new: [UUID?] = projects + [nil]
        guard new != homes else { return placesChanged() }
        let added = new.filter { !homes.contains($0) }
        homes = new
        library.keep(new)
        known.formIntersection(new)
        if let open, !new.contains(open.chat.project) {
            self.open = nil
            Task { await put(away: open) }
        }
        if isInUse { added.forEach { read($0) } }
        placesChanged()
    }

    /// A folder, a name or a branch is another one.
    func placesChanged() {
        guard let open else { return }
        let place = place(open.chat.project)
        open.scene = scene(open.summary)
        open.place = place.text
    }

    /// The service only tells by itself about the chat that is open. Of the others it is asked.
    func refresh() { homes.forEach { read($0) } }

    /// From now on the lists follow the service.
    func use() {
        guard !isInUse else { return }
        isInUse = true
        refresh()
    }

    @discardableResult
    private func read(_ project: UUID?) -> Task<Void, Never>? {
        guard link == .connected else { return nil }
        if let task = readTasks[project] { return task }
        readings += 1
        let number = readings, old = library
        reading[project] = number
        let task = Task { [weak self, ask] in
            defer {
                if let self, self.reading[project] == number {
                    self.reading[project] = nil
                    self.readTasks[project] = nil
                }
            }
            var chats: [ChatDTO.Summary] = [], after: UUID?, lost = 0
            for page in 0..<Self.pageLimit {
                guard case .list(let list)? = try? await ask(.list(project: project, after: after)) else {
                    return
                }
                chats += list.chats
                if page == 0 { lost = list.damaged + list.unreadable + list.newer }
                after = list.next
                if after == nil { break }
            }
            guard let self, reading[project] == number else { return }
            guard homes.contains(project) else { return }
            known.insert(project)
            library.take(chats, of: project, since: old, lost: lost)
        }
        readTasks[project] = task
        return task
    }

    // MARK: Opening

    private func scene(_ summary: ChatDTO.Summary) -> ChatScene {
        ChatScene(agent: summary.provider.agent, home: home, folder: place(summary.chat.project).folder, hasProject: summary.chat.project != nil)
    }

    func show(_ id: UUID) {
        turn += 1
        guard id != open?.chat.id, let summary = library[id] else { return }
        present(summary)
    }

    @discardableResult
    private func present(_ summary: ChatDTO.Summary) -> ChatController {
        let old = open, chat = ChatController(summary, scene: scene(summary), timing: timing, ask: ask)
        chat.place = place(summary.chat.project).text
        chat.canChangeAgent = summary.isUntold
        chat.onChange = { [weak self, weak chat] in
            guard let self, let chat, open === chat else { return }
            if chat.canChangeAgent, !chat.isNew { chat.canChangeAgent = false }
            onChange?()
        }
        chat.onSummary = { [weak self] in self?.library.know($0) }
        chat.onScreen = { [weak self] in self?.onScreen?($0) }
        chat.onGone = { [weak self, weak chat] in
            guard let self, let chat else { return }
            library.remove(chat.chat.id)
            guard open === chat else { return }
            // The project stays on the screen, and with it a place to write.
            open = nil
            newChat(in: chat.chat.project)
        }
        chat.onChangeAgent = { [weak self] in self?.change(to: $0, choosing: $1) }
        open = chat
        chat.linkChanged(to: link)
        if let old { Task { await put(away: old) } }
        return chat
    }

    /// One where nothing was written leaves nothing behind.
    private func put(away chat: ChatController) async {
        let isBlank = chat.isBlank && !chat.summary.isTitleManual
        await chat.close()
        guard isBlank, link == .connected, open?.chat != chat.chat else { return }
        guard case .deleted? = try? await ask(.delete(chat.chat, isConfirmed: false)) else { return }
        library.remove(chat.chat.id)
    }

    /// The canvas is on the screen again.
    func leave() async {
        turn += 1
        guard let chat = open else { return }
        open = nil
        await put(away: chat)
    }

    /// An empty chat. One that was left empty there before is the same thing, and has what was written in it.
    func newChat(in project: UUID?) {
        turn += 1
        guard !known.contains(project), link == .connected else { return open(newIn: project) }
        // The list says whether there is an empty one, and which agent the person uses there.
        isInUse = true
        let turn = turn
        Task { [weak self] in
            await self?.read(project)?.value
            guard let self, turn == self.turn else { return }
            open(newIn: project)
        }
    }

    private func open(newIn project: UUID?) {
        if let open, open.chat.project == project, open.isNew { return onOpen?() ?? () }
        if let summary = library.untold(in: project), summary.id != open?.chat.id {
            present(summary)
            return
        }
        make(in: project, library.usualProvider(in: project)) { _ in }
    }

    private func make(in project: UUID?, _ provider: ChatDTO.Provider, then done: @escaping @MainActor (ChatController) -> Void) {
        if let problem = link.problem { return onProblem?(problem) ?? () }
        let turn = turn, place = project.map { ChatDTO.Place.project($0, worktree: nil) } ?? .noProject
        Task { [weak self, ask] in
            let reply = try? await ask(.open(id: UUID(), place: place, provider: provider))
            guard let self else { return }
            guard case .chat(let summary)? = reply else {
                let reason = if case .refused(let refusal)? = reply { ChatTexts.refusal(refusal, provider.agent) } else {
                    "O serviço do Nexo não respondeu."
                }
                onProblem?("Não deu para abrir um chat novo. \(reason)")
                return
            }
            library.know(summary)
            guard turn == self.turn else { return }
            done(present(summary))
        }
    }

    /// Nothing was said in the one that is open, and what was written there goes along.
    private func change(to provider: ChatDTO.Provider, choosing choice: ChatModelChoice? = nil) {
        guard let open, open.isNew else { return }
        turn += 1
        move(open, to: open.chat.project, provider, choice)
    }

    /// The same, to another project.
    func moveNew(to project: UUID?) {
        guard let open, open.isNew, project != open.chat.project else { return }
        turn += 1
        move(open, to: project, open.summary.provider, nil)
    }

    private func move(_ old: ChatController, to project: UUID?, _ provider: ChatDTO.Provider, _ choice: ChatModelChoice?) {
        make(in: project, provider) { [weak self] new in
            new.firstChoice = choice
            new.carry(old.draftText)
            if !old.draftText.attachments.isEmpty { self?.onProblem?("Os anexos ficaram de fora. Anexe de novo neste chat.") }
            self?.forget(old)
        }
    }

    /// Its text is in another one now.
    private func forget(_ chat: ChatController) {
        Task { [weak self, ask] in
            await chat.close()
            guard chat.isNew, case .deleted? = try? await ask(.delete(chat.chat, isConfirmed: false)) else { return }
            self?.library.remove(chat.chat.id)
        }
    }

    /// Before the window goes. False when what is in the field could not be saved.
    func saveDraft() async -> Bool { await open?.saveDraft() ?? true }
}
