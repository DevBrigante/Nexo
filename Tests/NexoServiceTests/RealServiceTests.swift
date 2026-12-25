import CNexoPosix
import Foundation
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

/// GitHub Actions has PTYs and Unix sockets, so there the tests are never skipped.
/// `CI` alone does not tell: local sandboxes also set it and may refuse both.
private let isGitHubActions = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"

/// Some sandboxes refuse a PTY.
let hasPTY: Bool = {
    if isGitHubActions { return true }
    let master = posix_openpt(O_RDWR | O_NOCTTY)
    if master >= 0 { close(master) }
    return master >= 0
}()

/// What a real shell prints and the folders of this Mac never enter a macro: Swift Testing writes the values it compares
/// in the log. Only the result and a code of ours do.
private func check(_ passed: Bool, _ code: Comment, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(passed, code, sourceLocation: sourceLocation)
}

/// The output between two markers, or `nil` when either is missing.
private func output(in text: String, from start: String, to end: String) -> String? {
    guard let first = text.range(of: start, options: .backwards),
          let last = text.range(of: end, range: first.upperBound..<text.endIndex)
    else { return nil }
    return text[first.upperBound..<last.lowerBound]
        .replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// What the shells of these tests show when they are ready for a command. The echo of the line that sets it is broken by
/// quotes.
private let prompt = "ready> "

/// Whether the prompt came back after the marker. Until then the shell is still changing the modes of the terminal.
private func isReady(_ text: String, after end: String) -> Bool {
    guard let last = text.range(of: end, options: .backwards) else { return false }
    return text[last.upperBound...].contains(prompt)
}

private final class Marker {}

/// The real `nexo-service` binary, detached, with a temporary base.
final class RealService {
    let base: URL
    private(set) var pid: pid_t = 0
    private var reaped = false

    static let executable: URL? = {
        var folder = Bundle(for: Marker.self).bundleURL
        for _ in 0..<5 {
            let candidate = folder.appending(path: "nexo-service")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            folder.deleteLastPathComponent()
        }
        return nil
    }()

    /// `channels` are the service ends, which reach it as descriptors 3, 4...
    init(channels: [Int32] = [], options: [String] = [], environment: [String: String] = [:]) throws {
        // Short, because the path of a Unix socket has at most 103 bytes.
        base = URL(filePath: "/tmp/nx-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let executable = try #require(Self.executable).path
        var arguments = [executable]
        if !channels.isEmpty {
            arguments += ["--descriptors", (0..<channels.count).map { String(3 + $0) }.joined(separator: ",")]
            arguments += options + ["--shell", "/bin/zsh", "-f"]
        }
        var environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        environment["NEXO_HOME"] = base.path
        var c = arguments.map { strdup($0) } + [nil]
        var a = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (c + a).forEach { free($0) } }
        let started = nexo_spawn_detached(executable, &c, &a, channels, Int32(channels.count), &pid) == 0
        try #require(started)
        channels.forEach { close($0) }
    }

    /// True when the service process has exited.
    func hasExited() -> Bool {
        if !reaped { reaped = waitpid(pid, nil, WNOHANG) == pid }
        return reaped
    }

    deinit {
        // Once reaped, the number may belong to another process. And zero would be the tests' own group.
        if pid > 0, !hasExited() {
            kill(pid, SIGKILL)
            waitpid(pid, nil, 0)
        }
        try? FileManager.default.removeItem(at: base)
    }
}

/// The window side of one channel, with everything that arrived through it.
struct Session {
    let client: NexoClient
    let inbox: Inbox

    init(_ descriptor: Int32) {
        let inbox = Inbox()
        self.inbox = inbox
        client = NexoClient(channel: Channel(descriptor: descriptor, inputLimit: Frame.serviceToWindowLimit)) {
            await inbox.receive($0)
        }
    }

    func attach(_ id: TerminalID) async throws {
        _ = try await client.request(.attach(id), as: Done.self)
    }

    func sendInput(_ id: TerminalID, _ text: String) {
        client.sendInput(id, Data(text.utf8))
    }

    func text(_ id: TerminalID) async -> String {
        await inbox.text[id] ?? ""
    }

    func saw(_ id: TerminalID, _ fragment: String) async -> Bool {
        await waitUntil { await text(id).contains(fragment) }
    }

    /// Runs and returns the output between two markers, which do not appear whole in the command echo. Waits for the
    /// prompt, so that the next command is not typed while this one is still ending.
    func run(_ id: TerminalID, _ command: String) async throws -> String {
        let n = Int.random(in: 1000...9999)
        sendInput(id, "echo sta''rt-\(n); \(command); echo e''nd-\(n)\n")
        try #require(await waitUntil { isReady(await text(id), after: "end-\(n)") })
        let found = output(in: await text(id), from: "start-\(n)\r\n", to: "end-\(n)")
        let hasMarkers = found != nil
        try #require(hasMarkers, "output-without-markers")
        return found ?? ""
    }
}

private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: hasPTY, "the system refused to open a PTY"))
struct RealServiceTests {
    private func service() throws -> (RealService, Session, Session) {
        let (window1, service1) = try socketPair()
        let (window2, service2) = try socketPair()
        let service = try RealService(channels: [service1, service2], environment: ["SERVICE_ONLY": "do-not-inherit"])
        return (service, Session(window1), Session(window2))
    }

