import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

/// A home with what Claude Code keeps about itself. None of it is of a real person.
private final class Home {
    let url = TestFolder.new("home")
    let project: String
    let run = ProcessRun(pid: 4321, seconds: 1_798_588_800, microseconds: 250_000)
    static let id = "11111111-2222-3333-4444-555555555555"

    init() throws {
        project = url.path + "/Meu projeto/ação.v2"
        for folder in [".claude/sessions", ".claude/projects"] {
            try FileManager.default.createDirectory(at: url.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var session: URL { url.appending(path: ".claude/sessions/4321.json") }

    func write(id: String = Home.id, pid: Int = 4321, folder: String? = nil, start: Any = "1798588800") throws {
        let record: [String: Any] = [
            "pid": pid, "sessionId": id, "cwd": folder ?? project, "procStart": start, "version": "2.1.356", "status": "idle",
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: session)
    }

    @discardableResult
    func addConversation(_ id: String = Home.id, in name: String? = nil) throws -> URL {
        let folder = url.appending(path: ".claude/projects").appending(path: name ?? ClaudeSession.projectName(project))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(id).jsonl")
        try Data("{}\n".utf8).write(to: file)
        return file
    }

    func find(in folder: String? = nil) -> Result<ClaudeSession.Found, ClaudeSession.Failure> {
        do throws(ClaudeSession.Failure) {
            return .success(try ClaudeSession.find(run, in: folder ?? project, home: url))
        } catch {
            return .failure(error)
        }
    }
}

@Suite struct ClaudeSessionTests {
    @Test func `the conversation is the one that the process says it is in`() throws {
        let home = try Home()
        #expect(home.find() == .failure(.missing))
        try home.write()
        #expect(home.find() == .success(.init(id: Home.id, conversation: nil)))
        let file = try home.addConversation()
        #expect(try home.find().get().conversation?.path == file.path)
        // After `/clear`.
        let next = "99999999-2222-3333-4444-555555555555"
        try home.write(id: next)
        #expect(home.find() == .success(.init(id: next, conversation: nil)))
    }

    @Test func `a file of another process with the same number does not count`() throws {
        let home = try Home()
        for start in ["1798588801", "Mon Dec 29 00:00:00 2026", 1_798_588_801_000] as [Any] {
            try home.write(start: start)
            #expect(home.find() == .failure(.otherProcess))
        }
        try home.write(pid: 4322)
        #expect(home.find() == .failure(.otherProcess))
        // In ticks since the Mac started, or anything else that nobody here knows.
        for start in ["7429387", "", "soon", "12/29/2026"] as [Any] {
            try home.write(start: start)
            #expect(home.find() == .failure(.unknownFormat))
        }
        for start in [1_798_588_800, "1798588800250", "1798588800250000"] as [Any] {
            try home.write(start: start)
            #expect(throws: Never.self) { _ = try home.find().get() }
        }
    }

    @Test func `the start as ps prints it counts in the time of the Mac and in UTC, in any language`() throws {
        // 2026-12-30 00:00:00 in UTC.
        let run = ProcessRun(pid: 1, seconds: 1_798_588_800, microseconds: 0)
        let zone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        func isStart(_ text: String) -> Bool? { ClaudeSession.isStart(ClaudeSession.Start(text), of: run, zone: zone) }
        #expect(isStart("Wed Dec 30 00:00:00 2026") == true && isStart("Tue Dec 29 21:00:00 2026") == true)
        #expect(isStart("ter. 29 dez. 21:00:00 2026\n") == true)
        #expect(isStart("Tue Dec 29 21:00:01 2026") == false && isStart("Tue Dec 29 00:00:00 2026") == false)
        #expect(isStart("Tue Dec 29 2026") == nil && isStart("21:00:00") == nil)
    }

    @Test func `another folder, a strange id and a broken file are not guessed around`() throws {
        let home = try Home()
        try home.write(folder: home.url.path)
        #expect(home.find() == .failure(.otherFolder))
        #expect(throws: Never.self) { _ = try home.find(in: home.url.path + "/.").get() }
        for id in ["../../etc/passwd", "", "11111111-2222-3333-4444-55555555555/"] {
            try home.write(id: id)
            #expect(home.find() == .failure(.unknownFormat))
        }
        try home.write(folder: "relative")
        #expect(home.find() == .failure(.unknownFormat))
        try Data(#"{"pid":4321}"#.utf8).write(to: home.session)
        #expect(home.find() == .failure(.unknownFormat))
        try Data(#"{"pid":4321,"sess"#.utf8).write(to: home.session)
        #expect(home.find() == .failure(.unreadable))
        try Data(count: ClaudeSession.limit + 1).write(to: home.session)
        #expect(home.find() == .failure(.unreadable))
    }

    @Test func `a link or a pipe in the place of the file is not opened`() throws {
        let home = try Home()
        try home.write()
        let elsewhere = home.url.appending(path: "elsewhere.json")
        try FileManager.default.moveItem(at: home.session, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: home.session, withDestinationURL: elsewhere)
        #expect(home.find() == .failure(.unreadable))
        try FileManager.default.removeItem(at: home.session)
        #expect(mkfifo(home.session.path, 0o600) == 0)
        #expect(home.find() == .failure(.unreadable))
    }

    @Test func `the conversation is found wherever it began, and two with its name are a doubt`() throws {
        let home = try Home()
        #expect(ClaudeSession.projectName("/Volumes/a/Meu.projeto_1/ação😀") == "-Volumes-a-Meu-projeto-1-a--o--")
        let far = try home.addConversation(in: "-somewhere-else")
        #expect(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url)?.path == far.path)
        #expect(try ClaudeSession.conversation(Home.id, in: nil, home: home.url)?.path == far.path)
        try home.addConversation(in: "-another")
        #expect(throws: ClaudeSession.Failure.ambiguous) { try ClaudeSession.conversation(Home.id, in: nil, home: home.url) }
        // Unless one is where it should be.
        let near = try home.addConversation()
        #expect(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url)?.path == near.path)
        #expect(throws: ClaudeSession.Failure.unknownFormat) { try ClaudeSession.conversation("../x", in: nil, home: home.url) }
    }

    // MARK: What the service makes of it

    @Test func `the service tells what is not there yet from what does not hold`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url)
        let claude = SeenAgent(agent: .claudeCode, run: home.run)
        #expect(finder.conversation(of: claude, in: home.project) == .nothing)
        try home.write()
        #expect(finder.conversation(of: claude, in: home.project) == .found(id: Home.id, folder: home.project, hasStarted: false))
        #expect(finder.conversation(of: claude, in: nil) == .nothing && finder.conversation(of: claude, in: "/") == .doubtful)
        try home.addConversation()
        #expect(finder.conversation(of: claude, in: home.project) == .found(id: Home.id, folder: home.project, hasStarted: true))
        for agent in [Agent.codex, .antigravity] {
            #expect(finder.conversation(of: SeenAgent(agent: agent, run: home.run), in: home.project) == .nothing)
        }
    }

    @Test func `an empty conversation is left out, and one that is gone is a refusal`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url)
        func past(_ agent: Agent = .claudeCode, hasStarted: Bool) -> PastConversation {
            PastConversation(agent: agent, id: Home.id, folder: home.project, hasStarted: hasStarted, began: .now)
        }
        #expect(try finder.sources(of: [past(hasStarted: false)]).isEmpty)
        #expect(throws: AgentFailure(.conversationUnreadable, agent: .claudeCode)) { try finder.sources(of: [past(hasStarted: true)]) }
        #expect(throws: AgentFailure(.conversationUnknown, agent: .codex)) { try finder.sources(of: [past(.codex, hasStarted: true)]) }
        let file = try home.addConversation()
        #expect(try finder.sources(of: [past(hasStarted: true)]).map(\.file.path) == [file.path])
    }
}
