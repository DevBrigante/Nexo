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
    /// Without links, as the paths come back.
    let settings: String
    let run = ProcessRun(pid: 4321, seconds: 1_798_588_800, microseconds: 250_000)
    static let id = "11111111-2222-3333-4444-555555555555"

    init() throws {
        project = url.path + "/Meu projeto/ação.v2"
        for folder in [".claude/sessions", ".claude/projects"] {
            try FileManager.default.createDirectory(at: url.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let real = try #require(realpath(url.path + "/.claude", nil))
        defer { free(real) }
        settings = String(cString: real)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var session: URL { url.appending(path: ".claude/sessions/4321.json") }

    func write(id: String = Home.id, pid: Int = 4321, folder: String? = nil, start: Any = "1798588800", status: Any? = "idle") throws {
        var record: [String: Any] = ["pid": pid, "sessionId": id, "cwd": folder ?? project, "procStart": start, "version": "2.1.356"]
        record["status"] = status
        try JSONSerialization.data(withJSONObject: record).write(to: session)
    }

    @discardableResult
    func addConversation(_ id: String = Home.id, in name: String? = nil) throws -> URL {
        let folder = URL(filePath: settings).appending(path: "projects").appending(path: name ?? ClaudeSession.projectName(project))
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
        #expect(try home.find().get().conversation?.url.path == file.path)
        // After `/clear`.
        let next = "99999999-2222-3333-4444-555555555555"
        try home.write(id: next)
        #expect(home.find() == .success(.init(id: next, conversation: nil)))
    }

    /// Whoever does not say it could be in the middle of something.
    @Test func `only one that says it is idle is taken as idle`() throws {
        let home = try Home()
        func moment() throws -> ClaudeSession.Moment { try ClaudeSession.moment(of: home.run, in: home.project, home: home.url) }
        #expect(throws: ClaudeSession.Failure.missing) { try moment() }
        try home.write()
        #expect(try moment() == .init(id: Home.id, isIdle: true))
        for status in ["busy", "waiting", "", 7, nil] as [Any?] {
            try home.write(status: status)
            #expect(try moment() == .init(id: Home.id, isIdle: false))
            // The conversation does not depend on it.
            #expect(home.find() == .success(.init(id: Home.id, conversation: nil)))
        }
        try home.write(start: "1798588801")
        #expect(throws: ClaudeSession.Failure.otherProcess) { try moment() }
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
        #expect(isStart("Tue Dec 29 21:00:01 2026") == false && isStart("Tue Dec 29 00:00:00 2026") == false)
        // The month counts too, and one that nobody knows is no answer.
        #expect(isStart("Sun Nov 29 21:00:00 2026") == false && isStart("Xxx Yyy 29 21:00:00 2026") == nil)
        #expect(isStart("29 21:00:00 2026") == nil)
        for (text, language) in [
            ("ter. 29 dez. 21:00:00 2026\n", "pt_BR"), ("Ter 29 Dez 21:00:00 2026", "pt_BR"), ("mar. 29 déc. 21:00:00 2026", "fr_FR"),
            ("Di 29 Dez 21:00:00 2026", "de_DE"),
        ] {
            let languages = [Locale(identifier: "en_US_POSIX"), Locale(identifier: language)]
            #expect(ClaudeSession.isStart(ClaudeSession.Start(text), of: run, zone: zone, languages: languages) == true, "\(text)")
        }
        #expect(isStart("Tue Dec 29 2026") == nil && isStart("21:00:00") == nil)
    }

    @Test func `another folder, a strange id and a broken file are not guessed around`() throws {
        let home = try Home()
        try home.write(folder: home.url.path)
        #expect(home.find() == .failure(.otherFolder))
        #expect(throws: Never.self) { _ = try home.find(in: home.url.path + "/.").get() }
        // Two that are not there are not the same one.
        try home.write(folder: "/nowhere/a")
        for folder in ["/nowhere/a", "/nowhere/b", home.project] { #expect(home.find(in: folder) == .failure(.otherFolder)) }
        try home.write()
        #expect(home.find(in: "/nowhere/a") == .failure(.otherFolder))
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

    /// What is on the other side has everything in its place, and is not looked at.
    @Test(arguments: ["sessions", "projects", nil]) func `no folder is reached through a link`(name: String?) throws {
        let home = try Home()
        try home.write()
        try home.addConversation()
        try #require(try home.find().get().conversation != nil)
        let link = home.settings + "/" + (name ?? "projects/" + ClaudeSession.projectName(home.project))
        try FileManager.default.moveItem(atPath: link, toPath: home.url.path + "/elsewhere")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home.url.path + "/elsewhere")
        #expect(home.find() == .failure(.unreadable))
        guard name != "sessions" else { return }
        for folder in [home.project, nil] {
            // Not even as if it had no conversation.
            #expect(throws: ClaudeSession.Failure.unreadable) { _ = try ClaudeSession.conversation(Home.id, in: folder, home: home.url) }
        }
    }

    @Test func `the search in the other folders stops as soon as its time is over`() throws {
        let home = try Home()
        try home.addConversation()
        for number in 0..<20 {
            try FileManager.default.createDirectory(atPath: "\(home.settings)/projects/\(number)", withIntermediateDirectories: true)
        }
        #expect(try ClaudeSession.conversation(Home.id, in: nil, home: home.url) != nil)
        for limit in [3, 25] {
            var looks = 0
            #expect(throws: ClaudeSession.Failure.unreadable) {
                _ = try ClaudeSession.conversation(Home.id, in: nil, home: home.url) {
                    looks += 1
                    return looks > limit
                }
            }
            #expect(looks == limit + 1)
        }
    }

    @Test func `a folder that became a link after the conversation was found is not followed`() throws {
        for name in ["", "/projects", "/projects/project", "/projects/project/\(Home.id).jsonl"] {
            let home = try Home()
            try home.addConversation()
            let found = try #require(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url))
            #expect(try found.open().readToEnd() == Data("{}\n".utf8))
            let link = home.settings + name.replacing("/project/", with: "/" + ClaudeSession.projectName(home.project) + "/")
                .replacing(/\/project$/, with: "/" + ClaudeSession.projectName(home.project))
            try FileManager.default.moveItem(atPath: link, toPath: home.url.path + "/elsewhere")
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home.url.path + "/elsewhere")
            #expect(throws: ClaudeSession.Failure.unreadable, "\(name)") { _ = try found.open() }
        }
    }

    @Test func `the id is one, and its file is always in small letters`() throws {
        let home = try Home(), id = "aaaaaaaa-2222-3333-4444-bbbbbbbbbbbb"
        let file = try home.addConversation(id)
        try home.write(id: id.uppercased())
        let found = try home.find().get()
        #expect(found.id == id && found.conversation?.url.path == file.path)
        for bad in ["\n1111111-2222-3333-4444-555555555555", "0x111111-2222-3333-4444-555555555555"] {
            try home.write(id: bad)
            #expect(home.find() == .failure(.unknownFormat))
            #expect(throws: ClaudeSession.Failure.unknownFormat) { try ClaudeSession.conversation(bad, in: nil, home: home.url) }
        }
    }

    @Test func `a link in the place of the conversation is not one without anything said`() throws {
        let home = try Home(), file = try home.addConversation(), elsewhere = home.url.appending(path: "elsewhere.jsonl")
        try FileManager.default.moveItem(at: file, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        #expect(throws: ClaudeSession.Failure.unreadable) { _ = try ClaudeSession.conversation(Home.id, in: home.project, home: home.url) }
    }

    /// For who keeps the settings in a folder that goes to other computers.
    @Test func `the folder of Claude Code itself may be a link`() throws {
        let home = try Home(), real = home.settings.replacing("/.claude", with: "/synced")
        try home.write()
        try home.addConversation()
        try FileManager.default.moveItem(atPath: home.settings, toPath: real)
        try FileManager.default.createSymbolicLink(atPath: home.settings, withDestinationPath: real)
        let found = try home.find().get()
        #expect(found.conversation?.url.path == "\(real)/projects/\(ClaudeSession.projectName(home.project))/\(Home.id).jsonl")
        // And not to a folder of someone else.
        try FileManager.default.removeItem(atPath: home.settings)
        try FileManager.default.createSymbolicLink(atPath: home.settings, withDestinationPath: "/")
        #expect(home.find() == .failure(getuid() == 0 ? .missing : .unreadable))
    }

    @Test func `the conversation is found wherever it began, and two with its name are a doubt`() throws {
        let home = try Home()
        #expect(ClaudeSession.projectName("/Volumes/a/Meu.projeto_1/ação😀") == "-Volumes-a-Meu-projeto-1-a--o--")
        // A file among the folders is nothing.
        try Data().write(to: URL(filePath: home.settings + "/projects/.DS_Store"))
        #expect(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url) == nil)
        let far = try home.addConversation(in: "-somewhere-else")
        #expect(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url)?.url.path == far.path)
        #expect(try ClaudeSession.conversation(Home.id, in: nil, home: home.url)?.url.path == far.path)
        try home.addConversation(in: "-another")
        #expect(throws: ClaudeSession.Failure.ambiguous) { try ClaudeSession.conversation(Home.id, in: nil, home: home.url) }
        // Unless one is where it should be.
        let near = try home.addConversation()
        #expect(try ClaudeSession.conversation(Home.id, in: home.project, home: home.url)?.url.path == near.path)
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
        let sources = try finder.sources(of: [past(hasStarted: true)])
        guard sources.count == 1, case .file(let found) = sources[0].content else {
            Issue.record("no file")
            return
        }
        #expect(found.url.path == file.path)
    }
}
