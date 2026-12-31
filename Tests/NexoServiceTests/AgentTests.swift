import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

/// Programs that stand for the agents, installed the way the real ones are. All of them are copies of `fake-agent`.
final class FakeAgents {
    let folder: String
    var bin: String { folder + "/bin" }
    /// The agent that the `claude` of the test calls.
    var nativeCodex: String { folder + "/package/codex" }

    init() throws {
        folder = try temporaryFolder()
        let service = try #require(RealService.executable)
        let executable = service.deletingLastPathComponent().appending(path: "fake-agent").path
        let files = FileManager.default
        for name in ["bin", "versions", "package", "package-without-child"] {
            try files.createDirectory(atPath: "\(folder)/\(name)", withIntermediateDirectories: true)
        }
        for path in ["versions/2.1.356", "package/codex", "bin/node", "bin/agy", "bin/opencode", "bin/npm", "bin/vim", "bin/claude-x"] {
            try files.copyItem(atPath: executable, toPath: "\(folder)/\(path)")
        }
        for package in ["package", "package-without-child"] {
            let script = "\(folder)/\(package)/codex.js"
            try Data("#!\(bin)/node\n".utf8).write(to: URL(filePath: script))
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        }
        try files.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: "../versions/2.1.356")
        try files.createSymbolicLink(atPath: bin + "/codex", withDestinationPath: "../package/codex.js")
        try files.createDirectory(atPath: folder + "/alone", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: folder + "/alone/codex", withDestinationPath: "../package-without-child/codex.js")
    }

    deinit { try? FileManager.default.removeItem(atPath: folder) }
}

