import Foundation
import NexoProtocol
@testable import NexoService
import Testing

let light = Palette(
    text: ColorValue(0x202124), background: ColorValue(0xFFFFFF), cursor: ColorValue(0x202124),
    ansi: [ColorValue(0x202124), ColorValue(0xB43225)] + Array(repeating: ColorValue(0x101010), count: 14)
)
let dark = Palette(
    text: ColorValue(0xE7E8EB), background: ColorValue(0x1C1D20), cursor: ColorValue(0xE7E8EB),
    ansi: [ColorValue(0x3A3C42), ColorValue(0xF28B82)] + Array(repeating: ColorValue(0xEEEEEE), count: 14)
)

@Suite struct TerminalEmulatorTests {
    private final class Responses {
        var text = ""
    }

    private func emulator(_ palette: Palette? = light) -> (TerminalEmulator, Responses) {
        let responses = Responses()
        return (TerminalEmulator(grid: Grid(columns: 62, rows: 13), palette: palette) {
            responses.text += String(decoding: $0, as: UTF8.self)
        }, responses)
    }

    private func feed(_ emulator: TerminalEmulator, _ text: String) -> String {
        String(decoding: emulator.feed(Data(text.utf8)), as: UTF8.self)
    }

    // MARK: Color queries

    @Test func `each query gets one response with the same terminator, in the theme colors`() {
        let (emulator, responses) = emulator()
        #expect(feed(emulator, "a\u{1B}]10;?\u{07}b\u{1B}]11;?\u{1B}\\c") == "abc")
        #expect(responses.text == "\u{1B}]10;rgb:2020/2121/2424\u{07}\u{1B}]11;rgb:ffff/ffff/ffff\u{1B}\\")

        responses.text = ""
        _ = feed(emulator, "\u{1B}]11;#123456\u{07}\u{1B}]11;?\u{07}")
        #expect(responses.text == "\u{1B}]11;rgb:1212/3434/5656\u{07}")

        responses.text = ""
        emulator.apply(dark)
        _ = feed(emulator, "\u{1B}]10;?\u{07}\u{1B}]11;?\u{07}\u{1B}]12;?\u{07}\u{1B}]4;1;?\u{07}")
        #expect(responses.text == "\u{1B}]10;rgb:e7e7/e8e8/ebeb\u{07}\u{1B}]11;rgb:1c1c/1d1d/2020\u{07}"
            + "\u{1B}]12;rgb:e7e7/e8e8/ebeb\u{07}\u{1B}]4;1;rgb:f2f2/8b8b/8282\u{07}")
    }

    @Test func `without a reported theme no response is made up`() {
        let (emulator, responses) = emulator(nil)
        _ = feed(emulator, "\u{1B}]11;?\u{07}")
        #expect(responses.text.isEmpty)
    }

    @Test func `title, clipboard, links and notifications neither pass nor get a response`() {
        let (emulator, responses) = emulator()
        let hostile = "\u{1B}]0;Codex\u{07}\u{1B}]52;c;Y2hhbmdlZA==\u{07}\u{1B}]52;c;?\u{07}\u{1B}]8;;https://example.invalid\u{1B}\\"
            + "\u{1B}]9;notice\u{07}\u{1B}]777;notify;a;b\u{07}\u{1B}_Ga=T,t=f;L2V0Yw==\u{1B}\\ok"
        #expect(feed(emulator, hostile) == "ok")
        #expect(responses.text.isEmpty)
        #expect(!String(decoding: emulator.snapshot(), as: UTF8.self).contains("Codex"))
    }

    /// The engine takes the 8-bit controls and DEL in the middle of a sequence differently from text. None of them may
    /// open there a string that was not filtered here.
    @Test(arguments: [
        [0x1B, 0x9D], [0x1B, 0x7F, 0x5D], [0x1B, 0x28, 0x9D], [0x1B, 0x28, 0x7F, 0x9D], [0x1B, 0x5B, 0x9D], [0x1B, 0x5B, 0x33, 0x9D],
        [0x1B, 0x50, 0x9D], [0x1B, 0x50, 0x71, 0x9D], [0x1B, 0x9F], [0x1B, 0x5B, 0x9F], [0x1B, 0x50, 0x71, 0x9F],
    ] as [[UInt8]])
    func `an 8-bit control inside a sequence does not get past the filter`(opening: [UInt8]) {
        for content in ["5522;type=read:id=INTRUDER;Lg==", "11;#123456", "Ga=q,i=1,s=1,v=1,f=32;AAAAAA=="] {
            let output = opening + Array(content.utf8) + [0x07] + Array("ok".utf8)
            for chunks in [[output], output.map { [$0] }] {
                let (emulator, responses) = emulator()
                let forWindows = chunks.reduce(into: Data()) { $0 += emulator.feed(Data($1)) }
                #expect(responses.text.isEmpty)
                #expect(!String(decoding: forWindows, as: UTF8.self).contains("INTRUDER"))
                #expect(forWindows.suffix(2).elementsEqual("ok".utf8))
                // The engine is back to plain text, and not waiting for the end of a string.
                #expect(String(decoding: emulator.snapshot(), as: UTF8.self).contains("ok"))
            }
        }
    }

    @Test(arguments: [[0x1B, 0x9D], [0x1B, 0x5B, 0x9D], [0x1B, 0x50, 0x71, 0x9D]] as [[UInt8]])
    func `a color query opened by an 8-bit control gets no response`(opening: [UInt8]) {
        let (emulator, responses) = emulator()
        _ = emulator.feed(Data(opening + Array("11;?".utf8) + [0x07]))
        #expect(responses.text.isEmpty)
        // The next one, well formed, is answered as always.
        _ = feed(emulator, "\u{1B}]11;?\u{07}")
        #expect(responses.text == "\u{1B}]11;rgb:ffff/ffff/ffff\u{07}")
    }

    @Test func `the service is the one answering the cursor position`() {
        let (emulator, responses) = emulator()
        _ = feed(emulator, "abc\u{1B}[6n")
        #expect(responses.text == "\u{1B}[1;4R")
    }

    // MARK: Snapshot

    /// Feeds a new emulator with the first one's snapshot and compares the snapshots of both.
    private func checkSnapshot(_ output: String, _ location: SourceLocation = #_sourceLocation) -> String {
        let (original, _) = emulator()
        _ = feed(original, output)
        let snapshot = original.snapshot()
        let (copy, _) = emulator()
        _ = copy.feed(snapshot)
        #expect(copy.snapshot() == snapshot, sourceLocation: location)
        return String(decoding: snapshot, as: UTF8.self)
    }

    @Test func `the snapshot recreates text, indexed colors, fixed color and cursor`() {
        let snapshot = checkSnapshot(
            "\u{1B}[31mred\u{1B}[m \u{1B}[38;2;10;200;30mfixed\u{1B}[m\r\n\u{1B}[1;7;93;44mstyle\u{1B}[m\r\nação 🐈 日本\u{1B}[2;3H"
        )
        #expect(snapshot.contains("\u{1B}[0;31mred"))
        #expect(snapshot.contains("\u{1B}[0;38;2;10;200;30mfixed"))
        #expect(snapshot.contains("\u{1B}[0;1;7;93;44mstyle"))
        #expect(snapshot.contains("ação 🐈 日本"))
        #expect(snapshot.hasSuffix("\u{1B}[2;3H"))
    }

    @Test func `the snapshot keeps the current color, the cursor shape and the redefined color`() {
        let snapshot = checkSnapshot("\u{1B}]11;#123456\u{07}\u{1B}[4 q\u{1B}[?25l\u{1B}[1;32mgreen")
        #expect(snapshot.hasPrefix("\u{1B}]11;rgb:1212/3434/5656\u{1B}\\"))
        #expect(snapshot.hasSuffix("\u{1B}[1;32m\u{1B}[4 q\u{1B}[?25l"))
        #expect(!checkSnapshot("\u{1B}[1;32mgreen\u{1B}[0m").hasSuffix("m"))
        #expect(checkSnapshot("\u{1B}[1;38;5;200;4mx\u{1B}[22;24m").hasSuffix("\u{1B}[38;5;200m"))
    }

    @Test func `a full line and a pending wrap stay the same`() {
        let full = String(repeating: "x", count: 62)
        #expect(checkSnapshot(full + "continues").contains(full + "continues"))
        #expect(checkSnapshot(full + "\r\n\r\nend").contains(full + "\r\n\r\nend"))

        // With a pending wrap, the "y" goes to the line below. With the cursor just resting on the last column, it stays there.
        for (output, yLine) in [(full, 2), (full.dropLast(2) + "日", 2), (full + "\u{1B}[1;62H", 1)] {
            let (original, _) = emulator()
            _ = feed(original, output)
            let (copy, _) = emulator()
            _ = copy.feed(original.snapshot())
            _ = feed(original, "y")
            _ = feed(copy, "y")
            #expect(copy.snapshot() == original.snapshot())
            let position = yLine == 2 ? "\u{1B}[2;2H" : "\u{1B}[1;62H"
            #expect(String(decoding: original.snapshot(), as: UTF8.self).contains(position))
        }
    }

    @Test(arguments: ["\u{1B}[42m", "\u{1B}[7m"], ["\r\n", ""])
    func `a colored line below a full one is painted only where it was`(style: String, lineBreak: String) {
        let scrolling = (1...30).map { "line-\($0)\r\n" }.joined()
        let ruler = String(repeating: "=", count: 62)
        _ = checkSnapshot(scrolling + ruler + lineBreak + style + " OK \u{1B}[0m test")
        // On a screen that is not full yet nothing is painted, and in the snapshot the same line may come in by scrolling.
        _ = checkSnapshot(ruler + lineBreak + style + " OK \u{1B}[0m test\u{1B}[13;1H" + scrolling)
        _ = checkSnapshot(scrolling + "\u{1B}[H" + ruler + lineBreak + style + " OK \u{1B}[0m test")
        _ = checkSnapshot(scrolling + "\u{1B}[12;1H" + ruler + lineBreak + style + " OK \u{1B}[0m test")
    }

    @Test func `the snapshot brings back the keyboard, paste and mouse modes still in effect`() {
        #expect(checkSnapshot("\u{1B}[?1;2004h% ").hasSuffix("\u{1B}[?1h\u{1B}[?2004h"))
        #expect(checkSnapshot("\u{1B}[?1002h\u{1B}[?1006h").hasSuffix("\u{1B}[?1002h\u{1B}[?1006h"))
        #expect(!checkSnapshot("\u{1B}[?1;1002;1006;2004h% \u{1B}[?1;1002;1006;2004l").contains("?"))
        // After a full reset SwiftTerm still remembers the encoding, which means nothing with the mouse off.
        #expect(checkSnapshot("\u{1B}[?1;1002;1006;2004h% \u{1B}c").hasSuffix("H\u{1B}[?1006h"))
    }

    @Test func `history stops at 5000 lines and the next output neither loses nor repeats`() {
        let (original, _) = emulator()
        for n in 1...6000 { _ = feed(original, "hist-\(n)\r\n") }
        let (copy, _) = emulator()
        _ = copy.feed(original.snapshot())
        for n in 6001...6020 {
            let next = original.feed(Data("hist-\(n)\r\n".utf8))
            _ = copy.feed(next)
        }
        let lines = String(decoding: copy.snapshot(), as: UTF8.self).components(separatedBy: "\r\n")
            .filter { $0.hasPrefix("hist-") }
        #expect(lines == (1009...6020).map { "hist-\($0)" })
    }

    @Test func `the snapshot respects the limit by cutting the oldest history`() {
        let (emulator, _) = emulator()
        for n in 1...3000 { _ = feed(emulator, "\u{1B}[31mline-\(n)\u{1B}[m\r\n") }
        let snapshot = emulator.snapshot(limit: 10_000)
        #expect(snapshot.count <= 10_000)
        let text = String(decoding: snapshot, as: UTF8.self)
        #expect(text.contains("line-3000\u{1B}[m"))
        #expect(!text.contains("line-1\u{1B}[m"))
    }

    @Test func `a snapshot taken in the middle of a sequence does not break what comes next`() {
        let output = Array("before \u{1B}[31mação\u{1B}]11;#123456\u{07} end".utf8)
        let (whole, _) = emulator()
        _ = whole.feed(Data(output))
        for cut in output.indices {
            let (original, _) = emulator()
            _ = original.feed(Data(output[..<cut]))
            let (copy, _) = emulator()
            _ = copy.feed(original.snapshot())
            _ = copy.feed(original.feed(Data(output[cut...])))
            #expect(copy.snapshot() == whole.snapshot())
        }
    }
}

