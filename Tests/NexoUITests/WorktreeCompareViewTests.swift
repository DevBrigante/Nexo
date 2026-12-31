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
        /// What there is in each folder. A repository in any other.
        var folders: [String: FolderReport] = [:]
    }

    private let state = Mutex(State())

    func setWorktrees(_ report: WorktreeReport, for folder: String) {
        state.withLock { $0.worktrees[folder] = report }
    }

    func setCompare(_ report: WorktreeCompareReport) {
        state.withLock { $0.compareReport = report }
    }

    func setFolder(_ report: FolderReport, at folder: String) {
        state.withLock { $0.folders[folder] = report }
    }

    func setSummary(_ report: WorktreeDiffSummaryReport, for sourcePath: String) {
        state.withLock { $0.summaries[sourcePath] = report }
    }

    var compareRequests: [WorktreeCompareRequest] { state.withLock { $0.compareRequests } }

    func service() -> TestService {
        TestService(
            inspectFolder: { [self] folder, _ in
                state.withLock { $0.folders[folder] }
                    ?? .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] folder in
                state.withLock { $0.worktrees[folder] ?? .noRepository }
            },
            comparer: WorktreeComparer(
                compare: { [self] request in
                    state.withLock { $0.compareRequests.append(request) }
                    return state.withLock { $0.compareReport }
                },
                summary: { [self] request in
                    return state.withLock { $0.summaries[request.sourcePath] ?? .unavailable }
                }
            )
        )
    }
}

