import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// One searchable entry shown in the project search panel.
struct SearchItem: Equatable, Identifiable, Sendable {
    enum Action: Equatable, Sendable {
        case worktree(Worktree)
        case area(UUID)
        case terminal(TerminalID)
        case element(UUID)
        case project(UUID)
        case file(String)
    }

    let target: SearchCandidate.Target
    let kind: SearchCandidate.Kind
    let icon: DisplayIcon
    let title: String
    /// Short leading descriptor that stays whole (e.g. "Worktree", branch name or "Projeto").
    let subtitleLeading: String?
    /// Trailing detail that truncates in the middle when narrow (e.g. folder path or terminal count).
    let subtitleTrailing: String
    /// Additional searchable text (e.g. branch of a terminal or path of a project).
    let searchableContext: String?
    /// Abbreviated path, spoken when another displayed item shares the same title.
    var path: String? = nil
    let action: Action

    var id: SearchCandidate.Target { target }

    var subtitle: String {
        [subtitleLeading, subtitleTrailing]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: WorktreePresentation.subtitleSeparator)
    }

    var spokenName: String {
        subtitle.isEmpty ? title : "\(title), \(subtitle)"
    }
}

/// Shared state between `WorkspaceController` and the SwiftUI project search modal.
@Observable
@MainActor
final class SearchPanelModel {
    enum Focus: Hashable {
        case field
        case clearSearch
        case list
        case close
    }

