import AppKit
import NexoProtocol

/// What a chat needs to know of the window, and asks of it.
@MainActor
protocol ChatWindow: AnyObject {
    /// `nil` before the first canvas comes to the screen.
    var projectOnScreen: UUID? { get }
    /// In the order of the list, without the canvas that has none.
    var projectsWithChats: [UUID] { get }
    func isWithoutProject(_ project: UUID) -> Bool
    func folder(ofProject id: UUID) -> String?
    func name(ofProject id: UUID) -> String?
    func branch(ofProject id: UUID) -> String?
    /// A question, a folder being read or the data of the window comes first.
    var canShowChat: Bool { get }
    /// Whatever is open over the canvas goes.
    func chatWillShow()
    /// The canvas of this project comes to the screen.
    func showCanvas(ofProject id: UUID)
}

/// The chats of the window: the one that has the place of the canvas, and what the person does with it. What a chat says and keeps
/// is of `ChatBook`.
@MainActor
final class ChatFlow {
    weak var window: (any ChatWindow)?
    let book: ChatBook
    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private var page: ChatPageView? { canvasView.chatPage }

    /// Of the `@` that is open. What an older one finds is for nobody.
    private var search: Task<Void, Never>?
    /// The worktrees of the project of the chat, which say what Git knows of its files. Asked for once.
    private var report: (chat: UUID, task: Task<WorktreeReport?, Never>)?
    /// Between one letter and the search for it.
    private static let searchPause = Duration.milliseconds(150)
    private static let shownFiles = 40
    private var isPicking = false

    init(
        canvasView: CanvasView, connection: ServiceConnection, notices: NoticeBoard, timing: ChatController.Timing = .init(),
        environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.connection = connection
        self.notices = notices
        self.environment = environment
        book = ChatBook(home: environment().home, timing: timing) { [weak connection] request in
            guard let client = connection?.client else { throw NexoError.serviceUnavailable }
            return try await client.chat(request)
        }
        book.place = { [weak self] in self?.place(of: $0) ?? ChatBook.Place() }
        book.onOpen = { [weak self] in self?.chatOpened() }
        book.onChange = { [weak self] in self?.refresh() }
        book.onLibrary = { [weak self] in self?.showHeader() }
        book.onScreen = { [weak self] in self?.act($0) }
        book.onProblem = { [weak self] in self?.tell($0) }
    }

    /// A chat is where the canvas was.
    var isShown: Bool { page != nil }

    // MARK: The service

    /// Called whenever something may have changed in the connection. The same state twice does nothing.
    func connectionChanged() {
        book.linkChanged(to: connection.chatLink)
    }

    func receive(_ update: ChatDTO.Update) { book.receive(update) }

    /// The list, a folder, a name or a branch.
    func projectsChanged() {
        guard let window else { return }
        book.projectsChanged(to: window.projectsWithChats)
        showHeader()
    }

    private func place(of project: UUID?) -> ChatBook.Place {
        guard let project else { return ChatBook.Place(folder: nil, text: "Sem projeto") }
        guard let window else { return ChatBook.Place() }
        let parts = [window.name(ofProject: project), window.branch(ofProject: project)].compactMap(\.self)
        return ChatBook.Place(folder: window.folder(ofProject: project), text: parts.joined(separator: " · "))
    }

    // MARK: On the screen

    /// Of the project that is on the screen.
    func newChat() {
        guard let window, window.canShowChat else { return }
        let project = isShown ? book.open?.chat.project : window.projectOnScreen.flatMap { window.isWithoutProject($0) ? nil : $0 }
        newChat(in: project)
    }

    func newChat(in project: UUID?) {
        guard window?.canShowChat == true else { return }
        book.newChat(in: project)
    }

    func show(_ id: UUID) {
        guard window?.canShowChat == true else { return }
        book.show(id)
        page?.takeKeyboard()
    }

    /// Another chat is open, or none.
    private func chatOpened() {
        endSearch()
        report = nil
        guard let open = book.open else { return canvasView.show(chatPage: nil) }
        // Another page for each one, or the field would keep the letters and the undo of the chat before it.
        if page == nil { window?.chatWillShow() }
        let environment = environment()
        let page = ChatPageView(open.state, clipboard: environment.clipboard, theme: canvasView.theme)
        page.chat.announce = { [weak self] in self?.environment().announce($0) }
        page.chat.onAction = { [weak self] in self?.book.open?.act($0) }
        page.onLeave = { [weak self] in self?.goToCanvas() }
        canvasView.show(chatPage: page)
        showHeader()
    }

