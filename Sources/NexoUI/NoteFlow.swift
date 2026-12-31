import AppKit
import NexoCanvas
import NexoProtocol

/// What the window tells `NoteFlow`.
@MainActor
protocol NoteWindow: AnyObject {
    /// See `HandoffWindow` and `WireWindow`.
    var projectOnScreen: UUID? { get }
    var canvasOnScreen: CanvasController? { get }
    func name(ofProject id: UUID) -> String?
    /// Of all of the list.
    var projectsWithNotes: [UUID] { get }
    /// Whether the next window finds this project with the same id.
    func isLasting(_ project: UUID) -> Bool
    /// The area this note is in. `nil` while nobody knows, as in a project that this window did not open.
    func placeName(ofNote id: UUID, in project: UUID) -> String?
}

/// Keeps what the person writes in the notes of every project, and tells them of the reminders. The views only show it, and the
/// layout only knows where each note is. Nothing of this gets to a terminal or to the service.
@MainActor
final class NoteFlow {
    weak var window: (any NoteWindow)?
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private var books: [UUID: NoteBook] = [:]
    /// What the files of a project had to tell, until it comes to the screen.
    private var findings: [UUID: NoteBook.Findings] = [:]
    /// From `open` to `close`, if the canvas of this app has notes.
    private var isOpen = false
    /// The app is leaving. See `hold`.
    private var isHeld = false
    /// Opens Markdown files, and makes one of a note. Without it a note has nothing to do with files.
    weak var files: MarkdownFlow?

    init(
        canvasView: CanvasView, questions: QuestionBoard, notices: NoticeBoard, environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.questions = questions
        self.notices = notices
        self.environment = environment
    }

    private var now: WallTime {
        let environment = environment()
        return WallTime(environment.now(), in: environment.timeZone())
    }

    /// The list of projects is known, and their files may be read.
    func open() {
        guard !isOpen, environment().elementTypes.contains(where: { $0.element == NoteFrameView.element }) else { return }
        isOpen = true
        canvasView.mayDraw = { [weak self] element in
            guard let self, element == NoteFrameView.element, let project = window?.projectOnScreen else { return true }
            return mayWrite(in: project, telling: true)
        }
        window?.projectsWithNotes.forEach { _ = book(of: $0) }
        if let project = window?.projectOnScreen { hurry(project) }
        listenToClock()
        checkReminders()
    }

    /// Everything was saved, or left as it was because the person said so.
    func close() {
        guard isOpen else { return }
        isOpen = false
        books.values.forEach { $0.close() }
        [pause, limit, nextCheck, reader].forEach { $0?.cancel() }
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
        canvasView.show(reminder: nil)
    }

    /// The person asked to leave, or macOS did. Nothing else is written from here on, so that what `save` says next is still
    /// true when the app goes: after that there is nobody to ask what to do with a letter that did not fit in the disk.
    func hold() { setHeld(true) }

    /// They stay after all.
    func release() {
        guard isHeld else { return }
        setHeld(false)
        readNext()
        checkReminders()
    }

    private func setHeld(_ isHeld: Bool) {
        self.isHeld = isHeld
        updateHold()
    }

    private func updateHold() {
        for case let view as NoteFrameView in canvasView.elementViews {
            view.isHeld = isHeld || view.project.map { !mayWrite(in: $0) } == true
        }
    }

    /// The file with the list of projects stays as it is from here on.
    func projectsMayNotLast() { updateHold() }

    /// Nobody would find again what is written in a project that gets another id the next time.
    private func mayWrite(in project: UUID, telling: Bool = false) -> Bool {
        guard let window, !window.isLasting(project) else { return true }
        if telling { notices.notify(.newerList, asked: notices.offers) }
        return false
    }

    private func book(of project: UUID) -> NoteBook {
        if let book = books[project] { return book }
        let book = NoteBook(folder: NotesFolder(base: environment().base, project: project))
        books[project] = book
        toRead.append(project)
        readNext()
        return book
    }

    // MARK: Reading

    /// One at a time, and the one on the screen first: a disk that is slow for one is slow for all of them.
    private var toRead: [UUID] = []
    private var reader: Task<Void, Never>?
    /// Something that the disk was asked for did not come yet.
    var isReading: Bool { reader != nil }

    private func hurry(_ project: UUID) {
        guard let i = toRead.firstIndex(of: project) else { return }
        toRead.remove(at: i)
        toRead.insert(project, at: 0)
    }

