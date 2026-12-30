import Foundation
@testable import NexoProcess
import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

/// A home with one conversation of Antigravity. Not of a real person.
private final class Home {
    static let id = "11111111-2222-3333-4444-555555555555"
    let url = TestFolder.new("home")
    /// Without links, as the paths come back.
    let settings: String
    var file: String { "\(settings)/antigravity-cli/brain/\(Self.id)/.system_generated/logs/transcript.jsonl" }

    init() throws {
        let settings = url.path + "/.gemini"
        let logs = "\(settings)/antigravity-cli/brain/\(Self.id)/.system_generated/logs"
        try FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: URL(filePath: logs + "/transcript.jsonl"))
        let real = try #require(realpath(settings, nil))
        defer { free(real) }
        self.settings = String(cString: real)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func conversation(_ id: String = Home.id) -> Result<String?, SessionFailure> {
        do throws(SessionFailure) {
            return .success(try AntigravitySession.conversation(id, home: url)?.url.path)
        } catch {
            return .failure(error)
        }
    }

    /// Another conversation, with these times. The disk only says the last change.
    func add(_ id: String, _ text: String = "{}\n", born: Date, changed: Date) throws {
        let logs = "\(settings)/antigravity-cli/brain/\(id)/.system_generated/logs"
        try FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(filePath: logs + "/transcript.jsonl"))
        try setTimes(logs + "/transcript.jsonl", born: born, changed: changed)
    }

    func setTimes(_ file: String, born: Date, changed: Date) throws {
        try FileManager.default.setAttributes([.creationDate: born, .modificationDate: changed], ofItemAtPath: file)
    }

    func traces(limit: Int? = nil) -> Result<[AntigravitySession.Trace], SessionFailure> {
        do throws(SessionFailure) { return .success(try AntigravitySession.traces(home: url, limit: limit)) } catch { return .failure(error) }
    }

    /// Goes to another place, with a link where it was.
    func link(_ path: String) throws {
        let elsewhere = url.path + "/elsewhere-\(UUID().uuidString)"
        try FileManager.default.moveItem(atPath: path, toPath: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere)
    }
}

@Suite struct AntigravitySessionTests {
    /// From the settings down to the file.
    private static let levels = ["antigravity-cli", "brain", Home.id, ".system_generated", "logs", "transcript.jsonl"]

    @Test func `the conversation is in the folder of its id, and nowhere else`() throws {
        let home = try Home()
        #expect(home.conversation() == .success(home.file))
        #expect(home.conversation("11111111-2222-3333-4444-555555555556") == .success(nil))
        for id in ["", ".", "..", "../brain/" + Home.id, Home.id + "/", Home.id + "/..", "../../../../../../../../../etc/passwd", String(repeating: "a", count: 36),
                   "\n1111111-2222-3333-4444-555555555555", "0x111111-2222-3333-4444-555555555555"] {
            #expect(home.conversation(id) == .failure(.unknownFormat))
        }
    }

    /// As the service says it, whatever the disk makes of the difference.
    @Test func `the folder of an id is always in small letters`() throws {
        let home = try Home(), id = "aaaaaaaa-2222-3333-4444-bbbbbbbbbbbb"
        try home.add(id, born: .now, changed: .now)
        let file = home.file.replacingOccurrences(of: Home.id, with: id)
        #expect(home.conversation(id) == .success(file) && home.conversation(id.uppercased()) == .success(file))
    }

    @Test func `what is not there yet is no conversation, at any level`() throws {
        for count in 0...Self.levels.count {
            let home = try Home()
            try FileManager.default.removeItem(atPath: ([home.settings] + Self.levels.prefix(count)).joined(separator: "/"))
            #expect(home.conversation() == .success(nil))
        }
    }

    /// What is on the other side has everything in its place, and is not looked at.
    @Test func `nothing below the settings is reached through a link`() throws {
        for count in 1...Self.levels.count {
            let home = try Home()
            try home.link(([home.settings] + Self.levels.prefix(count)).joined(separator: "/"))
            #expect(home.conversation() == .failure(.unreadable), "\(Self.levels[count - 1])")
        }
    }

