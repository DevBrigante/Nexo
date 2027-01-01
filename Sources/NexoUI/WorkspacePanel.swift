import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// The places this build can show besides the terminals. An incomplete layout cannot tell how many there are.
enum ProjectContents: Equatable, Sendable {
    case unknown
    case known([CanvasNode.Kind: Int])

    init(nodes: [CanvasNode], showing kinds: Set<CanvasNode.Kind>) {
        var counts: [CanvasNode.Kind: Int] = [:]
        for node in nodes where !node.isTerminal && kinds.contains(node.kind) {
            counts[node.kind, default: 0] += 1
        }
        self = .known(counts)
    }

    init(_ layout: LayoutReadResult, showing kinds: Set<CanvasNode.Kind>) {
        switch layout {
        case .missing: self = .known([:])
        case .current(let document): self.init(nodes: document.nodes, showing: kinds)
        case .partial, .damaged, .unreadable, .newerVersion: self = .unknown
        }
    }

    @MainActor var text: String? {
        guard case .known(let counts) = self else { return nil }
        let total = counts.values.reduce(0, +)
        guard total > 0 else { return "Vazio" }
        // For the person, one in Markdown is a note like the other.
        let notes: Set = [NoteFrameView.element.kind, MarkdownFrameView.element.kind]
        if notes.isSuperset(of: counts.keys) { return total == 1 ? "1 nota" : "\(total) notas" }
        return ElementCount.text(total, areTerminals: false)
    }
}

/// Short folder status shown in place of the branch in the workspace panel.
enum FolderBadge: Equatable, Sendable {
    case moved
    case volumeMissing
    case denied
    case notResponding

    init?(_ report: FolderReport) {
        switch report {
        case .ready: return nil
        case .missing: self = .moved
        case .volumeMissing: self = .volumeMissing
        case .denied: self = .denied
        case .notResponding: self = .notResponding
        }
    }

    /// The same words, wherever a folder shows.
    init?(_ folder: Worktree.Folder) {
        switch folder {
        case .ready: return nil
        case .missing: self = .moved
        case .volumeMissing: self = .volumeMissing
        case .denied: self = .denied
        case .notResponding: self = .notResponding
        }
    }

    var text: String {
        switch self {
        case .moved: "Pasta movida"
        case .volumeMissing: "Disco desconectado"
        case .denied: "Sem acesso"
        case .notResponding: "Pasta indisponível"
        }
    }
}

/// Shared state between `WorkspaceController` and the list of the projects: the panel, or the sidebar, which stays while the
/// person goes from one to another.
@Observable
@MainActor
final class WorkspacePanelModel {
    enum Selection: Hashable {
        case project(UUID)
        case worktree(String)
    }

    enum Focus: Hashable {
        case filter
        case clearFilter
        case list
        /// The menu of the project that is selected.
        case options
        case newWorkspace
        case openFolder
        case close
    }

    enum Style { case panel, sidebar }

    /// What the menu of a project does.
    struct Actions {
        var edit: (UUID) -> Void = { _ in }
        var reveal: (UUID) -> Void = { _ in }
        var remove: (UUID) -> Void = { _ in }
        /// Why it cannot leave the list. `nil` when it can.
        var whyStays: (UUID) -> String? = { _ in nil }
    }

    let style: Style
    var theme: Theme
    var list: WorkspaceList { didSet { syncSelection() } }
    var activeID: UUID?
    let home: String
    /// The canvas without a project. It is always there, after the list, and nothing can be done to it but going there.
    let noProject: Workspace
    var terminalCounts: [UUID: Int] = [:] { didSet { syncSelection() } }
    /// Without the service nobody knows how many there are, and none in the list does not mean that a project is empty.
    var knowsTerminals = true
    /// The service could not read the last session. Its terminals may still come back, and until then a project without any is not empty.
    var mayMissTerminals = false
    var projectContents: [UUID: ProjectContents] = [:]
    var runningProjects: Set<UUID> = []
    /// What the project on the screen says in place of its branch, when the area in use is of another worktree.
    var activeAreaLabel: String?
    var folderBadges: [UUID: FolderBadge] = [:]
    /// Without the main one, which the bar of the worktrees leads to.
    var worktrees: [Worktree] = [] { didSet { syncSelection() } }
    var worktreesTruncated = false { didSet { onRowsChange() } }
    var onCanvasFolders: Set<String> = [] { didSet { syncSelection() } }
    /// Projects whose folder may be closed to Nexo. What the list says of their Git waits until Git says it again.
    var unconfirmed: Set<UUID> = []
    var onEdit: (() -> Void)?
    var query = "" {
        didSet {
            if query != oldValue {
                onEdit?()
                showsFocusRing = false
            }
            syncSelection(reset: true)
            // What a filter found, or that it found nothing, is at the top, whatever got selected.
            scroll(to: isFiltering ? nil : selection)
        }
    }
    var selection: Selection?
    var focus: Focus = .filter
    var isFilterFocused = false
    /// Blue ring shows only after Tab or Shift+Tab, and hides on click or typing.
    var showsFocusRing = false

