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
    enum Focus: Hashable { case list, close, start, open }

    var mode: WelcomeMode { didSet { syncSelection() } }
    var theme: Theme
    /// Of the size of the window.
    fileprivate(set) var look = Metrics.WelcomeCard.regular
    let home: String
    let onOpenFolder: () -> Void
    let onSelectProject: (UUID) -> Void
    /// The person goes on with the canvas as it is. Whether they said so with the keyboard, which then has to go somewhere.
    let onDismiss: (_ withKeyboard: Bool) -> Void
    private(set) var selectedID: UUID?
    private(set) var focus: Focus
    /// What the keys do is of the card, and not of what is around it.
    fileprivate(set) var hasKeyboard = false
    /// What is wrong with the folder of each project, as it is now.
    var folderBadges: [UUID: FolderBadge] = [:]

    struct Scroll: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: UUID?
    }
    private(set) var scroll = Scroll()
    @ObservationIgnored private(set) var rowsOutOfView: Set<UUID> = []
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }

    init(
        mode: WelcomeMode, theme: Theme, home: String,
        onOpenFolder: @escaping () -> Void, onSelectProject: @escaping (UUID) -> Void, onDismiss: @escaping (Bool) -> Void = { _ in }
    ) {
        self.mode = mode
        self.theme = theme
        self.home = home
        self.onOpenFolder = onOpenFolder
        self.onSelectProject = onSelectProject
        self.onDismiss = onDismiss
        focus = .open
        if let first = recentProjects.first {
            focus = .list
            selectedID = first.id
        }
    }

    static let openFolderTitle = "Abrir pasta…"
    static let startTitle = "Começar sem pasta"
    static let tips: [(icon: DeskIcon, text: String)] = [
        (.terminal, "Aperte +, escolha e desenhe a área no canvas."),
        (.map, "Role para andar pelo canvas e faça pinça para dar zoom."),
        (.fullFolder, "Abra uma pasta quando quiser usar Git e worktrees."),
    ]

    var isFirst: Bool { mode == .firstLaunch }
    var title: String { isFirst ? "Bem-vindo ao Nexo" : "Retomar um projeto" }
    var text: String {
        isFirst ? "Use o canvas agora ou abra a pasta de um projeto."
            : "Abra um projeto recente, escolha outra pasta ou comece sem pasta."
    }
    /// What VoiceOver calls the card, and its X.
    var spokenTitle: String { isFirst ? "Boas-vindas ao Nexo" : title }
    var closeTitle: String { isFirst ? "Dispensar boas-vindas" : "Dispensar" }

    var recentProjects: [Workspace] {
        if case .recentOnly(let projects) = mode { projects } else { [] }
    }

    func rowMoved(_ id: UUID, isInView: Bool) {
        if isInView { rowsOutOfView.remove(id) } else { rowsOutOfView.insert(id) }
    }

    private func isDuplicateName(_ workspace: Workspace) -> Bool {
        recentProjects.filter { $0.name == workspace.name }.count > 1
    }

    func path(of workspace: Workspace) -> String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: home))
    }

    private func spokenName(of workspace: Workspace) -> String {
        let name = CleanName.clean(workspace.name), badge = folderBadges[workspace.id]?.text
        return ([name, badge] + [isDuplicateName(workspace) ? path(of: workspace) : nil]).compactMap(\.self).joined(separator: ", ")
    }

    // MARK: Keyboard

    private var stops: [Focus] { (recentProjects.isEmpty ? [] : [.list]) + [.close, .start, .open] }

    /// Returns false at the end of the card, where the keyboard goes on to what is around it.
    func moveFocus(step: Int) -> Bool {
        let next = (stops.firstIndex(of: focus) ?? 0) + step
        guard stops.indices.contains(next) else { return false }
        go(to: stops[next])
        return true
    }

    /// From what is around the card, forward to its start or back to its end.
    func enter(step: Int) {
        if let stop = step > 0 ? stops.first : stops.last { go(to: stop) }
    }

    private func go(to stop: Focus) {
        focus = stop
        switch stop {
        case .list:
            if selectedID == nil { selectedID = recentProjects.first?.id }
            guard let selected = recentProjects.first(where: { $0.id == selectedID }) else { return }
            scroll(to: selected.id)
            onAnnounce(spokenName(of: selected))
        case .close: onAnnounce(SwiftUIButton.spokenName(closeTitle))
        case .start: onAnnounce(SwiftUIButton.spokenName(Self.startTitle))
        case .open: onAnnounce(SwiftUIButton.spokenName(Self.openFolderTitle))
        }
    }

    func moveSelection(delta: Int) {
        let items = recentProjects
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == selectedID }
        let chosen = items[index.map { min(max($0 + delta, 0), items.count - 1) } ?? 0]
        let isAnother = chosen.id != selectedID || focus != .list
        focus = .list
        selectedID = chosen.id
        // As in the panel of the projects.
        scroll(to: ListMove.target(from: index.map { items[$0].id }, to: chosen.id, in: items.map(\.id)))
        if isAnother { onAnnounce(spokenName(of: chosen)) }
    }

    func confirmSelection() {
        switch focus {
        case .list:
            guard let id = selectedID, recentProjects.contains(where: { $0.id == id }) else { return }
            if rowsOutOfView.contains(id) { scroll(to: id) } else { onSelectProject(id) }
        case .close, .start: onDismiss(true)
        case .open: onOpenFolder()
        }
    }

    private func scroll(to id: UUID) {
        scroll.count += 1
        scroll.target = id
        if let selectedID { rowsOutOfView.remove(selectedID) }
    }

    private func syncSelection() {
        let projects = recentProjects
        if !stops.contains(focus) { focus = .open }
        guard !projects.contains(where: { $0.id == selectedID }) else { return }
        selectedID = projects.first?.id
    }
}

