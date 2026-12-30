import AppKit
import NexoProtocol
import Observation
import SwiftUI

/// Shared state between `WorkspaceController` and the SwiftUI worktrees panel.
@Observable
@MainActor
final class WorktreePanelModel {
    enum Content: Equatable {
        case loading
        case noRepository
        case unreadable
        case list([Worktree], truncated: Bool)
    }

    enum Focus: Hashable {
        case list
        case retry
        case create
        /// The menu of the selected worktree.
        case actions
        case close
    }

    /// Of a worktree of this project.
    enum Removal: Equatable {
        case none
        /// The service is looking at this one.
        case checking(Worktree)
        case underway
    }

    var theme: Theme
    /// The window has little height.
    var isCompact = false
    var report: WorktreeReport? { didSet { syncSelection() } }
    var isReading: Bool { didSet { if isReading != oldValue { syncSelection() } } }
    /// Folder of the active area, or `nil` for the project area.
    var activeFolder: String? {
        didSet {
            // Every update of the window writes it again, also between an arrow and Return.
            guard activeFolder != oldValue else { return }
            isChosen = false
            syncSelection()
        }
    }
    var onCanvasFolders: Set<String> { didSet { syncSelection() } }
    /// Lightweight diff summaries keyed by worktree path.
    var summaries: [String: WorktreeDiffSummary] = [:]
    /// Whether the single main worktree's status was read and confirmed clean (`treesSingle`).
    var isOnlyWorktreeClean = false
    /// Whether the last row makes another worktree.
    var canCreate = false { didSet { if canCreate != oldValue { syncSelection() } } }
    /// The branch that a given worktree is compared with, if any.
    @ObservationIgnored var compareTarget: (Worktree) -> String? = { _ in nil }
    /// Resolves whether a given worktree can be compared right now.
    @ObservationIgnored var canCompareWorktree: (Worktree) -> Bool = { _ in false }
    /// The same, to take it away.
    @ObservationIgnored var canRemoveWorktree: (Worktree) -> Bool = { _ in false }
    var removal = Removal.none { didSet { if removal != oldValue { syncSelection() } } }
    /// Of the selected row, or `createRow`.
    private(set) var selectedPath: String?
    /// The one whose menu is open.
    var menuWorktree: Worktree?
    var focus: Focus = .list
    /// Blue ring shows only after Tab or Shift+Tab, and hides on click.
    var showsFocusRing = false
    /// Stands for the path of the last row. No worktree has this one, which is not absolute.
    static let createRow = "+"
    /// The arrows chose the selected row. Until then it is the one of the active area.
    private var isChosen = false
    /// Tab or Shift+Tab moved focus to a specific stop.
    private var isFocusChosen = false
    /// Last selected worktree row, restored when Tab returns to the list from the create row.
    private var lastWorktreePath: String?

    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var path: String?
    }
    private(set) var scroll = Scroll()
    /// The rows whose middle is out of the list. One that nobody measured yet is not here.
    @ObservationIgnored private(set) var rowsOutOfView: Set<String> = []
    /// To VoiceOver.
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }

    let onSelect: (Worktree) -> Void
    @ObservationIgnored var onCreate: () -> Void = {}
    @ObservationIgnored var onOpenMenu: (Worktree) -> Void = { _ in }
    @ObservationIgnored var onCompare: (Worktree, _ target: String) -> Void = { _, _ in }
    @ObservationIgnored var onRemove: (Worktree) -> Void = { _ in }
    @ObservationIgnored var onLeaveRemoval: () -> Void = {}
    let onRetry: () -> Void
    let onClose: () -> Void

    init(
        theme: Theme, report: WorktreeReport?, isReading: Bool, activeFolder: String?, onCanvasFolders: Set<String>,
        onSelect: @escaping (Worktree) -> Void, onRetry: @escaping () -> Void, onClose: @escaping () -> Void
    ) {
        self.theme = theme
        self.report = report
        self.isReading = isReading
        self.activeFolder = activeFolder
        self.onCanvasFolders = onCanvasFolders
        self.onSelect = onSelect
        self.onRetry = onRetry
        self.onClose = onClose
        syncSelection()
    }

    var content: Content {
        switch report {
        case .repository(let items, let extent): .list(WorktreePresentation.ordered(items), truncated: extent == .truncated)
        case .noRepository: .noRepository
        // Also when there was nobody to ask.
        case .unreadable, nil: isReading ? .loading : .unreadable
        }
    }

    var worktrees: [Worktree] {
        if case .list(let items, _) = content { items } else { [] }
    }

    var activePath: String? {
        worktrees.first { WorktreePresentation.matches($0, activeFolder: activeFolder) }?.path
    }

    func isEnabled(_ worktree: Worktree) -> Bool {
        WorktreePresentation.isEnabled(worktree, onCanvas: onCanvasFolders)
    }

    func hasUniqueTitle(_ worktree: Worktree) -> Bool {
        let title = WorktreePresentation.title(of: worktree)
        return worktrees.count(where: { WorktreePresentation.title(of: $0) == title }) == 1
    }

    var enabledWorktrees: [Worktree] { worktrees.filter(isEnabled) }
    /// The rows the person can go to, in order.
    private var rows: [String] { enabledWorktrees.map(\.path) + (showsCreate ? [Self.createRow] : []) }
    /// Without a list there is no repository to make it in.
    var showsCreate: Bool { canCreate && !worktrees.isEmpty }

    /// The worktree that Tab comes back to, also from `Nova worktree`. The last one may lead nowhere by now.
    private var pathForTab: String? {
        let enabled = enabledWorktrees.map(\.path)
        return [lastWorktreePath, selectedPath, activePath].compactMap(\.self).first { enabled.contains($0) } ?? enabled.first
    }

    /// That one, when it has a menu. The main one has none.
    var selectedWithMenu: Worktree? {
        let path = pathForTab
        return worktrees.first { $0.path == path && !$0.isMain }
    }

    func isChecking(_ worktree: Worktree) -> Bool {
        if case .checking(let checked) = removal { WorktreePresentation.isSame(checked, worktree) } else { false }
    }

    /// The same worktree as the list has it now. `nil` when it is not there anymore, whatever took its folder, or when it is in
    /// another branch: the menu said the one of before, or the commit when there was none.
    private func listed(_ worktree: Worktree) -> Worktree? {
        worktrees.first {
            guard WorktreePresentation.isSame($0, worktree) else { return false }
            // By the bytes, as Git: two names that look the same may be two branches.
            guard let before = worktree.branch, let now = $0.branch else {
                return worktree.branch == nil && $0.branch == nil && $0.commit == worktree.commit
            }
            return now.utf8.elementsEqual(before.utf8)
        }
    }

    func canCompare(_ worktree: Worktree) -> Bool {
        listed(worktree).map(canCompareWorktree) ?? false
    }

    func canRemove(_ worktree: Worktree) -> Bool {
        removal != .underway && !isChecking(worktree) && listed(worktree).map(canRemoveWorktree) ?? false
    }

    var focusOrder: [Focus] {
        var stops: [Focus] = []
        if content == .unreadable {
            stops.append(.retry)
        } else if !enabledWorktrees.isEmpty {
            stops.append(.list)
        }
        if stops.contains(.list), selectedWithMenu != nil { stops.append(.actions) }
        if showsCreate { stops.append(.create) }
        stops.append(.close)
        return stops
    }

    func hideFocusRing() { showsFocusRing = false }

    /// Over a list it would cover the menu of the first row, so it comes with the keyboard.
    var showsClose: Bool { content == .noRepository || (focus == .close && isFocusChosen) }

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let current = stops.firstIndex(of: focus) ?? 0
        let next = stops[(current + step + stops.count) % stops.count]
        isFocusChosen = true
        showsFocusRing = true
        focus = next
        switch next {
        case .create:
            if let selectedPath, selectedPath != Self.createRow { lastWorktreePath = selectedPath }
            isChosen = true
            selectedPath = Self.createRow
            scroll(to: Self.createRow)
        case .list, .actions:
            let restored = pathForTab
            selectedPath = restored
            if let restored { scroll(to: restored) }
            if next == .actions, let worktree = selectedWithMenu {
                onAnnounce(SwiftUIButton.spokenName(WorktreePresentation.actionsTitle(of: worktree)))
            }
        case .retry, .close:
            break
        }
    }

    func select(_ worktree: Worktree) {
        guard isEnabled(worktree) else { return }
        onSelect(worktree)
    }

    /// With the branch that the menu said, even if it would be another one by now.
    func compare(_ worktree: Worktree, with target: String) {
        guard canCompare(worktree), let worktree = listed(worktree) else { return }
        onCompare(worktree, target)
    }

    func remove(_ worktree: Worktree) {
        guard canRemove(worktree), let worktree = listed(worktree) else { return }
        // Only one at a time, and the person has just left the other.
        if case .checking = removal { onLeaveRemoval() }
        onRemove(worktree)
    }

    func rowMoved(_ path: String, isInView: Bool) {
        if isInView { rowsOutOfView.remove(path) } else { rowsOutOfView.insert(path) }
    }

    func moveSelection(delta: Int) {
        let rows = rows
        guard !rows.isEmpty else {
            selectedPath = nil
            return
        }
        isChosen = true
        let index = rows.firstIndex { $0 == selectedPath }
        let chosen = rows[index.map { min(max($0 + delta, 0), rows.count - 1) } ?? 0]
        let isAnother = chosen != selectedPath
        selectedPath = chosen
        if chosen != Self.createRow {
            // What the service answers now would be about a row that the person left.
            if chosen != lastWorktreePath, case .checking(let checked) = removal, checked.path == lastWorktreePath {
                onLeaveRemoval()
            }
            lastWorktreePath = chosen
        }
        focus = chosen == Self.createRow ? .create : .list
        isFocusChosen = false
        scroll(to: chosen)
        guard isAnother else { return }
        if let worktree = worktrees.first(where: { $0.path == chosen }) {
            let isOnly = worktrees.count == 1
            onAnnounce(WorktreePresentation.spokenName(
                of: worktree, isOnly: isOnly, summary: summaries[worktree.path],
                isCleanOnly: isOnly && isOnlyWorktreeClean, hasUniqueTitle: hasUniqueTitle(worktree),
                isChecking: isChecking(worktree)
            ))
        } else {
            onAnnounce(WorktreePresentation.createTitle)
        }
    }

    /// Goes only to what the person sees selected, or activates the focused control. A selected row out of view just comes back into it.
    func confirmSelection() {
        switch focus {
        case .retry:
            if content == .unreadable { onRetry() }
        case .close:
            if isFocusChosen { onClose() }
        case .actions:
            guard isFocusChosen, let worktree = selectedWithMenu else { return }
            if rowsOutOfView.contains(worktree.path) { scroll(to: worktree.path) } else { onOpenMenu(worktree) }
        case .create:
            guard showsCreate else { return }
            if rowsOutOfView.contains(Self.createRow) { scroll(to: Self.createRow) } else { onCreate() }
        case .list:
            guard let selectedPath, rows.contains(selectedPath) else { return }
            if rowsOutOfView.contains(selectedPath) { return scroll(to: selectedPath) }
            if let worktree = enabledWorktrees.first(where: { $0.path == selectedPath }) {
                onSelect(worktree)
            } else if showsCreate {
                onCreate()
            }
        }
    }

    var shape: Metrics.WorktreePanel.Shape { content == .noRepository ? .noGit : .regular }

    var desiredHeight: CGFloat { desiredHeight(isCompact: isCompact) }

    func desiredHeight(isCompact: Bool) -> CGFloat {
        typealias P = Metrics.WorktreePanel
        let rowHeight = isCompact ? P.compactRowHeight : P.rowHeight
        return switch content {
        case .loading: P.loadingHeight
        case .noRepository: P.noGitHeight
        case .unreadable: P.errorHeight
        case .list(let items, let truncated):
            P.listMargin * 2
                + CGFloat(items.count) * rowHeight
                + CGFloat(max(0, items.count - 1)) * P.rowSpacing
                + (truncated ? P.truncatedTop + P.truncatedHeight : 0)
                + (showsCreate ? createTop(rows: items.count) + rowHeight : 0)
        }
    }

    /// Whether `Nova worktree` stays below the list, which scrolls without it.
    var hasFixedCreate: Bool { isCompact && showsCreate }

    /// The one it gets where there is only this much.
    func height(in room: CGFloat, isCompact: Bool) -> CGFloat {
        typealias P = Metrics.WorktreePanel
        let desired = desiredHeight(isCompact: isCompact)
        guard isCompact, desired > room, case .list(let items, _) = content else { return min(desired, room) }
        let around = P.listMargin
            + (showsCreate ? createTop(rows: items.count) + P.compactRowHeight + P.listMargin : 0)
        return min(room, around + ListMove.height(in: room - around, rows: items.count, of: P.compactRowHeight))
    }

    /// From the last worktree to the row that makes another. A project with a single one has no line between them.
    private func createTop(rows: Int) -> CGFloat {
        rows == 1 ? Metrics.WorktreePanel.rowSpacing : Metrics.Menu.dividerMargin.height * 2 + Metrics.border
    }

    private func scroll(to path: String?) {
        scroll.count += 1
        scroll.path = path
        // The list is about to bring it, and what the person does next already counts on it.
        if let path { rowsOutOfView.remove(path) }
    }

    private func syncSelection() {
        let paths = rows
        if !isChosen || selectedPath.map({ !paths.contains($0) }) != false {
            isChosen = false
            selectedPath = activePath.flatMap { paths.contains($0) ? $0 : nil } ?? paths.first
        }
        if let selectedPath, selectedPath != Self.createRow { lastWorktreePath = selectedPath }
        let stops = focusOrder
        if !isFocusChosen || !stops.contains(focus) {
            isFocusChosen = false
            if selectedPath == Self.createRow, stops.contains(.create) {
                focus = .create
            } else {
                focus = stops.first ?? .close
            }
        }
    }
}

