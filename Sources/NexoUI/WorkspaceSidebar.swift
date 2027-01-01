import AppKit
import NexoCanvas
import NexoProtocol
import SwiftUI

/// The projects beside the desk. It stays while the person works and goes from one to another, so it only has the keyboard
/// after they give it.
final class WorkspaceSidebarHostView: WorkspaceListHostView {
    /// A click on a row leaves the keyboard with whoever has it.
    private final class HostingView: NSHostingView<WorkspaceSidebarView> {
        override var acceptsFirstResponder: Bool { false }
    }

    override init(model: WorkspacePanelModel) {
        super.init(model: model)
        // Otherwise VoiceOver goes past it, straight to what is inside.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Projetos")
        host(HostingView(rootView: WorkspaceSidebarView(model: model, links: links)))
    }

    override var fieldInset: CGFloat { Metrics.WorkspaceSidebar.padding.width + Metrics.WorkspaceSidebar.fieldInset }

    static func frame(in area: CGRect) -> CGRect {
        typealias S = Metrics.WorkspaceSidebar
        return CGRect(x: S.x, y: S.y, width: S.width, height: max(0, area.height - S.y - S.bottom))
    }

    func place(in area: CGRect) { frame = Self.frame(in: area) }

    /// The next Tab starts again from the filter.
    override func resignFirstResponder() -> Bool {
        model.focus = model.firstFocus
        model.hideFocusRing()
        return super.resignFirstResponder()
    }
}

struct WorkspaceSidebarView: View {
    private typealias S = Metrics.WorkspaceSidebar
    @Bindable var model: WorkspacePanelModel
    let links: WorkspaceListLinks

    private static let listTop = "top"

    var body: some View {
        let tokens = Tokens.of(model.theme)
        VStack(alignment: .leading, spacing: 0) {
            if model.hasFilter {
                WorkspaceFilter(name: "Buscar", model: model, links: links)
                    .padding(.horizontal, S.fieldInset)
                    .padding(.bottom, S.fieldGap)
                list(tokens)
                PanelDivider(color: tokens.dialogBorder)
                    .padding(.horizontal, S.rowPadding)
                    .padding(.vertical, S.dividerGap)
            }
            WorkspaceSidebarRow(workspace: model.noProject, model: model, tokens: tokens, isFixed: true)
            if !model.hasFilter { Spacer(minLength: 0) }
            FooterRow(icon: .plus, title: WorkspacePanelModel.newWorkspaceTitle, tokens: tokens, action: model.onNewWorkspace)
                .focusOutline(
                    model.showsFocusRing && model.focus == .newWorkspace, radius: Metrics.Menu.row / 2, tokens: tokens
                )
                .padding(.top, S.footerGap)
        }
        .padding(.horizontal, S.padding.width)
        .padding(.vertical, S.padding.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .surface(.menu, radius: S.radius, theme: model.theme)
    }

    private func list(_ tokens: Tokens) -> some View {
        let results = model.results
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: S.rowGap) {
                    if results.isEmpty { NoWorkspaceFound(leading: S.rowPadding, model: model, links: links) }
                    ForEach(results) { workspace in
                        WorkspaceSidebarRow(workspace: workspace, model: model, tokens: tokens)
                            .id(WorkspacePanelModel.Selection.project(workspace.id))
                    }
                }
                // For what rises around the open one.
                .padding(.bottom, S.rowGap)
                .id(Self.listTop)
            }
            // A bar that always shows, as with a mouse, would take its width from the rows.
            .scrollIndicators(.never)
            .fadedEnd(tokens.listEnd, height: Metrics.ListRow.fade)
            .onChange(of: model.scroll) { _, scroll in
                if let target = scroll.target {
                    proxy.scrollTo(target)
                } else {
                    proxy.scrollTo(Self.listTop, anchor: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WorkspaceSidebarRow: View {
    private typealias S = Metrics.WorkspaceSidebar
    let workspace: Workspace
    let model: WorkspacePanelModel
    let tokens: Tokens
    /// The one of the canvas without a project, which never leaves its place and has no menu.
    var isFixed = false
    @State private var isHovered = false

    private var isOpen: Bool { model.activeID == workspace.id }
    /// By the keyboard, which may be somewhere else.
    private var isSelected: Bool {
        model.selectedID == workspace.id && (model.isFilterFocused || model.focus != .filter && model.hasFilter || model.showsFocusRing)
    }

    var body: some View {
        if isFixed {
            row.accessibilityLabel(model.spokenNoProject)
        } else {
            let title = model.displayName(of: workspace), subtitle = model.subtitle(of: workspace)
            row
                .accessibilityLabel(
                    model.hasRunning(workspace.id) ? "\(title), \(subtitle), programa rodando" : "\(title), \(subtitle)"
                )
                .withMenu(of: workspace, isSelected: isSelected, trailing: S.rowPadding, model: model)
                .onRowMoved { model.rowMoved(.project(workspace.id), isInView: $0) }
        }
    }

    private var row: some View {
        Button { model.onSelect(workspace.id) } label: {
            HStack(spacing: S.iconGap) {
                if isFixed {
                    DeskIconFace(icon: .desk, size: S.icon, color: tokens.blue)
                } else {
                    WorkspaceMarkView(
                        mark: WorkspaceMark(symbol: workspace.symbol, accent: workspace.accentColor), size: S.icon,
                        color: tokens.blue, theme: tokens.theme
                    )
                }
                texts(model.displayName(of: workspace))
                if model.hasRunning(workspace.id) { RunningDot(tokens: tokens) }
                if !isFixed { WorkspaceMenuRoom() }
            }
            .padding(.horizontal, S.rowPadding)
            .frame(height: S.row)
            .background { background }
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    private func texts(_ title: String) -> some View {
        let parts = model.subtitleParts(of: workspace)
        return VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(Fonts.sidebarTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .truncationMode(.tail)
            HStack(spacing: 0) {
                if let descriptor = parts.descriptor { Text(descriptor).truncationMode(.middle) }
                if let count = parts.count {
                    Text(parts.descriptor == nil ? count : WorkspacePanelModel.subtitleSeparator + count).fixedSize()
                }
            }
            .font(Fonts.sidebarDetail.swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var background: some View {
        if isOpen { Rectangle().hidden().surface(.raised, radius: S.rowRadius, theme: tokens.theme) }
        if isSelected, !isOpen {
            RoundedRectangle(cornerRadius: S.rowRadius).fill(tokens.selectedRowBackground.swiftUI)
        } else if !isOpen, isHovered, let color = Surface.pointer(.hovered, tokens.theme) {
            RoundedRectangle(cornerRadius: S.rowRadius).fill(color.swiftUI)
        }
        // The open one is already up, and the keyboard needs something that is only its own.
        if isSelected, isOpen, model.showsFocusRing, model.focus == .list {
            RoundedRectangle(cornerRadius: S.rowRadius).strokeBorder(tokens.accent.swiftUI, lineWidth: Metrics.focus)
        }
    }
}
