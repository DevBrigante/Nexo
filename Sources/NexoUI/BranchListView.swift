import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// What the list of the branches shows.
struct BranchListState: Equatable {
    struct Row: Equatable {
        var branch: String
        var place: BranchPlace
    }

    enum Content: Equatable {
        case loading, unreadable
        case rows([Row], isTruncated: Bool)
    }

    enum Footer: Equatable {
        case folder(String)
        /// Every branch is in use.
        case warning(String)
        case problem(String)

        var text: String {
            switch self {
            case .folder(let text), .warning(let text), .problem(let text): text
            }
        }
    }

    var content = Content.loading
    var selected: String?
    var footer: Footer?
    var confirm = ""
    var isReady = true

    var rows: [Row] {
        if case .rows(let rows, _) = content { rows } else { [] }
    }
}

/// Shows the branches of the repository, and where each one is. It only shows and reports, as the form.
final class BranchListView: WorktreeCardView {
    enum Action: Equatable {
        case back, confirm, retry
        case select(String)
    }

    @Observable
    @MainActor
    final class Model {
        fileprivate(set) var state = BranchListState()
        fileprivate(set) var theme: Theme
        /// The window has little height.
        fileprivate(set) var isCompact = false
        /// The arrows chose the selected row.
        @ObservationIgnored fileprivate(set) var isChosen = false
        let onAction: (Action) -> Void

        init(theme: Theme, onAction: @escaping (Action) -> Void) {
            self.theme = theme
            self.onAction = onAction
        }
    }

    let footer: TextLabel
    let model: Model
    private let hosting: NSHostingView<BranchRowsView>
    private let onAction: (Action) -> Void
    /// To VoiceOver.
    var onAnnounce: (String) -> Void = { _ in }

    var state: BranchListState { model.state }

    init(theme: Theme, onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        model = Model(theme: theme, onAction: onAction)
        hosting = NSHostingView(rootView: BranchRowsView(model: model))
        footer = TextLabel(font: Fonts.worktreeLabel(.regular), color: Tokens.of(theme).secondary.ns, truncation: .byTruncatingMiddle)
        super.init(title: "Usar branch existente", back: "Voltar", confirm: "Abrir branch", theme: theme) { onAction(.back) }
        for view in [hosting, footer] { card.addSubview(view) }
        confirmButton.onClick = { onAction(.confirm) }
    }

    func show(_ state: BranchListState) {
        model.state = state
        footer.text = state.footer?.text ?? ""
        footer.isHidden = state.footer == nil
        showFooterFont()
        showColors()
        confirmButton.label.text = state.confirm
        confirmButton.setAccessibilityLabel(state.confirm)
        setConfirm(isEnabled: state.isReady)
        needsLayout = true
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        model.theme = theme
        showColors()
    }

    override func showLetters() {
        model.isCompact = measures == .compact
        showFooterFont()
    }

    private func showFooterFont() {
        let isPath = if case .folder? = state.footer { true } else { false }
        let font = isPath ? measures.commandFont : Fonts.worktreeLabel(measures)
        if footer.font != font { footer.font = font }
    }

    private func showColors() {
        footer.color = switch model.state.footer {
        case .warning: tokens.warning.ns
        case .problem: tokens.error.ns
        case .folder, nil: tokens.secondary.ns
        }
    }

    override func layout() {
        super.layout()
        typealias L = Metrics.BranchList
        measureWindow()
        let measures = measures, isLow = measures == .compact, width = min(measures.scaled(L.width), roomWidth)
        // Without a branch to tell about, there is no line for it.
        let hasFooter = state.footer != nil || !state.rows.isEmpty
        let toFooter = hasFooter ? (isLow ? L.compactToFooter : L.toFooter) : 0
        let toButtons = isLow ? L.compactFooterToButtons : L.footerToButtons
        let below = toFooter + toButtons + measures.buttonHeight + measures.margin
        let left = max(0, roomHeight(forWidth: width) - measures.header - below)
        let list = listHeight > left && !state.rows.isEmpty
            ? ListMove.height(in: left, rows: state.rows.count, of: rowHeight) : min(listHeight, left)
        placeCard(CGSize(width: width, height: measures.header + list + below))
        hosting.frame = CGRect(x: 0, y: measures.header, width: width, height: list)
        footer.place(x: L.footerX, midY: hosting.frame.maxY + toFooter, width: width - L.footerX * 2)
        placeButtons([backButton, confirmButton], y: hosting.frame.maxY + toFooter + toButtons)
    }