    var theme: Theme
    /// Of the card, which is smaller in a low window, and how wide it is in this one.
    private(set) var layout = Metrics.SearchPanel.Layout.regular
    private(set) var cardWidth = Metrics.SearchPanel.Layout.regular.width
    var projectName: String
    var items: [SearchItem] {
        didSet {
            results = matches(in: items) + fileItems
            syncSelection()
            announceResultCount()
            notifyHeightChange()
        }
    }
    var recentItems: [SearchItem] {
        didSet {
            syncSelection()
            notifyHeightChange()
        }
    }
    var onEdit: (() -> Void)?
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            onEdit?()
            showsFocusRing = false
            refreshSearch(reset: true)
            scroll(to: isSearching ? selectedTarget : nil)
        }
    }
    private(set) var results: [SearchItem] = []
    private(set) var isLoadingFiles = false
    struct FileNotice {
        let text: String
        /// Some file was left out of the scan, whether or not anything was found.
        let isWarning: Bool

        init?(_ answer: ProjectFileSearch.Results) {
            switch (answer.unreadable, answer.limited, answer.timedOut, answer.hasClosedFolders) {
            case (true, false, false, false): text = "Uma pasta não pôde ser lida. Pode faltar algum arquivo."
            case (false, true, false, false): text = "A busca atingiu o limite de arquivos. Pode faltar algum."
            case (false, false, true, false): text = "A busca de arquivos demorou demais. Pode faltar algum."
            case (false, false, false, false):
                guard answer.hasMoreMatches else { return nil }
                text = "Mostrando só \(answer.files.count) arquivos. Digite mais para achar os outros."
                isWarning = false
                return
            default: text = "Parte dos arquivos ficou fora da busca."
            }
            isWarning = true
        }
    }

    private(set) var fileNotice: FileNotice?
    @ObservationIgnored var fileScope: ProjectFileSearch.Scope? {
        didSet {
            if fileScope != oldValue && isSearching { refreshSearch(reset: false) }
        }
    }
    @ObservationIgnored private var fileTask: Task<Void, Never>?
    @ObservationIgnored private var fileCheck: Task<Void, Never>?
    @ObservationIgnored private var fileItems: [SearchItem] = [] {
        didSet {
            let remaining = Set(fileItems.map(\.target))
            for item in oldValue where !remaining.contains(item.target) { rowsOutOfView.remove(item.target) }
        }
    }
    /// Only the first answer to an edit can reorder surviving matches. A worktree update may restart
    /// the scan before that answer, without changing what the person chose in the meantime.
    private enum FileUpdate { case rankAndSelect, rankOnly, refresh }
    @ObservationIgnored private var fileUpdate: FileUpdate = .refresh
    private(set) var selectedTarget: SearchCandidate.Target?
    var focus: Focus = .field
    var isFieldFocused = false
    /// Blue ring shows only after Tab or Shift+Tab, and hides on click or typing.
    var showsFocusRing = false

    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: SearchCandidate.Target?
    }
    private(set) var scroll = Scroll()
    /// Rows whose middle is out of view in the results scroll view.
    @ObservationIgnored private(set) var rowsOutOfView: Set<SearchCandidate.Target> = []
    /// To VoiceOver.
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    /// Moves the keyboard back to the search field when the focused stop disappears.
    @ObservationIgnored var onFocusField: () -> Void = {}
    /// Of the last key. The Esc that came with one takes only it away, and the panel stays.
    @ObservationIgnored var pendingAccent: PendingAccent?
    @ObservationIgnored private var lastResultAnnouncement: String?
    /// Updates the host card frame whenever the desired height changes.
    @ObservationIgnored var onHeightChange: () -> Void = {}
    @ObservationIgnored private var lastDesiredHeight: CGFloat = 0

    let onOpen: (SearchItem.Action) -> Void
    let onClose: () -> Void

    init(
        theme: Theme,
        projectName: String,
        items: [SearchItem],
        recentItems: [SearchItem],
        onOpen: @escaping (SearchItem.Action) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.theme = theme
        self.projectName = projectName
        self.items = items
        self.recentItems = recentItems
        self.onOpen = onOpen
        self.onClose = onClose
        selectedTarget = recentItems.first?.target
        lastDesiredHeight = desiredHeight
    }

    /// The host says which card fits the window. Whoever calls it places the card afterwards.
    func fit(_ layout: Metrics.SearchPanel.Layout, width: CGFloat) {
        if self.layout != layout { self.layout = layout }
        if cardWidth != width { cardWidth = width }
        lastDesiredHeight = desiredHeight
    }

    /// Of the card around the rows: the field, the title of the recent ones, the notice and the keys.
    private var heightAroundRows: CGFloat {
        layout.frameHeight + (isSearching ? 0 : layout.sectionHeight) + (fileNotice == nil ? 0 : layout.noticeHeight)
    }

    /// With every row in view. Without rows, the card is as tall as what it says.
    var desiredHeight: CGFloat {
        let count = CGFloat(displayedItems.count)
        if count > 0 { return heightAroundRows + count * layout.row }
        if !isSearching { return layout.frameHeight + layout.hintHeight }
        let said = isLoadingFiles ? layout.loadingHeight : layout.emptyHeight(titleLines: emptyTitleLines)
        return layout.frameHeight + said + (fileNotice == nil ? 0 : layout.noticeHeight)
    }

    /// The most that fits in `available`. When the rows do not, the last one in view is cut in the middle: a whole one would
    /// look like the end of the list.
    func height(fitting available: CGFloat) -> CGFloat {
        let available = min(Metrics.SearchPanel.maxHeight, available), half = layout.row / 2
        guard desiredHeight > available, !displayedItems.isEmpty else { return min(desiredHeight, available) }
        let whole = ((available - heightAroundRows - half) / layout.row).rounded(.down)
        guard whole >= 0 else { return available }
        return heightAroundRows + whole * layout.row + half
    }

    private func notifyHeightChange() {
        let height = desiredHeight
        guard height != lastDesiredHeight else { return }
        lastDesiredHeight = height
        onHeightChange()
    }

    var trimmedQuery: String { ProjectSearch.trimmed(query) }
    var isSearching: Bool { !trimmedQuery.isEmpty }

    /// The card shows no title. VoiceOver says this one.
    var headerTitle: String { "Buscar em \(CleanName.clean(projectName))" }
    var noResultsTitle: String { "Nenhum resultado para “\(CleanName.clean(trimmedQuery))”" }
    /// How many lines the title above takes in this card, which is as tall as its texts.
    var emptyTitleLines: Int {
        let font = Fonts.searchEmptyTitle(isCompact: layout.isCompact)
        let width = cardWidth - (layout.padding + layout.emptySide) * 2
        let needed = NSAttributedString(string: noResultsTitle, attributes: [.font: font]).size().width
        return needed > width ? Metrics.SearchPanel.emptyTitleLines : 1
    }

    private func matches(in items: [SearchItem]) -> [SearchItem] {
        guard isSearching else { return [] }
        let candidates = items.enumerated().map { index, item in
            SearchCandidate(
                target: item.target, kind: item.kind, name: item.title,
                context: item.searchableContext, order: index
            )
        }
        let byTarget = Dictionary(items.map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
        return ProjectSearch.results(for: query, in: candidates).compactMap { byTarget[$0.target] }
    }

    var loadingTitle: String { "Buscando em \(CleanName.clean(projectName))…" }
    var confirmTitle: String {
        if case .file? = selectedTarget { return "Mostrar no Finder" }
        return "Abrir"
    }
    /// The keys of the footer, before the one that closes. Without rows there is nothing to go through or to open.
    var legendKeys: [String] {
        displayedItems.isEmpty ? [] : ["↑ ↓  Navegar", "↵  \(confirmTitle)"]
    }

    func cancelFileSearch() {
        fileCheck?.cancel()
        fileCheck = nil
        fileTask?.cancel()
        fileTask = nil
        isLoadingFiles = false
    }

    private func refreshSearch(reset: Bool) {
        cancelFileSearch()
        if reset { fileItems = matches(in: fileItems) }
        if fileScope == nil { fileItems = [] }
        fileNotice = nil
        results = matches(in: items) + fileItems
        if reset { fileUpdate = .rankAndSelect }
        isLoadingFiles = fileScope != nil && isSearching
        if let fileScope, fileScope.report != nil, isSearching {
            fileTask = Task { [weak self, query] in
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let answer = await ProjectFileSearch().search(query, in: fileScope)
                guard !Task.isCancelled else { return }
                self?.receiveFiles(answer)
            }
        }
        syncSelection(reset: reset)
        announceResultCount()
        notifyHeightChange()
    }

    private func receiveFiles(_ answer: ProjectFileSearch.Results) {
        isLoadingFiles = false
        fileTask = nil
        fileNotice = FileNotice(answer)
        let incoming = answer.files.map { file in
            SearchItem(
                target: .file(Data(file.path.utf8)), kind: .file, icon: .symbol(.file), title: file.name,
                subtitleLeading: file.worktree, subtitleTrailing: file.relative, searchableContext: file.relative,
                action: .file(file.path)
            )
        }
        let update = fileUpdate
        fileUpdate = .refresh
        if update == .refresh {
            // Refresh labels in place, then append files that were not in the previous answer.
            var byTarget = Dictionary(uniqueKeysWithValues: incoming.map { ($0.target, $0) })
            let kept = fileItems.compactMap { byTarget.removeValue(forKey: $0.target) }
            fileItems = kept + incoming.filter { byTarget[$0.target] != nil }
        } else {
            fileItems = incoming
        }
        let immediate = matches(in: items)
        results = immediate + fileItems
        syncSelection(reset: update == .rankAndSelect && immediate.isEmpty)
        if update != .refresh, case .file? = selectedTarget { scroll(to: selectedTarget) }
        announceResultCount()
        notifyHeightChange()
    }

    var displayedItems: [SearchItem] { isSearching ? results : recentItems }

    var focusOrder: [Focus] {
        var stops: [Focus] = [.field]
        if isSearching && results.isEmpty && !isLoadingFiles { stops.append(.clearSearch) }
        if !displayedItems.isEmpty { stops.append(.list) }
        stops.append(.close)
        return stops
    }

    static let closeTitle = "Fechar"
    /// The last key of the footer, which is also the button that closes.
    static let closeLegend = "Esc  Fechar"
    static let clearTitle = "Limpar busca"
    static let noResultsHint = "Tente outro nome."
    static let loadingHint = "Os terminais continuam em execução."
    static let recentTitle = "Itens recentes"
    static let recentHint = "Comece pelo nome do arquivo, terminal ou branch."

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let current = stops.firstIndex(of: focus) ?? 0
        focus = stops[(current + step + stops.count) % stops.count]
        showsFocusRing = true
        // The keyboard is with the panel, and VoiceOver would not say which button has the ring, or which row is selected.
        switch focus {
        case .clearSearch: onAnnounce(SwiftUIButton.spokenName(Self.clearTitle))
        case .close: onAnnounce(SwiftUIButton.spokenName(Self.closeTitle))
        case .list:
            let shown = displayedItems
            if let selected = shown.first(where: { $0.target == selectedTarget }) { onAnnounce(spokenName(of: selected, in: shown)) }
        case .field: break
        }
    }

    func hideFocusRing() { showsFocusRing = false }

    func rowMoved(_ target: SearchCandidate.Target, isInView: Bool) {
        if isInView { rowsOutOfView.remove(target) } else { rowsOutOfView.insert(target) }
    }

    func spokenName(of item: SearchItem, in shown: [SearchItem]) -> String {
        if item.kind == .file { return item.spokenName + ", Mostrar no Finder" }
        let isDuplicate = shown.count { $0.title == item.title } > 1
        guard isDuplicate, let path = item.path, !path.isEmpty, !item.spokenName.contains(path) else {
            return item.spokenName
        }
        return "\(item.spokenName), \(path)"
    }

    func moveSelection(delta: Int) {
        let shown = displayedItems
        guard !shown.isEmpty else {
            selectedTarget = nil
            return
        }
        let enteredList = focus != .field && focus != .list
        if enteredList { focus = .list }
        let index = shown.firstIndex { $0.target == selectedTarget }
        let chosen = shown[index.map { min(max($0 + delta, 0), shown.count - 1) } ?? 0]
        let isAnother = chosen.target != selectedTarget
        choose(chosen.target)
        scroll(to: chosen.target)
        if isAnother || enteredList { onAnnounce(spokenName(of: chosen, in: shown)) }
    }

    /// Arrow keys, VoiceOver and row clicks take precedence over the automatic first match.
    func choose(_ target: SearchCandidate.Target) {
        guard displayedItems.contains(where: { $0.target == target }) else { return }
        if fileUpdate == .rankAndSelect { fileUpdate = .rankOnly }
        if selectedTarget != target { fileCheck?.cancel() }
        selectedTarget = target
    }

    /// Opens only what the person sees selected. A selected row scrolled out of view comes back into view first.
    func confirmSelection() {
        guard let target = selectedTarget,
              let chosen = displayedItems.first(where: { $0.target == target })
        else { return }
        if rowsOutOfView.contains(target) {
            scroll(to: target)
        } else {
            open(chosen)
        }
    }

    /// A file can disappear between listing and Return. Leave the panel open and look again in that case.
    func open(_ item: SearchItem) {
        fileCheck?.cancel()
        guard case .file(let path) = item.action else { return onOpen(item.action) }
        choose(item.target)
        fileCheck = Task { [weak self] in
            let exists = await Task.detached {
                var info = stat()
                return lstat(path, &info) == 0 && (info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFLNK)
            }.value
            guard !Task.isCancelled, let self, fileItems.contains(where: { $0.target == item.target }) else { return }
            fileCheck = nil
            if exists {
                onOpen(item.action)
            } else {
                fileItems.removeAll { $0.target == item.target }
                refreshSearch(reset: false)
            }
        }
    }

    func clearSearch() {
        query = ""
    }

    private func scroll(to target: SearchCandidate.Target?) {
        scroll.count += 1
        scroll.target = target
        if let target { rowsOutOfView.remove(target) }
    }

    private func announceResultCount() {
        guard isSearching else {
            lastResultAnnouncement = nil
            return
        }
        let count = results.count
        let countText = count == 0 ? "Nenhum resultado" : count == 1 ? "1 resultado" : "\(count) resultados"
        let message: String
        if let fileNotice {
            message = "\(countText). \(fileNotice.text)"
        } else {
            message = count == 0 && isLoadingFiles ? loadingTitle : countText
        }
        guard message != lastResultAnnouncement else { return }
        lastResultAnnouncement = message
        onAnnounce(message)
    }

    private func syncSelection(reset: Bool = false) {
        let shown = displayedItems
        if fileUpdate == .rankAndSelect, let first = shown.first, first.kind != .file {
            // A disappearing non-file selection must never be replaced by an incoming file.
            fileUpdate = .rankOnly
        }
        if !focusOrder.contains(focus) {
            focus = .field
            onFocusField()
        }
        if reset {
            selectedTarget = shown.first?.target
            return
        }
        if let selectedTarget, shown.contains(where: { $0.target == selectedTarget }) { return }
        // No other row takes the place of one that vanished: a Return already on its way must not open it.
        selectedTarget = nil
    }
}

