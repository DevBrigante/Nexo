import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

private let commitA = String(repeating: "a1", count: 20)
private let commitB = String(repeating: "b2", count: 20)
private let commitBase = String(repeating: "c3", count: 20)
private let homePath = "/private/tmp"

private final class CompareStub: Sendable {
    private struct State {
        var worktrees: [String: WorktreeReport] = [:]
        var compareReport: WorktreeCompareReport = .problem(.failed)
        var summaries: [String: WorktreeDiffSummaryReport] = [:]
        var compareRequests: [WorktreeCompareRequest] = []
        var summaryRequests: [WorktreeCompareRequest] = []
        var holdsCompare = false
    }

    private let state = Mutex(State())

    func setWorktrees(_ report: WorktreeReport, for folder: String) {
        state.withLock { $0.worktrees[folder] = report }
    }

    func setCompare(_ report: WorktreeCompareReport) {
        state.withLock { $0.compareReport = report }
    }

    func setSummary(_ report: WorktreeDiffSummaryReport, for sourcePath: String) {
        state.withLock { $0.summaries[sourcePath] = report }
    }

    var holdsCompare: Bool {
        get { state.withLock { $0.holdsCompare } }
        set { state.withLock { $0.holdsCompare = newValue } }
    }

    var compareRequests: [WorktreeCompareRequest] { state.withLock { $0.compareRequests } }
    var summaryRequests: [WorktreeCompareRequest] { state.withLock { $0.summaryRequests } }