/// Where to begin, over a canvas that already works. What is around it goes on answering to the person.
final class WelcomeHostView: NSView {
    let model: WelcomeModel
    /// Whether it gets the keyboard back when what was over it leaves.
    var wantsKeyboard = true
    private let hosting: NSHostingView<WelcomeContentView>

    init(model: WelcomeModel) {
        self.model = model
        hosting = NSHostingView(rootView: WelcomeContentView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(model.spokenTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { model.theme = theme }

    /// In the middle of `desk`, which is what shows of it, or of a narrow window. `end` is where something else starts.
    static func frame(of mode: WelcomeMode, in window: CGRect, desk: CGRect, end: CGFloat) -> CGRect {
        let look = Metrics.WelcomeCard.of(window.size), margin = Metrics.Welcome.margin
        let area = CanvasMetrics.isNarrow(window.width) ? window : desk
        let height: CGFloat, rise: CGFloat
        switch mode {
        case .firstLaunch: (height, rise) = (look.firstHeight, look.firstRise)
        case .recentOnly(let projects): (height, rise) = (look.recentHeight(rows: projects.count), 0)
        }
        let width = min(look.width, max(0, area.width - margin * 2))
        let middle = (area.midY - height / 2).rounded() - rise
        // A notice moves it up, and only what does not fit even then is out of reach.
        let y = max(margin, min(middle, end - margin - height))
        return CGRect(x: (area.midX - width / 2).rounded(), y: y, width: width, height: height)
    }

    func place(in window: CGRect, desk: CGRect, end: CGFloat) {
        let look = Metrics.WelcomeCard.of(window.size)
        if model.look != look { model.look = look }
        frame = Self.frame(of: model.mode, in: window, desk: desk, end: end)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        model.hasKeyboard = true
        wantsKeyboard = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        model.hasKeyboard = false
        return super.resignFirstResponder()
    }
}

private struct WelcomeContentView: View {
    private typealias W = Metrics.WelcomeCard
    @Bindable var model: WelcomeModel

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var look: Metrics.WelcomeCard { model.look }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.mode {
            case .firstLaunch:
                top(title: look.firstTitle, brand: look.firstBrand, lines: 1)
                tips.padding(.top, look.tipsTop)
                buttons.padding(.top, look.firstButtonTop)
            case .recentOnly(let projects):
                top(title: look.recentTitle, brand: look.recentBrand, lines: 2)
                Text("Projetos recentes")
                    .font(Fonts.strongCaption.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .accessibilityAddTraits(.isHeader)
                    .frame(height: look.header)
                    .padding(.top, look.headerTop)
                    .padding(.bottom, look.headerBottom)
                    .padding(.leading, look.headerLeading)
                recentList(projects)
                buttons.padding(.top, look.recentButtonTop)
            }
        }
        .padding(.horizontal, look.margin.width)
        .padding(.vertical, look.margin.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface(.menu, radius: look.radius, theme: model.theme)
    }

    private func hasRing(_ focus: WelcomeModel.Focus) -> Bool { model.hasKeyboard && model.focus == focus }

    private func top(title: CGFloat, brand: CGFloat, lines: Int) -> some View {
        let font = Fonts.inter(look.text, weight: 400)
        return HStack(alignment: .top, spacing: 0) {
            BrandMarkView(tokens: tokens, side: brand)
                .padding(.trailing, look.brandGap)
            VStack(alignment: .leading, spacing: W.textTop) {
                Text(model.title)
                    .font(Fonts.inter(title, weight: 600).swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                    .frame(height: title * W.titleLine)
                    .accessibilityAddTraits(.isHeader)
                Text(model.text)
                    .font(font.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .lineSpacing(Fonts.lineSpacing(for: font, pitch: look.text * W.textLine))
                    .lineLimit(lines)
                    .frame(height: look.text * W.textLine * CGFloat(lines), alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            closeButton
        }
        .frame(height: look.top(title: title, brand: brand, lines: CGFloat(lines)), alignment: .top)
    }

    private var closeButton: some View {
        Button { model.onDismiss(false) } label: {
            SwiftUIIcon(icon: .close, size: W.closeIcon, color: tokens.secondary)
                .frame(width: W.close, height: W.close)
        }
        .buttonStyle(SurfaceButtonStyle(kind: nil, theme: model.theme))
        .focusOutline(hasRing(.close), radius: W.close / 2, tokens: tokens)
        .accessibilityLabel(model.closeTitle)
        .padding(.top, -W.closeRise)
        .padding(.trailing, -W.closeOut)
    }

    private var tips: some View {
        VStack(spacing: 0) {
            ForEach(WelcomeModel.tips.indices, id: \.self) { index in
                if index > 0 { PanelDivider(color: tokens.dialogBorder) }
                HStack(spacing: look.tipGap) {
                    DeskIconFace(icon: WelcomeModel.tips[index].icon, size: look.tipIcon, color: tokens.blue)
                        .frame(width: look.tipDisc, height: look.tipDisc)
                        .surface(.disc, theme: model.theme)
                    Text(WelcomeModel.tips[index].text)
                        .font(Fonts.inter(look.text, weight: 400).swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, look.tipPadding)
                .frame(height: look.tip)
            }
        }
        .padding(Metrics.border)
        .surface(.frame, radius: look.tipsRadius, theme: model.theme)
    }

    private var buttons: some View {
        HStack(spacing: W.buttonGap) {
            Spacer(minLength: 0)
            button(WelcomeModel.startTitle, .subtle, .start) { model.onDismiss(false) }
            button(WelcomeModel.openFolderTitle, .primary, .open, action: model.onOpenFolder)
        }
    }

    private func button(
        _ title: String, _ kind: Surface.Kind, _ focus: WelcomeModel.Focus, action: @escaping () -> Void
    ) -> some View {
        CapsuleButton(title: title, kind: kind, height: look.buttonHeight, padding: look.buttonPadding, tokens: tokens, action: action)
            .focusOutline(hasRing(focus), radius: look.buttonHeight / 2, gap: Metrics.Button.ringGap, tokens: tokens)
    }

    private func recentList(_ projects: [Workspace]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(projects) { workspace in
                        recentRow(workspace)
                            .id(workspace.id)
                    }
                }
            }
            // As in the workspace panel.
            .scrollIndicators(.never)
            .fadedEnd(tokens.listEnd, height: Metrics.ListRow.fade)
            .onChange(of: model.scroll) { _, scroll in
                if let target = scroll.target { proxy.scrollTo(target) }
            }
        }
        .padding(W.listPadding)
        .frame(height: look.listHeight(rows: projects.count))
        .surface(.field, radius: look.list.radius, theme: model.theme)
    }

    private func recentRow(_ workspace: Workspace) -> some View {
        let isSelected = model.selectedID == workspace.id, badge = model.folderBadges[workspace.id]
        let name = CleanName.clean(workspace.name), path = model.path(of: workspace)
        let detail = [badge?.text, path].compactMap(\.self)
        return FolderRow(
            title: name, isSelected: isSelected, mark: WorkspaceMark(of: workspace.look), warns: badge != nil, look: look.list,
            tokens: tokens
        ) {
            model.onSelectProject(workspace.id)
        } detail: {
            HStack(spacing: 0) {
                if let badge { Text(badge.text + WorkspacePanelModel.subtitleSeparator).fixedSize() }
                Text(truncateMiddle(path, to: Metrics.Welcome.pathLetters)).truncationMode(.middle)
            }
        } ending: {
            EmptyView()
        }
        .accessibilityLabel(([name] + detail).joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onRowMoved { model.rowMoved(workspace.id, isInView: $0) }
    }
}

@Observable
@MainActor
final class OpeningModel {
    let projectName: String
    var theme: Theme
    /// Of the size of the window.
    fileprivate(set) var measures = Metrics.Modal.regular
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
        let measures = Metrics.Modal.of(windowHeight: area.height)
        if model.measures != measures { model.measures = measures }
        let size = CGSize(
            width: min(measures.scaled(Metrics.Modal.questionWidth), max(0, area.width - measures.windowMargin * 2)),
            height: Self.height(measures).rounded(.up)
        )
        frame = CGRect(
            origin: CGPoint(x: ((area.width - size.width) / 2).rounded(), y: ((area.height - size.height) / 2).rounded()), size: size
        )
        hosting.frame = bounds
    }

    /// As tall as what is in it.
    private static func height(_ measures: Metrics.Modal) -> CGFloat {
        measures.header + measures.textLine + Metrics.Opening.barTop + Metrics.Progress.height + measures.bodyGap
            + measures.buttonHeight + measures.margin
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
        let measures = model.measures
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: O.titleGap) {
                FolderIcon(size: O.icon, color: tokens.blue)
                Text(model.projectName)
                    .font(measures.titleFont.swiftUI)
                    .foregroundStyle(tokens.text.swiftUI)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(height: measures.titleHeight)
            Text("Lendo o projeto…")
                .font(measures.textFont.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .frame(height: measures.textLine)
                .padding(.top, Metrics.Modal.titleGap)
            IndeterminateBar(tokens: tokens, maxWidth: .infinity, height: Metrics.Progress.height)
                .padding(.top, O.barTop)
            CapsuleButton(
                title: "Cancelar", height: measures.buttonHeight, width: measures.scaled(O.cancelWidth), tokens: tokens
            ) {
                model.onCancel()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, measures.bodyGap)
        }
        .padding(measures.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface(.menu, radius: measures.radius, theme: model.theme)
    }
}
