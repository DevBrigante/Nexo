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
final class BranchListView: CardModalView {
    enum Action: Equatable {
        case back, confirm, retry
        case select(String)
    }

    @Observable
    @MainActor
    final class Model {
        fileprivate(set) var state = BranchListState()
        fileprivate(set) var theme: Theme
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
        footer = TextLabel(font: Fonts.fieldLabel, color: Tokens.of(theme).secondary.ns, truncation: .byTruncatingMiddle)
        super.init(title: "Usar branch existente", back: "Voltar", confirm: "Abrir branch", theme: theme) { onAction(.back) }
        for view in [hosting, footer] { card.addSubview(view) }
        confirmButton.onClick = { onAction(.confirm) }
    }

    func show(_ state: BranchListState) {
        model.state = state
        footer.text = state.footer?.text ?? ""
        footer.isHidden = state.footer == nil
        if case .folder? = state.footer { footer.font = Fonts.branchPath } else { footer.font = Fonts.fieldLabel }
        showColors()
        confirmButton.label.text = state.confirm
        confirmButton.setAccessibilityLabel(state.confirm)
        confirmButton.isEnabled = state.isReady
        confirmButton.label.font = state.isReady ? Fonts.panelButton : Fonts.unavailableButton
        needsLayout = true
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        model.theme = theme
        showColors()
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
        typealias D = Metrics.Dialog
        placeCard(L.size, aboveMiddle: L.aboveMiddle, titleX: L.titleX)
        hosting.frame = CGRect(x: 0, y: D.header + Metrics.border, width: L.size.width, height: L.listHeight)
        footer.place(x: L.footerX, midY: L.footerMiddle, width: L.size.width - L.footerX * 2)
        let y = L.size.height - L.buttonsBottom - D.buttonHeight
        confirmButton.frame = CGRect(
            x: L.size.width - L.buttonsRight - L.confirmWidth, y: y, width: L.confirmWidth, height: D.buttonHeight
        )
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - L.buttonSpacing - L.backWidth, y: y, width: L.backWidth, height: D.buttonHeight
        )
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override func takeKeyboard() { window?.makeFirstResponder(self) }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: move(by: 1)
        case Direction.up.key: move(by: -1)
        case "\r", "\u{03}":
            // Held down, it may be the one that opened the list.
            guard !event.isARepeat else { return }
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
                Text("Localizando as branches…")
                    .font(Fonts.secondaryText.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
            }
        case .unreadable:
            message {
                Text("Não foi possível ler as branches.")
                    .font(Fonts.emptyPanel.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                SwiftUIButton(title: "Tentar de novo", style: .normal, tokens: tokens, width: P.retryWidth) {
                    model.onAction(.retry)
                }
                .padding(.top, P.retryTop - P.messageGap)
            }
        case .rows(let rows, let isTruncated):
            ScrollViewReader { proxy in
                ScrollView {
                    // There may be thousands.
                    LazyVStack(alignment: .leading, spacing: L.rowSpacing) {
                        ForEach(rows, id: \.branch) { row in
                            Button { model.onAction(.select(row.branch)) } label: {
                                PanelRow(
                                    icon: .branch, title: WorktreePresentation.cleanBranch(row.branch),
                                    detail: WorktreePresentation.subtitle(of: row.place),
                                    isSelected: row.branch == model.state.selected, selectedTitle: tokens.blue, tokens: tokens
                                )
                            }
                            .buttonStyle(.clickable)
                            .accessibilityLabel(Self.spokenName(of: row))
                            .accessibilityAddTraits(row.branch == model.state.selected ? .isSelected : [])
                            .id(row.branch)
                        }
                        if isTruncated {
                            Text(WorktreePresentation.truncatedBranchesNotice(count: rows.count))
                                .font(Fonts.rowSubtitle.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .lineLimit(1)
                                .padding(.leading, P.rowLeading)
                        }
                    }
                    .padding(.horizontal, L.listSide)
                    .padding(.top, L.listTop)
                    .padding(.bottom, L.listBottom)
                }
                .scrollIndicators(.never)
                .onAppear { if let selected = model.state.selected { proxy.scrollTo(selected) } }
                .onChange(of: model.state.selected) { _, selected in
                    if let selected { proxy.scrollTo(selected) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func message<Message: View>(@ViewBuilder _ content: () -> Message) -> some View {
        VStack(alignment: .leading, spacing: P.messageGap) { content() }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, P.messageHorizontal)
            .padding(.vertical, P.messageVertical)
    }
}