@Suite struct ProgramNameTests {
    @Test(arguments: [
        (["claude"], "2.1.356", "claude"),
        (["/tmp/naïve folder/claude"], "2.1.356", "claude"),
        (["-zsh"], "zsh", "zsh"),
        (["npm run dev --option=fake-argument"], "node", "npm"),
        (["sh", "/private/tmp/api/task.sh"], "sh", "task.sh"),
        (["sh"], "sh", "sh"),
        (["sh", "-c", "curl --option=fake-argument"], "sh", "sh"),
        (["bash", "-lc", "fake-argument"], "bash", "bash"),
        (["bash", "-s", "--", "fake-argument"], "bash", "bash"),
        (["sh", "-s", "fake-argument"], "sh", "sh"),
        (["zsh", "-es", "fake-argument"], "zsh", "zsh"),
        (["bash", "-euo", "pipefail", "/tmp/task.sh"], "bash", "task.sh"),
        (["/usr/local/bin/node", "--inspect", "-r", "./hook.js", "/x/codex.js", "fake-argument"], "node", "codex.js"),
        (["node", "-e", "fake-argument"], "node", "node"),
        (["node", "--eval=fake-argument"], "node", "node"),
        (["python3", "-m", "http.server"], "python3", "python3"),
        (["/Library/Python.app/Contents/MacOS/Python", "/tmp/task.py", "fake-argument"], "Python", "task.py"),
        (["/Library/Python.app/Contents/MacOS/Python", "-m", "http.server"], "Python", "python3"),
        (["python3.15", "-u", "task.py"], "python3.15", "task.py"),
        (["python", "-c", "fake-argument"], "python3.15", "python"),
        ([], "Python", "python3"),
        (["perl", "-ne", "fake-argument"], "perl", "perl"),
        (["", "fake-argument"], "empty-test", "empty-test"),
        ([], "empty-test", "empty-test"),
        (["\u{07}" + String(repeating: "a", count: 100)], "x", String(repeating: "a", count: 80)),
    ])
    func `a name the person recognizes`(invocation: [String], system: String, expected: String) {
        #expect(ProgramName.choose(invocation: invocation, systemName: system) == expected)
    }