    private func readNext() {
        guard isOpen, !isHeld, reader == nil, !toRead.isEmpty else { return }
        let project = toRead.removeFirst()
        guard let read = books[project]?.reading else { return readNext() }
        reader = Task { [weak self, readNotes = environment().readNotes] in
            let reading = await readNotes(read)
            self?.wasRead(project, reading)
        }
    }

    private func wasRead(_ project: UUID, _ reading: NotesReading) {
        reader = nil
        guard isOpen, let book = books[project] else { return }
        // What it brings may have to be saved, and the last time for that has been.
        guard !isHeld else { return toRead.insert(project, at: 0) }
        findings[project] = book.take(reading)
        // One that came back from the previous write.
        if book.hasUnsaved { saveSoon() }
        if project == window?.projectOnScreen {
            for case let view as NoteFrameView in canvasView.elementViews where view.project == project {
                refresh(view, of: project)
            }
            if !book.isUnreadable { notices.dismiss(.notes(.unreadable)) }
            window?.canvasOnScreen?.showLostElements()
            // What an open search says of each note was of before the reading.
            window?.canvasOnScreen?.onMapChange?()
            projectCame(project)
        } else {
            checkReminders()
        }
        readNext()
    }

    // MARK: On the screen

    /// Its frame came to the canvas. The text comes from here.
    func show(_ view: ElementFrameView, of project: UUID) {
        guard isOpen, let view = view as? NoteFrameView else { return }
        view.text.clipboard = environment().clipboard
        view.project = project
        view.isHeld = isHeld || !mayWrite(in: project)
        view.onAction = { [weak self, weak view] in
            if let self, let view { act($0, on: view, of: project) }
        }
        refresh(view, of: project)
    }

    private func refresh(_ view: NoteFrameView, of project: UUID) {
        let book = book(of: project), id = view.elementID
        view.show(book.note(id) ?? Note(id: id), problem: book.problem(of: id), now: now)
    }

    private func view(of id: UUID, in project: UUID) -> NoteFrameView? {
        guard let view = canvasView.elementView(id) as? NoteFrameView, view.project == project else { return nil }
        return view
    }

    /// Notes that no layout has a place for.
    func lost(of project: UUID, placed: Set<UUID>) -> [LostElement] {
        guard isOpen else { return [] }
        return book(of: project).lost(from: placed).map { LostElement(id: $0, element: NoteFrameView.element) }
    }

    func projectCame(_ project: UUID) {
        guard isOpen else { return }
        let book = book(of: project)
        hurry(project)
        if let found = findings.removeValue(forKey: project) {
            if found.newer > 0 { notices.notify(.notes(.newer)) }
            if found.recovered > 0 { notices.notify(.notes(.recovered(found.recovered))) }
            if found.reminders > 0 { notices.notify(.notes(.remindersLost(found.reminders))) }
            if found.damaged > 0 { notices.notify(.notes(.damaged(found.damaged))) }
        }
        if book.isUnreadable { notices.notify(.notes(.unreadable)) }
        tellFailures()
        checkReminders()
    }

    /// The project on the screen is about to leave it.
    func projectLeaves() {
        guard isOpen else { return }
        save()
        followUp = nil
        notices.dismiss { if case .notes(let notice) = $0 { !notice.isAboutSaving } else { false } }
    }

    // MARK: What the person does

    private func act(_ action: NoteFrameView.Action, on view: NoteFrameView, of project: UUID) {
        guard isOpen else { return }
        let id = view.elementID
        switch action {
        case .write where !mayWrite(in: project), .restoreDone where !mayWrite(in: project): return
        case .write(let text, let edits):
            // The marks that could come back were of other lines.
            if case .tasksDone? = offered { dropOffer() }
            return change(id, of: project) { $0.write(text, edits: edits) }
        case .restoreDone(let marks): return change(id, of: project) { $0.restoreDone(marks) }
        case .full: return tell(.full)
        default: break
        }
        guard !canvasView.isCovered, !questions.isLeaving else { return }
        if case .open(let url) = action {
            if !environment().openLink(url) { tell(.linkNotOpened) }
            return
        }
        guard mayWrite(in: project, telling: true) else { return }
        switch action {
        case .write, .restoreDone, .full, .open: break
        case .setDone(let isDone, let line): setDone(isDone, line: line, in: id, of: project)
        case .show(.reminder): askReminder(of: id, in: project, asKind: true)
        case .show(let kind): change(id, of: project) { $0.kind = kind }
        case .showOptions(let fromKeyboard): showOptions(of: view, in: project, fromKeyboard: fromKeyboard)
        case .delete: delete(id, of: project)
        case .changeReminder: askReminder(of: id, in: project)
        }
    }