/// Its real path, as the system reports the folder of a process.
func temporaryFolder() throws -> String {
    let url = TestFolder.new()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let resolved = try #require(realpath(url.path, nil))
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A program in a process group of its own, as a shell starts one, but without a terminal.
private final class Group {
    let id: pid_t

    init(_ path: String, _ arguments: [String]) throws {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        var c = arguments.map { strdup($0) } + [nil]
        defer {
            c.forEach { free($0) }
            posix_spawnattr_destroy(&attributes)
        }
        var pid: pid_t = 0
        try #require(posix_spawn(&pid, path, nil, &attributes, &c, environ) == 0)
        id = pid
    }

    func foreground() -> Foreground {
        Foreground.decide(group: id, shell: getpid(), members: SeenProcess.members(of: id))
    }

    func end() {
        kill(-id, SIGKILL)
        waitpid(id, nil, 0)
    }
}

@Suite(.timeLimit(.minutes(2))) struct AgentTests {
    private func recognize(_ group: [SeenProcess], invoked: [pid_t: String] = [:]) -> Agent? {
        AgentRecognizer.recognize(group) { invoked[$0] }
    }

    @Test(arguments: [
        ("claude", .claudeCode), ("codex", .codex), ("agy", .antigravity), ("opencode", .openCode), ("OpenCode", nil),
        ("claude-x", nil), ("Claude", nil), ("claude ", nil), ("", nil), ("node", nil), ("2.1.356", nil),
    ] as [(String, Agent?)])
    func `only the exact names are agents, in either name`(name: String, agent: Agent?) {
        #expect(recognize([SeenProcess(pid: 10, parent: 1, systemName: name)]) == agent)
        #expect(recognize([SeenProcess(pid: 10, parent: 1, systemName: "2.1.356")], invoked: [10: name]) == agent)
        #expect(recognize([SeenProcess(pid: 10, parent: 1, systemName: nil)], invoked: [10: name]) == agent)
    }

    @Test func `the shallowest agent wins, and then the smallest number`() {
        let claude = SeenProcess(pid: 50, parent: 1, systemName: "claude")
        let shell = SeenProcess(pid: 40, parent: 50, systemName: "zsh")
        let codex = SeenProcess(pid: 20, parent: 40, systemName: "codex")
        for group in [[claude, shell, codex], [codex, shell, claude]] { #expect(recognize(group) == .claudeCode) }
        let agy = SeenProcess(pid: 30, parent: 1, systemName: "agy")
        for group in [[claude, agy], [agy, claude]] { #expect(recognize(group) == .antigravity) }
        let openCode = SeenProcess(pid: 60, parent: 1, systemName: "opencode"), called = SeenProcess(pid: 45, parent: 60, systemName: "claude")
        for group in [[openCode, called], [called, openCode]] { #expect(recognize(group) == .openCode) }
    }

    @Test func `a circle of parents ends`() {
        let group = [SeenProcess(pid: 10, parent: 11, systemName: "a"), SeenProcess(pid: 11, parent: 10, systemName: "agy")]
        #expect(recognize(group) == .antigravity)
        #expect(recognize([]) == nil)
    }

    @Test func `the invoked name is not even asked when the system name is enough`() {
        let agent = AgentRecognizer.recognize([SeenProcess(pid: 10, parent: 1, systemName: "agy")]) { _ in
            Issue.record("asked without need")
            return nil
        }
        #expect(agent == .antigravity)
    }

    // MARK: Foreground

    @Test(arguments: [-1, 0, 77] as [pid_t])
    func `without a readable group it is never a free shell`(group: pid_t) {
        #expect(Foreground.decide(group: group, shell: 10, members: []) == .unknown)
        // Not even if the number of the shell is no good either.
        if group <= 0 { #expect(Foreground.decide(group: group, shell: group, members: []) == .unknown) }
    }

    @Test func `the group of the shell is the shell, and the program goes by the leader`() {
        let members = [SeenProcess(pid: 21, parent: 20, systemName: "b"), SeenProcess(pid: 20, parent: 10, systemName: "a")]
        func decide(_ group: pid_t, _ members: [SeenProcess]) -> Foreground {
            .decide(group: group, shell: 10, members: members, invokedName: { _ in nil }, programName: { "name-\($0)" })
        }
        #expect(decide(10, []) == .shell)
        #expect(decide(20, members) == .program(name: "name-20", agent: nil))
        // The leader may leave first, as in `a | b`.
        #expect(decide(20, [members[0]]) == .program(name: "name-21", agent: nil))
    }

    // MARK: Real processes

    @Test func `the agents are recognized as they are really installed`() async throws {
        let agents = try FakeAgents()
        let argument = "--note=made-up-argument"
        let cases: [(path: String, arguments: [String], expected: Foreground)] = [
            (agents.bin + "/claude", ["claude", argument], .program(name: "Claude Code", agent: .claudeCode)),
            (agents.bin + "/codex", ["codex", argument], .program(name: "Codex", agent: .codex)),
            (agents.bin + "/agy", ["agy", argument], .program(name: "Antigravity", agent: .antigravity)),
            (agents.bin + "/opencode", ["opencode", argument], .program(name: "OpenCode", agent: .openCode)),
            (agents.bin + "/opencode", ["opencode", "--child", agents.nativeCodex], .program(name: "OpenCode", agent: .openCode)),
            (agents.bin + "/claude", ["claude", "--child", agents.nativeCodex], .program(name: "Claude Code", agent: .claudeCode)),
            (agents.folder + "/alone/codex", ["codex", argument], .program(name: "codex", agent: nil)),
            (agents.bin + "/npm", ["npm", argument], .program(name: "npm", agent: nil)),
            (agents.bin + "/vim", ["vim", argument], .program(name: "vim", agent: nil)),
            (agents.bin + "/claude-x", ["claude-x", argument], .program(name: "claude-x", agent: nil)),
        ]
        for (path, arguments, expected) in cases {
            let group = try Group(path, arguments)
            defer { group.end() }
            let hasChild = arguments.contains("--child") || expected == .program(name: "Codex", agent: .codex)
            #expect(await waitUntil { SeenProcess.members(of: group.id).count == (hasChild ? 2 : 1) }, "\(path)")
            #expect(await waitUntil { group.foreground() == expected }, "\(arguments[0])")
            // Who asks and who is asked is never one that Nexo only recognizes, nor what it calls.
            let seen = SeenAgent(among: SeenProcess.members(of: group.id))?.agent
            if case .program(_, let agent) = expected { #expect(seen == (agent == .openCode ? nil : agent), "\(arguments[0])") }
            // The same with `exec`, which leaves the program in the process of the shell.
            #expect(ProgramName.occupant(of: group.id, openedAs: "zsh") == expected, "exec \(arguments[0])")
            #expect(!"\(SeenProcess.members(of: group.id)) \(group.foreground())".contains("made-up-argument"))
        }
    }

    @Test func `a program that already exited is not in the group`() async throws {
        let agents = try FakeAgents()
        let group = try Group(agents.bin + "/agy", ["agy"])
        kill(group.id, SIGKILL)
        // Nobody waited for it yet, so its number is still taken.
        #expect(await waitUntil { SeenProcess.members(of: group.id).isEmpty })
        #expect(group.foreground() == .unknown)
        group.end()
    }
}
