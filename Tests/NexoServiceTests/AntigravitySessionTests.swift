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
            return .success(try AntigravitySession.conversation(id, home: url)?.path)
        } catch {
            return .failure(error)
        }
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
        for id in ["", ".", "..", "../brain/" + Home.id, Home.id + "/", Home.id + "/..", "../../../../../../../../../etc/passwd", String(repeating: "a", count: 36)] {
            #expect(home.conversation(id) == .failure(.unknownFormat))
        }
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
        #expect(found.path == home.file && sources[0].agent == .antigravity)
        let unreadable = AgentFailure(.conversationUnreadable, agent: .antigravity)
        try home.link(home.file)
        #expect(throws: unreadable) { try finder.sources(of: [past(hasStarted: false)]) }
        try FileManager.default.removeItem(atPath: home.file)
        #expect(throws: unreadable) { try finder.sources(of: [past(hasStarted: true)]) }
        #expect(try finder.sources(of: [past(hasStarted: false)]).isEmpty)
    }
}
