import Foundation
import Testing
@testable import NexoProcess

@Test func chatFramesFragmentedBytesAndRecoversAfterAnOversizedLine() {
    var reader = ChatLineReader()
    var events: [ChatProcessEvent] = []
    func feed(_ data: Data) {
        data.withUnsafeBytes { reader.read($0) { events.append($0) } }
    }

    let json = Data("\"é\"".utf8)
    feed(json.prefix(2))
    #expect(events.isEmpty)
    feed(json.dropFirst(2) + Data([10]))
    let chunk = Data(repeating: 65, count: 64 * 1024)
    for _ in 0..<(ChatLineReader.limit / chunk.count) { feed(chunk) }
    #expect(events.count == 1)
    feed(chunk)
    for _ in 0..<192 { feed(chunk) }
    feed(Data("\n{}\n[".utf8))
    reader.finish { events.append($0) }
    #expect(events == [.line(json), .oversizedLine, .line(Data("{}".utf8)), .unterminatedLine])
}

#if os(macOS)
import Darwin
import CNexoPosix
import NexoChat
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization

@Suite(.serialized)
struct ChatProcessTests {
    private final class Events: Sendable {
        private let received = Mutex<[ChatProcessEvent]>([])
        func append(_ event: ChatProcessEvent) { received.withLock { $0.append(event) } }
        var all: [ChatProcessEvent] { received.withLock { $0 } }
    }

    private func start(_ script: String, events: Events) throws -> ChatProcess {
        let supervisor = try #require(builtProgram("nexo-cli"))
        return try ChatProcess(
            ChatLaunch(executable: "/bin/sh", arguments: ["-c", script], environment: [:], directory: "/"),
            supervisor: supervisor.path, opening: .seconds(30), onEvent: events.append
        )
    }

    private func until(sourceLocation: SourceLocation = #_sourceLocation, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !check() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(check(), sourceLocation: sourceLocation)
    }

    @Test func floodsBothStreamsAndEmitsFinalOutputAfterExit() async throws {
        let events = Events()
        let chat = try start("""
            exec 9<&0
            printf '{'
            IFS= read -r command
            printf '}\\n'
            /usr/bin/yes secret | /bin/dd bs=65536 count=160 >&2 2>/dev/null
            /bin/dd if=/dev/zero bs=65536 count=129 2>/dev/null
            printf '\\n'
            i=0
            while [ "$i" -lt 1024 ]; do printf '[]\\n'; i=$((i+1)); done
            ( IFS= read -r ignored <&9; printf 'true\\n' ) &
            exit 7
            """, events: events)
        defer { chat.stop() }

        #expect(chat.send(Data("{}".utf8), id: 1) == .queued)
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        let all = events.all
        let exit = try #require(all.firstIndex(of: .exited(7)))
        let last = try #require(all.firstIndex(of: .line(Data("true".utf8))))
        #expect(exit < last)
        #expect(all.contains(.inputWritten(id: 1)))
        #expect(all.contains(.line(Data("{}".utf8))))
        #expect(all.filter { $0 == .line(Data("[]".utf8)) }.count == 1024)
        #expect(all.filter { $0 == .oversizedLine }.count == 1)
        #expect(all.filter { if case .line = $0 { true } else { false } }.count == 1026)
    }

