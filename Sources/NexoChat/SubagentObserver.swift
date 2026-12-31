import Foundation

/// Scoped to one provider connection. A child's transcript can outlive its parent's active turn.
struct SubagentObserver: Sendable {
    struct Child: Sendable {
        struct Draft: Sendable {
            let id = UUID()
            let key: String
            let usesReserve: Bool
            var text = ""
        }

        var model: ChatSubagent
        var run: String?
        var claudeCall: String?
        var seen: Set<String> = []
        var tools: [String: ChatActivity] = [:]
        var draft: Draft?
        var activeClaudeTools: Set<String> = []
        var acpMessage: String?
        var nextAnonymousMessage = 0
        var bytes = 0
        var items = 0
        var byteLimit = Wire.textLimit * 2
        var itemLimit = ActiveTurn.maximumItems
        // One replaceable record keeps the latest message visible after the ordinary history budget fills.
        let tailID = UUID()
        var lastReservedKey: String?
        var seenRuns: Set<String> = []

        mutating func startRun(_ run: String) -> Bool {
            guard seenRuns.count < ActiveTurn.maximumItems, seenRuns.insert(run).inserted else { return false }
            self.run = run
            model.nativeRunID = run
            return true
        }

        mutating func retain(bytes addedBytes: Int) -> Bool {
            guard items < itemLimit, addedBytes <= byteLimit - bytes else {
                model.transcriptIncomplete = true
                return false
            }
            items += 1
            bytes += addedBytes
            return true
        }

        mutating func snapshot(_ key: String, text: String, role: ChatMessage.Role, into exchange: inout ChatExchange) {
            guard !text.isEmpty, !seen.contains(key), lastReservedKey != key else { return }
            if draft?.key != key { finishDrafts(into: &exchange) }
            let previous = draft
            draft = nil
            let message: String
            if let previous, !previous.usesReserve {
                bytes -= previous.text.utf8.count
                let clipped = ChatLimits.cut(text, toBytes: min(Wire.textLimit, byteLimit - bytes))
                if clipped.isEmpty, previous.text.isEmpty {
                    writeReserved(key, text: text, role: role, into: &exchange)
                    return
                }
                message = clipped.isEmpty ? previous.text : clipped
                bytes += message.utf8.count
            } else if previous == nil, retain(bytes: key.utf8.count + min(text.utf8.count, Wire.textLimit)) {
                message = ChatLimits.cut(text, toBytes: Wire.textLimit)
                bytes -= min(text.utf8.count, Wire.textLimit) - message.utf8.count
            } else {
                writeReserved(key, text: text, role: role, into: &exchange)
                return
            }
            if message != text { model.transcriptIncomplete = true }
            seen.insert(key)
            exchange.events.append(.messageCompleted(ChatMessage(
                id: previous?.id ?? UUID(), turnID: model.turnID, role: role,
                text: message, parentActivityID: model.id
            )))
        }

        mutating func delta(_ key: String, text: String, into exchange: inout ChatExchange) {
            guard !text.isEmpty, !seen.contains(key), lastReservedKey != key else { return }
            if draft?.key != key { finishDrafts(into: &exchange) }
            let reserve = draft == nil && !retain(bytes: key.utf8.count)
            var current = draft ?? Draft(key: key, usesReserve: reserve)
            if current.usesReserve {
                current.text = Self.tailText(current.text + text)
            } else {
                let accepted = ChatLimits.cut(text, toBytes: min(Wire.textLimit - current.text.utf8.count, byteLimit - bytes))
                if accepted != text { model.transcriptIncomplete = true }
                if !accepted.isEmpty {
                    current.text += accepted
                    bytes += accepted.utf8.count
                    exchange.events.append(.messageDelta(
                        turnID: model.turnID, messageID: current.id, parentActivityID: model.id, text: accepted
                    ))
                }
            }
            draft = current
        }

        mutating func finishDrafts(into exchange: inout ChatExchange) {
            guard let current = draft else { return }
            draft = nil
            if current.usesReserve {
                writeReserved(current.key, text: current.text, role: .assistant, into: &exchange)
            } else {
                seen.insert(current.key)
                exchange.events.append(.messageCompleted(ChatMessage(
                    id: current.id, turnID: model.turnID, role: .assistant, text: current.text, parentActivityID: model.id
                )))
            }
        }

