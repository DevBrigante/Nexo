import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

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

/// Shared state between `WorkspaceController` and the SwiftUI workspace switcher panel.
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
        case openFolder
        case close
    }

    var theme: Theme
    var list: WorkspaceList { didSet { syncSelection() } }
    var activeID: UUID?
    let home: String
    var terminalCounts: [UUID: Int] = [:] { didSet { syncSelection() } }
    var runningProjects: Set<UUID> = []
    /// What the project on the screen says in place of its branch, when the area in use is of another worktree.
    var activeAreaLabel: String?
    var folderBadges: [UUID: FolderBadge] = [:]
    /// Without the main one, which the bar of the worktrees leads to.
    var worktrees: [Worktree] = [] { didSet { syncSelection() } }
    var worktreesTruncated = false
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
    /// Of the last key. The Esc that came with one takes only it away, and the panel stays.
    @ObservationIgnored var pendingAccent: PendingAccent?

    let onSelect: (UUID) -> Void
    let onSelectWorktree: (Worktree) -> Void
    let onOpenFolder: () -> Void
    let onClose: () -> Void

    init(
        theme: Theme, list: WorkspaceList, activeID: UUID?, home: String,
        onSelect: @escaping (UUID) -> Void, onOpenFolder: @escaping () -> Void, onClose: @escaping () -> Void,
        onSelectWorktree: @escaping (Worktree) -> Void = { _ in }
    ) {
        self.theme = theme
        self.list = list
        self.activeID = activeID
        self.home = home
        self.onSelect = onSelect
        self.onSelectWorktree = onSelectWorktree
        self.onOpenFolder = onOpenFolder
        self.onClose = onClose
        selection = (activeID ?? list.workspaces.first?.id).map(Selection.project)
    }

    var isFiltering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var results: [Workspace] { list.matching(query) }

    /// Projects with live terminals hidden by the active filter.
    var backgroundProjects: [Workspace] {
        guard isFiltering else { return [] }
        let shown = Set(results.map(\.id))
        return list.workspaces.filter { !shown.contains($0.id) && terminalCount(of: $0.id) > 0 }
    }

    var visibleProjects: [Workspace] { results + backgroundProjects }

    /// "Neste workspace" only shows without a filter, and when there is something besides the main worktree.
    var showsWorktrees: Bool { !isFiltering && !worktrees.isEmpty }

    func isWorktreeEnabled(_ worktree: Worktree) -> Bool {
        WorktreePresentation.isEnabled(worktree, onCanvas: onCanvasFolders)
    }

    var navigableItems: [Selection] {
        var items = visibleProjects.map { Selection.project($0.id) }
        if showsWorktrees {
            items += worktrees.filter(isWorktreeEnabled).map { .worktree($0.path) }
        }
        return items
    }

    var hasDuplicateNames: Bool {
        Set(list.workspaces.map(\.name)).count < list.workspaces.count
    }

    var shape: Metrics.WorkspacePanel.Shape { hasDuplicateNames ? .wide : .regular }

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

    /// The second line of a row: what is wrong with the folder, the path or the branch, and how many terminals there are.
    /// The first may have any length, and gives way to the second.
    func subtitleParts(of workspace: Workspace) -> (descriptor: String?, count: String) {
        let count = terminalCount(of: workspace.id)
        let countText = count == 0 ? "Vazio" : count == 1 ? "1 terminal" : "\(count) terminais"
        if let badge = folderBadges[workspace.id] { return (badge.text, countText) }
        if isFiltering || isDuplicateName(workspace) {
            return (path(of: workspace), countText)
        }
        guard !unconfirmed.contains(workspace.id) else { return (nil, countText) }
        let areaLabel = workspace.id == activeID ? activeAreaLabel : nil
        return (areaLabel ?? Self.branchLabel(of: workspace), countText)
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
        scroll(to: chosen)
        if isAnother || enteredList, let name = spokenName(of: chosen) { onAnnounce(name) }
    }

    /// With the path, when the name alone does not tell which one it is.
    private func spokenName(of row: Selection) -> String? {
        switch row {
        case .project(let id):
            guard let workspace = list.workspace(id) else { return nil }
            let name = displayName(of: workspace)
            return isDuplicateName(workspace) ? "\(name), \(path(of: workspace))" : name
        case .worktree(let path):
            return worktrees.first { $0.path == path }.map { WorktreePresentation.spokenName(of: $0, isOnly: false) }
        }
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
        var stops: [Focus] = [.filter]
        if results.isEmpty { stops.append(.clearFilter) }
        if !navigableItems.isEmpty { stops.append(.list) }
        stops.append(.openFolder)
        stops.append(.close)
        return stops
    }

    static let closeTitle = "Fechar"
    static let clearTitle = "Limpar filtro"
    static let openFolderTitle = "Abrir outra pasta…"

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let current = stops.firstIndex(of: focus) ?? 0
        focus = stops[(current + step + stops.count) % stops.count]
        showsFocusRing = true
        // The keyboard is with the panel, and VoiceOver would not say which button has the ring, or which row is selected.
        switch focus {
        case .clearFilter: onAnnounce(SwiftUIButton.spokenName(Self.clearTitle))
        case .openFolder: onAnnounce(SwiftUIButton.spokenName(Self.openFolderTitle))
        case .close: onAnnounce(SwiftUIButton.spokenName(Self.closeTitle))
        case .list:
            if let name = selection.flatMap(spokenName) { onAnnounce(name) }
        case .filter: break
        }
    }

    func hideFocusRing() { showsFocusRing = false }

    func clearFilter() {
        query = ""
        selection = (activeID ?? list.workspaces.first?.id).map(Selection.project)
    }

    private func syncSelection(reset: Bool = false) {
        let items = navigableItems
        let defaultSelection = activeID.map(Selection.project) ?? items.first
        if !focusOrder.contains(focus) {
            focus = .filter
            onFocusFilter()
        }
        if reset {
            // Only the arrows get to the projects in the background.
            selection = isFiltering ? results.first.map { Selection.project($0.id) } : defaultSelection
            return
        }
        if let selection, items.contains(selection) { return }
        // No other takes the place of a row that left the filter: a Return already on its way would open it.
        selection = isFiltering ? nil : defaultSelection
    }
}

