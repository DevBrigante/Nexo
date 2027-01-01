import Foundation
import NexoStorage

/// What a new terminal may open with. The list is closed: the command of each one is always the one written here, and never
/// something that came from a file.
public enum TerminalPreset: String, CaseIterable, Sendable {
    case claudeCode, codex, antigravity, openCode, shell

    /// What goes into the shell. Only the shell itself has none.
    public var command: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        case .openCode: "opencode"
        case .shell: ""
        }
    }

    /// What this line opens, as far as its first word tells. Anything else runs in the shell.
    public static func opened(by command: String) -> TerminalPreset {
        let word = command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return allCases.first { $0.command == word } ?? .shell
    }

    /// Whether this command line launches one of the known agents, even via an absolute path or wrappers like `env` or `npx`.
    public static func invokesAgent(_ command: String) -> Bool {
        let agentCommands = Set(allCases.filter { $0 != .shell }.map(\.command))
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        var index = 0
        while index < words.count {
            let word = words[index]
            if isEnvAssignment(word) {
                index += 1
                continue
            }
            let base = basename(of: word)
            if agentCommands.contains(base) { return true }
            if base == "env" {
                index += 1
                while index < words.count {
                    let arg = words[index]
                    if arg == "--" { index += 1; break }
                    if arg == "-u" || arg == "-C" { index += 2; continue }
                    if arg.hasPrefix("-") || isEnvAssignment(arg) { index += 1; continue }
                    break
                }
                continue
            }
            if base == "npx" || base == "bunx" || base == "pnpx" {
                index += 1
                while index < words.count {
                    let arg = words[index]
                    if arg == "--" { index += 1; break }
                    if arg.hasPrefix("-") { index += 1; continue }
                    let pkg = packageBase(of: arg)
                    return agentCommands.contains(pkg) || pkg == "claude-code"
                }
                return false
            }
            return false
        }
        return false
    }

    private static func isEnvAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex else { return false }
        let name = word[..<eq]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } && !(name.first?.isNumber ?? true)
    }

    private static func basename(of word: String) -> String {
        let unquoted = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return unquoted.split(separator: "/").last.map(String.init) ?? unquoted
    }

    private static func packageBase(of word: String) -> String {
        var name = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        if let at = name.firstIndex(of: "@") {
            name = String(name[..<at])
        }
        return name
    }
}

/// One line that goes into a new shell, as if the person had typed it.
public enum TerminalCommand {
    public enum Problem: Error, Equatable, Sendable {
        /// A line break would run what comes before it, and another control character is a key the person did not see.
        case hiddenCharacter
        case tooLong
    }

    /// In UTF-8. Before a shell reads its line, macOS keeps 1,024 bytes of it at the most, with its end.
    public static let maxBytes = 1000

    /// The bytes to type, with Return at the end. `nil` when there is nothing to run. Nothing is taken out of the text: without a
    /// character the person did not see, it could be another command.
    public static func input(_ text: String) throws(Problem) -> Data? {
        guard !text.unicodeScalars.contains(where: isHidden) else { throw .hiddenCharacter }
        guard text.utf8.count <= maxBytes else { throw .tooLong }
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        return Data((text + "\r").utf8)
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        // These show a text in an order that is not the one it runs in.
        default: (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }
}

/// The name the person gave a terminal.
public enum TerminalTitle {
    public static let maxLetters = 80
    /// One letter may have any number of accents.
    private static let maxBytes = 1024

    /// `nil` when there is nothing left to show.
    public static func clean(_ text: String) -> String? {
        let seen = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        let name = String(String(seen).trimmingCharacters(in: .whitespaces).prefix(maxLetters)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.utf8.count > maxBytes ? nil : name
    }
}

/// `terminal-preset.json`: what the person wants every new terminal to open with, without being asked. It has only the name of
/// one of `TerminalPreset`. With anything else in it, or if another user could open it, it is as if it were not there: the person is
/// asked again.
public struct TerminalPresetFile: Sendable {
    public static let name = "terminal-preset.json"
    private static let version = 1
    private static let readLimit = 1024

    private struct Contents: Codable {
        var version: Int
        var preset: String
    }

    private let folder: PrivateFolder

    public init(base: URL) {
        folder = PrivateFolder(base)
    }

    /// `nil` is to ask.
    public func read() -> TerminalPreset? {
        guard case .data(let data) = folder.readOwn(Self.name, limit: Self.readLimit),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any], Set(fields.keys) == ["version", "preset"],
              let contents = try? JSONDecoder().decode(Contents.self, from: data), contents.version == Self.version
        else { return nil }
        return TerminalPreset(rawValue: contents.preset)
    }

    /// With `nil` the file goes away, which also works on a full disk. False when the disk did not take it, and then the file is
    /// as it was.
    @discardableResult
    public func write(_ preset: TerminalPreset?) -> Bool {
        guard let preset else { return folder.remove(Self.name) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? encoder.encode(Contents(version: Self.version, preset: preset.rawValue)) else { return false }
        do {
            try folder.write(Self.name, data)
            return true
        } catch {
            return false
        }
    }
}
