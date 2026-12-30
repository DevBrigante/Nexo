import AppKit
@testable import NexoCanvas
@testable import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Testing

/// A window over a project with Markdown files, and with a clock that only the test moves.
@MainActor
final class FileDesk {
    let scene: Scene
    /// Of the project, without shortcuts on the way.
    let folder: String
    let writing = ManualClock(), leaving = ManualClock()
    private(set) var openedLinks: [URL] = []

    /// With `previous`, it closes and this one opens on the same files. `placed` are already in the layout, by their names.
    init(
        _ files: [String: String] = [:], after previous: FileDesk? = nil, placed: [UUID: String] = [:], drafts: [Draft] = [],
        disk: MarkdownDisk = MarkdownDisk(), updates: UpdateFlow? = nil
    ) async throws {
        previous?.scene.controller.shutDown()
        folder = try previous?.folder ?? Self.newFolder()
        let types = [NoteFrameView.type, MarkdownFrameView.type]
        scene = if let previous {
            Scene(service: previous.scene.service, base: previous.scene.base, home: folder, elementTypes: types)
        } else {
            Scene(home: folder, elementTypes: types, updates: updates)
        }
        for (name, text) in files { try put(text, in: name) }
        for draft in drafts { try DraftsFolder(base: scene.base, project: Scene.project).write(draft) }
        if !placed.isEmpty {
            let nodes = try placed.map { id, name in
                CanvasNode(
                    id: id, kind: MarkdownFrameView.element.kind, frame: CGRect(x: 100, y: 100, width: 320, height: 240),
                    file: try #require(FileReference(name))
                )
            }
            try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: nodes))
        }
        scene.controller.environment.noteSaveClock = writing
        scene.controller.environment.markdownDisk = disk
        scene.controller.environment.openLink = { [weak self] in
            self?.openedLinks.append($0)
            return true
        }
        await scene.controller.start()
        _ = await waitUntil { !self.scene.controller.notes.isReading }
        scene.controller.environment.silenceClock = leaving
    }

    private static func newFolder() throws -> String {
        let made = TestFolder.new("project")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        return try UserFile.real(made.path)
    }

    var flow: MarkdownFlow { scene.controller.files }
    var local: NoteFlow { scene.controller.notes }
    var files: [MarkdownFrameView] { scene.canvas.elementViews.compactMap { $0 as? MarkdownFrameView } }
    var modal: ModalView? { scene.canvas.modal }
    var window: NSWindow { scene.window }
    var notice: String? { scene.canvas.notice?.text.text }
    var announcements: [String] { scene.announcements }
    var revealed: [String] { scene.revealedFolders }
    var draft: DraftsFolder.Reading? { DraftsFolder(base: scene.base, project: Scene.project).read() }

    func choose(_ path: String?) { scene.picker.answers.append(path) }

    func actOnNotice() throws {
        try #require(scene.canvas.notice?.button).onClick?()
        scene.window.layoutIfNeeded()
    }

    /// The file of this one in the layout.
    func place(_ id: UUID) -> FileReference? {
        scene.controller.canvas(ofProject: Scene.project)?.document.nodes.first { $0.id == id }?.file
    }

    /// A note of Nexo, without a file.
    func placeLocal(_ note: Note) throws -> NoteFrameView {
        scene.click(scene.canvas.toolbar.elementButtons[0].button)
        scene.mouse(.leftMouseDown, 300, 200)
        scene.mouse(.leftMouseDragged, 640, 460)
        scene.mouse(.leftMouseUp, 640, 460)
        let view = try #require(scene.canvas.elementViews.last as? NoteFrameView)
        view.text.insertText(note.text, replacementRange: NSRange(location: NSNotFound, length: 0))
        if note.kind == .tasks {
            view.onAction?(.show(.tasks))
            for line in note.done { view.onAction?(.setDone(true, line: line)) }
        }
        return view
    }

    func layout() { scene.window.layoutIfNeeded() }

    // MARK: What the person does

    var question: String? { (modal as? DialogView)?.title.text }

    func answer(_ title: String) throws {
        try #require((modal as? DialogView)?.buttons.first { $0.label.text == title }).onClick?()
        layout()
    }

    func write(_ text: String, in file: MarkdownFrameView) {
        file.text.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        layout()
    }

    /// From the dots of the note.
    func pick(_ option: NoteOptionsView.Option, in note: PaperFrameView) throws {
        note.dotsButton.onClick?()
        let options = try #require(modal as? NoteOptionsView)
        try #require(options.rows.first { $0.option == option }).onClick?()
        layout()
    }

    /// The card with the files of the folder, when the disk has told of them.
    func list() async throws -> MarkdownListView {
        flow.askFile()
        let card = try #require(modal as? MarkdownListView)
        try #require(await waitUntil { card.empty.text != "Procurando notas…" })
        return card
    }

    /// From the list, and with its text already on the screen.
    func open(_ name: String) async throws -> MarkdownFrameView {
        let list = try await list(), before = files.count
        try #require(list.list.rows.first { $0.row.name == name }).onClick?()
        try #require(await waitUntil { self.files.count == before + 1 && self.files.last?.state.note.text != nil })
        layout()
        return try #require(files.last)
    }

    /// With everything that is in the layout already read, or refused.
    func arrive() async throws -> [MarkdownFrameView] {
        try #require(await waitUntil {
            !self.files.isEmpty && self.files.allSatisfy { file in
                let note = file.state.note
                return note.trouble != nil || (note.text != nil && (note.base != nil || note.other != nil))
            }
        })
        layout()
        return files
    }

    /// The person stopped writing a moment ago.
    func pause() async throws {
        try #require(await waitUntil { self.writing.waits.contains(.seconds(1)) })
        writing.advance(by: .seconds(1))
    }

    // MARK: The disk

    func url(_ name: String) -> URL { URL(filePath: folder).appending(path: name) }

    func put(_ text: String, in name: String) throws {
        try FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url(name), options: .atomic)
    }

    func text(_ name: String) -> String? { (try? Data(contentsOf: url(name))).map { String(decoding: $0, as: UTF8.self) } }

    /// Another program writes in it, and the window looks again as when the person comes back to the app.
    func change(_ name: String, to text: String) throws {
        try put(text, in: name)
        look()
    }

    func look() { flow.projectCame(Scene.project) }
}