    @Test func partialInputIsReportedOnceAndQueueDoesNotGrow() async throws {
        let events = Events()
        let chat = try start("""
            /bin/dd of=/dev/null bs=1 count=1 2>/dev/null
            exec 0<&-
            printf 'true\\n'
            exec /bin/sleep 30
            """, events: events)
        defer { chat.stop() }

        let large = Data(("\"" + String(repeating: "x", count: 2 * 1024 * 1024) + "\"").utf8)
        #expect(chat.send(large, id: 1) == .queued)
        let next = chat.send(Data("{}".utf8), id: 2)
        #expect(next == .busy || next == .closed)
        try await until {
            events.all.contains {
                if case let .inputFailed(id, accepted, error) = $0 {
                    id == 1 && accepted > 0 && accepted < large.count && error == EPIPE
                } else {
                    false
                }
            }
        }
        chat.stop()
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.filter { if case .inputFailed = $0 { true } else { false } }.count == 1)
    }

    @Test func stdoutEOFCanPrecedeExitAndStopKillsAnIgnoringChild() async throws {
        let events = Events()
        let chat = try start("""
            trap '' TERM
            /bin/sleep 30 &
            printf '%s\\n' "$!"
            exec 1>&-
            wait
            """, events: events)
        defer { chat.stop() }

        // The descendant inherits stdout too. Read its identity before requesting shutdown.
        try await until { events.all.contains { if case .line = $0 { true } else { false } } }
        let child = try #require(childRun(events.all))
        chat.stop()
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.contains(.exited(-SIGKILL)))
        #expect(!child.isAlive)

        let eof = Events()
        let waitsForInput = try self.start("exec 1>&-; IFS= read -r command", events: eof)
        defer { waitsForInput.stop() }
        try await until { eof.all.contains(.outputClosed) }
        #expect(!eof.all.contains { if case .exited = $0 { true } else { false } })
        #expect(waitsForInput.send(Data("true".utf8), id: 1) == .queued)
        try await until { eof.all.contains(.finished(observedProcessesGone: true)) }
    }

    @Test func cleansAChildStillAliveAfterItsLeaderExits() async throws {
        let events = Events()
        let chat = try start("""
            ( trap '' TERM; exec /bin/sleep 30 ) &
            printf '%s\\n' "$!"
            IFS= read -r command
            exit 0
            """, events: events)
        defer { chat.stop() }

        try await until { childRun(events.all) != nil }
        let child = try #require(childRun(events.all))
        #expect(chat.send(Data("true".utf8), id: 1) == .queued)
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.contains(.exited(0)))
        #expect(!child.isAlive)
    }

    @Test func rejectsASymlinkAsTheWorkingDirectory() async throws {
        let target = TestFolder.new("chat-target")
        let link = TestFolder.new("chat-link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let supervisor = try #require(builtProgram("nexo-cli"))
        let events = Events()
        let chat = try ChatProcess(
            ChatLaunch(executable: "/usr/bin/true", arguments: [], environment: [:], directory: link.path),
            supervisor: supervisor.path, opening: .seconds(30), onEvent: events.append
        )
        defer { chat.stop() }
        try await until { events.all.contains(.finished(observedProcessesGone: false)) }
        #expect(events.all.contains(.launchFailed(error: ELOOP)) || events.all.contains(.launchFailed(error: ENOTDIR)))
    }

    @Test(arguments: [true, false])
    func startsOnlyInTheFolderThatWasChecked(_ isSame: Bool) async throws {
        let folder = TestFolder.new("chat-checked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var info = stat()
        try #require(stat(folder.path, &info) == 0)
        let checked = ChatLaunch.DirectoryIdentity(info)
        let identity = isSame ? checked : ChatLaunch.DirectoryIdentity(device: checked.device, inode: checked.inode + 1)
        let supervisor = try #require(builtProgram("nexo-cli"))
        let events = Events()
        let chat = try ChatProcess(
            ChatLaunch(
                executable: "/bin/sh", arguments: ["-c", "printf 'true\\n'"], environment: [:], directory: folder.path,
                directoryIdentity: identity
            ),
            supervisor: supervisor.path, opening: .seconds(30), onEvent: events.append
        )
        defer { chat.stop() }
        try await until { events.all.contains { if case .finished = $0 { true } else { false } } }
        #expect(events.all.contains(.line(Data("true".utf8))) == isSame)
        #expect(events.all.contains(.launchFailed(error: ESTALE)) == !isSame)
    }

    @Test(arguments: [("printf 'codex-cli 0.180.0\\n'", "0.180.0"), ("printf 'codex-cli 0.180.0\\n'; printf '%070000d\\n' 0", nil)])
    func readsTheVersionOfACLIThatSaysNoMoreThanThat(_ script: String, _ version: String?) async throws {
        let home = TestFolder.new("chat-cli"), programs = home.appending(path: ".local/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        let program = programs.appending(path: "codex")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: program)
        try #require(chmod(program.path, 0o700) == 0)
        let runtime = LocalChatRuntime(keeper: try #require(builtProgram("nexo-cli")), proofs: ChatProof.measured, home: home.path)
        #expect(await runtime.installation(of: .codex)?.version == version)
    }

    @Test func givesTheCLIATerminationWindowToSave() async throws {
        let events = Events()
        let chat = try start("""
            trap '(trap "" TERM; /bin/sleep 1); printf "true\\n"; exit 255' TERM
            printf '0\\n'
            while :; do /bin/sleep 60; done
            """, events: events)
        defer { chat.stop() }
        try await until { events.all.contains(.line(Data("0".utf8))) }
        chat.stop()
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.contains(.line(Data("true".utf8))))
        #expect(events.all.contains(.exited(255)))
    }

    @Test(arguments: [false, true])
    func stopsAnOrphanWhenTheKeeperDies(afterExit: Bool) async throws {
        let events = Events()
        let script = """
            ( /bin/sleep 60 & printf '%s\\n' "$!" ) &
            wait "$!"
            printf '%s\\n' "$PPID"
            IFS= read -r command
            """
        let chat = try start(script, events: events)
        defer { chat.stop() }
        try await until {
            events.all.filter { if case .line = $0 { true } else { false } }.count == 2
        }
        let runs = events.all.compactMap { event -> ProcessRun? in
            guard case let .line(data) = event, let pid = pid_t(String(decoding: data, as: UTF8.self)) else { return nil }
            return ProcessRecord.read(pid)?.run
        }
        try #require(runs.count == 2)
        defer { if runs[0].isAlive { kill(runs[0].pid, SIGKILL) } }

        if afterExit {
            #expect(chat.send(Data("true".utf8), id: 1) == .queued)
            try await until { events.all.contains(.exited(0)) }
        }
        try #require(runs[1].isAlive)
        #expect(kill(runs[1].pid, SIGKILL) == 0)
        try await until { events.all.contains(.finished(observedProcessesGone: false)) }
        if !afterExit {
            #expect(!runs[0].isAlive)
        } else if runs[0].isAlive {
            #expect(!events.all.contains(.outputClosed))
        }
    }

    @Test func aTerminationSignalToTheKeeperRequestsCleanShutdown() async throws {
        let events = Events()
        let chat = try start("printf '%s\\n' \"$PPID\"; exec /bin/sleep 60", events: events)
        defer { chat.stop() }
        try await until { childRun(events.all) != nil }
        let keeper = try #require(childRun(events.all))
        try #require(keeper.isAlive)
        #expect(kill(keeper.pid, SIGTERM) == 0)
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.contains(.exited(-SIGTERM)))
    }

    @Test func missingExecutableDoesNotConsumeAnInstance() async throws {
        let cli = try #require(builtProgram("nexo-cli"))
        let missing = TestFolder.new("chat-missing")
        let failure = Events()
        let missingChat = try ChatProcess(
            ChatLaunch(executable: missing.path, arguments: [], environment: [:], directory: "/"),
            supervisor: cli.path, opening: .seconds(30), onEvent: failure.append
        )
        defer { missingChat.stop() }
        try await until { failure.all.contains(.launchFailed(error: ENOENT)) }

        var chats: [ChatProcess] = []
        let events = Events()
        defer { chats.forEach { $0.stop() } }
        let until = SuspendingClock.now + .seconds(30)
        while chats.count < 5, SuspendingClock.now < until {
            do {
                chats.append(try start("""
                    i=3
                    while [ "$i" -lt 128 ]; do
                        if [ -e "/dev/fd/$i" ]; then printf 'false\\n'; exit 1; fi
                        i=$((i+1))
                    done
                    printf 'true\\n'
                    exec /bin/sleep 60
                    """, events: events))
            } catch ChatProcess.Failure.instanceLimit {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try #require(chats.count == 5)
        do {
            let sixth = try start("exit 0", events: events)
            sixth.stop()
            Issue.record("Accepted a sixth process")
        } catch ChatProcess.Failure.instanceLimit {}
        try await self.until { events.all.filter { $0 == .line(Data("true".utf8)) }.count == 5 }
        let pending = Data(("\"" + String(repeating: "x", count: 1024 * 1024) + "\"").utf8)
        #expect(chats[0].send(pending, id: 9) == .queued)
        chats.forEach { $0.stop() }
        try await self.until { events.all.filter { $0 == .finished(observedProcessesGone: true) }.count == 5 }
    }

    @Test(arguments: [false, true])
    func reportsOpeningFailureWhileTheHelperIsStillBlocked(cancel: Bool) async throws {
        let helper = TestFolder.new("slow-chat-helper")
        let marker = URL(filePath: helper.path + ".pid")
        try Data("""
            #!/bin/sh
            printf '%s\\n' "$$" > "$0.pid"
            exec /bin/sleep 60
            """.utf8).write(to: helper)
        try #require(chmod(helper.path, 0o700) == 0)
        let events = Events()
        let chat = try ChatProcess(
            ChatLaunch(executable: "/usr/bin/true", arguments: [], environment: [:], directory: "/"),
            supervisor: helper.path, opening: cancel ? .seconds(30) : .seconds(1), onEvent: events.append
        )
        defer { chat.stop() }
        func helperPID() -> pid_t? {
            guard let contents = try? String(contentsOf: marker, encoding: .utf8), contents.hasSuffix("\n") else { return nil }
            return pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try await until { helperPID() != nil }
        let pid = try #require(helperPID())
        let helperRun = try #require(ProcessRecord.read(pid)?.run)
        defer { if helperRun.isAlive { kill(pid, SIGKILL) } }

        if cancel { chat.stop() }
        try await until { events.all.contains(.launchFailed(error: cancel ? ECANCELED : ETIMEDOUT)) }
        #expect(helperRun.isAlive)
    }

    @Test(arguments: ["wait", "command", "immediate"])
    func checksWhatWasProvenWhenASessionLeaderExits(mode: String) async throws {
        let agent = try #require(builtProgram("fake-agent"))
        let helper = try #require(builtProgram("nexo-cli"))
        let script = TestFolder.new("chat-session")
        let beforeFork: String
        switch mode {
        case "wait": beforeFork = "printf 'ready\\n'; IFS= read -r command"
        case "command": beforeFork = "/usr/bin/true"
        default: beforeFork = ""
        }
        try Data("""
            \(beforeFork)
            /bin/sleep 60 &
            printf '%s\\n' "$!"
            """.utf8).write(to: script)
        let events = Events()
        let chat = try ChatProcess(
            ChatLaunch(executable: agent.path, arguments: ["--hook-apart", script.path], environment: [:], directory: "/"),
            supervisor: helper.path, opening: .seconds(30), onEvent: events.append
        )
        defer { chat.stop() }
        if mode == "wait" {
            try await until { events.all.contains(.line(Data("ready".utf8))) }
            #expect(chat.send(Data("true".utf8), id: 1) == .queued)
        }
        try await until { childRun(events.all) != nil }
        let child = try #require(childRun(events.all))
        defer { if child.isAlive { kill(child.pid, SIGKILL) } }
        chat.stop()
        try await until { events.all.contains { if case .finished = $0 { true } else { false } } }
        // A child that escaped observation keeps stdout open. The process result can only
        // describe the identities that the keeper and its parent actually observed.
        if child.isAlive {
            #expect(!events.all.contains(.outputClosed))
            if mode == "wait" { #expect(events.all.contains(.finished(observedProcessesGone: false))) }
        }
    }

    @Test func reportsExitMinusOneAs255() async throws {
        let events = Events()
        let chat = try start("exit -1", events: events)
        defer { chat.stop() }
        try await until { events.all.contains(.finished(observedProcessesGone: true)) }
        #expect(events.all.contains(.exited(255)))
    }

    private func childRun(_ events: [ChatProcessEvent]) -> ProcessRun? {
        for event in events {
            if case let .line(line) = event, let pid = pid_t(String(decoding: line, as: UTF8.self)) {
                return ProcessRecord.read(pid)?.run
            }
        }
        return nil
    }

    /// A window of another build asks the system what is open, and the CLI has no terminal to be found by.
    @Test func theSystemListsTheCLIOfAChat() async throws {
        let events = Events()
        let chat = try start("echo $$; exec /bin/sleep 60", events: events)
        defer { chat.stop() }
        try await until { childRun(events.all) != nil }
        let cli = try #require(childRun(events.all)).pid
        try await until { ProgramName.systemName(cli) == "sleep" }
        #expect(RunningShells.chat(keptBy: nexo_parent(cli)) == .init(program: "sleep", folder: "/"))
        #expect(RunningShells.chat(keptBy: cli) == nil)
    }

    /// The same argument, and a program that is not the one of Nexo.
    @Test func anotherProgramAskedToKeepAChatIsNotOne() async throws {
        let folder = TestFolder.new("keeper")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("/bin/sleep 60 & wait\n".utf8).write(to: folder.appending(path: "keep-chat"))
        let other = try ChildProcess(URL(filePath: "/bin/sh"), ["-c", "cd \"$1\" && exec /bin/sh keep-chat", "test", folder.path])
        defer {
            kill(-other.pid, SIGKILL)
            _ = other.exitCode()
        }
        var children = [pid_t](repeating: 0, count: 8)
        try await until { ProgramName.firstArgument(other.pid) == "keep-chat" && nexo_children(other.pid, &children, 8) > 0 }
        #expect(RunningShells.chat(keptBy: other.pid) == nil)
    }

    @Test func supervisorCleansUpWhenItsParentIsKilled() async throws {
        let supervisor = try #require(builtProgram("nexo-cli"))
        var control = [Int32](repeating: -1, count: 2)
        var output = [Int32](repeating: -1, count: 2)
        var owned: [Int32] = []
        defer { owned.forEach { close($0) } }
        let openedControl = socketpair(AF_UNIX, SOCK_STREAM, 0, &control)
        try #require(openedControl == 0)
        owned += control
        let openedOutput = pipe(&output)
        try #require(openedOutput == 0)
        owned += output
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        try #require(null >= 0)
        owned.append(null)
        let parent = try ChildProcess(URL(filePath: "/bin/sh"), ["-c", """
            "$1" keep-chat 30000 8<&4 4<&5 5>&6 6>&7 3<&8 7>&- 8>&- &
            supervisor=$!
            exec 4>&- 5>&- 6>&- 7>&-
            wait "$supervisor"
            """, "test-parent", supervisor.path], descriptors: [control[0], control[1], null, output[1], null])

        close(control[1])
        close(output[1])
        owned.removeAll { $0 == control[1] || $0 == output[1] }
        try #require(fcntl(control[0], F_SETNOSIGPIPE, 1) == 0)
        let launch = ChatLaunch(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' TERM; /bin/sleep 30 & printf '%s %s\\n' \"$$\" \"$!\"; wait"],
            environment: [:], directory: "/"
        )
        var config = try JSONEncoder().encode(launch)
        var length = Int32(config.count)
        let sentLength = withUnsafeBytes(of: &length) { write(control[0], $0.baseAddress, $0.count) }
        try #require(sentLength == MemoryLayout<Int32>.size)
        let sentConfig = config.withUnsafeMutableBytes { write(control[0], $0.baseAddress, $0.count) }
        try #require(sentConfig == config.count)

        var ready = pollfd(fd: output[0], events: Int16(POLLIN), revents: 0)
        try #require(poll(&ready, 1, 30000) == 1)
        var text = [UInt8](repeating: 0, count: 128)
        let count = read(output[0], &text, text.count)
        try #require(count > 0)
        let pids = String(decoding: text.prefix(count), as: UTF8.self).split(whereSeparator: \.isWhitespace)
        let runs = pids.compactMap { pid_t($0).flatMap { ProcessRecord.read($0)?.run } }
        try #require(runs.count == 2)

        close(control[0])
        owned.removeAll { $0 == control[0] }
        try #require(runs.allSatisfy { $0.isAlive })
        parent.signal(SIGKILL)
        try await until { parent.exitCode() == -SIGKILL && !runs.contains(where: \.isAlive) }
    }
}
#endif
