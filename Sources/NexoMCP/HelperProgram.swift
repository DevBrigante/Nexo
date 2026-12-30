import Dispatch
import Foundation
import MachO
import NexoProtocol

/// The `nexo-mcp` program, which an agent in a terminal of Nexo starts to ask for the earlier work there. Which terminal it is in,
/// and who is asking, is up to the service. Its only option is the one of `AntigravityHook`.
public enum HelperProgram {
    /// More than the service takes at most, and less than the 3 minutes after which the agent gives up.
    static let patience = Duration.seconds(172)

    /// Returns after the hook, or when it does not start.
    public static func run(arguments: [String]) -> Int32 {
        // An agent that closed its side is found by the writing.
        signal(SIGPIPE, SIG_IGN)
        if arguments.dropFirst().first == AntigravityHook.option {
            AntigravityHook.run(input: STDIN_FILENO, output: STDOUT_FILENO) { request in
                _ = await AgentDoorClient(address: .standard(), service: serviceBeside()).ask(request, within: AntigravityHook.patience)
            }
            return 0
        }
        guard arguments.count <= 1 else { return EX_USAGE }

        // The folder only says where to look: whoever answers there has to be this service.
        let door = AgentDoorClient(address: .standard(), service: serviceBeside())
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let output = DispatchQueue(label: "nexo.mcp-output")
        let server = HelperServer(
            appVersion: version, write: { line in output.async { write(line) } },
            ask: { await door.ask($0, within: patience) }
        )
        // The reading waits in a thread of its own, and for each part to be taken before the next: a flood stays in the pipe,
        // and an agent that writes and does not read waits too.
        Thread.detachNewThread {
            while let bytes = readChunk() {
                let taken = DispatchSemaphore(value: 0)
                Task {
                    await server.receive(bytes)
                    output.async { taken.signal() }
                }
                taken.wait()
            }
            // The agent is gone. What it asked for ends with this program.
            exit(0)
        }
        dispatchMain()
    }

    /// The service of this very app, as it is when the agent starts this program.
    private static func serviceBeside() -> CodeHash? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        let program = URL(filePath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
        return .ofFile(program.resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "nexo-service"))
    }

    private static func readChunk() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            return count > 0 ? Data(chunk.prefix(count)) : nil
        }
    }

    private static func write(_ line: Data) {
        var rest = line[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            // Nobody is there to hear.
            guard count > 0 else { exit(0) }
            rest = rest.dropFirst(count)
        }
    }
}
