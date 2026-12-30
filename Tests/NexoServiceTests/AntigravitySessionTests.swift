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

    /// What Antigravity keeps about a plugin, as after `agy plugin install`.
    func install(_ plugin: String, manifest: String? = nil, config: String? = nil) throws {
        let folder = "\(settings)/config/plugins/\(plugin)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data(#"{"\#(plugin)":{"Stop":[{"type":"command","command":"x"}]}}"#.utf8).write(to: URL(filePath: folder + "/hooks.json"))
        try Data((manifest ?? #"{"imports":[{"name":"\#(plugin)"}]}"#).utf8).write(to: URL(filePath: settings + "/config/import_manifest.json"))
        if let config { try Data(config.utf8).write(to: URL(filePath: settings + "/config/config.json")) }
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
            .init(id: "", born: Date(timeIntervalSince1970: born), changed: Date(timeIntervalSince1970: changed))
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
            let session = SilentSession(agent: .antigravity, run: run, began: start, ended: end, seen: start)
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
        // What is no folder is no conversation, and does not count for the limit.
        #expect(try home.traces(limit: 1).get().map(\.id) == [Home.id])
        #expect(home.traces(limit: 0) == .failure(.unreadable))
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
                of: [], silent: [SilentSession(agent: .antigravity, run: run, began: .now, ended: .now, seen: .now)]
            )
        }
    }

    /// Whoever asked is not there anymore, and the place in the disk is for others.
    @Test func `the look at the conversations stops as soon as its time is over`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url)
        for number in 10..<60 { try home.add("000000\(number)-2222-3333-4444-555555555555", born: .now, changed: .now) }
        var looks = 0
        #expect(throws: SessionFailure.unreadable) {
            _ = try AntigravitySession.traces(home: home.url) {
                looks += 1
                return looks > 5
            }
        }
        #expect(looks == 6)
        // In the middle of the conversations too, after all the names.
        looks = 0
        #expect(throws: SessionFailure.unreadable) {
            _ = try AntigravitySession.traces(home: home.url) {
                looks += 1
                return looks > 60
            }
        }
        #expect(looks == 61)
        let session = SilentSession(agent: .antigravity, run: Self.gone, began: .now, ended: .now, seen: .now)
        #expect(throws: AgentFailure(.notGathered)) { try finder.sources(of: [], silent: [session]) { true } }
        let left = LeftAgent(run: Self.gone, conversation: nil, began: .now, gone: .now)
        #expect(finder.ending(of: left) { true } == nil)
        // As the door asks for it.
        let found = AgentDoor.Sources.local(finder).conversations([], [session], .init(awakeFor: .zero), GitCommand.Stop())
        #expect(throws: AgentFailure(.notGathered)) { try found.get() }
        let stop = GitCommand.Stop()
        stop.ask()
        #expect(throws: AgentFailure(.notGathered)) {
            try AgentDoor.Sources.local(finder).conversations([], [session], .init(awakeFor: .seconds(60)), stop).get()
        }
    }

    // MARK: The way back to a conversation

    @Test func `the hook runs only when Antigravity has the plugin of this app, and it is on`() throws {
        let plugin = AppChannel.current.pluginName
        func hasHook(_ name: String = plugin, manifest: String? = nil, config: String? = nil, _ change: (Home) throws -> Void = { _ in }) throws -> Bool {
            let home = try Home()
            try home.install(name, manifest: manifest, config: config)
            try change(home)
            return AntigravitySession.hasHook(of: plugin, home: home.url)
        }
        #expect(try hasHook() && hasHook(config: "{}"))
        #expect(try hasHook(config: #"{"disabledPlugins":["other"],"plugins":{"\#(plugin)":{"enabled":true}}}"#))
        #expect(try !hasHook("other"))
        #expect(try !hasHook(manifest: #"{"imports":[{"name":"other"}]}"#) && !hasHook(manifest: "{"))
        for config in [#"{"disabledPlugins":["\#(plugin)"]}"#, #"{"plugins":{"\#(plugin)":{"enabled":false}}}"#, #"{"plugins":{"\#(plugin)":{"disabled":true}}}"#, "["] {
            #expect(try !hasHook(config: config), "\(config)")
        }
        for name in ["config", "config/plugins/\(plugin)", "config/plugins/\(plugin)/hooks.json", "config/import_manifest.json"] {
            #expect(try !hasHook { try FileManager.default.removeItem(atPath: "\($0.settings)/\(name)") }, "\(name)")
            #expect(try !hasHook { try $0.link("\($0.settings)/\(name)") }, "\(name)")
        }
        #expect(!AntigravitySession.hasHook(of: plugin, home: URL(filePath: "/private/none-\(UUID().uuidString)")))
    }

    @Test func `an Antigravity that said nothing is no doubt when all that changed meanwhile goes, up to that change`() throws {
        let home = try Home(), other = "22222222-2222-3333-4444-555555555555", third = "33333333-2222-3333-4444-555555555555"
        let start = Date(timeIntervalSinceNow: -3600)
        func at(_ second: Double) -> Date { start.addingTimeInterval(second) }
        try home.setTimes(home.file, born: at(-600), changed: at(20))
        let finder = ConversationFinder(home: home.url), traces = try home.traces().get()
        func past(_ id: String, _ end: PastConversation.End = .open, agent: Agent = .antigravity) -> PastConversation {
            PastConversation(agent: agent, id: id, folder: nil, hasStarted: true, began: at(100), end: end)
        }
        func sources(
            _ conversations: [PastConversation], _ traces: [AntigravitySession.Trace]? = nil, canGoBack: Bool = true
        ) throws(AgentFailure) -> [ConversationSource] {
            try finder.sources(of: conversations, silent: [SilentSession(
                agent: .antigravity, run: Self.gone, began: .distantPast, ended: at(60), seen: at(10), canGoBack: canGoBack, traces: traces
            )])
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .antigravity), toResume = AgentFailure(.conversationToResume, agent: .antigravity)
        // Without the hook, going back to it would tell nothing.
        #expect(throws: unknown) { try sources([], traces) }
        try home.install(AppChannel.current.pluginName)
        #expect(throws: toResume) { try sources([], traces) }
        #expect(throws: unknown) { try sources([], traces, canGoBack: false) }
        // The files that changed since then are of this work too.
        #expect(try sources([past(Home.id)], traces).map(\.began) == [at(10)])
        #expect(try sources([past(Home.id)]).map(\.began) == [at(10)] && sources([past(Home.id)], []).map(\.began) == [at(100)])
        let mark = try #require(try AntigravitySession.conversation(Home.id, home: home.url)).mark()
        #expect(try sources([past(Home.id, .at(mark))], traces).count == 1)
        // It changed after the part that goes.
        try append("{}\n", to: home.file)
        try home.setTimes(home.file, born: at(-600), changed: at(30))
        #expect(throws: toResume) { try sources([past(Home.id, .at(mark))], home.traces().get()) }
        // Another one that does not go, and then two.
        try home.add(other, born: at(-600), changed: at(40))
        #expect(throws: toResume) { try sources([past(Home.id)]) }
        #expect(throws: unknown) { try sources([]) }
        #expect(try sources([past(Home.id), past(other)]).map(\.began) == [at(10), at(10)])
        try home.add(third, born: at(-600), changed: at(-100))
        #expect(throws: toResume) { try sources([past(Home.id), past(third)], [traces[0], .init(id: other, born: start, changed: at(40))]) }
    }

    // MARK: Up to where it was

    private static let gone = ProcessRun(pid: 999_997, seconds: 1, microseconds: 0)

    private func append(_ text: String, to file: String) throws {
        let handle = try #require(FileHandle(forWritingAtPath: file))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    @Test func `a file that grew is the same one, and one that lost something or is another is not`() throws {
        let home = try Home(), found = try #require(try AntigravitySession.conversation(Home.id, home: home.url))
        let mark = try found.mark(), marked = found.upTo(mark)
        #expect(mark.size == 3 && marked.end == mark && found.end == nil)
        #expect(try marked.open().readToEnd() == Data("{}\n".utf8))
        try append("{}\n", to: home.file)
        #expect(try marked.open().readToEnd() == Data("{}\n{}\n".utf8))
        // As a program does that writes a new one and puts it in the place of the old, which something else still has.
        try FileManager.default.linkItem(atPath: home.file, toPath: home.file + "-kept")
        try Data("{}\n{}\n{}\n".utf8).write(to: URL(filePath: home.file), options: .atomic)
        #expect(throws: SessionFailure.unreadable) { _ = try marked.open() }
        let other = found.upTo(try found.mark())
        #expect(try other.open().readToEnd()?.count == 9)
        let handle = try #require(FileHandle(forWritingAtPath: home.file))
        try handle.truncate(atOffset: 8)
        try handle.close()
        #expect(throws: SessionFailure.unreadable) { _ = try other.open() }
        try FileManager.default.removeItem(atPath: home.file)
        #expect(throws: SessionFailure.missing) { _ = try found.mark() }
    }

    /// As a program does that empties the file and writes another text in it.
    @Test func `a file that something else was written over is not the same one, however large`() throws {
        let edge = Int(SessionMark.edge)
        for size in [3, edge, edge + 5, edge * 3] {
            // The first byte, the last one, and the ones next to where each end stops.
            for place in Set([0, min(edge, size) - 1, max(0, size - edge), size - 1]) {
                let home = try Home(), text = [UInt8](repeating: 0x61, count: size)
                try Data(text).write(to: URL(filePath: home.file))
                let found = try #require(try AntigravitySession.conversation(Home.id, home: home.url)), marked = found.upTo(try found.mark())
                try append("depois", to: home.file)
                #expect(try marked.open().readToEnd()?.count == size + 6)
                let handle = try #require(FileHandle(forUpdatingAtPath: home.file))
                try handle.seek(toOffset: UInt64(place))
                try handle.write(contentsOf: Data([0x62]))
                try handle.close()
                #expect(throws: SessionFailure.unreadable, "\(size) \(place)") { _ = try marked.open() }
                // As it is now, it is another one.
                #expect(try found.upTo(found.mark()).open().readToEnd()?.count == size + 6)
            }
        }
    }

    @Test func `where an agent left its conversation is only told from what was there by then`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url), gone = Date(timeIntervalSinceNow: -100)
        func ending(_ id: String? = Home.id) -> AgentTrail.Ending? {
            let past = id.map { PastConversation(agent: .antigravity, id: $0, folder: nil, hasStarted: true, began: .now) }
            return finder.ending(of: LeftAgent(run: Self.gone, conversation: past, began: gone.addingTimeInterval(-100), gone: gone))
        }
        try home.setTimes(home.file, born: gone.addingTimeInterval(-500), changed: gone.addingTimeInterval(-10))
        let mark = try #require(try AntigravitySession.conversation(Home.id, home: home.url)).mark()
        #expect(ending() == .file(mark))
        // It was used again before anyone looked.
        try home.setTimes(home.file, born: gone.addingTimeInterval(-500), changed: gone.addingTimeInterval(1))
        #expect(ending() == nil)
        #expect(ending("22222222-2222-3333-4444-555555555555") == .file(nil))
        // Of one that said nothing, the ones that may have been its own.
        guard case .silent(let traces) = ending(nil) else {
            Issue.record("not looked at")
            return
        }
        #expect(traces.map(\.id) == [Home.id])
        try home.setTimes(home.file, born: gone.addingTimeInterval(-500), changed: gone.addingTimeInterval(-200))
        #expect(ending(nil) == .silent([]))
        try home.link(home.file)
        #expect(ending() == nil && ending(nil) == nil)
    }

    @Test func `what is there now does not make up for what was not there when the agent left`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url), unreadable = AgentFailure(.conversationUnreadable, agent: .antigravity)
        func sources(_ end: PastConversation.End, hasStarted: Bool) throws(AgentFailure) -> [ConversationSource] {
            try finder.sources(of: [
                PastConversation(agent: .antigravity, id: Home.id, folder: nil, hasStarted: hasStarted, began: .now, end: end),
            ])
        }
        func end(_ sources: [ConversationSource]) -> SessionMark? {
            if case .file(let file) = sources.first?.content { file.end } else { nil }
        }
        let mark = try #require(try AntigravitySession.conversation(Home.id, home: home.url)).mark()
        try append("{}\n", to: home.file)
        #expect(try end(sources(.at(mark), hasStarted: true)) == mark && end(sources(.open, hasStarted: true))?.size == 6)
        #expect(try sources(.open, hasStarted: true).map(\.hasSpeech) == [true] && sources(.open, hasStarted: false).map(\.hasSpeech) == [false])
        #expect(try sources(.at(nil), hasStarted: false).isEmpty)
        #expect(throws: unreadable) { try sources(.at(nil), hasStarted: true) }
        // Emptied, before or after it left.
        try #require(truncate(home.file, 0) == 0)
        let empty = try #require(try AntigravitySession.conversation(Home.id, home: home.url)).mark()
        for end in [PastConversation.End.open, .at(empty)] {
            #expect(throws: unreadable) { try sources(end, hasStarted: true) }
            #expect(try sources(end, hasStarted: false).count == 1)
        }
        try FileManager.default.removeItem(atPath: home.file)
        for hasStarted in [false, true] { #expect(throws: unreadable) { try sources(.at(mark), hasStarted: hasStarted) } }
    }

    @Test func `a conversation that another terminal said was its own is no doubt`() throws {
        let home = try Home(), finder = ConversationFinder(home: home.url), start = Date(timeIntervalSinceNow: -3600)
        try home.setTimes(home.file, born: start.addingTimeInterval(10), changed: start.addingTimeInterval(20))
        func check(_ claims: [ConversationClaim], traces: [AntigravitySession.Trace]? = nil) -> AgentFailure? {
            var session = SilentSession(agent: .antigravity, run: Self.gone, began: start, ended: start.addingTimeInterval(60), seen: start)
            session.claims = claims
            session.traces = traces
            do throws(AgentFailure) { _ = try finder.sources(of: [], silent: [session]) } catch { return error }
            return nil
        }
        func claim(_ id: String = Home.id, until end: Double) -> ConversationClaim {
            ConversationClaim(id: id, from: start, to: start.addingTimeInterval(end))
        }
        let unknown = AgentFailure(.conversationUnknown, agent: .antigravity), traces = try home.traces().get()
        for traces in [nil, traces] {
            #expect(check([], traces: traces) == unknown && check([claim(until: 30)], traces: traces) == nil)
            // That one had left by then, or said another.
            #expect(check([claim(until: 15)], traces: traces) == unknown && check([claim("other", until: 30)], traces: traces) == unknown)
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