    var selectedID: UUID? {
        get { if case .project(let id) = selection { id } else { nil } }
        set { selection = newValue.map(Selection.project) }
    }

    var selectedWorktreePath: String? {
        if case .worktree(let path) = selection { path } else { nil }
    }

    /// Where the list was last asked to go: a row or, without one, the top. Each request counts, also to the same place.
    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: Selection?
    }
    private(set) var scroll = Scroll()
    /// The rows whose middle is out of the list. One that nobody measured yet is not here.
    @ObservationIgnored private(set) var rowsOutOfView: Set<Selection> = []
    /// To VoiceOver.
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    /// Moves the keyboard back to the filter field when the focused stop disappears.
    @ObservationIgnored var onFocusFilter: () -> Void = {}
    /// The rows are not the same any more, and the panel is as tall as they are.
    @ObservationIgnored var onRowsChange: () -> Void = {}
    @ObservationIgnored var onNewWorkspace: () -> Void = {}
    @ObservationIgnored var actions = Actions()
    /// Opens the menu of this project below its button.
    @ObservationIgnored var onOpenMenu: (UUID) -> Void = { _ in }
    /// Whose menu is open.
    var menuID: UUID?
    /// Of the last key. The Esc that came with one takes only it away, and the panel stays.
    @ObservationIgnored var pendingAccent: PendingAccent?

    let onSelect: (UUID) -> Void
    let onSelectWorktree: (Worktree) -> Void
    let onOpenFolder: () -> Void
    let onClose: () -> Void

    init(
        theme: Theme, list: WorkspaceList, activeID: UUID?, home: String,
        onSelect: @escaping (UUID) -> Void, onOpenFolder: @escaping () -> Void, onClose: @escaping () -> Void,
        onSelectWorktree: @escaping (Worktree) -> Void = { _ in }, style: Style = .panel, noProject: UUID = firstProject
    ) {
        self.noProject = NoProject.workspace(noProject, home: home)
        self.style = style
        self.theme = theme
        self.list = list
        self.activeID = activeID
        self.home = home
        self.onSelect = onSelect
        self.onSelectWorktree = onSelectWorktree
        self.onOpenFolder = onOpenFolder
        self.onClose = onClose
        selection = .project(activeID ?? list.workspaces.first?.id ?? noProject)
        focus = firstFocus
    }

    /// Without a project there is nothing to look for.
    var hasFilter: Bool { !list.workspaces.isEmpty }
    /// Where the keyboard is while the person did not take it anywhere else.
    var firstFocus: Focus { hasFilter ? .filter : .list }

    var isFiltering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The panel starts with the ones used last. In the sidebar no row moves when the person goes to another.
    var results: [Workspace] {
        let found = list.matching(query)
        return style == .sidebar ? ProjectStrip.byName(found) : found
    }

    /// Projects with live terminals hidden by the active filter.
    var backgroundProjects: [Workspace] {
        guard isFiltering, style == .panel else { return [] }
        let shown = Set(results.map(\.id))
        return list.workspaces.filter { !shown.contains($0.id) && terminalCount(of: $0.id) > 0 }
    }

    var visibleProjects: [Workspace] { results + backgroundProjects }

    /// "Neste projeto" only shows without a filter, and when there is something besides the main worktree.
    var showsWorktrees: Bool { style == .panel && !isFiltering && !worktrees.isEmpty }

    func isWorktreeEnabled(_ worktree: Worktree) -> Bool {
        WorktreePresentation.isEnabled(worktree, onCanvas: onCanvasFolders)
    }

    var navigableItems: [Selection] {
        var items = visibleProjects.map { Selection.project($0.id) }
        if showsWorktrees {
            items += worktrees.filter(isWorktreeEnabled).map { .worktree($0.path) }
        }
        return items + [.project(noProject.id)]
    }

    /// Of the size of the window.
    var look = Metrics.WorkspacePanel.Look.regular

    /// As tall as the rows, the titles and what the filter did not find.
    func listHeight(_ look: Metrics.WorkspacePanel.Look) -> CGFloat {
        typealias P = Metrics.WorkspacePanel
        var height = results.isEmpty && hasFilter ? look.messageHeight : CGFloat(results.count) * look.row.height
        let background = backgroundProjects.count
        if background > 0 { height += look.divider + P.sectionTitle + CGFloat(background) * look.row.height }
        if showsWorktrees {
            height += look.divider + P.sectionTitle + CGFloat(worktrees.count) * look.worktree
            if worktreesTruncated { height += P.truncatedLine }
        }
        return height
    }

    func isDuplicateName(_ workspace: Workspace) -> Bool {
        list.workspaces.filter { $0.name == workspace.name }.count > 1
    }

    func terminalCount(of id: UUID) -> Int { terminalCounts[id] ?? 0 }

    /// Whether the row has the dot. The programs of the project on the screen are already in view.
    func hasRunning(_ id: UUID) -> Bool { id != activeID && runningProjects.contains(id) }

    func displayName(of workspace: Workspace) -> String { CleanName.clean(workspace.name) }

    static let noGit = "Sem Git"
    static let detachedHead = "HEAD destacado"

    static func branchLabel(of workspace: Workspace) -> String? {
        guard let usesGit = workspace.usesGit else { return nil }
        guard usesGit else { return noGit }
        return workspace.branch.map(CleanName.clean) ?? detachedHead
    }

    /// The second line of a row: what is wrong with the folder, the path or the branch, and how much is on the canvas.
    /// The first may have any length, and gives way to the second, which is `nil` while nobody knows.
    func subtitleParts(of workspace: Workspace) -> (descriptor: String?, count: String?) {
        let countText = contentsText(of: workspace.id)
        // Its folder is not what tells it from the others.
        if workspace.id == noProject.id { return (countText == nil ? path(of: workspace) : nil, countText) }
        if let badge = folderBadges[workspace.id] { return (badge.text, countText) }
        if style == .sidebar || isFiltering || isDuplicateName(workspace) {
            return (path(of: workspace), countText)
        }
        // The line always says something.
        guard !unconfirmed.contains(workspace.id) else { return (countText == nil ? path(of: workspace) : nil, countText) }
        let areaLabel = workspace.id == activeID ? activeAreaLabel : nil
        let label = areaLabel ?? Self.branchLabel(of: workspace)
        return (label ?? (countText == nil ? path(of: workspace) : nil), countText)
    }

    private func contentsText(of id: UUID) -> String? {
        guard knowsTerminals else { return nil }
        let count = terminalCount(of: id)
        if count > 0 { return ElementCount.text(count, areTerminals: true) }
        return mayMissTerminals ? nil : projectContents[id]?.text
    }

    private func path(of workspace: Workspace) -> String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: home))
    }

    nonisolated static let subtitleSeparator = WorktreePresentation.subtitleSeparator

    /// The whole line, as VoiceOver reads it.
    func subtitle(of workspace: Workspace) -> String {
        let parts = subtitleParts(of: workspace)
        return [parts.descriptor, parts.count].compactMap { $0 }.joined(separator: Self.subtitleSeparator)
    }

    private func scroll(to target: Selection?) {
        scroll.count += 1
        scroll.target = target
        // The list is about to bring the selected row, and what the person does next already counts on it.
        if let selection { rowsOutOfView.remove(selection) }
    }

    func rowMoved(_ row: Selection, isInView: Bool) {
        if isInView { rowsOutOfView.remove(row) } else { rowsOutOfView.insert(row) }
    }

    func moveSelection(delta: Int) {
        let items = navigableItems
        guard !items.isEmpty else {
            selection = nil
            return
        }
        let enteredList = focus != .filter && focus != .list
        if enteredList { focus = .list }
        let index = items.firstIndex { $0 == selection }
        let chosen = items[index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0]
        let isAnother = chosen != selection
        selection = chosen
        // The end of the list fades, and the one before the next row is out of that. The last one is out of what scrolls.
        if chosen != items.last {
            let scrollable = Array(items.dropLast())
            let target = if index == nil, let end = scrollable.firstIndex(of: chosen), scrollable.indices.contains(end + 1) {
                scrollable[end + 1]
            } else {
                ListMove.target(from: index.map { items[$0] }, to: chosen, in: scrollable)
            }
            scroll(to: target)
        }
        if isAnother || enteredList, let name = spokenName(of: chosen) { onAnnounce(name) }
    }

    /// With the path, when the name alone does not tell which one it is.
    private func spokenName(of row: Selection) -> String? {
        switch row {
        case .project(noProject.id): return spokenNoProject
        case .project(let id):
            guard let workspace = list.workspace(id) else { return nil }
            let name = displayName(of: workspace)
            return isDuplicateName(workspace) ? "\(name), \(path(of: workspace))" : name
        case .worktree(let path):
            return worktrees.first { $0.path == path }.map { WorktreePresentation.spokenName(of: $0, isOnly: false) }
        }
    }

    /// As VoiceOver reads its row.
    var spokenNoProject: String {
        let running = hasRunning(noProject.id) ? "em execução em segundo plano" : nil
        return [noProject.name, contentsText(of: noProject.id), running].compactMap(\.self).joined(separator: ", ")
    }

    /// Opens only what the person sees selected. A selected row out of view just comes back into it.
    func confirmSelection() {
        guard let selection, navigableItems.contains(selection) else { return }
        guard !rowsOutOfView.contains(selection) else { return scroll(to: selection) }
        switch selection {
        case .project(let id): onSelect(id)
        case .worktree(let path):
            if let worktree = worktrees.first(where: { $0.path == path }) { onSelectWorktree(worktree) }
        }
    }

    var focusOrder: [Focus] {
        var stops: [Focus] = hasFilter ? [.filter] : []
        if results.isEmpty, hasFilter { stops.append(.clearFilter) }
        if !navigableItems.isEmpty { stops.append(.list) }
        if let id = selectedID, visibleProjects.contains(where: { $0.id == id }) { stops.append(.options) }
        stops.append(.newWorkspace)
        // The button that opens the sidebar is always there, and closes it.
        if style == .panel { stops += [.openFolder, .close] }
        return stops
    }

    static func optionsTitle(of workspace: Workspace) -> String { "Opções de \(CleanName.clean(workspace.name))" }
    static let newWorkspaceTitle = "Novo projeto…"

    static let closeTitle = "Fechar"
    static let clearTitle = "Limpar filtro"
    var openFolderTitle: String { hasFilter ? "Abrir outra pasta…" : WelcomeModel.openFolderTitle }

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let current = stops.firstIndex(of: focus) ?? 0
        focus = stops[(current + step + stops.count) % stops.count]
        showsFocusRing = true
        // The keyboard is with the panel, and VoiceOver would not say which button has the ring, or which row is selected.
        switch focus {
        case .clearFilter: onAnnounce(SwiftUIButton.spokenName(Self.clearTitle))
        case .options:
            if let workspace = selectedID.flatMap(list.workspace) {
                onAnnounce(SwiftUIButton.spokenName(Self.optionsTitle(of: workspace)))
            }
        case .newWorkspace: onAnnounce(SwiftUIButton.spokenName(Self.newWorkspaceTitle))
        case .openFolder: onAnnounce(SwiftUIButton.spokenName(openFolderTitle))
        case .close: onAnnounce(SwiftUIButton.spokenName(Self.closeTitle))
        case .list:
            if selection == nil { selection = navigableItems.first }
            if let name = selection.flatMap(spokenName) { onAnnounce(name) }
        case .filter: break
        }
    }

    func hideFocusRing() { showsFocusRing = false }

    func clearFilter() {
        query = ""
        selection = .project(activeID ?? list.workspaces.first?.id ?? noProject.id)
    }

    private func syncSelection(reset: Bool = false) {
        defer { onRowsChange() }
        let items = navigableItems
        let defaultSelection = activeID.map(Selection.project) ?? items.first
        if reset {
            // Only the arrows get to the projects in the background.
            selection = isFiltering ? results.first.map { Selection.project($0.id) } : defaultSelection
        } else if let current = selection, items.contains(current) {
            // Keep the current row.
        } else {
            // No other takes the place of a row that left the filter: a Return already on its way would open it.
            selection = isFiltering ? nil : defaultSelection
        }
        if !focusOrder.contains(focus) || (focus == .list && selection == nil && hasFilter) {
            focus = firstFocus
            onFocusFilter()
        }
    }
}

