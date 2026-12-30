import AppKit
import NexoProtocol
import SwiftUI

/// What can be done with one worktree. It is always about the one of the row where the menu opened, whatever happens to the
/// selection or to the list until the person chooses.
@MainActor
final class WorktreeMenu: NSObject {
    let menu = NSMenu()
    let worktree: Worktree
    /// The branch that the item says. `nil` when there was nothing to compare with.
    let target: String?
    private let compareItem: NSMenuItem
    private let removeItem: NSMenuItem
    private weak var model: WorktreePanelModel?
    /// Whether the panel is still there.
    private let isShown: () -> Bool

    init(of worktree: Worktree, in model: WorktreePanelModel, isShown: @escaping () -> Bool) {
        self.worktree = worktree
        self.model = model
        self.isShown = isShown
        target = model.canCompare(worktree) ? model.compareTarget(worktree) : nil
        let title = WorktreePresentation.title(of: worktree)
        let main = model.worktrees.first(where: \.isMain).map(WorktreePresentation.title)
        let compared = (target.map(WorktreePresentation.cleanBranch) ?? main).map { "Comparar com \($0)" }
        compareItem = NSMenuItem(title: "Comparar", action: #selector(compareWorktree), keyEquivalent: "")
        removeItem = NSMenuItem(title: "Remover worktree…", action: #selector(removeWorktree), keyEquivalent: "")
        super.init()
        menu.autoenablesItems = false
        let name = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        name.isEnabled = false
        Self.show(title, in: name)
        if let compared { Self.show(compared, in: compareItem, before: "Comparar com ".count) }
        for item in [compareItem, removeItem] { item.target = self }
        for item in [name, .separator(), compareItem, removeItem] { menu.addItem(item) }
        update()
    }

    /// Cut in the middle after the first letters, which always stay. VoiceOver gets all of it.
    private static func show(_ text: String, in item: NSMenuItem, before start: Int = 0) {
        let name = truncateMiddle(String(text.dropFirst(start)), to: Metrics.WorktreePanel.menuLetters)
        item.title = String(text.prefix(start)) + name
        if item.title != text { item.setAccessibilityLabel(text) }
    }

    /// Also while it is open.
    func update() {
        compareItem.isEnabled = target != nil && model?.canCompare(worktree) == true
        removeItem.isEnabled = model?.canRemove(worktree) == true
    }

    @objc private func compareWorktree() {
        if isShown(), let target { model?.compare(worktree, with: target) }
    }

    @objc private func removeWorktree() {
        if isShown() { model?.remove(worktree) }
    }
}

/// The three dots at the end of a row. The menu starts below them.
final class WorktreeMenuButton: Clickable {
    private(set) var worktree: Worktree
    private(set) var isOpen = false
    private var tokens: Tokens

    init(_ worktree: Worktree, theme: Theme) {
        self.worktree = worktree
        tokens = .of(theme)
        super.init(label: WorktreePresentation.actionsTitle(of: worktree))
    }

    func show(_ worktree: Worktree, isOpen: Bool, theme: Theme) {
        self.worktree = worktree
        self.isOpen = isOpen
        tokens = .of(theme)
        setAccessibilityLabel(WorktreePresentation.actionsTitle(of: worktree))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias P = Metrics.WorktreePanel
        if isOpen || isHovered {
            tokens.menuButtonBackground.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: P.menuButtonRadius, yRadius: P.menuButtonRadius).fill()
        }
        (isOpen || isHovered ? tokens.text : tokens.secondary).ns.setFill()
        for step in -1...1 {
            let x = bounds.midX + CGFloat(step) * P.menuDotPitch - P.menuDot / 2
            NSBezierPath(ovalIn: CGRect(x: x, y: bounds.midY - P.menuDot / 2, width: P.menuDot, height: P.menuDot)).fill()
        }
    }
}

struct WorktreeMenuMark: NSViewRepresentable {
    let worktree: Worktree
    let isOpen: Bool
    let theme: Theme
    let action: () -> Void

    func makeNSView(context: Context) -> WorktreeMenuButton { WorktreeMenuButton(worktree, theme: theme) }

    func updateNSView(_ view: WorktreeMenuButton, context: Context) {
        view.show(worktree, isOpen: isOpen, theme: theme)
        view.onClick = action
    }
}

/// Marks where the row of a worktree is, for the menu of the other button of the mouse.
final class WorktreeRowArea: NSView {
    fileprivate(set) var worktree: Worktree

    init(_ worktree: Worktree) {
        self.worktree = worktree
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The click is for the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct WorktreeRowMark: NSViewRepresentable {
    let worktree: Worktree

    func makeNSView(context: Context) -> WorktreeRowArea { WorktreeRowArea(worktree) }
    func updateNSView(_ view: WorktreeRowArea, context: Context) { view.worktree = worktree }
}