    func service() -> TestService {
        TestService(
            inspectFolder: { folder, _ in
                .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] folder in
                state.withLock { $0.worktrees[folder] ?? .noRepository }
            },
            comparer: WorktreeComparer(
                compare: { [self] request in
                    state.withLock { $0.compareRequests.append(request) }
                    while holdsCompare { try? await Task.sleep(for: .milliseconds(10)) }
                    return state.withLock { $0.compareReport }
                },
                summary: { [self] request in
                    state.withLock { $0.summaryRequests.append(request) }
                    return state.withLock { $0.summaries[request.sourcePath] ?? .unavailable }
                }
            )
        )
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var compareModal: WorktreeCompareView? { canvas.modal as? WorktreeCompareView }
    func settleReadings() async throws { try #require(await waitUntil { !self.project.worktrees.isReading }) }
    func downArrow() { key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125) }
    func upArrow() { key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126) }
    func tab(_ shift: Bool = false) { key(shift ? "\u{19}" : "\t", shift ? [.shift] : [], code: 48) }
    func pressReturn(repeat isRepeat: Bool = false) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: isRepeat, keyCode: 36
        ) else { return }
        window.sendEvent(event)
    }
    func pressEsc(repeat isRepeat: Bool = false) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: isRepeat, keyCode: 53
        ) else { return }
        window.sendEvent(event)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeCompareViewTests {
    @Test func `compare button enablement matches main, detached, unfinished and linked worktrees`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commitA)
        let detached = Worktree(path: "/wt/timeout", branch: nil, commit: commitA)
        let preparing = Worktree(path: "/wt/prep", branch: "feat/prep", commit: commitA, creation: .underway)
        let unfinished = Worktree(path: "/wt/broken", branch: "feat/broken", commit: commitA, creation: .unfinished)
        stub.setWorktrees(.repository([main, linked, detached, preparing, unfinished], .complete), for: homePath)
        stub.setSummary(.summary(WorktreeDiffSummary(files: 2, addedLines: 24, removedLines: 8)), for: linked.path)

        let scene = Scene(service: stub.service())
        await scene.controller.start()
        try await scene.settleReadings()

        // Summary arrives asynchronously after worktree list, updates row subtitle and area label.
        try #require(await waitUntil { scene.project.worktreeSummaries[linked.path] != nil })
        #expect(WorktreePresentation.subtitle(
            of: linked, isOnly: false, summary: scene.project.worktreeSummaries[linked.path]
        ) == "2 arquivos alterados   +24  \u{2212}8")
        #expect(WorktreePresentation.subtitle(
            of: linked, isOnly: false, summary: WorktreeDiffSummary(files: 1, addedLines: 3, removedLines: 0)
        ) == "1 arquivo alterado   +3  \u{2212}0")

        // Area label shows `+24  −8` once the area has a terminal.
        scene.project.choose(linked)
        _ = try await scene.open(at: 80, 120)
        let areaID = try #require(scene.controller.document.areas.first(where: { $0.folder == linked.path })?.id)
        let areaView = try #require(scene.canvas.areaViews.first(where: { $0.areaID == areaID }))
        #expect(!areaView.diffLabel.isHidden && areaView.diffLabel.text == "+24  \u{2212}8")

        // Check enablement rules in the panel.
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        #expect(panel.model.selectedPath == linked.path)
        #expect(panel.model.canCompareSelected)
        #expect(panel.model.focusOrder.contains(.compare))

        // Main worktree, detached HEAD, underway and unfinished are all unavailable.
        #expect(!scene.project.canCompare(main))
        #expect(!scene.project.canCompare(detached))
        #expect(!scene.project.canCompare(preparing))
        #expect(!scene.project.canCompare(unfinished))

        // Tab through Nova worktree keeps Comparar enabled for the last worktree row.
        scene.tab()
        #expect(panel.model.focus == .create && panel.model.canCompareSelected && panel.model.showsFocusRing)
        scene.tab()
        #expect(panel.model.focus == .compare && panel.model.showsFocusRing)

        // Arrow to detached HEAD disables Comparar.
        scene.downArrow()
        #expect(panel.model.selectedPath == detached.path)
        #expect(!panel.model.canCompareSelected)
        #expect(!panel.model.focusOrder.contains(.compare))
    }

    @Test func `compare modal flows through loading, diff, keyboard navigation, scroll lock and 640x480 layout`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: commitA, targetCommit: commitB, mergeBase: commitBase, sourceHasChanges: true
        )
        let file1 = DiffFile(
            path: "src/pedidos/Lista.tsx", change: .modified, kind: .text, addedLines: 2, removedLines: 1,
            hunks: [DiffHunk(header: "@@ -28,6 +28,7 @@", lines: [
                DiffLine(kind: .removed, text: "-   const [status, setStatus] = useState('')"),
                DiffLine(kind: .added, text: "+   const [params] = useSearchParams()"),
            ])]
        )
        let file2 = DiffFile(
            path: "assets/logo.png", change: .modified, kind: .binary, oldBytes: 32_768, newBytes: 41_984
        )
        let diff = WorktreeDiff(
            header: header, addedLines: 2, removedLines: 1, totalFiles: 2, files: [file1, file2], isTruncated: false
        )
        stub.setCompare(.diff(diff))
        stub.holdsCompare = true

        let scene = Scene(service: stub.service())
        await scene.controller.start()
        try await scene.settleReadings()
        scene.project.choose(linked)

        // Open panel and trigger Comparar.
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        panel.model.compareSelected()
        #expect(scene.canvas.worktreePanel == nil)

        // Loading state.
        let modal = try #require(scene.compareModal)
        #expect(modal.state.content == .loading)
        #expect(!modal.model.showsFocusRing)
        #expect(modal.revealButton.isHidden && modal.confirmButton.isHidden)

        // Release response -> transitions to `.diff` and keeps both commit SHAs.
        stub.holdsCompare = false
        try #require(await waitUntil { modal.state.diff != nil })
        #expect(scene.project.comparer.lastReport == .diff(diff))
        #expect(modal.state.selectedIndex == 0)
        #expect(modal.state.showsFileList)
        #expect(!modal.state.isSingleBinary)

        // Arrow navigation selects second file (binary inside multi-file keeps file list).
        scene.downArrow()
        #expect(modal.state.selectedIndex == 1)
        #expect(modal.state.showsFileList && modal.state.selectedFile?.kind == .binary)
        #expect(scene.announcements.last == "assets/logo.png, arquivo binário, 32 KB para 41 KB")
        scene.upArrow()
        #expect(modal.state.selectedIndex == 0)

        // Scroll inside modal does not move the canvas camera.
        let cameraBefore = scene.canvas.camera
        scene.scroll(120, -120, at: CGPoint(x: 560, y: 390))
        #expect(scene.canvas.camera == cameraBefore)

        // 640 x 480 minimum window keeps card and footer buttons completely inside bounds.
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(modal.bounds.contains(modal.card.frame))
        #expect(modal.card.bounds.contains(modal.backButton.frame))

        // Tab shows focus ring only after Tab; repeated Return/Esc do not double-trigger.
        #expect(!modal.model.showsFocusRing)
        scene.tab()
        #expect(modal.model.showsFocusRing && modal.hasKeyboard(modal.backButton))
        scene.pressReturn(repeat: true)
        #expect(scene.compareModal === modal)
        scene.pressEsc(repeat: true)
        #expect(scene.compareModal === modal)
        scene.pressEsc(repeat: false)
        #expect(scene.compareModal == nil)
    }

    @Test func `single binary diff shows Ver arquivo in footer and only reveals in Finder safely`() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "nexo-reveal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logoPath = tempDir.appending(path: "logo.png").path(percentEncoded: false)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(filePath: logoPath))

        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: tempDir.path(percentEncoded: false), branch: "feat/logo", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "feat/logo", targetBranch: "main",
            sourceCommit: commitA, targetCommit: commitB, mergeBase: commitBase, sourceHasChanges: false
        )
        let binary = DiffFile(path: "logo.png", change: .modified, kind: .binary, oldBytes: 32_768, newBytes: 41_984)
        stub.setCompare(.diff(WorktreeDiff(
            header: header, addedLines: 0, removedLines: 0, totalFiles: 1, files: [binary], isTruncated: false
        )))

        var revealed: [String] = []
        let scene = Scene(service: stub.service())
        scene.controller.environment.revealFolder = { revealed.append($0) }
        await scene.controller.start()
        try await scene.settleReadings()

        scene.project.comparer.open(for: linked, targetBranch: "main")
        let modal = try #require(scene.compareModal)
        try #require(await waitUntil { modal.state.isSingleBinary })
        #expect(!modal.state.showsFileList)
        #expect(!modal.revealButton.isHidden && modal.revealButton.isEnabled)
        #expect(WorktreePresentation.binaryTitle(path: "logo.png", oldBytes: 32_768, newBytes: 41_984) == "logo.png   ·   32 KB → 41 KB")

        modal.revealButton.onClick?()
        #expect(revealed == [URL(filePath: logoPath).resolvingSymlinksInPath().standardized.path(percentEncoded: false)])

        // Path traversal is always rejected.
        #expect(WorktreeCompareController.safeRevealPath(relativePath: "../etc/passwd", in: linked.path) == nil)
        #expect(WorktreeCompareController.safeRevealPath(relativePath: "/etc/passwd", in: linked.path) == nil)
    }

    @Test func `identical state and saved CanvasArea origin target resolution work cleanly`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/release-fix", branch: "fix/release", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "fix/release", targetBranch: "release/v1",
            sourceCommit: commitA, targetCommit: commitA, mergeBase: commitA, sourceHasChanges: false
        )
        stub.setCompare(.identical(header))

        let first = Scene(service: stub.service())
        let savedArea = CanvasArea(
            folder: linked.path, branch: "fix/release", identity: nil, origin: "release/v1",
            frame: CGRect(x: 840, y: 80, width: 560, height: 334)
        )
        let scene = try await first.reopen(with: CanvasDocument(id: Scene.project, areas: [savedArea]))
        try await scene.settleReadings()

        // Persisted `origin` takes precedence over main branch (`main`).
        #expect(scene.project.compareTarget(for: linked) == "release/v1")

        scene.project.comparer.open(for: linked, targetBranch: "release/v1")
        let modal = try #require(scene.compareModal)
        try #require(await waitUntil {
            if case .identical = modal.state.content { true } else { false }
        })
        #expect(stub.compareRequests.last?.targetBranch == "release/v1")
        #expect(modal.revealButton.isHidden && modal.confirmButton.isHidden)
    }
}