        mutating func finishDraft(_ key: String, into exchange: inout ChatExchange) {
            if draft?.key == key { finishDrafts(into: &exchange) }
        }

        private mutating func writeReserved(_ key: String, text: String, role: ChatMessage.Role, into exchange: inout ChatExchange) {
            model.transcriptIncomplete = true
            lastReservedKey = key
            exchange.events.append(.subagentTail(ChatMessage(
                id: tailID, turnID: model.turnID, role: role, text: Self.tailText(text), parentActivityID: model.id
            )))
        }

        private static func tailText(_ text: String) -> String {
            var remainder = ChatLimits.subagentTailBytes
            var tail = ""
            for character in text.reversed() {
                remainder -= character.utf8.count
                guard remainder >= 0 else { break }
                tail.append(character)
            }
            return String(tail.reversed())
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
    var retiredClaudeCalls: Set<String> = []
    private var retiredIDs: Set<String> = []
    private var retiredOrder: [String] = []

    func edit(_ id: String) -> Child? {
        guard var child = byID[id] else { return nil }
        let peers = byID.values.filter { $0.model.turnID == child.model.turnID && $0.model.nativeID != id }
        child.byteLimit = min(Wire.textLimit * 2, ChatLimits.subagentHistoryBytes - peers.reduce(0) { $0 + $1.bytes })
        child.itemLimit = min(ActiveTurn.maximumItems, ChatLimits.subagentHistoryEntries - peers.reduce(0) { $0 + $1.items })
        return child
    }

    mutating func pruneClosedChildren() {
        guard byID.count >= ActiveTurn.maximumItems else { return }
        let turns = Dictionary(grouping: byID.values, by: \.model.turnID)
        for group in turns.values where group.allSatisfy({ $0.model.state.isTerminal }) {
            for child in group {
                retiredIDs.insert(child.model.nativeID)
                retiredOrder.append(child.model.nativeID)
                byID.removeValue(forKey: child.model.nativeID)
                claudeCalls = claudeCalls.filter { $0.value != child.model.nativeID }
            }
        }
        let overflow = retiredOrder.count - ChatAdapter.maximumConnectionIDs
        if overflow > 0 {
            retiredIDs.subtract(retiredOrder.prefix(overflow))
            retiredOrder.removeFirst(overflow)
        }
    }

    func announce(
        _ id: String, parent: Child?, turn: ChatTurn?, provider: ChatProvider, existingOnly: Bool = false
    ) -> Child? {
        if let old = edit(id) {
            return old.model.parentID == parent?.model.id ? old : nil
        }
        guard !existingOnly, !retiredIDs.contains(id), byID.count < ChatAdapter.maximumConnectionIDs,
              let turnID = parent?.model.turnID ?? turn?.id,
              byID.values.lazy.filter({ $0.model.turnID == turnID }).prefix(ChatLimits.subagentsPerTurn).count < ChatLimits.subagentsPerTurn
        else { return nil }
        return Child(model: ChatSubagent(turnID: turnID, parentID: parent?.model.id, provider: provider, nativeID: id))
    }

    mutating func save(_ snapshot: Child, into exchange: inout ChatExchange) {
        var child = snapshot
        if child.model.state != .unknown { child.model.observationLoss = nil }
        let id = child.model.nativeID
        if let oldCall = byID[id]?.claudeCall, oldCall != child.claudeCall {
            if retiredClaudeCalls.count < ChatAdapter.maximumConnectionIDs { retiredClaudeCalls.insert(oldCall) }
            else { claudeCalls.removeValue(forKey: oldCall) }
        }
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
            child.finishDrafts(into: &exchange)
            if child.model.state.isActive || child.model.state == .idle {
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
        if let text = content as? String { return displayText(text) }
        guard let blocks = content as? [WireObject], blocks.count <= ActiveTurn.maximumItems else { return "" }
        return blocks.lazy.filter { $0["type"] as? String == "text" }
            .map { displayText($0["text"]) }.joined()
    }

    static func displayText(_ value: Any?) -> String {
        guard let value = value as? String else { return "" }
        return Wire.withoutControls(value)
    }

    static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String, text.utf8.count <= 64 else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: text)
    }
}