    /// Between finding it and reading it there is time for that.
    @Test func `a folder that became a link after the conversation was found is not followed`() throws {
        for count in 1...Self.levels.count {
            let home = try Home(), found = try #require(try AntigravitySession.conversation(Home.id, home: home.url))
            #expect(try found.open().readToEnd() == Data("{}\n".utf8))
            try home.link(([home.settings] + Self.levels.prefix(count)).joined(separator: "/"))
            #expect(throws: SessionFailure.unreadable, "\(Self.levels[count - 1])") { _ = try found.open() }
        }
        // The settings too, whose own links were followed when it was found.
        let home = try Home(), found = try #require(try AntigravitySession.conversation(Home.id, home: home.url))
        try home.link(home.settings)
        #expect(throws: SessionFailure.unreadable) { _ = try found.open() }
        try FileManager.default.removeItem(atPath: home.settings)
        #expect(throws: SessionFailure.self) { _ = try found.open() }
    }

    /// These tests cannot make a file of someone else, and say that one is.
    @Test func `what is of someone else is not read, at any level`() throws {
        let home = try Home()
        for count in 0...Self.levels.count {
            var info = stat()
            try #require(lstat(([home.settings] + Self.levels.prefix(count)).joined(separator: "/"), &info) == 0)
            let foreign = info.st_ino
            #expect(throws: SessionFailure.unreadable, "\(count)") {
                _ = try AntigravitySession.conversation(Home.id, home: home.url) { $0.st_ino != foreign }
            }
        }
        #expect(try AntigravitySession.conversation(Home.id, home: home.url) { _ in true } != nil)
        // The same once it is opened.
        let logs = home.file.replacingOccurrences(of: "/transcript.jsonl", with: "")
        #expect(throws: SessionFailure.unreadable) {
            var isFirst = true
            _ = try OwnFolder(logs) { _ in
                defer { isFirst = false }
                return isFirst
            }.openFile("transcript.jsonl")
        }
    }

    // MARK: A session that said nothing

    @Test func `a conversation belongs to the time it was there and changed, and one that nobody can date is a doubt`() {
        func trace(_ born: Double, _ changed: Double) -> AntigravitySession.Trace {
            .init(born: Date(timeIntervalSince1970: born), changed: Date(timeIntervalSince1970: changed))
        }
        let start = Date(timeIntervalSince1970: 100), end = Date(timeIntervalSince1970: 200)
        for (born, changed, may) in [
            (10, 99, false), (10, 100, true), (10, 150, true), (150, 160, true), (200, 200, true), (201, 300, false),
            // It may have changed twice.
            (10, 300, true), (150, 300, true),
        ] as [(Double, Double, Bool)] {
            #expect(trace(born, changed).mayBelong(from: start, to: end) == may, "\(born) \(changed)")
        }
        // The clock went back.
        #expect(trace(10, 20).mayBelong(from: end, to: start))
    }

    @Test func `an Antigravity that said nothing had no conversation when none changed meanwhile`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url)
        let start = Date(timeIntervalSinceNow: -3600), end = start.addingTimeInterval(60)
        let before = start.addingTimeInterval(-600), after = end.addingTimeInterval(600)
        let unknown = AgentFailure(.conversationUnknown, agent: .antigravity)
        func check(_ run: ProcessRun = ProcessRun(pid: 999_997, seconds: 1, microseconds: 0), until end: Date?) -> AgentFailure? {
            let session = SilentSession(agent: .antigravity, run: run, began: start, ended: end)
            do throws(AgentFailure) {
                let past = PastConversation(agent: .antigravity, id: Home.id, folder: nil, hasStarted: true, began: before)
                // The one before it goes on.
                #expect(try finder.sources(of: [past], silent: [session]).map(\.id) == [Home.id])
                return nil
            } catch {
                return error
            }
        }
        try home.setTimes(home.file, born: before, changed: before)
        #expect(check(until: end) == nil)
        // Of another terminal, later. While it may still be there, that counts.
        let id = "22222222-2222-3333-4444-555555555555"
        try home.add(id, born: after, changed: after)
        #expect(check(until: end) == nil && check(until: nil) == unknown)
        let alive = try #require(ProcessRecord.read(getpid())).run
        #expect(check(alive, until: end) == unknown)
        // Empty, there is nothing in it. With something, it may be the one, and it is never the answer.
        try home.add(id, "", born: start.addingTimeInterval(10), changed: start.addingTimeInterval(10))
        #expect(check(until: end) == nil)
        try home.add(id, born: start.addingTimeInterval(10), changed: start.addingTimeInterval(20))
        #expect(check(until: end) == unknown)
    }

    @Test func `what cannot be seen in the folder of the conversations is a doubt, and not a session without any`() throws {
        let home = try Home(), brain = home.settings + "/antigravity-cli/brain"
        try Data().write(to: URL(filePath: brain + "/.DS_Store"))
        #expect(try home.traces().get().count == 1)
        #expect(try home.traces(limit: 2).get().count == 1 && home.traces(limit: 1) == .failure(.unreadable))
        // A conversation without anything yet.
        try FileManager.default.createDirectory(atPath: brain + "/22222222-2222-3333-4444-555555555555", withIntermediateDirectories: false)
        #expect(try home.traces().get().count == 1)
        for count in 1...Self.levels.count {
            let home = try Home()
            try home.link(([home.settings] + Self.levels.prefix(count)).joined(separator: "/"))
            #expect(home.traces() == .failure(.unreadable), "\(Self.levels[count - 1])")
        }
        try FileManager.default.removeItem(atPath: brain)
        #expect(home.traces() == .success([]))
        // Then what it keeps is somewhere else.
        try FileManager.default.removeItem(atPath: home.settings + "/antigravity-cli")
        #expect(home.traces() == .failure(.missing))
        try FileManager.default.removeItem(atPath: home.settings)
        #expect(home.traces() == .failure(.missing))
        #expect(throws: AgentFailure(.conversationUnknown, agent: .antigravity)) {
            let run = ProcessRun(pid: 999_997, seconds: 1, microseconds: 0)
            _ = try ConversationFinder(home: home.url).sources(
                of: [], silent: [SilentSession(agent: .antigravity, run: run, began: .now, ended: .now)]
            )
        }
    }

    /// For who keeps the settings in a folder that goes to other computers.
    @Test func `the settings themselves may be a link, and not to what is of someone else`() throws {
        let home = try Home()
        try home.link(home.settings)
        let found = try #require(try home.conversation().get())
        #expect(found.contains("/elsewhere-") && found.hasSuffix("/" + Self.levels.joined(separator: "/")))
        try FileManager.default.removeItem(atPath: home.settings)
        try FileManager.default.createSymbolicLink(atPath: home.settings, withDestinationPath: "/")
        #expect(home.conversation() == (getuid() == 0 ? .success(nil) : .failure(.unreadable)))
    }

    @Test func `only a plain file is the conversation`() throws {
        let home = try Home()
        try FileManager.default.removeItem(atPath: home.file)
        try #require(mkfifo(home.file, 0o600) == 0)
        #expect(home.conversation() == .failure(.unreadable))
        try FileManager.default.removeItem(atPath: home.file)
        try FileManager.default.createDirectory(atPath: home.file, withIntermediateDirectories: false)
        #expect(home.conversation() == .failure(.unreadable))
    }

    @Test func `one that began and is gone is a refusal, and one where nothing was said is left out`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url)
        func past(hasStarted: Bool) -> PastConversation {
            PastConversation(agent: .antigravity, id: Home.id, folder: nil, hasStarted: hasStarted, began: .now)
        }
        let sources = try finder.sources(of: [past(hasStarted: false)])
        guard sources.count == 1, case .file(let found) = sources[0].content else {
            Issue.record("no file")
            return
        }
        #expect(found.url.path == home.file && sources[0].agent == .antigravity)
        let unreadable = AgentFailure(.conversationUnreadable, agent: .antigravity)
        try home.link(home.file)
        #expect(throws: unreadable) { try finder.sources(of: [past(hasStarted: false)]) }
        try FileManager.default.removeItem(atPath: home.file)
        #expect(throws: unreadable) { try finder.sources(of: [past(hasStarted: true)]) }
        #expect(try finder.sources(of: [past(hasStarted: false)]).isEmpty)
    }
}