    private func refresh() {
        guard let page, let open = book.open else { return }
        page.chat.show(open.state)
        showHeader()
    }

    private func showHeader() {
        guard let page, let open = book.open else { return }
        let project = open.chat.project, title = open.summary.title
        page.show(ChatPageView.Header(
            title: title.isEmpty ? "Chat novo" : title, agent: open.scene.agent, branch: project.flatMap { window?.branch(ofProject: $0) }
        ))
    }

    /// The canvas of the project of the chat. Without one, the canvas that was there.
    private func goToCanvas() {
        let project = book.open?.chat.project
        leave()
        if let project, let window, project != window.projectOnScreen, window.folder(ofProject: project) != nil {
            window.showCanvas(ofProject: project)
        }
    }

    /// The person went somewhere on the canvas. The chat goes on in the service.
    func leave() {
        guard isShown || book.open != nil else { return }
        // The first part of it happens now, before the canvas has anything else to show.
        Task.immediate { [book] in await book.leave() }
    }

    /// Before the window goes. What was written is then in the service.
    @discardableResult
    func saveDraft(within limit: Duration) async -> Bool {
        guard book.open != nil else { return true }
        return await ServiceConnection.race(limit) { [book] in await book.saveDraft() } ?? false
    }

    /// Stop window-only work after the quit flow has finished.
    func shutDown() {
        search?.cancel()
        report?.task.cancel()
        Task.immediate { [book] in await book.leave() }
    }

    private func tell(_ problem: String) { notices.notifyForAMoment(.chat(problem)) }

    // MARK: What the person does

    private func act(_ action: ChatScreenAction) {
        switch action {
        case .findMentions(let query): find(query)
        case .endMentionSearch: endSearch()
        case .chooseAttachments: chooseAttachments()
        case .openMention(.file(let path)), .openMention(.folder(let path)): reveal(path)
        // The rest waits for a screen of its own, and nothing on this one asks for it.
        default: break
        }
    }

    private func chooseAttachments() {
        guard !isPicking, let open = book.open else { return }
        isPicking = true
        let picker = environment().folderPicker
        Task { [weak self, weak open] in
            let path = await picker.pickImage(message: "Escolha uma imagem para o agente.", prompt: "Anexar")
            self?.isPicking = false
            guard let path, let open, self?.book.open === open else { return }
            await open.attach(files: [(path: path, mediaType: Self.imageType(of: path))])
        }
    }

    /// Of the ones that the panel lets through.
    private static func imageType(of path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        default: "image/png"
        }
    }

    /// In the Finder, and never opened: what it is was written by the agent or by somebody else.
    private func reveal(_ path: String) {
        guard let project = book.open?.chat.project, let folder = window?.folder(ofProject: project), ChatMentionFiles.isOffered(path)
        else { return }
        environment().revealFile(URL(filePath: folder, directoryHint: .isDirectory).appending(path: path).path)
    }

    // MARK: Files of an `@`

    private func endSearch() {
        search?.cancel()
        search = nil
    }

    private func find(_ query: ChatMentionQuery) {
        endSearch()
        guard let open = book.open else { return }
        let text = query.text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let project = open.chat.project, let folder = window?.folder(ofProject: project) else {
            return open.show(ChatMentionResults(query: query.text))
        }
        let name = window?.name(ofProject: project) ?? ""
        search = Task { [weak self, weak open] in
            do { try await Task.sleep(for: Self.searchPause) } catch { return }
            let report = await self?.worktrees(of: folder, for: open?.chat.id)?.value ?? .unreadable
            guard !Task.isCancelled else { return }
            let scope = ProjectFileSearch.Scope(folder: folder, name: name, report: report)
            let found = await ProjectFileSearch().search(text, in: scope)
            guard !Task.isCancelled, let self, let open, book.open === open else { return }
            let real = URL(filePath: folder, directoryHint: .isDirectory).resolvingSymlinksInPath().path
            let paths = found.files.compactMap { ChatMentionFiles.inside([folder, real], $0.path) }
            open.show(ChatMentionResults(
                query: query.text, files: Array(ChatMentionFiles.candidates(paths).prefix(Self.shownFiles)),
                isPartial: found.unreadable || found.limited || found.timedOut
            ))
        }
    }

    private func worktrees(of folder: String, for chat: UUID?) -> Task<WorktreeReport?, Never>? {
        guard let chat, let client = connection.client else { return nil }
        if let report, report.chat == chat { return report.task }
        let task = Task { try? await client.request(.worktrees(folder: folder), as: WorktreeReport.self) }
        report = (chat, task)
        return task
    }
}