/// Full-canvas dimming overlay hosting the centered SwiftUI project search card.
///
/// With the keyboard on the list or on a button, the first responder is this view, and `model.focus` says which one. SwiftUI
/// does not decide it: with keyboard navigation off in macOS, its buttons take no focus and the field would get it back.
final class SearchPanelHostView: NSView {
    let model: SearchPanelModel
    private let hosting: NSHostingView<SearchPanelView>
    private(set) weak var searchField: NSTextField?
    var clipboard: any Clipboard = SystemClipboard()
    private var pendingFocus = false

    init(model: SearchPanelModel) {
        self.model = model
        hosting = NSHostingView(rootView: SearchPanelView(model: model, onFieldReady: { _ in }, onClearFocus: {}, onTab: { _ in }))
        super.init(frame: .zero)
        hosting.rootView = SearchPanelView(
            model: model,
            onFieldReady: { [weak self] field in
                guard let self else { return }
                self.searchField = field
                if self.pendingFocus {
                    self.pendingFocus = false
                    self.activateField(field)
                }
            },
            onClearFocus: { [weak self] in
                self?.focusSearch()
            },
            onTab: { [weak self] step in
                self?.moveFocus(step: step)
            }
        )
        // The card has its own place, and the title bar must not push the rows down inside it.
        hosting.safeAreaRegions = []
        addSubview(hosting)
        model.onFocusField = { [weak self] in self?.focusSearch() }
        model.onHeightChange = { [weak self] in
            self?.updateCardFrame()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var cardFrame: CGRect { hosting.frame }

    func apply(_ theme: Theme) {
        model.theme = theme
        needsDisplay = true
    }

    func focusSearch() {
        model.focus = .field
        layoutSubtreeIfNeeded()
        if let searchField {
            pendingFocus = false
            activateField(searchField)
        } else {
            pendingFocus = true
        }
    }

    func moveFocus(step: Int) {
        model.moveFocus(step: step)
        if model.focus == .field {
            focusSearch()
        } else {
            // The person went on before the field came.
            pendingFocus = false
            model.isFieldFocused = false
            window?.makeFirstResponder(self)
        }
    }

    func activateFocused() {
        switch model.focus {
        case .field, .list:
            model.confirmSelection()
        case .clearSearch:
            model.clearSearch()
            focusSearch()
        case .close:
            model.onClose()
        }
    }

    private func activateField(_ field: NSTextField) {
        if field.stringValue != model.query { field.stringValue = model.query }
        if window?.firstResponder === field || window?.firstResponder === field.currentEditor() {
            model.isFieldFocused = true
        } else {
            window?.makeFirstResponder(field)
        }
        if let editor = field.currentEditor() as? NSTextView, !model.query.isEmpty {
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        }
    }

    /// Captures a first typed character before SwiftUI finishes mounting or focusing the AppKit field editor.
    func takeEarlyText(_ event: NSEvent) -> Bool {
        guard model.focus == .field else { return false }
        if let editor = searchField?.currentEditor(), window?.firstResponder === editor { return false }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        guard let chars = event.characters, !chars.isEmpty, event.isOfText else { return false }
        if chars == "\u{7F}" {
            model.hideFocusRing()
            if !model.query.isEmpty { model.query.removeLast() }
            if let field = searchField { activateField(field) }
            return true
        }
        model.hideFocusRing()
        model.query += chars
        if let field = searchField { activateField(field) }
        return true
    }

    /// A press in the card, in points of the window. The ring goes away, and then no button may keep the keyboard: Return would
    /// press one that nothing shows. The box around the field is for its text, as in `FormField`. Returns whether the press
    /// ends here.
    func takesPress(at point: CGPoint) -> Bool {
        model.hideFocusRing()
        guard let searchField, !searchField.bounds.contains(searchField.convert(point, from: nil)) else { return false }
        let isInBox = box(of: searchField).contains(convert(point, from: nil))
        guard isInBox || ![.field, .list].contains(model.focus) else { return false }
        if !searchField.hasKeyboard {
            focusSearch()
            searchField.goToEnd()
        }
        // A button under the pointer still gets it.
        return !ClickArea.isShown(at: point, in: self)
    }

    private func box(of field: NSTextField) -> CGRect {
        let layout = model.layout, card = cardFrame, middle = convert(field.bounds, from: field).midY
        return CGRect(
            x: card.minX + layout.padding, y: middle - layout.field / 2,
            width: card.width - layout.padding * 2, height: layout.field
        )
    }

    /// What is typed on the list or on a button goes on with the text of the field.
    override func keyDown(with event: NSEvent) {
        guard event.isOfText else { return super.keyDown(with: event) }
        model.hideFocusRing()
        focusSearch()
        searchField?.typeAtEnd(event)
    }

    /// Standard text shortcuts stay inside the search field instead of triggering canvas commands.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = searchField?.currentEditor() as? NSTextView, window?.firstResponder === editor else {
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
        if model.query != editor.string { model.query = editor.string }
        return true
    }

    func cardFrame(fitting area: CGRect) -> CGRect {
        typealias P = Metrics.SearchPanel
        let layout = P.layout(windowHeight: area.height)
        let width = min(layout.width, max(0, area.width - P.margin * 2))
        model.fit(layout, width: width)
        let vertical = Self.verticalPlace(in: area.height)
        let x = ((area.width - width) / 2).rounded()
        return CGRect(x: x, y: vertical.top, width: width, height: model.height(fitting: vertical.available))
    }

    /// Where the card starts, and how tall it may be. The top depends only on the window, so it stays when files arrive, and
    /// never goes over the buttons of the window.
    nonisolated static func verticalPlace(in height: CGFloat) -> (top: CGFloat, available: CGFloat) {
        typealias P = Metrics.SearchPanel
        let available = min(P.maxHeight, max(0, height - P.minTop - P.bottomMargin))
        let top = max(P.minTop, min(P.top, (height - P.bottomMargin - available).rounded()))
        return (top, available)
    }

    func updateCardFrame() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        hosting.frame = cardFrame(fitting: bounds)
    }