    private func change(_ id: UUID, of project: UUID, _ change: (inout Note) -> Void) {
        guard !isHeld, book(of: project).change(id, change) else { return }
        questions.edited()
        if let view = view(of: id, in: project) { refresh(view, of: project) }
        saveSoon()
    }

    private func setDone(_ isDone: Bool, line: Int, in id: UUID, of project: UUID) {
        guard let before = book(of: project).note(id) else { return }
        change(id, of: project) { $0.setDone(isDone, line: line) }
        if case .tasksDone? = offered { dropOffer() }
        guard let progress = book(of: project).note(id)?.progress, isDone, progress.total > 0, progress.done == progress.total,
              before.progress.done < progress.total else { return }
        tell(.tasksDone(progress.total)) { [weak self] in
            self?.change(id, of: project) { $0.restoreDone(before.done) }
        }
    }

    private func showOptions(of view: NoteFrameView, in project: UUID, fromKeyboard: Bool) {
        let id = view.elementID
        weak var shown: NoteOptionsView?
        let options = NoteOptionsView(
            NoteOptionsView.Option.all(for: book(of: project).note(id), withFiles: files?.isAvailable == true),
            isFromKeyboard: fromKeyboard, theme: canvasView.theme,
            anchor: { [weak view, weak canvasView] in
                guard let view, let canvasView else { return .zero }
                return canvasView.convert(CGPoint(x: view.dotsButton.bounds.midX, y: view.dotsButton.bounds.midY), from: view.dotsButton)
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
        case .convert(let kind): change(id, of: project) { $0.kind = kind }
        case .addReminder: askReminder(of: id, in: project)
        case .removeReminder: removeReminder(of: id, in: project)
        case .delete: delete(id, of: project)
        case .saveCopy: if let note = book(of: project).note(id) { files?.saveCopy(of: note) }
        case .openMarkdown: files?.askFile()
        case .review, .rename, .takeOff: break
        }
    }

    /// The place goes first: a window that ends in the middle leaves a note without one, which gets another.
    private func delete(_ id: UUID, of project: UUID) {
        delete([id], of: project)
    }

    /// Removes one or more notes together so a single Undo restores every removed note in its original order.
    func delete(_ ids: [UUID], of project: UUID) {
        guard isOpen, !isHeld, !canvasView.isCovered, !questions.isLeaving, !ids.isEmpty,
              mayWrite(in: project, telling: true), let canvas = window?.canvasOnScreen else { return }
        let book = book(of: project)
        var removed: [(note: Note, place: (node: CanvasNode, below: UUID?))] = []
        var removedDamaged = false
        for id in ids {
            guard book.mayRemove(id), let place = canvas.takeAway(id) else { continue }
            if let note = book.remove(id) {
                removed.append((note, place))
            } else {
                removedDamaged = true
            }
        }
        guard !removed.isEmpty || removedDamaged else { return }
        // Their files are still there, and would bring them back.
        if book.hasUnsaved { saveSoon() }
        checkReminders()
        guard !removed.isEmpty else { return tell(.damagedRemoved) }
        tell(removed.count == 1 ? .removed : .removedMany(removed.count)) { [weak self, weak canvas] in
            guard let self, !isHeld, let canvas, window?.canvasOnScreen === canvas else { return }
            for entry in removed.reversed() {
                book.restore(entry.note)
                canvas.putBack(entry.place)
            }
            saveSoon()
            checkReminders()
        }
    }

    // MARK: Notices

    /// What the action of the notice of the moment does, and which one that is.
    private var followUp: (() -> Void)?
    private var offered: NoteNotice?

    private func tell(_ notice: NoteNotice, followUp: (() -> Void)? = nil) {
        notices.notifyForAMoment(.notes(notice))
        offered = notice
        self.followUp = followUp
    }

    private func dropOffer() {
        if let offered { notices.dismiss(.notes(offered)) }
        offered = nil
        followUp = nil
    }

    /// The person clicked what this one offers.
    func act(on notice: NoteNotice) {
        guard isOpen, !isHeld else { return }
        switch notice {
        case .notSaved, .otherNotSaved: save()
        case .unreadable: readAgain()
        case _ where notice == offered:
            let action = followUp
            dropOffer()
            action?()
        default: notices.dismiss(.notes(notice))
        }
    }

    private func readAgain() {
        guard let project = window?.projectOnScreen, book(of: project).needsReading, !toRead.contains(project) else { return }
        toRead.insert(project, at: 0)
        readNext()
    }

    // MARK: Disk

    /// After the last change, and after the first one that is not on the disk.
    private static let writingPause = Duration.seconds(1), writingLimit = Duration.seconds(5)
    /// Before trying again what the disk did not take.
    private static let retryPause = Duration.seconds(10)
    private var pause: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    /// Projects with something that the disk did not take.
    private var failing: Set<UUID> = []

    private func saveSoon() {
        guard isOpen else { return }
        pause?.cancel()
        pause = save(after: Self.writingPause)
        if limit == nil { limit = save(after: Self.writingLimit) }
    }

    private func save(after delay: Duration) -> Task<Void, Never> {
        Task { [weak self, clock = environment().noteSaveClock] in
            try? await clock.sleep(for: delay)
            if !Task.isCancelled { self?.save() }
        }
    }

    /// False when something could not be saved. It stays on the screen, and this tries again after a while.
    @discardableResult
    func save() -> Bool {
        guard isOpen else { return true }
        pause?.cancel()
        limit?.cancel()
        pause = nil
        limit = nil
        failing = Set(books.filter { !$0.value.save() }.keys)
        tellFailures()
        if !failing.isEmpty { pause = save(after: Self.retryPause) }
        return failing.isEmpty
    }

    /// Only the project that is not on the screen has its name in it.
    private func tellFailures() {
        let onScreen = window?.projectOnScreen
        let wanted = failing.map { project in
            CanvasNotice.notes(project == onScreen ? .notSaved : .otherNotSaved(window?.name(ofProject: project) ?? ""))
        }
        notices.dismiss { notice in
            if case .notes(let note) = notice { note.isAboutSaving && !wanted.contains(notice) } else { false }
        }
        for notice in wanted where !notices.has(notice) { notices.notify(notice) }
    }

    // MARK: Reminders

    /// Until the next one, or until something that it cannot foresee may have happened.
    private var nextCheck: Task<Void, Never>?
    private var observers: [(center: NotificationCenter, observer: any NSObjectProtocol)] = []

    /// The clock on the wall may jump, and nobody is waiting for that.
    private func listenToClock() {
        func listen(_ center: NotificationCenter, _ name: Notification.Name) {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkReminders() }
            }
            observers.append((center, observer))
        }
        for name in [.NSSystemClockDidChange, .NSSystemTimeZoneDidChange, NSApplication.didBecomeActiveNotification] {
            listen(.default, name)
        }
        listen(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
    }

