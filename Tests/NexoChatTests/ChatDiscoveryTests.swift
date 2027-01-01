import Foundation
@testable import NexoChat
import Testing

private let fakeEmail = "person" + "@" + "example.com"

/// Synthetic answers in the shape that each CLI documents. Nothing here opens one.
@Suite struct ChatDiscoveryTests {
    private static let account = "sample-account"

    private func object(_ json: String) throws -> WireObject { try Wire.decode(Data(json.utf8)) }

    /// Goes on with a discovery until it has an answer.
    private func answer(
        _ provider: ChatProvider, _ question: ChatDiscovery.Question, _ lines: [String], exitCode: Int32? = nil
    ) throws -> (answer: ChatDiscovery.Answer?, writes: [String]) {
        var discovery = try #require(ChatDiscovery(provider: provider, question: question))
        var writes = try discovery.start()
        for line in lines {
            let step = discovery.receive(Data(line.utf8))
            writes += step.writes
            if let answer = step.answer { return (answer, writes.map { String(decoding: $0, as: UTF8.self) }) }
        }
        return (exitCode.map { discovery.finished(exitCode: $0) }, writes.map { String(decoding: $0, as: UTF8.self) })
    }

    private func usage(_ answer: ChatDiscovery.Answer?) throws -> [ChatUsageWindow] {
        guard case .usage(let windows)? = answer else { throw ChatError.malformedLine }
        return windows
    }

    // MARK: Usage

    private static let hello = #"{"id":1,"result":{"userAgent":"codex/1.0.0"}}"#
    private static let signedIn = #"{"id":2,"result":{"account":{"type":"chatgpt","email":"\#(fakeEmail)","planType":"plus"},"requiresOpenaiAuth":true}}"#

    @Test func `Codex tells of each window of the account, and no message is sent for it`() throws {
        let (answer, writes) = try answer(.codex, .usage, [
            Self.hello, #"{"method":"account/rateLimits/updated","params":{}}"#, Self.signedIn,
            #"{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex":{"limitName":null,"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":7.5,"windowDurationMins":10080,"resetsAt":null}},"codex_other":{"limitName":"Sample model","primary":{"usedPercent":0,"windowDurationMins":60,"resetsAt":1900000000},"secondary":null}}}}"#,
        ])
        let windows = try usage(answer)
        #expect(windows.map(\.id) == ["codex.primary", "codex.secondary", "codex_other.primary"])
        #expect(windows.map(\.kind) == [.fiveHours, .week, .other] && windows.map(\.usedPercent) == [25, 7.5, 0])
        #expect(windows.map(\.group) == [nil, nil, "Sample model"] && windows[1].resetsAt == nil)
        #expect(windows[0].resetsAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(writes.count == 4 && !writes.contains { $0.contains("thread/") || $0.contains("turn/") })
        #expect(writes[2].contains(#""refreshToken""# + ":" + "false"))
    }

