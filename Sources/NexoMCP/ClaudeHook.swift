import Dispatch
import Foundation

/// `nexo-mcp claude-hook`, which Claude Code runs at the end of each turn, in the background. It waits for a question of an agent
/// that the person connected to this terminal, and then wakes Claude Code with it.
///
/// Outside a terminal of Nexo it ends at once. Inside one it waits while Claude Code does nothing, and the service ends it with the
/// next turn, with the agent or with the terminal: a question may come from a wire that is only made later.
enum ClaudeHook {
    static let option = "claude-hook"
    /// What tells Claude Code to wake up, and to read what is in the standard error.
    static let wakes: Int32 = 2

    static func run(input: Int32, output: Int32, listen: @escaping @Sendable () async -> String?) -> Never {
        // It says how the turn went, and Claude Code may still be writing it. Nothing of that is of use here.
        Thread.detachNewThread {
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let count = read(input, &chunk, chunk.count)
                if count == 0 || count < 0 && errno != EINTR { return }
            }
        }
        // As with the other hook, the end of the program as usual could take the ground from under the thread.
        Task { _exit(show(await listen(), to: output)) }
        dispatchMain()
    }

    /// Without a question it ends as if nothing had happened, which is what Claude Code then thinks.
    static func show(_ question: String?, to output: Int32) -> Int32 {
        guard let question, writeAll(Data(question.utf8), to: output) else { return 0 }
        return wakes
    }
}
