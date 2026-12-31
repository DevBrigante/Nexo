import Foundation
@testable import NexoChat
import Testing

private typealias Problem = ChatConfigurationError
private let workspace = UUID()

/// Made up, and in pieces so that nothing takes them for real ones.
private let fakeKey = "sk" + "-" + "example0example1example2"
private let fakeToken = "gh" + "p_" + "example0example1example2"
private let fakeMixed = "aB3" + String(repeating: "xY7z", count: 10)
private let fakeEmail = "someone" + "@" + "example.com"
private let fakeLogin = "user" + ":" + "short"
private let gitHost = "git" + "@" + "example.com"
private let keyName = "api" + "_key"
private let fakeHeader = "X-Api-Key" + ": " + "short"
private let fakeKeyOption = keyName + "=" + "short"

private func server(
    _ program: String = "npx", _ arguments: [String] = [], name: String = "sample", scope: ChatMCPServer.Scope = .everywhere,
    environment: [String] = []
) throws(ChatConfigurationError) -> ChatMCPServer {
    try ChatMCPServer(
        name: name, scope: scope, transport: .stdio(program: program, arguments: arguments), environment: environment,
        providers: [.claudeCode], isEnabled: true
    )
}

private func remote(_ url: String) throws(ChatConfigurationError) -> ChatMCPServer {
    try ChatMCPServer(name: "remote", scope: .everywhere, transport: .http(url: url), providers: [.codex])
}

@Suite struct ChatSettingsTests {
    @Test func fullAccessForNewChatsNeedsAnAnswer() throws {
        var settings = ChatSettings()
        #expect(settings.defaultPermissionMode == .ask)
        #expect(throws: Problem.confirmationRequired) { try settings.setDefaultPermissionMode(.fullAccess) }
        #expect(settings.defaultPermissionMode == .ask)
        try settings.setDefaultPermissionMode(.acceptEdits)
        try settings.setDefaultPermissionMode(.fullAccess, confirmed: true)
        #expect(settings.defaultPermissionMode == .fullAccess)
        settings.removeGrants()
        #expect(settings.defaultPermissionMode == .ask)
    }

    @Test func anAccountHasNothingPrivate() throws {
        for name in [fakeEmail, "Work \(fakeEmail)", fakeKey, fakeToken, "Bearer " + fakeMixed] {
            #expect(throws: Problem.privateData) { try ChatAccount(provider: .codex, kind: .isolated, name: name) }
        }
        for name in ["", "  ", "two\nlines", String(repeating: "x", count: 101)] {
            #expect(throws: Problem.invalidName) { try ChatAccount(provider: .codex, kind: .isolated, name: name) }
        }
        var account = try ChatAccount(provider: .codex, kind: .isolated, name: "Trabalho @ casa")
        #expect(throws: Problem.privateData) { try account.rename(fakeEmail) }
        #expect(account.name == "Trabalho @ casa")
    }

    @Test func onlyClaudeHasAStatusLineToAgreeTo() throws {
        var claude = try ChatAccount(provider: .claudeCode, kind: .system, name: "Claude")
        #expect(!claude.allowsStatusLine)
        try claude.setStatusLine(allowed: true)
        #expect(claude.allowsStatusLine)
        var codex = try ChatAccount(provider: .codex, kind: .system, name: "Codex")
        #expect(throws: Problem.unsupported) { try codex.setStatusLine(allowed: true) }
        let forged = try JSONEncoder().encode(claude)
        let text = String(decoding: forged, as: UTF8.self).replacing("claudeCode", with: "codex")
        #expect(try !JSONDecoder().decode(ChatAccount.self, from: Data(text.utf8)).allowsStatusLine)
    }

    @Test func anAccountIDCannotNameAnotherFolder() throws {
        let account = try ChatAccount(provider: .codex, kind: .isolated, name: "One")
        let good = String(decoding: try JSONEncoder().encode(account), as: UTF8.self)
        for id in ["../../elsewhere", "", account.id.uppercased()] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(ChatAccount.self, from: Data(good.replacing(account.id, with: id).utf8))
            }
        }
    }

    @Test func favoritesFollowTheirAccount() throws {
        var settings = ChatSettings()
        let one = try ChatAccount(provider: .codex, kind: .system, name: "One")
        let two = try ChatAccount(provider: .codex, kind: .isolated, name: "Two")
        try settings.add(one)
        try settings.add(two)
        #expect(throws: Problem.duplicate) { try settings.add(one) }
        #expect(throws: Problem.duplicate) { try settings.add(ChatAccount(provider: .codex, kind: .system, name: "Three")) }
        try settings.add(ChatFavorite(accountId: one.id, modelId: "model-1"))
        try settings.add(ChatFavorite(accountId: two.id, modelId: "model-1"))
        try settings.add(ChatFavorite(accountId: two.id, modelId: "model-1"))
        #expect(settings.favorites.count == 2)
        #expect(throws: Problem.unknownAccount) { try settings.add(ChatFavorite(accountId: "none", modelId: "model-1")) }
        #expect(throws: Problem.invalidName) { try settings.add(ChatFavorite(accountId: one.id, modelId: "")) }
        settings.removeAccount(two.id)
        #expect(settings.favorites == [ChatFavorite(accountId: one.id, modelId: "model-1")])
    }
}

