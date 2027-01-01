import AppKit
import NexoCanvas
import NexoProtocol
import NexoStorage

/// What the window tells `MarkdownFlow`.
@MainActor
protocol MarkdownWindow: AnyObject {
    var projectOnScreen: UUID? { get }
    var canvasOnScreen: CanvasController? { get }
    func canvas(ofProject id: UUID) -> CanvasController?
    func name(ofProject id: UUID) -> String?
    func folder(ofProject id: UUID) -> String?
    /// Where the person is working: the worktree in use, or the folder of the project.
    var folderInUse: String? { get }
    /// Whether this is the canvas without a project, whose folder is the home one and is never listed.
    func isWithoutProject(_ project: UUID) -> Bool
    /// Whether the next window finds this project with the same id.
    func isLasting(_ project: UUID) -> Bool
    /// Whether a question may come without the person asking for anything.
    var canAskByItself: Bool { get }
}

/// The Markdown files on the canvas of every project. The file is of the person: it is only written with what they wrote here,
/// and only over what they saw. Nothing of this gets to a terminal or to the service.
@MainActor
final class MarkdownFlow {
    weak var window: (any MarkdownWindow)?
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private var projects: [UUID: Project] = [:]
    /// From `open` to `close`, if the canvas of this app has files.
    private var isOpen = false
    /// The app is leaving. See `hold`.
    private var isHeld = false
    private var observer: (any NSObjectProtocol)?
    /// The panel of the Mac is open for a file of the canvas without a project.
    private var isPickingFile = false

    private final class Project {
        enum Drafts {
            case asked, unreadable
            /// The ones that no file on the canvas took yet.
            case read([UUID: Draft])
        }

        var drafts = Drafts.asked
        /// Told once, when the project is on the screen.
        var lostDrafts = 0
        var documents: [UUID: MarkdownDocument] = [:]
        /// The person was already asked about these.
        var asked: Set<UUID> = []
    }

    init(
        canvasView: CanvasView, questions: QuestionBoard, notices: NoticeBoard, environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.questions = questions
        self.notices = notices
        self.environment = environment
    }

    var isAvailable: Bool { isOpen }

