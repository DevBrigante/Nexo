import Foundation

/// What VoiceOver has to say when the chat goes from one state to the next. Text of an agent is never read by itself.
enum ChatAnnouncements {
    static func between(_ old: ChatViewState, and new: ChatViewState) -> [String] {
        var said: [String] = []
        let known = requests(old)
        for (id, request) in requests(new).sorted(by: { $0.value.place < $1.value.place }) {
            guard known[id]?.request.state != request.request.state, let text = request.request.announcement else { continue }
            // One that was already over when the chat was opened is only part of the conversation.
            if known[id] != nil || request.request.isOpen { said.append(text) }
        }
        if old.work != .stopping, new.work == .stopping, said.isEmpty { said.append("Parando…") }
        if old.work == .stopping, new.work != .stopping { said += stop(old, new) }
        if let problem = new.composer.block?.message, problem != old.composer.block?.message { said.append(problem) }
        return said
    }

    private static func stop(_ old: ChatViewState, _ new: ChatViewState) -> [String] {
        let before = Set(old.items.map(\.id))
        for item in new.items.reversed() where !before.contains(item.id) {
            switch item.body {
            case .stop(.unconfirmed): return [ChatTexts.stopUnconfirmed]
            case .stop: return ["Resposta parada."]
            default: continue
            }
        }
        // The message left the conversation, and the field has something else.
        let isBack = new.composerVersion != old.composerVersion && !new.composer.isEmpty
        return isBack ? ["Resposta parada. A mensagem voltou para o campo."] : []
    }

    private static func requests(_ state: ChatViewState) -> [String: (request: ChatQuestion, place: Int)] {
        var requests: [String: (request: ChatQuestion, place: Int)] = [:]
        for (place, item) in state.items.enumerated() {
            if case .request(let request) = item.body { requests[request.id] = (request, place) }
        }
        return requests
    }
}
