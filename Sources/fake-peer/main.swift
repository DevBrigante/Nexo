import Foundation
import NexoProtocol

// Stands for the window or the service in the tests of `PeerCheck`, and never goes into the app. The socket is descriptor 3,
// and the result is the exit code: 0 for the same build, 1 for another one, 2 when the check failed.
//
// `window <hash>` and `service <hash>` confirm the other side, and the service then stays until that one is done. A number after
// the hash is how many seconds to wait, in the place of the limit of the app. `traced <hash>` does what `window` does, under a
// debugger, and exits with 3 when the system refuses one. `busy-window <hash>` does it with no shared thread left. `hold` never
// uses the socket. `write <text>` waits for a signal, writes the text in the socket, and stays. `inherited <text>` is the same,
// with the socket as whoever started it left it: all the others take it as one they opened.
//
// With no argument, as `ServiceLauncher` starts it, it is a service that is leaving: it writes when it started in `launches`, in
// `NEXO_HOME`, takes one connection in the real socket, and ends it without an answer.

let socket: Int32 = 3
let arguments = CommandLine.arguments.dropFirst()
let hash = arguments.dropFirst().first.flatMap(CodeHash.init(hex:))
let seconds = arguments.dropFirst(2).first.flatMap { Int($0) }
let check = seconds.map { PeerCheck(expected: hash, limit: .seconds($0)) } ?? PeerCheck(expected: hash)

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

/// Waits in `poll`, and never in `read`. On macOS, a `read` that blocks lets go of the socket between looking for the end and
/// going to sleep, and does not look again: a `shutdown` of the other side in between is lost, and it never returns.
func waitForEnd(of socket: Int32) {
    var byte: UInt8 = 0, count: Int
    repeat {
        var status = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        _ = poll(&status, 1, -1)
        count = recv(socket, &byte, 1, MSG_DONTWAIT)
    } while count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR))
}

/// Takes, for good, every thread the system lets the queues of a program share. There are many more here than it gives, so
/// whatever comes after them in line never runs.
func confirmWithoutSharedThreads(_ check: PeerCheck, _ socket: Int32) async throws -> PeerCheck.Result {
    for _ in 0..<1000 { DispatchQueue.global().async { while true { pause() } } }
    return try await check.confirmAsWindow(socket)
}

/// Only in the folder of a test, which `NEXO_HOME` says.
func refuseOne() -> Never {
    guard let address = ServiceAddress.given() else { exit(EX_USAGE) }
    // Nobody may come.
    alarm(10)
    let launches = open(address.base.appending(path: "launches").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    let line = Array("\(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))\n".utf8)
    guard launches >= 0, write(launches, line, line.count) == line.count, let listener = try? address.startListening()
    else { exit(EX_UNAVAILABLE) }
    let window = accept(listener, nil, nil)
    // Before the window knows, so that it finds nobody next.
    unlink(address.socketFile.path)
    // It speaks once it has looked at this process, which has to be here until then.
    var byte: UInt8 = 0
    _ = read(window, &byte, 1)
    exit(0)
}

switch arguments.first {
case nil:
    refuseOne()
case "window":
    await leave { try await check.confirmAsWindow(socket) }
case "service":
    await leave {
        let result = try await check.confirmAsService(socket)
        // As the real one, it is still there when the window looks at it for the last time.
        if result == .sameBuild {
            // Only in the laboratory: how it was before.
            if ProcessInfo.processInfo.environment["NEXO_LAB_BLOCKING"] == "1" {
                var byte: UInt8 = 0
                while read(socket, &byte, 1) > 0 {}
            } else {
                waitForEnd(of: socket)
            }
        }
        return result
    }
case "traced":
    // The Darwin module leaves `ptrace` out. Zero asks the parent to be the debugger.
    typealias Trace = @convention(c) (Int32, pid_t, UnsafeMutableRawPointer?, Int32) -> Int32
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ptrace"),
          unsafeBitCast(symbol, to: Trace.self)(0, 0, nil, 0) == 0 else { exit(3) }
    await leave { try await check.confirmAsWindow(socket) }
case "busy-window":
    await leave { try await confirmWithoutSharedThreads(check, socket) }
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
