import Foundation
import NexoProtocol

// Stands for the window or the service in the tests of `PeerCheck`, and never goes into the app. The socket is descriptor 3,
// and the result is the exit code: 0 for the same build, 1 for another one, 2 when the check failed.
//
// `window <hash>` and `service <hash>` confirm the other side, and the service then stays until that one is done. `traced <hash>` does what `window` does, under a debugger, and
// exits with 3 when the system refuses one. `hold` never uses the socket. `write <text>` waits for a signal, writes the
// text in the socket, and stays. `inherited <text>` is the same, with the socket as whoever started it left it: all the others
// take it as one they opened.

let socket: Int32 = 3
let arguments = CommandLine.arguments.dropFirst()
let hash = arguments.last.flatMap(CodeHash.init(hex:))

if arguments.first != "inherited" { _ = fcntl(socket, F_SETFD, FD_CLOEXEC) }

func stay(keeping source: (any DispatchSourceSignal)? = nil) async -> Never {
    let parent = getppid()
    while getppid() == parent { try? await Task.sleep(for: .milliseconds(50)) }
    source?.cancel()
    exit(0)
}

func leave(with confirm: () async throws -> PeerCheck.Result) async -> Never {
    switch try? await confirm() {
    case .sameBuild: exit(0)
    case .other: exit(1)
    case nil: exit(2)
    }
}

switch arguments.first {
case "window":
    await leave { try await PeerCheck(expected: hash).confirmAsWindow(socket) }
case "service":
    await leave {
        let result = try await PeerCheck(expected: hash).confirmAsService(socket)
        // As the real one, it is still there when the window looks at it for the last time.
        var byte: UInt8 = 0
        if result == .sameBuild { while read(socket, &byte, 1) > 0 {} }
        return result
    }
case "traced":
    // The Darwin module leaves `ptrace` out. Zero asks the parent to be the debugger.
    typealias Trace = @convention(c) (Int32, pid_t, UnsafeMutableRawPointer?, Int32) -> Int32
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ptrace"),
          unsafeBitCast(symbol, to: Trace.self)(0, 0, nil, 0) == 0 else { exit(3) }
    await leave { try await PeerCheck(expected: hash).confirmAsWindow(socket) }
case "hold":
    await stay()
case "write", "inherited":
    signal(SIGUSR2, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    source.setEventHandler {
        let text = Array((arguments.last ?? "").utf8)
        _ = write(socket, text, text.count)
    }
    source.activate()
    // Tells the test that it is ready.
    _ = write(socket, [0xFF] as [UInt8], 1)
    await stay(keeping: source)
default:
    exit(EX_USAGE)
}