    private var rowHeight: CGFloat {
        measures == .compact ? Metrics.WorktreePanel.compactRowHeight : Metrics.WorktreePanel.rowHeight
    }

    /// Of what there is to show, up to what fits in the card of the design.
    private var listHeight: CGFloat {
        typealias L = Metrics.BranchList
        typealias P = Metrics.WorktreePanel
        switch state.content {
        case .loading: return L.messageHeight
        case .unreadable: return L.retryHeight
        case .rows(let rows, let isTruncated):
            let notice = isTruncated ? P.truncatedTop + P.truncatedHeight : 0
            return min(CGFloat(rows.count) * rowHeight + notice + L.listMargin, L.maxRows * rowHeight)
        }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func takeKeyboard() { window?.makeFirstResponder(self) }
    /// To the branches: on the other button, the same key again would give up.
    override func leaveConfirm() { takeKeyboard() }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: move(by: 1)
        case Direction.up.key: move(by: -1)
        case "\r", "\u{03}":
            if hasKeyboard(backButton) { onAction(.back) } else if state.isReady { onAction(.confirm) }
        default: super.keyDown(with: event)
        }
    }

    private func move(by step: Int) {
        let rows = state.rows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.branch == state.selected }
        let row = rows[index.map { min(max($0 + step, 0), rows.count - 1) } ?? 0]
        guard row.branch != state.selected else { return }
        model.isChosen = true
        onAction(.select(row.branch))
        onAnnounce(BranchRowsView.spokenName(of: row))
    }
}

private struct BranchRowsView: View {
    private typealias L = Metrics.BranchList
    private typealias P = Metrics.WorktreePanel
    let model: BranchListView.Model

    private var tokens: Tokens { Tokens.of(model.theme) }

    static func spokenName(of row: BranchListState.Row) -> String {
        "\(WorktreePresentation.cleanBranch(row.branch)), \(WorktreePresentation.subtitle(of: row.place))"
    }

    var body: some View {
        switch model.state.content {
        case .loading:
            message {
                HStack(spacing: Metrics.WorktreeCard.workingGap) {
                    WorkingMark(size: Metrics.WorktreeCard.working, tokens: tokens)
                    Text("Localizando as branches…")
                        .font(Fonts.body.swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                }
            }
        case .unreadable:
            message {
                Text("Não foi possível ler as branches.")
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                SmallWorktreeButton(title: "Tentar de novo", tokens: tokens) { model.onAction(.retry) }
            }
        case .rows(let rows, let isTruncated):
            ScrollViewReader { proxy in
                ScrollView {
                    // There may be thousands.
                    LazyVStack(alignment: .leading, spacing: P.rowSpacing) {
                        ForEach(rows, id: \.branch) { row in
                            Button {
                                model.isChosen = false
                                model.onAction(.select(row.branch))
                            } label: {
                                PanelRow(
                                    icon: nil, title: WorktreePresentation.cleanBranch(row.branch),
                                    detail: WorktreePresentation.subtitle(of: row.place),
                                    isSelected: row.branch == model.state.selected, selectedTitle: tokens.blue,
                                    isCompact: model.isCompact, tokens: tokens
                                )
                            }
                            .buttonStyle(.clickable)
                            .accessibilityLabel(Self.spokenName(of: row))
                            .accessibilityAddTraits(row.branch == model.state.selected ? .isSelected : [])
                            .id(row.branch)
                        }
                        if isTruncated {
                            Text(WorktreePresentation.truncatedBranchesNotice(count: rows.count))
                                .font(Fonts.caption.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .lineLimit(1)
                                .frame(height: P.truncatedHeight)
                                .padding(.leading, P.rowLeading)
                                .padding(.top, P.truncatedTop)
                        }
                    }
                    .padding(.horizontal, L.listMargin)
                    .padding(.bottom, L.listMargin)
                }
                .scrollIndicators(.never)
                .fadedEnd(tokens.dialogBackground, height: Metrics.WorktreeCard.fade)
                .onAppear { if let selected = model.state.selected { proxy.scrollTo(selected) } }
                .onChange(of: model.state.selected) { before, selected in
                    guard let selected else { return }
                    let branches = rows.map(\.branch)
                    proxy.scrollTo(model.isChosen ? ListMove.target(from: before, to: selected, in: branches) : selected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func message<Message: View>(@ViewBuilder _ content: () -> Message) -> some View {
        VStack(alignment: .leading, spacing: P.retryGap) { content() }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, P.messageHorizontal)
            .padding(.top, P.messageTop)
    }
}