    func place(in area: CGRect) {
        frame = area
        hosting.frame = cardFrame(fitting: area)
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Tokens.of(model.theme).dialogOverlay.ns.setFill()
        bounds.fill()
    }
}

private struct SearchPanelView: View {
    private typealias P = Metrics.SearchPanel
    @Bindable var model: SearchPanelModel
    @AccessibilityFocusState private var focusedRow: SearchCandidate.Target?
    let onFieldReady: (NSTextField) -> Void
    let onClearFocus: () -> Void
    let onTab: (Int) -> Void

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var layout: P.Layout { model.layout }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchFieldSection
            bodySection
                .padding(.top, layout.listTop)
                .padding(.bottom, layout.listBottom)
            if let notice = model.fileNotice { noticeSection(notice) }
            footer
        }
        .padding(layout.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .surface(.menu, radius: layout.radius, theme: model.theme)
        // The card shows no title, and VoiceOver says it on the way in.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.headerTitle)
        .onChange(of: focusedRow) { _, row in
            if let row { model.choose(row) }
        }
    }

    private var searchFieldSection: some View {
        HStack(spacing: P.fieldIconGap) {
            SwiftUIIcon(icon: .find, size: layout.fieldIcon, color: tokens.blue)
            SearchField(
                text: $model.query,
                theme: model.theme,
                isCompact: layout.isCompact,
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
                    model.isFieldFocused = isFocused
                    if isFocused { model.focus = .field }
                },
                onReady: onFieldReady
            )
        }
        .padding(.horizontal, P.fieldPadding)
        .frame(height: layout.field)
        .surface(.field, theme: model.theme)
        // Around the field for as long as it has the keyboard, as in the forms.
        .focusOutline(model.focus == .field && model.isFieldFocused, radius: layout.field / 2, tokens: tokens)
    }

    private static let listTop = "top"

    @ViewBuilder
    private var bodySection: some View {
        if !model.isSearching {
            recentSection
        } else if model.results.isEmpty {
            if model.isLoadingFiles {
                said(model.loadingTitle, lines: 1, text: SearchPanelModel.loadingHint) {
                    progress(height: layout.progressHeight)
                        .padding(.top, layout.progressTop)
                        .padding(.bottom, layout.progressBottom)
                }
            } else {
                said(model.noResultsTitle, lines: model.emptyTitleLines, text: SearchPanelModel.noResultsHint) {
                    clearButton
                        .padding(.top, layout.emptyButtonTop)
                        .padding(.bottom, layout.emptyBottom)
                }
            }
        } else {
            resultsList(model.results)
                .overlay(alignment: .top) {
                    if model.isLoadingFiles {
                        // Between the field and the first row.
                        progress(height: Metrics.Opening.barHeight)
                            .padding(.horizontal, layout.rowPadding)
                            .offset(y: -(layout.listTop + Metrics.Opening.barHeight) / 2)
                    }
                }
        }
    }

    private func progress(height: CGFloat) -> some View {
        IndeterminateBar(tokens: tokens, maxWidth: .infinity, segmentRatio: P.progressRatio, height: height)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(SearchPanelModel.recentTitle)
                .font(Fonts.searchSection(isCompact: layout.isCompact).swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .lineLimit(1)
                .frame(height: layout.sectionLine)
                .padding(.horizontal, layout.rowPadding)
                .padding(.top, layout.sectionTop)
                .padding(.bottom, layout.sectionBottom)
            if model.recentItems.isEmpty {
                Text(SearchPanelModel.recentHint)
                    .font(Fonts.searchEmptyText(isCompact: layout.isCompact).swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .frame(height: layout.emptyTextLine)
                    .padding(.horizontal, layout.rowPadding)
                    .padding(.bottom, layout.emptyBottom)
            } else {
                resultsList(model.recentItems)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// What the card says when it has no rows: a title, a text and what goes below them.
    private func said<Below: View>(_ title: String, lines: Int, text: String, @ViewBuilder below: () -> Below) -> some View {
        let titleFont = Fonts.searchEmptyTitle(isCompact: layout.isCompact)
        return VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(titleFont.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineSpacing(Fonts.lineSpacing(for: titleFont, pitch: layout.emptyTitleLine))
                .lineLimit(lines)
                .truncationMode(.middle)
                .frame(height: CGFloat(lines) * layout.emptyTitleLine)
            Text(text)
                .font(Fonts.searchEmptyText(isCompact: layout.isCompact).swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .lineLimit(1)
                .frame(height: layout.emptyTextLine)
                .padding(.top, P.emptyTextGap)
            below()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.horizontal, layout.emptySide)
        .padding(.top, layout.emptyTop)
    }

    private var clearButton: some View {
        Button {
            model.clearSearch()
            onClearFocus()
        } label: {
            Text(SearchPanelModel.clearTitle)
                .font(Fonts.searchButton.swiftUI)
                .foregroundStyle(tokens.buttonText.swiftUI)
                .lineLimit(1)
                .padding(.horizontal, Metrics.Button.smallPadding)
                .frame(height: Metrics.Button.smallHeight)
        }
        .buttonStyle(SurfaceButtonStyle(kind: .subtle, theme: model.theme))
        .focusOutline(
            model.showsFocusRing && model.focus == .clearSearch, radius: Metrics.Button.smallHeight / 2,
            gap: Metrics.Button.ringGap, tokens: tokens
        )
    }

    private func resultsList(_ items: [SearchItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        searchRow(item)
                            .id(item.target)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(Self.listTop)
            }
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
        .modifier(ListEnd(fade: layout.fade, tokens: tokens))
    }

    private func searchRow(_ item: SearchItem) -> some View {
        let isSelected = model.selectedTarget == item.target
        return Button(action: { model.open(item) }) {
            SearchRowFace(item: item, isSelected: isSelected, layout: layout, theme: model.theme)
        }
        .buttonStyle(.clickable)
        .accessibilityLabel(model.spokenName(of: item, in: model.displayedItems))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityFocused($focusedRow, equals: item.target)
        .onRowMoved { model.rowMoved(item.target, isInView: $0) }
    }

    private func noticeSection(_ notice: SearchPanelModel.FileNotice) -> some View {
        let color = notice.isWarning ? tokens.warning : tokens.secondary
        return VStack(spacing: 0) {
            PanelDivider(color: tokens.dialogBorder)
                .accessibilityHidden(true)
            HStack(spacing: P.noticeIconGap) {
                // The color is never the only sign of a warning.
                if notice.isWarning { SwiftUIIcon(icon: .alert, size: layout.noticeIcon, color: color) }
                Text(notice.text)
                    .font(Fonts.searchNotice(isCompact: layout.isCompact).swiftUI)
                    .foregroundStyle(color.swiftUI)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: layout.noticeLine)
            .padding(.horizontal, layout.footerSide)
            .padding(.top, layout.noticeTop)
            .padding(.bottom, layout.noticeBottom)
        }
        .padding(.top, layout.noticeGap)
    }

    private var footer: some View {
        let font = Fonts.searchLegend(isCompact: layout.isCompact).swiftUI
        return HStack(spacing: layout.legendGap) {
            ForEach(model.legendKeys, id: \.self) { key in
                Text(key)
                    .font(font)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            closeButton(font)
            Spacer(minLength: 0)
        }
        .frame(height: layout.legendLine)
        .padding(.horizontal, layout.footerSide)
        .padding(.top, layout.legendTop)
        .padding(.bottom, layout.legendBottom)
    }

    /// The last key of the footer also closes with a click. What takes the click goes beyond the text without moving it. Still,
    /// it looks like the other keys. The pointer and the keyboard make its text stronger, and the ring is next to it.
    private func closeButton(_ font: Font) -> some View {
        let isFocused = model.showsFocusRing && model.focus == .close
        return Button(action: model.onClose) {
            Text(SearchPanelModel.closeLegend)
                .font(font)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, P.closePadding)
                .frame(height: P.closeHit)
        }
        .buttonStyle(KeyButtonStyle(isFocused: isFocused, theme: model.theme))
        .focusOutline(isFocused, radius: P.closeHit / 2, tokens: tokens)
        .padding(.horizontal, -P.closePadding)
        .padding(.vertical, -(P.closeHit - layout.legendLine) / 2)
        .accessibilityLabel(SearchPanelModel.closeTitle)
    }
}

/// What a row shows. It holds only values, so that SwiftUI draws it again only when one of them changes, or the pointer comes
/// and goes.
private struct SearchRowFace: View {
    let item: SearchItem
    let isSelected: Bool
    let layout: Metrics.SearchPanel.Layout
    let theme: Theme
    @State private var isHovered = false

    private var iconSize: CGFloat {
        if case .agent = item.icon { return layout.rowAgentIcon }
        return layout.rowIcon
    }

    var body: some View {
        let tokens = Tokens.of(theme)
        HStack(spacing: layout.rowIconGap) {
            DisplayIconView(icon: item.icon, size: iconSize, color: isSelected ? tokens.blue : tokens.secondary, theme: theme)
                // The drawing of an agent is larger, and the texts start at the same place in every row.
                .frame(width: layout.rowIcon, height: layout.rowIcon)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.title)
                    .font(Fonts.searchRowTitle(isCompact: layout.isCompact).swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(height: layout.rowTitleLine)
                detail
                    .font(Fonts.searchRowDetail(isCompact: layout.isCompact).swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                    .frame(height: layout.rowDetailLine)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, layout.rowPadding)
        .frame(maxWidth: .infinity, minHeight: layout.row, maxHeight: layout.row, alignment: .leading)
        .background {
            // The chosen row does not add what the pointer does to the others.
            if isSelected {
                // Only the room for it: what shows is the piece behind.
                Rectangle().hidden().surface(.subtle, radius: layout.rowRadius, theme: theme)
            } else if isHovered, let highlight = Surface.pointer(.hovered, theme) {
                RoundedRectangle(cornerRadius: layout.rowRadius).fill(highlight.swiftUI)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    private var detail: some View {
        HStack(spacing: 0) {
            if let leading = item.subtitleLeading, !leading.isEmpty {
                if item.kind == .terminal || item.kind == .element || item.kind == .file {
                    Text(leading)
                        .truncationMode(.middle)
                    if !item.subtitleTrailing.isEmpty {
                        Text(WorktreePresentation.subtitleSeparator)
                            .fixedSize()
                    }
                } else {
                    Text(item.subtitleTrailing.isEmpty ? leading : leading + WorktreePresentation.subtitleSeparator)
                        .fixedSize()
                }
            }
            if !item.subtitleTrailing.isEmpty {
                Text(item.subtitleTrailing)
                    .truncationMode(.middle)
            }
        }
    }
}

/// The end of a list that goes on below fades, and a bar at its side shows how far down it is. Neither takes room or a click.
struct ListEnd: ViewModifier {
    /// What of the list shows, as far as these two need to know.
    struct Place: Equatable, Sendable {
        var hidesRows = false
        /// Where the bar starts and how tall it is. `nil` while the whole list shows.
        var bar: Bar?
    }

    struct Bar: Equatable, Sendable {
        let y, height: CGFloat
    }

    let fade: CGFloat
    let tokens: Tokens
    @State private var place = Place()

    /// `visibleEnd` is how far down the content shows.
    nonisolated static func hidesRows(visibleEnd: CGFloat, contentHeight: CGFloat) -> Bool {
        visibleEnd < contentHeight - Metrics.border
    }

    /// In whole points, so that it only moves when the eye can tell.
    nonisolated static func bar(offset: CGFloat, visible: CGFloat, content: CGFloat) -> Bar? {
        typealias P = Metrics.SearchPanel
        let room = visible - P.scrollerInset * 2
        guard content > visible + Metrics.border, room > P.scrollerMinHeight else { return nil }
        let height = max(P.scrollerMinHeight, (room * visible / content).rounded())
        let share = min(max(offset / (content - visible), 0), 1)
        return Bar(y: (P.scrollerInset + share * (room - height)).rounded(), height: height)
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Place.self) { geometry in
                let offset = geometry.contentOffset.y, visible = geometry.visibleRect.height, all = geometry.contentSize.height
                return Place(
                    hidesRows: Self.hidesRows(visibleEnd: offset + visible, contentHeight: all),
                    bar: Self.bar(offset: offset, visible: visible, content: all)
                )
            } action: { _, new in
                place = new
            }
            .overlay(alignment: .bottom) {
                if place.hidesRows {
                    ListFade(color: tokens.listEndFade)
                        .frame(height: fade)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let bar = place.bar {
                    Capsule()
                        .fill(tokens.secondary.swiftUI.opacity(Metrics.SearchPanel.scrollerOpacity))
                        .frame(width: Metrics.SearchPanel.scroller, height: bar.height)
                        .offset(y: bar.y)
                        .padding(.trailing, Metrics.SearchPanel.scrollerInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// From nothing to the color of the card, downwards. It is drawn once, and again only when its size or color changes.
final class ListFadeView: NSView {
    var color: ColorValue { didSet { if color != oldValue { needsDisplay = true } } }

    init(color: ColorValue) {
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        let changes = newSize != frame.size
        super.setFrameSize(newSize)
        if changes { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let gradient = SurfaceGradient(180, [(AlphaColor(color: color, alpha: 0), 0), (AlphaColor(color: color, alpha: 1), 1)])
        Surface(fill: .linear(gradient)).draw(in: bounds, radius: 0, context: context)
    }
}

private struct ListFade: NSViewRepresentable {
    let color: ColorValue

    func makeNSView(context: Context) -> ListFadeView { ListFadeView(color: color) }
    func updateNSView(_ view: ListFadeView, context: Context) { view.color = color }
}

/// AppKit text field wrapped for SwiftUI so focus and ↑/↓/Return/Esc work reliably, including in headless windows.
private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let theme: Theme
    let isCompact: Bool
    let onMove: (Int) -> Void
    let onConfirm: () -> Void
    let onCancel: (NSTextView) -> Void
    let onTab: (Int) -> Void
    let onClick: () -> Void
    let onFocusChange: (Bool) -> Void
    let onReady: (NSTextField) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> FocusTrackingSearchField {
        let field = FocusTrackingSearchField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.onClick = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onClick()
        }
        field.onFocusChange = { [weak coordinator = context.coordinator] isFocused in
            coordinator?.parent.onFocusChange(isFocused)
        }
        field.stringValue = text
        field.setAccessibilityLabel("Buscar no projeto")
        applyTheme(to: field)
        onReady(field)
        return field
    }

    func updateNSView(_ field: FocusTrackingSearchField, context: Context) {
        context.coordinator.parent = self
        if !field.isComposing, field.stringValue != text { field.stringValue = text }
        applyTheme(to: field)
        onReady(field)
    }

    private func applyTheme(to field: FocusTrackingSearchField) {
        let tokens = Tokens.of(theme), font = Fonts.searchField(isCompact: isCompact)
        if field.font != font { field.font = font }
        field.textColor = tokens.text.ns
        field.caretColor = tokens.accent.ns
        field.placeholderAttributedString = NSAttributedString(
            string: "Buscar no projeto…", attributes: [.font: font, .foregroundColor: tokens.secondary.ns]
        )
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField

        init(parent: SearchField) { self.parent = parent }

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

private final class FocusTrackingSearchField: NSTextField {
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// Of the bar that blinks where the text goes on.
    var caretColor: NSColor? { didSet { showCaretColor() } }

    private func showCaretColor() {
        guard let caretColor, let editor = currentEditor() as? NSTextView else { return }
        editor.insertionPointColor = caretColor
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            showCaretColor()
            onFocusChange?(true)
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        if window?.firstResponder !== self && window?.firstResponder !== currentEditor() {
            onFocusChange?(false)
        }
    }
}