    /// Tells of the ones whose time came, each one once, and waits for the next.
    func checkReminders() {
        // The one that comes while the app leaves is for the next time, or for when the person stays.
        guard isOpen, !isHeld else { return }
        let now = now
        var due: [(project: UUID, note: Note, reminder: NoteReminder)] = []
        for (project, book) in books {
            for note in book.due(at: now) { if let reminder = note.reminder { due.append((project, note, reminder)) } }
        }
        due.sort {
            ($0.reminder.next, $0.note.id.uuidString, $0.project.uuidString)
                < ($1.reminder.next, $1.note.id.uuidString, $1.project.uuidString)
        }
        let new = due.filter { !$0.reminder.wasTold }
        for (project, note, _) in new { books[project]?.change(note.id) { $0.reminder?.told() } }
        // Before anything is told: whatever ends the app from here on, another window does not tell of it again. Without a disk
        // it is told all the same, and once more after the window reopens, which is better than never.
        if !new.isEmpty { save() }
        for (_, note, reminder) in new {
            let title = Self.title(of: note)
            environment().announce("Lembrete: \(title)")
            if reminder.alsoOnMac { environment().macNotifications.post(title: title) }
        }
        showCard(due.first, now: now)
        // Today is not today for long.
        for case let view as NoteFrameView in canvasView.elementViews where view.note.reminder != nil {
            if let project = view.project { refresh(view, of: project) }
        }
        waitForNext(after: now)
    }

    /// Nothing else of the note leaves the window, and not much of a title that is a whole text.
    private static func title(of note: Note) -> String {
        let title = note.shownTitle
        return title.isEmpty ? "Nota sem título" : title
    }

