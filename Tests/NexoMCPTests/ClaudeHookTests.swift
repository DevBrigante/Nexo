import Foundation
@testable import NexoMCP
import Testing

@Suite struct ClaudeHookTests {
    /// What Claude Code gets, and how the hook ended.
    private func shown(_ question: String?) throws -> (text: String, status: Int32) {
        let pipe = Pipe()
        let status = ClaudeHook.show(question, to: pipe.fileHandleForWriting.fileDescriptor)
        try pipe.fileHandleForWriting.close()
        return (String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self), status)
    }

    /// Any other end, or a text without this one, wakes nobody.
    @Test func `only a question wakes Claude Code`() throws {
        #expect(try shown("Pergunta do Codex\n") == ("Pergunta do Codex\n", 2))
        #expect(try shown(nil) == ("", 0))
    }

    @Test func `one that cannot be shown wakes nobody`() {
        #expect(ClaudeHook.show("?", to: -1) == 0)
    }
}
