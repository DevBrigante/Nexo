import AppKit
import Foundation
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

private let commit = String(repeating: "0a", count: 20)
/// The same as `Scene.home`, away from the main thread.
private let home = "/private/tmp"
private let main = Worktree(path: home, branch: "main", commit: commit, isMain: true, isCurrent: true)

private func worktree(_ name: String, _ creation: Worktree.Creation = .done, folder: Worktree.Folder = .ready) -> Worktree {
    Worktree(
        path: "/wt/" + name, branch: "feat/" + name, commit: commit, folder: folder, identity: name + "@1", creation: creation
    )
}

/// A repository that is not on any disk. It answers what is about its worktrees, and the service answers the rest.
private final class FakeRepository: Sendable {
    struct State {
        var worktrees = [main]
        /// The ones that no worktree has.
        var free = ["feat/livre", "fix/outra"]
        /// Besides those and the ones of the worktrees.
        var others: [Branch] = []
        var isTruncated = false
        var isReadable = true
        /// What is wrong with each branch and with each folder.
        var problems: [String: WorktreeProblem] = [:]
        var taken: Set<String> = []
        var problemOfTaken = WorktreeProblem.folderOccupied
        /// Nobody can tell whether a worktree may be made.
        var failsToCheck = false
        var isListReadable = true
        /// No window gets to the service.
        var isOffline = false
        /// A question about one of these branches has no answer while it is here.
        var held: Set<String> = []
        /// How the making ends. `nil` is well.
        var failure: WorktreeProblem?
        var holdsMaking = false
        /// The files without a commit, with their sizes.
        var local = [("README.md", 10), ("Sources/App.swift", 20), ("Tests/AppTests.swift", 30)]
        /// Takes the place of the list of them.
        var localAnswer: LocalFilesReport?
        var holdsLocal = false
        var countAnswer: LocalFileCountReport?
        var heldCounts: Set<String> = []
        fileprivate var counts: [(number: Int, branch: String)] = []
        fileprivate var cancelledCounts: [String] = []
        fileprivate var finishedCounts: [String] = []
        /// How the making with files ends. `nil` is well.
        var copyAnswer: LocalFilesOutcome?
        /// The list that nobody used yet, if any. As the service, it keeps one for the window.
        fileprivate var offers: [UUID: (number: Int, plan: WorktreePlan, files: [LocalFile])] = [:]
        fileprivate(set) var listed: [WorktreePlan] = []
        /// By the number of the request.
        fileprivate(set) var cancelledLists: [Int] = []
        /// What went with each worktree that was asked for with files.
        fileprivate(set) var copied: [[String]] = []
        fileprivate(set) var checked: [WorktreePlan] = []
        fileprivate(set) var answered: [WorktreePlan] = []
        fileprivate(set) var made: [WorktreePlan] = []
        fileprivate(set) var readings = 0
    }

    let state = Mutex(State())
    var checked: [WorktreePlan] { state.withLock { $0.checked } }
    var answered: [WorktreePlan] { state.withLock { $0.answered } }
    var made: [WorktreePlan] { state.withLock { $0.made } }
    var readings: Int { state.withLock { $0.readings } }
    var counted: [String] { state.withLock { $0.counts.map(\.branch) } }
    var cancelledCounts: [String] { state.withLock { $0.cancelledCounts } }
    var listed: [WorktreePlan] { state.withLock { $0.listed } }
    var cancelledLists: Int { state.withLock { $0.cancelledLists.count } }
    var keepsList: Bool { state.withLock { !$0.offers.isEmpty } }
    var copied: [[String]] { state.withLock { $0.copied } }
    func change(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func service() -> TestService {
        TestService(
            git: LocalGit(timeout: .seconds(30)) { [self] folder in
                state.withLock { $0.worktrees.first { $0.path == folder }?.branch }
            },
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] _ in
                state.withLock {
                    $0.readings += 1
                    return $0.isListReadable ? .repository($0.worktrees, .complete) : .unreadable
                }
            }
        )
    }

    /// Stands between a window and the service.
    func connect(to service: TestService) throws -> Channel {
        if state.withLock({ $0.isOffline }) { throw NexoError.serviceUnavailable }
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body), answers(call, near) { continue }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    private func answers(_ call: Message.Call, _ channel: Channel) -> Bool {
        switch call.request {
        case .branches:
            let report: BranchReport = state.withLock { state in
                guard state.isReadable else { return .unreadable }
                let used = state.worktrees.compactMap { worktree in
                    worktree.branch.map { Branch(name: $0, isInUse: true, worktree: worktree.path) }
                }
                return .branches(used + state.free.map { Branch(name: $0) } + state.others, isTruncated: state.isTruncated)
            }
            send(report, call.n, channel)
        case .checkWorktree(let plan):
            change { $0.checked.append(plan) }
            Task {
                await wait { $0.held.contains(plan.branch) }
                let problem = state.withLock {
                    $0.answered.append(plan)
                    return $0.problems[plan.branch] ?? ($0.taken.contains(plan.folder) ? $0.problemOfTaken : nil)
                }
                if state.withLock({ $0.failsToCheck }) {
                    send(Result<WorktreeCheck, NexoError>.failure(.serviceUnavailable), call.n, channel)
                } else {
                    send(WorktreeCheck(problem: problem), call.n, channel)
                }
            }
        case .createWorktree(let plan):
            change { $0.made.append(plan) }
            Task {
                await wait(while: \.holdsMaking)
                send(finish(plan), call.n, channel)
            }
        case .countLocalFiles(_, let branch):
            let answer: LocalFileCountReport = state.withLock { state in
                state.counts.append((call.n, branch))
                if let answer = state.countAnswer { return answer }
                guard let source = state.worktrees.first(where: { $0.branch == branch }) else { return .blocked(.unavailable) }
                let count = state.local.count { $0.1 <= LocalFilesPreview.fileLimit }
                return .ready(.init(folder: source.path, available: count))
            }
            Task {
                await wait { $0.heldCounts.contains(branch) }
                send(answer, call.n, channel)
                change { $0.finishedCounts.append(branch) }
            }
        case .inspectLocalFiles(let plan):
            change {
                $0.listed.append(plan)
                $0.offers = [:]
            }
            Task {
                await wait(while: \.holdsLocal)
                send(localFiles(for: plan, call.n), call.n, channel)
            }
        case .cancelLocalFiles(let number):
            change { state in
                if let count = state.counts.first(where: { $0.number == number }) {
                    state.cancelledCounts.append(count.branch)
                    return
                }
                state.cancelledLists.append(number)
                state.offers = state.offers.filter { $0.value.number != number }
            }
            // Nobody hears of it.
            send(Result<Done, NexoError>.failure(.serviceUnavailable), call.n, channel)
        case .createWorktreeWithFiles(let plan, let ticket, let ids):
            change { $0.made.append(plan) }
            Task {
                await wait(while: \.holdsMaking)
                send(finish(plan, ticket, ids), call.n, channel)
            }
        default: return false
        }
        return true
    }

    private func localFiles(for plan: WorktreePlan, _ number: Int) -> LocalFilesReport {
        state.withLock { state in
            if state.cancelledLists.contains(number) { return .git(.interrupted) }
            if let answer = state.localAnswer { return answer }
            if let problem = state.problems[plan.branch] { return .git(problem) }
            if state.taken.contains(plan.folder) { return .git(state.problemOfTaken) }
            let ticket = UUID(), files = state.local.map { LocalFile(id: UUID(), path: $0.0, size: $0.1) }
            state.offers[ticket] = (number, plan, files)
            return .ready(LocalFilesPreview(
                ticket: ticket, sourceFolder: state.worktrees.first { $0.branch == plan.origin }?.path ?? home,
                sourceBranch: plan.origin ?? "", targetBranch: plan.branch, files: files, hasProtected: true, hasIgnored: true
            ))
        }
    }

    /// As the service, it takes each list once and only for its plan.
    private func finish(_ plan: WorktreePlan, _ ticket: UUID, _ ids: [UUID]) -> LocalFilesOutcome {
        let (offer, answer) = state.withLock { ($0.offers.removeValue(forKey: ticket), $0.copyAnswer) }
        guard let offer, offer.plan == plan, !ids.isEmpty else { return .refused(.reviewRequired) }
        if let answer { return answer }
        change { state in state.copied.append(offer.files.filter { ids.contains($0.id) }.map(\.path)) }
        return LocalFilesOutcome(finish(plan), phase: .unlocking)
    }

    private func wait(while isHeld: (State) -> Bool) async {
        while state.withLock({ isHeld($0) }) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func finish(_ plan: WorktreePlan) -> WorktreeOutcome {
        state.withLock { state in
            if let failure = state.failure { return .failed(failure, leavesWorktree: false) }
            let made = Worktree(path: plan.folder, branch: plan.branch, commit: commit, identity: plan.branch + "@1")
            state.worktrees.append(made)
            state.free.removeAll { $0 == plan.branch }
            return .created(made)
        }
    }

    private func send(_ answer: some Encodable, _ n: Int, _ channel: Channel) {
        send(Result<_, NexoError>.success(answer), n, channel)
    }

    private func send<Answer: Encodable>(_ result: Result<Answer, NexoError>, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(result, n: n) { channel.send(frame) }
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var form: WorktreeFormView? { canvas.modal as? WorktreeFormView }
    var list: BranchListView? { canvas.modal as? BranchListView }
    var files: LocalFilesView? { canvas.modal as? LocalFilesView }
    var folders: [String] { controller.document.areas.map(\.folder) }
    var activeFolder: String? {
        controller.document.areas.first { $0.id == controller.document.activeArea }?.folder
    }
    var preparing: AreaView? { canvas.areaViews.first(where: \.isPreparing) }

    /// The service answered everything that was asked until now, and the window dealt with it.
    func settle() async throws {
        let creator = project.creator
        var before: (lookup: Task<Void, Never>?, branches: Task<Void, Never>?, files: Task<Void, Never>?)
        // An answer may lead to another question.
        repeat {
            before = (creator.lookup, creator.readingOfBranches, creator.readingOfFiles)
            await before.lookup?.value
            await before.branches?.value
            await before.files?.value
            await creator.countingFiles?.value
            try #require(await waitUntil { !self.project.worktrees.isReading && !creator.isPicking })
            // Behind whatever is still on its way, in both directions.
            _ = try await controller.connection.client?.request(.clock, as: Int.self)
        } while creator.lookup != before.lookup || creator.readingOfBranches != before.branches
            || creator.readingOfFiles != before.files
    }

    /// The service stops, and no other comes.
    func loseService(_ repository: FakeRepository) async throws {
        repository.change { $0.isOffline = true }
        service.crash()
        try #require(await waitUntil { self.controller.connection.client == nil && self.canvas.notice?.button != nil })
    }

    func openForm() async throws -> WorktreeFormView {
        project.creator.open()
        let form = try #require(self.form)
        try await settle()
        return form
    }

    /// AppKit undoes together what is done in one turn of the main loop.
    func nextTurn(_ editor: NSTextView) async throws {
        try #require(await waitUntil { editor.undoManager?.groupingLevel == 0 })
    }

    func openList() async throws -> BranchListView {
        let form = try await openForm()
        click(form.existingButton)
        let list = try #require(self.list)
        try #require(await waitUntil { list.state.content != .loading })
        try await settle()
        return list
    }

    /// From the form, to the files that may go with this branch.
    func openFiles(for branch: String = "feat/nova") async throws -> LocalFilesView {
        let form = try await openForm()
        try write(branch, in: form.branch)
        try await settle()
        if !form.isInSight(form.filesBox) { form.takeKeyboard(in: .files) }
        try #require(form.isInSight(form.filesBox))
        click(form.filesBox)
        let files = try #require(self.files)
        try await settle()
        return files
    }

    /// Chooses these and goes back to the form.
    @discardableResult
    func choose(_ paths: [String], in files: LocalFilesView) async throws -> WorktreeFormView {
        for file in files.state.files where paths.contains(file.path) { files.model.onToggle(file.id) }
        click(files.confirmButton)
        let form = try #require(self.form)
        try await settle()
        return form
    }

    /// Where the letters of this field go.
    func editor(_ field: FormField) throws -> NSTextView {
        if window.firstResponder !== field.field.currentEditor() { window.makeFirstResponder(field.field) }
        return try #require(field.field.currentEditor() as? NSTextView)
    }

    func write(_ text: String, in field: FormField) throws {
        let editor = try editor(field)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    /// The key of before, still down: as the window gets it, and straight to whoever has the keyboard. The window keeps some of
    /// them for itself.
    func hold(_ key: String, code: UInt16) throws {
        for _ in 0..<3 {
            self.key(key, code: code, isRepeat: true)
            window.firstResponder?.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: true, keyCode: code
            )))
        }
    }

    /// Fills the form in and asks for the worktree.
    func ask(for branch: String) async throws {
        let form = try await openForm()
        try write(branch, in: form.branch)
        try await settle()
        click(form.confirmButton)
    }

    func sendShortcut(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) throws -> Bool {
        window.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
        )))
    }
}

