import Foundation
@testable import NexoCanvas
import NexoTestSupport
import Testing

@Suite struct TerminalPresetTests {
    private struct Fixture {
        let base = TestFolder.new()
        var file: TerminalPresetFile { TerminalPresetFile(base: base) }
        var url: URL { base.appendingPathComponent("terminal-preset.json") }

        func write(_ text: String) throws {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            // As Nexo leaves it, so that only what is in it counts.
            try open(to: 0o600)
        }

        func open(to mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: base) }
    }

    @Test func `each one has the command that is written here`() {
        #expect(TerminalPreset.allCases.map(\.command) == ["claude", "codex", "agy", "opencode", ""])
        // In the file. Another name would make the person choose again.
        #expect(TerminalPreset.allCases.map(\.rawValue) == ["claudeCode", "codex", "antigravity", "openCode", "shell"])
    }

    @Test(arguments: [
        ("claude", .claudeCode), ("  codex  ", .codex), ("agy --continue", .antigravity), ("opencode run", .openCode),
        ("", .shell), ("   ", .shell), ("claudette", .shell), ("npm run claude", .shell), ("/opt/claude", .shell),
    ] as [(String, TerminalPreset)])
    func `the first word tells what a line opens`(line: String, preset: TerminalPreset) {
        #expect(TerminalPreset.opened(by: line) == preset)
    }

    @Test(arguments: [
        ("claude", true), ("/usr/local/bin/claude --resume", true), ("\"/opt/bin/codex\"", true),
        ("env claude", true), ("env -u FOO BAR=1 /usr/local/bin/opencode", true), ("FOO=1 agy", true),
        ("npx @openai/codex", true), ("npx -y @anthropic-ai/claude-code@latest", true), ("bunx opencode", true),
        ("", false), ("   ", false), ("ls -la", false), ("claudette", false), ("npm run claude", false),
        ("echo claude", false), ("npx prettier", false),
    ] as [(String, Bool)])
    func `invokesAgent recognizes agents directly, by path, and through env or npx`(line: String, expected: Bool) {
        #expect(TerminalPreset.invokesAgent(line) == expected)
    }

    @Test(arguments: TerminalPreset.allCases)
    func `the choice comes back from a file that is only of this user`(preset: TerminalPreset) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.file.read() == nil)
        #expect(f.file.write(preset))
        #expect(f.file.read() == preset)
        for (url, mode) in [(f.base, 0o700), (f.url, 0o600)] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode)
        }
        // Only the name of the choice, and never what it runs.
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: f.url)) as? [String: Any])
        #expect(Set(saved.keys) == ["version", "preset"] && saved["preset"] as? String == preset.rawValue)
        #expect(f.file.write(nil))
        #expect(f.file.read() == nil && !FileManager.default.fileExists(atPath: f.url.path))
    }

    @Test(arguments: [
        "", "{", "[]", #""claudeCode""#, #"{"version":1}"#, #"{"preset":"codex"}"#, #"{"version":2,"preset":"codex"}"#,
        #"{"version":1,"preset":"rm -rf ~"}"#, #"{"version":1,"preset":"claude"}"#, #"{"version":1,"preset":"codex\nrm"}"#,
        #"{"version":1,"preset":["codex"]}"#, #"{"version":1,"preset":null}"#, #"{"version":1,"command":"rm -rf ~"}"#,
        #"{"version":1,"preset":"codex","padding":""# + String(repeating: "x", count: 5000) + #""}"#,
    ])
    func `anything else in the file is a question to the person`(text: String) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(text)
        #expect(f.file.read() == nil)
    }

    @Test func `with only what belongs in it, the choice is read`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(#"{"preset":"codex","version":1}"#)
        #expect(f.file.read() == .codex)
    }

    @Test(arguments: [#""command":"rm -rf ~""#, #""command":null"#, #""Preset":"shell""#, #""":1"#, #""arguments":[]"#])
    func `anything beside the choice is a file that Nexo did not write`(extra: String) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(#"{"version":1,"preset":"codex",\#(extra)}"#)
        #expect(f.file.read() == nil)
        // The person chooses again, and that is what stays.
        #expect(f.file.write(.shell) && f.file.read() == .shell)
    }

    @Test(arguments: [0o644, 0o640, 0o604, 0o660, 0o606, 0o666, 0o700, 0o500, 0o610, 0o601])
    func `a file that another user could open, or that runs, is a question to the person`(mode: Int) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.file.write(.codex) && f.file.read() == .codex)
        try f.open(to: mode)
        #expect(f.file.read() == nil)
        try f.open(to: 0o600)
        #expect(f.file.read() == .codex)
        // Writing it again closes it.
        try f.open(to: mode)
        #expect(f.file.write(.codex) && f.file.read() == .codex)
    }

    @Test func `what the disk does not let go of is still there`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.file.write(nil))
        // A folder in its place, which cannot be taken away as a file.
        try FileManager.default.createDirectory(at: f.url, withIntermediateDirectories: true)
        #expect(!f.file.write(nil) && f.file.read() == nil)
    }

    @Test func `a link in place of the file is not followed`() throws {
        let f = Fixture(), other = Fixture()
        defer { f.cleanUp(); other.cleanUp() }
        #expect(other.file.write(.codex))
        try FileManager.default.createDirectory(at: f.base, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.url, withDestinationURL: other.url)
        #expect(f.file.read() == nil)
        #expect(f.file.write(.shell))
        #expect(f.file.read() == .shell && other.file.read() == .codex)
    }
}