    /// Opens and waits for a prompt the test recognizes. Not in the home folder, which would show in the states compared.
    private func open(_ session: Session, folder: String = "/") async throws -> TerminalState {
        let id = TerminalID()
        let state = try await session.client.request(.open(id: id, folder: folder, grid: defaultGrid), as: TerminalState.self)
        try await session.attach(id)
        session.sendInput(id, "PS1='rea''dy> '\n")
        try #require(await session.saw(id, prompt))
        return state
    }

    private func close(_ session: Session, _ id: TerminalID, evenIfRunning: Bool) async throws -> CloseResult {
        try await session.client.request(.close(id, evenIfRunning: evenIfRunning), as: CloseResult.self)
    }

    /// Runs the command and waits until `program` is in the foreground. It only looks: asking to close would end
    /// the terminal whenever the shell had not launched the program yet.
    private func makeBusy(_ session: Session, _ id: TerminalID, _ command: String, with program: String) async throws {
        session.sendInput(id, command + "\n")
        try #require(await waitUntil {
            try await session.client.request(.list, as: [TerminalState].self).contains { $0.id == id && $0.program == program }
        })
    }

    @Test func `closing the window preserves process, variable, folder, history and counting`() async throws {
        let (service, first, second) = try service()
        let a = try await open(first), b = try await open(first)
        first.sendInput(a.id, "MARK=blue42; cd /private/tmp; for i in {1..6000}; do echo hist-$i; done\n")
        try #require(await first.saw(a.id, "hist-6000\r\n"))
        first.sendInput(b.id, "i=0; while true; do i=$((i+1)); echo count-$i; sleep 0.1; done\n")
        try #require(await first.saw(b.id, "count-5\r\n"))
        let counted = numbers(await first.text(b.id))
        let before = try #require(counted.last)

        first.client.close()
        // Longer than the time the service waits while idle.
        try await Task.sleep(for: .seconds(6))

        let alive = try await second.client.request(.list, as: [TerminalState].self)
        #expect(alive.map(\.pid) == [a.pid, b.pid])
        #expect(alive.map(\.grid) == [defaultGrid, defaultGrid])
        #expect(alive.first?.folder == "/private/tmp")

        try await second.attach(b.id)
        try #require(await second.saw(b.id, "count-\(before + 30)\r\n"))
        let counting = numbers(await second.text(b.id))
        #expect(counting == Array(counting[0]...(counting[0] + counting.count - 1)))

        try await second.attach(a.id)
        try #require(await second.saw(a.id, "hist-6000"))
        let history = await second.text(a.id).components(separatedBy: "\r\n")
        check(history.contains("hist-1500") && !history.contains("hist-1"), "history-range")
        check(history.count <= historyLines + defaultGrid.rows, "history-length")
        check(try await second.run(a.id, "echo $MARK $$ $PWD") == "blue42 \(a.pid) /private/tmp", "same-shell")
        withExtendedLifetime(service) {}
    }

    private func numbers(_ text: String) -> [Int] {
        text.matches(of: /count-(\d+)\r\n/).compactMap { Int($0.1) }
    }

    @Test func `login shell with a clean environment, no service descriptors and isolated`() async throws {
        let (service, window, _) = try service()
        let home = NSHomeDirectory()
        let a = try await open(window, folder: home), b = try await open(window)

        check(try await window.run(a.id, "echo só-em-A-ação") == "só-em-A-ação", "accents")
        check(try await window.run(a.id, "pwd -P") == URL(filePath: home).resolvingSymlinksInPath().path, "home-folder")
        check(try await window.run(a.id, "stty size") == "13 62", "grid")
        // The code tells a shell that is not a login one from an answer that did not arrive as printed.
        let login = try await window.run(a.id, "[[ -o login ]] && echo login || echo plain")
        check(login == "login", login == "plain" ? "not-a-login-shell" : login.isEmpty ? "login-no-answer" : "login-other-text")
        for (name, value) in ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "Nexo", "SERVICE_ONLY": ""] {
            check(try await window.run(a.id, "echo $\(name)") == value, "variable-\(name)")
        }
        for name in ["HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "LANG"] {
            check(try await window.run(a.id, "[[ -n $\(name) ]] && echo present") == "present", "variable-\(name)")
        }
        check(try await window.run(a.id, "echo x >&3").contains("bad file descriptor"), "closed-descriptor")

        try await makeBusy(window, a.id, "sleep 30", with: "sleep")
        window.sendInput(a.id, "\u{03}")
        #expect(try await waitUntil(.seconds(2)) {
            try await window.client.request(.list, as: [TerminalState].self).map(\.program) == [nil, nil]
        })
        check(await !window.text(b.id).contains("só-em-A-ação"), "isolated")
        withExtendedLifetime(service) {}
    }

    @Test func `closing asks only with a program in the foreground and ends everything`() async throws {
        let (service, window, _) = try service()
        let idle = try await open(window), background = try await open(window)
        let busy = try await open(window), stubborn = try await open(window), other = try await open(window)

        _ = try await window.run(background.id, "sleep 300 &")
        #expect(try await close(window, idle.id, evenIfRunning: false) == .closed)
        #expect(try await close(window, background.id, evenIfRunning: false) == .closed)

        try await makeBusy(window, busy.id, "cd /private/tmp; sleep 300", with: "sleep")
        #expect(try await close(window, busy.id, evenIfRunning: false) == .busy(program: "sleep", folder: "/private/tmp"))
        #expect(isAlive(busy.pid))
        #expect(try await close(window, busy.id, evenIfRunning: true) == .closed)

        // Ignores SIGHUP and prints its own PID.
        window.sendInput(stubborn.id, "/bin/sh -c 'trap \"\" HUP; echo pid-$$-; while :; do sleep 0.2; done'\n")
        try #require(await waitUntil { await window.text(stubborn.id).contains(/pid-\d+-/) })
        let printed = await window.text(stubborn.id).firstMatch(of: /pid-(\d+)-/).flatMap { Int32($0.1) }
        let pid = try #require(printed)
        #expect(try await close(window, stubborn.id, evenIfRunning: true) == .closed)
        #expect(isAlive(pid))
        #expect(await waitUntil(.seconds(4)) { !isAlive(pid) })

        #expect(await waitUntil { [idle, background, busy, stubborn].allSatisfy { !isAlive($0.pid) } })
        #expect(try await window.client.request(.list, as: [TerminalState].self).map(\.pid) == [other.pid])

        window.sendInput(other.id, "exit\n")
        #expect(await waitUntil { await window.inbox.events.contains(.ended(other.id)) })
        withExtendedLifetime(service) {}
    }

    @Test func `changing the theme changes the responses without touching the process`() async throws {
        let (service, window, second) = try service()
        _ = try await window.client.request(.appearance(light), as: Done.self)
        let state = try await open(window)
        // Reads the terminal's response up to the BEL and prints it without the controls.
        let query = "stty -echo -icanon; printf '\\e]11;?\\a'; read -r -d $'\\a' r; stty echo icanon; echo ${r#*;}"
        check(try await window.run(state.id, query) == "rgb:ffff/ffff/ffff", "light-background")
        _ = try await window.client.request(.appearance(dark), as: Done.self)
        check(try await window.run(state.id, query) == "rgb:1c1c/1d1d/2020", "dark-background")

        window.client.close()
        try await second.attach(state.id)
        check(try await second.run(state.id, "echo $$ $(stty size)") == "\(state.pid) 13 62", "same-shell")
        withExtendedLifetime(service) {}
    }

    @Test func `a stalled window does not block the program and recovers through a snapshot`() async throws {
        let (window1, service1) = try socketPair()
        let (window2, service2) = try socketPair()
        let service = try RealService(channels: [service1, service2])
        let active = Session(window1)
        let state = try await open(active)
        try await attachWithoutReading(window2, state.id)

        active.sendInput(state.id, "yes 0123456789012345678901234567890 | head -c 20971520; echo; echo END''-20MIB\n")
        try #require(await waitUntil(.seconds(60)) { await active.text(state.id).suffix(400).contains("END-20MIB") })

        let stalled = Channel(descriptor: window2, inputLimit: Frame.serviceToWindowLimit)
        #expect(try await stalled.next()?.kind == .control)
        #expect(try await stalled.next()?.kind == .snapshot)
        var snapshots = 0, last = "", lastKind = Frame.Kind.output
        while !last.contains("END-20MIB") {
            let frame = try #require(try await stalled.next())
            guard let (_, bytes) = frame.terminal else { continue }
            if frame.kind == .snapshot { snapshots += 1 }
            last = String(decoding: bytes.suffix(400), as: UTF8.self)
            lastKind = frame.kind
        }
        #expect(snapshots == 1)
        #expect(lastKind == .snapshot)
        #expect(try await active.client.request(.list, as: [TerminalState].self).map(\.pid) == [state.pid])
        stalled.close()
        withExtendedLifetime(service) {}
    }

    @Test(arguments: ["/does/not/exist/zsh", "/etc/hosts"])
    func `a shell that fails to open is an error, not a terminal`(path: String) async throws {
        let core = ServiceCore(shell: { UserShell(path: path, environment: [:]) }, power: FakePower())
        let (windowSide, serviceSide) = try socketPair()
        let channel = Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)
        Task { await core.serve(channel) }
        let window = Session(windowSide)
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await window.client.request(.open(id: TerminalID(), folder: "/", grid: defaultGrid), as: TerminalState.self)
        }
        #expect(try await window.client.request(.list, as: [TerminalState].self).isEmpty)
        window.client.close()
    }
}

