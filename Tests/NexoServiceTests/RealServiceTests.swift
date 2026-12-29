import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import NexoStorage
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

private let lastMark = Atomic(1000)

/// The number in the markers of one command. It never repeats: with a repeated one, the end of the earlier command would
/// pass for the end of this one, and its output for the answer. Four digits, so that a marker fits the narrowest grid.
private func nextMark() -> Int { lastMark.add(1, ordering: .relaxed).newValue }

/// The real `nexo-service` binary, detached, with a temporary base.
final class RealService {
    let base: URL
    private(set) var pid: pid_t = 0
    private var reaped = false
    private let ownsBase: Bool

    static let executable = builtProgram("nexo-service")

    /// `channels` are the service ends, which reach it as descriptors 3, 4... With a `store`, the terminals are kept there,
    /// and it outlives this service.
    init(
        executable: URL? = RealService.executable, channels: [Int32] = [], store: URL? = nil, options: [String] = [],
        trusting window: CodeHash? = nil, environment: [String: String] = [:], shell: [String] = ["/bin/zsh", "-f"]
    ) throws {
        ownsBase = store == nil
        // Short, because the path of a Unix socket has at most 103 bytes.
        base = store ?? TestFolder.newForSocket()
        let executable = try #require(executable).path
        var arguments = [executable]
        if !channels.isEmpty {
            arguments += ["--descriptors", (0..<channels.count).map { String(3 + $0) }.joined(separator: ",")]
            if store != nil { arguments.append("--store") }
            arguments += options + ["--shell"] + shell
        } else if let window {
            arguments += ["--trust", window.hex]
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
        if ownsBase { try? FileManager.default.removeItem(at: base) }
    }
}

/// The window side of one channel, with everything that arrived through it.
struct Connection {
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
        _ = try await client.request(.attach(id), as: TerminalState.self)
    }

    func sendInput(_ id: TerminalID, _ text: String) {
        client.sendInput(id, Data(text.utf8))
    }

    /// macOS, without Nexo, repeats the carriage return of some lines when whoever reads the terminal falls behind.
    func text(_ id: TerminalID) async -> String {
        (await inbox.text[id] ?? "").replacingOccurrences(of: "\r\r\n", with: "\r\n")
    }

    func saw(_ id: TerminalID, _ fragment: String) async -> Bool {
        await waitUntil { await text(id).contains(fragment) }
    }

    /// Every new shell needs it before `run`, also the one of a restored terminal: the prompt belongs to the shell, and the
    /// text before `mark` may still show the one of the previous shell.
    func setPrompt(_ id: TerminalID, after mark: String? = nil) async throws {
        sendInput(id, "PS1='rea''dy> '\n")
        try #require(await waitUntil {
            let text = await self.text(id)
            return mark.map { isReady(text, after: $0) } ?? text.contains(prompt)
        })
    }

    /// Runs and returns the output between two markers, which do not appear whole in the command echo. Waits for the
    /// prompt, so that the next command is not typed while this one is still ending.
    func run(_ id: TerminalID, _ command: String) async throws -> String {
        let n = nextMark()
        sendInput(id, "echo sta''rt-\(n); \(command); echo e''nd-\(n)\n")
        try #require(await waitUntil { isReady(await text(id), after: "end-\(n)") })
        let found = output(in: await text(id), from: "start-\(n)\r\n", to: "end-\(n)")
        let hasMarkers = found != nil
        try #require(hasMarkers, "output-without-markers")
        return found ?? ""
    }
}

private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

/// The group in the foreground of the terminal of this shell, as the system tells it. `nil` when it does not.
private func foregroundGroup(of shell: pid_t) -> pid_t? {
    var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, shell]
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&query, UInt32(query.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_tpgid
}

/// The files that run in the foreground of the terminal of this shell. Nexo has no say in it: these are what its names are
/// compared with.
private func foregroundExecutables(of shell: pid_t) -> [String] {
    guard let group = foregroundGroup(of: shell), group > 0 else { return [] }
    var members = [pid_t](repeating: 0, count: 256)
    let count = nexo_group_members(group, &members, Int32(members.count))
    return members.prefix(Int(max(count, 0))).map { pid in
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return "" }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }.sorted()
}

@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: hasPTY, "the system refused to open a PTY"))
struct RealServiceTests {
    private func service() throws -> (RealService, Connection, Connection) {
        let (window1, service1) = try socketPair()
        let (window2, service2) = try socketPair()
        let service = try RealService(channels: [service1, service2], environment: ["SERVICE_ONLY": "do-not-inherit"])
        return (service, Connection(window1), Connection(window2))
    }

    /// Opens and waits for a prompt the test recognizes. Not in the home folder, which would show in the states compared.
    private func open(_ session: Connection, folder: String = "/", grid: Grid = defaultGrid) async throws -> TerminalState {
        let id = TerminalID()
        let state = try await session.client.request(
            .open(id: id, project: UUID(), folder: folder, expectedBranch: nil, grid: grid), as: TerminalState.self
        )
        try await session.attach(id)
        try await session.setPrompt(id)
        return state
    }

    private func close(_ session: Connection, _ id: TerminalID, evenIfRunning: Bool) async throws -> CloseResult {
        try await session.client.request(.close(id, evenIfRunning: evenIfRunning), as: CloseResult.self)
    }

