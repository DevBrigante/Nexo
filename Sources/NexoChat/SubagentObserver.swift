import Foundation

/// Scoped to one provider connection. A child's transcript can outlive its parent's active turn.
struct SubagentObserver: Sendable {
    struct Child: Sendable {
        struct Draft: Sendable {
            let id = UUID()
            var text = ""
        }

        var model: ChatSubagent
        var run: String?
        var claudeCall: String?
        var seen: Set<String> = []
        var tools: [String: ChatActivity] = [:]
        var drafts: [String: Draft] = [:]
        var acpMessage: String?
        var nextAnonymousMessage = 0
        var bytes = 0
        var items = 0
        var byteLimit = Wire.textLimit * 2
        var itemLimit = ActiveTurn.maximumItems
        let tailID = UUID()
        var recentTailKeys: [String] = []
        var tailDraft: (key: String, text: String)?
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
            guard !text.isEmpty, !seen.contains(key), !recentTailKeys.contains(key) else { return }
            if tailDraft?.key == key { tailDraft = nil }
            let draft = drafts.removeValue(forKey: key)
            if text.utf8.count > Wire.textLimit {
                bytes -= draft?.text.utf8.count ?? 0
                writeTail(key, text: text, role: role, into: &exchange)
                return
            }
            if draft == nil, !recentTailKeys.isEmpty {
                writeTail(key, text: text, role: role, into: &exchange)
                return
            }
            if let draft {
                bytes -= draft.text.utf8.count
                if text.utf8.count <= byteLimit - bytes {
                    bytes += text.utf8.count
                } else {
                    writeTail(key, text: text, role: role, into: &exchange)
                    return
                }
            } else if !retain(bytes: key.utf8.count + text.utf8.count) {
                writeTail(key, text: text, role: role, into: &exchange)
                return
            }
            seen.insert(key)
            exchange.events.append(.messageCompleted(ChatMessage(
                id: draft?.id ?? UUID(), turnID: model.turnID, role: role,
                text: text, parentActivityID: model.id
            )))
        }

        mutating func delta(_ key: String, text: String, into exchange: inout ChatExchange) {
            let count = text.utf8.count
            guard !text.isEmpty, !seen.contains(key) else { return }
            let previous = drafts[key]
            guard recentTailKeys.isEmpty, tailDraft?.key != key, count <= Wire.textLimit - (previous?.text.utf8.count ?? 0),
                  count <= byteLimit - bytes,
                  previous != nil || retain(bytes: key.utf8.count + count) else {
                model.transcriptIncomplete = true
                let previousTail = tailDraft?.key == key ? tailDraft?.text : previous?.text
                tailDraft = (key, Self.tailText((previousTail ?? "") + text))
                return
            }
            if previous != nil { bytes += count }
            var draft = previous ?? Draft()
            draft.text += text
            drafts[key] = draft
            exchange.events.append(.messageDelta(turnID: model.turnID, messageID: draft.id, parentActivityID: model.id, text: text))
        }

        mutating func finishDrafts(into exchange: inout ChatExchange) {
            for key in drafts.keys.sorted() { finishDraft(key, into: &exchange) }
            if let tail = tailDraft { finishDraft(tail.key, into: &exchange) }
        }

        mutating func finishDraft(_ key: String, into exchange: inout ChatExchange) {
            if let tail = tailDraft, tail.key == key {
                tailDraft = nil
                writeTail(key, text: tail.text, role: .assistant, into: &exchange)
            }
            guard let draft = drafts.removeValue(forKey: key) else { return }
            seen.insert(key)
            exchange.events.append(.messageCompleted(ChatMessage(
                id: draft.id, turnID: model.turnID, role: .assistant, text: draft.text, parentActivityID: model.id
            )))
        }

        private mutating func writeTail(_ key: String, text: String, role: ChatMessage.Role, into exchange: inout ChatExchange) {
            model.transcriptIncomplete = true
            if recentTailKeys.count == 64 { recentTailKeys.removeFirst() }
            recentTailKeys.append(key)
            let preview = Self.tailText(text)
            exchange.events.append(.subagentTail(ChatMessage(
                id: tailID, turnID: model.turnID, role: role, text: preview, parentActivityID: model.id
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
                if let call = child.claudeCall { claudeCalls.removeValue(forKey: call) }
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
            claudeCalls.removeValue(forKey: oldCall)
            if retiredClaudeCalls.count < ChatAdapter.maximumConnectionIDs { retiredClaudeCalls.insert(oldCall) }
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
