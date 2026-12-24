import AppKit
import NexoCanvas
import NexoProtocol

/// The projects the person opened, and which one is on the screen. Going to another stops nothing: the programs live in the
/// service, and each project keeps its own camera and places.
@MainActor
final class WorkspaceController {
    struct Environment {
        /// See `ServiceConnection`.
        var connect: @Sendable () async throws -> Channel
        /// Where the window keeps its files.
        var base: URL
        var home: String
        var clipboard: any Clipboard
        var timeout: Duration = .seconds(5)
    }

    let connection: ServiceConnection
    private let canvasView: CanvasView
    private let environment: Environment
    private let notices: NoticeBoard
    private let file: WorkspaceFile
    private(set) var list = WorkspaceList()
    /// What is in the file. `nil` while it does not have a good list.
    private var savedList: WorkspaceList?
    private var newerList = false
    /// Of the projects already visited in this connection.
    private var canvases: [UUID: CanvasController] = [:]
    /// The project on the screen. Until `start` reads the list, the one in the home folder.
    private lazy var active = canvas(of: Workspace(id: NexoApp.homeProject, folder: environment.home))
    /// Counts the choices, to know the last one.
    private var choice = 0

    init(canvasView: CanvasView, environment: Environment) {
        self.canvasView = canvasView
        self.environment = environment
        notices = NoticeBoard(canvasView: canvasView)
        file = WorkspaceFile(base: environment.base)
        connection = ServiceConnection(openChannel: environment.connect, timeout: environment.timeout) { canvasView.theme }
        canvasView.onThemeChange = { [weak connection] _ in connection?.sendTheme() }
        connection.onConnect = { [weak self] in self?.connected() }
        connection.onNotice = { [weak self] in self?.receive($0) }
        connection.onFailure = { [notices] in notices.notify($0) }
        notices.onAction = { [weak self] in self?.act(on: $0) }
        active.takeCanvas()
    }

    /// The layout of the project on the screen.
    var document: CanvasDocument { active.document }

    /// Goes to the last project used, and looks for the terminals that stayed alive.
    func start() async {
        switch file.read() {
        case .current(let saved):
            list = saved
            savedList = saved
        case .recovered(previous: let previous?):
            list = previous
        case .newerVersion:
            newerList = true
            notices.notify(.newerList)
        case .missing, .recovered(previous: nil):
            break
        }
        // Before there was a list, this was the only project, and its layout is still under this id.
        if list.workspaces.isEmpty { list.adopt(NexoApp.homeProject, folder: environment.home) }
        active.deactivate()
        // The list may have another folder for the one in the home folder.
        canvases = [:]
        active = canvas(of: list.workspaces[0])
        active.activate(growingWindow: true)
        _ = await connection.connect()
    }

    /// The window is about to close. The terminals stay in the service, and nothing here holds back the exit.
    func shutDown() {
        active.restoreGrid()
        canvases.values.forEach { $0.savePending() }
        saveList()
        connection.close()
    }

    /// Goes to this project. Of several choices in a row, the last one counts.
    func enter(_ id: UUID) async {
        choice += 1
        let choice = choice
        // Without the service the canvas stays as it is, with the reason on it.
        guard await connection.connect() != nil, connection.client != nil, choice == self.choice,
              id != active.workspace.id, let workspace = list.workspace(id)
        else { return }
        // All in the same turn: no key and no text arrives in between.
        active.deactivate()
        active = canvas(of: workspace)
        active.activate()
        active.showTerminals()
        list.touch(id)
        saveList()
    }

    /// ⌘W. Without an enlarged or a focused terminal, does nothing.
    func closeFocused() { active.closeFocused() }

    private func canvas(of workspace: Workspace) -> CanvasController {
        if let canvas = canvases[workspace.id] { return canvas }
        let canvas = CanvasController(
            workspace: workspace, canvasView: canvasView, connection: connection, notices: notices,
            layoutFile: LayoutFile(base: environment.base, id: workspace.id), home: environment.home,
            clipboard: environment.clipboard
        )
        canvases[workspace.id] = canvas
        return canvas
    }

    // MARK: Service

    private func connected() {
        // No live terminal stays out of reach, even if the list was lost.
        for terminal in connection.terminals { list.adopt(terminal.project, folder: terminal.folder) }
        saveList()
        active.showTerminals()
    }

    private func receive(_ notice: ServiceNotice) {
        active.receive(notice)
        guard case .disconnected = notice else { return }
        // The terminals of the other projects are gone too, and the files still have their places.
        for canvas in canvases.values where canvas !== active { canvas.dropPending() }
        canvases = [active.workspace.id: active]
        notices.notify(.serviceStopped)
    }

    // MARK: List and notices

    private func saveList() {
        guard !newerList else { return }
        guard list != savedList else { return notices.dismiss(.listNotSaved) }
        do {
            try file.write(list)
            savedList = list
            notices.dismiss(.listNotSaved)
        } catch StoredFileError.newerVersion {
            newerList = true
            notices.dismiss(.listNotSaved)
            notices.notify(.newerList)
        } catch {
            notices.notify(.listNotSaved)
        }
    }

    private func act(on notice: CanvasNotice) {
        switch notice {
        case .noService:
            notices.dismiss(notice)
            Task { await connection.retry() }
        case .layoutNotSaved: active.savePending()
        case .otherLayoutNotSaved(let project): canvases[project.id]?.savePending()
        case .listNotSaved: saveList()
        case .shellFailedToOpen, .serviceStopped, .newerLayout, .newerList, .otherVersion: notices.dismiss(notice)
        }
    }
}