/// Holds one actual service response while the same channel continues carrying newer requests and replies.
private actor DelayedReply<Report: Decodable & Sendable> {
    private var delayNext = false
    private var held: (Channel, Frame)?
    var isHolding: Bool { held != nil }

    func holdNext() { delayNext = true }

    func release() {
        guard let (channel, frame) = held else { return }
        held = nil
        channel.send(frame)
    }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() { far.send(frame) }
            far.close()
        }
        Task {
            while let frame = try? await far.next() {
                if delayNext, frame.kind == .control, (try? Message.readResponse(frame.body, as: Report.self)) != nil {
                    held = (near, frame)
                    delayNext = false
                } else {
                    near.send(frame)
                }
            }
            near.close()
        }
        return windowSide
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    var compareModal: WorktreeCompareView? { canvas.modal as? WorktreeCompareView }
    func settleReadings() async throws { try #require(await waitUntil { !self.project.worktrees.isReading }) }
    func downArrow() { key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125) }
    func upArrow() { key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126) }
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
        _ = try await scene.open(at: 100, 120)
        let areaID = try #require(scene.controller.document.areas.first(where: { $0.folder == linked.path })?.id)
        let areaView = try #require(scene.canvas.areaViews.first(where: { $0.areaID == areaID }))
        #expect(!areaView.diffLabel.isHidden && areaView.diffLabel.text == "+24  \u{2212}8")

        // Check enablement rules in the panel.
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        #expect(panel.model.selectedPath == linked.path)
        #expect(panel.model.canCompare(linked) && panel.model.focusOrder == [.list, .actions, .create, .close])
        for worktree in [detached, preparing, unfinished] {
            let menu = try await scene.openMenu(of: worktree.path)
            #expect(menu.items[2].title == "Comparar com main" && !menu.items[2].isEnabled)
        }

        // Main worktree, detached HEAD, underway and unfinished are all unavailable.
        #expect(!scene.project.canCompare(main))
        #expect(!scene.project.canCompare(detached))
        #expect(!scene.project.canCompare(preparing))
        #expect(!scene.project.canCompare(unfinished))
        for folder in [Worktree.Folder.missing, .denied, .volumeMissing, .notResponding] {
            var unavailable = linked
            unavailable.folder = folder
            #expect(!scene.project.canCompare(unavailable))
        }

        // Tab goes from the row to its menu and to Nova worktree, and Shift+Tab comes back to the same menu.
        scene.key("\t", code: 48)
        #expect(panel.model.focus == .actions && panel.model.showsFocusRing && panel.model.selectedPath == linked.path)
        scene.key("\t", code: 48)
        #expect(panel.model.focus == .create && panel.model.selectedWithMenu?.path == linked.path)
        scene.key("\u{19}", .shift, code: 48)
        #expect(panel.model.focus == .actions && panel.model.selectedPath == linked.path)

        // The arrow goes back to the list, from that worktree to the one below.
        scene.downArrow()
        #expect(panel.model.focus == .list && panel.model.selectedPath == detached.path)
        #expect(!panel.model.canCompare(detached) && panel.model.focusOrder.contains(.actions))
    }

    @Test func `compare modal flows through loading, diff, keyboard navigation, scroll lock and 640x480 layout`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: commitA, targetCommit: commitB, mergeBase: commitBase, sourceStatus: .dirty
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
        let service = stub.service(), reply = DelayedReply<WorktreeCompareReport>()
        await reply.holdNext()
        let scene = Scene(service: service, connect: { try await reply.connect(to: service) })
        await scene.controller.start()
        try await scene.settleReadings()
        scene.project.choose(linked)

        // Open panel and trigger Comparar.
        scene.click(scene.canvas.worktreeBar)
        try await scene.openMenu(of: linked.path).performActionForItem(at: 2)
        #expect(scene.canvas.worktreePanel == nil)

        // "Fechar" has the same place while it loads and after it.
        let modal = try #require(scene.compareModal)
        scene.window.layoutIfNeeded()
        #expect(modal.state.content == .loading)
        #expect(!modal.model.showsFocusRing)
        #expect(modal.revealButton.isHidden && modal.confirmButton.isHidden)
        let back = modal.backButton.frame
        expectButtonsAtTheEnd(of: modal)

        // Release response -> transitions to `.diff` and keeps both commit SHAs.
        try #require(await waitUntil { await reply.isHolding })
        await reply.release()
        try #require(await waitUntil { modal.state.diff != nil })
        scene.window.layoutIfNeeded()
        #expect(scene.project.comparer.lastReport == .diff(diff))
        #expect(modal.state.selectedIndex == 0)
        #expect(modal.state.showsFileList)
        #expect(!modal.state.isSingleBinary)
        #expect(modal.backButton.frame == back)

        // Arrow navigation selects second file (binary inside multi-file keeps file list and enters Tab order).
        scene.downArrow()
        #expect(modal.state.selectedIndex == 1)
        #expect(modal.state.showsFileList && modal.state.selectedFile?.kind == .binary)
        // The worktree has changes without a commit, and is not integrated like this.
        #expect(modal.focusOrder == [.files, .inlineReveal, .back] && !modal.integrateButton.isEnabled)
        #expect(scene.announcements.last == "assets/logo.png, arquivo binário, 32 KB para 41 KB")
        scene.key("\t", code: 48)
        #expect(modal.model.showsFocusRing && modal.model.isInlineRevealFocused)
        scene.key("\t", code: 48)
        #expect(modal.hasKeyboard(modal.backButton) && !modal.model.isInlineRevealFocused)
        scene.key("\t", code: 48)
        #expect(modal.model.isFilesFocused && !modal.model.isInlineRevealFocused)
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
        modal.takeKeyboard()
        #expect(!modal.model.showsFocusRing)
        scene.key("\t", code: 48)
        #expect(modal.model.showsFocusRing && modal.hasKeyboard(modal.backButton))
        scene.key("\r", code: 36, isRepeat: true)
        #expect(scene.compareModal === modal)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.compareModal === modal)
        scene.key("\u{1B}", code: 53, isRepeat: false)
        #expect(scene.compareModal == nil)
    }

    // MARK: The code

    /// Two files: one with these lines, and a short one.
    private func compared(_ lines: [String], isTruncated: Bool = false) -> WorktreeCompareState {
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: commitA, targetCommit: commitB, mergeBase: commitBase, sourceStatus: .clean
        )
        func file(_ path: String, _ lines: [String], isTruncated: Bool = false) -> DiffFile {
            DiffFile(
                path: path, change: .modified, kind: .text,
                hunks: [DiffHunk(header: "@@ -1 +1 @@", lines: lines.map { DiffLine(kind: .added, text: $0) })], isTruncated: isTruncated
            )
        }
        let files = [file("long.txt", lines, isTruncated: isTruncated), file("short.txt", ["+ curta"])]
        return WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: "main", content: .diff(
            WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 2, files: files), selectedIndex: 0
        ))
    }

    private func select(_ index: Int, in state: inout WorktreeCompareState) {
        if case .diff(let diff, _) = state.content { state.content = .diff(diff, selectedIndex: index) }
    }

    /// In the window, with its code in place.
    private func open(
        _ state: WorktreeCompareState, in scene: Scene, onAction: @escaping (WorktreeCompareView.Action) -> Void = { _ in }
    ) async throws -> WorktreeCompareView {
        let modal = WorktreeCompareView(state: state, theme: .light, onAction: onAction)
        scene.canvas.show(dialog: modal)
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            return modal.code.window != nil && modal.code.contentSize.height > 0
        })
        return modal
    }

    @Test func `code that is wider and taller than the card scrolls to both ends, and a short file starts in the corner`() async throws {
        let scene = Scene(), long = "+" + String(repeating: "W", count: 460)
        var state = compared(Array(repeating: "+ meio", count: 60) + [long] + Array(repeating: "+ fim", count: 60))
        let modal = try await open(state, in: scene), code = modal.code, table = code.table
        #expect(table.numberOfRows == 122 && code.contentView.bounds.origin == .zero)
        #expect(table.frame.width > code.contentSize.width && table.frame.height > code.contentSize.height)
        // All of the longest line, and the color of the others under all of it.
        let line = try #require(table.view(atColumn: 0, row: 61, makeIfNecessary: true) as? CodeLine)
        line.layoutSubtreeIfNeeded()
        #expect(line.label.text == long && line.label.naturalWidth <= line.label.frame.width)
        let other = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true))
        #expect(other.frame.width == line.frame.width && other.frame.width >= code.contentSize.width)
        let end = CGPoint(x: table.frame.width - code.contentSize.width, y: table.frame.height - code.contentSize.height)
        code.contentView.scroll(to: end)
        #expect(code.contentView.bounds.origin == end)

        // It stays there while it is the same file.
        state.isIntegrating = true
        modal.show(state)
        scene.window.layoutIfNeeded()
        #expect(code.contentView.bounds.origin == end)
        select(1, in: &state)
        modal.show(state)
        var place = end
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            // Read before the width of the table, which would make it take a new one.
            place = code.contentView.bounds.origin
            return table.frame.width == code.contentSize.width
        })
        #expect(table.numberOfRows == 2 && place == .zero && code.contentView.bounds.origin == .zero)
        #expect(table.visibleRect.origin == .zero && table.rows(in: table.visibleRect).length == 2)
    }

    @Test func `the keyboard scrolls the code while the files have it, and the arrows still change the file`() async throws {
        let scene = Scene()
        let state = compared(Array(repeating: "+ meio", count: 60) + ["+" + String(repeating: "W", count: 460)])
        var actions: [WorktreeCompareView.Action] = []
        let modal = try await open(state, in: scene) { actions.append($0) }, code = modal.code
        func press(_ key: Int) { scene.key(String(UnicodeScalar(key)!), [.function, .numericPad]) }
        var place: CGPoint { code.contentView.bounds.origin }
        let page = code.contentSize.height - Metrics.Diff.codeLineHeight
        let end = CGPoint(x: code.table.frame.width - code.contentSize.width, y: code.table.frame.height - code.contentSize.height)
        try #require(page > 0 && end.y > page * 2 && end.x > Metrics.Diff.codeStep * 2)
        #expect(modal.hasKeyboard(modal))
        press(NSPageDownFunctionKey)
        press(NSPageDownFunctionKey)
        #expect(place == CGPoint(x: 0, y: page * 2))
        press(NSRightArrowFunctionKey)
        press(NSRightArrowFunctionKey)
        press(NSLeftArrowFunctionKey)
        press(NSPageUpFunctionKey)
        #expect(place == CGPoint(x: Metrics.Diff.codeStep, y: page))
        // It stops at both ends.
        press(NSEndFunctionKey)
        press(NSPageDownFunctionKey)
        #expect(place == CGPoint(x: Metrics.Diff.codeStep, y: end.y))
        for _ in 0...Int(end.x / Metrics.Diff.codeStep) { press(NSRightArrowFunctionKey) }
        #expect(place == end)
        press(NSHomeFunctionKey)
        press(NSPageUpFunctionKey)
        #expect(place == CGPoint(x: end.x, y: 0) && actions.isEmpty)
        press(NSDownArrowFunctionKey)
        #expect(place == CGPoint(x: end.x, y: 0) && actions == [.selectFile(1)])

        // A button has the keyboard.
        modal.moveFocus(by: 1)
        try #require(modal.hasKeyboard(modal.backButton))
        press(NSPageDownFunctionKey)
        #expect(place == CGPoint(x: end.x, y: 0))
    }

    @Test func `code with more lines than fit goes up to the end of its place, above the note where that is above the buttons`() async throws {
        let scene = Scene(), lines = Array(repeating: "+" + String(repeating: "W", count: 460), count: 80)
        let modal = try await open(compared(lines), in: scene)
        // From the top of the card to the code, and from the end of the code to the bottom.
        for (size, top, bottom, rows) in [
            (Metrics.window, 157, 28 + 42 + 20 + 16, 12), (Metrics.minWindow, 121, 24 + 34 + 12 + 18 + 8 + 12, 6),
        ] as [(CGSize, CGFloat, CGFloat, CGFloat)] {
            scene.window.setContentSize(size)
            var code: CGRect { modal.card.convert(modal.code.bounds, from: modal.code) }
            #expect(await waitUntil {
                scene.window.layoutIfNeeded()
                return abs(code.maxY - (modal.card.frame.height - bottom)) <= 0.5
            }, "\(code) in \(modal.card.frame)")
            #expect(abs(code.minY - top) <= 0.5 && code.height >= rows * Metrics.Diff.codeLineHeight, "\(code)")
        }
    }

    @Test func `a file that is no text is in a field of its own only in a low window`() async throws {
        let scene = Scene(), file = DiffFile(path: "logo.png", change: .modified, kind: .binary, oldBytes: 32768, newBytes: 41984)
        var state = compared([])
        let header = try #require(state.diff?.header)
        state.content = .diff(
            WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 1, files: [file]), selectedIndex: 0
        )
        let modal = WorktreeCompareView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: modal)
        func fields(_ view: NSView) -> [CGRect] {
            view.subviews.flatMap { child in
                ((child as? SurfaceView)?.kind == .field ? [modal.card.convert(child.bounds, from: child)] : []) + fields(child)
            }
        }
        for (size, count) in [(Metrics.minWindow, 1), (Metrics.window, 0)] {
            scene.window.setContentSize(size)
            #expect(await waitUntil {
                scene.window.layoutIfNeeded()
                return fields(modal.card).count == count
            })
            #expect(fields(modal.card).allSatisfy {
                modal.card.bounds.contains($0) && $0.maxY <= modal.backButton.frame.minY && $0.height > 200
            })
        }
    }

    @Test func `every line of the code comes with its color, and one that was cut says so`() throws {
        let modal = WorktreeCompareView(state: compared(["+ a", "+ b"], isTruncated: true), theme: .light) { _ in }
        #expect(modal.code.rows.map(\.style) == [.hunk, .added, .added, .note])
        #expect(modal.code.rows.map(\.text) == ["@@ -1 +1 @@", "+ a", "+ b", "Alterações truncadas por limite de tamanho."])
        modal.apply(.dark)
        let line = try #require(modal.code.table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? CodeLine)
        let tokens = Tokens.of(.dark)
        #expect(line.label.color == tokens.text.ns && line.label.text == "+ a")
        // Only the sign that is already there has the color, and there is no other one.
        #expect(line.label.leadIn?.prefix == "+" && line.label.leadIn?.color == tokens.success.ns && line.sign.isHidden)
    }

    @Test func `the longest line is the one that takes more room, and not the one with more letters`() {
        let font = Fonts.comparedLine
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let texts = [
            String(repeating: "a", count: 48), String(repeating: "e\u{301}", count: 39), String(repeating: "ã", count: 38),
            String(repeating: "\u{65E5}", count: 30), String(repeating: "\u{1F600}", count: 25),
            String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 12), "",
        ]
        #expect(CodeLinesView.width(of: texts, font) == texts.map(width).max())
        for text in texts {
            for other in ["a", texts[0]] { #expect(CodeLinesView.width(of: [text, other], font) == max(width(text), width(other))) }
        }
        #expect(CodeLinesView.width(of: [], font) == 0)
        // Only some of them are measured, and none is wider than what the others may take.
        let many = (0..<40_000).map { String(repeating: "\u{1F600}", count: 20 + $0 % 7) }
        #expect(CodeLinesView.width(of: many, font) >= width(many[6]))
        for letters in ["\u{65E5}", "e\u{301}"] {
            let first = Array(repeating: String(repeating: letters, count: 30), count: CodeLinesView.measuredLines * 2)
            #expect(CodeLinesView.width(of: first + [texts[0]], font) >= width(texts[0]))
        }
    }

    @Test func `single binary diff shows Ver arquivo in footer and falls back or disables when missing`() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "nexo-reveal-\(UUID().uuidString)")
        let assetsDir = tempDir.appending(path: "assets/icons")
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logoPath = assetsDir.appending(path: "logo.png").path(percentEncoded: false)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(filePath: logoPath))

        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: tempDir.path(percentEncoded: false), branch: "feat/logo", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "feat/logo", targetBranch: "main",
            sourceCommit: commitA, targetCommit: commitB, mergeBase: commitBase, sourceStatus: .clean
        )
        let binary = DiffFile(path: "assets/icons/logo.png", change: .modified, kind: .binary, oldBytes: 32_768, newBytes: 41_984)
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
        #expect(WorktreePresentation.binaryTitle(path: "assets/icons/logo.png", oldBytes: 32_768, newBytes: 41_984) == "logo.png   ·   32 KB → 41 KB")

        // 1. Existing file reveals exact path, once for a click that comes before the answer of the other.
        modal.revealButton.onClick?()
        modal.revealButton.onClick?()
        try #require(await waitUntil { revealed.count == 1 })
        #expect(revealed == [URL(filePath: logoPath).resolvingSymlinksInPath().standardized.path(percentEncoded: false)])

        // 2. If file and its parent subfolder disappear later, falls back to closest existing folder inside worktree.
        try FileManager.default.removeItem(at: assetsDir)
        modal.revealButton.onClick?()
        try #require(await waitUntil { revealed.count == 2 })
        // The path of a folder may end with a slash.
        let folder = try #require(revealed.last)
        #expect((folder.hasSuffix("/") ? String(folder.dropLast()) : folder) == String(revealed[0].dropLast("/icons/logo.png".count)))
        #expect(modal.revealButton.isEnabled)

        // 3. If the entire worktree folder disappears, announces to VoiceOver and disables the button.
        try FileManager.default.removeItem(at: tempDir)
        modal.revealButton.onClick?()
        try #require(await waitUntil { !modal.revealButton.isEnabled })
        #expect(!modal.state.canRevealSelectedFile)
        #expect(scene.announcements.last == "O arquivo não está mais disponível nesta worktree.")
        #expect(revealed.count == 2)

        // Non-UTF-8 rawPath disables reveal uniformly under the single availability rule.
        let nonUTF8 = DiffFile(path: "bad.bin", rawPath: Data([0xFF]), change: .modified, kind: .binary)
        let badState = WorktreeCompareState(
            sourceBranch: "feat/logo", targetBranch: "main",
            content: .diff(WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 1, files: [nonUTF8]), selectedIndex: 0)
        )
        #expect(!badState.canRevealSelectedFile)

        // Path traversal is always rejected.
        #expect(WorktreeCompareController.safeRevealPath(relativePath: "../etc/passwd", in: linked.path) == nil)
        #expect(WorktreeCompareController.safeRevealPath(relativePath: "/etc/passwd", in: linked.path) == nil)
    }

    @Test func `identical state, saved origin, search and map dismissal, and Space repeat protection work cleanly`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/release-fix", branch: "fix/release", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)

        let header = WorktreeDiffHeader(
            sourceBranch: "fix/release", targetBranch: "release/v1",
            sourceCommit: commitA, targetCommit: commitA, mergeBase: commitA, sourceStatus: .clean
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

        // Opening compare closes search and map panels.
        scene.controller.openSearchPanel()
        #expect(scene.canvas.searchPanel != nil)
        scene.project.comparer.open(for: linked, targetBranch: "release/v1")
        #expect(scene.canvas.searchPanel == nil && scene.canvas.mapPanel == nil)

        let modal = try #require(scene.compareModal)
        try #require(await waitUntil {
            if case .identical = modal.state.content { true } else { false }
        })
        scene.window.layoutIfNeeded()
        #expect(stub.compareRequests.last?.targetBranch == "release/v1")
        #expect(modal.revealButton.isHidden && modal.confirmButton.isHidden)
        expectButtonsAtTheEnd(of: modal)

        // Closing compare, opening map panel, and reopening compare closes the map panel too.
        scene.key("\u{1B}", code: 53)
        #expect(scene.compareModal == nil)
        scene.controller.openMapPanel()
        #expect(scene.canvas.mapPanel != nil)
        scene.project.comparer.open(for: linked, targetBranch: "release/v1")
        #expect(scene.canvas.mapPanel == nil)
        scene.key("\u{1B}", code: 53)
        #expect(scene.compareModal == nil)

        // Held Space (`isARepeat == true`) is ignored by ActionButton in dialogs too.
        var dialogAnswer: Int?
        let dialog = DialogView(
            DialogContent(
                layout: .closing, title: "Confirmar", text: "Teste", secondary: "",
                buttons: [DialogContent.Button(title: "Cancelar", style: .normal, width: Metrics.Dialog.cancelWidth)]
            ),
            theme: .light
        ) {
            dialogAnswer = $0
            scene.canvas.show(dialog: nil)
        }
        scene.canvas.show(dialog: dialog)
        scene.window.makeFirstResponder(dialog.buttons[0])
        scene.key(" ", code: 49, isRepeat: true)
        #expect(dialogAnswer == nil && scene.canvas.modal === dialog)
        scene.key(" ", code: 49, isRepeat: false)
        #expect(dialogAnswer == 0 && scene.canvas.modal == nil)
    }

    @Test func `a late comparison cannot replace the report of another worktree`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let first = Worktree(path: "/wt/a", branch: "feat/a", commit: commitA)
        let second = Worktree(path: "/wt/b", branch: "feat/b", commit: commitB)
        stub.setWorktrees(.repository([main, first, second], .complete), for: homePath)
        stub.setCompare(.problem(.timedOut))
        let service = stub.service(), reply = DelayedReply<WorktreeCompareReport>()
        let scene = Scene(service: service, connect: { try await reply.connect(to: service) })
        await scene.controller.start()
        try await scene.settleReadings()
        await reply.holdNext()
        scene.project.comparer.open(for: first, targetBranch: "main")
        let old = try #require(scene.compareModal)
        try #require(await waitUntil { await reply.isHolding })
        scene.key("\u{1B}", code: 53)

        let header = WorktreeDiffHeader(
            sourceBranch: "feat/b", targetBranch: "main", sourceCommit: commitB, targetCommit: commitB,
            mergeBase: commitB, sourceStatus: .clean
        )
        stub.setCompare(.identical(header))
        scene.project.comparer.open(for: second, targetBranch: "main")
        let modal = try #require(scene.compareModal)
        try #require(await waitUntil { modal.state.content == .identical(header) })
        await reply.release()
        // The channel processes this answer after the delayed one.
        let client = try #require(scene.controller.connection.client)
        _ = try await client.request(.clock, as: Int.self)
        #expect(scene.compareModal === modal && modal.state.content == .identical(header))
        #expect(scene.project.comparer.lastReport == .identical(header))
        #expect(old.state.content == .loading)
    }

    @Test func `stale summaries are evicted immediately when identity, branch, or target changes`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true, identity: Worktree.mainIdentity)
        let first = Worktree(path: "/wt/a", branch: "feat/a", commit: commitA, identity: "wt@1")
        let summary = WorktreeDiffSummary(files: 1, addedLines: 5, removedLines: 2)
        stub.setWorktrees(.repository([main, first], .complete), for: homePath)
        stub.setSummary(.summary(summary), for: first.path)

        let service = stub.service(), reply = DelayedReply<WorktreeDiffSummaryReport>()
        let scene = Scene(service: service, connect: { try await reply.connect(to: service) })
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil { scene.project.worktreeSummaries[first.path] == summary })

        var replacement = first
        replacement.identity = "wt@2"
        var renamed = replacement
        renamed.branch = "feat/b"
        var target = main
        target.branch = "release"
        for (destination, source) in [(main, replacement), (main, renamed), (target, renamed)] {
            await reply.holdNext()
            stub.setWorktrees(.repository([destination, source], .complete), for: homePath)
            scene.project.worktrees.refresh()
            try await scene.settleReadings()
            try #require(await waitUntil { await reply.isHolding })
            #expect(scene.project.worktreeSummaries[source.path] == nil)
            await reply.release()
            try #require(await waitUntil { scene.project.worktreeSummaries[source.path] == summary })
        }
    }

    /// The one of the project, or the main one of a project in a linked worktree, which may be in another disk.
    @Test(arguments: [homePath, "/disco/app"], [
        (.volumeMissing, .sourceMissing), (.missing, .sourceMissing), (.notResponding, .sourceMissing), (.denied, .noAccess),
        (.ready(path: homePath, git: .none), .notRepository),
    ] as [(FolderReport, WorktreeCompareProblem)])
    func `only a folder that is there is said to have no repository`(
        away: String, answer: (FolderReport, WorktreeCompareProblem)
    ) async throws {
        let stub = CompareStub(), (folder, expected) = answer
        let main = Worktree(path: away, branch: "main", commit: commitB, isMain: true, isCurrent: away == homePath)
        let project = Worktree(path: homePath, branch: "feat/projeto", commit: commitA, isCurrent: true, identity: "projeto@1")
        let linked = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commitA)
        stub.setWorktrees(.repository([main] + (away == homePath ? [] : [project]) + [linked], .complete), for: homePath)
        stub.setCompare(.problem(.notRepository))
        let scene = Scene(service: stub.service())
        await scene.controller.start()
        try await scene.settleReadings()
        stub.setFolder(folder, at: away)
        scene.project.comparer.open(for: linked, targetBranch: "main")
        let modal = try #require(scene.compareModal)
        #expect(await waitUntil { modal.state.content == .problem(expected) })
        #expect(scene.project.comparer.lastReport == .problem(expected))
        let sentence = switch expected {
        case .notRepository: "Repositório indisponível. Esta pasta não faz parte de um repositório Git."
        case .noAccess: "Sem acesso à pasta. O macOS recusou a leitura dos arquivos deste repositório."
        default: "Worktree não encontrada. A pasta da worktree não está acessível neste Mac."
        }
        let copy = WorktreeCompareView.problemCopy(for: expected)
        #expect("\(copy.title). \(copy.subtitle)" == sentence && scene.announcements.contains(sentence))
    }

    /// The menu was open when the service stopped.
    @Test func `a comparison without the service fails, waits for the next one, and works again after it`() async throws {
        let stub = CompareStub(), link = Mutex(Link.up), service = stub.service()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true)
        let linked = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: commitA)
        stub.setWorktrees(.repository([main, linked], .complete), for: homePath)
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main", sourceCommit: commitA, targetCommit: commitB,
            mergeBase: commitB, sourceStatus: .clean
        )
        stub.setCompare(.identical(header))
        let scene = Scene(service: service, noticeDuration: .seconds(60)) {
            while link.withLock({ $0.isHeld() }) { try await Task.sleep(for: .milliseconds(5)) }
            if link.withLock({ $0 == .down }) { throw NexoError.serviceUnavailable }
            return try service.connect()
        }
        await scene.controller.start()
        try await scene.settleReadings()
        let connection = scene.controller.connection
        scene.click(scene.canvas.worktreeBar)
        let menu = try await scene.openMenu(of: linked.path)
        link.withLock { $0 = .down }
        service.crash()
        try #require(await waitUntil { connection.client == nil && scene.canvas.notice?.button != nil })
        menu.performActionForItem(at: 2)
        let modal = try #require(scene.compareModal)
        #expect(await waitUntil { modal.state.content == .problem(.failed) })
        let sentence = "Não foi possível comparar. Não foi possível ler as alterações da worktree agora."
        #expect(stub.compareRequests.isEmpty && scene.announcements.contains(sentence))

        // On its way back.
        link.withLock { $0 = .coming }
        let isBack = Task { await connection.retry() }
        // The test always lets the other end, also when it stops here.
        defer { link.withLock { $0 = .up } }
        try #require(await waitUntil { link.withLock { $0 == .held } })
        modal.confirmButton.onClick?()
        #expect(modal.state.content == .loading && stub.compareRequests.isEmpty)
        link.withLock { $0 = .up }
        await isBack.value
        #expect(await waitUntil { modal.state.content == .identical(header) })
        #expect(scene.compareModal === modal && stub.compareRequests.count == 1)

        scene.key("\u{1B}", code: 53)
        try await scene.settleReadings()
        scene.click(scene.canvas.worktreeBar)
        try await scene.openMenu(of: linked.path).performActionForItem(at: 2)
        let after = try #require(scene.compareModal)
        #expect(await waitUntil { after.state.content == .identical(header) })
        #expect(after !== modal && stub.compareRequests.map(\.sourcePath) == [linked.path, linked.path])
    }

    private func expectButtonsAtTheEnd(of modal: WorktreeCompareView) {
        let back = modal.backButton.frame, integrate = modal.integrateButton.frame, measures = modal.measures
        #expect(integrate.maxX == modal.card.bounds.width - measures.margin && back.maxX == integrate.minX - Metrics.Modal.buttonGap)
        #expect([back, integrate].allSatisfy { $0.maxY == modal.card.bounds.height - measures.margin })
    }

    private enum Link {
        case up, down
        /// Whoever connects waits, and from then on it is `held`.
        case coming, held

        mutating func isHeld() -> Bool {
            if self == .coming { self = .held }
            return self == .held
        }
    }

    @Test func `treesSingle has room for its two rows, with clean subtitle and treesDetached drops folder only when unique`() async throws {
        let stub = CompareStub()
        let main = Worktree(path: homePath, branch: "main", commit: commitB, isMain: true, isCurrent: true, identity: Worktree.mainIdentity)
        stub.setWorktrees(.repository([main], .complete), for: homePath)
        stub.setSummary(.summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)), for: homePath)

        let scene = Scene(service: stub.service())
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil { scene.project.isOnlyWorktreeClean })

        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        #expect(panel.model.showsCreate && panel.model.desiredHeight == 10 + 60 * 2 + 10)
        #expect(WorktreePresentation.subtitle(
            of: main, isOnly: true, isCleanOnly: panel.model.isOnlyWorktreeClean
        ) == "Principal  ·  sem alterações")
        #expect(WorktreePresentation.subtitle(of: main, isOnly: true, isCleanOnly: false) == "Principal  ·  tmp")

        // Detached worktree: unique title shows "Sem branch ativa" alone; duplicate titles keep folder names.
        let det1 = Worktree(path: "/wt/det-a", branch: nil, commit: commitA)
        let det2 = Worktree(path: "/wt/det-b", branch: nil, commit: commitA)
        #expect(WorktreePresentation.subtitle(of: det1, isOnly: false, hasUniqueTitle: true) == "Sem branch ativa")
        #expect(WorktreePresentation.subtitle(of: det1, isOnly: false, hasUniqueTitle: false) == "Sem branch ativa  ·  det-a")
        #expect(WorktreePresentation.subtitle(of: det2, isOnly: false, hasUniqueTitle: false) == "Sem branch ativa  ·  det-b")
    }
}