/// AppKit container for the SwiftUI workspace switcher panel. The keyboard works here as in `SearchPanelHostView`.
final class WorkspacePanelHostView: NSView {
    let model: WorkspacePanelModel
    private let hosting: NSHostingView<WorkspacePanelView>
    private(set) weak var filterField: NSTextField?
    var clipboard: any Clipboard = SystemClipboard()
    private var pendingFocus = false

    init(model: WorkspacePanelModel) {
        self.model = model
        hosting = NSHostingView(
            rootView: WorkspacePanelView(model: model, onFieldReady: { _ in }, onClearFocus: {}, onTab: { _ in })
        )
        super.init(frame: .zero)
        hosting.rootView = WorkspacePanelView(
            model: model,
            onFieldReady: { [weak self] field in
                guard let self else { return }
                self.filterField = field
                if self.pendingFocus {
                    self.pendingFocus = false
                    self.window?.makeFirstResponder(field)
                }
            },
            onClearFocus: { [weak self] in
                self?.focusFilter()
            },
            onTab: { [weak self] step in
                self?.moveFocus(step: step)
            }
        )
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        model.onFocusFilter = { [weak self] in self?.focusFilter() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    func focusFilter() {
        model.focus = .filter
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
            window?.makeFirstResponder(self)
        }
    }

    func activateFocused() {
        switch model.focus {
        case .filter, .list:
            model.confirmSelection()
        case .clearFilter:
            model.clearFilter()
            focusFilter()
        case .openFolder:
            model.onOpenFolder()
        case .close:
            model.onClose()
        }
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
        let text = convert(field.bounds, from: field), height = Metrics.WorkspacePanel.fieldHeight
        return text.insetBy(dx: -Metrics.WorkspacePanel.fieldHorizontalPadding, dy: (text.height - height) / 2)
    }

    /// What is typed on the list or on a button goes on with the text of the field.
    override func keyDown(with event: NSEvent) {
        guard event.isOfText else { return super.keyDown(with: event) }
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

    /// Below the workspace bar, smaller where the window is narrow or short.
    func frame(fitting area: CGRect) -> CGRect {
        typealias P = Metrics.WorkspacePanel
        let desired = model.shape.frame
        let width = min(desired.width, max(0, area.width - desired.minX * 2))
        let height = min(desired.height, max(0, area.height - desired.minY - P.margin))
        return CGRect(origin: desired.origin, size: CGSize(width: width, height: height))
    }

    func place(in area: CGRect) {
        frame = frame(fitting: area)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private struct WorkspacePanelView: View {
    private typealias P = Metrics.WorkspacePanel
    @Bindable var model: WorkspacePanelModel
    let onFieldReady: (NSTextField) -> Void
    let onClearFocus: () -> Void
    let onTab: (Int) -> Void

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var shape: P.Shape { model.shape }

    var body: some View {
        VStack(spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            filterSection
            listSection
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(radius: P.radius, background: tokens.dialogBackground, border: tokens.dialogBorder, shadow: P.shadow, tokens: tokens)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("Workspaces")
                .font(Fonts.workspacePanelTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: model.onClose) {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.secondary)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(model.showsFocusRing && model.focus == .close, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel(WorkspacePanelModel.closeTitle)
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
    }

    private var filterSection: some View {
        VStack(alignment: .leading, spacing: P.fieldSpacing) {
            Text("Filtrar projetos")
                .font(Fonts.fieldLabel.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
            FilterField(
                text: $model.query,
                theme: model.theme,
                onMove: { model.moveSelection(delta: $0) },
                onConfirm: { model.confirmSelection() },
                onCancel: { editor in
                    guard let accent = model.pendingAccent else { return model.onClose() }
                    model.pendingAccent = nil
                    accent.remove(from: editor)
                },
                onTab: onTab,
                onClick: { model.hideFocusRing() },
                onFocusChange: { isFocused in
                    model.isFilterFocused = isFocused
                    if isFocused { model.focus = .filter }
                },
                onReady: onFieldReady
            )
            .frame(height: P.fieldHeight)
            .padding(.horizontal, P.fieldHorizontalPadding)
            .background(RoundedRectangle(cornerRadius: P.fieldRadius).fill(tokens.fieldBackground.swiftUI))
            .overlay(RoundedRectangle(cornerRadius: P.fieldRadius).strokeBorder(tokens.fieldBorder.swiftUI, lineWidth: Metrics.border))
            .focusOutline(model.showsFocusRing && model.focus == .filter && model.isFilterFocused, radius: P.fieldRadius, tokens: tokens)
        }
        .padding(.leading, shape.fieldLeading)
        .padding(.trailing, shape.fieldTrailing)
        .padding(.top, shape.fieldTop)
        .padding(.bottom, shape.fieldBottom)
    }

    private static let listTop = "top"

    private var listSection: some View {
        let results = model.results
        let background = model.backgroundProjects
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: P.rowSpacing) {
                    if results.isEmpty {
                        emptyResults
                    } else {
                        ForEach(results) { workspace in
                            workspaceRow(workspace)
                                .id(WorkspacePanelModel.Selection.project(workspace.id))
                        }
                    }
                    if !background.isEmpty {
                        PanelDivider(color: tokens.frameBorder)
                            .padding(.leading, shape.sectionLeading)
                            .padding(.trailing, shape.sectionTrailing)
                            .padding(.top, P.sectionTop)
                        Text("Em segundo plano")
                            .font(Fonts.sectionHeader.swiftUI)
                            .foregroundStyle(tokens.secondary.swiftUI)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.leading, shape.sectionLeading)
                            .padding(.trailing, shape.sectionTrailing)
                            .padding(.top, P.sectionTitleTop)
                            .padding(.bottom, P.sectionTitleBottom)
                        ForEach(background) { workspace in
                            workspaceRow(workspace)
                                .padding(.trailing, shape.sectionRowTrailing)
                                .id(WorkspacePanelModel.Selection.project(workspace.id))
                        }
                    }
                    if model.showsWorktrees { worktreesSection }
                }
                .padding(.leading, shape.listLeading)
                .padding(.trailing, shape.listTrailing)
                .padding(.vertical, P.rowSpacing)
                .id(Self.listTop)
            }
            // A bar that always shows, as with a mouse, would take its width from the rows.
            .scrollIndicators(.never)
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
        VStack(alignment: .leading, spacing: P.worktreeSpacing) {
            Text("Neste workspace")
                .font(Fonts.worktreesHeader.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, P.rowLeading)
                .padding(.top, P.worktreesTitleTop)
                .padding(.bottom, P.worktreesTitleBottom)
            ForEach(model.worktrees, id: \.path) { worktree in
                WorktreeRowView(
                    worktree: worktree,
                    isSelected: model.selectedWorktreePath == worktree.path,
                    isEnabled: model.isWorktreeEnabled(worktree),
                    isOnly: false,
                    selectedTitle: tokens.text,
                    tokens: tokens
                ) {
                    model.onSelectWorktree(worktree)
                }
                .onRowMoved { model.rowMoved(.worktree(worktree.path), isInView: $0) }
                .padding(.trailing, shape.sectionRowTrailing)
                .id(WorkspacePanelModel.Selection.worktree(worktree.path))
            }
            if model.worktreesTruncated {
                Text(WorktreePresentation.truncatedNotice(count: model.worktrees.count))
                    .font(Fonts.rowSubtitle.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .padding(.leading, P.rowLeading)
                    .padding(.top, P.rowSpacing)
            }
        }
    }

    private var emptyResults: some View {
        VStack(alignment: .leading, spacing: P.emptyButtonGap) {
            Text("Nenhum projeto encontrado.")
                .font(Fonts.emptyPanel.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
            SwiftUIButton(
                title: WorkspacePanelModel.clearTitle, style: .normal, tokens: tokens, width: P.clearButtonWidth
            ) {
                model.clearFilter()
                onClearFocus()
            }
            .focusOutline(model.showsFocusRing && model.focus == .clearFilter, radius: Metrics.Dialog.buttonRadius, tokens: tokens)
        }
        // Otherwise the list, with nothing as wide as itself, puts it in the middle.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, P.emptyLeading)
        .padding(.top, P.emptyTop)
    }

    private func workspaceRow(_ workspace: Workspace) -> some View {
        let isSelected = model.selectedID == workspace.id
        let isRunning = model.hasRunning(workspace.id)
        let title = model.displayName(of: workspace)
        let subtitle = model.subtitle(of: workspace), parts = model.subtitleParts(of: workspace)
        return Button(action: { model.onSelect(workspace.id) }) {
            HStack(spacing: 0) {
                SwiftUIIcon(icon: .folder, size: P.rowIcon, color: isSelected ? tokens.blue : tokens.secondary)
                    .padding(.trailing, P.rowIconGap)
                    .padding(.bottom, P.rowLift * 2)
                VStack(alignment: .leading, spacing: P.rowTextGap) {
                    Text(title)
                        .font(Fonts.rowTitle.swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 0) {
                        if let descriptor = parts.descriptor {
                            // The end of a path is the name of the folder.
                            Text(descriptor)
                                .truncationMode(.middle)
                        }
                        Text(parts.descriptor == nil ? parts.count : WorkspacePanelModel.subtitleSeparator + parts.count)
                            .fixedSize()
                    }
                    .font(Fonts.rowSubtitle.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                }
                .padding(.bottom, P.rowLift * 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                if isRunning {
                    RunningDot(tokens: tokens)
                        .padding(.leading, P.dotGap)
                }
                SwiftUIIcon(icon: .arrow, size: P.rowArrow, color: tokens.secondary)
                    .padding(.leading, isRunning ? P.dotToArrow : P.dotGap)
            }
            .padding(.leading, P.rowLeading)
            .padding(.trailing, P.rowTrailing)
            .frame(maxWidth: .infinity, minHeight: P.rowHeight, maxHeight: P.rowHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: P.rowRadius)
                    .fill((isSelected ? tokens.selectedRowBackground : tokens.dialogBackground).swiftUI)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .accessibilityLabel(isRunning ? "\(title), \(subtitle), programa rodando" : "\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onRowMoved { model.rowMoved(.project(workspace.id), isInView: $0) }
    }

    private var footer: some View {
        SwiftUIButton(
            title: WorkspacePanelModel.openFolderTitle, style: .normal, tokens: tokens,
            width: shape.buttonWidth
        ) {
            model.onOpenFolder()
        }
        .focusOutline(model.showsFocusRing && model.focus == .openFolder, radius: Metrics.Dialog.buttonRadius, tokens: tokens)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, shape.footerPadding)
        .padding(.top, P.footerTop)
        .padding(.bottom, shape.footerBottom)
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
        field.font = Fonts.fieldText
        field.delegate = context.coordinator
        field.onClick = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onClick()
        }
        field.onFocusChange = { [weak coordinator = context.coordinator] isFocused in
            coordinator?.parent.onFocusChange(isFocused)
        }
        field.setAccessibilityLabel("Filtrar projetos")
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
            string: "Buscar…",
            attributes: [.font: Fonts.fieldText, .foregroundColor: tokens.text.ns]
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
