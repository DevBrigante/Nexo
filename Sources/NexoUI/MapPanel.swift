import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// One branch row listed below the minimap in the project map panel.
struct MapBranchItem: Equatable, Identifiable, Sendable {
    enum Action: Equatable, Sendable {
        case worktree(Worktree)
        case area(UUID?)
    }

    let id: String
    let title: String
    let isActive: Bool
    let isDetached: Bool
    let isEnabled: Bool
    let action: Action

    var spokenName: String {
        var parts = [title]
        if isDetached { parts.append(WorktreePresentation.detached) }
        if isActive { parts.append("área ativa") }
        return parts.joined(separator: ", ")
    }
}

/// Shared state between `WorkspaceController` and the SwiftUI project map panel.
@Observable
@MainActor
final class MapPanelModel {
    enum BranchContent: Equatable {
        case loading
        case noRepository
        case unreadable
        case list([MapBranchItem], truncated: Bool)
    }

    enum Focus: Hashable {
        case list
        case retry
        case close
    }

    var theme: Theme
    var areas: [MapAreaInput]
    var terminals: [MapTerminalInput]
    var branchContent: BranchContent { didSet { syncSelection() } }
    /// True when the latest Git worktree reading failed even if existing areas or a prior list remain navigable.
    var readFailed: Bool { didSet { if readFailed != oldValue { syncSelection() } } }
    /// Row highlighted by keyboard navigation. `nil` until arrow keys are used.
    private(set) var selectedID: String?
    var focus: Focus = .list
    /// Blue ring shows only after Tab or Shift+Tab, and hides on click.
    var showsFocusRing = false
    /// Tab or Shift+Tab moved focus to a specific stop.
    private var isFocusChosen = false

    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var id: String?
    }
    private(set) var scroll = Scroll()
    /// Rows whose middle is scrolled out of view.
    @ObservationIgnored private(set) var rowsOutOfView: Set<String> = []
    /// To VoiceOver.
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }

    let onSelectArea: (UUID?) -> Void
    let onSelectBranch: (MapBranchItem.Action) -> Void
    let onRetry: () -> Void
    let onClose: () -> Void

    init(
        theme: Theme,
        areas: [MapAreaInput],
        terminals: [MapTerminalInput],
        branchContent: BranchContent,
        readFailed: Bool = false,
        onSelectArea: @escaping (UUID?) -> Void,
        onSelectBranch: @escaping (MapBranchItem.Action) -> Void,
        onRetry: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.theme = theme
        self.areas = areas
        self.terminals = terminals
        self.branchContent = branchContent
        self.readFailed = readFailed
        self.onSelectArea = onSelectArea
        self.onSelectBranch = onSelectBranch
        self.onRetry = onRetry
        self.onClose = onClose
        syncSelection()
    }

    var branches: [MapBranchItem] {
        if case .list(let items, _) = branchContent { items } else { [] }
    }

    var enabledBranches: [MapBranchItem] { branches.filter(\.isEnabled) }
    var hasBranchList: Bool { !branches.isEmpty }
    var showsRetry: Bool { branchContent == .unreadable || (hasBranchList && readFailed) }

    var focusOrder: [Focus] {
        var stops: [Focus] = []
        if !enabledBranches.isEmpty { stops.append(.list) }
        if showsRetry { stops.append(.retry) }
        stops.append(.close)
        return stops
    }

    func hideFocusRing() { showsFocusRing = false }

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let current = stops.firstIndex(of: focus) ?? 0
        focus = stops[(current + step + stops.count) % stops.count]
        isFocusChosen = true
        showsFocusRing = true
    }

    func layout(in size: CGSize) -> ProjectMapLayout {
        typealias P = Metrics.MapPanel
        return ProjectMapLayout.compute(
            areas: areas,
            terminals: terminals,
            in: size,
            padding: P.mapPadding,
            areaInset: P.mapAreaInset,
            outerMargin: P.mapOuterMargin,
            minTerminalSize: P.mapMinTerminal,
            minAreaSize: P.mapMinArea
        )
    }

    func select(_ branch: MapBranchItem) {
        guard branch.isEnabled else { return }
        onSelectBranch(branch.action)
    }

    func rowMoved(_ id: String, isInView: Bool) {
        if isInView { rowsOutOfView.remove(id) } else { rowsOutOfView.insert(id) }
    }

    func moveSelection(delta: Int) {
        let items = enabledBranches
        guard !items.isEmpty else {
            selectedID = nil
            return
        }
        let enteredList = focus != .list
        focus = .list
        isFocusChosen = false
        let anchorID = selectedID ?? items.first(where: \.isActive)?.id
        let index = items.firstIndex { $0.id == anchorID }
        let chosen = items[index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0]
        let isAnother = chosen.id != selectedID
        selectedID = chosen.id
        scroll(to: chosen.id)
        if isAnother || enteredList { onAnnounce(chosen.spokenName) }
    }

    /// Goes only to a row currently in view, or activates the focused control. An off-screen selected row scrolls into view first.
    func confirmSelection() {
        switch focus {
        case .retry:
            if showsRetry { onRetry() }
        case .close:
            if isFocusChosen { onClose() }
        case .list:
            let targetID = selectedID ?? enabledBranches.first(where: \.isActive)?.id
            guard let target = enabledBranches.first(where: { $0.id == targetID }) else { return }
            if rowsOutOfView.contains(target.id) {
                scroll(to: target.id)
            } else {
                onSelectBranch(target.action)
            }
        }
    }

    var desiredHeight: CGFloat {
        typealias P = Metrics.MapPanel
        let mapBlock = P.mapTop + P.mapHeight
        let listBlock: CGFloat = switch branchContent {
        case .loading, .noRepository:
            P.messageHeight
        case .unreadable:
            P.errorHeight
        case .list(let items, let truncated):
            P.listTop + P.listBottom
                + CGFloat(items.count) * P.rowHeight
                + CGFloat(max(0, items.count - 1)) * P.rowSpacing
                + (truncated ? P.truncatedTop + P.truncatedHeight : 0)
                + (readFailed ? Metrics.border + P.errorHeight : 0)
        }
        return P.header + Metrics.border + mapBlock + listBlock
    }

    private func scroll(to id: String?) {
        scroll.count += 1
        scroll.id = id
        if let id { rowsOutOfView.remove(id) }
    }

    func clearSelection() {
        selectedID = nil
        isFocusChosen = false
        showsFocusRing = false
        syncSelection()
    }

    private func syncSelection() {
        if let selectedID, !enabledBranches.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
        }
        let stops = focusOrder
        if !isFocusChosen || !stops.contains(focus) {
            isFocusChosen = false
            focus = stops.first ?? .close
        }
    }
}