    /// Runs the command and waits until `program` is in the foreground. It only looks: asking to close would end
    /// the terminal whenever the shell had not launched the program yet.
    private func makeBusy(_ session: Connection, _ id: TerminalID, _ command: String, with program: String) async throws {
        session.sendInput(id, command + "\n")
        try #require(await waitUntil {
            try await session.client.request(.list, as: Session.self).terminals.contains { $0.id == id && $0.program == program }
        })
    }

    @Test func `closing the window preserves process, variable, folder, history and counting`() async throws {
        let (service, first, second) = try service()
        let a = try await open(first), b = try await open(first)
        first.sendInput(a.id, "MARK=blue42; cd /private/tmp; for i in {1..6000}; do echo hist-$i; done\n")
        guard await first.saw(a.id, "hist-6000\r\n") else {
            let missing = whatIsMissing(in: await first.text(a.id)), snapshots = await first.inbox.snapshots[a.id] ?? 0
            Issue.record("history-\(missing)-snapshots-\(snapshots)")
            return
        }
        first.sendInput(b.id, "i=0; while true; do i=$((i+1)); echo count-$i; sleep 0.1; done\n")
        try #require(await first.saw(b.id, "count-5\r\n"))
        let counted = numbers(await first.text(b.id))
        let before = try #require(counted.last)

        first.client.close()
        // Longer than the time the service waits while idle.
        try await Task.sleep(for: .seconds(6))

        let alive = try await second.client.request(.list, as: Session.self).terminals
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

    /// Why the last line of the counting did not show, as a code: the text itself never goes to the log. It tells a command
    /// that never reached the shell from output that was lost and from a shell that is still printing.
    private func whatIsMissing(in text: String) -> String {
        guard text.contains("MARK=blue42") else { return "command-not-echoed" }
        let lines = text.matches(of: /hist-(\d+)\r\n/).compactMap { Int($0.1) }
        guard let last = lines.last else { return "no-line" }
        if last == 6000 { return "late" }
        if text.contains("hist-6000") { return "other-line-ending" }
        let end = isReady(text, after: "hist-\(last)\r\n") ? "shell-ready" : "shell-not-ready"
        return "stopped-at-\(last)-with-\(lines.count)-lines-\(end)"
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
            try await window.client.request(.list, as: Session.self).terminals.map(\.program) == [nil, nil]
        })
        check(await !window.text(b.id).contains("só-em-A-ação"), "isolated")
        withExtendedLifetime(service) {}
    }

    @Test func `closing asks only with a program running and ends everything`() async throws {
        let (service, window, _) = try service()
        let idle = try await open(window), background = try await open(window)
        let busy = try await open(window), stubborn = try await open(window), other = try await open(window)

        _ = try await window.run(background.id, "sleep 300 &")
        #expect(try await close(window, idle.id, evenIfRunning: false) == .closed)
        try await expectBusy(window, background.id, with: "sleep")
        #expect(try await close(window, background.id, evenIfRunning: true) == .closed)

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
        #expect(try await window.client.request(.list, as: Session.self).terminals.map(\.pid) == [other.pid])

        window.sendInput(other.id, "exit\n")
        #expect(await waitUntil { await window.inbox.events.contains(.ended(other.id)) })
        withExtendedLifetime(service) {}
    }

    /// Asks to close until the answer has this name: right after the shell launches it, a program still has the name of the
    /// shell. Only for a terminal that has something running already, or it would be closed.
    private func expectBusy(_ session: Connection, _ id: TerminalID, with program: String) async throws {
        #expect(try await waitUntil {
            try await close(session, id, evenIfRunning: false) == .busy(program: program, folder: "/")
        })
    }

    /// Kills each of these process groups.
    private func end(_ jobs: Set<pid_t>?) throws {
        let jobs = try #require(jobs)
        for group in jobs where group > 1 { kill(-group, SIGKILL) }
    }

    @Test func `whatever the person left running brings a question, however it was left`() async throws {
        let (service, window, _) = try service()
        var states: [TerminalState] = []
        // When this fails, nothing of the test stays in the Mac.
        defer { for state in states { nexo_signal_session(state.pid, SIGKILL) } }
        // The second one does what `nohup` does.
        for command in [
            "sleep 300 &", "(trap '' HUP; exec sleep 300) &", "sleep 300 & disown", "sleep 300 &!", "sleep 300 | cat &",
        ] {
            let state = try await open(window)
            states.append(state)
            _ = try await window.run(state.id, command)
        }
        let suspended = try await open(window)
        states.append(suspended)
        try await makeBusy(window, suspended.id, "sleep 300", with: "sleep")
        window.sendInput(suspended.id, "\u{1A}")
        let idle = try await open(window)
        // In front there is only the shell, and the header shows nothing else.
        #expect(try await waitUntil {
            try await window.client.request(.list, as: Session.self).terminals.allSatisfy { $0.program == nil }
        })

        for state in states { try await expectBusy(window, state.id, with: "sleep") }
        let running = states.map { RunningProgram(id: $0.id, program: "sleep", folder: "/") }
        #expect(try await window.client.request(.quit(confirmed: []), as: QuitResult.self) == .busy(running))
        // One that the person did not see in the question is enough to ask again.
        let most = Request.quit(confirmed: states.dropLast().map(\.id))
        #expect(try await window.client.request(most, as: QuitResult.self) == .busy(running))
        #expect((states + [idle]).allSatisfy { isAlive($0.pid) })

        // With the job over, there is nothing to ask.
        for state in states {
            try end(Foreground.jobs(of: state.pid))
            #expect(await waitUntil { Foreground.jobs(of: state.pid) == [] })
            #expect(try await close(window, state.id, evenIfRunning: false) == .closed)
        }
        #expect(try await window.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        #expect(await waitUntil { service.hasExited() })
    }

    /// What the shell or its prompt keeps alive would bring the question every time.
    @Test func `a helper of the shell brings no question`() async throws {
        let (service, window, _) = try service()
        for command in [
            // As the prompts of powerlevel10k leave theirs: who started it has exited.
            "exec {fd}< <(exec 0</dev/null 2>/dev/null; sleep 300 & exec true)", "(sleep 300 </dev/null >/dev/null 2>&1 &)",
            // As zsh-async does: in a terminal, and so a session, of its own.
            "zmodload zsh/zpty; zpty -b helper sleep 300",
        ] {
            let state = try await open(window)
            defer { nexo_signal_session(state.pid, SIGKILL) }
            _ = try await window.run(state.id, command)
            // It is there, and Nexo knows. The first one is no helper until who started it exits.
            #expect(await waitUntil { Foreground.jobs(of: state.pid) == [] && nexo_shell_has_programs(state.pid) == 1 })
            #expect(try await close(window, state.id, evenIfRunning: false) == .closed)
            // It ends with the terminal, and nothing of the test stays in the Mac.
            #expect(await waitUntil { nexo_shell_has_programs(state.pid) == 0 })
        }
        withExtendedLifetime(service) {}
    }

    @Test func `a program that takes the place of the shell counts as running, and another shell does not`() async throws {
        let (service, window, _) = try service()
        let replaced = try await open(window), other = try await open(window)
        try await makeBusy(window, replaced.id, "cd /private/tmp; exec sleep 300", with: "sleep")
        #expect(try await close(window, replaced.id, evenIfRunning: false) == .busy(program: "sleep", folder: "/private/tmp"))

        // A variable that is not exported does not survive the `exec`. What is typed while one shell takes the place of the
        // other may be lost, so it asks again.
        window.sendInput(other.id, "MARK=before; exec /bin/zsh -f\n")
        var isAnotherShell = false
        for _ in 0..<20 where !isAnotherShell {
            window.sendInput(other.id, "echo \"mark<$MARK>\"\n")
            isAnotherShell = await waitUntil(.seconds(1)) { await window.text(other.id).contains("mark<>") }
        }
        try #require(isAnotherShell)
        let running = RunningProgram(id: replaced.id, program: "sleep", folder: "/private/tmp")
        #expect(try await window.client.request(.quit(confirmed: []), as: QuitResult.self) == .busy([running]))
        #expect(isAlive(replaced.pid) && isAlive(other.pid))
        #expect(try await close(window, other.id, evenIfRunning: false) == .closed)
        #expect(try await close(window, replaced.id, evenIfRunning: true) == .closed)
        #expect(await waitUntil { !isAlive(replaced.pid) })
        withExtendedLifetime(service) {}
    }

    @Test func `alone in the place of the shell, a program keeps the service from ending by itself`() async throws {
        let (ended, notify) = AsyncStream.makeStream(of: Void.self)
        let hasEnded = Mutex(false)
        let core = ServiceCore(
            shell: {
                var shell = UserShell(path: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"])
                shell.options = ["-f"]
                return shell
            },
            timing: .init(quietLimit: .milliseconds(500), quietCheck: .milliseconds(50)),
            onFinish: { hasEnded.withLock { $0 = true }; notify.yield() }, power: FakePower()
        )
        let window = Connection(try connect(core))
        let replaced = try await open(window), brief = try await open(window), idle = try await open(window)
        try await makeBusy(window, replaced.id, "exec sleep 300", with: "sleep")
        try await makeBusy(window, brief.id, "sleep 2", with: "sleep")
        window.client.close()
        // The brief one is over after 2 s, and the limit after 500 ms more.
        try await Task.sleep(for: .seconds(4))
        #expect(!hasEnded.withLock { $0 } && isAlive(replaced.pid) && isAlive(idle.pid))

        kill(replaced.pid, SIGKILL)
        for await _ in ended { break }
        #expect(await waitUntil { !isAlive(idle.pid) })
    }

    /// The service in this process, with real shells.
    private func realShells(
        timing: ServiceCore.Timing = .init(), onFinish: @escaping @Sendable () -> Void = {}
    ) -> ServiceCore {
        ServiceCore(
            shell: {
                var shell = UserShell(path: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"])
                shell.options = ["-f"]
                return shell
            },
            timing: timing, onFinish: onFinish, power: FakePower()
        )
    }

    @Test func `another build does not end a real job that started after its hello`() async throws {
        let core = realShells()
        let window = Connection(try connect(core))
        let shell = try await open(window), replaced = try await open(window)
        defer { for state in [shell, replaced] { nexo_signal_session(state.pid, SIGKILL) } }
        // The first one was left by the shell, and now belongs to the program in its place.
        try await makeBusy(window, replaced.id, "sleep 301 & exec sleep 300", with: "sleep")
        #expect(Foreground.jobs(of: replaced.pid)?.count == 1)
        let before = await core.replacementSnapshot()
        #expect(before.terminals[shell.id]?.jobs == [] && before.terminals[replaced.id]?.jobs == [])

        _ = try await window.run(shell.id, "sleep 300 &")
        #expect(await core.endForReplacement(authorizedBy: { [before] }) == .notAuthorized)
        #expect(isAlive(shell.pid) && isAlive(replaced.pid))

        let after = await core.replacementSnapshot(), jobs = try #require(Foreground.jobs(of: shell.pid))
        #expect(jobs.count == 1 && after.terminals[shell.id]?.jobs == jobs)
        #expect(await core.endForReplacement(authorizedBy: { [after] }) == .ended)
        #expect(await waitUntil { !isAlive(shell.pid) && !isAlive(replaced.pid) })
    }

    @Test func `behind the shell, a job keeps the service from ending by itself, also suspended`() async throws {
        let hasEnded = Mutex(false)
        let core = realShells(
            timing: .init(quietLimit: .milliseconds(500), quietCheck: .milliseconds(50)),
            onFinish: { hasEnded.withLock { $0 = true } }
        )
        let window = Connection(try connect(core))
        let background = try await open(window), suspended = try await open(window)
        defer { for state in [background, suspended] { nexo_signal_session(state.pid, SIGKILL) } }
        _ = try await window.run(background.id, "sleep 300 &")
        try await makeBusy(window, suspended.id, "sleep 300", with: "sleep")
        window.sendInput(suspended.id, "\u{1A}")
        #expect(await waitUntil { foregroundGroup(of: suspended.pid) == suspended.pid })
        window.client.close()
        for state in [background, suspended] {
            try await Task.sleep(for: .seconds(2))
            #expect(!hasEnded.withLock { $0 } && isAlive(background.pid) && isAlive(suspended.pid))
            try end(Foreground.jobs(of: state.pid))
        }
        #expect(await waitUntil { hasEnded.withLock { $0 } })
        #expect(await waitUntil { !isAlive(background.pid) && !isAlive(suspended.pid) })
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
        let active = Connection(window1)
        let state = try await open(active)
        try await attachWithoutReading(window2, state.id)

        active.sendInput(state.id, "yes 0123456789012345678901234567890 | head -c 20971520; echo; echo END''-20MIB\n")
        try #require(await waitUntil(heavyTimeout) { await active.text(state.id).suffix(400).contains("END-20MIB") })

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
        #expect(try await active.client.request(.list, as: Session.self).terminals.map(\.pid) == [state.pid])
        stalled.close()
        withExtendedLifetime(service) {}
    }

    @Test func `the header follows the agents of the foreground, and no argument leaves the service`() async throws {
        let (service, window, _) = try service()
        let agents = try FakeAgents()
        let state = try await open(window), id = state.id
        window.sendInput(id, "PATH=\(agents.bin):$PATH\n")
        func reaches(_ agent: Agent?, _ program: String?) async -> Bool {
            await waitUntil(.seconds(3)) {
                await window.inbox.states(id).last.map { $0.agent == agent && $0.program == program } == true
            }
        }
        let argument = "--note=made-up-argument"
        /// What the links and the scripts of `FakeAgents` end up running.
        let claude = agents.folder + "/versions/2.1.356", node = agents.bin + "/node"
        let cases: [(command: String, executables: [String], agent: Agent?, program: String?)] = [
            ("claude \(argument)", [claude], .claudeCode, "Claude Code"),
            ("codex \(argument)", [node, agents.nativeCodex], .codex, "Codex"),
            ("agy \(argument)", [agents.bin + "/agy"], .antigravity, "Antigravity"),
            ("claude --child \(agents.nativeCodex)", [claude, agents.nativeCodex], .claudeCode, "Claude Code"),
            ("\(agents.folder)/alone/codex \(argument)", [node], nil, "codex"),
            ("npm \(argument)", [agents.bin + "/npm"], nil, "npm"), ("vim \(argument)", [agents.bin + "/vim"], nil, "vim"),
            ("claude-x \(argument)", [agents.bin + "/claude-x"], nil, "claude-x"),
            // Neither the text nor the title makes an agent.
            ("printf 'Claude Code\\e]0;Codex\\a'; sleep 30", ["/bin/sleep"], nil, "sleep"),
        ]
        /// A new executable takes as long as the machine needs to start, and `codex` is two of them. The 3 s of Nexo count
        /// from the moment the system has all of them there. This other limit only ends a test that is stuck.
        let arrival = Duration.seconds(60)
        for (index, (command, executables, agent, program)) in cases.enumerated() {
            window.sendInput(id, command + "\n")
            let expected = executables.sorted()
            let arrived = await waitUntil(arrival) { foregroundExecutables(of: state.pid) == expected }
            try #require(arrived, "processes-never-arrived-\(index)")
            let recognized = await reaches(agent, program)
            check(recognized, "recognized-late-\(index)")
            #expect(try await close(window, id, evenIfRunning: false) == .busy(program: program, folder: "/"))
            window.sendInput(id, "\u{03}")
            let left = await waitUntil(arrival) { foregroundGroup(of: state.pid) == state.pid }
            try #require(left, "processes-never-left-\(index)")
            let forgotten = await reaches(nil, nil)
            check(forgotten, "shell-recognized-late-\(index)")
        }

        _ = try await window.run(id, "claude \(argument) &")
        let background = try await window.client.request(.list, as: Session.self).terminals
        #expect(background.map(\.agent) == [nil] && background.map(\.program) == [nil])

        let told = "\(await window.inbox.events) \(background)"
        check(!told.contains("made-up-argument"), "argument-in-state")
        #expect(!FileManager.default.fileExists(atPath: service.base.path))
        #expect(try await close(window, id, evenIfRunning: true) == .closed)
        withExtendedLifetime((service, agents)) {}
    }

    @Test func `the branch follows cd and git switch`() async throws {
        let (service, window, _) = try service()
        let repositories = try TestRepositories()
        let nexo = try repositories.repository("nexo"), inside = try repositories.create("nexo/src")
        let docs = try repositories.create("docs"), worktree = repositories.folder + "/nexo-fix"
        try repositories.git(nexo, "worktree", "add", "--quiet", "-b", "fix/timeout", worktree)
        let id = try await open(window).id
        // The shell opens with a clean environment, so what isolates Git in the tests has to be typed.
        let isolation = TestRepositories.isolation.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        window.sendInput(id, "export \(isolation)\n")

        let steps: [(command: String, folder: String, branch: String?)] = [
            ("cd \(nexo)", nexo, "main"), ("git switch -c feature/login", nexo, "feature/login"), ("cd src", inside, "feature/login"),
            ("cd \(worktree)", worktree, "fix/timeout"), ("cd \(docs)", docs, nil),
        ]
        for (index, (command, folder, branch)) in steps.enumerated() {
            window.sendInput(id, command + "\n")
            // Git takes as long as the machine needs. The 3 s of Nexo count from the moment the branch is on the disk.
            if let branch { check(await waitUntil { LocalGit.readHead(of: folder) == branch }, "git-\(index)") }
            let arrived = await waitUntil(.seconds(3)) {
                await window.inbox.states(id).last.map { $0.folder == folder && $0.branch == branch } == true
            }
            check(arrived, "step-\(index)")
        }
        let allowed: [String: Set<String>] = [
            nexo: ["main", "feature/login"], inside: ["feature/login"], worktree: ["fix/timeout"],
        ]
        for state in await window.inbox.states(id) {
            if let branch = state.branch { check(allowed[state.folder]?.contains(branch) == true, "branch-of-another-folder") }
        }
        withExtendedLifetime(service) {}
    }

    @Test func `a terminal with the smallest grid survives the window`() async throws {
        let (service, first, second) = try service()
        let grid = Grid(columns: 11, rows: 1)
        let state = try await open(first, grid: grid)
        check(try await first.run(state.id, "X=42; stty size") == "1 11", "grid")
        first.client.close()
        #expect(try await second.client.request(.list, as: Session.self).terminals.map(\.grid) == [grid])
        try await second.attach(state.id)
        check(try await second.run(state.id, "echo $X $$") == "42 \(state.pid)", "same-shell")
        withExtendedLifetime(service) {}
    }

    /// With the output that used to end the service, and every shell with it.
    @Test func `the shells are the same after a terminal with wide characters shrinks and grows`() async throws {
        let (service, window, _) = try service()
        let a = try await open(window), b = try await open(window)
        for state in [a, b] { check(try await window.run(state.id, "echo $$") == "\(state.pid)", "pid-before") }

        let print = "printf '\\033[?2004h'; printf 'x%.0s' {1..62}; printf '漢%.0s' {1..31}"
        window.sendInput(a.id, print + "; read; printf '漢%s' a; read\n")
        try #require(await window.saw(a.id, String(repeating: "漢", count: 31)))
        _ = try await window.client.request(.resize(a.id, Grid(columns: 61, rows: 13)), as: TerminalState.self)
        window.sendInput(a.id, "\n")
        try #require(await window.saw(a.id, "漢a"))
        let grown = try await window.client.request(.resize(a.id, defaultGrid), as: TerminalState.self)
        #expect(grown.grid == defaultGrid)
        window.sendInput(a.id, "\n")

        for state in [a, b] { check(try await window.run(state.id, "echo $$") == "\(state.pid)", "pid-after") }
        #expect(try await window.client.request(.list, as: Session.self).terminals.map(\.pid) == [a.pid, b.pid])
        #expect(!service.hasExited())
    }

    @Test(arguments: ["/does/not/exist/zsh", "/etc/hosts"])
    func `a shell that fails to open is an error, not a terminal`(path: String) async throws {
        let core = ServiceCore(shell: { UserShell(path: path, environment: [:]) }, power: FakePower())
        let (windowSide, serviceSide) = try socketPair()
        let channel = Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)
        Task { await core.serve(channel) }
        let window = Connection(windowSide)
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await window.client.request(.open(id: TerminalID(), project: UUID(), folder: "/", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self)
        }
        #expect(try await window.client.request(.list, as: Session.self).terminals.isEmpty)
        window.client.close()
    }
}

