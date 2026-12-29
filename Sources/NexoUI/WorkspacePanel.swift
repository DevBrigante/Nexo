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
    var theme: Theme
    var list: WorkspaceList { didSet { syncSelection() } }
    var activeID: UUID?
    let home: String
    var terminalCounts: [UUID: Int] = [:] { didSet { syncSelection() } }
    var runningProjects: Set<UUID> = []
    var folderBadges: [UUID: FolderBadge] = [:]
    /// Projects whose folder may be closed to Nexo. What the list says of their Git waits until Git says it again.
    var unconfirmed: Set<UUID> = []
    var query = "" {
        didSet {
            syncSelection(reset: true)
            // What a filter found, or that it found nothing, is at the top, whatever got selected.
            scroll(to: isFiltering ? nil : selectedID)
        }
    }
    var selectedID: UUID?

    /// Where the list was last asked to go: a project or, without one, the top. Each request counts, also to the same place.
    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var project: UUID?
    }
    private(set) var scroll = Scroll()
    /// The rows whose middle is out of the list. One that nobody measured yet is not here.
    @ObservationIgnored private(set) var rowsOutOfView: Set<UUID> = []
    /// To VoiceOver.
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }

    let onSelect: (UUID) -> Void
    let onOpenFolder: () -> Void
    let onClose: () -> Void

    init(
        theme: Theme, list: WorkspaceList, activeID: UUID?, home: String,
        onSelect: @escaping (UUID) -> Void, onOpenFolder: @escaping () -> Void, onClose: @escaping () -> Void
    ) {
        self.theme = theme
        self.list = list
        self.activeID = activeID
        self.home = home
        self.onSelect = onSelect
        self.onOpenFolder = onOpenFolder
        self.onClose = onClose
        selectedID = activeID ?? list.workspaces.first?.id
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

    var hasDuplicateNames: Bool {
        Set(list.workspaces.map(\.name)).count < list.workspaces.count
    }

    var shape: Metrics.WorkspacePanel.Shape { hasDuplicateNames ? .wide : .regular }

    func isDuplicateName(_ workspace: Workspace) -> Bool {
        list.workspaces.filter { $0.name == workspace.name }.count > 1
    }

    func terminalCount(of id: UUID) -> Int { terminalCounts[id] ?? 0 }

    func hasRunning(_ id: UUID) -> Bool { runningProjects.contains(id) }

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
    func subtitleParts(of workspace: Workspace) -> (descriptor: String?, count: String?) {
        let count = terminalCount(of: workspace.id)
        let countText = count == 0 ? "Vazio" : count == 1 ? "1 terminal" : "\(count) terminais"
        if let badge = folderBadges[workspace.id] { return (badge.text, count > 0 ? countText : nil) }
        if isFiltering || isDuplicateName(workspace) {
            return (path(of: workspace), countText)
        }
        return (unconfirmed.contains(workspace.id) ? nil : Self.branchLabel(of: workspace), countText)
    }

    private func path(of workspace: Workspace) -> String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: home))
    }

    static let subtitleSeparator = "  ·  "

    /// The whole line, as VoiceOver reads it.
    func subtitle(of workspace: Workspace) -> String {
        let parts = subtitleParts(of: workspace)
        return [parts.descriptor, parts.count].compactMap { $0 }.joined(separator: Self.subtitleSeparator)
    }

    private func scroll(to project: UUID?) {
        scroll.count += 1
        scroll.project = project
        // The list is about to bring the selected row, and what the person does next already counts on it.
        if let selectedID { rowsOutOfView.remove(selectedID) }
    }

    func rowMoved(_ project: UUID, isInView: Bool) {
        if isInView { rowsOutOfView.remove(project) } else { rowsOutOfView.insert(project) }
    }

    func moveSelection(delta: Int) {
        let items = visibleProjects
        guard !items.isEmpty else {
            selectedID = nil
            return
        }
        let index = items.firstIndex { $0.id == selectedID }
        let chosen = items[index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0]
        let isAnother = chosen.id != selectedID
        selectedID = chosen.id
        scroll(to: chosen.id)
        if isAnother { onAnnounce(spokenName(of: chosen)) }
    }

    /// With the path, when the name alone does not tell which one it is.
    private func spokenName(of workspace: Workspace) -> String {
        let name = displayName(of: workspace)
        return isDuplicateName(workspace) ? "\(name), \(path(of: workspace))" : name
    }

    /// Opens only what the person sees selected. A selected row out of view just comes back into it.
    func confirmSelection() {
        guard let selectedID, visibleProjects.contains(where: { $0.id == selectedID }) else { return }
        if rowsOutOfView.contains(selectedID) { scroll(to: selectedID) } else { onSelect(selectedID) }
    }

    func clearFilter() {
        query = ""
        selectedID = activeID ?? list.workspaces.first?.id
    }

    private func syncSelection(reset: Bool = false) {
        let items = visibleProjects
        if reset {
            // Only the arrows get to the projects in the background.
            selectedID = isFiltering ? results.first?.id : (activeID ?? items.first?.id)
            return
        }
        if let selectedID, items.contains(where: { $0.id == selectedID }) { return }
        // No other takes the place of a row that left the filter: a Return already on its way would open it.
        selectedID = isFiltering ? nil : (activeID ?? items.first?.id)
    }
}

/// AppKit container for the SwiftUI workspace switcher panel.
final class WorkspacePanelHostView: NSView {
    let model: WorkspacePanelModel
    private let hosting: NSHostingView<WorkspacePanelView>
    private(set) weak var filterField: NSTextField?
    var clipboard: any Clipboard = SystemClipboard()
    private var pendingFocus = false

