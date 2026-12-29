import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

enum WelcomeMode: Equatable {
    case firstLaunch
    case recentOnly([Workspace])
}

@Observable
@MainActor
final class WelcomeModel {
    var mode: WelcomeMode { didSet { syncSelection() } }
    var theme: Theme
    let home: String
    let onOpenFolder: () -> Void
    let onSelectProject: (UUID) -> Void
    private(set) var selectedID: UUID?

    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: UUID?
    }
    private(set) var scroll = Scroll()
    @ObservationIgnored private(set) var rowsOutOfView: Set<UUID> = []
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }

    init(
        mode: WelcomeMode, theme: Theme, home: String,
        onOpenFolder: @escaping () -> Void, onSelectProject: @escaping (UUID) -> Void
    ) {
        self.mode = mode
        self.theme = theme
        self.home = home
        self.onOpenFolder = onOpenFolder
        self.onSelectProject = onSelectProject
    }

    static let openFolderTitle = "Abrir pasta…"

    var recentProjects: [Workspace] {
        if case .recentOnly(let projects) = mode { projects } else { [] }
    }

    func rowMoved(_ id: UUID, isInView: Bool) {
        if isInView { rowsOutOfView.remove(id) } else { rowsOutOfView.insert(id) }
    }

    private func isDuplicateName(_ workspace: Workspace) -> Bool {
        recentProjects.filter { $0.name == workspace.name }.count > 1
    }

    private func spokenName(of workspace: Workspace) -> String {
        let name = CleanName.clean(workspace.name)
        guard isDuplicateName(workspace) else { return name }
        let path = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: home))
        return "\(name), \(path)"
    }

    func moveSelection(delta: Int) {
        let items = recentProjects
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

    func toggleFocusSection() {
        let items = recentProjects
        guard !items.isEmpty else { return }
        if selectedID == nil {
            selectedID = items[0].id
            scroll(to: items[0].id)
            onAnnounce(spokenName(of: items[0]))
        } else {
            selectedID = nil
            onAnnounce(Self.openFolderTitle)
        }
    }

    func confirmSelection() {
        if let id = selectedID, recentProjects.contains(where: { $0.id == id }) {
            if rowsOutOfView.contains(id) { scroll(to: id) } else { onSelectProject(id) }
        } else {
            onOpenFolder()
        }
    }

    private func scroll(to id: UUID) {
        scroll.count += 1
        scroll.target = id
        rowsOutOfView.remove(id)
    }

    private func syncSelection() {
        if let id = selectedID, !recentProjects.contains(where: { $0.id == id }) { selectedID = nil }
    }
}

/// Centered card for `firstLaunch` or `recentOnly`, sitting on top of the canvas grid.
final class WelcomeHostView: NSView {
    let model: WelcomeModel
    private let hosting: NSHostingView<WelcomeCardView>

