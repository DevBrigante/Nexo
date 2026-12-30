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
    @ObservationIgnored private var lastDesiredHeight: CGFloat = Metrics.SearchPanel.minHeight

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

    /// Of the card around the rows: what is above the first one, and the footer.
    private var heightAroundRows: CGFloat {
        typealias P = Metrics.SearchPanel
        return P.header + Metrics.border + P.fieldTop + P.fieldHeight + P.footerHeight
            + (isSearching ? P.listTop : P.recentHeaderHeight + P.recentListTop)
            + (fileNotice == nil ? 0 : P.noticeHeight)
    }

    /// With every row in view.
    var desiredHeight: CGFloat {
        typealias P = Metrics.SearchPanel
        let count = CGFloat(displayedItems.count)
        guard count > 0 else { return P.minHeight }
        return max(P.minHeight, heightAroundRows + count * P.rowHeight + (count - 1) * P.rowSpacing + P.listBottom)
    }

    /// The most that fits in `available`. When the rows do not, the last one in view is cut in the middle: a whole one would
    /// look like the end of the list.
    func height(fitting available: CGFloat) -> CGFloat {
        typealias P = Metrics.SearchPanel
        let available = min(P.maxHeight, available), half = P.rowHeight / 2, pitch = P.rowHeight + P.rowSpacing
        guard desiredHeight > available, !displayedItems.isEmpty else { return min(desiredHeight, available) }
        let whole = ((available - heightAroundRows - half) / pitch).rounded(.down)
        guard whole >= 0 else { return available }
        return (heightAroundRows + whole * pitch + half).rounded(.down)
    }

    private func notifyHeightChange() {
        let height = desiredHeight
        guard height != lastDesiredHeight else { return }
        lastDesiredHeight = height
        onHeightChange()
    }

    var trimmedQuery: String { ProjectSearch.trimmed(query) }
    var isSearching: Bool { !trimmedQuery.isEmpty }

    var headerTitle: String { "Buscar em \(CleanName.clean(projectName))" }
    var noResultsTitle: String { "Nenhum resultado para “\(CleanName.clean(trimmedQuery))”" }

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
    /// The keys of the footer. Without rows there is nothing to go through or to open.
    var legend: String {
        displayedItems.isEmpty ? "Esc  Fechar" : "↑ ↓  Navegar       ↵  \(confirmTitle)       Esc  Fechar"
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
    static let clearTitle = "Limpar busca"
    static let noResultsHint = "Tente outro nome."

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
        typealias P = Metrics.SearchPanel
        let card = cardFrame, middle = convert(field.bounds, from: field).midY
        return CGRect(
            x: card.minX + P.contentHorizontal, y: middle - P.fieldHeight / 2,
            width: card.width - P.contentHorizontal * 2, height: P.fieldHeight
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
        let width = min(P.width, max(0, area.width - P.margin * 2))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            searchFieldSection
            bodySection
            if let notice = model.fileNotice {
                PanelDivider(color: tokens.frameBorder)
                    .accessibilityHidden(true)
                Text(notice.text)
                    .font(Fonts.searchHint.swiftUI)
                    .foregroundStyle((notice.isWarning ? tokens.warning : tokens.secondary).swiftUI)
                    .lineLimit(1)
                    .frame(height: P.noticeTextHeight)
                    .padding(.leading, P.footerLeading)
                    .padding(.trailing, P.contentHorizontal)
                    .padding(.top, P.noticeTop)
                    .padding(.bottom, P.noticeBottom)
            }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(radius: P.radius, background: tokens.dialogBackground, border: tokens.dialogBorder, shadow: P.shadow, tokens: tokens)
        .onChange(of: focusedRow) { _, row in
            if let row { model.choose(row) }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(model.headerTitle)
                .font(Fonts.searchPanelTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: model.onClose) {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.secondary)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(model.showsFocusRing && model.focus == .close, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel(SearchPanelModel.closeTitle)
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
    }

    private var searchFieldSection: some View {
        HStack(spacing: P.fieldIconGap) {
            SwiftUIIcon(icon: .find, size: P.fieldIcon, color: tokens.secondary)
            SearchField(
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
                    model.isFieldFocused = isFocused
                    if isFocused { model.focus = .field }
                },
                onReady: onFieldReady
            )
        }
        .padding(.leading, P.fieldIconLeading)
        .padding(.trailing, P.fieldTrailing)
        .frame(height: P.fieldHeight)
        .background(RoundedRectangle(cornerRadius: P.fieldRadius).fill(tokens.fieldBackground.swiftUI))
        .overlay(RoundedRectangle(cornerRadius: P.fieldRadius).strokeBorder(tokens.blue.swiftUI, lineWidth: Metrics.border))
        .focusOutline(model.showsFocusRing && model.focus == .field && model.isFieldFocused, radius: P.fieldRadius, tokens: tokens)
        .padding(.horizontal, P.contentHorizontal)
        .padding(.top, P.fieldTop)
    }

    private static let listTop = "top"

    @ViewBuilder
    private var bodySection: some View {
        if !model.isSearching {
            recentSection
        } else if model.results.isEmpty {
            if model.isLoadingFiles {
                emptySection(model.loadingTitle, hint: "Os terminais continuam em execução.")
            } else {
                emptySection(model.noResultsTitle, hint: SearchPanelModel.noResultsHint)
            }
        } else {
            resultsList(model.results, topPadding: P.listTop)
                .overlay(alignment: .topLeading) {
                    if model.isLoadingFiles {
                        progress
                            .padding(.leading, P.contentHorizontal + P.sectionLeading)
                            .padding(.top, (P.listTop - Metrics.Opening.barHeight) / 2)
                    }
                }
        }
    }

    private var progress: some View {
        IndeterminateBar(tokens: tokens, maxWidth: P.progressWidth, segmentRatio: P.progressRatio)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Itens recentes")
                .font(Fonts.searchSectionTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .padding(.leading, P.contentHorizontal + P.sectionLeading)
                .padding(.trailing, P.contentHorizontal)
                .padding(.top, P.sectionTop)
            Text("Comece pelo nome do arquivo, terminal ou branch.")
                .font(Fonts.searchHint.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .padding(.leading, P.contentHorizontal + P.sectionLeading)
                .padding(.trailing, P.contentHorizontal)
                .padding(.top, P.sectionHintGap)
            if !model.recentItems.isEmpty {
                resultsList(model.recentItems, topPadding: P.recentListTop, leading: P.recentRowLeading, maxRowWidth: P.recentRowWidth)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func emptySection(_ title: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(Fonts.searchSectionTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(P.emptyTitleLines)
                .truncationMode(.middle)
            Text(hint)
                .font(Fonts.searchHint.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .padding(.top, P.sectionHintGap)
            if model.isLoadingFiles {
                progress.padding(.top, P.progressTop)
            } else {
                SwiftUIButton(
                    title: SearchPanelModel.clearTitle, style: .normal, tokens: tokens, width: P.clearButtonWidth
                ) {
                    model.clearSearch()
                    onClearFocus()
                }
                .focusOutline(model.showsFocusRing && model.focus == .clearSearch, radius: Metrics.Dialog.buttonRadius, tokens: tokens)
                .padding(.top, P.clearButtonTop)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.leading, P.contentHorizontal + P.sectionLeading)
        .padding(.trailing, P.contentHorizontal)
        .padding(.top, P.sectionTop)
    }

    private func resultsList(
        _ items: [SearchItem],
        topPadding: CGFloat,
        leading: CGFloat = P.contentHorizontal,
        maxRowWidth: CGFloat? = nil
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: P.rowSpacing) {
                    ForEach(items) { item in
                        searchRow(item, maxWidth: maxRowWidth)
                            .id(item.target)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leading)
                .padding(.trailing, P.contentHorizontal)
                .padding(.top, topPadding)
                .padding(.bottom, P.listBottom)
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
        // The notice brings its own line.
        .modifier(MoreRowsDivider(color: tokens.frameBorder, isOn: model.fileNotice == nil))
    }

    private func searchRow(_ item: SearchItem, maxWidth: CGFloat? = nil) -> some View {
        let isSelected = model.selectedTarget == item.target
        return Button(action: { model.open(item) }) {
            HStack(spacing: 0) {
                DisplayIconView(
                    icon: item.icon,
                    size: P.rowIcon,
                    color: isSelected ? tokens.blue : tokens.secondary,
                    theme: model.theme
                )
                    .padding(.trailing, P.rowIconGap)
                    .padding(.bottom, P.rowLift * 2)
                VStack(alignment: .leading, spacing: P.rowTextGap) {
                    Text(item.title)
                        .font(Fonts.rowTitle.swiftUI)
                        .foregroundStyle((isSelected ? tokens.blue : tokens.text).swiftUI)
                        .lineLimit(1)
                        .truncationMode(.middle)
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
                    .font(Fonts.rowSubtitle.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineLimit(1)
                }
                .padding(.bottom, P.rowLift * 2)
                .padding(.trailing, P.rowArrowGap)
                .frame(maxWidth: .infinity, alignment: .leading)
                SwiftUIIcon(icon: .arrow, size: P.rowArrow, color: tokens.secondary)
            }
            .padding(.leading, P.rowLeading)
            .padding(.trailing, P.rowTrailing)
            .frame(maxWidth: maxWidth ?? .infinity, minHeight: P.rowHeight, maxHeight: P.rowHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: P.rowRadius)
                    .fill((isSelected ? tokens.selectedRowBackground : tokens.dialogBackground).swiftUI)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .accessibilityLabel(model.spokenName(of: item, in: model.displayedItems))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityFocused($focusedRow, equals: item.target)
        .onRowMoved { model.rowMoved(item.target, isInView: $0) }
    }

    private var footer: some View {
        Text(model.legend)
            .font(Fonts.rowSubtitle.swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
            .lineLimit(1)
            .padding(.leading, P.footerLeading)
            .padding(.trailing, P.contentHorizontal)
            .padding(.top, P.footerTop)
            .padding(.bottom, P.footerBottom)
            .accessibilityHidden(true)
    }
}

/// A line at the top of the footer while the list goes on below it. It is drawn over the footer, and takes no height.
struct MoreRowsDivider: ViewModifier {
    let color: ColorValue
    let isOn: Bool
    @State private var hasMore = false

    /// `visibleEnd` is how far down the content shows. What is below the last row does not count.
    nonisolated static func hidesRows(visibleEnd: CGFloat, contentHeight: CGFloat) -> Bool {
        visibleEnd < contentHeight - Metrics.SearchPanel.listBottom - Metrics.border
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { geometry in
                Self.hidesRows(
                    visibleEnd: geometry.contentOffset.y + geometry.visibleRect.height, contentHeight: geometry.contentSize.height
                )
            } action: { _, isMore in
                hasMore = isMore
            }
            .overlay(alignment: .bottom) {
                if isOn && hasMore {
                    PanelDivider(color: color)
                        .offset(y: Metrics.border)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// AppKit text field wrapped for SwiftUI so focus and ↑/↓/Return/Esc work reliably, including in headless windows.
private struct SearchField: NSViewRepresentable {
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

    func makeNSView(context: Context) -> FocusTrackingSearchField {
        let field = FocusTrackingSearchField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = Fonts.searchField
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

    private func applyTheme(to field: NSTextField) {
        let tokens = Tokens.of(theme)
        field.textColor = tokens.text.ns
        field.placeholderAttributedString = NSAttributedString(
            string: "Buscar no projeto…",
            attributes: [.font: Fonts.searchField, .foregroundColor: tokens.secondary.ns]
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