/// What one PTY delivered, seen on the queue that reads it.
private final class PTYOutput: @unchecked Sendable {
    let queue = DispatchQueue(label: "nexo.test.pty")
    let process: PTYProcess
    private var bytes = Data()
    private var chunks = 0
    private var arrivedAt = ContinuousClock.now
    private var finished = false

    /// Runs one program instead of the shell.
    init(_ path: String, _ options: [String] = []) throws {
        var shell = UserShell(path: path, environment: ["PATH": "/usr/bin:/bin"])
        shell.options = options
        process = try PTYProcess(shell: shell, folder: "/", grid: defaultGrid, queue: queue)
        queue.sync {
            process.monitor(
                onOutput: { [weak self] in self?.receive($0) },
                onFinish: { [weak self] in self?.finished = true }
            )
        }
    }

    /// What comes after the end is lost, as it is in the service.
    private func receive(_ chunk: Data) {
        guard !finished else { return }
        bytes += chunk
        chunks += 1
        arrivedAt = .now
    }

    var state: (bytes: Data, chunks: Int, arrivedAt: ContinuousClock.Instant, finished: Bool) {
        queue.sync { (bytes, chunks, arrivedAt, finished) }
    }

    /// Only inside a block of `queue`.
    var countOnQueue: Int { chunks }