@Suite struct ChatMCPServerTests {
    @Test(arguments: [
        ("npx", ["-y", "@modelcontextprotocol/server-sequential-thinking"]),
        ("/Applications/My Tools/bin/server", ["--max-tokens", "100", "--token-file", "/tmp/example"]),
        ("docker", ["run", "-i", "--rm", "-e", "GITHUB_TOKEN", "example/image@sha256:" + String(repeating: "0a", count: 32)]),
        ("npx", ["mcp-remote", "https://example.com/mcp", "--header", "Authorization: Bearer ${EXAMPLE_TOKEN}"]),
        ("uvx", ["--from", "git+ssh://\(gitHost)/tools", "tool", "--\(keyName)=${EXAMPLE_KEY}"]),
        ("bash", ["/opt/example/start.sh", "-c"]),
    ])
    func acceptsAProgramAndItsArguments(_ program: String, _ arguments: [String]) throws {
        let server = try server(program, arguments, environment: ["EXAMPLE_TOKEN"])
        #expect(try JSONDecoder().decode(ChatMCPServer.self, from: JSONEncoder().encode(server)) == server)
    }

    @Test(arguments: [
        "", "npx -y example", "/usr/bin/env npx -y example", "a;b", "$(example)", "`example`", "/bin/a|b", "./example", "tools/example",
        "~/example", "-c", "/opt/../bin/example", "/opt/", "one\ntwo",
    ])
    func refusesACommandLineInPlaceOfAProgram(_ program: String) {
        #expect(throws: Problem.invalidProgram) { try server(program) }
    }

    @Test(arguments: [
        ("sh", ["-c", "example"]), ("/bin/zsh", ["-lc", "example"]), ("/usr/bin/env", ["bash", "-e", "-c", "example"]),
        ("fish", ["--command=example"]),
    ])
    func refusesAShellThatReadsText(_ program: String, _ arguments: [String]) {
        #expect(throws: Problem.shellCommand) { try server(program, arguments) }
    }

    @Test(arguments: [
        [fakeKey], ["--key", fakeToken], ["--token", "short"], ["--" + fakeKeyOption], [fakeKeyOption.uppercased()], ["--header", fakeHeader],
        ["--header", "Authorization: Bearer short"], ["--password=${EXAMPLE}more"], ["--token=${EXAMPLE:-short}"], [fakeMixed],
        ["postgres://\(fakeLogin)@example.com/db"], ["--user", fakeEmail],
    ])
    func refusesSecretsInArguments(_ arguments: [String]) {
        #expect(throws: Problem.privateData) { try server("npx", arguments) }
    }

    @Test func theEnvironmentHasOnlyNames() throws {
        #expect(try server(environment: ["EXAMPLE_TOKEN", "_other1"]).environment.count == 2)
        for name in ["EXAMPLE=value", "${EXAMPLE}", "", "1A", "A B", "É"] {
            #expect(throws: Problem.invalidVariable) { try server(environment: [name]) }
        }
        #expect(throws: Problem.invalidVariable) { try server(environment: ["A", "A"]) }
        #expect(throws: Problem.privateData) { try server(environment: [fakeToken]) }
    }

    @Test func refusesAddressesWithSecretsOrOfAnotherKind() throws {
        _ = try remote("https://example.com/mcp?project=sample")
        _ = try remote("http://localhost:3000/sse")
        for url in ["", "example.com", "ftp://example.com", "file:///etc/hosts", "https://", "https://example.com/a b",
                    "https://example.com/#part", "https://example.com/${EXAMPLE}", "javascript:alert(1)"] {
            #expect(throws: Problem.invalidURL) { try remote(url) }
        }
        for url in ["https://\(fakeLogin)@example.com", "https://\(gitHost)", "https://example.com/?" + fakeKeyOption,
                    "https://example.com/?key=short", "https://example.com/?a=" + fakeKey, "https://example.com/s/\(fakeMixed)/mcp"] {
            #expect(throws: Problem.privateData) { try remote(url) }
        }
    }

    @Test func namesAreUniqueWhereTheyMeet() throws {
        for name in ["", "Sample", "1a", "a.b", "nexo_terminal", "nexo", String(repeating: "a", count: 49)] {
            #expect(throws: Problem.invalidName) { try server(name: name) }
        }
        var list = ChatMCPServers()
        try list.add(server(name: "a", scope: .workspace(workspace)))
        try list.add(server(name: "a", scope: .workspace(UUID())))
        #expect(throws: Problem.duplicate) { try list.add(server(name: "a")) }
        try list.add(server(name: "b"))
        #expect(throws: Problem.duplicate) { try list.add(server(name: "b", scope: .workspace(workspace))) }
        #expect(Set(list.enabled(in: workspace, for: .claudeCode).map(\.name)) == ["a", "b"])
        #expect(list.enabled(in: UUID(), for: .claudeCode).map(\.name) == ["b"])
        #expect(list.enabled(in: workspace, for: .codex).isEmpty)
        list.turnOff()
        #expect(list.enabled(in: workspace, for: .claudeCode).isEmpty)
    }

    @Test func whatIsMissingInAFileGivesNothing() throws {
        let server = try server(scope: .workspace(workspace))
        var fields = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? [String: Any])
        fields["isEnabled"] = "yes"
        fields["providers"] = ["other"]
        let read = try JSONDecoder().decode(ChatMCPServer.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!read.isEnabled && read.providers.isEmpty)
        // It does not become one for every project.
        fields["workspaceID"] = "damaged"
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ChatMCPServer.self, from: JSONSerialization.data(withJSONObject: fields))
        }
    }
}