@MainActor
private extension WorktreeFormView {
    /// The whole of it, where the fields scroll.
    func isInSight(_ view: NSView) -> Bool {
        layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        return clip.bounds.contains(clip.convert(view.bounds, from: view))
    }

    var showsWarning: Bool {
        guard state.warnsOfFiles, isInSight(filesBox), isInSight(filesMessage) else { return false }
        let aboveFade = scrollView.contentView.bounds.maxY - Metrics.WorktreeForm.fade
        return !filesMessage.isHidden && filesMessage.text == state.files.warning && filesMessage.frame.maxY <= aboveFade
    }
}

/// How each worktree is asked for, from the panel to the area on the canvas.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeFormTests {
    private let repository = FakeRepository()

    private func start(_ projects: [Workspace] = [Workspace(id: Scene.project, folder: home)]) async throws -> Scene {
        let service = repository.service(), repository = repository
        let scene = Scene(service: service, projects: projects) { try repository.connect(to: service) }
        scene.controller.environment.typingPause = .zero
        scene.controller.environment.creationCheck = .milliseconds(20)
        await scene.controller.start()
        try await scene.settle()
        return scene
    }

    // MARK: A new branch

    @Test func `a new worktree goes from the panel to the canvas`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start()
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel).model
        try await scene.settle()
        #expect(panel.showsCreate && panel.selectedPath == home)
        panel.moveSelection(delta: 1)
        #expect(panel.selectedPath == WorktreePanelModel.createRow && scene.announcements == ["Nova worktree"])
        panel.confirmSelection()

        let form = try #require(scene.form)
        #expect(scene.canvas.worktreePanel == nil && scene.window.firstResponder === form.branch.field.currentEditor())
        try await scene.settle()
        #expect(form.base.text == "main" && form.branch.text.isEmpty && form.folder.text == "~/worktrees/tmp")
        // Nothing is wrong with a name that nobody wrote yet.
        #expect(form.state.problem == nil && repository.checked.isEmpty)

        try scene.write("feat/nova", in: form.branch)
        #expect(form.folder.text == "~/worktrees/tmp/nova")
        try await scene.settle()
        let plan = WorktreePlan(
            project: home, start: .new(branch: "feat/nova", from: .branch("main")), folder: home + "/worktrees/tmp/nova"
        )
        #expect(repository.checked.last == plan && form.state.isReady)
        scene.click(form.confirmButton)

        try #require(await waitUntil { !repository.made.isEmpty })
        #expect(scene.canvas.modal == nil && repository.made == [plan])
        let place = try #require(scene.preparing)
        #expect(place.titleLabel.text == "feat/nova" && place.originLabel.text == "a partir de main")
        #expect(place.statusLabel.text == "Preparando feat/nova…" && !place.statusLabel.isHidden && place.isHighlighted)
        #expect(place.pathLabel.text == "~/worktrees/tmp/nova" && scene.canvas.worktreeBar.label == "feat/nova")
        // Until it is ready there is nothing to come back to.
        #expect(scene.folders.isEmpty && scene.activeFolder == nil)

        let frame = place.areaFrame, readings = repository.readings
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(scene.folders == [plan.folder] && scene.activeFolder == plan.folder && scene.preparing == nil)
        let area = try #require(scene.canvas.areaViews.first)
        #expect(area.areaFrame == frame && area.originLabel.text == "a partir de main" && area.statusLabel.isHidden)
        let listed = repository.state.withLock { $0.worktrees }
        #expect(await waitUntil { scene.project.worktrees.report == .repository(listed, .complete) })
        #expect(repository.readings > readings && scene.canvas.worktreeBar.label == "feat/nova")
    }

    @Test func `VoiceOver hears when a worktree starts being made and how it ends`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start()
        try await scene.ask(for: "feat/nova")
        try #require(await waitUntil { scene.preparing != nil })
        #expect(scene.announcements == ["Preparando feat/nova…"])
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !scene.folders.isEmpty })
        try await scene.settle()
        #expect(scene.announcements == ["Preparando feat/nova…", "feat/nova, área ativa, vazia"])

        repository.change { $0.failure = .noSpace }
        try await scene.ask(for: "feat/outra")
        let dialog = try await scene.dialog("Espaço insuficiente")
        #expect(scene.announcements.dropFirst(2) == ["Preparando feat/outra…", "Espaço insuficiente. " + dialog.text.text])
        #expect(scene.announced.last?.priority == .high)
    }

    @Test func `the end of a worktree is not told over another project`() async throws {
        repository.change { $0.holdsMaking = true }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), creator = scene.project.creator
        try await scene.ask(for: "feat/nova")
        try #require(await waitUntil { repository.made.count == 1 })
        await scene.controller.enter(other.id)
        try await scene.settle()
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !creator.isMaking })
        try await scene.settle()
        #expect(scene.announcements == ["Preparando feat/nova…"])
    }

    @Test func `asked for twice, only one is made`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        repository.change { $0.held = ["feat/nova"] }
        scene.click(form.confirmButton)
        #expect(!form.confirmButton.isEnabled)
        scene.click(form.confirmButton)
        try scene.editor(form.branch).doCommand(by: #selector(NSResponder.insertNewline(_:)))
        // What is written meanwhile is not what was asked for.
        form.branch.onChange?("feat/outra")
        repository.change { $0.held = [] }
        try #require(await waitUntil { !scene.folders.isEmpty })
        try await scene.settle()
        #expect(repository.made.map(\.branch) == ["feat/nova"] && scene.canvas.modal == nil)
    }

    @Test func `the service looks again before anything is made, and the form says what it found`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        // A name is needed only to check the plan.
        scene.click(form.confirmButton)
        #expect(form.state.problem?.text == "Dê um nome à nova branch." && !form.problem.isHidden && form.help.isHidden)
        #expect(form.branch.isWrong && !form.confirmButton.isEnabled && repository.checked.isEmpty)
        try scene.write("feat/nova", in: form.branch)
        #expect(form.state.problem == nil && form.confirmButton.isEnabled)
        try await scene.settle()

        repository.change { $0.problems["feat/nova"] = .branchExists }
        scene.click(form.confirmButton)
        try #require(await waitUntil { form.state.problem != nil })
        #expect(scene.form === form && repository.made.isEmpty && form.branch.text == "feat/nova")
        #expect(scene.announcements == ["Dê um nome à nova branch.", "Já existe uma branch com esse nome."])
        // It stays until the service answers about the next one.
        repository.change { $0.held = ["feat/n", "feat/no"] }
        for name in ["feat/n", "feat/no"] {
            try scene.write(name, in: form.branch)
            try #require(await waitUntil { repository.checked.last?.branch == name })
        }
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(form.state.problem != nil && !form.confirmButton.isEnabled)
        repository.change { $0.held = [] }
        #expect(await waitUntil { form.state.problem == nil && form.confirmButton.isEnabled })
    }

    @Test func `an answer about what was there before does not count`() async throws {
        repository.change {
            $0.held = ["feat/a"]
            $0.problems["feat/a"] = .branchExists
        }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/a", in: form.branch)
        try #require(await waitUntil { repository.checked.contains { $0.branch == "feat/a" } })
        try scene.write("feat/b", in: form.branch)
        try #require(await waitUntil { repository.answered.contains { $0.branch == "feat/b" } })
        repository.change { $0.held = [] }
        try #require(await waitUntil { repository.answered.contains { $0.branch == "feat/a" } })
        try await scene.settle()
        #expect(form.state.problem == nil && form.confirmButton.isEnabled)
    }

    @Test func `without an answer, what was wrong stays`() async throws {
        repository.change { $0.problems["feat/nova"] = .branchExists }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try #require(await waitUntil { form.state.problem != nil })
        repository.change { $0.failsToCheck = true }
        try scene.write("feat/outra", in: form.branch)
        try #require(await waitUntil { repository.answered.last?.branch == "feat/outra" })
        try await scene.settle()
        #expect(form.state.problem?.text == "Já existe uma branch com esse nome." && !form.confirmButton.isEnabled)
        repository.change { $0.failsToCheck = false }
        try scene.write("feat/busca", in: form.branch)
        #expect(await waitUntil { form.state.problem == nil && form.confirmButton.isEnabled })
    }

    @Test func `without the service the form leaves, and keeps what was in it`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        try await scene.loseService(repository)
        try #require(scene.form === form)
        scene.click(form.confirmButton)
        #expect(await waitUntil { scene.canvas.modal == nil })
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo" && repository.made.isEmpty)
        repository.change { $0.isOffline = false }
        await scene.controller.connection.retry()
        try #require(await waitUntil { scene.project.canCreateWorktree })
        #expect(try await scene.openForm().branch.text == "feat/nova")
    }

    @Test func `it may start from any branch, and another one is looked at again`() async throws {
        repository.change { $0.isTruncated = true }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        var menu: NSMenu?
        form.openMenu = { shown, _ in menu = shown }
        scene.click(form.base)
        let items = try #require(menu).items
        #expect(items.map(\.title) == ["main", "feat/livre", "fix/outra", "", "Mostrando 3 branches."])
        #expect(items.map(\.isEnabled) == [true, true, true, items[3].isEnabled, false] && items[0].state == .on)
        menu?.performActionForItem(at: 1)
        #expect(form.base.text == "feat/livre")
        try await scene.settle()
        #expect(repository.checked.last?.start == .new(branch: "feat/nova", from: .branch("feat/livre")))

        // The one it starts from is gone, and only that field can put it right.
        repository.change { $0.problems["feat/nova"] = .branchMissing }
        scene.click(form.confirmButton)
        try #require(await waitUntil { form.base.isWrong })
        #expect(!form.branch.isWrong && form.problem.text == "Essa branch não existe mais.")
    }

    @Test func `a commit without a branch is not counted with the branches`() async throws {
        repository.change {
            $0.worktrees[0].branch = nil
            $0.isTruncated = true
        }
        let scene = try await start(), form = try await scene.openForm()
        var titles: [String] = []
        form.openMenu = { menu, _ in titles = menu.items.map(\.title) }
        scene.click(form.base)
        #expect(titles == ["0a0a0a0", "feat/livre", "fix/outra", "", "Mostrando 2 branches."])
    }

    @Test func `the folder is the one of the name, the one that was written or the one that was chosen`() async throws {
        repository.change { $0.taken = [home + "/worktrees/tmp/nova"] }
        let scene = try await start(), form = try await scene.openForm()
        // The suggested one is taken, and nobody needs to know.
        try scene.write("feat/nova", in: form.branch)
        #expect(await waitUntil { form.folder.text == "~/worktrees/tmp/feat-nova" })
        try await scene.settle()
        #expect(form.state.problem == nil && scene.announcements.isEmpty)

        try scene.write("~/worktrees/tmp/nova", in: form.folder)
        #expect(await waitUntil { form.folder.isWrong })
        try scene.write("feat/busca", in: form.branch)
        #expect(form.folder.text == "~/worktrees/tmp/nova")

        scene.picker.answers = [nil, "/Volumes/disco"]
        scene.click(try #require(form.folder.button))
        try #require(await waitUntil { scene.picker.questions.count == 1 })
        try await scene.settle()
        #expect(form.folder.text == "~/worktrees/tmp/nova")
        // The arrow opens it as well: the button does not take the keyboard.
        try scene.editor(form.folder).doCommand(by: #selector(NSResponder.moveDown(_:)))
        #expect(await waitUntil { form.folder.text == "/Volumes/disco/busca" })
        #expect(await waitUntil { form.state.problem == nil })
        #expect(repository.checked.last?.folder == "/Volumes/disco/busca")
    }

    @Test func `closed halfway, the form comes back with what was in it, and each project has its own`() async throws {
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other]), form = try await scene.openForm()
        repository.change { $0.held = ["feat/nova"] }
        try scene.write("feat/nova", in: form.branch)
        try scene.write("/a", in: form.folder)
        try scene.editor(form.folder).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(scene.canvas.modal == nil && repository.made.isEmpty)
        // Nobody waits for this answer any more.
        repository.change { $0.problems["feat/nova"] = .branchExists }
        repository.change { $0.held = [] }
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.announcements.isEmpty)

        repository.change { $0.problems = [:] }
        let again = try await scene.openForm()
        #expect(again !== form && again.branch.text == "feat/nova" && again.folder.text == "/a" && again.confirmButton.isEnabled)
        again.closeButton.onClick?()
        await scene.controller.enter(other.id)
        try await scene.settle()
        let another = try await scene.openForm()
        #expect(another.branch.text.isEmpty && another.folder.text == "~/worktrees/other")
    }

    // MARK: Keyboard and size

    @Test func `the form has the keyboard, and nothing under it does`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        func focused() -> NSView? { form.stops.first(where: form.hasKeyboard) }
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        for next in [
            form.existingButton, form.folder.field, form.filesBox, form.backButton, form.confirmButton, form.base, form.branch.field,
        ] {
            if let editor = scene.window.firstResponder as? NSTextView {
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
            } else {
                scene.key("\t", code: 48)
            }
            #expect(focused() === next)
        }
        try scene.editor(form.branch).doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        #expect(focused() === form.base && form.base.isAccessibilityFocused())

        // A button that does nothing is skipped.
        try scene.write("", in: form.branch)
        #expect(!form.confirmButton.isEnabled)
        let confirm = form.confirmButton.onClick
        form.confirmButton.onClick = { Issue.record("a button that is off was pressed") }
        scene.click(form.confirmButton)
        #expect(!form.confirmButton.accessibilityPerformPress())
        form.confirmButton.onClick = confirm
        form.moveFocus(by: -1)
        form.moveFocus(by: -1)
        #expect(focused() === form.backButton)
        scene.click(scene.canvas.worktreeBar)
        #expect(scene.canvas.worktreePanel == nil && scene.form === form)
        scene.esc()
        #expect(scene.canvas.modal == nil && scene.window.firstResponder === scene.canvas)
    }

    @Test(arguments: [Theme.light, .dark])
    func `the ring around "Usar existente" leaves its letters in sight`(theme: Theme) async throws {
        let scene = try await start(), form = try await scene.openForm()
        form.apply(theme)
        let tokens = Tokens.of(theme), button = form.existingButton
        let inside = button.convert(button.bounds, to: form)
        // Its first and last points of height have no letters.
        let top = CGRect(x: inside.minX + 8, y: inside.minY, width: inside.width - 16, height: 1)
        let above = top.offsetBy(dx: 0, dy: -Metrics.focus - Metrics.Button.ringGap)
        #expect(try !scene.screenshot(form).has(tokens.accent, in: above))

        try #require(scene.window.makeFirstResponder(button))
        let focused = try scene.screenshot(form)
        #expect(focused.has(tokens.accent, in: above))
        #expect(!focused.has(tokens.accent, in: top))
    }

    @Test func `nothing that is done in the form gets to the terminal behind it`() async throws {
        // Return asks for it, and the form stays.
        repository.change { $0.problems["a"] = .branchExists }
        let scene = try await start(), frameView = try await scene.open()
        try #require(frameView.isFocused)
        let shell = try #require(scene.service.shells.first), form = try await scene.openForm()
        scene.clipboard.text = "colado"
        for field in [form.branch, form.folder] {
            _ = try scene.editor(field)
            for key in ["a", "\r"] { scene.key(key) }
            for key in ["v", "z", "w"] {
                // As the window gets it, and as a view does before the menu.
                scene.key(key, .command)
                _ = try scene.sendShortcut(key)
            }
        }
        #expect(!scene.project.canCloseTerminal && !scene.project.canUndoLayout)
        try await scene.settle()
        #expect(scene.form === form)
        scene.window.makeFirstResponder(form.backButton)
        scene.esc()
        // The same Esc, still down.
        for _ in 0..<3 { scene.key("\u{1B}", code: 53, isRepeat: true) }
        try #require(scene.canvas.modal == nil && frameView.isFocused)
        // It goes where the keys go, and comes back after them.
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(shell.typed.isEmpty && !shell.terminated && scene.canvas.frameViews == [frameView])
        scene.key("x")
        #expect(await waitUntil { shell.typed == "x" })
    }

    @Test func `Return and Space are for what has the keyboard, and only once while they are down`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        var menus = 0
        form.openMenu = { _, _ in menus += 1 }
        scene.window.makeFirstResponder(form.base)
        for (key, count) in [("\r", 1), (" ", 2)] {
            scene.key(key)
            for _ in 0..<3 { scene.key(key, isRepeat: true) }
            #expect(menus == count)
        }
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        for button in [form.confirmButton, form.backButton, form.existingButton] {
            scene.window.makeFirstResponder(button)
            scene.key("\r", code: 36, isRepeat: true)
        }
        try await scene.settle()
        #expect(scene.form === form && repository.made.isEmpty)
        scene.key("\r", code: 36)
        let list = try #require(scene.list)
        try #require(await waitUntil { list.state.isReady && !list.state.rows.isEmpty })
        try await scene.settle()
        // The one that opened the list is still down.
        scene.key("\r", code: 36, isRepeat: true)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        try await scene.settle()
        #expect(scene.list === list && repository.made.isEmpty)
        scene.esc()
        let again = try #require(scene.form)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        scene.window.makeFirstResponder(again.base)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.form === again)
        scene.window.makeFirstResponder(again.backButton)
        scene.key("\r", code: 36)
        #expect(scene.canvas.modal == nil)
    }

    @Test func `a button that cannot be pressed any more gives the keyboard away`() async throws {
        repository.change { $0.problems["feat/livre"] = .gitBusy }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        repository.change { $0.held = ["feat/nova", "feat/livre"] }
        scene.window.makeFirstResponder(form.confirmButton)
        scene.key("\r", code: 36)
        #expect(!form.confirmButton.isEnabled && scene.window.firstResponder === form.base)
        scene.click(form.backButton)

        scene.project.creator.open()
        scene.click(try #require(scene.form).existingButton)
        let list = try #require(scene.list)
        try #require(await waitUntil { list.state.isReady && !list.state.rows.isEmpty })
        scene.window.makeFirstResponder(list.confirmButton)
        scene.key("\r", code: 36)
        // On the other one, the same key again would give up.
        #expect(!list.confirmButton.isEnabled && scene.window.firstResponder === list)
        scene.key("\r", code: 36)
        #expect(scene.list === list)
        repository.change { $0.held = [] }
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "Git ocupado" })
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.canvas.dialog != nil && repository.made.isEmpty)
    }

    @Test func `a field has the shortcuts of any text`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        let editor = try scene.editor(form.branch)
        #expect(try scene.sendShortcut("a"))
        #expect(editor.selectedRange().length == 9)
        try await scene.nextTurn(editor)
        #expect(try scene.sendShortcut("x"))
        #expect(scene.clipboard.text == "feat/nova" && form.branch.text.isEmpty)
        #expect(form.state.name.isEmpty && form.state.problem?.field == .branch)
        // The form knows, though the field does not tell.
        try await scene.nextTurn(editor)
        #expect(try scene.sendShortcut("z"))
        #expect(form.state.name == "feat/nova" && form.state.problem == nil)
        try await scene.nextTurn(editor)
        #expect(try scene.sendShortcut("z", [.command, .shift]))
        #expect(form.state.name.isEmpty)
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `everything in the form and in the list fits, also with something wrong`(size: CGSize) async throws {
        let scene = try await start()
        scene.window.setContentSize(size)
        let form = try await scene.openForm()
        let content = try #require(form.scrollView.documentView)
        let branchLabel = try #require(content.subviews.compactMap { $0 as? TextLabel }.first { $0.text == "Nova branch" })
        for problem in [nil, .blankName, .branchMissing, .folderOccupied] as [WorktreeProblem?] {
            var state = form.state
            state.problem = FieldProblem(problem)
            form.show(state)
            scene.window.layoutIfNeeded()
            #expect(scene.canvas.bounds.insetBy(dx: 0, dy: 8).contains(form.card.frame))
            let shown = form.problem.isHidden ? form.help : form.problem
            func place(_ view: NSView) -> CGRect { form.card.convert(view.bounds, from: view) }
            let link = form.existingButton, label = link.label
            let linkBaseline = content.convert(CGPoint(x: 0, y: label.baseline), from: link).y
            #expect(abs(linkBaseline - branchLabel.baseline) < 0.01)
            #expect(place(label).maxX == place(form.branch).maxX)
            #expect(form.branch.frame.maxX == 529)
            let fields = [form.base, form.branch, form.folder, form.filesTitle, form.filesBox] as [NSView]
            for (above, below) in zip(fields, fields.dropFirst()) { #expect(place(above).maxY < place(below).minY) }
            #expect(fields.allSatisfy { !place($0).intersects(place(shown)) })
            #expect(form.title.frame.maxY < form.scrollView.frame.minY)
            #expect(form.scrollView.frame.maxY < form.confirmButton.frame.minY)
            #expect(form.card.bounds.contains(form.confirmButton.frame))
            #expect(form.backButton.frame.maxX < form.confirmButton.frame.minX)
            // In the smallest window the last lines are out of sight until the person gets to them.
            let isWhole = form.scrollView.contentView.bounds.contains(form.filesNote[1].frame)
            #expect(isWhole == (size == Metrics.window))
            // Whatever has the keyboard is in sight, and so is what is wrong.
            for view in [form.filesBox, form.base] as [NSView] {
                form.takeKeyboard(in: view === form.base ? .base : .files)
                #expect(form.scrollView.contentView.bounds.contains(view.frame), "\(view.frame)")
            }
        }
        scene.click(form.existingButton)
        let list = try #require(scene.list)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(list.card.frame))
        #expect(list.footer.frame.maxY < list.confirmButton.frame.minY)
        #expect(list.card.bounds.contains(list.confirmButton.frame) && list.card.bounds.contains(list.backButton.frame))
    }

    @Test func `in the smallest window the form fades at each edge that can still scroll`() async throws {
        let scene = try await start()
        scene.window.setContentSize(CGSize(width: 640, height: 480))
        let form = try await scene.openForm()
        scene.window.layoutIfNeeded()
        let scrollView = form.scrollView, clip = scrollView.contentView
        let content = try #require(scrollView.documentView)
        let top = form.topFade, bottom = form.bottomFade
        let title = form.title.frame, buttons = [form.backButton.frame, form.confirmButton.frame]
        #expect(form.card.bounds.size == CGSize(width: 558, height: 420))
        #expect(scrollView.frame.minY == 50 && scrollView.frame.height == 288 && scrollView.frame.maxY == 338)
        #expect(form.card.bounds.height - scrollView.frame.maxY == 82)
        #expect(title.maxY <= 50 && buttons.allSatisfy { $0.minY >= 338 })
        let topStrip = form.card.convert(top.bounds, from: top)
        let bottomStrip = form.card.convert(bottom.bounds, from: bottom)
        #expect(topStrip.minY == 50 && topStrip.height == 24)
        #expect(bottomStrip.minY == 314 && bottomStrip.height == 24)
        #expect(scrollView.hasVerticalScroller && scrollView.autohidesScrollers)
        #expect(scrollView.scrollerStyle == .overlay && !scrollView.hasHorizontalScroller)
        #expect(clip.bounds.minY == 0 && top.isHidden && !bottom.isHidden)
        #expect(!form.isInSight(form.filesTitle))

        let end = content.frame.height - clip.bounds.height
        try #require(end > 0)
        clip.scroll(to: CGPoint(x: 0, y: end / 2))
        #expect(!top.isHidden && !bottom.isHidden)
        clip.scroll(to: CGPoint(x: 0, y: end))
        #expect(!top.isHidden && bottom.isHidden)
        #expect(form.isInSight(form.filesTitle) && form.isInSight(form.filesNote[1]))
        #expect(form.title.frame == title && [form.backButton.frame, form.confirmButton.frame] == buttons)

        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        #expect(clip.bounds.minY == 0 && top.isHidden && bottom.isHidden)
        #expect(form.isInSight(form.base) && form.isInSight(form.filesNote[1]))
    }

    @Test func `in the smallest window the files keep their distance from what is below the folder`() async throws {
        let scene = try await start()
        scene.window.setContentSize(CGSize(width: 640, height: 480))
        let form = try await scene.openForm()
        scene.window.layoutIfNeeded()
        #expect(!form.help.isHidden && form.filesTitle.frame.minY - form.help.frame.maxY >= 8)

        var state = form.state
        state.problem = FieldProblem(.folderOccupied)
        try #require(state.problem?.field == .folder)
        form.show(state)
        scene.window.layoutIfNeeded()
        #expect(!form.problem.isHidden && form.filesTitle.frame.minY - form.problem.frame.maxY >= 8)
        #expect(form.filesTitle.frame.minY - form.help.frame.maxY >= 8)
    }

    // MARK: A branch that exists

    @Test func `a branch that nobody has gets a worktree, and the one of another goes to its area`() async throws {
        repository.change {
            $0.worktrees += [worktree("aberta"), worktree("sumida", folder: .missing), worktree("parada", .unfinished)]
            $0.others = [Branch(name: "x/longe", isInUse: true, worktree: "/longe"), Branch(name: "x/oculta", isInUse: true)]
        }
        let scene = try await start(), list = try await scene.openList()
        #expect(list.state.rows.map { WorktreePresentation.subtitle(of: $0.place) } == [
            "Já aberta  ·  Ir para a área", "Já aberta  ·  Ir para a área", "Já aberta em outra pasta", "Criação interrompida",
            "Disponível", "Disponível", "Já aberta em outra pasta", "Em uso  ·  Pasta não identificada",
        ])
        // The first one that serves.
        #expect(list.state.selected == "feat/livre" && list.state.confirm == "Abrir branch" && list.state.isReady)
        #expect(list.state.footer == .folder("~/worktrees/tmp/livre"))

        func press(_ key: Int) { scene.key(String(UnicodeScalar(key)!), [.function, .numericPad]) }
        for (branch, confirm, footer) in [
            ("feat/parada", "Nova branch", "/wt/parada"), ("feat/sumida", "Nova branch", "/wt/sumida"),
            ("feat/aberta", "Ir para a área", "/wt/aberta"),
        ] {
            press(NSUpArrowFunctionKey)
            #expect(list.state.selected == branch && list.state.confirm == confirm && list.state.footer == .folder(footer))
        }
        #expect(scene.announcements == [
            "feat/parada, Criação interrompida", "feat/sumida, Já aberta em outra pasta",
            "feat/aberta, Já aberta  ·  Ir para a área",
        ])
        scene.key("\r", code: 36)
        #expect(scene.canvas.modal == nil && scene.activeFolder == "/wt/aberta" && repository.made.isEmpty)

        let again = try await scene.openList()
        #expect(again.state.selected == "feat/aberta")
        for _ in 0..<3 { press(NSDownArrowFunctionKey) }
        try await scene.settle()
        #expect(again.state.selected == "feat/livre" && again.state.isReady)
        scene.key("\r", code: 36)
        #expect(await waitUntil { scene.activeFolder == home + "/worktrees/tmp/livre" })
        #expect(repository.made.map(\.start) == [.existing(branch: "feat/livre")])
        // It started nowhere: the branch was already there.
        #expect(scene.canvas.areaViews.allSatisfy { $0.originLabel.isHidden })
    }

    @Test func `the folder of a branch is told without what would hide its letters`() async throws {
        repository.change { $0.free = ["feat/li\u{202E}vre"] }
        #expect(try await start().openList().state.footer == .folder("~/worktrees/tmp/livre"))
    }

    @Test func `a branch with terminals says how many`() async throws {
        let scene = try await start()
        for count in 1...2 {
            scene.drawArea(CGRect(x: 20 + CGFloat(count) * 320, y: 100, width: 300, height: 200))
            try #require(await waitUntil { scene.canvas.frameViews.count == count })
        }
        let list = try await scene.openList()
        #expect(list.state.rows.first.map { WorktreePresentation.subtitle(of: $0.place) } == "Em uso  ·  2 terminais")
    }

    @Test func `without a free branch the list leads to a new one`() async throws {
        repository.change {
            $0.worktrees[0].branch = nil
            $0.free = []
            $0.others = [Branch(name: "x/oculta", isInUse: true)]
        }
        let scene = try await start(), list = try await scene.openList()
        #expect(list.state.selected == "x/oculta" && list.state.confirm == "Nova branch" && list.state.isReady)
        #expect(list.state.footer == .warning("Todas as branches estão em uso."))
        scene.click(list.confirmButton)
        #expect(scene.form != nil)
    }

    @Test func `a list that cannot be read may be asked for again, and one that was read stays`() async throws {
        repository.change { $0.isReadable = false }
        let scene = try await start(), list = try await scene.openList()
        #expect(list.state.content == .unreadable && list.state.confirm == "Nova branch")
        repository.change { $0.isReadable = true }
        list.model.onAction(.retry)
        #expect(await waitUntil { list.state.rows.count == 3 })
        repository.change { $0.isReadable = false }
        list.model.onAction(.retry)
        try await scene.settle()
        #expect(list.state.rows.count == 3)
        // X and Esc go back to the form, and not to the canvas.
        scene.esc()
        #expect(scene.form != nil)
    }

    @Test func `without the service the list says so, and asks for another one`() async throws {
        let scene = try await start()
        repository.change { $0.isReadable = false }
        let form = try await scene.openForm()
        try await scene.loseService(repository)
        scene.click(form.existingButton)
        let list = try #require(scene.list)
        #expect(await waitUntil { list.state.content == .unreadable })
        repository.change {
            $0.isReadable = true
            $0.isOffline = false
        }
        list.model.onAction(.retry)
        #expect(await waitUntil { list.state.rows.count == 3 })
        #expect(scene.list === list && scene.controller.connection.client != nil)
    }

    @Test(arguments: [.folderOccupied, .folderInvalid, .folderDenied] as [WorktreeProblem])
    func `a folder that does not serve a branch that exists gives way to another`(problem: WorktreeProblem) async throws {
        repository.change {
            $0.taken = [home + "/worktrees/tmp/livre", home + "/worktrees/tmp/feat-livre"]
            $0.problemOfTaken = problem
        }
        let scene = try await start(), list = try await scene.openList(), text = FieldProblem(problem)?.text ?? ""
        #expect(list.state.footer == .problem(text) && list.state.isReady && list.state.confirm == "Abrir branch")
        scene.key("\r", code: 36)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        var dialog = try #require(scene.canvas.dialog)
        #expect(dialog.titles == ["Voltar", "Escolher pasta…"] && repository.made.isEmpty)
        scene.click(dialog.cancelButton)
        try await scene.settle()
        #expect(scene.list?.state.selected == "feat/livre" && scene.list?.state.footer == .problem(text))

        scene.key("\r", code: 36)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        dialog = try #require(scene.canvas.dialog)
        scene.picker.answers = ["/Volumes/disco"]
        scene.click(dialog.confirmButton)
        // The same branch, and not a new one in the form.
        #expect(await waitUntil { scene.list?.state.footer == .folder("/Volumes/disco/livre") })
        try await scene.settle()
        #expect(scene.list?.state.selected == "feat/livre" && scene.list?.state.isReady == true)
        scene.key("\r", code: 36)
        #expect(await waitUntil { scene.activeFolder == "/Volumes/disco/livre" })
        #expect(repository.made.map(\.start) == [.existing(branch: "feat/livre")])
    }

    @Test func `a chosen branch that is gone leaves its place empty`() async throws {
        let scene = try await start(), list = try await scene.openList()
        try #require(list.state.selected == "feat/livre")
        repository.change {
            $0.free = ["fix/outra"]
            $0.problems["feat/livre"] = .branchMissing
        }
        scene.click(list.confirmButton)
        #expect(await waitUntil { list.state.rows.count == 2 })
        // Nobody chose the other one.
        #expect(list.state.selected == nil && repository.made.isEmpty && scene.list === list)
        #expect(list.state.footer == .problem("Essa branch não existe mais."))
    }

    // MARK: Files without a commit

    @Test(arguments: ["", "bad", "existing", "taken"])
    func theCountFollowsOnlyTheSource(evenWith name: String) async throws {
        repository.change {
            $0.worktrees.append(worktree("aberta"))
            $0.problems = ["bad": .invalidName, "existing": .branchExists]
            $0.taken = ["/taken"]
        }
        let scene = try await start(), form = try await scene.openForm()
        #expect(repository.counted == ["main"] && form.filesDetail.text == "3 arquivos de main, em ~")
        if name.isEmpty { scene.click(form.confirmButton) } else { try scene.write(name, in: form.branch) }
        if name == "taken" { try scene.write("/taken", in: form.folder) }
        try await scene.settle()
        #expect(form.state.problem != nil && repository.counted == ["main"])
        repository.change { $0.local = [("small", 1), ("large", LocalFilesPreview.fileLimit + 1)] }
        form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
        scene.click(form.base)
        try await scene.settle()
        #expect(repository.counted == ["main", "feat/aberta"] && repository.listed.isEmpty)
        #expect(form.filesDetail.text == "1 arquivo de feat/aberta, em /wt/aberta" && form.state.problem != nil)
        scene.click(form.filesBox)
        #expect(form.hasKeyboard(name == "taken" ? form.folder.field : form.branch.field) && repository.listed.isEmpty)
    }

    @Test func aLateCountDoesNotReplaceTheNewSource() async throws {
        repository.change {
            $0.worktrees.append(worktree("aberta"))
            $0.heldCounts = ["main"]
        }
        defer { repository.change { $0.heldCounts = [] } }
        let scene = try await start()
        scene.project.creator.open()
        let form = try #require(scene.form)
        try #require(await waitUntil { repository.counted == ["main"] && form.state.bases.count > 1 })
        #expect(form.filesDetail.text == "Contando…" && form.confirmButton.isEnabled)
        repository.change { $0.local = [] }
        form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
        scene.click(form.base)
        try await scene.settle()
        #expect(repository.cancelledCounts == ["main"])
        repository.change { $0.heldCounts = [] }
        try #require(await waitUntil { repository.state.withLock { $0.finishedCounts.last == "main" } })
        try await scene.settle()
        #expect(form.filesDetail.text == "Não há alterações disponíveis para copiar.")
        #expect(!form.filesBox.isEnabled && !form.filesButton.isEnabled && form.filesAction.isHidden)
        #expect(form.confirmButton.isEnabled && form.filesDetail.accessibilityValue() as? String == form.filesDetail.text)
    }

    @Test(arguments: ["close", "create", "disconnect", "project"])
    func aPendingCountDoesNotHoldTheFormOpen(_ action: String) async throws {
        repository.change { $0.heldCounts = ["main"] }
        defer { repository.change { $0.heldCounts = [] } }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        scene.project.creator.open()
        let form = try #require(scene.form)
        try #require(await waitUntil { repository.counted == ["main"] })
        try scene.write("feat/nova", in: form.branch)
        #expect(form.confirmButton.isEnabled && form.filesDetail.text == "Contando…")
        if action == "disconnect" {
            try await scene.loseService(repository)
            #expect(form.filesDetail.text == "Não foi possível contar os arquivos." && form.confirmButton.isEnabled)
            repository.change { $0.isOffline = false; $0.heldCounts = [] }
            scene.click(form.filesAction)
            #expect(await waitUntil { form.filesDetail.text == "3 arquivos de main, em ~" })
            return
        }
        if action == "create" {
            scene.click(form.confirmButton)
            try #require(await waitUntil { !scene.folders.isEmpty })
        } else if action == "project" {
            await scene.controller.enter(other.id)
        } else { scene.esc() }
        try #require(await waitUntil { repository.cancelledCounts == ["main"] && scene.form == nil })
        repository.change { $0.heldCounts = [] }
        try #require(await waitUntil { repository.state.withLock { $0.finishedCounts == ["main"] } })
        try await scene.settle()
        #expect(scene.form == nil && form.filesDetail.text == "Contando…")
    }

    @Test(arguments: [false, true])
    func aSelectionCanBeGivenUpWhenTheNewSourceHasNoChanges(afterRetry retry: Bool) async throws {
        repository.change { $0.worktrees.append(worktree("aberta")) }
        let scene = try await start(), form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        repository.change { $0.local = [] }
        if retry { repository.change { $0.countAnswer = .blocked(.reviewRequired) } }
        form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
        scene.click(form.base)
        try await scene.settle()
        if retry {
            #expect(form.filesDetail.text == "Não foi possível contar os arquivos.")
            try #require(form.filesAction.label.text == "Tentar de novo" && form.filesAction.accessibilityLabel() == "Tentar de novo")
            #expect(form.filesBox.isOn && !form.confirmButton.isEnabled)
            repository.change { $0.countAnswer = nil }
            scene.click(form.filesAction)
            try await scene.settle()
        }
        #expect(form.filesDetail.text == "Não há alterações disponíveis para copiar.")
        #expect(form.filesBox.isOn && form.filesBox.isEnabled && form.filesAction.isHidden)
        #expect(!form.confirmButton.isEnabled)
        scene.click(form.filesBox)
        #expect(!form.filesBox.isOn && !form.filesBox.isEnabled && form.confirmButton.isEnabled)
        scene.click(form.confirmButton)
        #expect(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied.isEmpty && repository.made.first?.origin == "feat/aberta")
    }

    @Test(arguments: [LocalFilesProblem.reviewRequired, .fileTooLarge, .selectionTooLarge])
    func aFailedCountNeverAsksForASelection(_ problem: LocalFilesProblem) async throws {
        repository.change { $0.countAnswer = .blocked(problem) }
        let scene = try await start(), form = try await scene.openForm()
        #expect(form.filesDetail.text == "Não foi possível contar os arquivos.")
        #expect(form.filesAction.label.text == "Tentar de novo" && form.confirmButton.isEnabled)
        repository.change { $0.countAnswer = nil }
        scene.click(form.filesAction)
        try await scene.settle()
        #expect(form.filesDetail.text == "3 arquivos de main, em ~" && form.filesAction.isHidden)
    }

    @Test func aFailedCountCanBeRetriedOrSkipped() async throws {
        repository.change { $0.countAnswer = .git(.other) }
        let scene = try await start(), form = try await scene.openForm()
        #expect(form.filesDetail.text == "Não foi possível contar os arquivos.")
        #expect(form.filesAction.label.text == "Tentar de novo" && form.filesAction.accessibilityLabel() == "Tentar de novo")
        for reason in [LocalFilesProblem.operationUnderway, .tooManyFiles] {
            repository.change { $0.countAnswer = .blocked(reason) }
            try #require(scene.window.makeFirstResponder(form.filesAction))
            scene.key("\r", code: 36)
            try await scene.settle()
            #expect(form.filesDetail.text == reason.text && form.confirmButton.isEnabled)
        }
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        scene.click(form.confirmButton)
        #expect(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.counted.count == 3 && repository.copied.isEmpty)
    }

    @Test(arguments: [Theme.light, .dark], [Metrics.window, Metrics.minWindow])
    func localFileDetailsFitTheForm(_ theme: Theme, _ size: CGSize) async throws {
        let scene = try await start()
        scene.window.setContentSize(size)
        let form = try await scene.openForm(), tokens = Tokens.of(theme)
        form.apply(theme)
        var state = form.state
        let source = String(repeating: "branch", count: 40) + ", em ~/" + String(repeating: "folder/", count: 80)
        state.files.count = .ready(3, source: source)
        state.files.choice = .on(count: 2)
        form.show(state)
        form.takeKeyboard(in: .files)
        let cardHeight = form.card.frame.height, top = form.filesNote[0].frame.minY
        #expect(form.filesDetail.accessibilityValue() as? String == "2 de 3 arquivos de " + source)
        #expect(form.filesDetail.toolTip == nil)
        #expect(form.filesDetail.naturalWidth > form.filesDetail.frame.width && !form.filesDetail.isHidden)
        #expect(form.filesDetail.frame.maxX < form.filesAction.frame.minX && form.isInSight(form.filesAction))
        #expect(form.filesAction.label.color == tokens.blue.ns && form.filesDetail.color == tokens.secondary.ns)
        #expect(form.filesAction.accessibilityLabel() == "Rever os 2 arquivos escolhidos")

        state.files = LocalFilesOption(count: .failed(LocalFilesProblem.operationUnderway.text))
        form.show(state)
        form.takeKeyboard(in: .files)
        #expect(form.filesDetail.isHidden)
        #expect(form.card.frame.height == cardHeight && form.filesNote[0].frame.minY > top)
        #expect(form.filesNote.allSatisfy(form.isInSight) && form.filesAction.label.color == tokens.blue.ns)
        state.files.count = .ready(0, source: source)
        form.show(state)
        form.layoutSubtreeIfNeeded()
        #expect(!form.filesDetail.isHidden)
        #expect(!form.filesBox.isEnabled && form.filesButton.label.color == tokens.buttonText.ns)
        #expect(form.filesButton.label.alphaValue == Surface.disabledOpacity)
        #expect(form.hasKeyboard(form.base))
    }

    @Test(arguments: [false, true])
    func cancellingTheListKeepsItsNewTotal(evenWhileCounting pending: Bool) async throws {
        if pending { repository.change { $0.heldCounts = ["main"] } }
        defer { repository.change { $0.heldCounts = [] } }
        let scene = try await start()
        scene.project.creator.open()
        let form = try #require(scene.form)
        try #require(await waitUntil { repository.counted == ["main"] })
        try scene.write("feat/nova", in: form.branch)
        if pending {
            await scene.project.creator.lookup?.value
            #expect(form.filesDetail.text == "Contando…")
        } else {
            try await scene.settle()
            #expect(form.filesDetail.text == "3 arquivos de main, em ~")
        }
        repository.change { $0.local = [("small", 1)] }
        scene.click(form.filesBox)
        let files = try #require(scene.files)
        try await scene.settle()
        #expect(files.state.files.count == 1)
        scene.click(files.backButton)
        let again = try #require(scene.form)
        #expect(again.filesDetail.text == "1 arquivo de main, em ~" && !again.filesBox.isOn)
        if pending {
            try #require(await waitUntil { repository.cancelledCounts == ["main"] })
            repository.change { $0.heldCounts = [] }
            try #require(await waitUntil { repository.state.withLock { $0.finishedCounts == ["main"] } })
        }
        try await scene.settle()
        #expect(again.filesDetail.text == "1 arquivo de main, em ~" && repository.counted == ["main"])
    }

    @Test func theListReplacesTheCountEvenAfterGivingUpTheSelection() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        repository.change { $0.local = [("small", 1), ("large", LocalFilesPreview.fileLimit + 1)] }
        scene.click(form.filesButton)
        try await scene.settle()
        let files = try #require(scene.files)
        let again = try await scene.choose(["small"], in: files)
        #expect(again.filesDetail.text == "1 de 1 arquivo de main, em ~")
        repository.change { $0.taken = [home + "/worktrees/tmp/nova"] }
        try scene.write("~/worktrees/tmp/nova", in: again.folder)
        try await scene.settle()
        #expect(again.folder.isWrong && again.filesDetail.text == "1 de 1 arquivo de main, em ~")
        scene.click(again.filesAction)
        #expect(again.hasKeyboard(again.folder.field) && scene.files == nil)
        scene.click(again.filesButton)
        #expect(!again.filesBox.isOn && again.filesDetail.text == "1 arquivo de main, em ~")
        #expect(repository.counted == ["main"] && repository.listed.count == 1)
    }

    @Test func `only the files that were chosen go with a new worktree`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        // Nothing goes unless the person says so.
        #expect(form.state.files.choice == .off && !form.filesBox.isOn && form.filesBox.isEnabled)
        #expect(form.filesDetail.text == "3 arquivos de main, em ~" && form.filesAction.isHidden)
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        #expect(repository.listed.isEmpty)

        scene.click(form.filesBox)
        let files = try #require(scene.files)
        #expect(scene.form == nil && scene.window.firstResponder === files && !files.confirmButton.isEnabled)
        try await scene.settle()
        #expect(files.state.source == "main" && files.state.target == "feat/nova" && files.state.picked.isEmpty)
        #expect(files.state.files.map(\.path) == ["README.md", "Sources/App.swift", "Tests/AppTests.swift"])
        #expect(files.footer.text == "0 de 3 arquivos selecionados" && files.confirmButton.isEnabled)

        let again = try await scene.choose(["README.md", "Tests/AppTests.swift"], in: files)
        #expect(files.footer.text == "2 de 3 arquivos selecionados" && scene.files == nil && repository.made.isEmpty)
        #expect(again.branch.text == "feat/nova" && again.filesBox.isOn && again.confirmButton.isEnabled)
        #expect(again.filesButton.label.text == "Incluir alterações sem commit")
        #expect(again.filesDetail.text == "2 de 3 arquivos de main, em ~" && again.filesAction.label.text == "Alterar…")
        #expect(scene.window.firstResponder === again.filesBox)

        // They are still there for whoever looks again, and giving up changes nothing.
        scene.click(again.filesAction)
        let second = try #require(scene.files)
        try await scene.settle()
        #expect(second.state.picked.count == 2 && repository.listed.count == 1)
        // Closed and opened again, with nothing changed and nothing asked of the service.
        scene.click(second.closeButton)
        scene.click(try #require(scene.form).filesAction)
        let third = try #require(scene.files)
        #expect(third.state == second.state && repository.listed.count == 1)
        third.model.onToggle(third.state.files[0].id)
        scene.esc()
        try await scene.settle()
        #expect(scene.form?.state.files.choice == .on(count: 2))

        scene.click(try #require(scene.form).confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied == [["README.md", "Tests/AppTests.swift"]] && repository.made == repository.listed)
        #expect(scene.canvas.modal == nil)
        // The next one starts without any.
        #expect(try await scene.openForm().state.files.choice == .off)
    }

    @Test func `with no file chosen it is a worktree as any other`() async throws {
        let scene = try await start(), files = try await scene.openFiles()
        let form = try await scene.choose([], in: files)
        #expect(form.state.files.choice == .off && !form.filesBox.isOn && form.confirmButton.isEnabled)
        scene.click(form.confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.made.map(\.branch) == ["feat/nova"] && repository.copied.isEmpty)
    }

    @Test(arguments: ["name", "folder", "base"])
    func `what was chosen for one worktree does not go with another`(change: String) async throws {
        repository.change { $0.worktrees.append(worktree("aberta")) }
        let scene = try await start(), files = try await scene.openFiles()
        let form = try await scene.choose(["README.md"], in: files)
        #expect(form.filesButton.label.text == "Incluir alterações sem commit")
        #expect(form.filesDetail.text == "1 de 3 arquivos de main, em ~")
        switch change {
        case "name": try scene.write("feat/outra", in: form.branch)
        case "folder": try scene.write("/outra", in: form.folder)
        default:
            form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
            scene.click(form.base)
            #expect(form.base.text == "feat/aberta")
        }
        try await scene.settle()
        let text = "A seleção precisa ser revista. Confira os arquivos novamente."
        #expect(form.state.files.choice == .review && form.filesDetail.text == text && !form.confirmButton.isEnabled)
        #expect(scene.announcements.filter { $0 == text }.count == 1)
        // Return in a field does not go around the button.
        try scene.editor(form.branch).doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await scene.settle()
        #expect(scene.form === form && repository.made.isEmpty)

        scene.click(form.filesAction)
        let again = try #require(scene.files)
        try await scene.settle()
        #expect(again.state.picked.isEmpty && repository.listed.count == 2 && repository.listed[0] != repository.listed[1])
        scene.click(again.backButton)
        let last = try #require(scene.form)
        #expect(last.state.files.choice == .review)
        // Giving them up is also an answer.
        scene.click(last.filesBox)
        try await scene.settle()
        #expect(last.state.files.choice == .off && last.confirmButton.isEnabled)
    }

    @Test(arguments: ["name", "folder", "base"])
    func `in the smallest window the warning about the files comes into sight`(change: String) async throws {
        repository.change { $0.worktrees.append(worktree("aberta")) }
        let scene = try await start()
        scene.window.setContentSize(Metrics.minWindow)
        let form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        // Whoever has the box sees all that is said of it.
        #expect(form.isInSight(form.filesBox) && form.filesNote.allSatisfy(form.isInSight))
        form.scrollView.contentView.scroll(to: .zero)
        #expect(!form.isInSight(form.filesMessage))
        switch change {
        case "name":
            try scene.write("feat/outra", in: form.branch)
            #expect(form.hasKeyboard(form.branch.field) && form.isInSight(form.branch))
        case "folder":
            try scene.write("/outra", in: form.folder)
            #expect(form.hasKeyboard(form.folder.field) && form.isInSight(form.folder))
        default:
            form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
            scene.click(form.base)
        }
        #expect(form.showsWarning && !form.confirmButton.isEnabled)
        try await scene.settle()
        #expect(form.showsWarning)
    }

    @Test(arguments: ["project", "failure"])
    func `a form that opens with files to look at again starts at them`(way: String) async throws {
        repository.change { $0.copyAnswer = LocalFilesOutcome(.failed(.other, leavesWorktree: true), phase: .copying) }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        scene.window.setContentSize(Metrics.minWindow)
        let before = try await scene.choose(["README.md"], in: try await scene.openFiles())
        if way == "project" {
            await scene.controller.enter(other.id)
            await scene.controller.enter(Scene.project)
            try await scene.settle()
            scene.project.creator.open()
        } else {
            scene.click(before.confirmButton)
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.click(try #require(scene.canvas.dialog).cancelButton)
        }
        let form = try #require(scene.form)
        #expect(form !== before && form.hasKeyboard(form.filesBox) && form.showsWarning)
        try await scene.settle()
        #expect(form.hasKeyboard(form.filesBox) && form.showsWarning)
    }

    /// Shorter than the window ever gets, where the branch and the warning do not fit together.
    @Test(arguments: ["Tab", "click", "button"])
    func `whoever types keeps the field in sight, and the warning waits for them to leave`(way: String) async throws {
        let scene = try await start(), form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        form.frame = CGRect(x: 0, y: 0, width: Metrics.minWindow.width, height: 400)
        form.needsLayout = true
        form.layoutSubtreeIfNeeded()
        form.scrollView.contentView.scroll(to: .zero)
        for branch in ["feat/outra", "feat/mais"] {
            try scene.write(branch, in: form.branch)
            try await scene.settle()
            #expect(form.state.warnsOfFiles && form.hasKeyboard(form.branch.field) && form.isInSight(form.branch))
            #expect(!form.showsWarning)
        }
        switch way {
        case "Tab":
            try scene.editor(form.branch).doCommand(by: #selector(NSResponder.insertTab(_:)))
            #expect(form.hasKeyboard(form.existingButton) && form.isInSight(form.existingButton))
            scene.key("\t", code: 48)
            #expect(form.showsWarning)
        case "click": scene.window.makeFirstResponder(form.folder.field)
        default: scene.window.makeFirstResponder(form.backButton)
        }
        #expect(await waitUntil { form.showsWarning })
        #expect(way == "button" || (form.hasKeyboard(form.folder.field) && form.isInSight(form.folder)))
    }

    @Test(arguments: [("\r", 36), ("\u{03}", 76), (" ", 49)] as [(String, UInt16)])
    func `a key that is still down does nothing in what comes next`(key: String, code: UInt16) async throws {
        let scene = try await start(), files = try await scene.openFiles()
        files.model.onToggle(files.state.files[0].id)
        for button in [files.confirmButton, files.backButton] {
            scene.window.makeFirstResponder(button)
            try scene.hold(key, code: code)
            #expect(scene.files === files)
        }
        scene.window.makeFirstResponder(files.confirmButton)
        scene.key(key, code: code)
        let form = try #require(scene.form)
        #expect(form.hasKeyboard(form.filesBox))
        try scene.hold(key, code: code)
        #expect(scene.form === form && form.state.files.choice == .on(count: 1))
        try await scene.settle()
        for button in [form.existingButton, form.filesAction, form.backButton, form.confirmButton] {
            try #require(scene.window.makeFirstResponder(button))
            try scene.hold(key, code: code)
        }
        try await scene.settle()
        #expect(scene.form === form && form.state.files.choice == .on(count: 1) && repository.made.isEmpty)
    }

    /// From the list, from the question about what went wrong, and after a key that is let go of.
    @Test func `Space held on a button that gives the keyboard to a field writes nothing there`() async throws {
        repository.change { $0.failure = .noSpace }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        func expectNothing() throws {
            let form = try #require(scene.form), field = form.branch.field
            try #require(form.hasKeyboard(field))
            for _ in 0..<3 { scene.key(" ", code: 49, isRepeat: true) }
            #expect(field.stringValue == "feat/nova" && scene.form === form)
        }
        scene.window.makeFirstResponder(form.existingButton)
        scene.key(" ", code: 49)
        let list = try #require(scene.list)
        scene.window.makeFirstResponder(list.backButton)
        scene.key(" ", code: 49)
        try expectNothing()

        let again = try #require(scene.form)
        try #require(await waitUntil { again.confirmButton.isEnabled })
        scene.window.makeFirstResponder(again.confirmButton)
        scene.key(" ", code: 49)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.window.makeFirstResponder(scene.canvas.dialog?.cancelButton)
        scene.key(" ", code: 49)
        try expectNothing()
        // It is the held one that does not count.
        let field = try #require(scene.form).branch.field
        scene.key("x")
        #expect(field.stringValue != "feat/nova")
    }

    @Test func `only a branch that a worktree has gives files`() async throws {
        let scene = try await start(), files = try await scene.openFiles()
        let form = try await scene.choose(["README.md"], in: files)
        form.openMenu = { menu, _ in menu.performActionForItem(at: 1) }
        scene.click(form.base)
        try await scene.settle()
        #expect(form.base.text == "feat/livre" && !form.state.files.isAvailable && !form.confirmButton.isEnabled)
        #expect(form.filesDetail.text == "A branch escolhida não tem uma worktree disponível." && !form.filesNote[1].isHidden)
        // The box still gives up what was chosen, and then there is nothing to do with it.
        #expect(form.filesBox.isEnabled && form.filesAction.isHidden)
        scene.click(form.filesBox)
        #expect(!form.filesBox.isOn && !form.filesBox.isEnabled && form.confirmButton.isEnabled)
        scene.click(form.filesBox)
        #expect(scene.form === form && repository.listed.count == 1)
        scene.click(form.confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied.isEmpty)
    }

    @Test func `without a good name there is nothing to look at files for`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        scene.click(form.filesBox)
        #expect(scene.form === form && form.state.problem?.text == "Dê um nome à nova branch.")
        #expect(form.hasKeyboard(form.branch.field) && repository.listed.isEmpty)
        // Somebody made that branch meanwhile.
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        repository.change { $0.problems["feat/nova"] = .branchExists }
        scene.click(form.filesBox)
        try #require(await waitUntil { scene.form != nil })
        let again = try #require(scene.form)
        #expect(again.branch.isWrong && again.hasKeyboard(again.branch.field) && again.branch.text == "feat/nova")
    }

    @Test func `a folder that gives way to another takes the files along, or asks for them again`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        repository.change { $0.taken = [home + "/worktrees/tmp/nova"] }
        scene.click(form.filesBox)
        let files = try #require(scene.files)
        try await scene.settle()
        #expect(scene.files === files && files.state.files.count == 3)
        #expect(repository.listed.map(\.folder) == [home + "/worktrees/tmp/nova", home + "/worktrees/tmp/feat-nova"])
        try await scene.choose(["README.md"], in: files)
        scene.click(try #require(scene.form).backButton)

        // Now it is only known when the worktree is asked for.
        repository.change { $0.taken = [] }
        let next = try await scene.choose(["README.md"], in: try await scene.openFiles(for: "feat/busca"))
        repository.change { $0.taken = [home + "/worktrees/tmp/busca"] }
        scene.click(next.confirmButton)
        #expect(await waitUntil { next.state.files.choice == .review })
        try await scene.settle()
        #expect(scene.form === next && next.folder.text == "~/worktrees/tmp/feat-busca" && repository.made.isEmpty)
    }

    @Test(arguments: [.reviewRequired, .operationUnderway, .selectionTooLarge] as [LocalFilesProblem])
    func `a list the service no longer takes comes again with the cause, and nothing is tried by itself`(
        problem: LocalFilesProblem
    ) async throws {
        repository.change { $0.copyAnswer = .refused(problem) }
        let scene = try await start(), files = try await scene.openFiles()
        scene.click(try await scene.choose(["README.md"], in: files).confirmButton)
        try #require(await waitUntil { scene.files != nil })
        let again = try #require(scene.files)
        try await scene.settle()
        #expect(again.footer.text == problem.text && again.state.picked.isEmpty && again.state.files.count == 3)
        #expect(scene.announcements.contains(problem.text) && repository.listed.count == 2 && repository.made.count == 1)
        #expect(scene.preparing == nil && scene.folders.isEmpty)

        repository.change { $0.copyAnswer = nil }
        again.model.onToggle(again.state.files[1].id)
        #expect(again.footer.text == "1 de 3 arquivos selecionados")
        scene.click(again.confirmButton)
        let form = try #require(scene.form)
        try await scene.settle()
        #expect(form.branch.text == "feat/nova" && repository.made.count == 1)
        scene.click(form.confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied == [["Sources/App.swift"]])
    }

    @Test(arguments: [
        (.copying, .noSpace, nil, "Espaço insuficiente"), (.copying, .other, .unsafeIndex, "Cópia interrompida"),
        (.unlocking, .other, nil, "Criação interrompida"),
    ] as [(LocalFilesOutcome.Phase, WorktreeProblem, LocalFilesProblem?, String)])
    func `a copy that ends halfway shows its folder, and its list does not serve again`(
        phase: LocalFilesOutcome.Phase, problem: WorktreeProblem, files: LocalFilesProblem?, title: String
    ) async throws {
        repository.change {
            $0.copyAnswer = LocalFilesOutcome(.failed(problem, leavesWorktree: true), phase: phase, problem: files)
        }
        let scene = try await start(), list = try await scene.openFiles(), readings = repository.readings
        scene.click(try await scene.choose(["README.md"], in: list).confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == title && dialog.titles == ["Voltar", "Rever arquivos"])
        #expect(await waitUntil { repository.readings > readings })
        scene.click(dialog.confirmButton)
        #expect(scene.revealedFolders == [home + "/worktrees/tmp/nova"] && scene.canvas.modal == nil)
        let form = try await scene.openForm()
        #expect(form.branch.text == "feat/nova" && form.state.files.choice == .review && !form.confirmButton.isEnabled)
        #expect(repository.made.count == 1)
    }

    @Test func `without an answer nobody says that it was made, nor asks for it again`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start(), files = try await scene.openFiles()
        scene.click(try await scene.choose(["README.md"], in: files).confirmButton)
        try #require(await waitUntil { repository.made.count == 1 })
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.text.text == "Não foi possível confirmar a criação." && dialog.titles == ["Voltar"])
        scene.click(dialog.buttons[0])
        #expect(scene.form?.state.files.choice == .review && repository.made.count == 1 && scene.folders.isEmpty)
    }

    @Test func `the files of a list that was left do not come to another`() async throws {
        repository.change { $0.holdsLocal = true }
        let scene = try await start()
        scene.controller.environment.openingDelay = .zero
        let form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        scene.click(form.filesBox)
        let first = try #require(scene.files)
        try #require(await waitUntil { first.state.content == .loading && repository.listed.count == 1 })
        #expect(first.state.message == "Lendo alterações locais…" && !first.confirmButton.isEnabled)
        #expect(scene.announcements.last == "Lendo alterações locais…")
        scene.esc()
        // The service stops looking at them.
        #expect(await waitUntil { repository.cancelledLists == 1 })
        let again = try #require(scene.form)
        try scene.write("feat/outra", in: again.branch)
        scene.click(again.filesBox)
        let second = try #require(scene.files)
        try #require(await waitUntil { repository.listed.count == 2 })
        repository.change { $0.holdsLocal = false }
        try await scene.settle()
        #expect(second.state.target == "feat/outra" && second.state.files.count == 3 && first.state.files.isEmpty)
        scene.click(try await scene.choose(["README.md"], in: second).confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied.count == 1 && repository.made.map(\.branch) == ["feat/outra"])

        // Nor to a canvas that nothing covers any more.
        repository.change { $0.holdsLocal = true }
        let last = try await scene.openForm()
        try scene.write("feat/ultima", in: last.branch)
        try await scene.settle()
        scene.click(last.filesBox)
        try #require(await waitUntil { repository.listed.count == 3 })
        scene.esc()
        scene.esc()
        #expect(scene.canvas.modal == nil)
        let announced = scene.announcements.count
        repository.change { $0.holdsLocal = false }
        try await scene.settle()
        #expect(scene.canvas.modal == nil && scene.announcements.count == announced)
        #expect(try await scene.openForm().state.files.choice == .off)
    }

    @Test(arguments: ["X", "Esc", "Cancelar", "project", "area"])
    func `closing the form without a worktree lets go of the list`(way: String) async throws {
        repository.change { $0.worktrees.append(worktree("aberta")) }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        let form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        // Only the files closed, and the form still needs them.
        #expect(repository.keepsList && repository.cancelledLists == 0)
        switch way {
        case "X": form.closeButton.onClick?()
        case "Esc": scene.esc()
        case "Cancelar": scene.click(form.backButton)
        case "project": await scene.controller.enter(other.id)
        default:
            scene.click(form.existingButton)
            let list = try #require(scene.list)
            try await scene.settle()
            #expect(repository.cancelledLists == 0)
            scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad])
            #expect(list.state.selected == "feat/aberta")
            scene.click(list.confirmButton)
        }
        #expect(scene.canvas.modal == nil)
        #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList })
        try await scene.settle()
        #expect(scene.canvas.modal == nil && repository.cancelledLists == 1 && repository.made.isEmpty)
        guard way == "project" else { return }
        // What was chosen went with the list, and the form says so.
        await scene.controller.enter(Scene.project)
        try await scene.settle()
        let again = try await scene.openForm()
        #expect(again.branch.text == "feat/nova" && again.state.files.choice == .review && !again.confirmButton.isEnabled)
    }

    @Test func `closing only the files keeps the list, and the form lets go of it without anything chosen`() async throws {
        let scene = try await start(), files = try await scene.openFiles()
        scene.esc()
        try await scene.settle()
        #expect(scene.form != nil && files.state.picked.isEmpty && repository.keepsList && repository.cancelledLists == 0)
        scene.esc()
        #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList } && scene.canvas.modal == nil)
    }

    @Test(arguments: [false, true])
    func `giving up the files lets go of the list, also of one for another name`(renamed: Bool) async throws {
        let scene = try await start(), form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        if renamed {
            try scene.write("feat/outra", in: form.branch)
            try await scene.settle()
            // They still serve if the name comes back.
            #expect(form.state.files.choice == .review && repository.cancelledLists == 0)
        }
        scene.click(form.filesBox)
        #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList })
        #expect(scene.form === form && form.state.files.choice == .off)
        scene.click(form.backButton)
        try await scene.settle()
        #expect(repository.cancelledLists == 1)
    }

    /// The answer is already in the window when the person leaves, and there is no wait to cancel.
    @Test func `a list that comes after the form closed is let go of`() async throws {
        repository.change { $0.holdsLocal = true }
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        scene.click(form.filesBox)
        try #require(await waitUntil { repository.listed.count == 1 })
        /// Nothing else runs in the main thread meanwhile.
        func leaveWithTheAnswerOnItsWay() {
            repository.change { $0.holdsLocal = false }
            for _ in 0..<1000 where !repository.keepsList { usleep(5000) }
            usleep(200_000)
            scene.esc()
            scene.esc()
        }
        leaveWithTheAnswerOnItsWay()
        #expect(scene.canvas.modal == nil)
        #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList })
        try await scene.settle()
        #expect(scene.canvas.modal == nil && repository.cancelledLists == 1)
    }

    @Test func `a worktree that is being made with files does not lose them`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start(), form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        scene.click(form.confirmButton)
        try #require(await waitUntil { repository.made.count == 1 && scene.canvas.modal == nil })
        // Neither does the form of another one, which has no list, take it away.
        scene.click(try await scene.openForm().backButton)
        try await scene.settle()
        #expect(repository.keepsList && repository.cancelledLists == 0)
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied == [["README.md"]] && repository.cancelledLists == 0)
    }

    @Test func `a worktree made without the files that were listed lets go of them`() async throws {
        let scene = try await start(), form = try await scene.choose([], in: try await scene.openFiles())
        #expect(repository.keepsList && repository.cancelledLists == 0)
        scene.click(form.confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList } && repository.copied.isEmpty)
    }

    /// Nothing was made yet, and the question leads back to the form.
    @Test(arguments: [true, false])
    func `a question before anything is made keeps the list while the person may come back`(comesBack: Bool) async throws {
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        let form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        repository.change { $0.problems["feat/nova"] = .gitBusy }
        scene.click(form.confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        try await scene.settle()
        #expect(repository.keepsList && repository.cancelledLists == 0 && repository.made.isEmpty)
        guard comesBack else {
            await scene.controller.enter(other.id)
            #expect(await waitUntil { repository.cancelledLists == 1 && !repository.keepsList })
            return
        }
        repository.change { $0.problems = [:] }
        scene.click(try #require(scene.canvas.dialog).cancelButton)
        let again = try #require(scene.form)
        try await scene.settle()
        #expect(again.state.files.choice == .on(count: 1) && again.confirmButton.isEnabled)
        scene.click(again.confirmButton)
        try #require(await waitUntil { !scene.folders.isEmpty })
        #expect(repository.copied == [["README.md"]] && repository.cancelledLists == 0)
    }

    @Test func `without the service nobody hears that the list could not be let go of`() async throws {
        let scene = try await start(), form = try await scene.choose(["README.md"], in: try await scene.openFiles())
        try await scene.loseService(repository)
        let announced = scene.announcements.count
        scene.click(form.backButton)
        #expect(scene.canvas.modal == nil && scene.announcements.count == announced && repository.cancelledLists == 0)
    }

    @Test func `files that cannot be listed say why, and are asked for again when it may help`() async throws {
        repository.change { $0.localAnswer = .blocked(.operationUnderway) }
        let scene = try await start(), files = try await scene.openFiles()
        #expect(files.state.message == "Conclua a operação do Git e resolva os conflitos antes de copiar.")
        #expect(files.state.canRetry && !files.confirmButton.isEnabled && files.footer.isHidden)
        #expect(scene.announcements.last == files.state.message)
        repository.change { $0.localAnswer = nil }
        scene.key("\r", code: 36)
        for _ in 0..<3 { scene.key("\r", code: 36, isRepeat: true) }
        try await scene.settle()
        #expect(files.state.files.count == 3 && repository.listed.count == 2 && scene.files === files)
        scene.esc()

        repository.change { $0.localAnswer = .blocked(.tooManyFiles) }
        scene.click(try #require(scene.form).filesBox)
        let again = try #require(scene.files)
        try await scene.settle()
        #expect(again.state.message == "Há arquivos demais para conferir com segurança." && !again.state.canRetry)
        scene.key("\r", code: 36)
        try await scene.settle()
        #expect(repository.listed.count == 3 && scene.files === again)
    }

    @Test func `without the service the files are asked for again when it is back`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        try await scene.loseService(repository)
        scene.click(form.filesBox)
        let files = try #require(scene.files)
        #expect(await waitUntil { files.state.canRetry })
        #expect(files.state.message == "Não foi possível conferir os arquivos com segurança.")
        repository.change { $0.isOffline = false }
        files.model.onRetry()
        #expect(await waitUntil { files.state.files.count == 3 })
        #expect(scene.files === files)
    }

    @Test func `the box of the files answers to the keyboard, once for each press`() async throws {
        let scene = try await start(), form = try await scene.openForm()
        try scene.write("feat/nova", in: form.branch)
        try await scene.settle()
        scene.window.makeFirstResponder(form.filesBox)
        #expect(form.filesBox.isAccessibilityFocused() && form.filesBox.accessibilityValue() as? NSNumber == 0)
        scene.key(" ")
        let files = try #require(scene.files)
        try await scene.settle()
        // Still down, it does not choose the first one.
        for _ in 0..<3 { scene.key(" ", isRepeat: true) }
        #expect(files.state.picked.isEmpty)
        scene.key(" ")
        for _ in 0..<3 { scene.key(" ", isRepeat: true) }
        #expect(files.state.picked == [files.state.files[0].id])
        #expect(scene.announcements.last == "README.md, marcado. 1 de 3 arquivos selecionados")
        // Return is for the button, and not for the list.
        scene.key("\r", code: 36)
        #expect(scene.files === files)
        scene.window.makeFirstResponder(files.confirmButton)
        scene.key("\r", code: 36)
        let again = try #require(scene.form)
        try await scene.settle()
        #expect(scene.window.firstResponder === again.filesBox && again.filesBox.accessibilityValue() as? NSNumber == 1)
        // Nobody pressed Tab in this form yet.
        #expect(again.filesBox.focusOutline.isHidden)
        // With files, their number is one more place to stop.
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === again.filesAction)
        #expect(again.filesAction.accessibilityLabel() == "Rever o arquivo escolhido")
        scene.key("\u{19}", code: 48)
        #expect(scene.window.firstResponder === again.filesBox && !again.filesBox.focusOutline.isHidden)
        scene.key(" ")
        #expect(again.state.files.choice == .off && scene.form === again)
    }

    // MARK: What goes wrong

    @Test func `a failure tells what happened, reads the list again and goes back to what was filled in`() async throws {
        repository.change { $0.failure = .noSpace }
        let scene = try await start()
        try await scene.ask(for: "feat/nova")
        try #require(await waitUntil { scene.canvas.dialog != nil })
        var dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == "Espaço insuficiente" && dialog.titles == ["Voltar", "Rever destino"])
        #expect(dialog.text.text == "Confira a pasta de destino antes de tentar novamente." && dialog.secondary.text.isEmpty)
        #expect(scene.folders.isEmpty && scene.preparing == nil && scene.canvas.worktreeBar.label == "main")
        let readings = repository.readings
        scene.click(dialog.confirmButton)
        #expect(scene.revealedFolders.isEmpty)

        // The next one comes with everything in it.
        var form = try #require(scene.form)
        try await scene.settle()
        #expect(form.hasKeyboard(form.folder.field))
        #expect(form.branch.text == "feat/nova" && form.confirmButton.isEnabled)
        repository.change { $0.failure = .denied }
        scene.click(form.confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        dialog = try #require(scene.canvas.dialog)
        try await scene.settle()
        #expect(repository.readings > readings)
        scene.click(dialog.confirmButton)
        form = try #require(scene.form)
        #expect(form.branch.text == "feat/nova" && scene.window.firstResponder === form.folder.field.currentEditor())

        // A taken folder has another one chosen at once.
        try await scene.settle()
        repository.change { $0.failure = .folderOccupied }
        scene.picker.answers = ["/Volumes/disco"]
        scene.click(form.confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.dialog?.title.text == "Pasta de destino ocupada")
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        #expect(await waitUntil { scene.form?.folder.text == "/Volumes/disco/nova" })

        // What a field can put right goes to that field.
        try await scene.settle()
        repository.change {
            $0.failure = .branchExists
            $0.holdsMaking = true
        }
        scene.click(try #require(scene.form).confirmButton)
        try #require(await waitUntil { repository.made.count == 4 })
        repository.change {
            $0.problems["feat/nova"] = .branchExists
            $0.holdsMaking = false
        }
        #expect(await waitUntil { scene.form?.branch.isWrong == true })
    }

    @Test func `a branch that exists goes back to the list, or to the form to change the folder`() async throws {
        repository.change { $0.failure = .other }
        let scene = try await start()
        scene.click(try await scene.openList().confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.click(try #require(scene.canvas.dialog).cancelButton)
        #expect(scene.list?.state.selected == "feat/livre")
        try await scene.settle()
        scene.click(try #require(scene.list).confirmButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        #expect(scene.form?.folder.text == "~/worktrees/tmp/livre")
    }

    @Test func `one at a time, and the second waits for the person`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start()
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { repository.made.count == 1 })
        try await scene.ask(for: "feat/b")
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.dialog?.title.text == "Git ocupado" && repository.made.count == 1)
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !scene.folders.isEmpty })
        // The first one ended well, and the question about the second is still there.
        #expect(scene.canvas.dialog != nil && scene.folders == [home + "/worktrees/tmp/a"])
        scene.click(try #require(scene.canvas.dialog).cancelButton)
        #expect(scene.form?.branch.text == "feat/b")
    }

    @Test func `whoever goes to another area stays there, and hears of a failure`() async throws {
        repository.change {
            $0.holdsMaking = true
            $0.worktrees.append(worktree("aberta"))
        }
        let scene = try await start()
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { scene.preparing != nil })
        let place = try #require(scene.preparing).areaFrame
        scene.project.choose(worktree("aberta"))
        #expect(scene.canvas.worktreeBar.label == "feat/aberta" && scene.preparing?.isHighlighted == false)
        // It does not go where the other one will be.
        let another = try #require(scene.controller.document.areas.first)
        #expect(another.frame.minX > place.maxX)
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { scene.folders.count == 2 })
        #expect(scene.activeFolder == "/wt/aberta" && scene.preparing == nil)
        #expect(scene.controller.document.areas.map(\.frame) == [another.frame, place])

        // What went wrong waits for the form of another one to leave.
        repository.change {
            $0.holdsMaking = true
            $0.failure = .tooSlow
        }
        try await scene.ask(for: "feat/b")
        try #require(await waitUntil { repository.made.count == 2 })
        let form = try await scene.openForm()
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { scene.preparing == nil })
        try await scene.settle()
        #expect(scene.form === form)
        scene.click(form.backButton)
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "A worktree não foi criada" })
    }

    @Test func `in another project nothing of it shows, and all of it is there on the way back`() async throws {
        repository.change {
            $0.holdsMaking = true
            $0.failure = .tooSlow
        }
        let other = Workspace(id: UUID(), folder: "/other")
        let scene = try await start([Workspace(id: Scene.project, folder: home), other])
        let creator = scene.project.creator
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { repository.made.count == 1 })
        await scene.controller.enter(other.id)
        try await scene.settle()
        #expect(scene.preparing == nil)
        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !creator.isMaking })
        try await scene.settle()
        #expect(scene.canvas.modal == nil)
        await scene.controller.enter(Scene.project)
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "A worktree não foi criada" })
        #expect(scene.preparing == nil)
    }

    @Test func `a failure on the way out waits until the person stays`() async throws {
        repository.change {
            $0.holdsMaking = true
            $0.failure = .tooSlow
        }
        let scene = try await start(), creator = scene.project.creator
        scene.drawArea()
        try #require(await waitUntil { scene.service.shells.count == 1 && scene.canvas.frameViews.count == 1 })
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { repository.made.count == 1 })
        // The second time, the question about the failure is already there.
        for _ in 0..<2 {
            let quitting = Task { await scene.controller.quit() }
            try #require(await waitUntil { scene.canvas.dialog?.title.text == "Encerrar o Nexo?" })
            repository.change { $0.holdsMaking = false }
            try #require(await waitUntil { !creator.isMaking })
            try await scene.settle()
            #expect(scene.canvas.dialog?.title.text == "Encerrar o Nexo?")
            scene.esc()
            #expect(await quitting.value == false)
            #expect(await waitUntil { scene.canvas.dialog?.title.text == "A worktree não foi criada" })
        }
    }

    /// ⌘Q takes the form of another one away, and for a moment nothing is over the canvas.
    @Test func `a failure that goes to a field also waits until the person stays`() async throws {
        repository.change {
            $0.holdsMaking = true
            $0.failure = .branchExists
        }
        let scene = try await start(), creator = scene.project.creator
        scene.drawArea()
        try #require(await waitUntil { scene.service.shells.count == 1 && scene.canvas.frameViews.count == 1 })
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { repository.made.count == 1 })
        try scene.write("feat/b", in: try await scene.openForm().branch)
        repository.change {
            $0.problems["feat/a"] = .branchExists
            $0.holdsMaking = false
        }
        try #require(await waitUntil { !creator.isMaking })
        let quitting = Task { await scene.controller.quit() }
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "Encerrar o Nexo?" })
        scene.esc()
        #expect(await quitting.value == false)
        #expect(await waitUntil { scene.form?.branch.text == "feat/a" && scene.form?.branch.isWrong == true })
    }

    @Test func `a service that ends halfway leaves a worktree to look at`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start()
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { repository.made.count == 1 })
        let readings = repository.readings
        scene.service.crash()
        #expect(await waitUntil { scene.canvas.dialog?.title.text == "A worktree não foi criada" })
        // The list is read as soon as there is somebody to ask.
        #expect(await waitUntil { repository.readings > readings })
        #expect(scene.preparing == nil && scene.folders.isEmpty)
    }

    // MARK: While it is being made

    @Test func `no terminal opens in an area whose worktree is not ready`() async throws {
        repository.change { $0.holdsMaking = true }
        let scene = try await start()
        try await scene.ask(for: "feat/a")
        try #require(await waitUntil { scene.preparing != nil })
        let frame = scene.canvas.shown(try #require(scene.preparing).areaFrame)
        try #require(scene.canvas.desk.contains(frame))
        scene.drawArea(frame.insetBy(dx: 60, dy: 60))
        try await scene.settle()
        #expect(scene.canvas.preview == nil && scene.canvas.frameViews.isEmpty && scene.service.shells.isEmpty)
        #expect(scene.preparing?.statusLabel.isHidden == false)
        scene.esc()

        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { !scene.folders.isEmpty })
        scene.drawArea(frame.insetBy(dx: 60, dy: 60))
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
    }

    /// The terminal of the one that left stays with it, and the new one has the same folder and the same name.
    @Test func `a worktree that left and one that comes to its folder have nothing of each other`() async throws {
        let left = Worktree(path: home + "/worktrees/tmp/volta", branch: "feat/volta", commit: commit, identity: "antiga@1")
        let empty = worktree("vazia")
        repository.change {
            $0.holdsMaking = true
            $0.worktrees += [left, empty]
        }
        let scene = try await start()
        scene.project.choose(left)
        scene.drawArea(scene.canvas.shown(try #require(scene.canvas.areaViews.first).areaFrame).insetBy(dx: 60, dy: 60))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        scene.project.choose(empty)
        repository.change { $0.worktrees.removeAll { $0 == left } }
        try await scene.ask(for: "feat/volta")
        try #require(await waitUntil { scene.preparing != nil })
        let place = try #require(scene.preparing).areaFrame, old = try #require(scene.controller.document.nodes.first?.area)
        #expect(scene.folders == [left.path, empty.path])

        // The area that was in use leaves meanwhile, and the new one stays where it was shown.
        repository.change { $0.worktrees.removeAll { $0 == empty } }
        scene.project.worktrees.readAnew()
        try #require(await waitUntil { scene.folders == [left.path] })
        #expect(scene.preparing?.areaFrame == place && scene.preparing?.isHighlighted == true)
        #expect(scene.canvas.worktreeBar.label == "feat/volta" && scene.project.activeWorktreeLabel == "feat/volta")

        repository.change { $0.holdsMaking = false }
        try #require(await waitUntil { scene.folders == [left.path, left.path] })
        try await scene.settle()
        let areas = scene.controller.document.areas, new = try #require(areas.last)
        #expect(areas.map(\.identity) == ["antiga@1", "feat/volta@1"] && new.frame == place)
        #expect(scene.controller.document.activeArea == new.id && scene.controller.document.nodes.map(\.area) == [old])
        scene.drawArea(scene.canvas.shown(place).insetBy(dx: 60, dy: 60))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.controller.document.nodes.map(\.area) == [old, new.id])
    }

    @Test func `the list looks again by itself until nothing is being made`() async throws {
        repository.change { $0.worktrees += [worktree("a", .underway), worktree("b", .unfinished)] }
        let scene = try await start()
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel).model
        #expect(panel.worktrees.map { WorktreePresentation.subtitle(of: $0, isOnly: false) }.dropLast() == [
            "Preparando…  ·  a", "Criação interrompida  ·  b",
        ])
        // Neither gets an area.
        for worktree in panel.worktrees.dropLast() { panel.select(worktree) }
        scene.project.choose(panel.worktrees[0])
        #expect(scene.canvas.worktreePanel != nil && scene.folders.isEmpty)

        let readings = repository.readings
        #expect(await waitUntil { repository.readings > readings + 2 })
        repository.change { $0.worktrees[1].creation = .done }
        #expect(await waitUntil { panel.worktrees[0].creation == .done })
        try await scene.settle()
        #expect(!scene.project.worktrees.looksAgain)
    }

    @Test func `the list stops looking when Git fails, and when the window leaves`() async throws {
        repository.change { $0.worktrees.append(worktree("a", .underway)) }
        let scene = try await start(), worktrees = scene.project.worktrees
        repository.change { $0.isListReadable = false }
        try #require(await waitUntil { !worktrees.looksAgain && !worktrees.isReading })
        // The good list stays, with one that is still being made.
        guard case .repository(let listed, _)? = worktrees.report else { throw NexoError.invalidResponse }
        #expect(listed.last?.creation == .underway)

        repository.change { $0.isListReadable = true }
        worktrees.refresh()
        try #require(await waitUntil { worktrees.looksAgain })
        scene.controller.shutDown()
        #expect(!worktrees.looksAgain && !worktrees.isReading)
    }
}