    @Test func `without any name none is made up`() {
        #expect(ProgramName.choose(invocation: [], systemName: nil) == nil)
        #expect(ProgramName.choose(invocation: ["\u{07}"], systemName: "") == nil)
    }

    private func block(_ path: String, _ arguments: [String]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: Int32(arguments.count)) { Array($0) }
        let padded = Array(path.utf8) + Array(repeating: 0, count: 8 - path.utf8.count % 8)
        bytes += padded
        for text in arguments + ["VARIABLE=do-not-inherit"] { bytes += Array(text.utf8) + [0] }
        return bytes
    }

    @Test(arguments: ["/bin/a", "/bin/abc", "/bin/abcd", "/bin/abcdefghijkl"])
    func `an empty invoked name does not let the next argument pass for a name`(path: String) {
        for arguments in [["", "fake-argument"], ["name", "b"], ["", ""]] {
            #expect(block(path, arguments).withUnsafeBytes(ProgramName.split) == arguments)
        }
    }

    @Test func `reads the real process by the name of the link, not of the executable`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appending(path: "2.1.356"), link = folder.appending(path: "claude")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: executable.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)

        let process = Process()
        process.executableURL = link
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        #expect(ProgramName.read(process.processIdentifier) == "claude")
    }

    /// On macOS, `python3` replaces itself with an executable called `Python`.
    @Test(arguments: ["/usr/bin/python3", "/opt/homebrew/bin/python3"].filter(FileManager.default.isExecutableFile))
    func `a real Python goes by the script`(python: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = "import sys, time; open(sys.argv[1], 'w').close(); time.sleep(30)"
        try Data(script.utf8).write(to: folder.appending(path: "task.py"))

        for (arguments, expected) in [(["task.py", "started-1"], "task.py"), (["-m", "task", "started-2"], "python3")] {
            let process = Process()
            process.executableURL = URL(filePath: python)
            process.arguments = arguments
            process.currentDirectoryURL = folder
            try process.run()
            defer { process.terminate() }
            // Once the script runs, the replacement is over.
            let started = folder.appending(path: arguments.last!).path
            try #require(await waitUntil(.seconds(30)) { FileManager.default.fileExists(atPath: started) })
            #expect(ProgramName.read(process.processIdentifier) == expected)
        }
    }
}

