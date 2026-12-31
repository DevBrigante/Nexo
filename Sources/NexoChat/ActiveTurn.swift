import Foundation

struct ActiveTurn: Sendable {
    struct Message: Sendable {
        let id = UUID()
        let parent: UUID?
        var text = ""
        var completed = false
    }

    static let maximumItems = 512

    var turn: ChatTurn
    var nativeID: String?
    var messages: [String: Message] = [:]
    var activities: [String: ChatActivity] = [:]
    var activityOrder: [String] = []
    var permissions: [UUID: PendingPermission] = [:]
    var permissionOrder: [UUID] = []
    var messageOrder: [String] = []
    var messageBytes = 0
    var codexEarlyFrames: [CodexEarlyFrame] = []
    var codexEarlyBytes = 0
    var codexEarlyNotificationCount = 0
    var acpMessageNumber = 0
    var acpMessageKey: String?
    var claudeStream: ClaudeStream?
    var claudeText: [String: ClaudeText] = [:]
    var claudeTextBytes = 0
    var claudeFailureHint: ChatTurn.FailureReason?

    mutating func accept(into exchange: inout ChatExchange) throws {
        guard turn.state == .submitted else { return }
        try turn.transition(to: .accepted)
        exchange.events.append(.turnChanged(turn))
    }

    mutating func run(into exchange: inout ChatExchange) throws {
        try accept(into: &exchange)
        guard turn.state == .accepted else { return }
        try turn.transition(to: .running)
        exchange.events.append(.turnChanged(turn))
    }

    mutating func startMessage(_ key: String, parent: UUID? = nil) throws {
        guard messages[key] == nil else { return }
        guard messages.count < Self.maximumItems else { throw ChatError.limitExceeded }
        messages[key] = Message(parent: parent)
        messageOrder.append(key)
    }

    mutating func delta(_ text: String, for key: String, into exchange: inout ChatExchange) throws {
        guard !text.isEmpty, var message = messages[key], !message.completed else { return }
        let bytes = text.utf8.count
        guard bytes <= Wire.textLimit - message.text.utf8.count, bytes <= ChatAdapter.maximumTurnBytes - messageBytes else {
            throw ChatError.limitExceeded
        }
        messageBytes += bytes
        message.text += text
        messages[key] = message
        exchange.events.append(.messageDelta(turnID: turn.id, messageID: message.id, parentActivityID: message.parent, text: text))
    }

    mutating func finishMessage(_ key: String, text: String? = nil, into exchange: inout ChatExchange) throws {
        guard var message = messages[key], !message.completed else { return }
        let hadDelta = !message.text.isEmpty
        if let text {
            let additional = max(0, text.utf8.count - message.text.utf8.count)
            guard text.utf8.count <= Wire.textLimit, additional <= ChatAdapter.maximumTurnBytes - messageBytes else {
                throw ChatError.limitExceeded
            }
            messageBytes += additional
            message.text = text
        }
        message.completed = true
        messages[key] = message
        if hadDelta || !message.text.isEmpty { exchange.events.append(.messageCompleted(asMessage(message))) }
    }

    mutating func activity(
        _ key: String, kind: ChatActivity.Kind, state: ChatActivity.State, parentID: UUID? = nil, into exchange: inout ChatExchange
    ) throws {
        let previous = activities[key]
        if let previous {
            guard previous.kind == kind, previous.parentID == parentID else { return }
            switch (previous.state, state) {
            case (.pending, .running), (.pending, .completed), (.pending, .failed), (.pending, .interrupted),
                 (.running, .completed), (.running, .failed), (.running, .interrupted):
                break
            default:
                return
            }
        } else {
            guard activities.count < Self.maximumItems else { throw ChatError.limitExceeded }
            activityOrder.append(key)
        }
        let item = ChatActivity(id: previous?.id ?? UUID(), turnID: turn.id, parentID: parentID, kind: kind, state: state)
        activities[key] = item
        exchange.events.append(.activityUpdated(item))
    }

    mutating func addPermission(_ permission: PendingPermission, into exchange: inout ChatExchange) throws {
        guard permissionOrder.count < Self.maximumItems else { throw ChatError.limitExceeded }
        permissions[permission.model.id] = permission
        permissionOrder.append(permission.model.id)
        exchange.events.append(.permissionRequested(permission.model))
    }

    mutating func resolvePermission(
        _ wireID: WireID, outcome: ChatPermissionRequest.Resolution? = nil, into exchange: inout ChatExchange
    ) {
        guard let id = permissionOrder.first(where: { permissions[$0]?.id == wireID }),
              let permission = permissions.removeValue(forKey: id) else { return }
        exchange.events.append(.permissionResolved(id: id, outcome: outcome ?? (permission.sent ? .confirmed : .cancelled)))
    }

    mutating func finish(_ state: ChatTurn.State, reason: ChatTurn.FailureReason?, into exchange: inout ChatExchange) throws(ChatError) {
        try turn.transition(to: state, reason: reason)
        for key in messageOrder {
            guard var message = messages[key], !message.completed else { continue }
            let hadText = !message.text.isEmpty
            if let text = claudeText[key] { message.text = text.finalText }
            if hadText || !message.text.isEmpty { exchange.events.append(.messageCompleted(asMessage(message))) }
        }
        let activityState: ChatActivity.State
        switch state {
        case .completed: activityState = .completed
        case .interrupted: activityState = .interrupted
        case .failed: activityState = .failed
        default: activityState = .unknown
        }
        for key in activityOrder {
            guard let item = activities[key], item.state == .pending || item.state == .running else { continue }
            exchange.events.append(.activityUpdated(ChatActivity(
                id: item.id, turnID: item.turnID, parentID: item.parentID, kind: item.kind, state: activityState
            )))
        }
        for id in permissionOrder {
            guard let permission = permissions[id] else { continue }
            let outcome: ChatPermissionRequest.Resolution = permission.sent ? .unconfirmed : (state == .interrupted ? .cancelled : .expired)
            exchange.events.append(.permissionResolved(id: id, outcome: outcome))
        }
        exchange.events.append(.turnChanged(turn))
    }

    private func asMessage(_ message: Message) -> ChatMessage {
        ChatMessage(id: message.id, turnID: turn.id, role: .assistant, text: message.text, parentActivityID: message.parent)
    }
}
