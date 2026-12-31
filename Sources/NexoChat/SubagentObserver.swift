import Foundation

/// Scoped to one provider connection. A child's transcript can outlive its parent's active turn.
struct SubagentObserver: Sendable {
    struct Child: Sendable {
        struct Draft: Sendable {
            let id = UUID()
            let role: ChatMessage.Role
            var text = ""
        }

        var model: ChatSubagent
        var run: String?
        var claudeCall: String?
        var seen: Set<String> = []
        var tools: [String: ChatActivity] = [:]
        var drafts: [String: Draft] = [:]
        var acpMessage: String?
        var directedRoles: [String: ChatMessage.Role] = [:]
        var nextAnonymousMessage = 0
        var bytes = 0
        var items = 0

        mutating func retain(bytes addedBytes: Int) -> Bool {
            guard items < ActiveTurn.maximumItems, addedBytes <= Wire.textLimit * 2 - bytes else { return false }
            items += 1
            bytes += addedBytes
            return true
        }

        mutating func snapshot(_ key: String, text: String, role: ChatMessage.Role, into exchange: inout ChatExchange) {
            guard !text.isEmpty, !seen.contains(key), retain(bytes: key.utf8.count + text.utf8.count) else { return }
            seen.insert(key)
            let draft = drafts.removeValue(forKey: key)
            exchange.events.append(.messageCompleted(ChatMessage(
                id: draft?.id ?? UUID(), turnID: model.turnID, role: role,
                text: text, parentActivityID: model.id
            )))
        }

        mutating func delta(_ key: String, text: String, role: ChatMessage.Role = .assistant, into exchange: inout ChatExchange) {
            let count = text.utf8.count
            guard !text.isEmpty, !seen.contains(key), count <= Wire.textLimit - (drafts[key]?.text.utf8.count ?? 0),
                  count <= Wire.textLimit * 2 - bytes else { return }
            if drafts[key] == nil, !retain(bytes: key.utf8.count + count) { return }
            if drafts[key] != nil { bytes += count }
            var draft = drafts[key] ?? Draft(role: role)
            draft.text += text
            drafts[key] = draft
            exchange.events.append(.messageDelta(turnID: model.turnID, messageID: draft.id, parentActivityID: model.id, text: text))
        }

        mutating func finishDraft(_ key: String, into exchange: inout ChatExchange) {
            guard let draft = drafts.removeValue(forKey: key) else { return }
            seen.insert(key)
            exchange.events.append(.messageCompleted(ChatMessage(
                id: draft.id, turnID: model.turnID, role: directedRoles[key] ?? draft.role, text: draft.text, parentActivityID: model.id
            )))
        }

        mutating func rememberDirectedRole(_ role: ChatMessage.Role, for key: String) {
            if directedRoles[key] != nil || retain(bytes: key.utf8.count) { directedRoles[key] = role }
        }

        mutating func tool(
            _ key: String, kind: ChatActivity.Kind?, label: String?, state: ChatActivity.State,
            into exchange: inout ChatExchange
        ) {
            let old = tools[key]
            guard old?.state != state,
                  old == nil || old?.state == .pending || (old?.state == .running && state != .pending),
                  old != nil || retain(bytes: key.utf8.count + (label?.utf8.count ?? 0)) else { return }
            let item = ChatActivity(
                id: old?.id ?? UUID(), turnID: model.turnID, parentID: model.id,
                kind: old?.kind ?? kind ?? .tool, state: state, label: old?.label ?? label
            )
            tools[key] = item
            exchange.events.append(.activityUpdated(item))
        }
    }

    var byID: [String: Child] = [:]
    var claudeCalls: [String: String] = [:]

    mutating func announce(
        _ id: String, parent: Child?, turn: ChatTurn?, provider: ChatProvider, existingOnly: Bool = false
    ) -> Child? {
        if let old = byID[id] {
            return old.model.parentID == parent?.model.id ? old : nil
        }
        guard !existingOnly, byID.count < 128, let turnID = parent?.model.turnID ?? turn?.id else { return nil }
        return Child(model: ChatSubagent(turnID: turnID, parentID: parent?.model.id, provider: provider, nativeID: id))
    }

    mutating func save(_ snapshot: Child, into exchange: inout ChatExchange) {
        var child = snapshot
        if child.model.state != .unknown { child.model.observationLoss = nil }
        let id = child.model.nativeID
        if let oldCall = byID[id]?.claudeCall, oldCall != child.claudeCall { claudeCalls.removeValue(forKey: oldCall) }
        if let call = child.claudeCall { claudeCalls[call] = id }
        if byID[id]?.model != child.model { exchange.events.append(.subagentUpdated(child.model)) }
        byID[id] = child
    }

    mutating func endObservationAtParentBoundary(into exchange: inout ChatExchange) {
        for id in byID.keys.sorted() {
            guard var child = byID[id], child.model.state.isActive else { continue }
            child.model.state = .unknown
            child.model.observationLoss = .parentTurnEnded
            save(child, into: &exchange)
        }
    }

    mutating func disconnected(into exchange: inout ChatExchange) {
        for id in byID.keys.sorted() {
            guard var child = byID[id] else { continue }
            for key in child.drafts.keys.sorted() { child.finishDraft(key, into: &exchange) }
            if child.model.state.isActive {
                child.model.state = .unknown
                child.model.observationLoss = .connectionEnded
            }
            for (key, item) in child.tools.sorted(by: { $0.key < $1.key }) where item.state == .pending || item.state == .running {
                child.tool(key, kind: nil, label: nil, state: .unknown, into: &exchange)
            }
            save(child, into: &exchange)
        }
        byID.removeAll()
        claudeCalls.removeAll()
    }

    static func text(_ content: Any?) -> String {
        if let text = content as? String { return (try? Wire.displayText(text)) ?? "" }
        guard let blocks = content as? [WireObject], blocks.count <= ActiveTurn.maximumItems else { return "" }
        var text = ""
        for block in blocks where block["type"] as? String == "text" {
            guard let part = try? Wire.displayText(block["text"]),
                  part.utf8.count <= Wire.textLimit - text.utf8.count else { break }
            text += part
        }
        return text
    }

    static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String, text.utf8.count <= 64 else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: text)
    }
}
