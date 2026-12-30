import Foundation
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

struct ConversationWriterTests {
    private func source(_ agent: Agent, _ content: ConversationSource.Content) -> ConversationSource {
        ConversationSource(agent: agent, id: "one", content: content, began: .now)
    }

    private func conversation(_ texts: [String]) throws -> URL {
        var before: String?, lines: [Data] = []
        for text in texts {
            let id = UUID().uuidString
            lines.append(try JSONSerialization.data(withJSONObject: [
                "type": "user", "uuid": id, "parentUuid": before as Any? ?? NSNull(), "isSidechain": false,
                "promptSource": "typed", "origin": ["kind": "human"], "message": ["role": "user", "content": text],
            ] as [String: Any]))
            before = id
        }
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "one.jsonl")
        try Data(lines.joined(separator: Data("\n".utf8)) + Data("\n".utf8)).write(to: file)
        return file
    }

    /// The pages as the door asks for them, and what a cursor of the helper may have.
    @Test func `what was said, the branch and the files go, in pages that fit`() throws {
        let said = (0..<40).map { "said-\($0)- " + String(repeating: "word ", count: 400) }
        let file = try conversation(said)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let package = try ConversationWriter().prepare(
            sources: [source(.claudeCode, .file(file))], branch: "feat/one", files: [HandoffFile(path: "a.txt", isCommitted: false)]
        )
        #expect(!package.leftOutBeginning)

        var text = "", cursor: String?, count = 0
        repeat {
            let page = try #require(package.page(cursor, 24_000))
            #expect(page.text.utf8.count <= 24_000)
            text += page.text
            cursor = page.next
            count += 1
            #expect((cursor?.utf8.count ?? 0) <= AgentRequest.maxCursor)
        } while cursor != nil && count < 20
        #expect(cursor == nil && count > 1)
        #expect(text.contains("Claude Code") && text.contains("feat/one") && text.contains("a.txt"))
        #expect((0..<40).allSatisfy { text.contains("said-\($0)- ") })
        #expect(package.page("nowhere", 24_000) == nil)
    }

    @Test func `a conversation that cannot be read is a refusal with its agent`() throws {
        let missing = TestFolder.new().appending(path: "none.jsonl")
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .claudeCode)) {
            _ = try ConversationWriter().prepare(sources: [source(.claudeCode, .file(missing))], branch: nil, files: [])
        }
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .codex)) {
            _ = try ConversationWriter().prepare(sources: [source(.codex, .parts { _ in throw CocoaError(.fileReadUnknown) })], branch: nil, files: [])
        }
    }
}
