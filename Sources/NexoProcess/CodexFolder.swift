import CNexoPosix
import Foundation

/// Where a Codex that is running keeps its conversations, by what it was started with. Two of them only have the same ones in the
/// same folder.
public enum CodexFolder {
    /// The folder itself, with no link in the way. `nil` when the system does not tell, as of a program that it protects, or when it
    /// is not there.
    public static func read(of run: ProcessRun) -> String? {
        var block = [CChar](repeating: 0, count: Int(sysconf(_SC_ARG_MAX)))
        // There may be passwords among the variables: nothing but this folder leaves here.
        defer { _ = block.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let count = nexo_process_arguments(run.pid, &block, block.count)
        guard count > 0, run.isAlive,
              let path = block.withUnsafeBytes({ find(in: UnsafeRawBufferPointer(rebasing: $0[..<count])) }),
              let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// As Codex chooses it. The other variables are not even made into text.
    static func find(in block: UnsafeRawBufferPointer) -> String? {
        var home: String?
        var next = ProgramName.endOfArguments(in: block)
        while let start = next, start < block.count, block[start] != 0 {
            let end = block[start...].firstIndex(of: 0) ?? block.count, variable = block[start..<end]
            func value(of name: String) -> String? {
                variable.starts(with: name.utf8) ? String(decoding: variable.dropFirst(name.utf8.count), as: UTF8.self) : nil
            }
            // One that is not whole leads to where Codex was when it was opened, which nobody knows.
            if let own = value(of: "CODEX_HOME="), !own.isEmpty { return own.hasPrefix("/") ? own : nil }
            if home == nil { home = value(of: "HOME=") }
            next = end + 1
        }
        return home.flatMap { $0.hasPrefix("/") ? $0 + "/.codex" : nil }
    }
}