    @Test func `who is not signed in, and who pays for what is used, have no window`() throws {
        func answer(_ account: String) throws -> ChatDiscovery.Answer? {
            try self.answer(.codex, .usage, [Self.hello, #"{"id":2,"result":\#(account)}"#]).answer
        }
        #expect(try answer(#"{"account":null,"requiresOpenaiAuth":true}"#) == .signedOut)
        #expect(try answer(#"{"account":null,"requiresOpenaiAuth":false}"#) == .unsupported)
        #expect(try answer(#"{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}"#) == .unsupported)
        #expect(try self.answer(.codex, .usage, [Self.hello, Self.signedIn, #"{"id":3,"result":{"rateLimits":{"primary":null,"secondary":null}}}"#]).answer == .unsupported)
        #expect(try self.answer(.codex, .usage, [Self.hello, Self.signedIn, #"{"id":3,"error":{"code":-32601,"message":"x"}}"#]).answer == .unsupported)
        #expect(try self.answer(.codex, .usage, [Self.hello, Self.signedIn, #"{"id":3,"error":{"code":-32603,"message":"x"}}"#]).answer == .failed)
    }

    @Test(arguments: [
        #""usedPercent":-1"#, #""usedPercent":101"#, #""usedPercent":"25""#, #""usedPercent":true"#, #""windowDurationMins":300"#,
        #""usedPercent":1,"resetsAt":-5"#, #""usedPercent":1,"resetsAt":1900000000000"#, #""usedPercent":1,"resetsAt":"soon""#,
        #""usedPercent":1,"windowDurationMins":0"#, #""usedPercent":1,"windowDurationMins":9223372036854775807"#,
    ])
    func `one value out of range takes the whole answer away`(_ fields: String) throws {
        let limits = #"{"rateLimits":{"primary":{"usedPercent":10},"secondary":{\#(fields)}}}"#
        #expect(ChatUsageReader.codex(try object(limits)) == nil)
    }

    @Test func `too many limits are not a list of windows`() throws {
        let many = (0..<17).map { #""l\#($0)":{"primary":{"usedPercent":1}}"# }.joined(separator: ",")
        #expect(ChatUsageReader.codex(try object(#"{"rateLimitsByLimitId":{\#(many)}}"#)) == nil)
    }

    @Test func `Antigravity answers with what is left, and only when it ended well`() throws {
        let lines = [
            #"{"groups":[{"name":"Sample models","buckets":["#,
            #"{"id":"b-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2030-03-17T17:46:40Z"},"#,
            #"{"id":"b-week","window":"weekly","remaining_fraction":0,"reset_time":"0001-01-01T00:00:00Z"}]},"#,
            #"{"name":"Off","disabled":true,"buckets":[{"id":"x","remaining_fraction":7}]}]}"#,
        ]
        let windows = try usage(try answer(.antigravity, .usage, lines, exitCode: 0).answer)
        #expect(windows.map(\.usedPercent) == [25, 100] && windows.map(\.kind) == [.fiveHours, .week])
        #expect(windows[0].resetsAt == Date(timeIntervalSince1970: 1_900_000_000) && windows[1].resetsAt == nil)
        #expect(windows[0].group == "Sample models")
        #expect(try answer(.antigravity, .usage, lines, exitCode: 1).answer == .failed)
        #expect(try answer(.antigravity, .usage, Array(lines.dropLast()), exitCode: 0).answer == .failed)
        #expect(try answer(.antigravity, .usage, [], exitCode: 0).answer == .failed)
        #expect(try answer(.antigravity, .usage, [#"{"groups":[]}"#], exitCode: 0).answer == .unsupported)
        #expect(ChatUsageReader.antigravity(try object(#"{"groups":[{"buckets":[{"id":"a","remaining_fraction":1.5}]}]}"#)) == nil)
    }

    @Test func `Claude Code tells of one window with an answer, and only when that was proven`() throws {
        func events(usage: Bool, _ info: String, session: String = claudeSession) throws -> [ChatEvent] {
            var adapter = try claude(ChatControlEvidence(
                provider: .claudeCode, version: "1.0.0", accountID: Self.account, permissionReplies: true, permissionModes: [.ask], usage: usage
            ))
            return try adapter.read(#"{"type":"rate_limit_event","session_id":"\#(session)","rate_limit_info":{\#(info)}}"#).events
        }
        let info = #""status":"allowed","rateLimitType":"five_hour","utilization":0.5,"resetsAt":1900000000"#
        let window = try #require(ChatUsageWindow(
            id: "five_hour", kind: .fiveHours, minutes: 300, usedPercent: 50, resetsAt: Date(timeIntervalSince1970: 1_900_000_000)
        ))
        #expect(try events(usage: true, info) == [.usageObserved(window)])
        #expect(try events(usage: false, info).isEmpty)
        #expect(try events(usage: true, info, session: "another").isEmpty)
        // It does not always say how much.
        #expect(try events(usage: true, #""status":"allowed","rateLimitType":"five_hour","resetsAt":1900000000"#).isEmpty)
        #expect(try events(usage: true, #""rateLimitType":"five_hour","utilization":50"#).isEmpty)
        #expect(ChatDiscovery(provider: .claudeCode, question: .usage) == nil)
    }

    private func claude(_ evidence: ChatControlEvidence, commands: String = "{}") throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode, version: "1.0.0", accountID: Self.account, evidence: evidence)
        _ = try adapter.apply(.applySelection(ChatSelection()))
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: true))
        _ = try adapter.read(#"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#)
        return adapter
    }

    // MARK: Skills

    @Test func `Codex tells of the skills of this folder and of no other`() throws {
        let long = String(repeating: "x", count: 5000)
        let answer = #"{"data":[{"cwd":"/elsewhere","skills":[{"name":"other","description":"x"}],"errors":[]},{"cwd":"/workspace/example","errors":[],"skills":[{"name":"review","description":"Looks\n at it","interface":{"displayName":"Review"},"scope":"repo","path":"/private/review/SKILL.md","enabled":true},{"name":"old","description":"\#(long)","scope":"user","enabled":false}]}]}"#
        let (found, writes) = try self.answer(.codex, .skills(folder: "/workspace/example"), [Self.hello, #"{"id":2,"result":\#(answer)}"#])
        guard case .skills(let list)? = found else { throw ChatError.malformedLine }
        #expect(list.offers.map(\.invocation) == ["$review", "$old"] && !list.isIncomplete)
        #expect(list.offers[0].title == "Review" && list.offers[0].description == "Looks at it" && list.offers[0].source == .project)
        #expect(!list.offers[1].isEnabled && list.offers[1].description.utf8.count == 1024)
        #expect(!String(describing: list).contains("/private"))
        #expect(writes.last?.contains(#""cwds":["/workspace/example"]"#) == true)
        #expect(try self.answer(.codex, .skills(folder: "/gone"), [Self.hello, #"{"id":2,"result":\#(answer)}"#]).answer == .failed)
    }

    @Test func `a list has an end, and what cannot be used stays out of it`() throws {
        func list(_ commands: [String]) throws -> ChatSkillList {
            try #require(ChatSkillList.claude(try object(#"{"commands":[\#(commands.joined(separator: ","))]}"#)))
        }
        let many = try list((0..<600).map { #"{"name":"c\#($0)","description":"","argumentHint":""}"# })
        #expect(many.offers.count == 512 && many.isIncomplete)
        let some = try list([
            #"{"name":"deploy","description":"Goes out","argumentHint":"[place]"}"#, #"{"name":"deploy","description":"Again"}"#,
            #"{"name":"two words"}"#, #"{"name":"a\nb"}"#, #"{"description":"no name"}"#, #"{"name":"compact","builtin":true}"#,
        ])
        #expect(some.offers.map(\.invocation) == ["/deploy", "/compact"] && some.isIncomplete)
        #expect(some.offers.map(\.source) == [.other, .system] && some.offers[0].argumentHint == "[place]")
    }

    @Test func `Claude Code answers by its first request, and Antigravity only in a session`() throws {
        var discovery = try #require(ChatDiscovery(provider: .claudeCode, question: .skills(folder: sampleFolder)))
        let request = try object(String(decoding: try #require(try discovery.start().first), as: UTF8.self))
        let id = try #require(request["request_id"] as? String)
        #expect(discovery.receive(Data("not of the protocol".utf8)).answer == nil)
        let reply = #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":{"commands":[{"name":"review","description":"x"}]}}}"#
        guard case .skills(let list)? = discovery.receive(Data(reply.utf8)).answer else { throw ChatError.malformedLine }
        #expect(list.offers.map(\.name) == ["review"])
        #expect(ChatDiscovery(provider: .antigravity, question: .skills(folder: sampleFolder)) == nil)
    }

    @Test func `a CLI that only talks has no answer`() throws {
        let noise = Array(repeating: #"{"method":"noise","params":{}}"#, count: 2000)
        #expect(try answer(.codex, .usage, noise).answer == .failed)
        #expect(try answer(.antigravity, .usage, Array(repeating: String(repeating: "x", count: 1 << 16), count: 20)).answer == .failed)
    }
}
