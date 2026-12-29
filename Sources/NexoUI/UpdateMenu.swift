import AppKit

/// The menu is installed only when the window has an engine.
@MainActor
final class UpdateMenu: NSObject, NSMenuItemValidation {
    private weak var flow: UpdateFlow?
    private let command = NSMenuItem(title: "", action: #selector(UpdateMenu.run(_:)), keyEquivalent: "")
    private let automatic = NSMenuItem(
        title: "Buscar atualizações automaticamente", action: #selector(UpdateMenu.toggle(_:)), keyEquivalent: ""
    )

    init(_ flow: UpdateFlow) {
        self.flow = flow
        super.init()
        command.target = self
        automatic.target = self
        flow.menuChanged = { [self] in refresh() }
        refresh()
    }

    var items: [NSMenuItem] { [command, automatic, .separator()] }

    private func refresh() {
        guard let flow else { return }
        command.title = flow.menuTitle
        automatic.state = flow.state != .opening && flow.history.automatic == true ? .on : .off
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let flow else { return false }
        if menuItem === command { return flow.canRunMenu }
        switch flow.state {
        case .opening, .ask, .saving, .installing, .leaving, .finished: return false
        default: return true
        }
    }

    @objc private func run(_ sender: NSMenuItem) { flow?.runMenu() }
    @objc private func toggle(_ sender: NSMenuItem) { flow?.choose(automatic: sender.state != .on) }
}
