import AppKit
import NexoProtocol
import Observation
import SwiftUI

extension AgentCLIKind {
    var icon: Icon {
        switch self {
        case .claudeCode: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

/// Shared state between `AgentConnectionController` and the SwiftUI "Conexão entre agentes" lateral panel.
@Observable
@MainActor
final class AgentConnectionPanelModel {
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
    var paths: AgentChannelPaths
    var entries: [AgentEntryState] { didSet { syncFocus() } }
    var isDiscovering: Bool
    var focus: Focus = .close
    /// Blue focus ring appears on keyboard navigation (Tab / Shift+Tab) and hides on pointer clicks.
    var showsFocusRing = false
    /// True while scrolled list content continues below the visible viewport (`Fim da lista`).
    var showsBottomFade = false
    private(set) var scroll = ScrollRequest()

    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    let onAction: (AgentRowAction, AgentCLIKind) -> Void
    let onClose: () -> Void

    init(
        theme: Theme,
        paths: AgentChannelPaths,
        entries: [AgentEntryState],
        isDiscovering: Bool = false,
        onAction: @escaping (AgentRowAction, AgentCLIKind) -> Void,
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
            onAction(action, agent)
        case .secondary(let agent):
            guard let row = presentations.first(where: { $0.agent == agent }),
                  let action = row.secondaryAction?.action else { return }
            onAction(action, agent)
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
final class AgentConnectionPanelHostView: NSView {
    let model: AgentConnectionPanelModel
    private let hosting: NSHostingView<AgentConnectionPanelView>

    init(model: AgentConnectionPanelModel) {
        self.model = model
        hosting = NSHostingView(rootView: AgentConnectionPanelView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        model.theme = theme
    }

    /// Right-aligned lateral card: `(670, 70, 430, 636)` at `1120 × 780` and `(190, 62, 430, 352)` at `640 × 480`.
    func frame(fitting area: CGRect, endingBefore end: CGFloat? = nil) -> CGRect {
        typealias P = Metrics.AgentPanel
        typealias Z = Metrics.ZoomControls
        let isCompact = area.height < P.narrowWindowHeight
        let top = isCompact ? P.narrowTop : P.regularTop
        let bottomGap = isCompact ? P.narrowBottomGap : P.regularBottomGap
        let defaultBottom = area.height - Z.margin - Z.size.height - bottomGap
        let bottom = min(defaultBottom, end ?? area.height)
        let width = min(P.width, max(0, area.width - P.rightMargin * 2))
        let height = min(P.maxHeight, max(0, bottom - top))
        return CGRect(x: area.width - P.rightMargin - width, y: top, width: width, height: height)
    }

    func place(in area: CGRect, endingBefore end: CGFloat) {
        frame = frame(fitting: area, endingBefore: end)
        hosting.frame = bounds
    }

    /// Scrolls the panel's list vertically in response to Up/Down/PageUp/PageDown keys.
    func scrollList(by delta: CGFloat) {
        guard let scrollView = findScrollView(in: self) else { return }
        let contentView = scrollView.contentView
        var origin = contentView.bounds.origin
        origin.y += delta
        let constrained = contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(contentView)
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

private struct AgentConnectionPanelView: View {
    private typealias P = Metrics.AgentPanel
    @Bindable var model: AgentConnectionPanelModel
    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            bodyContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(
            radius: P.radius,
            background: tokens.dialogBackground,
            border: tokens.dialogBorder,
            shadow: P.shadow,
            tokens: tokens
        )
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("Conexão entre agentes")
                .font(Fonts.agentPanelTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: model.onClose) {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.frameIcons)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(
                model.showsFocusRing && model.focus == .close,
                radius: Metrics.TerminalFrame.highlightRadius,
                tokens: tokens
            )
            .accessibilityLabel("Fechar")
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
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
        VStack(alignment: .leading, spacing: P.emptyTitleToBody) {
            Text("Nenhum agente foi encontrado neste Mac.")
                .font(Fonts.alertText.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .fixedSize(horizontal: false, vertical: true)
            Text("Instale o Claude Code, o Codex ou o Antigravity. Depois, abra este painel de novo.")
                .font(Fonts.secondaryText.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .lineSpacing(Fonts.lineSpacing(for: Fonts.secondaryText, pitch: P.emptyBodyLineHeight))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, P.contentLeading)
        .padding(.trailing, P.contentTrailing)
        .padding(.top, P.contentTop)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func listSection(_ rows: [AgentRowPresentation]) -> some View {
        let introSpacing = Fonts.lineSpacing(for: Fonts.agentPanelBody, pitch: P.introLineHeight)
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("O Nexo instala um auxiliar nos agentes que precisam dele, se você quiser, para todos os projetos deste Mac. Login e credenciais não são tocados.")
                            .font(Fonts.agentPanelBody.swiftUI)
                            .foregroundStyle(tokens.secondary.swiftUI)
                            .lineSpacing(introSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, P.introToDivider + introSpacing)

                        if rows.isEmpty {
                            PanelDivider(color: tokens.frameBorder)
                                .padding(.bottom, P.dividerToRow)
                            Text("Verificando os agentes deste Mac…")
                                .font(Fonts.agentPanelBody.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                        } else {
                            ForEach(rows, id: \.agent) { row in
                                PanelDivider(color: tokens.frameBorder)
                                    .padding(.bottom, P.dividerToRow)
                                agentSection(row)
                            }
                        }
                    }
                    .padding(.leading, P.contentLeading)
                    .padding(.trailing, P.contentTrailing)
                    .padding(.top, P.contentTop)
                    .padding(.bottom, P.dividerToRow)
                }
                .scrollIndicators(.never)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.visibleRect.height < geometry.contentSize.height - Metrics.border
                } action: { _, hasMore in
                    model.showsBottomFade = hasMore
                }
                .onChange(of: model.scroll) { _, request in
                    if let target = request.target {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }

                if model.showsBottomFade {
                    bottomFade
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var bottomFade: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [tokens.dialogBackground.swiftUI.opacity(0), tokens.dialogBackground.swiftUI],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: P.fadeHeight)
            Rectangle()
                .fill(tokens.dialogBackground.swiftUI)
                .frame(height: P.fadeCapHeight)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func agentSection(_ row: AgentRowPresentation) -> some View {
        let iconColor = row.agent == .claudeCode ? tokens.claude : tokens.blue
        let noteSpacing = Fonts.lineSpacing(for: Fonts.agentPanelBody, pitch: P.noteLineHeight)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                SwiftUIIcon(icon: row.agent.icon, size: P.iconSize, color: iconColor)
                    .padding(.trailing, P.iconToText)
                Text(row.name)
                    .font(Fonts.frameTitle.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                Spacer(minLength: P.statusToAction)
                if let statusText = row.statusText {
                    Text(statusText)
                        .font(Fonts.agentPanelBody.swiftUI)
                        .foregroundStyle(color(for: row.statusTone).swiftUI)
                        .lineLimit(1)
                        .padding(.trailing, row.primaryAction != nil ? P.statusToAction : 0)
                }
                if let action = row.primaryAction {
                    actionLink(action, focusStop: .action(row.agent))
                }
            }
            .frame(minHeight: P.rowHeaderHeight, alignment: .top)

            VStack(alignment: .leading, spacing: 0) {
                if let noteText = row.noteText {
                    noteBlock(row: row, noteText: noteText, spacing: noteSpacing)
                        .padding(.bottom, P.noteBottom + noteSpacing)
                }
                if let secondary = row.secondaryAction {
                    actionLink(secondary, focusStop: .secondary(row.agent))
                        .frame(minHeight: P.secondaryActionHeight, alignment: .topLeading)
                }
                ForEach(row.capabilities, id: \.label) { capability in
                    HStack(spacing: 0) {
                        Text(capability.label)
                            .font(Fonts.agentPanelBody.swiftUI)
                            .foregroundStyle(tokens.text.swiftUI)
                            .lineLimit(1)
                        Spacer(minLength: P.statusToAction)
                        Text(capability.value)
                            .font(Fonts.agentPanelBody.swiftUI)
                            .foregroundStyle(tokens.secondary.swiftUI)
                            .lineLimit(1)
                    }
                    .frame(minHeight: P.capabilityHeight, alignment: .top)
                }
            }
            .padding(.leading, P.textIndent)
            .padding(.bottom, P.rowBottom)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.accessibilitySummary)
    }

    @ViewBuilder
    private func noteBlock(row: AgentRowPresentation, noteText: String, spacing: CGFloat) -> some View {
        let noteColor = color(for: row.noteTone).swiftUI
        if let cliError = row.cliErrorSuffix {
            VStack(alignment: .leading, spacing: spacing) {
                Text(noteText)
                    .font(Fonts.agentPanelBody.swiftUI)
                    .foregroundStyle(noteColor)
                    .lineSpacing(spacing)
                    .fixedSize(horizontal: false, vertical: true)
                Text(cliError)
                    .font(Fonts.agentPanelBody.swiftUI)
                    .foregroundStyle(noteColor)
                    .lineSpacing(spacing)
                    .lineLimit(P.cliErrorMaxLines)
                    .truncationMode(.tail)
            }
            .help(row.fullDetail ?? cliError)
            .accessibilityLabel(row.fullDetail ?? "\(noteText) \(cliError)")
        } else {
            Text(noteText)
                .font(Fonts.agentPanelBody.swiftUI)
                .foregroundStyle(noteColor)
                .lineSpacing(spacing)
                .fixedSize(horizontal: false, vertical: true)
                .help(row.fullDetail ?? "")
                .accessibilityLabel(row.fullDetail.map { "\(noteText) \($0)" } ?? noteText)
        }
    }

    private func actionLink(_ action: AgentRowPresentation.ActionDisplay, focusStop: AgentConnectionPanelModel.Focus) -> some View {
        Button {
            model.hideFocusRing()
            model.onAction(action.action, focusAgent(of: focusStop))
        } label: {
            Text(action.title)
                .font(Fonts.agentPanelAction.swiftUI)
                .foregroundStyle(tokens.blue.swiftUI)
                .lineLimit(1)
        }
        .buttonStyle(.clickable)
        .focusOutline(
            model.showsFocusRing && model.focus == focusStop,
            radius: P.focusRadius,
            gap: Metrics.border,
            tokens: tokens
        )
        .accessibilityLabel(action.accessibilityLabel)
        .id(focusStop)
    }

    private func focusAgent(of stop: AgentConnectionPanelModel.Focus) -> AgentCLIKind {
        switch stop {
        case .action(let agent), .secondary(let agent): agent
        case .close: .claudeCode
        }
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