    init(model: WorkspacePanelModel) {
        self.model = model
        hosting = NSHostingView(rootView: WorkspacePanelView(model: model, onFieldReady: { _ in }, onClearFocus: {}))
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
            }
        )
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    func focusFilter() {
        layoutSubtreeIfNeeded()
        if let filterField {
            pendingFocus = false
            window?.makeFirstResponder(filterField)
        } else {
            pendingFocus = true
        }
    }

    /// The menu does not have these for a text, and its ⌘Z is of the layout. A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = filterField?.currentEditor() as? NSTextView, window?.firstResponder === editor else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("a", .command): editor.selectAll(nil)
        case ("x", .command):
            let selected = editor.selectedRange()
            guard selected.length > 0 else { break }
            clipboard.text = (editor.string as NSString).substring(with: selected)
            editor.delete(nil)
        case ("z", .command): editor.undoManager?.undo()
        case ("z", [.command, .shift]): editor.undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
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
}

private struct WorkspacePanelView: View {
    private typealias P = Metrics.WorkspacePanel
    @Bindable var model: WorkspacePanelModel
    let onFieldReady: (NSTextField) -> Void
    let onClearFocus: () -> Void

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
                .font(Fonts.dialogTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
            Spacer()
            Button(action: model.onClose) {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.secondary)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .accessibilityLabel("Fechar")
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
                onCancel: { model.onClose() },
                onReady: onFieldReady
            )
            .frame(height: P.fieldHeight)
            .padding(.horizontal, P.fieldHorizontalPadding)
            .background(RoundedRectangle(cornerRadius: P.fieldRadius).fill(tokens.fieldBackground.swiftUI))
            .overlay(RoundedRectangle(cornerRadius: P.fieldRadius).strokeBorder(tokens.fieldBorder.swiftUI, lineWidth: Metrics.border))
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
                                .id(workspace.id)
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
                            .padding(.leading, shape.sectionLeading)
                            .padding(.trailing, shape.sectionTrailing)
                            .padding(.top, P.sectionTitleTop)
                            .padding(.bottom, P.sectionTitleBottom)
                        ForEach(background) { workspace in
                            workspaceRow(workspace)
                                .padding(.trailing, shape.sectionRowTrailing)
                                .id(workspace.id)
                        }
                    }
                }
                .padding(.leading, shape.listLeading)
                .padding(.trailing, shape.listTrailing)
                .padding(.vertical, P.rowSpacing)
                .id(Self.listTop)
            }
            // A bar that always shows, as with a mouse, would take its width from the rows.
            .scrollIndicators(.never)
            .onChange(of: model.scroll) { _, scroll in
                if let project = scroll.project {
                    proxy.scrollTo(project)
                } else {
                    proxy.scrollTo(Self.listTop, anchor: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyResults: some View {
        VStack(alignment: .leading, spacing: P.emptyButtonGap) {
            Text("Nenhum projeto encontrado.")
                .font(Fonts.emptyPanel.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
            SwiftUIButton(title: "Limpar filtro", style: .normal, tokens: tokens, width: P.clearButtonWidth) {
                model.clearFilter()
                onClearFocus()
            }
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
            HStack(spacing: P.dotGap) {
                SwiftUIIcon(icon: .folder, size: P.rowIcon, color: isSelected ? tokens.blue : tokens.secondary)
                    .padding(.trailing, P.rowIconGap - P.dotGap)
                    .padding(.bottom, P.rowLift * 2)
                VStack(alignment: .leading, spacing: P.rowTextGap) {
                    HStack(spacing: P.dotGap) {
                        Text(title)
                            .font(Fonts.rowTitle.swiftUI)
                            .foregroundStyle(tokens.text.swiftUI)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isRunning {
                            RunningDot(tokens: tokens)
                        }
                    }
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
                    .font(Fonts.rowSubtitle.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                }
                .padding(.bottom, P.rowLift * 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                SwiftUIIcon(icon: .arrow, size: P.rowArrow, color: tokens.secondary)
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
        .onGeometryChange(for: Bool.self) { row in
            let middle = row.frame(in: .scrollView).midY
            guard let list = row.bounds(of: .scrollView) else { return true }
            return middle >= 0 && middle <= list.height
        } action: { isInView in
            model.rowMoved(workspace.id, isInView: isInView)
        }
    }

    private var footer: some View {
        SwiftUIButton(
            title: "Abrir outra pasta…", style: .normal, tokens: tokens,
            width: shape.buttonWidth
        ) {
            model.onOpenFolder()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, shape.footerPadding)
        .padding(.top, P.footerTop)
        .padding(.bottom, shape.footerBottom)
    }
}

/// AppKit text field wrapped for SwiftUI so focus and ↑/↓/Return/Esc work reliably, including in headless windows.
private struct FilterField: NSViewRepresentable {
    @Binding var text: String
    let theme: Theme
    let onMove: (Int) -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onReady: (NSTextField) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Fonts.fieldText
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Filtrar projetos")
        applyTheme(to: field)
        onReady(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        applyTheme(to: field)
        onReady(field)
    }

    private func applyTheme(to field: NSTextField) {
        let tokens = Tokens.of(theme)
        field.textColor = tokens.text.ns
        field.placeholderAttributedString = NSAttributedString(
            string: "Buscar…",
            attributes: [.font: Fonts.fieldText, .foregroundColor: tokens.secondary.ns]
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
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