    /// The oldest one. The next comes when the person answers it.
    private func showCard(_ due: (project: UUID, note: Note, reminder: NoteReminder)?, now: WallTime) {
        guard let (project, note, reminder) = due else { return canvasView.show(reminder: nil) }
        let id = note.id, isToday = now.days(to: reminder.next) == 0
        let place = [window?.name(ofProject: project), window?.placeName(ofNote: id, in: project)]
        let content = DueReminderView.Content(
            project: project, note: id, title: Self.title(of: note),
            time: isToday ? ReminderText.time(reminder.next) : ReminderText.moment(reminder.next, now: now),
            place: place.compactMap(\.self).map(CleanName.clean).joined(separator: "  ·  ")
        )
        guard canvasView.dueReminder?.content != content else { return }
        canvasView.show(reminder: DueReminderView(
            content, theme: canvasView.theme, onLater: { [weak self] in self?.postpone(id, of: project) },
            onDone: { [weak self] in self?.finish(id, of: project) }
        ))
    }

    private func waitForNext(after now: WallTime) {
        nextCheck?.cancel()
        let environment = environment(), date = environment.now(), zone = environment.timeZone()
        let next = books.values.compactMap { $0.nextReminder(after: now) }.min()
        let isShown = canvasView.elementViews.contains { ($0 as? NoteFrameView)?.note.reminder != nil }
        guard next != nil || isShown else { return nextCheck = nil }
        let midnight = now.at(0).adding(days: 1)
        let wait = min(next ?? midnight, midnight).wait(from: date, in: zone)
        // The clock may be changed by hand meanwhile.
        let seconds = max(1, min(wait.rounded(.up), 60 * 60))
        nextCheck = Task { [weak self, clock = environment.reminderClock] in
            try? await clock.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.checkReminders() }
        }
    }

    private func postpone(_ id: UUID, of project: UUID) {
        guard !questions.isLeaving else { return }
        let environment = environment()
        change(id, of: project) { $0.reminder?.postpone(from: environment.now(), in: environment.timeZone()) }
        guard let next = books[project]?.note(id)?.reminder?.next else { return }
        save()
        tell(.postponed(ReminderText.time(next))) { [weak self] in self?.askReminder(of: id, in: project) }
        checkReminders()
    }

    /// One that repeats goes to its next time.
    private func finish(_ id: UUID, of project: UUID) {
        guard !questions.isLeaving, let before = books[project]?.note(id)?.reminder else { return }
        let after = before.done(at: now)
        change(id, of: project) { $0.reminder = after }
        save()
        tell(.reminderDone) { [weak self] in
            self?.change(id, of: project) { $0.reminder = before }
            self?.checkReminders()
        }
        checkReminders()
    }

    private func removeReminder(of id: UUID, in project: UUID) {
        guard let before = book(of: project).note(id), before.reminder != nil else { return }
        change(id, of: project) {
            $0.reminder = nil
            if $0.kind == .reminder { $0.kind = .text }
        }
        tell(.reminderRemoved) { [weak self] in
            self?.change(id, of: project) {
                $0.reminder = before.reminder
                if before.kind == .reminder { $0.kind = .reminder }
            }
            self?.checkReminders()
        }
        checkReminders()
    }

    /// `asKind` is for when the person wants the note itself to be a reminder.
    private func askReminder(of id: UUID, in project: UUID, asKind: Bool = false) {
        guard let note = book(of: project).note(id), mayWrite(in: project, telling: true) else { return }
        weak var shown: ReminderDialog?
        let environment = environment()
        let dialog = ReminderDialog(
            about: note.shownTitle, note.reminder, now: { [environment] in WallTime(environment.now(), in: environment.timeZone()) },
            clipboard: environment.clipboard, theme: canvasView.theme
        ) { [weak self] answer in
            self?.questions.answer(0, from: shown)
            guard let self, let answer else { return }
            dropOffer()
            change(id, of: project) {
                // As it is by now: its time may have come while the form was open.
                let before = $0.reminder
                $0.reminder = before?.changed(to: answer.time, repeating: answer.repetition, alsoOnMac: answer.alsoOnMac)
                    ?? NoteReminder(at: answer.time, repeating: answer.repetition, alsoOnMac: answer.alsoOnMac)
                if asKind || (before == nil && $0.kind == .text) { $0.kind = .reminder }
            }
            save()
            checkReminders()
        }
        dialog.askMac = { await environment.macNotifications.allow() }
        dialog.announce = { environment.announceError($0) }
        shown = dialog
        questions.show(dialog) {}
    }
}
