import AppKit
import NexoCanvas
import NexoProtocol
import SwiftUI

/// What can be done with one project of a list. It is always about the one of the row where the menu opened, whatever happens
/// to the selection or to the list until the person chooses.
@MainActor
final class WorkspaceMenu: NSObject {
    let menu = NSMenu()
    private let id: UUID
    private let removeItem: NSMenuItem
    private weak var model: WorkspacePanelModel?
    /// Whether the list is still there.
    private let isShown: () -> Bool

    init(of workspace: Workspace, in model: WorkspacePanelModel, isShown: @escaping () -> Bool) {
        id = workspace.id
        self.model = model
        self.isShown = isShown
        let editItem = NSMenuItem(title: "Editar projeto…", action: #selector(edit), keyEquivalent: "")
        let revealItem = NSMenuItem(title: "Mostrar no Finder", action: #selector(reveal), keyEquivalent: "")
        removeItem = NSMenuItem(title: "Remover da lista", action: #selector(remove), keyEquivalent: "")
        super.init()
        menu.autoenablesItems = false
        for item in [editItem, revealItem, removeItem] { item.target = self }
        for item in [editItem, revealItem, .separator(), removeItem] { menu.addItem(item) }
        update()
    }

    /// Also while it is open: the service may stop, or something may open in the project.
    func update() {
        guard let model else { return }
        let reason = model.actions.whyStays(id)
        removeItem.isEnabled = reason == nil
        removeItem.toolTip = reason
        removeItem.setAccessibilityHelp(reason)
    }

    @objc private func edit() { choose { $0.edit } }
    @objc private func reveal() { choose { $0.reveal } }
    @objc private func remove() { choose { $0.remove } }

    private func choose(_ action: (WorkspacePanelModel.Actions) -> (UUID) -> Void) {
        if isShown(), let model { action(model.actions)(id) }
    }
}

/// The three dots at the end of a row. The menu starts below them.
final class WorkspaceMenuButton: Clickable {
    private(set) var workspace: Workspace
    private var isOpen = false
    private var tokens: Tokens

    init(_ workspace: Workspace, theme: Theme) {
        self.workspace = workspace
        tokens = .of(theme)
        super.init(label: WorkspacePanelModel.optionsTitle(of: workspace))
    }

    func show(_ workspace: Workspace, isOpen: Bool, theme: Theme) {
        self.workspace = workspace
        self.isOpen = isOpen
        tokens = .of(theme)
        setAccessibilityLabel(WorkspacePanelModel.optionsTitle(of: workspace))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let isUp = isOpen || isHovered, side = Metrics.RowMenu.icon
        if isUp {
            tokens.menuButtonBackground.ns.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        DeskIcon.dots.draw(
            in: CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side),
            color: (isUp ? tokens.text : tokens.secondary).ns
        )
    }
}

private struct WorkspaceMenuMark: NSViewRepresentable {
    let workspace: Workspace
    let isOpen: Bool
    let theme: Theme
    let action: () -> Void

    func makeNSView(context: Context) -> WorkspaceMenuButton { WorkspaceMenuButton(workspace, theme: theme) }

    func updateNSView(_ view: WorkspaceMenuButton, context: Context) {
        view.show(workspace, isOpen: isOpen, theme: theme)
        view.onClick = action
    }
}

/// Marks where the row of a project is, for the menu of the other button of the mouse.
final class WorkspaceRowArea: NSView {
    fileprivate(set) var id: UUID

    init(_ id: UUID) {
        self.id = id
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The click is for the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct WorkspaceRowMark: NSViewRepresentable {
    let id: UUID

    func makeNSView(context: Context) -> WorkspaceRowArea { WorkspaceRowArea(id) }
    func updateNSView(_ view: WorkspaceRowArea, context: Context) { view.id = id }
}

/// At the end of a row, where `withMenu` puts the button. The button is not part of the row, which is a button too.
struct WorkspaceMenuRoom: View {
    var body: some View {
        Spacer(minLength: 0).frame(width: Metrics.RowMenu.side + Metrics.RowMenu.gap)
    }
}

extension View {
    /// `trailing` is from the button to the end of the row.
    func withMenu(of workspace: Workspace, isSelected: Bool, trailing: CGFloat, model: WorkspacePanelModel) -> some View {
        accessibilityAction(named: WorkspacePanelModel.optionsTitle(of: workspace)) { model.onOpenMenu(workspace.id) }
            .background { WorkspaceRowMark(id: workspace.id).allowsHitTesting(false).accessibilityHidden(true) }
            .overlay(alignment: .trailing) {
                WorkspaceMenuMark(workspace: workspace, isOpen: model.menuID == workspace.id, theme: model.theme) {
                    model.onOpenMenu(workspace.id)
                }
                .frame(width: Metrics.RowMenu.side, height: Metrics.RowMenu.side)
                .focusOutline(
                    model.showsFocusRing && model.focus == .options && isSelected, radius: Metrics.RowMenu.side / 2,
                    tokens: Tokens.of(model.theme)
                )
                .padding(.trailing, trailing)
            }
    }
}
