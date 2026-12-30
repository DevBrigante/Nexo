import AppKit

/// Puts in the menu of the project the conversations of the groups that ended, below the worktrees. They are only there while the
/// service keeps them, and so each time the menu opens.
@MainActor
final class ConversationsMenu: NSObject, NSMenuDelegate {
    static let shared = ConversationsMenu { NSApplication.shared.mainWindow as? CanvasWindow }
    private let window: () -> CanvasWindow?

    init(window: @escaping () -> CanvasWindow?) { self.window = window }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let action = #selector(CanvasWindow.openConversation)
        for item in menu.items where item.action == action { menu.removeItem(item) }
        let above = menu.items.firstIndex { $0.action == #selector(CanvasWindow.toggleWorktreePanel) }
        let conversations = window()?.canvasView.keptConversations?() ?? []
        for (offset, conversation) in conversations.enumerated() {
            let item = NSMenuItem(title: conversation.title, action: action, keyEquivalent: "")
            item.representedObject = conversation.id
            menu.insertItem(item, at: (above ?? -1) + 1 + offset)
        }
    }
}