/// The real binary that ends, and another one that finds its terminals.
@Suite(.serialized, .timeLimit(.minutes(5))) final class RealSessionTests {
    private let base = TestFolder.new()
    private var folder: URL { base.appending(path: "service", directoryHint: .isDirectory) }
    private var work: URL { base.appending(path: "work", directoryHint: .isDirectory) }

    init() throws {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private func start(shell: [String] = ["/bin/zsh", "-f"]) throws -> (RealService, Connection) {
        let (windowSide, serviceSide) = try socketPair()
        return (try RealService(channels: [serviceSide], store: base, shell: shell), Connection(windowSide))
    }

    private func open(_ window: Connection) async throws -> TerminalState {
        let request = Request.open(id: TerminalID(), project: UUID(), folder: work.path, expectedBranch: nil, grid: defaultGrid)
        let state = try await window.client.request(request, as: TerminalState.self)
        try await window.attach(state.id)
        try await window.setPrompt(state.id)
        return state
    }

    /// Runs a program that ignores SIGHUP, and returns its PID.
    private func startStubborn(_ window: Connection, _ id: TerminalID, ending: String = "") async throws -> pid_t {
        window.sendInput(id, "/bin/sh -c 'trap \"\" HUP; echo pid-$$-; while :; do sleep 0.2; done'\(ending)\n")
        try #require(await waitUntil { await window.text(id).contains(/pid-\d+-/) })
        let printed = await window.text(id).firstMatch(of: /pid-(\d+)-/).flatMap { Int32($0.1) }
        return try #require(printed)
    }

    private func savedText(_ id: TerminalID) -> String {
        let file = folder.appending(path: "text/\(id.value.uuidString.lowercased()).txt")
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), arguments: [SIGKILL, SIGTERM])
    func `when the service dies, the next one shows the text and a new shell in the same folder`(signal: Int32) async throws {
        let (first, window) = try start()
        let state = try await open(window), closed = try await open(window)
        _ = try await window.run(state.id, "mkdir api; cd api; echo line >> made.txt; echo befo''re-the-end")
        #expect(try await window.client.request(.close(closed.id, evenIfRunning: true), as: CloseResult.self) == .closed)
        let folder = try #require(try await window.client.request(.list, as: Session.self).terminals.first?.folder)
        // The first save takes 10 s. SIGTERM waits for nothing.
        if signal == SIGKILL {
            let isSaved = await waitUntil { self.savedText(state.id).contains("before-the-end\n") }
            try #require(isSaved, "first-save")
        }
        kill(first.pid, signal)
        #expect(await waitUntil(.seconds(3)) { first.hasExited() })
        check(savedText(state.id).contains("before-the-end\n"), "saved-text")

        let (second, again) = try start()
        let session = try await again.client.request(.list, as: Session.self)
        #expect(session.terminals.map(\.id) == [state.id])
        let restored = try #require(session.terminals.first)
        #expect(restored.pid != state.pid && restored.situation == .live && restored.grid == defaultGrid)
        check(restored.folder == folder, "same-folder")
        try await again.attach(state.id)
        try #require(await again.saw(state.id, "Sessão restaurada  ·  "))
        let text = await again.text(state.id)
        let end = text.range(of: "90mbefore-the-end")?.upperBound, mark = text.range(of: "── Sessão restaurada")?.lowerBound
        let isInOrder = end.flatMap { end in mark.map { end < $0 } } == true
        check(isInOrder, "gray-text-before-mark")
        try await again.setPrompt(state.id, after: "Sessão restaurada")
        check(try await again.run(state.id, "wc -l < made.txt; echo $PWD").hasSuffix(folder), "shell-folder")
        // The command that made the file did not run again.
        #expect(try String(contentsOf: work.appending(path: "api/made.txt"), encoding: .utf8) == "line\n")
        withExtendedLifetime(second) {}
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `the clear of the system, while the new shell opens, keeps the previous text`() async throws {
        let (first, window) = try start()
        let id = try await open(window).id
        _ = try await window.run(id, "echo befo''re-the-end")
        let isSaved = await waitUntil { self.savedText(id).contains("before-the-end\n") }
        try #require(isSaved, "first-save")
        kill(first.pid, SIGTERM)
        #expect(await waitUntil(.seconds(3)) { first.hasExited() })

        let (second, again) = try start(shell: ["/bin/zsh", "-f", "-c", "/usr/bin/clear; exec /bin/zsh -f"])
        _ = try await again.client.request(.list, as: Session.self)
        try await again.attach(id)
        try await again.setPrompt(id, after: "Sessão restaurada")
        /// The history and the screen of the window.
        func shown() async -> String {
            let screen = TerminalEmulator(grid: defaultGrid, palette: nil) { _ in }
            _ = screen.feed(Data((await again.inbox.text[id] ?? "").utf8))
            return String(decoding: screen.savedText(), as: UTF8.self)
        }
        let text = await shown()
        let end = text.range(of: "before-the-end\n")?.upperBound, mark = text.range(of: "── Sessão restaurada")?.lowerBound
        let isInOrder = end.flatMap { end in mark.map { end < $0 } } == true
        check(isInOrder, "previous-text-before-mark")

        // The person is at the prompt, and what is erased now is gone.
        let isErased = try await waitUntil {
            _ = try await again.run(id, "printf '\\e[H\\e[2J\\e[3J'")
            return await !shown().contains("before-the-end")
        }
        check(isErased, "erased-at-the-prompt")
        withExtendedLifetime(second) {}
    }

    /// The queue is held all along, so nothing else may read the terminal.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `what a shell printed before it reads keys is there after a drain`() throws {
        var shell = UserShell(path: "/bin/zsh", environment: [:])
        shell.options = ["-f", "-c", "printf before; /bin/stty -icanon; exec /bin/sleep 60"]
        let queue = DispatchQueue(label: "drain")
        let process = try PTYProcess(shell: shell, folder: "/", grid: defaultGrid, queue: queue)
        var output = Data()
        queue.sync {
            process.monitor(onOutput: { output += $0 }, onFinish: {})
            let limit = ContinuousClock.now + .seconds(60)
            while !process.readsKeys(), ContinuousClock.now < limit { usleep(1000) }
            #expect(process.readsKeys() && output.isEmpty)
            process.drain()
            #expect(output == Data("before".utf8))
            process.terminate()
        }
    }

    /// A worktree with any of them inside is not removed.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `the folder of everything a shell started is known, also of what opened another session`() async throws {
        var shell = UserShell(path: "/bin/zsh", environment: [:])
        // A child, one whose parent exited, and one with a session of its own.
        shell.options = ["-f", "-c", """
            (cd /usr; exec /bin/sleep 60) &
            (cd /sbin; /bin/sleep 60 &)
            (cd /bin; exec /usr/bin/perl -MPOSIX -e '$| = 1; POSIX::setsid() > 0 or exit 1; print "own-session"; sleep 30') &
            wait
            """]
        let queue = DispatchQueue(label: "folders"), process = try PTYProcess(shell: shell, folder: "/", grid: defaultGrid, queue: queue)
        defer { queue.sync { process.terminate() } }
        let output = Mutex(Data())
        queue.sync { process.monitor(onOutput: { bytes in output.withLock { $0 += bytes } }, onFinish: {}) }
        // Before that it would be found as any other child, and prove nothing.
        try #require(await waitUntil { output.withLock { String(decoding: $0, as: UTF8.self) }.contains("own-session") })
        let folders: Set = ["/", "/usr", "/sbin", "/bin"]
        #expect(await waitUntil { queue.sync { process.folders() } == folders })
        #expect(queue.sync { process.folders() } == folders)
    }

    /// The Trash of this process is a folder of the test, and the real service only finds what it left.
    @Test(arguments: [RemovalSite.Step.afterLeaving, .afterPointer, .beforeTrash])
    func `a real service puts back the worktree that a killed one was removing`(step: RemovalSite.Step) async throws {
        let base = TestFolder.newForSocket()
        defer { try? FileManager.default.removeItem(at: base) }
        var site = try await RemovalSite()
        site.service = base.path + "/service"
        try await killRemoval(of: site, at: step)
        #expect(try site.whole() == [.waiting])
        let service = try RealService(store: base)
        #expect(await waitUntil { site.journal.names().isEmpty })
        #expect(!service.hasExited())
        try await site.expectUntouched()
    }

    /// As `sudo` and `ssh` do: the terminal goes on giving whole lines, without showing them.
    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `a password typed in a real terminal is hidden for the window, and is kept nowhere`() async throws {
        let (service, window) = try start()
        let id = try await open(window).id
        func hides() async -> Bool { await window.inbox.states(id).last?.hidesInput == true }
        // Typing a command, or reading one line that shows, is not that.
        window.sendInput(id, "cat\n")
        window.sendInput(id, "sho''wn\n")
        try #require(await waitUntil { (try? await window.client.request(.list, as: Session.self).terminals.first?.program) == "cat" })
        window.sendInput(id, "\u{4}")
        // An editor takes each key as it comes.
        _ = try await window.run(id, "/bin/sh -c 'm=$(stty -g); stty raw -echo; sleep 3; stty $m'")
        #expect(await window.inbox.states(id).allSatisfy { !$0.hidesInput })

        window.sendInput(id, "/bin/sh -c 'stty -echo; printf Sen\"\"ha:; read -r x; stty echo; echo f\"\"im'\n")
        try #require(await window.saw(id, "Senha:"))
        #expect(await waitUntil(.milliseconds(500)) { await hides() })
        window.sendInput(id, "abc123\n")
        try #require(await window.saw(id, "fim"))
        #expect(await waitUntil(.milliseconds(500)) { await !hides() })

        // The program says nothing when it hides, nor when it stops. A file tells the test.
        window.sendInput(id, "/bin/sh -c 'sleep 1; stty -echo; : > on; sleep 4; stty echo; : > off; sleep 4'\n")
        for (file, value) in [("on", true), ("off", false)] {
            try #require(await waitUntil { FileManager.default.fileExists(atPath: self.work.appending(path: file).path) })
            #expect(await waitUntil(.milliseconds(2500)) { await hides() == value })
        }

        #expect(try await window.client.request(.quit(confirmed: [id]), as: QuitResult.self) == .ended)
        #expect(await waitUntil { service.hasExited() })
        let told = await window.inbox.events.map { "\($0)" }.joined(), text = await window.text(id)
        check(![told, text, savedText(id)].contains { $0.contains("abc123") }, "password-kept")
        check(savedText(id).contains("Senha:"), "saved-text")
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `quitting leaves no process behind within 3 seconds, not even the stubborn ones`() async throws {
        let (service, window) = try start()
        let idle = try await open(window), background = try await open(window)
        // The shell let go of it, and it is still a child of the shell.
        let stubborn = try await startStubborn(window, background.id, ending: " &!")
        #expect(nexo_shell_has_programs(background.pid) == 1)
        #expect(nexo_shell_has_programs(idle.pid) == 0)

        let start = SuspendingClock.now
        #expect(try await window.client.request(.quit(confirmed: [background.id]), as: QuitResult.self) == .ended)
        #expect(await waitUntil { service.hasExited() && [idle.pid, background.pid, stubborn].allSatisfy { !isAlive($0) } })
        #expect(SuspendingClock.now - start < .seconds(3))

        let (second, again) = try self.start()
        #expect(try await again.client.request(.list, as: Session.self).terminals.map(\.id) == [idle.id, background.id])
        withExtendedLifetime(second) {}
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), arguments: [false, true])
    func `ending right after closing a stubborn terminal leaves no process behind either`(bySignal: Bool) async throws {
        let (service, window) = try start()
        let closed = try await open(window), stays = try await open(window)
        let stubborn = try await startStubborn(window, closed.id)
        // When this fails, nothing of the test stays in the Mac.
        defer { if isAlive(stubborn) { kill(stubborn, SIGKILL) } }

        let start = SuspendingClock.now
        #expect(try await window.client.request(.close(closed.id, evenIfRunning: true), as: CloseResult.self) == .closed)
        if bySignal {
            kill(service.pid, SIGTERM)
        } else {
            #expect(try await window.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        }
        #expect(await waitUntil(.seconds(3)) {
            service.hasExited() && [closed.pid, stays.pid, stubborn].allSatisfy { !isAlive($0) }
        })
        #expect(SuspendingClock.now - start < .seconds(3))
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `a real shell that opens and exits at once keeps the session, and one that works finds it`() async throws {
        let id = TerminalID()
        try FileManager.default.createDirectory(at: folder.appending(path: "text"), withIntermediateDirectories: true)
        let list = #"{"version":1,"terminals":[{"id":"\#(id.value)","folder":"\#(work.path)","grid":{"columns":62,"rows":13}}]}"#
        try Data(list.utf8).write(to: folder.appending(path: "terminals.json"))
        try Data("from before\n".utf8).write(to: folder.appending(path: "text/\(id.value.uuidString.lowercased()).txt"))

        let (first, window) = try start(shell: ["/usr/bin/false"])
        #expect(try await window.client.request(.list, as: Session.self).terminals.map(\.id) == [id])
        try await window.attach(id)
        #expect(await waitUntil {
            (try? await window.client.request(.list, as: Session.self).terminals.first?.situation) == .shellFailed
        })
        // An `exit` leaves the disk after 3 s.
        try await Task.sleep(for: .seconds(4))
        check(await window.text(id).contains("from before"), "text-in-the-window")
        check(savedText(id).hasPrefix("from before"), "saved-text")
        #expect(try await window.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        #expect(await waitUntil(.seconds(3)) { first.hasExited() })

        let (second, again) = try start()
        #expect(try await again.client.request(.list, as: Session.self).terminals.map(\.situation) == [.live])
        try await again.attach(id)
        #expect(await again.saw(id, "from before"))
        withExtendedLifetime(second) {}
    }

    /// Needs no PTY: the folder of the only terminal is missing, so no shell opens.
    @Test func `the binary reads the session, keeps it on SIGTERM, and is the only one in its folder`() async throws {
        let id = TerminalID()
        try FileManager.default.createDirectory(at: folder.appending(path: "text"), withIntermediateDirectories: true)
        let list = #"{"version":1,"terminals":[{"id":"\#(id.value)","folder":"/does/not/exist","grid":{"columns":62,"rows":13}}]}"#
        try Data(list.utf8).write(to: folder.appending(path: "terminals.json"))
        try Data("from before\n".utf8).write(to: folder.appending(path: "text/\(id.value.uuidString.lowercased()).txt"))

        let (service, window) = try start()
        let state = try #require(try await window.client.request(.list, as: Session.self).terminals.first)
        #expect(state.id == id && state.situation == .folderMissing && state.pid == 0)
        try await window.attach(id)
        #expect(await window.saw(id, "from before"))

        let (other, refused) = try start()
        await #expect(throws: NexoError.channelClosed) { try await refused.client.request(.list, as: Session.self) }
        #expect(await waitUntil { other.hasExited() })
        #expect(!service.hasExited())

        kill(service.pid, SIGTERM)
        #expect(await waitUntil(.seconds(3)) { service.hasExited() })
        let (next, again) = try start()
        #expect(try await again.client.request(.list, as: Session.self) == Session(terminals: [state]))
        #expect(savedText(id).hasPrefix("from before"))
        #expect(try await again.client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        #expect(await waitUntil(.seconds(3)) { next.hasExited() })
    }

    @Test func `anything a shell started counts as a program, and the shell alone does not`() async throws {
        func spawn(_ command: [String]) throws -> pid_t {
            var arguments = command.map { strdup($0) } + [nil], environment: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { arguments.forEach { free($0) } }
            var pid: pid_t = 0
            try #require(nexo_spawn_detached(command[0], &arguments, &environment, nil, 0, &pid) == 0)
            return pid
        }
        let alone = try spawn(["/bin/sleep", "60"]), parent = try spawn(["/bin/sh", "-c", "/bin/sleep 60; true"])
        // The one in between exits, and what it started stays in the session.
        let orphaned = try spawn(["/bin/sh", "-c", "(/bin/sleep 60 &); exec /bin/sleep 60"])
        defer {
            for pid in [alone, parent, orphaned] {
                nexo_signal_session(pid, SIGKILL)
                waitpid(pid, nil, 0)
            }
        }
        #expect(await waitUntil { nexo_shell_has_programs(parent) == 1 && nexo_shell_has_programs(orphaned) == 1 })
        #expect(nexo_shell_has_programs(alone) == 0)
        // Neither has job control: what they started is in their own group.
        #expect(Foreground.jobs(of: parent) == [] && Foreground.jobs(of: alone) == [])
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
        // The prompt of the shell before the restored one does not count.
        let restored = "ready> pwd\r\n── Sessão restaurada ──\r\n\r\nmac% "
        #expect(!isReady(restored, after: "Sessão restaurada"))
        #expect(isReady(restored + "PS1='rea''dy> '\r\nready> ", after: "Sessão restaurada"))
    }

    @Test func `no two commands share a marker`() {
        #expect(Set((0..<1000).map { _ in nextMark() }).count == 1000)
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
    @Test func serviceDataBoundary() async throws {
        let base = TestFolder.newForSocket()
        let folder = PrivateFolder(base)
        try folder.write("data-version.json", Data(#"{"version":99}"#.utf8))
        let service = try RealService(store: base)
        try #require(await waitUntil { service.hasExited() })
        #expect(folder.names() == ["data-version.json"])
    }

    @Test(.enabled(if: isSupported, "the system refused to open a socket"))
    func restorePointContents() throws {
        let base = TestFolder.newForSocket()
        let address = ServiceAddress(base: base)
        try address.prepareFolder()
        try PrivateFolder(base).write("workspaces.json", Data([0, 1, 2]))
        let socket = try address.startListening()
        close(socket)
        let other = address.folder.appending(path: "other.sock")
        try FileManager.default.moveItem(at: address.socketFile, to: other)
        close(try address.startListening())
        let store = DataStore(base: base, appVersion: "0.2.0", format: 2)
        try store.openWindow().close()
        let root = base.deletingLastPathComponent().appending(path: base.lastPathComponent + " Backups")
        defer { try? FileManager.default.removeItem(at: root) }
        let name = try #require(PrivateFolder(root).names().first)
        #expect(PrivateFolder(root).subfolder(name).subfolder("data").subfolder("service").readNames() == [])
        #expect(FileManager.default.fileExists(atPath: address.socketFile.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    private static let isSupported: Bool = {
        if isGitHubActions { return true }
        let address = ServiceAddress(base: TestFolder.newForSocket())
        defer { try? FileManager.default.removeItem(at: address.base) }
        guard (try? address.prepareFolder()) != nil, let descriptor = try? address.startListening() else { return false }
        close(descriptor)
        return true
    }()

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private enum Failure: Error { case serviceDidNotListen, windowDidNotConnect, serviceLeftEveryTime }

    /// The launcher goes on until someone gives up on it. Here the test does, and says why before its time is over.
    private func connect(_ launcher: ServiceLauncher) async throws -> Channel {
        let connecting = Task { try await launcher.connect() }
        let limit = Task {
            try await Task.sleep(for: .seconds(30), clock: .suspending)
            connecting.cancel()
        }
        defer { limit.cancel() }
        do { return try await connecting.value } catch is CancellationError { throw Failure.windowDidNotConnect }
    }

    /// Does `work` with a service and a window that found it. Without a terminal and a window it confirmed, a service leaves
    /// after 5 s, and a busy machine may take longer to come back here. That says nothing, so another one takes its place.
    private func withService<R>(
        trusting window: CodeHash? = nil, _ work: (RealService, Channel) async throws -> R
    ) async throws -> R {
        for _ in 0..<10 {
            let service = try RealService(trusting: window)
            let address = ServiceAddress(base: service.base)
            let answered = await waitUntil(.seconds(30)) {
                service.hasExited() || (try? address.connect()).map { close($0) } != nil
            }
            guard answered else { throw Failure.serviceDidNotListen }
            if service.hasExited() { continue }
            do {
                let launcher = ServiceLauncher(address: address, executable: try #require(RealService.executable))
                let channel = try await connect(launcher)
                let result = try await work(service, channel)
                if !service.hasExited() { return result }
            } catch {
                // The connection closes a moment before the process is gone.
                guard await waitUntil(.seconds(5), { service.hasExited() }) else { throw error }
            }
        }
        throw Failure.serviceLeftEveryTime
    }

    @Test(.enabled(if: isSupported, "the system refused the Unix socket"))
    func `a single service per user, in a closed folder, which exits when idle`() async throws {
        // Launching a second service on the same base finds the first one.
        let (service, channel) = try await withService(trusting: .ofSelf()) { ($0, $1) }
        let address = ServiceAddress(base: service.base)
        #expect(try permissions(address.base) == 0o700)
        #expect(try permissions(address.folder) == 0o700)
        #expect(try permissions(address.socketFile) == 0o600)
        #expect(try permissions(address.lockFile) == 0o600)

        #expect(!service.hasExited())
        // Each one confirmed the other.
        #expect(channel.otherProcess == nil)
        channel.send(try Message.encode(.list, n: 1))
        #expect(try await channel.next()?.body == Message.encode(Result<Session, NexoError>.success(Session(terminals: [])), n: 1).body)
        channel.close()
        #expect(await waitUntil(.seconds(9)) { service.hasExited() })
    }

    @Test(.enabled(if: isSupported, "the system refused the Unix socket"))
    func `through the real socket, a window of another build only gets the version`() async throws {
        // Without `trusting`, the window is the `Nexo` in the same folder, and not this program.
        let (isTheService, hello, refusal) = try await withService { service, channel -> (Bool, HelloResponse, NexoError?) in
            let client = NexoClient(channel: channel) { _ in }
            defer { client.close() }
            let hello = try await client.hello()
            do {
                _ = try await client.request(.list, as: Session.self)
                return (channel.otherProcess?.pid == service.pid, hello, nil)
            } catch NexoError.versionMismatch {
                return (channel.otherProcess?.pid == service.pid, hello, .versionMismatch)
            }
        }
        #expect(isTheService)
        #expect(hello == HelloResponse(version: protocolVersion, terminals: []))
        #expect(refusal == .versionMismatch)
    }

    /// Otherwise a test could start one in the folder of the person.
    @Test func `the service starts in the folder where the window looks for it, whatever the environment says`() async throws {
        let base = TestFolder.new()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let program = base.appending(path: "service.sh")
        try "#!/bin/sh\nprintf %s \"$NEXO_HOME\" > \"$0.told\"\n".write(to: program, atomically: true, encoding: .utf8)
        try #require(chmod(program.path, 0o700) == 0)

        let launcher = ServiceLauncher(address: ServiceAddress(base: base), executable: program)
        let connecting = Task { try await launcher.connect() }
        defer { connecting.cancel() }
        let isThere = await waitUntil {
            let told = try? String(contentsOfFile: program.path + ".told", encoding: .utf8)
            return told.map { URL(filePath: $0, directoryHint: .isDirectory).path } == base.path
        }
        check(isThere, "started-in-another-folder")
    }

    /// Here nobody says it, as when the program is run by hand.
    @Test func `a service that is told no folder opens none`() async throws {
        let home = TestFolder.new()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let service = try ChildProcess(
            #require(RealService.executable), [], environment: ["NEXO_HOME": "", "CFFIXED_USER_HOME": home.path]
        )
        #expect(await waitUntil { service.exitCode() != nil })
        #expect(service.exitCode() == EX_USAGE)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support").path))
    }

    /// Between the two, the window looks for the service many times. The clock only has a lower limit, so a busy machine cannot
    /// fail this.
    @Test func `another service is launched only a second after the last one`() async throws {
        let base = TestFolder.new()
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // It never listens.
        let program = base.appending(path: "service.sh")
        try "#!/bin/sh\necho >> \"$0.launches\"\n".write(to: program, atomically: true, encoding: .utf8)
        try #require(chmod(program.path, 0o700) == 0)

        let launcher = ServiceLauncher(address: ServiceAddress(base: base), executable: program)
        let start = ContinuousClock.now
        let connecting = Task { try await launcher.connect() }
        defer { connecting.cancel() }
        let launchedAgain = await waitUntil {
            (try? Data(contentsOf: URL(filePath: program.path + ".launches"))).map { $0.count >= 2 } ?? false
        }
        let elapsed = ContinuousClock.now - start
        #expect(launchedAgain)
        #expect(elapsed >= .seconds(1))
    }

    /// Without that, each launch would come at least a second after the last one. Five of them in less than two seconds only
    /// have to happen once before the time is over, and a busy machine has many chances.
    @Test(.enabled(if: isSupported, "the system refused the Unix socket"))
    func `a service that ends the connection has another one launched at once`() async throws {
        let base = TestFolder.newForSocket()
        defer { try? FileManager.default.removeItem(at: base) }
        let launcher = ServiceLauncher(
            address: ServiceAddress(base: base), executable: try #require(builtProgram("fake-peer"))
        )
        let connecting = Task { try await launcher.connect() }
        defer { connecting.cancel() }
        let launchedAtOnce = await waitUntil {
            let text = (try? String(contentsOf: base.appending(path: "launches"), encoding: .utf8)) ?? ""
            let times = text.split(separator: "\n").compactMap { UInt64($0) }.sorted()
            return zip(times, times.dropFirst(4)).contains { $1 - $0 < 2_000_000_000 }
        }
        #expect(launchedAtOnce)
    }

    @Test func `the detached service serves inherited channels and exits when all of them close`() async throws {
        let (window1, service1) = try socketPair()
        let (window2, service2) = try socketPair()
        let service = try RealService(channels: [service1, service2])
        let first = Connection(window1), second = Connection(window2)
        #expect(getsid(service.pid) == service.pid)
        #expect(try await first.client.hello() == HelloResponse(version: protocolVersion, terminals: []))
        first.client.close()
        #expect(try await second.client.request(.list, as: Session.self).terminals.isEmpty)
        second.client.close()
        #expect(await waitUntil(.seconds(9)) { service.hasExited() })
        // With inherited channels it does not use the service folder.
        #expect(!FileManager.default.fileExists(atPath: service.base.path))
    }

    @Test func `the service folder loses access for others`() throws {
        let base = TestFolder.new()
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