/// What a list in SwiftUI tells the view that has it.
struct WorkspaceListLinks {
    let onFieldReady: (NSTextField) -> Void
    let onClearFocus: () -> Void
    let onTab: (Int) -> Void
}

/// AppKit container for a list of the projects. The keyboard works here as in `SearchPanelHostView`.
class WorkspaceListHostView: NSView {
    let model: WorkspacePanelModel
    private(set) weak var filterField: NSTextField?
    var clipboard: any Clipboard = SystemClipboard()
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var showMenu: (NSMenu, CGPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// The last one that opened. Its items do not keep it.
    private var openedMenu: WorkspaceMenu?
    private var pendingFocus = false
    private var content: NSView?
    /// From the edge of the card to the box around the field.
    var fieldInset: CGFloat { model.look.padding }

    init(model: WorkspacePanelModel) {
        self.model = model
        super.init(frame: .zero)
        model.onFocusFilter = { [weak self] in
            guard let self, hasKeyboard else { return }
            focusFilter()
        }
        model.onRowsChange = { [weak self] in self?.placeAgain() }
        model.onOpenMenu = { [weak self] in self?.openMenu(of: $0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    final var links: WorkspaceListLinks {
        WorkspaceListLinks(
            onFieldReady: { [weak self] in self?.fieldIsReady($0) }, onClearFocus: { [weak self] in self?.focusFilter() },
            onTab: { [weak self] in self?.moveFocus(step: $0) }
        )
    }

    final func host(_ view: NSView) {
        content = view
        addSubview(view)
    }

    private func fieldIsReady(_ field: NSTextField) {
        filterField = field
        guard pendingFocus else { return }
        pendingFocus = false
        window?.makeFirstResponder(field)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        content?.frame = bounds
    }

    /// Whether what is typed comes here.
    var hasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    func focusFilter() {
        model.focus = model.firstFocus
        guard model.hasFilter else {
            // The rows are all there is.
            pendingFocus = false
            model.isFilterFocused = false
            window?.makeFirstResponder(self)
            return
        }
        layoutSubtreeIfNeeded()
        if let filterField {
            pendingFocus = false
            if window?.firstResponder === filterField || window?.firstResponder === filterField.currentEditor() {
                model.isFilterFocused = true
            } else {
                window?.makeFirstResponder(filterField)
            }
        } else {
            pendingFocus = true
        }
    }

    func moveFocus(step: Int) {
        model.moveFocus(step: step)
        if model.focus == .filter {
            focusFilter()
        } else {
            // The person went on before the field came.
            pendingFocus = false
            model.isFilterFocused = false
            if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        }
        // The one that lost the keyboard may have put the ring away.
        model.showsFocusRing = true
    }

    func activateFocused() {
        switch model.focus {
        case .filter, .list:
            model.confirmSelection()
        case .clearFilter:
            model.clearFilter()
            focusFilter()
        case .options:
            if let id = model.selectedID { model.onOpenMenu(id) }
        case .newWorkspace:
            model.onNewWorkspace()
        case .openFolder:
            model.onOpenFolder()
        case .close:
            model.onClose()
        }
    }

    // MARK: The menu of a project

    private func openMenu(of id: UUID) {
        guard let button = firstInside(WorkspaceMenuButton.self, where: { $0.workspace.id == id }) else { return }
        openMenu(of: id, at: CGPoint(x: 0, y: button.bounds.maxY), in: button)
    }

    /// Where the person clicked, in window points. Returns whether there is a project there.
    func openMenu(at point: CGPoint) -> Bool {
        // What scrolled out of the list does not count.
        guard let row = firstInside(WorkspaceRowArea.self, where: {
            $0.bounds.intersection($0.visibleRect).contains($0.convert(point, from: nil))
        }) else { return false }
        openMenu(of: row.id, at: row.convert(point, from: nil), in: row)
        return true
    }

    /// Always straight from the event, as the menu of a worktree.
    private func openMenu(of id: UUID, at point: CGPoint, in view: NSView) {
        guard let workspace = model.list.workspace(id) else { return }
        let opened = WorkspaceMenu(of: workspace, in: model) { [weak self] in self?.window != nil }
        openedMenu = opened
        model.menuID = id
        showMenu(opened.menu, point, view)
        model.menuID = nil
        firstInside(WorkspaceMenuButton.self, where: { $0.workspace.id == id })?.findPointer()
    }

    /// What can be done may have changed while the menu is open.
    func updateMenu() { openedMenu?.update() }

    /// The menu has nothing to act on without the list.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { openedMenu?.menu.cancelTracking() }
    }

    /// A press in the card, in points of the window. The ring goes away, and then no button may keep the keyboard: Return would
    /// press one that nothing shows. The box around the field is for its text, as in `FormField`. Returns whether the press
    /// ends here.
    func takesPress(at point: CGPoint) -> Bool {
        model.hideFocusRing()
        guard let filterField, !filterField.bounds.contains(filterField.convert(point, from: nil)) else { return false }
        let isInBox = box(of: filterField).contains(convert(point, from: nil))
        guard isInBox || ![.filter, .list].contains(model.focus) else { return false }
        if !filterField.hasKeyboard {
            focusFilter()
            filterField.goToEnd()
        }
        // A button under the pointer still gets it.
        return !ClickArea.isShown(at: point, in: self)
    }

    private func box(of field: NSTextField) -> CGRect {
        let text = convert(field.bounds, from: field), height = Metrics.Field.height, side = fieldInset
        return CGRect(x: side, y: text.midY - height / 2, width: bounds.width - side * 2, height: height)
    }

    /// What is typed on the list or on a button goes on with the text of the field.
    override func keyDown(with event: NSEvent) {
        guard event.isOfText, model.hasFilter else { return super.keyDown(with: event) }
        model.hideFocusRing()
        focusFilter()
        filterField?.typeAtEnd(event)
    }

    /// The menu does not have these for a text, and its ⌘Z is of the layout. A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = filterField?.currentEditor() as? NSTextView, window?.firstResponder === editor else {
            return super.performKeyEquivalent(with: event)
        }
        guard editor.edit(event, clipboard: clipboard) else { return super.performKeyEquivalent(with: event) }
        // The field does not tell of what is undone.
        if model.query != editor.string { model.query = editor.string }
        return true
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

/// The list of the projects that opens at the top of the window.
final class WorkspacePanelHostView: WorkspaceListHostView {
    override init(model: WorkspacePanelModel) {
        super.init(model: model)
        host(NSHostingView(rootView: WorkspacePanelView(model: model, links: links)))
    }

    /// As tall as its rows. Without room for all of them the list scrolls.
    func frame(fitting area: CGRect) -> CGRect {
        typealias P = Metrics.WorkspacePanel
        let look = P.Look.of(area), around = look.aroundList(hasProjects: model.hasFilter)
        let room = max(0, area.height - look.y - P.margin - around)
        let rows = model.listHeight(look), list = rows > room ? look.row.shown(in: room) : rows
        let width = min(look.width, max(0, area.width - P.margin * 2))
        return CGRect(x: P.x(in: area, width: width), y: look.y, width: width, height: around + list)
    }

    func place(in area: CGRect) {
        let look = Metrics.WorkspacePanel.Look.of(area)
        if model.look != look { model.look = look }
        frame = frame(fitting: area)
    }
}

extension NSView {
    /// For a panel as tall as what is in it. Whatever else is on the canvas, such as a notice, may have to give it room.
    func placeAgain() {
        var view = superview
        while let current = view, !(current is CanvasView) { view = current.superview }
        view?.needsLayout = true
    }

    func firstInside<Found: NSView>(_ type: Found.Type, where matches: (Found) -> Bool) -> Found? {
        for view in subviews {
            if let found = view as? Found, matches(found) { return found }
            if let found = view.firstInside(type, where: matches) { return found }
        }
        return nil
    }
}

private struct WorkspacePanelView: View {
    private typealias P = Metrics.WorkspacePanel
    @Bindable var model: WorkspacePanelModel
    let links: WorkspaceListLinks

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var look: P.Look { model.look }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.hasFilter {
                filterSection
                listSection
                divider
                    .padding(.horizontal, look.padding)
            }
            noProjectRow
            divider
                .padding(.horizontal, look.padding)
            footer
        }
        .padding(look.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface(.menu, radius: look.radius, theme: model.theme)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Projetos")
    }

    private var divider: some View {
        PanelDivider(color: tokens.dialogBorder)
            .padding(.vertical, look.dividerGap)
    }

    @ViewBuilder
    private func sectionTitle(_ text: String) -> some View {
        divider
        Text(text)
            .font(Fonts.strongCaption.swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, look.row.padding)
            .frame(height: P.sectionTitle)
    }

    private var filterSection: some View {
        WorkspaceFilter(name: "Filtrar projetos", model: model, links: links)
            .padding(.bottom, look.fieldGap)
    }

    private static let listTop = "top"

    private var listSection: some View {
        let results = model.results
        let background = model.backgroundProjects
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if results.isEmpty {
                        emptyResults
                    } else {
                        ForEach(results) { workspace in
                            workspaceRow(workspace)
                                .id(WorkspacePanelModel.Selection.project(workspace.id))
                        }
                    }
                    if !background.isEmpty {
                        sectionTitle("Em segundo plano")
                        ForEach(background) { workspace in
                            workspaceRow(workspace)
                                .id(WorkspacePanelModel.Selection.project(workspace.id))
                        }
                    }
                    if model.showsWorktrees { worktreesSection }
                }
                .id(Self.listTop)
            }
            // A bar that always shows, as with a mouse, would take its width from the rows.
            .scrollIndicators(.never)
            .fadedEnd(tokens.listEnd, height: Metrics.ListRow.fade)
            .onChange(of: model.scroll) { _, scroll in
                if let target = scroll.target {
                    proxy.scrollTo(target)
                } else {
                    proxy.scrollTo(Self.listTop, anchor: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var worktreesSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("Neste projeto")
            ForEach(model.worktrees, id: \.path) { worktree in
                WorktreeRowView(
                    worktree: worktree,
                    isSelected: model.selectedWorktreePath == worktree.path,
                    isEnabled: model.isWorktreeEnabled(worktree),
                    isOnly: false,
                    selectedTitle: tokens.text,
                    ending: .nothing,
                    isCompact: look == .compact,
                    margins: PanelRow.Margins(leading: look.row.padding, iconGap: look.row.iconGap),
                    tokens: tokens
                ) {
                    model.onSelectWorktree(worktree)
                }
                .onRowMoved { model.rowMoved(.worktree(worktree.path), isInView: $0) }
                .id(WorkspacePanelModel.Selection.worktree(worktree.path))
            }
            if model.worktreesTruncated {
                Text(WorktreePresentation.truncatedNotice(count: model.worktrees.count))
                    .font(Fonts.caption.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .padding(.leading, look.row.padding)
                    .frame(height: P.truncatedLine, alignment: .bottomLeading)
            }
        }
    }

    private var emptyResults: some View {
        NoWorkspaceFound(leading: look.row.padding, model: model, links: links)
    }

    private func workspaceRow(_ workspace: Workspace) -> some View {
        let isSelected = model.selectedID == workspace.id
        let isRunning = model.hasRunning(workspace.id)
        let title = model.displayName(of: workspace)
        let subtitle = model.subtitle(of: workspace), parts = model.subtitleParts(of: workspace)
        return FolderRow(
            title: title, isSelected: isSelected, mark: WorkspaceMark(of: workspace.look), look: look.row, tokens: tokens
        ) {
            model.onSelect(workspace.id)
        } detail: {
            HStack(spacing: 0) {
                if let descriptor = parts.descriptor {
                    // The end of a path is the name of the folder.
                    Text(descriptor)
                        .truncationMode(.middle)
                }
                if let count = parts.count {
                    Text(parts.descriptor == nil ? count : WorkspacePanelModel.subtitleSeparator + count)
                        .fixedSize()
                }
            }
        } ending: {
            if isRunning {
                RunningDot(tokens: tokens)
                    .padding(.leading, Metrics.ListRow.dotGap)
            }
            WorkspaceMenuRoom()
        }
        .accessibilityLabel(isRunning ? "\(title), \(subtitle), programa rodando" : "\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .withMenu(of: workspace, isSelected: isSelected, trailing: look.row.padding, model: model)
        .onRowMoved { model.rowMoved(.project(workspace.id), isInView: $0) }
    }

    /// Out of what scrolls, and in no filter.
    private var noProjectRow: some View {
        let workspace = model.noProject, isSelected = model.selectedID == workspace.id
        return FolderRow(title: workspace.name, isSelected: isSelected, icon: .desk, look: look.row, tokens: tokens) {
            model.onSelect(workspace.id)
        } detail: {
            Text(model.subtitle(of: workspace))
        } ending: {
            if model.hasRunning(workspace.id) {
                RunningDot(tokens: tokens)
                    .padding(.leading, Metrics.ListRow.dotGap)
            }
        }
        .accessibilityLabel(model.spokenNoProject)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var footer: some View {
        VStack(spacing: 0) {
            FooterRow(icon: .plus, title: WorkspacePanelModel.newWorkspaceTitle, tokens: tokens, action: model.onNewWorkspace)
                .focusOutline(
                    model.showsFocusRing && model.focus == .newWorkspace, radius: Metrics.Menu.row / 2, tokens: tokens
                )
            lastRow
        }
    }

    private var lastRow: some View {
        HStack(spacing: 0) {
            FooterRow(
                icon: .fullFolder, title: model.openFolderTitle, tokens: tokens, action: model.onOpenFolder
            )
                .focusOutline(
                    model.showsFocusRing && model.focus == .openFolder, radius: Metrics.Menu.row / 2, tokens: tokens
                )
            Button(action: model.onClose) {
                Text("Esc  \(WorkspacePanelModel.closeTitle)")
                    .font(Fonts.caption.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, look.row.padding)
                    .frame(height: Metrics.Menu.row)
            }
            .buttonStyle(SurfaceButtonStyle(kind: nil, theme: model.theme))
            .focusOutline(
                model.showsFocusRing && model.focus == .close, radius: Metrics.Menu.row / 2, tokens: tokens
            )
            .accessibilityLabel(WorkspacePanelModel.closeTitle)
        }
    }
}

/// What makes a project, as an item of a menu.
struct FooterRow: View {
    let icon: DeskIcon
    let title: String
    let tokens: Tokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.Menu.iconGap) {
                DeskIconFace(icon: icon, size: Metrics.Menu.icon, color: tokens.secondary)
                Text(title)
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.Menu.rowPadding)
            .frame(height: Metrics.Menu.row)
        }
        .buttonStyle(SurfaceButtonStyle(kind: nil, theme: tokens.theme))
    }
}

/// The field at the top of a list of the projects.
struct WorkspaceFilter: View {
    private typealias P = Metrics.WorkspacePanel
    /// What it shows while it is empty, and what VoiceOver calls it.
    let name: String
    @Bindable var model: WorkspacePanelModel
    let links: WorkspaceListLinks

    var body: some View {
        let tokens = Tokens.of(model.theme)
        HStack(spacing: P.searchIconGap) {
            SwiftUIIcon(icon: .find, size: P.searchIcon, color: tokens.secondary)
            FilterField(
                name: name,
                text: $model.query,
                theme: model.theme,
                onMove: { model.moveSelection(delta: $0) },
                onConfirm: { model.confirmSelection() },
                onCancel: { editor in
                    guard let accent = model.pendingAccent else { return model.onClose() }
                    model.pendingAccent = nil
                    accent.remove(from: editor)
                },
                onTab: links.onTab,
                onClick: { model.hideFocusRing() },
                onFocusChange: { isFocused in
                    model.isFilterFocused = isFocused
                    if isFocused { model.focus = .filter }
                },
                onReady: links.onFieldReady
            )
        }
        .padding(.horizontal, Metrics.Field.padding)
        .frame(height: Metrics.Field.height)
        .surface(.field, theme: model.theme)
        .focusOutline(
            model.showsFocusRing && model.focus == .filter && model.isFilterFocused, radius: Metrics.Field.height / 2, tokens: tokens
        )
    }
}

/// In the place of the rows when the filter finds none.
struct NoWorkspaceFound: View {
    private typealias P = Metrics.WorkspacePanel
    let leading: CGFloat
    let model: WorkspacePanelModel
    let links: WorkspaceListLinks

    var body: some View {
        let tokens = Tokens.of(model.theme)
        VStack(alignment: .leading, spacing: P.messageGap) {
            Text("Nenhum projeto encontrado.")
                .font(Fonts.strongControl.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .frame(height: P.messageLine)
            CapsuleButton(title: WorkspacePanelModel.clearTitle, height: Metrics.Button.smallHeight, tokens: tokens) {
                model.clearFilter()
                links.onClearFocus()
            }
            .focusOutline(
                model.showsFocusRing && model.focus == .clearFilter, radius: Metrics.Button.smallHeight / 2,
                gap: Metrics.Button.ringGap, tokens: tokens
            )
        }
        // Otherwise the list, with nothing as wide as itself, puts it in the middle.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, leading)
        .padding(.top, P.messageTop)
        .padding(.bottom, P.messageBottom)
    }
}

extension View {
    /// Whether the middle of this row is in the part of the list that shows.
    func onRowMoved(_ action: @escaping (_ isInView: Bool) -> Void) -> some View {
        onGeometryChange(for: Bool.self) { row in
            let middle = row.frame(in: .scrollView).midY
            guard let list = row.bounds(of: .scrollView) else { return true }
            return middle >= 0 && middle <= list.height
        } action: { isInView in
            action(isInView)
        }
    }
}

/// AppKit text field wrapped for SwiftUI so focus and ↑/↓/Return/Esc work reliably, including in headless windows.
private struct FilterField: NSViewRepresentable {
    let name: String
    @Binding var text: String
    let theme: Theme
    let onMove: (Int) -> Void
    let onConfirm: () -> Void
    let onCancel: (NSTextView) -> Void
    let onTab: (Int) -> Void
    let onClick: () -> Void
    let onFocusChange: (Bool) -> Void
    let onReady: (NSTextField) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> FocusTrackingTextField {
        let field = FocusTrackingTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Fonts.body
        field.delegate = context.coordinator
        field.onClick = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onClick()
        }
        field.onFocusChange = { [weak coordinator = context.coordinator] isFocused in
            coordinator?.parent.onFocusChange(isFocused)
        }
        field.setAccessibilityLabel(name)
        applyTheme(to: field)
        onReady(field)
        return field
    }

    func updateNSView(_ field: FocusTrackingTextField, context: Context) {
        context.coordinator.parent = self
        if !field.isComposing, field.stringValue != text { field.stringValue = text }
        applyTheme(to: field)
        onReady(field)
    }

    private func applyTheme(to field: NSTextField) {
        let tokens = Tokens.of(theme)
        field.textColor = tokens.text.ns
        field.placeholderAttributedString = NSAttributedString(
            string: name,
            attributes: [.font: Fonts.body, .foregroundColor: tokens.secondary.ns]
        )
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FilterField

        init(parent: FilterField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else {
                guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
                textView.cancelComposition()
                return true
            }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onConfirm()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel(textView)
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab(1)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                parent.onTab(-1)
                return true
            default:
                return false
            }
        }
    }
}

private final class FocusTrackingTextField: NSTextField {
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        if window?.firstResponder !== self && window?.firstResponder !== currentEditor() {
            onFocusChange?(false)
        }
    }
}
