import Foundation
import Observation

/// What the panel of a group shows, and where the keyboard is in it.
@Observable
@MainActor
final class GroupPanelModel: SidePanelModel {
    var theme: Theme
    var page: GroupPage { didSet { if page != oldValue { syncFocus() } } }
    var showsFocusRing = false
    /// The content goes on below what shows.
    var showsBottomFade = false
    private(set) var focus = GroupAction.close
    private(set) var scroll = ScrollRequest<GroupAction>()

    /// The field of the name has the keyboard, by a click or by Tab.
    @ObservationIgnored private(set) var isEditingName = false
    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    /// The field of the name gets the keyboard, or gives it back.
    @ObservationIgnored var onEditName: (Bool) -> Void = { _ in }
    @ObservationIgnored let onAction: (GroupAction) -> Void

    init(theme: Theme, page: GroupPage, onAction: @escaping (GroupAction) -> Void) {
        self.theme = theme
        self.page = page
        self.onAction = onAction
        focus = focusOrder.first ?? .close
    }

    func rename(to name: String) {
        guard case .new(var draft) = page, draft.name != name else { return }
        draft.name = name
        page = .new(draft)
    }

    // MARK: Buttons

    /// At the bottom, from left to right.
    var buttons: [GroupButton] {
        typealias W = Metrics.WirePanel
        typealias G = Metrics.GroupPanel
        let dissolve = GroupButton(title: "Desfazer grupo", action: .dissolve, width: W.disconnectWidth)
        func primary(_ title: String, _ action: GroupAction, _ width: CGFloat = W.primaryWidth) -> GroupButton {
            GroupButton(title: title, action: action, width: width, isPrimary: true)
        }
        func cancel(_ width: CGFloat = W.cancelWidth) -> GroupButton {
            GroupButton(title: "Cancelar", action: .close, width: width)
        }
        switch page {
        case .new(let draft): return [cancel()] + (draft.obstacle == nil ? [primary("Agrupar", .create)] : [])
        case .join(let join) where join.way == .onlyAsks:
            return [cancel(), primary("Ligar", .join(isOutside: true), G.joinWidth)]
        case .join(let join) where join.obstacle != nil:
            return [cancel(), primary("Só ligar", .join(isOutside: true), G.joinWidth)]
        case .join:
            return [
                cancel(G.narrowWidth), GroupButton(title: "Só ligar", action: .join(isOutside: true), width: G.narrowWidth),
                primary("Entrar no grupo", .join(isOutside: false), G.joinWidth),
            ]
        case .members(let members):
            switch members.access {
            case .active: return [dissolve, primary("Ver conversa", .showConversation)]
            case .paused:
                return [
                    GroupButton(title: "Desfazer grupo", action: .dissolve, width: G.pausedWidth),
                    GroupButton(title: "Ver conversa", action: .showConversation, width: G.besideWidth),
                    primary("Continuar", .goOn, G.besideWidth),
                ]
            case .inactive(true): return [dissolve, primary("Confirmar", .confirmAll)]
            case .inactive(false): return [dissolve]
            }
        case .conversation(let conversation):
            func alone(_ title: String, _ action: GroupAction) -> GroupButton {
                GroupButton(title: title, action: action, width: W.disconnectWidth)
            }
            switch conversation.kind {
            case .active(false): return [alone("Ver terminais", .showTerminals)]
            case .active(true): return [alone("Ver terminais", .showTerminals), primary("Continuar", .goOn)]
            case .outside: return [alone("Desconectar", .disconnect)]
            // The group is confirmed in its own panel, all of it at once.
            case .cutOff: return [alone("Remover cabo", .disconnect), primary("Ver terminais", .showTerminals)]
            case .ended: return [alone("Apagar conversa", .erase)]
            }
        }
    }

    /// Waiting for the service: nothing else can be asked of it.
    var isSending: Bool {
        switch page {
        case .new(let draft): draft.isSending
        case .join(let join): join.isSending
        case .members(let members): members.isSending
        case .conversation: false
        }
    }

    func isAvailable(_ action: GroupAction) -> Bool { action == .close || !isSending }

    // MARK: Focus

    private struct Stop {
        let action: GroupAction
        let spokenName: String
    }

    private var stops: [Stop] {
        var stops: [Stop] = []
        switch page {
        case .new: stops.append(Stop(action: .name, spokenName: "Nome"))
        case .join: break
        case .members(let members):
            for row in members.inside + members.outside {
                if !row.isOutside { stops.append(Stop(action: .remove(row.id), spokenName: Self.remove(row))) }
                if row.needsConfirmation { stops.append(Stop(action: .confirm(row.id), spokenName: Self.confirm(row))) }
            }
        case .conversation(let conversation):
            for message in conversation.messages where message.notes.contains(where: \.canCancel) {
                stops.append(Stop(action: .cancel(message.id.question), spokenName: "Cancelar pergunta"))
            }
        }
        for button in buttons where button.action != .close {
            stops.append(Stop(action: button.action, spokenName: SwiftUIButton.spokenName(button.title)))
        }
        return stops.filter { isAvailable($0.action) } + [Stop(action: .close, spokenName: SwiftUIButton.spokenName("Fechar"))]
    }

    static func remove(_ row: GroupRow) -> String { "Tirar \(row.spokenName)" }
    static func confirm(_ row: GroupRow) -> String { "Confirmar \(row.spokenName)" }

    var focusOrder: [GroupAction] { stops.map(\.action) }

    /// The field shows by itself that it has the keyboard, and Tab goes on from there.
    func hideFocusRing() {
        if !isEditingName { showsFocusRing = false }
    }

    func moveFocus(step: Int) {
        let order = focusOrder
        let next: GroupAction = if showsFocusRing, let current = order.firstIndex(of: focus) {
            order[(current + step + order.count) % order.count]
        } else {
            step >= 0 ? order[0] : order[order.count - 1]
        }
        setFocus(next)
        if next != .name, let stop = stops.first(where: { $0.action == next }) { onAnnounce(stop.spokenName) }
    }

    /// The field tells by itself when it has the keyboard, and VoiceOver reads it.
    private func setFocus(_ action: GroupAction) {
        let wasName = showsFocusRing && focus == .name
        focus = action
        showsFocusRing = true
        scroll.ask(for: action)
        if action == .name { onEditName(true) } else if wasName { onEditName(false) }
    }

    /// The field has the keyboard now, or lost it.
    func editName(_ isEditing: Bool) {
        isEditingName = isEditing
        if isEditing {
            focus = .name
            showsFocusRing = true
        } else if focus == .name {
            showsFocusRing = false
        }
    }

    /// Return in the field does not allow anything: it goes to the button that does.
    func confirmName() {
        guard focusOrder.contains(.create) else { return }
        setFocus(.create)
        onAnnounce(SwiftUIButton.spokenName("Agrupar"))
    }

    /// Only what the ring shows: a Return that was for something else does not let anything through.
    func activateFocused() {
        guard showsFocusRing, focus != .name, focusOrder.contains(focus) else { return }
        onAction(focus)
    }

    func isFocused(_ action: GroupAction) -> Bool { showsFocusRing && focus == action }

    private func syncFocus() {
        let order = focusOrder
        guard !order.contains(focus) else { return }
        if showsFocusRing, focus == .name { onEditName(false) }
        showsFocusRing = false
        focus = order.first ?? .close
    }
}