    /// Closes and waits for the program to exit. How many chunks there were when closing.
    func close() async throws -> Int {
        let atClose = queue.sync {
            process.terminate()
            return chunks
        }
        try #require(await waitUntil { state.finished })
        return atClose
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: hasPTY, "the system refused to open a PTY"))
struct PTYOutputTests {
    /// The program exits right after the last line, which is then still waiting to go out.
    /// Without `onlcr`, because macOS itself repeats the `\r` of some lines when the reader falls behind.
    @Test func `output in small pieces arrives whole, in order and before the end, in few chunks`() async throws {
        let startedAt = ContinuousClock.now
        let output = try PTYOutput("/bin/zsh", ["-f", "-c", "stty -onlcr; for i in {1..20000}; do echo $i; done"])
        try #require(await waitUntil { output.state.finished })
        let state = output.state
        let isWhole = state.bytes == Data((1...20000).map { "\($0)\n" }.joined().utf8)
        check(isWhole, "whole-output")
        // One for each 2 ms and each 4 KB, or 32 after 8 ms of quiet. By the clock, because a busy Mac takes longer.
        let bursts = (state.arrivedAt - startedAt) / .milliseconds(8) + 1
        #expect(Double(state.chunks) < bursts * 32 + Double(state.bytes.count >> 12))
        #expect(state.chunks < 20_000 / 4)
    }

    /// A key that waited for the others would take the 2 ms every time. A busy Mac only takes longer at times.
    @Test func `the echo of a key does not wait`() async throws {
        let output = try PTYOutput("/bin/cat")
        let wasImmediate = await waitUntil {
            let before = output.state.chunks
            let typedAt = ContinuousClock.now
            output.queue.sync { output.process.send(Data("a".utf8)) }
            guard await waitUntil(.seconds(5), { output.state.chunks > before }) else { return false }
            return output.state.arrivedAt - typedAt < .microseconds(1500)
        }
        #expect(wasImmediate)
        _ = try await output.close()
    }

