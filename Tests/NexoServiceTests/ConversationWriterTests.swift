import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

struct ConversationWriterTests {
    private func prepare(
        _ sources: [ConversationSource], head: HandoffHead? = nil, files: [HandoffFile] = [], mayMiss: [Agent] = [],
        until deadline: GitCommand.Deadline = .init(awakeFor: .seconds(60)), stop: GitCommand.Stop = GitCommand.Stop()
    ) throws(AgentFailure) -> HandoffPackage {
        try ConversationWriter().prepare(sources: sources, head: head, files: files, mayMiss: mayMiss, until: deadline, stop: stop)
    }

    private func source(_ agent: Agent, _ content: ConversationSource.Content) -> ConversationSource {
        ConversationSource(agent: agent, id: "one", content: content, began: .now)
    }

    private func at(_ file: URL) -> SessionFile {
        let folder = file.deletingLastPathComponent().path
        return SessionFile(root: OwnFolder.realPath(folder) ?? folder, names: [file.lastPathComponent])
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
        let package = try prepare(
            [source(.claudeCode, .file(at(file)))], head: .branch("feat/one"), files: [HandoffFile(path: "a.txt", isCommitted: false)]
        )
        #expect(!package.leftOutBeginning && package.head == .branch("feat/one"))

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

    @Test func `the text says of which agents there may be another conversation`() throws {
        let file = try conversation(["hi"])
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        for (agents, owners) in [([], nil), ([.codex], "do Codex"), ([.codex, .antigravity], "do Codex ou do Antigravity")] as [([Agent], String?)] {
            let package = try prepare([source(.claudeCode, .file(at(file)))], mayMiss: agents)
            let notices = try #require(package.page(nil, 24_000)).text.split(separator: "\n").filter { $0.hasPrefix("Aviso: ") }
            let expected = owners.map { "Aviso: pode haver outra conversa \($0) desta pasta, do mesmo período, que ficou de fora." }
            #expect(package.mayMiss == agents && notices.map(String.init) == [expected].compactMap(\.self))
            #expect(!package.leftOutBeginning)
        }
    }

    @Test func `the text says branch or commit, and nothing outside Git`() throws {
        let file = try conversation(["hi"])
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        for (head, line) in [(HandoffHead.branch("feat/one"), "Branch: \"feat/one\""), (.commit("4c1e9ab"), "Commit: \"4c1e9ab\""), (nil, nil)] {
            let package = try prepare([source(.claudeCode, .file(at(file)))], head: head)
            let lines = try #require(package.page(nil, 24_000)).text.split(separator: "\n")
            #expect(package.head == head)
            #expect(lines.filter { $0.hasPrefix("Branch:") || $0.hasPrefix("Commit:") }.map(String.init) == [line].compactMap(\.self))
        }
    }

    /// What the question shows is this same head.
    @Test func `the text has the branch exactly as the question says it`() throws {
        let file = try conversation(["hi"])
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let long = "feat/" + String(repeating: "ação-", count: 60)
        for name in ["feat/one", "a\u{3164}b\u{115F}\u{1160}\u{FFA0}c\u{00A0}d", "\u{1B}[31mred\u{202E}", "👩\u{200D}💻\u{00AD}/x", long] {
            let head = try #require(ChangedFiles.head(reference: Data("refs/heads/\(name)\n".utf8), commit: nil))
            guard case .branch(let said) = head else {
                Issue.record("no branch in \(name)")
                continue
            }
            let text = try #require(try prepare([source(.claudeCode, .file(at(file)))], head: head).page(nil, 24_000)).text
            #expect(text.split(separator: "\n").contains { $0.utf8.elementsEqual("Branch: \"\(said)\"".utf8) }, "\(said)")
            // The window takes the controls out of whatever it shows, and here there are none.
            #expect(CleanName.withoutControls(said).utf8.elementsEqual(said.utf8))
            #expect(said.utf8.count <= 120 && said.hasSuffix("…") == (name == long))
        }
    }

    @Test func `a conversation that cannot be read is a refusal with its agent`() throws {
        let missing = TestFolder.new().appending(path: "none.jsonl")
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .claudeCode)) {
            _ = try prepare([source(.claudeCode, .file(at(missing)))])
        }
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .codex)) {
            _ = try prepare([source(.codex, .parts { _, _, _ in throw CocoaError(.fileReadUnknown) })])
        }
    }

    /// One part of an agent that answers about itself, with another one after it.
    private static let part = Data(#"{"data":[],"nextCursor":"more"}"#.utf8)

    @Test func `no part is asked for past the deadline, or once nobody waits`() throws {
        let asked = Mutex(0), stop = GitCommand.Stop(), deadline = GitCommand.Deadline(awakeFor: .seconds(60))
        #expect(throws: AgentFailure(.notGathered)) {
            _ = try prepare([source(.codex, .parts { cursor, given, givenStop in
                #expect(givenStop === stop && given.remaining() > 0 && cursor == nil)
                asked.withLock { $0 += 1 }
                givenStop.ask()
                return Self.part
            })], until: deadline, stop: stop)
        }
        #expect(asked.withLock { $0 } == 1)
        #expect(throws: AgentFailure(.notGathered)) {
            _ = try prepare([source(.codex, .parts { _, _, _ in
                asked.withLock { $0 += 1 }
                return Self.part
            })], until: .init(awakeFor: .zero))
        }
        #expect(asked.withLock { $0 } == 1)
    }

    /// The agent may be the first to notice that the time is over, by a clock of its own, or fail because of it.
    @Test func `a part that ran out of time is not a conversation that cannot be read`() {
        let clock = ManualClock()
        #expect(throws: AgentFailure(.notGathered)) {
            _ = try prepare([source(.codex, .parts { _, _, _ in throw CancellationError() })])
        }
        #expect(throws: AgentFailure(.notGathered)) {
            _ = try prepare([source(.codex, .parts { _, _, _ in
                clock.advance(by: .seconds(15))
                throw CocoaError(.fileReadUnknown)
            })], until: .init(.seconds(15), on: clock))
        }
    }

    @Test func `one where nothing was said is told apart, and has no part in the text`() throws {
        let file = try conversation(["hi"]), empty = file.deletingLastPathComponent().appending(path: "empty.jsonl")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try Data().write(to: empty)
        let package = try prepare([source(.antigravity, .file(at(empty))), source(.claudeCode, .file(at(file)))])
        let text = try #require(package.page(nil, 24_000)).text
        #expect(package.emptySources == [0] && text.contains("Claude Code") && !text.contains("Antigravity"))
    }
}