/// AppKit container for the SwiftUI worktrees panel.
final class WorktreePanelHostView: NSView {
    let model: WorktreePanelModel
    private let hosting: NSHostingView<WorktreePanelView>
    /// The last one that opened. Its items do not keep it.
    private var openedMenu: WorktreeMenu?
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var showMenu: (NSMenu, CGPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }

    init(model: WorktreePanelModel) {
        self.model = model
        hosting = NSHostingView(rootView: WorktreePanelView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        model.onOpenMenu = { [weak self] in self?.openMenu(of: $0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    /// Above the bar of the worktrees, growing with its rows up to the free space. `end` is where something else starts.
    func frame(fitting area: CGRect, endingBefore end: CGFloat? = nil) -> CGRect {
        typealias P = Metrics.WorktreePanel
        typealias B = Metrics.WorktreeBar
        let shape = model.shape
        let bottom = min(area.height - B.margin - B.size.height - shape.barGap, end ?? area.height)
        let width = min(shape.width, max(0, area.width - shape.x * 2))
        let height = model.height(in: max(0, bottom - P.topMargin), isCompact: Self.isCompact(area))
        return CGRect(x: shape.x, y: bottom - height, width: width, height: height)
    }

    private static func isCompact(_ area: CGRect) -> Bool { area.height < Metrics.Modal.lowWindow }

    func place(in area: CGRect, endingBefore end: CGFloat) {
        let isCompact = Self.isCompact(area)
        if model.isCompact != isCompact { model.isCompact = isCompact }
        frame = frame(fitting: area, endingBefore: end)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: The menu of a worktree

    /// Below its button.
    private func openMenu(of worktree: Worktree) {
        guard let button = button(of: worktree) else { return }
        openMenu(of: worktree, at: CGPoint(x: 0, y: button.bounds.maxY), in: button)
    }

    private func button(of worktree: Worktree) -> WorktreeMenuButton? {
        first(WorktreeMenuButton.self, in: self) { WorktreePresentation.isSame($0.worktree, worktree) }
    }

    /// Where the person clicked, in window points. Returns whether there is a row with a menu there.
    func openMenu(at point: CGPoint) -> Bool {
        // What scrolled out of the list does not count.
        guard let row = first(WorktreeRowArea.self, in: self, where: {
            $0.bounds.intersection($0.visibleRect).contains($0.convert(point, from: nil))
        }) else { return false }
        openMenu(of: row.worktree, at: row.convert(point, from: nil), in: row)
        return true
    }

    /// Always straight from the event: macOS runs the window from inside the menu until it closes, and a task that opened it
    /// would hold every other one.
    private func openMenu(of worktree: Worktree, at point: CGPoint, in view: NSView) {
        let opened = WorktreeMenu(of: worktree, in: model) { [weak self] in self?.window != nil }
        let button = button(of: worktree)
        openedMenu = opened
        model.menuWorktree = worktree
        showMenu(opened.menu, point, view)
        model.menuWorktree = nil
        button?.findPointer()
    }

    /// What can be done may have changed while the menu is open.
    func updateMenu() { openedMenu?.update() }

    /// The menu has nothing to act on without the panel.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { openedMenu?.menu.cancelTracking() }
    }

    private func first<Found: NSView>(_ type: Found.Type, in view: NSView, where matches: (Found) -> Bool) -> Found? {
        if let found = view as? Found, matches(found) { return found }
        for subview in view.subviews {
            if let found = first(type, in: subview, where: matches) { return found }
        }
        return nil
    }
}

private struct WorktreePanelView: View {
    private typealias P = Metrics.WorktreePanel
    @Bindable var model: WorktreePanelModel
    @FocusState private var focusedControl: WorktreePanelModel.Focus?

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var rowRadius: CGFloat { model.isCompact ? P.compactRowRadius : P.rowRadius }

    var body: some View {
        VStack(spacing: 0) { contentSection }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .topTrailing) { closeButton }
            // The place says what the panel is. Only VoiceOver needs the name.
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Worktrees")
            .plainCard(radius: model.isCompact ? Metrics.Modal.compact.radius : P.radius, theme: model.theme)
            .onChange(of: focusedControl) { _, target in
                if let target { model.focus = target }
            }
            .onChange(of: model.focus) { _, focus in
                switch focus {
                case .close, .retry, .create: focusedControl = focus
                // The button of the menu is not of SwiftUI.
                case .list, .actions: focusedControl = nil
                }
            }
            .onChange(of: model.showsFocusRing) { _, shows in
                if shows, model.focus != .list, model.focus != .actions { focusedControl = model.focus }
            }
    }

    /// The last stop of Tab, and always there for VoiceOver. On the screen it takes the corner only when there is something to
    /// show it for: a click outside and Esc close the panel too.
    private var closeButton: some View {
        Button(action: model.onClose) {
            ZStack {
                if model.showsClose {
                    Circle().fill(tokens.dialogBackground.swiftUI)
                    SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.secondary)
                }
            }
            .frame(width: P.closeHit, height: P.closeHit)
            .contentShape(Rectangle())
        }
        .buttonStyle(PassingButtonStyle(isShown: model.showsClose))
        .focused($focusedControl, equals: .close)
        .focusOutline(model.showsFocusRing && model.focus == .close, radius: P.closeHit / 2, tokens: tokens)
        .accessibilityLabel("Fechar")
        .padding(.top, P.closeTop)
        .padding(.trailing, P.closeTrailing)
    }

    @ViewBuilder
    private var contentSection: some View {
        switch model.content {
        case .loading:
            HStack(spacing: Metrics.WorktreeCard.workingGap) {
                WorkingMark(size: Metrics.WorktreeCard.working, tokens: tokens)
                Text("Localizando as worktrees…")
                    .font(Fonts.body.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
            }
            .padding(.horizontal, P.messageHorizontal)
            .frame(maxWidth: .infinity, minHeight: P.loadingHeight, maxHeight: P.loadingHeight, alignment: .leading)
        case .noRepository:
            messageBox(gap: P.noGitGap) {
                Text("Esta pasta não usa Git.")
                    .font(Fonts.body.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                Text("Abra um repositório para ver as branches.")
                    .font(Fonts.worktreeLabel(.regular).swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
            }
        case .unreadable:
            messageBox(gap: P.retryGap) {
                Text("Não foi possível ler as worktrees.")
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                SmallWorktreeButton(title: "Tentar de novo", tokens: tokens, action: model.onRetry)
                    .focused($focusedControl, equals: .retry)
                    .focusOutline(
                        model.showsFocusRing && model.focus == .retry, radius: Metrics.Button.smallHeight / 2,
                        gap: Metrics.Button.ringGap, tokens: tokens
                    )
            }
        case .list(let items, let truncated):
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: P.rowSpacing) {
                        ForEach(items, id: \.path) { worktree in
                            row(of: worktree, isOnly: items.count == 1)
                                .onRowMoved { model.rowMoved(worktree.path, isInView: $0) }
                                .scrollTarget(worktree.path, room: P.fade)
                        }
                        if truncated {
                            Text(WorktreePresentation.truncatedNotice(count: items.count))
                                .font(Fonts.caption.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .lineLimit(1)
                                .frame(height: P.truncatedHeight)
                                .padding(.leading, P.rowLeading)
                                .padding(.top, P.truncatedTop - P.rowSpacing)
                        }
                        if model.showsCreate, !model.hasFixedCreate { createRow(isDivided: items.count > 1) }
                    }
                    .padding(.horizontal, P.listMargin)
                    .padding(.bottom, model.hasFixedCreate ? 0 : P.listMargin)
                }
                .scrollIndicators(.never)
                .fadedEnd(tokens.dialogBackground, height: P.fade)
                // The one in use may be far down, and the main one is always the last.
                .onAppear { if let path = model.selectedPath { proxy.scrollTo(ListMove.Place(path: path)) } }
                .onChange(of: model.scroll) { _, scroll in
                    if let path = scroll.path { proxy.scrollTo(ListMove.Place(path: path)) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, P.listMargin)
            if model.hasFixedCreate {
                VStack(alignment: .leading, spacing: P.rowSpacing) { createRow(isDivided: items.count > 1) }
                    .padding(.horizontal, P.listMargin)
                    .padding(.bottom, P.listMargin)
            }
        }
    }

    /// The button of the menu is beside the one that leads to the area, and not inside it: its click does nothing else.
    private func row(of worktree: Worktree, isOnly: Bool) -> some View {
        WorktreeRowView(
            worktree: worktree,
            isSelected: model.selectedPath == worktree.path,
            isEnabled: model.isEnabled(worktree),
            isOnly: isOnly,
            summary: model.summaries[worktree.path],
            isCleanOnly: isOnly && model.isOnlyWorktreeClean,
            hasUniqueTitle: model.hasUniqueTitle(worktree),
            isChecking: model.isChecking(worktree),
            selectedTitle: tokens.text,
            ending: worktree.isMain ? .nothing : .menu,
            isCompact: model.isCompact,
            tokens: tokens
        ) {
            model.select(worktree)
        }
        .background {
            if !worktree.isMain { WorktreeRowMark(worktree: worktree).allowsHitTesting(false).accessibilityHidden(true) }
        }
        .overlay(alignment: .trailing) {
            if !worktree.isMain {
                WorktreeMenuMark(
                    worktree: worktree,
                    isOpen: model.menuWorktree.map { WorktreePresentation.isSame($0, worktree) } ?? false,
                    theme: model.theme
                ) {
                    model.onOpenMenu(worktree)
                }
                .frame(width: P.menuButton, height: P.menuButton)
                .focusOutline(
                    model.showsFocusRing && model.focus == .actions && model.selectedPath == worktree.path,
                    radius: P.menuButtonRadius, tokens: tokens
                )
                .padding(.trailing, P.menuButtonTrailing)
            }
        }
    }

    @ViewBuilder
    private func createRow(isDivided: Bool) -> some View {
        let isSelected = model.selectedPath == WorktreePanelModel.createRow
        if isDivided {
            PanelDivider(color: tokens.dialogBorder)
                .padding(.horizontal, Metrics.Menu.dividerMargin.width)
                .padding(.vertical, Metrics.Menu.dividerMargin.height - P.rowSpacing)
        }
        Button { model.onCreate() } label: {
            PanelRow(
                icon: .plus, title: WorktreePresentation.createTitle, detail: "Criar ou usar uma branch existente",
                isSelected: isSelected, selectedTitle: tokens.text, ending: .nothing, isCompact: model.isCompact, tokens: tokens
            )
        }
        .buttonStyle(.clickable)
        .focused($focusedControl, equals: .create)
        .focusOutline(model.showsFocusRing && model.focus == .create, radius: rowRadius, tokens: tokens)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onRowMoved { model.rowMoved(WorktreePanelModel.createRow, isInView: $0) }
        .scrollTarget(WorktreePanelModel.createRow)
    }

    private func messageBox<Message: View>(
        gap: CGFloat, @ViewBuilder _ content: () -> Message
    ) -> some View {
        VStack(alignment: .leading, spacing: gap) {
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, P.messageHorizontal)
        .padding(.top, P.textTop)
    }
}

/// One worktree row, shared between the worktrees panel and "Neste workspace" in the projects panel.
struct WorktreeRowView: View {
    private typealias P = Metrics.WorktreePanel
    let worktree: Worktree
    let isSelected: Bool
    let isEnabled: Bool
    /// The project has no other worktree.
    let isOnly: Bool
    /// Lightweight diff summary when available.
    var summary: WorktreeDiffSummary? = nil
    /// Whether the single main worktree's status was read and confirmed clean.
    var isCleanOnly: Bool = false
    /// Whether this worktree's title is unique in its list.
    var hasUniqueTitle: Bool = false
    /// The service is looking at whether it can leave.
    var isChecking = false
    /// The two panels differ in it.
    let selectedTitle: ColorValue
    var ending = PanelRow.Ending.arrow
    var isCompact = false
    /// To be under other rows.
    var margins = PanelRow.Margins()
    let tokens: Tokens
    let action: () -> Void

    private var title: String { WorktreePresentation.title(of: worktree) }
    private var parts: (state: String?, folder: String) {
        WorktreePresentation.subtitleParts(
            of: worktree, isOnly: isOnly, summary: summary, isCleanOnly: isCleanOnly, hasUniqueTitle: hasUniqueTitle,
            isChecking: isChecking
        )
    }
    private var spokenName: String {
        WorktreePresentation.spokenName(
            of: worktree, isOnly: isOnly, summary: summary, isCleanOnly: isCleanOnly, hasUniqueTitle: hasUniqueTitle,
            isChecking: isChecking
        )
    }

    var body: some View {
        if isEnabled {
            Button(action: action) {
                rowContent
            }
            .buttonStyle(.clickable)
            .accessibilityLabel(spokenName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            Button(action: {}) {
                rowContent
            }
            .buttonStyle(DisabledRowButtonStyle())
            .disabled(true)
            .accessibilityLabel(spokenName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    /// Keeps the exact disabled row appearance without dimming or adding a pointer click area.
    private struct DisabledRowButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
        }
    }

    private var rowContent: some View {
        PanelRow(
            icon: nil, title: title, state: parts.state, detail: parts.folder, counts: summary, isSelected: isSelected, isEnabled: isEnabled,
            selectedTitle: selectedTitle, ending: ending, isCompact: isCompact, margins: margins, tokens: tokens
        )
    }
}

/// What every row about a worktree or a branch looks like.
struct PanelRow: View {
    private typealias P = Metrics.WorktreePanel

    /// What is after the text.
    enum Ending {
        /// Unless it leads nowhere.
        case arrow
        /// Room for the button of a menu, which is not part of the row.
        case menu
        case nothing
    }

    /// Before the icon and after it.
    struct Margins {
        var leading = Metrics.WorktreePanel.rowLeading
        var iconGap = Metrics.WorktreePanel.rowIconGap
    }

    /// `nil` for the one of a branch.
    let icon: Icon?
    let title: String
    /// Stays whole, and `detail` gives way.
    var state: String?
    let detail: String
    /// Get their colors where `detail` ends with them.
    var counts: WorktreeDiffSummary?
    let isSelected: Bool
    /// Otherwise it leads nowhere.
    var isEnabled = true
    let selectedTitle: ColorValue
    var ending = Ending.arrow
    /// For a window with little height.
    var isCompact = false
    var margins = Margins()
    let tokens: Tokens
    @State private var isHovered = false

    private var titleColor: ColorValue {
        guard isEnabled else { return tokens.secondary }
        return isSelected ? selectedTitle : tokens.text
    }

    private var coloredDetail: AttributedString {
        guard let counts else { return AttributedString(detail) }
        return WorktreePresentation.colored(detail, added: counts.addedLines, removed: counts.removedLines, tokens: tokens)
    }

    private var height: CGFloat { isCompact ? P.compactRowHeight : P.rowHeight }

    private var background: Color {
        if isSelected { return tokens.selectedRowBackground.swiftUI }
        guard isEnabled, isHovered, let highlight = Surface.pointer(.hovered, tokens.theme) else { return .noFill }
        return highlight.swiftUI
    }

    var body: some View {
        HStack(spacing: 0) {
            let color = isSelected ? tokens.blue : tokens.secondary
            Group {
                if let icon {
                    SwiftUIIcon(icon: icon, size: P.rowIcon, color: color)
                } else {
                    WorktreeIconView(icon: .branch, size: P.rowIcon, color: color)
                }
            }
            .padding(.trailing, margins.iconGap)
            VStack(alignment: .leading, spacing: P.rowTextGap) {
                Text(title)
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle(titleColor.swiftUI)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 0) {
                    if let state {
                        Text(state + WorktreePresentation.subtitleSeparator)
                            .fixedSize()
                    }
                    Text(coloredDetail)
                        .truncationMode(.middle)
                }
                .font(Fonts.caption.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isEnabled, ending == .arrow {
                SwiftUIIcon(icon: .arrow, size: P.rowArrow, color: tokens.secondary)
            }
        }
        .padding(.leading, margins.leading)
        .padding(.trailing, ending == .menu ? P.menuButtonTrailing + P.menuButton + P.menuButtonGap : P.rowTrailing)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: isCompact ? P.compactRowRadius : P.rowRadius).fill(background))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}