@Suite struct UserShellTests {
    @Test func `the environment is built from scratch`() {
        let shell = UserShell.fromAccount(serviceEnvironment: ["SERVICE_ONLY": "do-not-inherit", "SSH_AUTH_SOCK": "/tmp/agent"])
        #expect(Set(shell.environment.keys) == [
            "HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "LANG", "TERM", "COLORTERM", "TERM_PROGRAM", "SSH_AUTH_SOCK",
        ])
        #expect(shell.environment["LANG"]?.hasSuffix("UTF-8") == true)
        #expect(shell.arguments == ["-" + shell.name])
        #expect(UserShell.fromAccount(serviceEnvironment: [:]).environment["SSH_AUTH_SOCK"] == nil)
    }

    @Test func `the tests can ask for a shell without configuration, still as a login shell`() {
        let shell = Server.shell(from: ["nexo-service", "--descriptors", "3", "--shell", "/bin/zsh", "-f"])
        #expect(shell.path == "/bin/zsh")
        #expect(shell.arguments == ["-zsh", "-f"])
        #expect(Server.shell(from: ["nexo-service", "--descriptors", "3"]).arguments == UserShell.fromAccount().arguments)
    }

    @Test func `a language the system does not have falls back to one it has`() {
        #expect(UserShell.language(Locale(identifier: "pt_BR")) == "pt_BR.UTF-8")
        #expect(UserShell.language(Locale(identifier: "en_BR")) == "en_US.UTF-8")
    }
}
