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
private let variable = "GITHUB" + "_TOKEN"
private let tokenHeader = "X-Auth" + "-Token"
private let passwordName = "pass" + "word"
private let jsonName = "api" + "Key"
private let fileName = "private" + "Key"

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
        ("bash", ["-o", "pipefail", "/opt/example/start.sh", "-c", "/etc/example.conf"]),
        ("env", ["-u", "sh", "MODE=fast", "example", "-S", "-c"]),
        ("env", ["-i", "node", "server.js"]),
        ("pwsh", ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "/opt/example/start.ps1", "-c"]),
        ("fish", ["--no-config", "/opt/example/start.fish"]),
        ("docker", ["run", "-v", "/opt/server.key:/etc/server.key", "--env=\(variable)", "-e", "\(variable)=${EXAMPLE_TOKEN}", "example"]),
        ("example", ["--header=X-Api-Key: ${EXAMPLE_KEY}", "--header=Authorization: Token ${EXAMPLE_TOKEN}"]),
        ("example", ["--header=Accept: application/json", "--author=me", "--design=blue", "--monkey=1", "--keyboard", "us"]),
        ("example", ["--no-auth", "serve", "--auth=oauth", "--sort-key", "name", "--public-key=abc", "--max-tokens=100"]),
        ("example", ["--tls-key", "/etc/example/server.key", "--tls-key=/etc/example/server.key"]),
        ("example", [#"{"\#(jsonName)":"${EXAMPLE_KEY}","maxTokens":100,"auth":null,"signature":""}"#]),
        ("npm", ["run", "auth:login"]),
        ("example", ["--jira-project-key", "ABC", "--space-key", "DOC", "-e", "JIRA_PROJECT_KEY=ABC", "--jql=issueKey=ABC-1"]),
        ("example", ["--default-project-key=ABC", "--confluence-space-key", "DOC", "--ssh-key", "./dev.pem", "--ssh-key=./id_rsa"]),
        ("example", ["--auth=basic", "--auth", "oauth2", "--password=none", #"{"\#(jsonName)":false}"#]),
        ("example", ["--header=\(tokenHeader): Bearer ${EXAMPLE_TOKEN}", "--header", "\(tokenHeader): Token ${EXAMPLE_TOKEN}"]),
        ("example", ["--auth=browser", "--ssh-key", "keys/dev.pem", "--private-key", "/etc/key.pem", "--ssh-key=~/.ssh/id_ed25519"]),
        ("example", ["-e", "GOOGLE_APPLICATION_CREDENTIALS=/opt/sa.json", "--credentials", "../sa.json", #"{"\#(fileName)":"a/b.key"}"#]),
        ("npx", ["mcp-remote", "https://example.com/mcp?author=me&auth=none&size=2"]),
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
        ("fish", ["--command=example"]), ("fish", ["-C", "example"]), ("fish", ["--init-command", "example"]),
        ("bash", ["-o", "pipefail", "-c", "example"]), ("bash", ["-O", "extglob", "-c", "example"]),
        ("bash", ["+O", "extglob", "-eo", "pipefail", "-c", "example"]), ("bash", ["--rcfile", "/etc/example", "-c", "example"]),
        ("/bin/BASH", ["-c", "example"]), ("env", ["-u", "sh", "bash", "-c", "example"]), ("env", ["MODE=fast", "bash", "-c", "example"]),
        ("env", ["-S", "bash -c example"]), ("/usr/bin/env", ["-iS", "example"]), ("env", ["-u", "MODE", "--split-string=example"]),
        ("env", ["-Sexample"]), ("pwsh", ["-Command", "example"]), ("pwsh", ["-NoProfile", "-c", "example"]),
        ("powershell", ["-ExecutionPolicy", "Bypass", "-EncodedCommand", "example"]),
    ])
    func refusesAShellThatReadsText(_ program: String, _ arguments: [String]) {
        #expect(throws: Problem.shellCommand) { try server(program, arguments) }
    }

    @Test(arguments: [
        [fakeKey], ["--key", fakeToken], ["--token", "short"], ["--" + fakeKeyOption], [fakeKeyOption.uppercased()], ["--header", fakeHeader],
        ["--header", "Authorization: Bearer short"], ["--password=${EXAMPLE}more"], ["--token=${EXAMPLE:-short}"], [fakeMixed],
        ["postgres://\(fakeLogin)@example.com/db"], ["--user", fakeEmail],
        ["--header=" + fakeHeader], ["--header=Authorization: Token short"], ["--env=\(variable)=short"], ["-e", "OPENAI_KEY=short"],
        ["--openai-key", "short"], ["--auth=short"], ["--auth", "short"], ["--header=X-Auth: short"], ["--signature=short"],
        [#"{"\#(jsonName)":"short"}"#], [#"{"env": {"\#(variable)" : "short"}}"#], [#"{"a":"${EXAMPLE}","\#(jsonName)":"short"}"#],
        [#"{\"\#(jsonName)\":\"short\"}"#], ["--config=" + #"{"auth":"short"}"#],
        ["mcp-remote", "https://example.com/mcp?auth=short"], ["mcp-remote", "https://example.com/mcp?size=2&sig=short"],
        ["--password=,short"], ["--password=\"short"],
        ["--use-token", "short"], ["--with-api-key", "short"], ["--project-key", "short"], ["PROJECT_KEY=ABCDEFGHIJKL"],
        ["--openai-key", "/ab+cd/ef0123=="], ["--openai-key=/abcd/ef0123"], ["--private-key", "ab/cd/ef0123"], ["--ssh-key", "~/abcd"],
        ["--\(keyName)=abc123.key"], ["--credentials=abc123.json"], ["--ssh-key", "id_rsa"], ["--ssh-key", "dev.pem"],
        ["--\(keyName)=account/abc123.key"], ["--openai-key=account/abc123.json"], ["--signing-key", "/etc/example/abc123.pem"],
        ["--api-credentials", "/opt/sa.json"], ["ACCESS_TOKEN_CREDENTIALS=/opt/sa.json"],
        ["--signing-project-key=ABC-1"], ["--secret-space-key", "DOC"], ["API_PROJECT_KEY=ABC"],
        ["--\(passwordName)=browser"], ["--token", "browser"], ["--openai-key", "browser"], ["--\(passwordName)=oauth2"],
        ["--\(passwordName)", "token"], ["--\(passwordName)=basic"], ["--token", "bearer"], ["--\(passwordName)", "yes"],
        ["--credentials", "/abcd/ef0123"], ["OPENAI_KEY=short /etc/key.pem"], ["--password", "keys/dev.pem"], ["--ssh-key", "ab+cd/ef.pem"],
    ])
    func refusesSecretsInArguments(_ arguments: [String]) {
        let error = #expect(throws: Problem.self) { try server("npx", arguments) }
        #expect(error == .privateData)
        #expect(error.map { !String(reflecting: $0).contains("short") } == true)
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
        _ = try remote("https://example.com/mcp?auth=none&author=me&design=blue&sort-key=name")
        for url in ["", "example.com", "ftp://example.com", "file:///etc/hosts", "https://", "https://example.com/a b",
                    "https://example.com/#part", "https://example.com/${EXAMPLE}", "javascript:alert(1)"] {
            #expect(throws: Problem.invalidURL) { try remote(url) }
        }
        for url in ["https://\(fakeLogin)@example.com", "https://\(gitHost)", "https://example.com/?" + fakeKeyOption,
                    "https://example.com/?key=short", "https://example.com/?auth=short", "https://example.com/?a=1&sig=short",
                    "https://example.com/?X-Signature=short", "https://example.com/?openai-key=short", "https://example.com/?a=" + fakeKey, "https://example.com/s/\(fakeMixed)/mcp"] {
            #expect(throws: Problem.privateData) { try remote(url) }
        }
    }

    @Test func aHeaderOnlyTellsWhereItsValueIs() throws {
        typealias Header = ChatMCPServer.Header
        let bearer = try Header(name: "Authorization", value: "Bearer ${EXAMPLE_TOKEN}")
        let key = try Header(name: "X-Api-Key", value: "${EXAMPLE_KEY}")
        #expect(bearer.variable == "EXAMPLE_TOKEN" && key.variable == "EXAMPLE_KEY")
        for value in ["short", "Bearer short", "", "${A}${B}", "${A} short", "Bearer ${A:-short}", "$A", "${A}\nX: ${B}", fakeMixed] {
            #expect(throws: Problem.invalidHeader) { try Header(name: "Authorization", value: value) }
            // Also when the name says nothing.
            #expect(throws: Problem.invalidHeader) { try Header(name: "X-Region", value: value) }
        }
        #expect(throws: Problem.privateData) { try Header(name: "Authorization", value: "${\(fakeToken)}") }
        for name in ["", "Two Words", "A:", "É", "A\n"] { #expect(throws: Problem.invalidHeader) { try Header(name: name, value: "${A}") } }

        func remote(_ url: String, _ headers: [Header]) throws -> ChatMCPServer {
            try ChatMCPServer(
                name: "remote", scope: .everywhere, transport: .http(url: url, headers: headers), environment: ["OTHER"], providers: []
            )
        }
        let server = try remote("https://example.com/mcp", [bearer, key])
        #expect(server.variables == ["OTHER", "EXAMPLE_TOKEN", "EXAMPLE_KEY"])
        #expect(try JSONDecoder().decode(ChatMCPServer.self, from: JSONEncoder().encode(server)) == server)
        _ = try remote("http://localhost:3000/mcp", [bearer])
        #expect(throws: Problem.invalidURL) { try remote("http://example.com/mcp", [bearer]) }
        #expect(throws: Problem.invalidHeader) { try remote("https://example.com", [key, Header(name: "x-api-key", value: "${B}")]) }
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