@Suite struct TerminalCommandTests {
    @Test func `one line goes in as it was written, with Return`() throws {
        #expect(try TerminalCommand.input("claude") == Data("claude\r".utf8))
        #expect(try TerminalCommand.input(" echo 'olá, açaí' | wc -c") == Data(" echo 'olá, açaí' | wc -c\r".utf8))
        // Written with emoji that has a joiner in it.
        #expect(try TerminalCommand.input("echo 👩‍💻") == Data("echo 👩‍💻\r".utf8))
        #expect(try TerminalCommand.input("") == nil)
        #expect(try TerminalCommand.input("   ") == nil)
    }

    @Test(arguments: [
        "\0", "\n", "\r", "\r\n", "\t", "\u{1B}", "\u{7F}", "\u{85}", "\u{9B}", "\u{2028}", "\u{2029}", "\u{202E}", "\u{2066}",
    ])
    func `a character that does not show is refused, and not taken out`(character: String) {
        for text in ["ls\(character)rm", character, "ls\(character)", "\(character)ls"] {
            #expect(throws: TerminalCommand.Problem.hiddenCharacter) { try TerminalCommand.input(text) }
        }
    }

    @Test func `a line that macOS would cut is refused`() throws {
        #expect(try TerminalCommand.input(String(repeating: "a", count: 1000))?.count == 1001)
        #expect(throws: TerminalCommand.Problem.tooLong) { try TerminalCommand.input(String(repeating: "a", count: 1001)) }
        // In bytes, and not in letters.
        #expect(throws: TerminalCommand.Problem.tooLong) { try TerminalCommand.input(String(repeating: "á", count: 501)) }
    }
}

@Suite struct TerminalLookTests {
    private let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let frame = CGRect(x: 10, y: 20, width: 540, height: 342)

    private func node(_ extra: String) throws -> CanvasNode {
        let text = #"{"terminal":"\#(id.uuidString)","x":10,"y":20,"width":540,"height":342\#(extra)}"#
        return try JSONDecoder().decode(CanvasNode.self, from: Data(text.utf8))
    }

    @Test func `a terminal of before has no name of its own and looks as the others`() throws {
        let old = try node("")
        #expect(old == CanvasNode(terminal: id, frame: frame))
        #expect(old.customTitle == nil && old.terminalAppearance == nil)
        // And without them nothing new goes to the file.
        let saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        #expect(Set(saved.keys) == ["terminal", "x", "y", "width", "height"])
    }

    @Test func `the name and the look come back`() throws {
        let look = TerminalAppearance(background: .snow, fontName: .menlo, fontSize: 16)
        let known = CanvasNode(id: id, kind: .terminal, frame: frame, customTitle: "Servidor", terminalAppearance: look)
        #expect(try JSONDecoder().decode(CanvasNode.self, from: JSONEncoder().encode(known)) == known)
        #expect(known.customTitle == "Servidor" && known.terminalAppearance == look)
    }

    @Test(arguments: [
        #","customTitle":7"#, #","customTitle":null"#, #","customTitle":"""#, #","customTitle":"  ""#, #","customTitle":"\u0007\u200B""#,
        #","terminalAppearance":7"#, #","terminalAppearance":null"#, #","terminalAppearance":{}"#, #","terminalAppearance":["navy"]"#,
        #","terminalAppearance":{"background":"pink","fontName":"Wingdings","fontSize":400}"#,
        #","terminalAppearance":{"background":1,"fontName":2,"fontSize":"16"}"#,
        #","terminalAppearance":{"fontName":"geistMono","fontSize":13}"#,
    ])
    func `what is not one of the choices is as if it were not there`(extra: String) throws {
        #expect(try node(extra) == CanvasNode(terminal: id, frame: frame))
    }

    @Test func `one bad choice does not take the others`() throws {
        let look = try node(#","terminalAppearance":{"background":"forest","fontName":"Wingdings","fontSize":14}"#).terminalAppearance
        #expect(look == TerminalAppearance(background: .forest, fontSize: 14))
    }

    @Test func `a name is one line of a size that fits`() {
        #expect(TerminalTitle.clean("  API da loja  ") == "API da loja")
        #expect(TerminalTitle.clean("a\nb\u{202E}c\u{1B}") == "abc")
        #expect(TerminalTitle.clean(String(repeating: "é", count: 200))?.count == TerminalTitle.maxLetters)
        #expect(TerminalTitle.clean("a" + String(repeating: "\u{0301}", count: 2000)) == nil)
        #expect(TerminalTitle.clean("\u{200B} \n") == nil)
    }

    @Test func `the choices of Nexo are no choice`() {
        #expect(TerminalAppearance(fontName: .geistMono, fontSize: 13).isDefault)
        #expect(!TerminalAppearance(background: .navy).isDefault)
        #expect(TerminalAppearance.fontSizes == [12, 13, 14, 16])
    }

    @Test func `only a terminal has them`() {
        let note = CanvasNode(id: id, kind: .other("note"), frame: frame, customTitle: "Nota", terminalAppearance: .init(background: .navy))
        #expect(note.customTitle == nil && note.terminalAppearance == nil)
    }

    @Test @MainActor func `the canvas keeps them with the terminal, in the file too`() throws {
        let base = TestFolder.new(), project = UUID(), look = TerminalAppearance(background: .plum)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = CanvasModel(document: CanvasDocument(id: project), elements: [])
        model.add(id, at: frame, title: "Servidor", appearance: look)
        let file = LayoutFile(base: base, id: project)
        try file.write(model.document)
        let node = CanvasNode(id: id, kind: .terminal, frame: frame, customTitle: "Servidor", terminalAppearance: look)
        #expect(model.document.nodes == [node] && file.read() == .current(model.document))
    }
}
