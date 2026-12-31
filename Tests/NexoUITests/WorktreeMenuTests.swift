import AppKit
@testable import NexoProtocol
@testable import NexoUI
import Testing

private let commit = String(repeating: "0a", count: 20)

private func worktree(_ name: String, identity: Int = 1, _ creation: Worktree.Creation = .done) -> Worktree {
    Worktree(path: "/wt/" + name, branch: "feat/" + name, commit: commit, identity: "\(name)@\(identity)", creation: creation)
}

private let main = Worktree(
    path: "/app", branch: "main", commit: commit, isMain: true, isCurrent: true, identity: Worktree.mainIdentity
)

/// The three dots of each worktree in the panel, and the menu that they open.
@MainActor
@Suite(.serialized)
struct WorktreeMenuTests {
    private enum Choice: Equatable {
        case area(Worktree)
        case compare(Worktree, String)
        case remove(Worktree)
    }

    @MainActor
    private final class Choices {
        var made: [Choice] = []
    }

    private let scene = Scene(), choices = Choices()

    /// A panel with the same rules as the app, of a project where every worktree is compared with the main one.
    private func show(_ worktrees: [Worktree], theme: Theme = .light) -> WorktreePanelModel {
        let choices = choices
        let model = WorktreePanelModel(
            theme: theme, report: .repository([main] + worktrees, .complete), isReading: false, activeFolder: worktrees[0].path,
            onCanvasFolders: [], onSelect: { choices.made.append(.area($0)) }, onRetry: {}, onClose: {}
        )
        model.canCreate = true
        model.canCompareWorktree = { WorktreePresentation.canCompare($0, targetBranch: "main") }
        model.compareTarget = { WorktreePresentation.canCompare($0, targetBranch: "main") ? "main" : nil }
        model.canRemoveWorktree = { !$0.isMain && $0.creation == .done }
        model.onCompare = { choices.made.append(.compare($0, $1)) }
        model.onRemove = { choices.made.append(.remove($0)) }
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: model))
        return model
    }

    // MARK: What it says

    struct Row: CustomTestStringConvertible, Sendable {
        var worktree: Worktree
        var name: String
        var canCompare = true
        var canRemove = true
        var testDescription: String { "\(worktree.creation) \(worktree.folder) \(worktree.branch ?? "detached")" }
    }

    @Test(arguments: [
        Row(worktree: worktree("exportar"), name: "feat/exportar"),
        Row(
            worktree: Worktree(path: "/wt/solta", branch: nil, commit: commit, identity: "solta@1"), name: "0a0a0a0",
            canCompare: false
        ),
        Row(worktree: worktree("parada", .unfinished), name: "feat/parada", canCompare: false, canRemove: false),
        Row(
            worktree: Worktree(path: "/wt/movida", branch: "feat/movida", commit: commit, folder: .missing, identity: "movida@1"),
            name: "feat/movida", canCompare: false
        ),
    ])
    func `the menu has the name on top, and what cannot be done now is there and unavailable`(row: Row) async throws {
        _ = show([row.worktree])
        let menu = try await scene.openMenu(of: row.worktree.path)
        #expect(menu.items.map(\.title) == [row.name, "", "Comparar com main", "Remover worktree…"])
        #expect(menu.items[1].isSeparatorItem && !menu.autoenablesItems && !menu.items[0].isEnabled)
        #expect(menu.items[2].isEnabled == row.canCompare && menu.items[3].isEnabled == row.canRemove)
        #expect(choices.made.isEmpty)
    }

    @Test func `the main worktree has no button, and Tab has nowhere to stop there`() async throws {
        let model = show([worktree("a")])
        model.moveSelection(delta: 1)
        #expect(model.selectedPath == main.path && model.focusOrder == [.list, .create, .close])
        func buttons(_ view: NSView) -> [WorktreeMenuButton] {
            view.subviews.flatMap { [$0 as? WorktreeMenuButton].compactMap(\.self) + buttons($0) }
        }
        _ = try await scene.menuButton(of: "/wt/a")
        #expect(buttons(try #require(scene.canvas.worktreePanel)).map(\.worktree) == [worktree("a")])
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow], Theme.allCases)
    func `a long name is cut in the middle, and VoiceOver has all of it`(size: CGSize, theme: Theme) async throws {
        let name = "feat/" + String(repeating: "um-nome-comprido-", count: 8) + "fim", target = "release/" + name
        scene.window.setContentSize(size)
        let long = Worktree(path: "/wt/longa", branch: name, commit: commit, identity: "longa@1")
        let model = show([long, worktree("b")], theme: theme)
        model.compareTarget = { _ in target }
        let button = try await scene.menuButton(of: long.path), panel = try #require(scene.canvas.worktreePanel)
        #expect(button.accessibilityLabel() == "Ações de " + name && button.accessibilityRole() == .button)
        let frame = panel.convert(button.bounds, from: button)
        #expect(frame.size == CGSize(width: 34, height: 34) && abs(frame.maxX - (panel.bounds.width - 20)) <= 0.5)

        let menu = try await scene.openMenu(of: long.path), letters = Metrics.WorktreePanel.menuLetters
        #expect(menu.items[0].title.count == letters)
        #expect(menu.items[0].title.hasPrefix("feat/") && menu.items[0].title.hasSuffix("fim"))
        #expect(menu.items[2].title.hasPrefix("Comparar com release/") && menu.items[2].title.hasSuffix("fim"))
        #expect(menu.items[2].title.count == "Comparar com ".count + letters)
        #expect(menu.items[0].accessibilityLabel() == name && menu.items[2].accessibilityLabel() == "Comparar com " + target)
        menu.performActionForItem(at: 2)
        #expect(choices.made == [.compare(long, target)])
    }

    // MARK: Which worktree it is about

    @Test func `what is chosen is about the row of the menu, and the button neither selects it nor goes there`() async throws {
        let (a, b) = (worktree("a"), worktree("b")), model = show([a, b])
        let menu = try await scene.openMenu(of: b.path)
        #expect(model.selectedPath == a.path && model.focus == .list && choices.made.isEmpty)
        for item in 2...3 { menu.performActionForItem(at: item) }
        #expect(choices.made == [.compare(b, "main"), .remove(b)] && model.selectedPath == a.path)
    }

    @Test func `the selection and the list may change while the menu is open`() async throws {
        let (a, b, c) = (worktree("a"), worktree("b"), worktree("c")), model = show([a, b, c])
        let menu = try await scene.openMenu(of: b.path)
        model.moveSelection(delta: 2)
        model.report = .repository([main, c, worktree("nova"), b, a], .complete)
        scene.canvas.worktreePanel?.updateMenu()
        scene.window.layoutIfNeeded()
        #expect(model.selectedPath == c.path && menu.items[2].isEnabled && menu.items[3].isEnabled)
        for item in 2...3 { menu.performActionForItem(at: item) }
        #expect(choices.made == [.compare(b, "main"), .remove(b)])
    }

    /// Also when another one took its folder, with the same branch.
    @Test(arguments: [[], [worktree("b", identity: 2)]])
    func `a menu of a worktree that is gone does nothing to any other`(others: [Worktree]) async throws {
        let model = show([worktree("a"), worktree("b")])
        let menu = try await scene.openMenu(of: "/wt/b")
        model.report = .repository([main, worktree("a")] + others, .complete)
        // Before the window hears of it, and after.
        for item in 2...3 { menu.performActionForItem(at: item) }
        scene.canvas.worktreePanel?.updateMenu()
        #expect(menu.items.allSatisfy { !$0.isEnabled })
        for item in 2...3 { menu.performActionForItem(at: item) }
        #expect(choices.made.isEmpty)
    }

    struct Switch: CustomTestStringConvertible, Sendable {
        var before: String?
        var after: String?
        /// Of the second one.
        var isNewCommit = false
        var isSame = false
        var testDescription: String {
            "\(before ?? "detached") to \(after ?? "detached")" + (isNewCommit ? ", another commit" : "")
        }
    }

    /// The menu says the branch, or the commit when there is none. A new commit in the same branch is what the person sees there.
    @Test(arguments: [
        Switch(before: "feat/b", after: "feat/nova"),
        Switch(before: "feat/\u{E9}", after: "feat/e\u{301}"),
        Switch(before: "feat/b", after: nil),
        Switch(before: nil, after: "feat/b"),
        Switch(before: nil, after: nil, isNewCommit: true),
        Switch(before: "feat/b", after: "feat/b", isNewCommit: true, isSame: true),
        Switch(before: nil, after: nil, isSame: true),
    ])
    func `a menu does nothing to another branch that came to its worktree`(change: Switch) async throws {
        func b(_ branch: String?, _ commit: String) -> Worktree {
            Worktree(path: "/wt/b", branch: branch, commit: commit, identity: "b@1")
        }
        let model = show([worktree("a"), b(change.before, commit)])
        let now = b(change.after, change.isNewCommit ? String(repeating: "1b", count: 20) : commit)
        let menu = try await scene.openMenu(of: "/wt/b"), canCompare = change.isSame && change.before != nil
        var expected: [Choice] = []
        if canCompare { expected.append(.compare(now, "main")) }
        if change.isSame { expected.append(.remove(now)) }
        model.report = .repository([main, worktree("a"), now], .complete)
        // Before the window hears of it, and after.
        for hasHeard in [false, true] {
            choices.made = []
            if hasHeard {
                scene.canvas.worktreePanel?.updateMenu()
                #expect(menu.items[2].isEnabled == canCompare && menu.items[3].isEnabled == change.isSame)
            }
            for item in 2...3 { menu.performActionForItem(at: item) }
            #expect(choices.made == expected)
        }
        // It is still the same worktree, and the service goes on looking at it.
        model.removal = .checking(b(change.before, commit))
        #expect(model.isChecking(now))
    }

    @Test func `what stops being possible while the menu is open is not done`() async throws {
        let model = show([worktree("a")])
        let menu = try await scene.openMenu(of: "/wt/a")
        model.canCompareWorktree = { _ in false }
        model.removal = .underway
        for item in 2...3 { menu.performActionForItem(at: item) }
        scene.canvas.worktreePanel?.updateMenu()
        #expect(menu.items.allSatisfy { !$0.isEnabled } && choices.made.isEmpty)
    }

    @Test func `a panel that is gone leaves nothing to choose`() async throws {
        let model = show([worktree("a")]), menu = try await scene.openMenu(of: "/wt/a")
        let panel = try #require(scene.canvas.worktreePanel)
        scene.canvas.show(worktreePanel: nil)
        for item in 2...3 { menu.performActionForItem(at: item) }
        #expect(choices.made.isEmpty && panel.window == nil && model.menuWorktree == nil)
    }

    // MARK: Keyboard and the other button

    @Test func `Tab gets to the button of the selected row, and Space and Return open its menu`() async throws {
        let model = show([worktree("a"), worktree("b")])
        _ = try await scene.menuButton(of: "/wt/b")
        var names: [String] = [], open: [Worktree?] = []
        scene.whenMenuOpens {
            names.append($0.items[0].title)
            open.append(model.menuWorktree)
        }
        model.moveSelection(delta: 1)
        #expect(model.focusOrder == [.list, .actions, .create, .close])
        scene.key("\t", code: 48)
        #expect(model.focus == .actions && model.showsFocusRing && model.selectedPath == "/wt/b")
        scene.key(" ", code: 49)
        scene.key(" ", code: 49, isRepeat: true)
        scene.key("\r", code: 36)
        #expect(names == ["feat/b", "feat/b"] && open == [worktree("b"), worktree("b")] && model.menuWorktree == nil)
        #expect(model.focus == .actions && choices.made.isEmpty)
        scene.key("\t", code: 48)
        #expect(model.focus == .create)
        scene.key("\t", code: 48)
        #expect(model.focus == .close)
    }

    /// Tab opens the menu of the row it comes back to, and that one is not the last when its folder is gone.
    @Test(arguments: [true, false])
    func `Shift and Tab stop at the menu of the worktree they come back to`(isListed: Bool) async throws {
        let (a, b) = (worktree("a"), worktree("b")), model = show([a, b])
        var gone = b
        gone.folder = .missing
        model.moveSelection(delta: 1)
        for _ in 1...2 { scene.key("\t", code: 48) }
        #expect(model.focus == .create && model.selectedWithMenu == b)
        // The one of the active area is in its place.
        model.report = .repository([main, a] + (isListed ? [gone] : []), .complete)
        #expect(model.focus == .create && model.selectedWithMenu == a)
        #expect(model.focusOrder == [.list, .actions, .create, .close])
        scene.key("\u{19}", .shift, code: 48)
        #expect(model.focus == .actions && model.selectedPath == a.path)
        _ = try await scene.menuButton(of: a.path)
        var names: [String] = []
        scene.whenMenuOpens { names.append($0.items[0].title) }
        scene.key("\r", code: 36)
        #expect(names == ["feat/a"])
    }

    @Test func `there is no stop for a menu when Tab comes back to the main worktree`() async throws {
        let model = show([worktree("a")])
        var gone = worktree("a")
        gone.folder = .missing
        for _ in 1...2 { scene.key("\t", code: 48) }
        #expect(model.focus == .create)
        model.report = .repository([main, gone], .complete)
        #expect(model.focusOrder == [.list, .create, .close])
        scene.key("\u{19}", .shift, code: 48)
        #expect(model.focus == .list && model.selectedPath == main.path)
    }

    /// While a menu is open macOS may not tell that the pointer left.
    @Test func `the three dots are grey after their menu only with the pointer still there`() async throws {
        scene.window.orderFront(nil)
        defer { scene.window.orderOut(nil) }
        scene.window.setContentSize(Metrics.minWindow)
        let model = show([worktree("a"), worktree("b")]), button = try await scene.menuButton(of: "/wt/b")
        let inside = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let outside = CGPoint(x: inside.x - 200, y: inside.y)
        for end in [outside, inside] {
            button.mouseEntered(with: try #require(NSEvent.mouseEvent(
                with: .mouseMoved, location: inside, modifierFlags: [], timestamp: 0, windowNumber: scene.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            )))
            #expect(button.isHovered)
            // The panel keeps this, and the window keeps the panel.
            scene.whenMenuOpens { [weak window = scene.window] _ in window?.pointer = end }
            try #require(button.accessibilityPerformPress())
            #expect(button.isHovered == (end == inside) && model.menuWorktree == nil)
        }
    }

    /// As the arrows do with the row.
    @Test func `the menu of a row out of view waits for it to come back`() async throws {
        let model = show([worktree("a"), worktree("b")])
        _ = try await scene.menuButton(of: "/wt/a")
        var opened = 0
        scene.whenMenuOpens { _ in opened += 1 }
        scene.key("\t", code: 48)
        model.rowMoved("/wt/a", isInView: false)
        let scroll = model.scroll
        scene.key("\r", code: 36)
        #expect(opened == 0 && model.scroll != scroll && model.scroll.path == "/wt/a")
        scene.key("\r", code: 36)
        #expect(opened == 1)
    }

    @Test func `the other button, or Control, opens the menu of the row under the pointer`() async throws {
        let model = show([worktree("a"), worktree("b")])
        let button = scene.center(try await scene.menuButton(of: "/wt/b")), row = CGPoint(x: button.x - 200, y: button.y)
        var names: [String] = []
        scene.whenMenuOpens { names.append($0.items[0].title) }
        scene.mouse(.rightMouseDown, row.x, row.y)
        scene.mouse(.leftMouseDown, row.x, row.y, .control)
        #expect(names == ["feat/b", "feat/b"] && model.selectedPath == "/wt/a" && choices.made.isEmpty)
        // The main one, right below it, has none. Neither has what is above the first one.
        let below = row.y + Metrics.WorktreePanel.rowHeight + Metrics.WorktreePanel.rowSpacing
        let panel = try #require(scene.canvas.worktreePanel)
        for y in [below, panel.frame.minY + 5] { scene.mouse(.rightMouseDown, row.x, y) }
        #expect(names.count == 2)
    }

    @Test func `a click on the three dots is for them, and one beside them is for the row`() async throws {
        // SwiftUI takes clicks only in a window that is on the screen, and only from the window.
        scene.window.orderFront(nil)
        defer { scene.window.orderOut(nil) }
        // macOS may make it smaller to fit the screen, and in this size it always fits.
        scene.window.setContentSize(Metrics.minWindow)
        let model = show([worktree("a"), worktree("b")])
        let b = scene.center(try await scene.menuButton(of: "/wt/b")), a = scene.center(try await scene.menuButton(of: "/wt/a"))
        var names: [String] = []
        scene.whenMenuOpens { names.append($0.items[0].title) }
        #expect(await click(at: b) { !names.isEmpty })
        #expect(choices.made.isEmpty && model.selectedPath == "/wt/a")
        // In the other row, which tells this click from the one before.
        #expect(await click(at: CGPoint(x: a.x - 200, y: a.y)) { !choices.made.isEmpty })
        #expect(Set(names) == ["feat/b"] && choices.made.allSatisfy { $0 == .area(worktree("a")) })
    }

    /// SwiftUI needs a moment to see the press before the release, and does not say when it did. A click that came too early
    /// does nothing, and then there is another.
    private func click(at point: CGPoint, until isDone: () -> Bool) async -> Bool {
        let place = scene.canvas.convert(point, to: nil)
        var isPressed = false
        return await waitUntil {
            if isDone() { return true }
            guard let event = NSEvent.mouseEvent(
                with: isPressed ? .leftMouseUp : .leftMouseDown, location: place, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: scene.window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return false }
            isPressed.toggle()
            scene.window.sendEvent(event)
            return isDone()
        }
    }

    // MARK: While the service looks

    @Test func `the second line says that the service is looking, only in that worktree`() {
        let (a, b) = (worktree("a"), worktree("b")), model = show([a, b])
        model.removal = .checking(b)
        #expect(model.isChecking(b) && !model.isChecking(a) && !model.isChecking(worktree("b", identity: 2)))
        #expect(!model.canRemove(b) && model.canRemove(a) && model.canCompare(b))
        let summary = WorktreeDiffSummary(files: 2, addedLines: 1, removedLines: 1)
        let parts = WorktreePresentation.subtitleParts(of: b, isOnly: false, summary: summary, isChecking: true)
        #expect(parts.state == nil && parts.folder == "Conferindo…")
        #expect(WorktreePresentation.spokenName(of: b, isOnly: false, summary: summary, isChecking: true) == "feat/b, Conferindo…")
    }

    /// The person did not leave that row: they were in another one.
    @Test func `the arrows only end the look at the worktree they leave`() {
        let model = show([worktree("a"), worktree("b"), worktree("c")])
        var left = 0
        model.onLeaveRemoval = { left += 1 }
        model.removal = .checking(worktree("c"))
        model.moveSelection(delta: 1)
        #expect(left == 0)
        model.moveSelection(delta: 1)
        #expect(left == 0 && model.selectedPath == "/wt/c")
        model.moveSelection(delta: -1)
        #expect(left == 1)
    }
}
