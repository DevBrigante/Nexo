import Foundation
@testable import NexoCodex
import NexoTestSupport
import Testing

@Suite struct CodexOptionsTests {
    @Test(arguments: [
        [], ["explique isto"], ["--", "--profile"], ["resume"], ["resume", "--last"], ["fork"], ["-m", "exec"], ["-mgpt"],
        ["-c", "model=\"x\"", "faça login"], ["--search", "olá"], ["-i", "a.png", "b.png", "--", "login"], ["-i", "a.png", "login"],
        ["--image=a.png", "diga"], ["diga", "exec"], ["-C", "/tmp"], ["-a", "never"], ["--model", "--profile"], [""], ["-"],
        ["--approve-for-me"], ["resume", "--add-directory"],
    ])
    func `what opens a conversation in the terminal is linked`(arguments: [String]) {
        #expect(CodexOptions(arguments).opening == .linked)
    }

    @Test(arguments: [
        ["--add-dir", "/tmp"], ["--add-dir=/tmp"], ["--worktree"], ["--worktree=a"], ["--profile", "x"], ["-p", "x"], ["-px"], ["-p=x"],
        ["resume", "--add-dir", "/tmp"], ["diga", "--profile=x"], ["--remote", "ws://a"], ["--oss"], ["--no-daemon"], ["agents"],
        ["resume", "--approve-for-me"],
    ])
    func `an option that does not work with a server opens the plain one`(arguments: [String]) {
        #expect(CodexOptions(arguments).opening == .plain)
    }

    @Test(arguments: [
        ["login"], ["exec", "--profile", "x", "diga"], ["e"], ["mcp", "list"], ["--version"], ["-V"], ["--help"], ["-h"], ["resume", "--help"],
        ["-c", "a=1", "exec"], ["app-server"], ["cloud"], ["-m", "gpt", "exec"],
    ])
    func `what opens no conversation is left alone`(arguments: [String]) {
        #expect(CodexOptions(arguments).opening == .unrelated)
    }

    @Test func `the server gets the settings of the person, in the same order`() {
        let options = CodexOptions(["-c", "a=1", "--enable", "b", "-cc=2", "--config=d=3", "diga", "--disable=e", "--", "-c", "f=4"])
        #expect(options.settings == ["--config", "a=1", "--enable", "b", "--config", "c=2", "--config", "d=3", "--disable", "e"])
        #expect(!options.hasFolder)
        #expect(CodexOptions(["-C", "/tmp"]).hasFolder && CodexOptions(["--cd=/tmp"]).hasFolder && CodexOptions(["-C/tmp"]).hasFolder)
        // One without its value is for Codex to complain of.
        #expect(CodexOptions(["-c"]).settings.isEmpty && CodexOptions(["-c"]).opening == .linked)
    }

    @Test func `nothing that Codex is started with is written, or answers for the person`() {
        let server = CodexLaunch.server(
            address: "unix:///tmp/a.sock", settings: ["--config", "a=1"], helper: "/Applications/Nexo \"2\"\\.app/nexo-mcp", home: "/tmp/b"
        )
        #expect(server == [
            "--config", "a=1", "-c", #"mcp_servers.nexo_terminal.command="/Applications/Nexo \"2\"\\.app/nexo-mcp""#,
            "-c", "mcp_servers.nexo_terminal.tool_timeout_sec=180", "-c", #"mcp_servers.nexo_terminal.env.NEXO_HOME="/tmp/b""#,
            "app-server", "--listen", "unix:///tmp/a.sock",
        ])
        #expect(!server.contains { $0.contains("approv") || $0.contains("trust") })
        #expect(CodexLaunch.interface(address: "unix:///tmp/a.sock", folder: "/tmp/olá mundo") == [
            "--remote", "unix:///tmp/a.sock", "-c", #"tui.terminal_title=["thread-id"]"#, "-C", "/tmp/olá mundo",
        ])
        #expect(!CodexLaunch.interface(address: "unix:///tmp/a.sock", folder: nil).contains("-C"))
        #expect(CodexLaunch.quoted("a\n\u{7F}é") == #""a\u000A\u007Fé""#)
    }

    @Test func `the codex of the person is the first one in the PATH that runs`() throws {
        let base = TestFolder.new("path"), files = FileManager.default
        defer { try? files.removeItem(at: base) }
        func add(_ path: String, _ mode: Int) throws {
            let file = base.appending(path: path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        let root = base.path
        try files.createDirectory(at: base.appending(path: "folder/codex"), withIntermediateDirectories: true)
        try add("unreadable/codex", 0o644)
        try add("one/codex", 0o755)
        try add("two/codex", 0o755)
        let path = "\(root)/none:\(root)/folder:\(root)/unreadable:\(root)/one:\(root)/two"
        #expect(CodexLaunch.find(in: path, from: "/") == "\(root)/one/codex")
        // As a shell does with an empty part, or one that is not from the root.
        #expect(CodexLaunch.find(in: ":\(root)/one", from: "\(root)/two") == "\(root)/two/codex")
        #expect(CodexLaunch.find(in: "two", from: root) == "\(root)/two/codex")
        #expect(CodexLaunch.find(in: nil, from: "\(root)/none") == nil && CodexLaunch.find(in: "\(root)/none", from: "/") == nil)
    }
}
