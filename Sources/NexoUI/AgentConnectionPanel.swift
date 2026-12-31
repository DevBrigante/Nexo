import AppKit
import NexoProtocol
import Observation
import SwiftUI

extension AgentCLIKind {
    var agent: Agent {
        switch self {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

/// Shared state between `AgentConnectionController` and the SwiftUI "Conexão entre agentes" lateral panel.
@Observable
@MainActor
final class AgentConnectionPanelModel: SidePanelModel {
    enum Focus: Hashable {
        case action(AgentCLIKind)
        case secondary(AgentCLIKind)
        case close
    }

    struct ScrollRequest: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: Focus?
    }

    var theme: Theme
    var paths: AgentChannelPaths { didSet { onRowsChange() } }
    var entries: [AgentEntryState] {
        didSet {
            syncFocus()
            onRowsChange()
        }
    }
    var isDiscovering: Bool { didSet { onRowsChange() } }
    var focus: Focus = .close
    /// Blue focus ring appears on keyboard navigation (Tab / Shift+Tab) and hides on pointer clicks.
    var showsFocusRing = false
    /// Of the size of the window.
    var look = Metrics.AgentList.regular
    private(set) var scroll = ScrollRequest()

    static let title = "Conexão entre agentes"
    static let intro = "O Nexo instala um auxiliar nos agentes que precisam dele, se você quiser, para todos os projetos deste Mac. Login e credenciais não são tocados."
    static let noAgents = "Nenhum agente foi encontrado neste Mac."
    static let howToInstall = "Instale o Claude Code, o Codex ou o Antigravity. Depois, abra este painel de novo."

    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    /// The panel is as tall as what it shows.
    @ObservationIgnored var onRowsChange: () -> Void = {}
    let onAction: (AgentRowAction) -> Void
    let onClose: () -> Void

    init(
        theme: Theme,
        paths: AgentChannelPaths,
        entries: [AgentEntryState],
        isDiscovering: Bool = false,
        onAction: @escaping (AgentRowAction) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.theme = theme
        self.paths = paths
        self.entries = entries
        self.isDiscovering = isDiscovering
        self.onAction = onAction
        self.onClose = onClose
        syncFocus()
    }

    var presentations: [AgentRowPresentation] {
        entries.map { AgentRowPresentation.make(from: $0, paths: paths) }
    }

    var focusOrder: [Focus] {
        var stops: [Focus] = []
        for row in presentations {
            if row.primaryAction != nil { stops.append(.action(row.agent)) }
            if row.secondaryAction != nil { stops.append(.secondary(row.agent)) }
        }
        stops.append(.close)
        return stops
    }

    func hideFocusRing() { showsFocusRing = false }

    func moveFocus(step: Int) {
        let stops = focusOrder
        guard !stops.isEmpty else { return }
        let next: Focus
        if showsFocusRing, let current = stops.firstIndex(of: focus) {
            next = stops[(current + step + stops.count) % stops.count]
        } else {
            next = step >= 0 ? stops[0] : stops[stops.count - 1]
        }
        focus = next
        showsFocusRing = true
        if next != .close {
            scroll.count += 1
            scroll.target = next
        }
        if let spoken = spokenName(of: next) {
            onAnnounce(spoken)
        }
    }

    func activateFocused() {
        // Space and Return act only after keyboard navigation has visibly placed the focus ring, matching `WorktreePanel`.
        guard showsFocusRing else { return }
        switch focus {
        case .close:
            onClose()
        case .action(let agent):
            guard let row = presentations.first(where: { $0.agent == agent }),
                  let action = row.primaryAction?.action else { return }
            onAction(action)
        case .secondary(let agent):
            guard let row = presentations.first(where: { $0.agent == agent }),
                  let action = row.secondaryAction?.action else { return }
            onAction(action)
        }
    }

    private func spokenName(of stop: Focus) -> String? {
        switch stop {
        case .close:
            return SwiftUIButton.spokenName("Fechar")
        case .action(let agent):
            guard let label = presentations.first(where: { $0.agent == agent })?.primaryAction?.accessibilityLabel else {
                return nil
            }
            return SwiftUIButton.spokenName(label)
        case .secondary(let agent):
            guard let label = presentations.first(where: { $0.agent == agent })?.secondaryAction?.accessibilityLabel else {
                return nil
            }
            return SwiftUIButton.spokenName(label)
        }
    }

    private func syncFocus() {
        let stops = focusOrder
        if !stops.contains(focus) {
            showsFocusRing = false
            focus = stops.first ?? .close
        }
    }
}

/// AppKit container for the SwiftUI "Conexão entre agentes" lateral panel.
final class AgentConnectionPanelHostView: SidePanelHostView {
    let model: AgentConnectionPanelModel

    init(model: AgentConnectionPanelModel) {
        self.model = model
        super.init(keys: model, hosting: NSHostingView(rootView: AgentConnectionPanelView(model: model)))
        model.onRowsChange = { [weak self] in self?.placeAgain() }
    }

    override func size(in area: CGRect) -> CGSize {
        let look = Metrics.AgentList.of(windowHeight: area.height)
        let height = look.height(of: model.presentations, isDiscovering: model.isDiscovering)
        return CGSize(width: look.width, height: min(height, Metrics.AgentList.maxHeight))
    }

    override func place(in area: CGRect, endingBefore end: CGFloat) {
        let look = Metrics.AgentList.of(windowHeight: area.height)
        if model.look != look { model.look = look }
        super.place(in: area, endingBefore: end)
    }
}

private struct AgentConnectionPanelView: View {
    private typealias P = Metrics.AgentList
    @Bindable var model: AgentConnectionPanelModel
    private var tokens: Tokens { Tokens.of(model.theme) }
    private var look: P { model.look }
    private var lineSpacing: CGFloat { Fonts.lineSpacing(for: look.textFont, pitch: look.line) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            bodyContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface(.menu, radius: look.modal.radius, theme: model.theme)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(AgentConnectionPanelModel.title)
                .font(look.modal.titleFont.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: model.onClose) {
                SwiftUIIcon(icon: .close, size: Metrics.Modal.close, color: tokens.secondary)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(model.showsFocusRing && model.focus == .close, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel("Fechar")
        }
        .frame(height: look.modal.titleHeight)
        .padding(.leading, look.modal.margin)
        // The X itself is what keeps the distance from the edge.
        .padding(.trailing, Metrics.Modal.closeInset - (P.closeHit - Metrics.Modal.close) / 2)
        .padding(.top, look.modal.margin)
        .frame(height: look.modal.header, alignment: .top)
    }

    @ViewBuilder
    private var bodyContent: some View {
        let rows = model.presentations
        if rows.isEmpty && !model.isDiscovering {
            emptyState
        } else {
            listSection(rows)
        }
    }

    /// Screen 11 (`cliNone`): no supported agent CLI found on this Mac.
    private var emptyState: some View {
        let font = look.modal.textFont, spacing = Fonts.lineSpacing(for: font, pitch: look.emptyLine)
        return VStack(alignment: .leading, spacing: look.emptyGap + spacing) {
            Text(AgentConnectionPanelModel.noAgents)
                .font(look.modal.strongFont.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
            Text(AgentConnectionPanelModel.howToInstall)
                .font(font.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
        }
        .lineSpacing(spacing)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, look.modal.margin)
        .padding(.top, look.introTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func listSection(_ rows: [AgentRowPresentation]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    text(AgentConnectionPanelModel.intro, tokens.secondary)
                        .padding(.bottom, look.introGap + lineSpacing)

                    if rows.isEmpty {
                        divider
                        text("Verificando os agentes deste Mac…", tokens.secondary)
                    } else {
                        ForEach(rows, id: \.agent) { row in
                            divider
                            agentSection(row)
                        }
                    }
                }
                .padding(.horizontal, look.modal.margin)
                .padding(.top, look.introTop)
                .padding(.bottom, look.bottom)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .modifier(CardEndFade(color: tokens.listEnd, height: look.fade, radius: look.modal.radius, slack: look.bottom))
            .onChange(of: model.scroll) { _, request in
                if let target = request.target {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var divider: some View {
        PanelDivider(color: tokens.dialogBorder)
            .padding(.bottom, look.rowTop)
    }

    private func text(_ text: String, _ color: ColorValue) -> some View {
        Text(text)
            .font(look.textFont.swiftUI)
            .foregroundStyle(color.swiftUI)
            .lineSpacing(lineSpacing)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func shortText(_ text: String, _ color: ColorValue) -> some View {
        Text(text)
            .font(look.textFont.swiftUI)
            .foregroundStyle(color.swiftUI)
            .lineLimit(1)
    }

    private func agentSection(_ row: AgentRowPresentation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(row.name)
                    .font(look.nameFont.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                Spacer(minLength: P.statusGap)
                if let statusText = row.statusText {
                    shortText(statusText, color(for: row.statusTone))
                        .padding(.trailing, row.primaryAction != nil ? P.statusGap : 0)
                }
                if let action = row.primaryAction {
                    actionLink(action, focusStop: .action(row.agent))
                }
            }
            .frame(minHeight: look.name, alignment: .top)
            .overlay(alignment: .topLeading) {
                AgentIconView(agent: row.agent.agent, size: P.icon, theme: model.theme, fallbackColor: tokens.frameIcons)
                    // In the middle of the name.
                    .offset(x: -look.iconGap - P.icon, y: (Fonts.naturalLineHeight(of: look.nameFont) - P.icon) / 2)
            }

            if let noteText = row.noteText {
                noteBlock(row: row, noteText: noteText)
                    .padding(.bottom, look.noteGap + lineSpacing)
            }
            if let secondary = row.secondaryAction {
                actionLink(secondary, focusStop: .secondary(row.agent))
                    .frame(minHeight: look.action, alignment: .topLeading)
            }
            ForEach(row.capabilities, id: \.label) { capability in
                HStack(spacing: 0) {
                    shortText(capability.label, tokens.text)
                    Spacer(minLength: P.statusGap)
                    shortText(capability.value, tokens.secondary)
                }
                .frame(minHeight: look.row, alignment: .top)
            }
        }
        .padding(.leading, look.textX - look.modal.margin)
        .padding(.bottom, look.rowEnd)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.accessibilitySummary)
    }

    @ViewBuilder
    private func noteBlock(row: AgentRowPresentation, noteText: String) -> some View {
        let noteColor = color(for: row.noteTone)
        if let cliError = row.cliErrorSuffix {
            VStack(alignment: .leading, spacing: lineSpacing) {
                text(noteText, noteColor)
                Text(cliError)
                    .font(look.textFont.swiftUI)
                    .foregroundStyle(noteColor.swiftUI)
                    .lineSpacing(lineSpacing)
                    .lineLimit(P.errorLines)
                    .truncationMode(.tail)
            }
            .help(row.fullDetail ?? cliError)
            .accessibilityLabel(row.fullDetail ?? "\(noteText) \(cliError)")
        } else {
            text(noteText, noteColor)
                .help(row.fullDetail ?? "")
                .accessibilityLabel(row.fullDetail.map { "\(noteText) \($0)" } ?? noteText)
        }
    }

    private func actionLink(_ action: AgentRowPresentation.ActionDisplay, focusStop: AgentConnectionPanelModel.Focus) -> some View {
        Button {
            model.hideFocusRing()
            model.onAction(action.action)
        } label: {
            Text(action.title)
                .font(look.actionFont.swiftUI)
                .foregroundStyle(tokens.blue.swiftUI)
                .lineLimit(1)
        }
        .buttonStyle(.clickable)
        .focusOutline(
            model.showsFocusRing && model.focus == focusStop,
            radius: Metrics.AgentPanel.focusRadius,
            gap: Metrics.border,
            tokens: tokens
        )
        .accessibilityLabel(action.accessibilityLabel)
        .id(focusStop)
    }

    private func color(for tone: AgentNoteTone) -> ColorValue {
        switch tone {
        case .neutral: tokens.secondary
        case .success: tokens.success
        case .warning: tokens.warning
        case .failure: tokens.error
        }
    }
}

/// The end of a list that goes down to the round corners of its card, while there is more below than the empty end of it.
private struct CardEndFade: ViewModifier {
    let color: ColorValue
    let height, radius, slack: CGFloat
    @State private var hasMore = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { list in
                list.visibleRect.maxY < list.contentSize.height - slack
            } action: { _, hasMore in
                self.hasMore = hasMore
            }
            .overlay(alignment: .bottom) {
                if hasMore {
                    LinearGradient(colors: [color.swiftUI.opacity(0), color.swiftUI], startPoint: .top, endPoint: .bottom)
                        .frame(height: height)
                        .clipShape(.rect(bottomLeadingRadius: radius - Metrics.border, bottomTrailingRadius: radius - Metrics.border))
                        .padding([.horizontal, .bottom], Metrics.border)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