    init(model: WelcomeModel) {
        self.model = model
        hosting = NSHostingView(rootView: WelcomeCardView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { model.theme = theme }

    func frame(fitting area: CGRect) -> CGRect {
        typealias W = Metrics.Welcome
        let (target, aboveMiddle) = switch model.mode {
        case .firstLaunch: (W.firstLaunchSize, W.firstLaunchAboveMiddle)
        case .recentOnly: (W.recentSize, W.recentAboveMiddle)
        }
        let width = min(target.width, max(0, area.width - W.margin * 2))
        let height = min(target.height, max(0, area.height - W.margin * 2))
        return CGRect(
            x: ((area.width - width) / 2).rounded(),
            y: max(W.margin, ((area.height - height) / 2 - aboveMiddle).rounded()),
            width: width,
            height: height
        )
    }

    func place(in area: CGRect) {
        frame = frame(fitting: area)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private struct WelcomeCardView: View {
    private typealias W = Metrics.Welcome
    private typealias P = Metrics.WorkspacePanel
    @Bindable var model: WelcomeModel

    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        switch model.mode {
        case .firstLaunch:
            card(firstLaunchContent, radius: W.firstLaunchRadius, shadow: W.firstLaunchShadow)
        case .recentOnly(let projects):
            card(recentOnlyContent(projects), radius: W.recentRadius, shadow: W.recentShadow)
        }
    }

    private func card(_ content: some View, radius: CGFloat, shadow: CGFloat) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .cardChrome(radius: radius, background: tokens.toolbarBackground, border: tokens.frameBorder, shadow: shadow, tokens: tokens)
    }

    private var firstLaunchContent: some View {
        VStack(spacing: 0) {
            BrandMarkView(tokens: tokens)
                .padding(.top, W.firstLaunchTop)
            Text("Nexo")
                .font(Fonts.firstLaunchTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .frame(height: W.firstLaunchTitleHeight)
                .padding(.top, W.firstLaunchTitleTop)
            Text("Abra uma pasta para começar.")
                .font(Fonts.welcomeSubtitle.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .multilineTextAlignment(.center)
                .frame(height: W.firstLaunchSubtitleHeight)
                .padding(.top, W.firstLaunchSubtitleTop)
                .padding(.horizontal, W.margin)
            SwiftUIButton(title: WelcomeModel.openFolderTitle, style: .primary, tokens: tokens, width: W.firstLaunchButtonWidth) {
                model.onOpenFolder()
            }
            .padding(.top, W.firstLaunchButtonTop)
            Spacer(minLength: W.margin)
        }
    }

    private func recentOnlyContent(_ projects: [Workspace]) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                BrandMarkView(tokens: tokens)
                Text("Nexo")
                    .font(Fonts.welcomeTitle.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .frame(height: W.recentTitleHeight)
                    .padding(.top, W.recentTitleTop)
                Text("Abra outra pasta ou retome um projeto recente.")
                    .font(Fonts.welcomeSubtitle.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineSpacing(W.recentSubtitleLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, W.recentSubtitleTop)
                Spacer(minLength: W.margin)
                SwiftUIButton(title: WelcomeModel.openFolderTitle, style: .primary, tokens: tokens, width: W.recentButtonWidth) {
                    model.onOpenFolder()
                }
            }
            // The button is the widest, and the text wraps where it ends.
            .frame(width: W.recentButtonWidth, alignment: .leading)
            .padding(.leading, W.recentPadding)
            .padding(.trailing, W.recentLeftTrailing)
            .padding(.top, W.recentTop)
            .padding(.bottom, W.recentButtonBottom)

            PanelDivider(color: tokens.frameBorder, vertical: true)
                .padding(.top, W.recentPadding)
                .padding(.bottom, W.recentDividerBottom)

            VStack(alignment: .leading, spacing: 0) {
                Text("Projetos recentes")
                    .font(Fonts.recentHeader.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, W.recentHeaderTop)
                    .padding(.horizontal, P.rowLeading)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: W.recentRowSpacing) {
                            ForEach(projects) { workspace in
                                recentRow(workspace)
                                    .id(workspace.id)
                            }
                        }
                        .padding(.top, W.recentListTop)
                        .padding(.bottom, W.recentPadding)
                    }
                    // As in the workspace panel.
                    .scrollIndicators(.never)
                    .onChange(of: model.scroll) { _, scroll in
                        if let target = scroll.target { proxy.scrollTo(target) }
                    }
                }
            }
            .padding(.leading, W.recentRightLeading)
            .padding(.trailing, W.recentRightTrailing)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func recentRow(_ workspace: Workspace) -> some View {
        let isSelected = model.selectedID == workspace.id
        let name = CleanName.clean(workspace.name)
        let abbreviated = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: model.home))
        let path = truncateMiddle(abbreviated, to: Metrics.Welcome.pathLetters)
        return Button(action: { model.onSelectProject(workspace.id) }) {
            HStack(spacing: P.rowIconGap) {
                SwiftUIIcon(icon: .folder, size: P.rowIcon, color: isSelected ? tokens.blue : tokens.secondary)
                    .padding(.bottom, P.rowLift * 2)
                VStack(alignment: .leading, spacing: P.rowTextGap) {
                    Text(name)
                        .font(Fonts.rowTitle.swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(path)
                        .font(Fonts.rowSubtitle.swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.bottom, P.rowLift * 2)
                Spacer(minLength: P.dotGap)
                SwiftUIIcon(icon: .arrow, size: P.rowArrow, color: tokens.secondary)
            }
            .padding(.leading, P.rowLeading)
            .padding(.trailing, P.rowTrailing)
            .frame(maxWidth: .infinity, minHeight: P.rowHeight, maxHeight: P.rowHeight, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: P.rowRadius)
                        .fill(tokens.selectedRowBackground.swiftUI)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .accessibilityLabel("\(name), \(abbreviated)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onRowMoved { model.rowMoved(workspace.id, isInView: $0) }
    }
}

@Observable
@MainActor
final class OpeningModel {
    let projectName: String
    var theme: Theme
    let onCancel: () -> Void

    init(projectName: String, theme: Theme, onCancel: @escaping () -> Void) {
        self.projectName = CleanName.clean(projectName)
        self.theme = theme
        self.onCancel = onCancel
    }
}

/// Centered card shown while a slow folder is being inspected, after 300 ms.
final class OpeningHostView: NSView {
    let model: OpeningModel
    private let hosting: NSHostingView<OpeningCardView>

    init(model: OpeningModel) {
        self.model = model
        hosting = NSHostingView(rootView: OpeningCardView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { model.theme = theme }

    func place(in area: CGRect) {
        typealias O = Metrics.Opening
        let width = min(O.size.width, max(0, area.width - O.margin * 2))
        let height = min(O.size.height, max(0, area.height - O.margin * 2))
        frame = CGRect(
            x: ((area.width - width) / 2).rounded(),
            y: max(O.margin, ((area.height - height) / 2 - O.aboveMiddle).rounded()),
            width: width,
            height: height
        )
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private struct OpeningCardView: View {
    private typealias O = Metrics.Opening
    @Bindable var model: OpeningModel

    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: O.titleGap) {
                SwiftUIIcon(icon: .folder, size: O.icon, color: tokens.blue)
                Text(model.projectName)
                    .font(Fonts.openingTitle.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.bottom, O.titleLift * 2)
            }
            Text("Lendo o projeto…")
                .font(Fonts.secondaryText.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .padding(.top, O.statusTop)
            IndeterminateBar(tokens: tokens)
                .padding(.top, O.barTop)
            Spacer(minLength: O.margin)
            HStack {
                Spacer()
                SwiftUIButton(title: "Cancelar", style: .normal, tokens: tokens, width: O.cancelWidth) {
                    model.onCancel()
                }
            }
        }
        .padding(.leading, O.padding)
        .padding(.trailing, O.trailing)
        .padding(.vertical, O.verticalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(radius: O.radius, background: tokens.toolbarBackground, border: tokens.frameBorder, shadow: O.shadow, tokens: tokens)
    }
}
