import Foundation
import NexoChat
import Testing

let sampleChat = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
let sampleMessage = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
let claudeSession = "33333333-bbbb-4333-8333-333333333333"
let sampleFolder = "/workspace/example"

func sampleTurn(messageID: UUID = sampleMessage) -> ChatTurn {
    ChatTurn(chatID: sampleChat, userMessageID: messageID)
}

extension ChatAdapter {
    mutating func read(_ line: String) throws -> ChatExchange {
        try receive(Data(line.utf8))
    }
}

extension ChatExchange {
    var turns: [ChatTurn] {
        events.compactMap {
            if case .turnChanged(let turn) = $0 { turn } else { nil }
        }
    }

    var states: [ChatTurn.State] { turns.map(\.state) }

    var messages: [ChatMessage] {
        events.compactMap {
            if case .messageCompleted(let message) = $0 { message } else { nil }
        }
    }

    var activities: [ChatActivity] {
        events.compactMap {
            if case .activityUpdated(let activity) = $0 { activity } else { nil }
        }
    }

    var permissions: [ChatPermissionRequest] {
        events.compactMap {
            if case .permissionRequested(let request) = $0 { request } else { nil }
        }
    }

    func onlyWrite() throws -> [String: Any] {
        #expect(writes.count == 1)
        let line = try #require(writes.first)
        #expect(line.last == 10)
        #expect(!line.dropLast().contains(10))
        return try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    }
}