    @Test func `what was read before a resize goes out before it, and nothing goes out after closing`() async throws {
        let output = try PTYOutput("/usr/bin/yes")
        // There may be nothing waiting at one moment, but not at all of them.
        let wentOutBefore = await waitUntil {
            output.queue.sync {
                let before = output.countOnQueue
                output.process.resize(defaultGrid)
                return output.countOnQueue > before
            }
        }
        #expect(wentOutBefore)
        let atClose = try await output.close()
        #expect(output.state.chunks == atClose)
    }
}

@Suite struct DiagnosticsTests {
    @Test func `output without its markers is nothing, and not everything the shell printed`() {
        #expect(output(in: "start-1\r\none\r\ntwo\r\nend-1\r\n", from: "start-1\r\n", to: "end-1") == "one\ntwo")
        for text in ["loose-text end-1", "start-1\r\nloose-text", "end-1 start-1\r\nloose-text", ""] {
            let isNothing = output(in: text, from: "start-1\r\n", to: "end-1") == nil
            #expect(isNothing)
        }
    }

    @Test func `a command is over only when the prompt comes back after its marker`() {
        #expect(isReady("ready> echo e''nd-1\r\none\r\nend-1\r\n\u{1B}[Jready> ", after: "end-1"))
        for text in ["ready> echo e''nd-1\r\none\r\nend-1\r\n", "ready> echo e''nd-1\r\n", "end-2\r\nready> ", ""] {
            #expect(!isReady(text, after: "end-1"))
        }
    }

    @Test func `a failed check writes its code and none of the values`() {
        let actual = "printed-value", expected = "wanted-value"
        let safe = diagnostic { check(actual == expected, "some-code") }
        #expect(safe.contains("some-code") && !safe.contains(actual) && !safe.contains(expected))
        // The macro alone keeps them, so the line above would notice.
        let unsafe = diagnostic { #expect(actual == expected) }
        #expect(unsafe.contains(actual))
    }

    /// Everything a failure records, including the values the macro kept.
    private func diagnostic(of failure: () -> Void) -> String {
        let text = Mutex("")
        withKnownIssue {
            failure()
        } matching: { issue in
            text.withLock { _ = dump(issue, to: &$0) }
            return true
        }
        return text.withLock { $0 }
    }
}

@Suite(.serialized, .timeLimit(.minutes(2))) struct SocketTests {
    private static let isSupported: Bool = {
        if isGitHubActions { return true }
        let address = ServiceAddress(base: URL(filePath: "/tmp/nx-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory))
        defer { try? FileManager.default.removeItem(at: address.base) }
        guard (try? address.prepareFolder()) != nil, let descriptor = try? address.startListening() else { return false }
        close(descriptor)
        return true
    }()

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    @Test(.enabled(if: isSupported, "the system refused the Unix socket"))
    func `a single service per user, in a closed folder, which exits when idle`() async throws {
        let service = try RealService()
        let address = ServiceAddress(base: service.base)
        #expect(await waitUntil { (try? address.connect()).map { close($0) } != nil })
        #expect(try permissions(address.base) == 0o700)
        #expect(try permissions(address.folder) == 0o700)
        #expect(try permissions(address.socketFile) == 0o600)
        #expect(try permissions(address.lockFile) == 0o600)

        // Launching a second service on the same base finds the first one.
        let launcher = ServiceLauncher(address: address, executable: try #require(RealService.executable))
        let channel = try await launcher.connect()
        #expect(!service.hasExited())
        channel.close()
        #expect(await waitUntil(.seconds(9)) { service.hasExited() })
    }

    @Test func `the detached service serves inherited channels and exits when all of them close`() async throws {
        let (window1, service1) = try socketPair()
        let (window2, service2) = try socketPair()
        let service = try RealService(channels: [service1, service2])
        let first = Session(window1), second = Session(window2)
        #expect(getsid(service.pid) == service.pid)
        #expect(try await first.client.hello() == HelloResponse(version: 3, terminals: []))
        first.client.close()
        #expect(try await second.client.request(.list, as: [TerminalState].self).isEmpty)
        second.client.close()
        #expect(await waitUntil(.seconds(9)) { service.hasExited() })
        // With inherited channels it does not use the service folder.
        #expect(!FileManager.default.fileExists(atPath: service.base.path))
    }

    @Test func `the service folder loses access for others`() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let address = ServiceAddress(base: base)
        try address.prepareFolder()
        #expect(try permissions(base) == 0o700)
        #expect(try permissions(address.folder) == 0o700)
    }

    @Test func `someone who does not own the connection is recognized`() throws {
        let (a, b) = try socketPair()
        defer { close(a); close(b) }
        #expect(ServiceAddress.isSameUser(a))
        #expect(!ServiceAddress.isSameUser(-1))
    }
}