/// AppKit container for the SwiftUI project map panel.
final class MapPanelHostView: NSView {
    let model: MapPanelModel
    private let hosting: NSHostingView<MapPanelView>

    init(model: MapPanelModel) {
        self.model = model
        hosting = NSHostingView(rootView: MapPanelView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    /// Above the zoom controls at the bottom right, growing with its branch list up to the top strip.
    func frame(fitting area: CGRect, endingBefore end: CGFloat? = nil) -> CGRect {
        typealias P = Metrics.MapPanel
        typealias Z = Metrics.ZoomControls
        let bottom = min(area.height - Z.margin - Z.size.height - P.barGap, end ?? area.height)
        let width = min(P.width, max(0, area.width - P.margin * 2))
        let height = min(model.desiredHeight, max(0, bottom - P.topMargin))
        return CGRect(x: area.width - P.margin - width, y: bottom - height, width: width, height: height)
    }

    func place(in area: CGRect, endingBefore end: CGFloat) {
        frame = frame(fitting: area, endingBefore: end)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

private struct MapPanelView: View {
    private typealias P = Metrics.MapPanel
    @Bindable var model: MapPanelModel
    @FocusState private var focusedControl: MapPanelModel.Focus?

    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            minimapSection
            branchesSection
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(radius: P.radius, background: tokens.dialogBackground, border: tokens.dialogBorder, shadow: P.shadow, tokens: tokens)
        .onChange(of: focusedControl) { _, target in
            if let target { model.focus = target }
        }
        .onChange(of: model.focus) { _, focus in
            switch focus {
            case .close, .retry: focusedControl = focus
            case .list: focusedControl = nil
            }
        }
        .onChange(of: model.showsFocusRing) { _, shows in
            if shows, model.focus != .list { focusedControl = model.focus }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("Mapa do projeto")
                .font(Fonts.mapPanelTitle.swiftUI)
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
            .focused($focusedControl, equals: .close)
            .focusOutline(model.showsFocusRing && model.focus == .close, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel("Fechar")
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
    }

    private var minimapSection: some View {
        GeometryReader { proxy in
            let layout = model.layout(in: proxy.size)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: P.mapRadius)
                    .fill(tokens.mapSurface.swiftUI)
                if layout.isEmpty {
                    Text("Canvas vazio")
                        .font(Fonts.rowSubtitle.swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else {
                    ForEach(Array(layout.areas.enumerated()), id: \.offset) { _, area in
                        if area.isEmpty, !area.isActive {
                            RoundedRectangle(cornerRadius: P.mapTerminalRadius)
                                .stroke(
                                    tokens.emptyAreaBorder.swiftUI,
                                    style: StrokeStyle(lineWidth: Metrics.border, dash: P.mapEmptyDash)
                                )
                                .frame(width: area.frame.width, height: area.frame.height)
                                .offset(x: area.frame.minX, y: area.frame.minY)
                        }
                    }
                    ForEach(layout.terminals, id: \.id) { terminal in
                        RoundedRectangle(cornerRadius: P.mapTerminalRadius)
                            .fill((terminal.isInActiveArea ? tokens.mapTerminal : tokens.mapInactiveTerminal).swiftUI)
                            .frame(width: terminal.frame.width, height: terminal.frame.height)
                            .offset(x: terminal.frame.minX, y: terminal.frame.minY)
                    }
                    if let active = layout.areas.first(where: \.isActive) {
                        RoundedRectangle(cornerRadius: P.mapActiveRadius)
                            .fill(tokens.mapActiveFill.swiftUI)
                            .overlay(
                                RoundedRectangle(cornerRadius: P.mapActiveRadius)
                                    .strokeBorder(tokens.blue.swiftUI, lineWidth: Metrics.border)
                            )
                            .frame(width: active.frame.width, height: active.frame.height)
                            .offset(x: active.frame.minX, y: active.frame.minY)
                    }
                    // VoiceOver buttons remain available when there is no branch list; pointer clicks go through `MinimapHitOverlay`.
                    ForEach(Array(layout.areas.enumerated()), id: \.offset) { _, area in
                        Button(action: { model.onSelectArea(area.id) }) {
                            Rectangle()
                                .opacity(0)
                        }
                        .buttonStyle(.plain)
                        .allowsHitTesting(false)
                        .frame(width: area.frame.width, height: area.frame.height)
                        .offset(x: area.frame.minX, y: area.frame.minY)
                        .accessibilityHidden(model.hasBranchList)
                        .accessibilityLabel("Ir para os terminais do projeto")
                    }
                    MinimapHitOverlay(layout: layout, onSelect: model.onSelectArea)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: P.mapRadius))
        }
        .frame(height: P.mapHeight)
        .padding(.horizontal, P.mapHorizontal)
        .padding(.top, P.mapTop)
    }

    @ViewBuilder
    private var branchesSection: some View {
        switch model.branchContent {
        case .loading:
            messageBox {
                Text("Localizando as worktrees…")
                    .font(Fonts.searchHint.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
            }
        case .noRepository:
            messageBox {
                Text("Esta pasta não usa Git.")
                    .font(Fonts.searchHint.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
            }
        case .unreadable:
            readFailureBox
        case .list(let items, let truncated):
            VStack(alignment: .leading, spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: P.rowSpacing) {
                            ForEach(items) { branch in
                                branchRow(branch)
                                    .onRowMoved { model.rowMoved(branch.id, isInView: $0) }
                                    .id(branch.id)
                            }
                            if truncated {
                                Text(WorktreePresentation.truncatedNotice(count: items.count))
                                    .font(Fonts.rowSubtitle.swiftUI)
                                    .foregroundStyle(tokens.secondary.swiftUI)
                                    .lineLimit(1)
                                    .padding(.leading, P.rowLeading)
                                    .padding(.top, P.truncatedTop)
                            }
                        }
                        .padding(.horizontal, P.listHorizontal)
                        .padding(.top, P.listTop)
                        .padding(.bottom, P.listBottom)
                    }
                    .scrollIndicators(.never)
                    .onAppear {
                        if let active = items.first(where: \.isActive)?.id { proxy.scrollTo(active) }
                    }
                    .onChange(of: model.scroll) { _, scroll in
                        if let id = scroll.id { proxy.scrollTo(id) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.readFailed {
                    PanelDivider(color: tokens.frameBorder)
                    readFailureBox
                        .frame(height: P.errorHeight)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var readFailureBox: some View {
        messageBox {
            Text("Não foi possível ler as worktrees.")
                .font(Fonts.searchHint.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
            SwiftUIButton(title: "Tentar de novo", style: .normal, tokens: tokens, width: P.retryWidth) {
                model.onRetry()
            }
            .focused($focusedControl, equals: .retry)
            .focusOutline(model.showsFocusRing && model.focus == .retry, radius: Metrics.Dialog.buttonRadius, tokens: tokens)
            .padding(.top, P.retryTop)
        }
    }

    @ViewBuilder
    private func branchRow(_ branch: MapBranchItem) -> some View {
        let isSelected = model.selectedID == branch.id
        let iconColor: ColorValue = (branch.isActive || isSelected) && branch.isEnabled ? tokens.blue : tokens.secondary
        let titleColor: ColorValue = {
            guard branch.isEnabled else { return tokens.secondary }
            if isSelected { return tokens.text }
            return branch.isActive ? tokens.blue : tokens.secondary
        }()
        let content = HStack(spacing: P.rowIconGap) {
            SwiftUIIcon(icon: .branch, size: P.rowIcon, color: iconColor)
            Text(branch.title)
                .font(Fonts.mapBranch.swiftUI)
                .foregroundStyle(titleColor.swiftUI)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.leading, P.rowLeading)
        .padding(.trailing, P.rowTrailing)
        .frame(maxWidth: .infinity, minHeight: P.rowHeight, maxHeight: P.rowHeight, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: P.rowRadius)
                .fill((isSelected ? tokens.selectedRowBackground : tokens.dialogBackground).swiftUI)
        )
        .contentShape(Rectangle())

        let isAccessibleSelected = model.selectedID != nil ? isSelected : branch.isActive
        if branch.isEnabled {
            Button(action: { model.select(branch) }) {
                content
            }
            .buttonStyle(.clickable)
            .accessibilityLabel(branch.spokenName)
            .accessibilityAddTraits(isAccessibleSelected ? .isSelected : [])
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(branch.spokenName)
                .accessibilityAddTraits(isAccessibleSelected ? .isSelected : [])
        }
    }

    private func messageBox<Message: View>(@ViewBuilder _ content: () -> Message) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, P.messageHorizontal)
        .padding(.top, P.messageTop)
        .padding(.bottom, P.messageBottom)
    }
}

/// Single pointer hit-test overlay for the minimap, delegating directly to `ProjectMapLayout.hit(at:)`.
private struct MinimapHitOverlay: NSViewRepresentable {
    let layout: ProjectMapLayout
    let onSelect: (UUID?) -> Void

    func makeNSView(context: Context) -> MinimapTapView {
        MinimapTapView(layout: layout, onSelect: onSelect)
    }

    func updateNSView(_ view: MinimapTapView, context: Context) {
        view.layout = layout
        view.onSelect = onSelect
    }
}

private final class MinimapTapView: Clickable {
    var layout: ProjectMapLayout
    var onSelect: (UUID?) -> Void

    init(layout: ProjectMapLayout, onSelect: @escaping (UUID?) -> Void) {
        self.layout = layout
        self.onSelect = onSelect
        super.init(label: "")
        setAccessibilityElement(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local), layout.hit(at: local) != nil else { return nil }
        return self
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local), let hit = layout.hit(at: local) else { return }
        onSelect(hit.areaID)
    }
}