    /// The list of projects is known, and their files may be read.
    func open() {
        guard !isOpen, environment().elementTypes.contains(where: { $0.element == MarkdownFrameView.element }) else { return }
        isOpen = true
        // Not every disk tells of what changes in it.
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.lookAgain() } }
    }

    /// Everything was saved, or left as it was because the person said so.
    func close() {
        guard isOpen else { return }
        isOpen = false
        for project in projects.values { project.documents.values.forEach { $0.close() } }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    private func lookAgain() {
        guard isOpen, !isHeld, let project = window?.projectOnScreen else { return }
        projects[project]?.documents.values.forEach { $0.look() }
    }

    // MARK: Leaving

    /// Nothing else is written from here on, and all that is not in a file is in a draft when this returns, if the disk took it.
    func hold() { setHeld(true) }

    /// They stay after all.
    func release() {
        guard isHeld else { return }
        setHeld(false)
        lookAgain()
    }

    private func setHeld(_ isHeld: Bool) {
        self.isHeld = isHeld
        updateHold()
    }

    private func updateHold() {
        for (id, project) in projects {
            let isHeld = isHeld || !mayWrite(in: id)
            project.documents.values.forEach { $0.isHeld = isHeld }
        }
        refreshAll()
    }

    /// The file with the list of projects stays as it is from here on.
    func projectsMayNotLast() { updateHold() }

    /// Nobody would find the draft again in a project that gets another id the next time.
    private func mayWrite(in project: UUID, telling: Bool = false) -> Bool {
        guard let window, !window.isLasting(project) else { return true }
        if telling { notices.notify(.newerList, asked: notices.offers) }
        return false
    }

    private var edited: [MarkdownDocument] {
        projects.values.flatMap(\.documents.values).filter(\.note.isEdited).sorted { $0.reference.name < $1.reference.name }
    }

    /// Asks the disk for all of them at once. The drafts are there when this returns.
    @discardableResult
    func save() -> [Task<Void, Never>] { isOpen ? edited.map { $0.save() } : [] }

    /// What did not get to its file within this time.
    func save(within limit: Duration, _ clock: (any Clock<Duration>)? = nil) async -> QuitFlow.FilesLeft {
        let saving = save()
        if !saving.isEmpty {
            _ = await ServiceConnection.race(limit, clock ?? environment().silenceClock) {
                for task in saving { await task.value }
            }
        }
        let left = edited
        guard !left.isEmpty else { return .none }
        if left.contains(where: \.isDraftMissing) { return .lost }
        let names = left.map(\.reference.name)
        // Of these the disk may only be late.
        return left.allSatisfy { $0.note.toSave != nil } ? .late(names) : .undecided(names)
    }

    /// False when what the person wrote would go with the app.
    var areDraftsSafe: Bool { !edited.contains(where: \.isDraftMissing) }

    // MARK: Files of a project

    private func project(_ id: UUID) -> Project {
        if let project = projects[id] { return project }
        let project = Project()
        projects[id] = project
        readDrafts(of: id)
        return project
    }

    private func draftsFolder(_ project: UUID) -> DraftsFolder { DraftsFolder(base: environment().base, project: project) }

    private func readDrafts(of id: UUID) {
        let folder = draftsFolder(id), disk = environment().markdownDisk
        Task { [weak self] in
            let reading = await disk.drafts(in: folder)
            self?.wereRead(reading, of: id)
        }
    }

    private func wereRead(_ reading: DraftsFolder.Reading?, of id: UUID) {
        // A second answer to the same question would bring back the drafts that the files already took.
        guard isOpen, let project = projects[id], case .asked = project.drafts else { return }
        if let reading {
            project.drafts = .read(reading.drafts)
            project.lostDrafts = reading.damaged.count + reading.unknown.count
            notices.dismiss(.markdown(.draftsUnreadable))
        } else {
            project.drafts = .unreadable
        }
        for case let view as MarkdownFrameView in canvasView.elementViews where view.project == id { attach(view, of: id) }
        guard window?.projectOnScreen == id else { return }
        window?.canvasOnScreen?.showLostElements()
        tellDrafts(of: id)
        tell()
    }

    private func document(_ id: UUID, in project: UUID) -> MarkdownDocument? { projects[project]?.documents[id] }

    /// Its frame came to the canvas. The text comes from here.
    func show(_ view: ElementFrameView, of project: UUID) {
        guard isOpen, let view = view as? MarkdownFrameView else { return }
        view.text.clipboard = environment().clipboard
        view.project = project
        view.onAction = { [weak self, weak view] in
            if let self, let view { act($0, on: view, of: project) }
        }
        _ = self.project(project)
        attach(view, of: project)
    }

    /// Before the drafts are read nobody knows what the person had in front of them, and the file waits.
    private func attach(_ view: MarkdownFrameView, of id: UUID) {
        let project = project(id), note = view.elementID
        if project.documents[note] == nil, case .read(var drafts) = project.drafts {
            let draft = drafts.removeValue(forKey: note)
            // The draft has the last place of a file that was renamed just before the window ended.
            if let file = draft?.file ?? view.file {
                project.drafts = .read(drafts)
                project.documents[note] = make(note, file, draft: draft, in: id)
                if file != view.file { window?.canvas(ofProject: id)?.setFile(file, of: note) }
            }
        }
        if window?.projectOnScreen == id { project.documents[note]?.look() }
        refresh(note, of: id)
    }

    private func make(_ id: UUID, _ file: FileReference, draft: Draft?, in project: UUID) -> MarkdownDocument {
        let environment = environment()
        let document = MarkdownDocument(
            id: id, file, project: { [weak self] in self?.window?.folder(ofProject: project) ?? "" }, draft: draft,
            drafts: draftsFolder(project), disk: environment.markdownDisk, clock: environment.noteSaveClock
        )
        document.isHeld = isHeld || !mayWrite(in: project)
        document.onChange = { [weak self] in
            self?.refresh(id, of: project)
            self?.tell()
        }
        document.onMove = { [weak self] in
            self?.window?.canvas(ofProject: project)?.setFile($0, of: id)
            self?.refresh(id, of: project)
        }
        return document
    }

    private func refreshAll() {
        for case let view as MarkdownFrameView in canvasView.elementViews {
            if let project = view.project { refresh(view.elementID, of: project) }
        }
    }

    private func refresh(_ id: UUID, of project: UUID) {
        let document = document(id, in: project), isHeld = isHeld || !mayWrite(in: project)
        if let view = canvasView.elementView(id) as? MarkdownFrameView, view.project == project {
            if let document {
                view.show(document.state, name: document.reference.name)
            } else {
                var state = MarkdownState()
                if case .unreadable = self.project(project).drafts { state.areDraftsUnread = true }
                view.show(state, name: view.file?.name ?? "Markdown")
            }
            view.isHeld = isHeld
        }
        guard let document, let shown, shown.id == id, shown.project == project else { return }
        switch shown.card {
        case let editor as MarkdownEditorView: show(document, in: editor, isHeld: isHeld)
        case let compare as MarkdownCompareView: update(compare, with: document)
        default: break
        }
    }

    /// Drafts of files that no layout has a place for.
    func lost(of id: UUID, placed: Set<UUID>) -> [LostElement] {
        guard isOpen, case .read(let drafts) = project(id).drafts else { return [] }
        return drafts.values.filter { !placed.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }.map {
            LostElement(id: $0.id, element: MarkdownFrameView.element, file: $0.file)
        }
    }

    func projectCame(_ id: UUID) {
        guard isOpen else { return }
        project(id).documents.values.forEach { $0.look() }
        tellDrafts(of: id)
        tell()
    }

    /// The project on the screen is about to leave it. Its files are not watched meanwhile, and what is on its way to them goes on.
    func projectLeaves(_ id: UUID) {
        guard isOpen else { return }
        for document in projects[id]?.documents.values ?? [:].values {
            if document.note.isEdited { document.save() }
            document.rest()
        }
        followUp = nil
        notices.dismiss { if case .markdown = $0 { true } else { false } }
    }

    /// Its folder is somewhere else now, and what is in it went along.
    func projectMoved(_ id: UUID) { if window?.projectOnScreen == id { projects[id]?.documents.values.forEach { $0.look() } } }

    // MARK: What the person does

    private var mayAct: Bool { isOpen && !isHeld && !canvasView.isCovered && !questions.isLeaving }

    /// The panel of the Mac may still be on its way out, and it does not count.
    private var mayAddFile: Bool { isOpen && !isHeld && !canvasView.holdsElements && !questions.isLeaving }

    private func act(_ action: MarkdownFrameView.Action, on view: MarkdownFrameView, of project: UUID) {
        guard isOpen else { return }
        let id = view.elementID
        switch action {
        case .write(let text, let edits): write(text, edits, in: id, of: project)
        case .full: tell(.full)
        case .open(let url): if mayAct { openLink(url) }
        case .showOptions(let fromKeyboard): if mayAct { showOptions(of: view, in: project, fromKeyboard: fromKeyboard) }
        case .takeOff: if mayAct { takeOff(id, of: project) }
        }
    }

    private func write(_ text: String, _ edits: [Note.Edit], in id: UUID, of project: UUID) {
        guard document(id, in: project)?.write(text, edits: edits) == true else { return }
        questions.edited()
    }

    private func openLink(_ url: URL) { if !environment().openLink(url) { tell(.linkNotOpened) } }

    private func showOptions(of view: MarkdownFrameView, in project: UUID, fromKeyboard: Bool) {
        let id = view.elementID, state = document(id, in: project)?.state
        weak var shown: NoteOptionsView?
        let options = NoteOptionsView(
            NoteOptionsView.Option.all(forFile: state), isFromKeyboard: fromKeyboard, theme: canvasView.theme,
            anchor: { [weak view, weak canvasView] in
                guard let view, let canvasView else { return .zero }
                let dots = view.dotsButton
                return canvasView.convert(CGPoint(x: dots.bounds.midX, y: dots.bounds.midY), from: dots)
            },
            onAnswer: { [weak self] option in
                self?.questions.answer(0, from: shown)
                if let option { self?.pick(option, for: id, of: project) }
            }
        )
        shown = options
        questions.show(options) {}
    }

    private func pick(_ option: NoteOptionsView.Option, for id: UUID, of project: UUID) {
        switch option {
        case .review: review(id, of: project)
        case .rename: askName(of: id, in: project)
        case .saveCopy: askCopy(of: id, in: project)
        case .openMarkdown: askFile()
        case .takeOff: takeOff(id, of: project)
        case .convert, .addReminder, .removeReminder, .delete: break
        }
    }

    // MARK: Cards

    /// The one over the canvas that is about a file, while it is there.
    private var shown: (id: UUID, project: UUID, card: ModalView)?

    private func show(_ card: ModalView, for id: UUID, of project: UUID) {
        questions.show(card) { [weak self, weak card] in
            guard let self, let card, self.shown?.card === card else { return }
            self.shown = nil
            if card is MarkdownEditorView { document(id, in: project)?.sawUpdate() }
        }
        // One that could not come is already gone.
        if canvasView.modal === card { shown = (id, project, card) }
    }

    /// The file as large as it gets, or what the person has to decide about it.
    private func review(_ id: UUID, of project: UUID) {
        guard mayAct, let document = document(id, in: project) else { return }
        switch document.note.trouble {
        case .missing: return askWhere(id, of: project)
        case .denied: return askAccess(id, of: project)
        case .tooLarge, .notText, .unreadable, nil: break
        }
        if document.note.other != nil, let conflict = document.note.conflict {
            if conflict == .restored(byAccident: true) { return offerDraft(of: id, in: project) }
            return compare(id, of: project)
        }
        openEditor(id, of: project)
    }

    private func openEditor(_ id: UUID, of project: UUID) {
        guard let document = document(id, in: project) else { return }
        // It has been on the canvas for as long as the person wanted.
        document.sawUpdate()
        weak var shown: MarkdownEditorView?
        let editor = MarkdownEditorView(id, clipboard: environment().clipboard, theme: canvasView.theme) { [weak self] answer in
            guard let self else { return }
            questions.answer(0, from: shown)
            switch answer {
            case .close: break
            case .rename: askName(of: id, in: project)
            case .openOther: askFile()
            case .act(.saveCopy): askCopy(of: id, in: project)
            case .act(.compare), .act(.locate): review(id, of: project)
            }
        }
        shown = editor
        editor.onWrite = { [weak self] in self?.write($0, $1, in: id, of: project) }
        editor.onFull = { [weak self] in self?.tell(.full) }
        editor.onOpenLink = { [weak self] in self?.openLink($0) }
        show(document, in: editor, isHeld: isHeld || !mayWrite(in: project))
        show(editor, for: id, of: project)
    }

    private func show(_ document: MarkdownDocument, in editor: MarkdownEditorView, isHeld: Bool) {
        let path = document.file?.path ?? document.reference.path
        editor.show(
            document.state, name: document.reference.name,
            path: TerminalFrameView.abbreviate(path, home: environment().home), isHeld: isHeld
        )
    }

    /// `candidate` is another file that the person chose, when that is what this one is compared with.
    private func compare(_ id: UUID, of project: UUID, candidate: MarkdownText? = nil) {
        guard let document = document(id, in: project), let mine = document.note.text,
              let disk = candidate ?? document.note.other?.text else { return }
        weak var shown: MarkdownCompareView?
        let kind: MarkdownCompareView.Kind = if candidate != nil { .otherFile } else if document.note.conflict == .beside {
            .beside
        } else {
            document.note.isChangedOutside ? .changed : .draft
        }
        let card = MarkdownCompareView(
            kind, name: document.reference.name, theme: canvasView.theme
        ) { [weak self] answer in
            guard let self, let card = shown, canvasView.modal === card else { return }
            let seen = candidate ?? compared
            switch answer {
            case .close: questions.answer(0, from: card)
            case .takeDisk, .keepDraft:
                guard let seen else { return }
                let isDone = if candidate != nil { document.takeCandidate(seen: seen) } else {
                    answer == .takeDisk ? document.takeOther(seen: seen) : document.keepText(seen: seen)
                }
                // With another version by now, the card shows it and goes on.
                if isDone { questions.answer(0, from: card) }
            case .saveCopy:
                questions.answer(0, from: card)
                guard let seen else { return }
                // This one has no file, and the note does.
                if kind == .beside {
                    return askCopy(of: id, in: project, seen) { [weak document] in _ = document?.keepText(seen: seen) }
                }
                askCopy(of: id, in: project) { [weak document] in
                    // The draft has a file of its own now, and here the person has what is on the disk.
                    _ = candidate == nil ? document?.takeOther(seen: seen) : document?.takeCandidate(seen: seen)
                }
            }
        }
        shown = card
        compared = disk
        card.show(mine: mine.text, disk: disk.text, isAgain: candidate == nil && document.note.conflict == .again)
        show(card, for: id, of: project)
        isComparingFiles = candidate != nil
    }

    /// The version of the disk that the person has in front of them.
    private var compared: MarkdownText?
    private var isComparingFiles = false

    private func update(_ card: MarkdownCompareView, with document: MarkdownDocument) {
        guard !isComparingFiles else { return }
        guard let other = document.note.other, let mine = document.note.text, document.note.trouble == nil else {
            // The disk went back to what it had, and there is nothing to choose. Or it has nothing to offer now.
            if document.note.conflict == nil || document.note.trouble != nil { questions.answer(0, from: card) }
            return
        }
        guard compared != other.text else { return }
        // It is about something else now.
        guard (document.note.conflict == .beside) == (card.kind == .beside) else { return questions.answer(0, from: card) }
        compared = other.text
        card.show(mine: mine.text, disk: other.text.text, isAgain: true)
    }

    // MARK: Questions

    private func ask(_ content: DialogContent, _ answer: @escaping (Int) -> Void) {
        questions.show(content) { if let button = $0 { answer(button) } }
    }

    private func askWhere(_ id: UUID, of project: UUID) {
        guard let document = document(id, in: project) else { return }
        ask(.markdownLost(document.reference.name, hasText: document.note.text != nil)) { [weak self, weak document] in
            switch $0 {
            case 1 where document?.note.text != nil: self?.askCopy(of: id, in: project)
            case 1, 2: self?.locate(id, of: project)
            default: break
            }
        }
    }

    private func askAccess(_ id: UUID, of project: UUID) {
        ask(.markdownDenied) { [weak self] in if $0 == 1 { self?.locate(id, of: project) } }
    }

    private func offerDraft(of id: UUID, in project: UUID) {
        guard let document = document(id, in: project) else { return }
        self.project(project).asked.insert(id)
        ask(.markdownDraft(document.reference.name)) { [weak self] in if $0 == 1 { self?.compare(id, of: project) } }
    }

    private func locate(_ id: UUID, of project: UUID) {
        guard let document = document(id, in: project) else { return }
        let picker = environment().folderPicker, name = document.reference.name
        Task { [weak self] in
            guard let path = await picker.pickMarkdown(
                message: "Escolha onde está \(CleanName.clean(name)).", prompt: "Localizar", folders: false
            ) else { return }
            let found = await document.locate(path) { [weak self] file, identity in
                self?.openNote(of: file, identity, in: project, besides: id)
            }
            guard let self, isOpen, window?.projectOnScreen == project else { return }
            switch found {
            case .found: tell(.located(id))
            case .open(let other): tell(.alreadyOpen(other, self.document(other, in: project)?.reference.name ?? name))
            case .failed(let trouble): tell(.notOpened((path as NSString).lastPathComponent, trouble))
            case .other(let text):
                guard mayAct else { return }
                ask(.markdownWrong) { [weak self] in if $0 == 1 { self?.compare(id, of: project, candidate: text) } }
            }
        }
    }

    /// The note that has this same file, whatever path leads to it.
    private func openNote(of file: UserFile, _ identity: UserFile.Identity, in project: UUID, besides id: UUID? = nil) -> UUID? {
        projects[project]?.documents.first { other, document in
            other != id && (document.file == file || (document.note.trouble == nil && document.note.base?.identity == identity))
        }?.key
    }

    // MARK: Another name, or a copy

    private func askName(of id: UUID, in project: UUID) {
        guard mayAct, mayWrite(in: project, telling: true), let document = document(id, in: project) else { return }
        weak var shown: MarkdownNameDialog?
        let environment = environment()
        let dialog = MarkdownNameDialog(
            .rename, name: document.reference.name, clipboard: environment.clipboard, theme: canvasView.theme
        ) { [weak self] answer in
            guard let answer else { return self?.questions.answer(0, from: shown) ?? () }
            Task { [weak self] in
                let old = document.reference, problem = await document.rename(to: answer.name.value)
                if let problem { return shown?.fail(problem) ?? () }
                guard let self else { return }
                questions.answer(0, from: shown)
                if document.reference != old, window?.projectOnScreen == project { tell(.renamed(id)) }
            }
        }
        dialog.announce = { environment.announceError($0) }
        shown = dialog
        show(dialog, for: id, of: project)
    }

    /// `other` is what the copy has, when it is not what the note has.
    private func askCopy(of id: UUID, in project: UUID, _ other: MarkdownText? = nil, onSaved: @escaping () -> Void = {}) {
        guard let document = document(id, in: project), let text = other ?? document.note.text else { return }
        let folder = document.file?.folder ?? window?.folder(ofProject: project) ?? ""
        askCopy(
            of: text, name: MarkdownName.copy(of: document.reference.name), in: folder,
            isDraft: other == nil && document.note.isEdited, onSaved: onSaved
        )
    }

    /// The note stays as it is, and the reminder with it.
    func saveCopy(of note: Note) {
        guard mayAct, let folder = window?.folderInUse else { return }
        askCopy(of: MarkdownText(note), name: MarkdownName.of(note.shownTitle), in: folder, isDraft: nil) {}
    }

    /// `isDraft` is of a file on the canvas, and `nil` for a note that never was one.
    private func askCopy(
        of text: MarkdownText, name: String, in folder: String, isDraft: Bool?, onSaved: @escaping () -> Void
    ) {
        weak var shown: MarkdownNameDialog?
        let environment = environment()
        let dialog = MarkdownNameDialog(
            .copy(folder: folder), name: name, clipboard: environment.clipboard, theme: canvasView.theme,
            describe: { [weak self] in self?.describe($0) ?? $0 }
        ) { [weak self] answer in
            guard let answer else { return self?.questions.answer(0, from: shown) ?? () }
            Task { [weak self] in
                let result = await environment.markdownDisk.create(text, answer.name.value, in: answer.folder ?? folder)
                switch result {
                case .failure(let problem): shown?.fail(problem)
                case .success(let file):
                    guard let self else { return }
                    // Also when the card is gone: the copy is there.
                    questions.answer(0, from: shown)
                    if !isHeld { onSaved() }
                    tell(isDraft == true ? .draftCopied(file.path) : .copied(file.path))
                }
            }
        }
        if isDraft != nil { dialog.setHelp("A cópia não substitui nenhum arquivo.") }
        dialog.announce = { environment.announceError($0) }
        dialog.chooseFolder = {
            await environment.folderPicker.pick(message: "Escolha onde salvar a cópia.", prompt: "Escolher")
        }
        shown = dialog
        questions.show(dialog) {}
    }

    /// As the person reads it: from the name of the project, or from the home folder.
    private func describe(_ folder: String) -> String {
        let parts: [String]
        if let project = window?.projectOnScreen, let root = window?.folder(ofProject: project),
           let name = window?.name(ofProject: project), folder == root || folder.utf8.starts(with: (root + "/").utf8) {
            let below = String(decoding: folder.utf8.dropFirst(root.utf8.count), as: UTF8.self)
            parts = [name] + below.split(separator: "/").map(String.init)
        } else {
            parts = TerminalFrameView.abbreviate(folder, home: environment().home).split(separator: "/").map(String.init)
        }
        return parts.map(CleanName.clean).joined(separator: "  /  ")
    }

    // MARK: Opening

    /// Lets the person choose a file of the folder in use, or any other. Without a project there is no list: reading the home
    /// folder could make macOS ask the person about each of the folders in it.
    func askFile() {
        guard mayAct, let project = window?.projectOnScreen, let folder = window?.folderInUse,
              mayWrite(in: project, telling: true) else { return }
        guard window?.isWithoutProject(project) == true else { return askFile(in: folder, of: project) }
        guard !isPickingFile else { return }
        isPickingFile = true
        let picker = environment().folderPicker
        Task { [weak self] in
            let path = await picker.pickMarkdown(message: "Escolha uma nota em Markdown.", prompt: "Abrir", startingIn: folder)
            guard let self else { return }
            isPickingFile = false
            guard let path, mayAddFile, window?.projectOnScreen == project else { return }
            openFile(path, in: project, from: nil)
        }
    }

    private func askFile(in folder: String, of project: UUID) {
        weak var shown: MarkdownListView?
        let environment = environment()
        let card = MarkdownListView(folder: describe(folder), theme: canvasView.theme) { [weak self] answer in
            switch answer {
            case nil: self?.questions.answer(0, from: shown)
            case .open(.note(let id)):
                self?.questions.answer(0, from: shown)
                self?.goTo(id, in: project)
            case .open(.file(let path)): self?.openFile(path, in: project, from: shown)
            case .choose: self?.chooseFile(in: project, from: shown)
            }
        }
        shown = card
        questions.show(card) {}
        Task { [weak self] in
            let found = await environment.markdownDisk.list(in: folder, home: environment.home)
            guard let self, let card = shown, canvasView.modal === card else { return }
            switch found {
            case .success(let list):
                card.show(rows(of: list, in: project), detail: list.isPartial ? "Algumas notas podem não aparecer aqui." : "")
            case .failure(let problem):
                let detail = problem == .missing ? "Ela não foi encontrada." : ""
                card.show([], empty: "Não foi possível ler esta pasta", detail: detail)
            }
        }
    }

    private func rows(of list: MarkdownList, in project: UUID) -> [MarkdownListView.Row] {
        let now = environment().now(), zone = environment().timeZone()
        let moved = (projects[project]?.documents ?? [:]).filter { $0.value.note.trouble == .missing }
        return list.entries.map { entry in
            let name = CleanName.clean(entry.file.name)
            if let id = openNote(of: entry.file, entry.identity, in: project) {
                return .init(target: .note(id), name: name, detail: "Já aberta  ·  Mostrar no canvas")
            }
            let time = MarkdownProblem.modified(entry.modified, now: now, in: zone)
            return .init(
                target: .file(entry.file.path), name: name,
                detail: entry.folder.isEmpty ? time : CleanName.clean(entry.folder) + "  ·  " + time
            )
        } + moved.sorted { $0.value.reference.name < $1.value.reference.name }.map {
            .init(target: .note($0.key), name: CleanName.clean($0.value.reference.name), detail: "Arquivo movido")
        }
    }

    private func chooseFile(in project: UUID, from card: MarkdownListView?) {
        let picker = environment().folderPicker
        Task { [weak self, weak card] in
            let path = await picker.pickMarkdown(
                message: "Escolha uma nota em Markdown, ou uma pasta.", prompt: "Abrir", folders: true
            )
            guard let self, let path, let card, canvasView.modal === card, window?.projectOnScreen == project else { return }
            if await environment().markdownDisk.isFolder(path) {
                guard canvasView.modal === card else { return }
                questions.answer(0, from: card)
                askFile(in: path, of: project)
            } else {
                openFile(path, in: project, from: card)
            }
        }
    }

    /// `card` is the list the person chose it from. Without one, what goes wrong is told on the canvas.
    private func openFile(_ path: String, in id: UUID, from card: MarkdownListView?) {
        let hasCard = card != nil
        let folder = window?.folder(ofProject: id) ?? ""
        Task { [weak self, weak card, disk = environment().markdownDisk] in
            let result = await disk.open(path, project: folder)
            // The person gave up meanwhile.
            guard let self, hasCard ? card != nil && canvasView.modal === card : mayAddFile, window?.projectOnScreen == id, !isHeld
            else { return }
            var note = MarkdownNote()
            note.take(result.map(\.read))
            guard case .success(let (file, reference, read)) = result, note.base != nil else {
                let name = (path as NSString).lastPathComponent
                let notice = MarkdownNotice.notOpened(name, note.trouble ?? .unreadable)
                guard let card else { return tell(notice) }
                return card.fail(notice.text { ProgramList.short(CleanName.clean($0)) })
            }
            if let card { questions.answer(0, from: card) }
            // One that was opened just now may not have been read yet.
            let same = projects[id]?.documents.first { $0.value.reference == reference }?.key
            if let open = openNote(of: file, read.identity, in: id) ?? same {
                return tell(.alreadyOpen(open, self.document(open, in: id)?.reference.name ?? file.name))
            }
            guard let note = window?.canvasOnScreen?.addFile(reference, as: MarkdownFrameView.element) else { return }
            goTo(note, in: id)
        }
    }

    private func goTo(_ id: UUID, in project: UUID) {
        guard let canvas = window?.canvasOnScreen, window?.projectOnScreen == project else { return }
        canvas.bringIntoUse(id)
        if document(id, in: project)?.note.trouble == .missing { review(id, of: project) }
    }

    // MARK: Off the canvas

    /// The file stays. What is not in it goes there first, or the person says that it may be lost.
    private func takeOff(_ id: UUID, of project: UUID) {
        guard mayAct else { return }
        guard let document = document(id, in: project) else { return removeFrame(id, of: project) }
        let asked = notices.offers
        Task { [weak self] in
            if document.note.isEdited { await document.save().value }
            guard let self, mayAct, window?.projectOnScreen == project else { return }
            // Only here can the person see what another program wrote.
            if document.note.conflict == .beside, document.note.trouble == nil { return compare(id, of: project) }
            guard document.note.needsDraft else { return remove(document, of: project) }
            let name = document.reference.name
            // It is only late: the person did not decide anything else.
            if document.note.toSave != nil, document.note.failure == nil {
                return notices.notifyInTurn(.markdown(.notRemoved(name)), asked: asked)
            }
            ask(.markdownRemoval(name, isEdited: document.note.isEdited, document.note.trouble)) { [weak self] in
                switch $0 {
                case 1: self?.remove(document, of: project)
                case 2: self?.askCopy(of: id, in: project)
                default: break
                }
            }
        }
    }

    private func remove(_ document: MarkdownDocument, of project: UUID) {
        guard !isHeld, let canvas = window?.canvas(ofProject: project), let place = canvas.takeAway(document.id) else { return }
        document.close(forgetting: true)
        projects[project]?.documents[document.id] = nil
        tell()
        offerBack(place, document.reference.name, to: canvas)
    }

    /// Of a note without a file, as one from a damaged layout.
    private func removeFrame(_ id: UUID, of project: UUID) {
        guard let canvas = window?.canvas(ofProject: project), let view = canvasView.elementView(id) as? MarkdownFrameView,
              let place = canvas.takeAway(id) else { return }
        offerBack(place, view.file?.name ?? "Markdown", to: canvas)
    }

    private func offerBack(_ place: (node: CanvasNode, below: UUID?), _ name: String, to canvas: CanvasController) {
        tell(.removed(name)) { [weak self, weak canvas] in
            guard let self, !isHeld, let canvas, window?.canvasOnScreen === canvas else { return }
            // The person may have opened the same file again.
            if let project = window?.projectOnScreen, let file = place.node.file,
               let open = projects[project]?.documents.first(where: { $0.value.reference == file })?.key {
                return tell(.alreadyOpen(open, file.name))
            }
            canvas.putBack(place)
        }
    }

    // MARK: Notices

    private var followUp: (() -> Void)?
    private var offered: MarkdownNotice?

    private func tell(_ notice: MarkdownNotice, followUp: (() -> Void)? = nil) {
        notices.notifyForAMoment(.markdown(notice))
        offered = notice
        self.followUp = followUp
    }

    /// Of the files on the screen, what waits for the person. It leaves by itself when it is no longer so.
    private func tell() {
        guard isOpen, let id = window?.projectOnScreen, let project = projects[id] else { return }
        let wanted = project.documents.values.compactMap { $0.state.notice($0.id, name: $0.reference.name) }
        notices.dismiss { if case .markdown(let notice) = $0 { notice.isOfState && !wanted.contains(notice) } else { false } }
        for notice in wanted where !notices.has(.markdown(notice)) { notices.notify(.markdown(notice)) }
        offerDrafts(of: id)
    }

    /// After a window that ended without warning, the first thing the person hears is that nothing was lost.
    private func offerDrafts(of id: UUID) {
        guard mayAct, let project = projects[id] else { return }
        let found = project.documents.values.filter {
            $0.note.conflict == .restored(byAccident: true) && $0.note.other != nil && $0.note.trouble == nil
                && !project.asked.contains($0.id)
        }
        guard let first = found.min(by: { $0.reference.name < $1.reference.name }), window?.canAskByItself == true else { return }
        offerDraft(of: first.id, in: id)
    }

    private func tellDrafts(of id: UUID) {
        guard let project = projects[id], window?.projectOnScreen == id else { return }
        if project.lostDrafts > 0 { notices.notify(.markdown(.draftsLost(project.lostDrafts))) }
        project.lostDrafts = 0
        if case .unreadable = project.drafts { notices.notify(.markdown(.draftsUnreadable)) }
    }

    /// The person clicked what this one offers.
    func act(on notice: MarkdownNotice) {
        guard isOpen, !isHeld, let project = window?.projectOnScreen else { return }
        switch notice {
        case .changed(let id, _), .draftFound(let id, _), .missing(let id, _), .denied(let id, _), .readOnly(let id, _),
             .notSaved(let id, _), .stopped(let id, _):
            review(id, of: project)
        case .draftNotSaved(let id, _): document(id, in: project)?.save()
        case .draftsUnreadable:
            projects[project]?.drafts = .asked
            readDrafts(of: project)
        case .alreadyOpen(let id, _), .renamed(let id), .located(let id):
            notices.dismiss(.markdown(notice))
            window?.canvasOnScreen?.bringIntoUse(id)
        case .draftCopied(let path), .copied(let path):
            notices.dismiss(.markdown(notice))
            environment().revealFolder(path)
        case .removed:
            let action = notice == offered ? followUp : nil
            notices.dismiss(.markdown(notice))
            followUp = nil
            action?()
        case .draftsLost, .notOpened, .notRemoved, .full, .linkNotOpened: notices.dismiss(.markdown(notice))
        }
    }
}
