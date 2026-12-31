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
    /// Of the size of the window.
    fileprivate(set) var look = Metrics.Welcome.Look.regular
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
        // As in the panel of the projects.
        scroll(to: ListMove.target(from: index.map { items[$0].id }, to: chosen.id, in: items.map(\.id)))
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
        if let selectedID { rowsOutOfView.remove(selectedID) }
    }

    private func syncSelection() {
        if let id = selectedID, !recentProjects.contains(where: { $0.id == id }) { selectedID = nil }
    }
}

/// What `firstLaunch` or `recentOnly` shows, right on the canvas.
final class WelcomeHostView: NSView {
    let model: WelcomeModel
    private let hosting: NSHostingView<WelcomeContentView>

    init(model: WelcomeModel) {
        self.model = model
        hosting = NSHostingView(rootView: WelcomeContentView(model: model))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { model.theme = theme }

    func frame(fitting area: CGRect) -> CGRect {
        typealias W = Metrics.Welcome
        let look = W.Look.of(area), size: CGSize, top: CGFloat
        switch model.mode {
        case .firstLaunch:
            size = CGSize(width: W.Look.firstWidth, height: look.height(textLines: 1))
            top = (area.height - size.height) / 2 - look.firstAboveMiddle
        case .recentOnly(let projects):
            // A longer list goes down, and what is beside it stays.
            let height = look.height(textLines: 2)
            size = CGSize(width: look.recentWidth, height: max(height, look.listHeight(rows: projects.count)))
            top = (area.height - height) / 2 - look.recentAboveMiddle
        }
        let y = max(W.margin, top.rounded()), width = min(size.width, max(0, area.width - W.margin * 2))
        return CGRect(
            x: ((area.width - width) / 2).rounded(), y: y, width: width, height: min(size.height, max(0, area.height - y - W.margin))
        )
    }

    func place(in area: CGRect) {
        let look = Metrics.Welcome.Look.of(area)
        if model.look != look { model.look = look }
        frame = frame(fitting: area)
        hosting.frame = bounds
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

private struct WelcomeContentView: View {
    @Bindable var model: WelcomeModel

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var look: Metrics.Welcome.Look { model.look }

    var body: some View {
        switch model.mode {
        case .firstLaunch:
            introduction("Abra uma pasta para começar.", lines: 1, alignment: .center)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .recentOnly(let projects):
            HStack(alignment: .top, spacing: look.gap) {
                introduction("Abra outra pasta ou retome um projeto recente.", lines: 2, alignment: .leading)
                    .frame(width: look.left, alignment: .leading)
                recentList(projects)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func introduction(_ text: String, lines: Int, alignment: HorizontalAlignment) -> some View {
        let font = Fonts.inter(look.textSize, weight: 400)
        return VStack(alignment: alignment, spacing: 0) {
            BrandMarkView(tokens: tokens, side: look.brand)
            Text("Nexo")
                .font(Fonts.inter(look.titleSize, weight: 600).swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .frame(height: look.titleLine)
                .padding(.top, look.titleTop)
            Text(text)
                .font(font.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .lineSpacing(Fonts.lineSpacing(for: font, pitch: look.textLine))
                .lineLimit(lines)
                .frame(width: lines > 1 ? look.textWidth : nil, height: look.textLine * CGFloat(lines), alignment: .leading)
                .padding(.top, look.textTop)
            CapsuleButton(title: WelcomeModel.openFolderTitle, kind: .primary, height: look.buttonHeight, tokens: tokens) {
                model.onOpenFolder()
            }
            .padding(.top, look.buttonTop)
        }
    }

    private func recentList(_ projects: [Workspace]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Projetos recentes")
                .font(Fonts.inter(look.headerSize, weight: 500).swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, look.row.padding)
                .frame(height: look.header, alignment: .topLeading)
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
                .fadedEnd(tokens.canvas, height: Metrics.ListRow.fade)
                .onChange(of: model.scroll) { _, scroll in
                    if let target = scroll.target { proxy.scrollTo(target) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func recentRow(_ workspace: Workspace) -> some View {
        let isSelected = model.selectedID == workspace.id
        let name = CleanName.clean(workspace.name)
        let abbreviated = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: model.home))
        return FolderRow(
            title: name, isSelected: isSelected, mark: WorkspaceMark(of: workspace.look), look: look.row, tokens: tokens
        ) {
            model.onSelectProject(workspace.id)
        } detail: {
            Text(truncateMiddle(abbreviated, to: Metrics.Welcome.pathLetters)).truncationMode(.middle)
        } ending: {
            EmptyView()
        }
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
