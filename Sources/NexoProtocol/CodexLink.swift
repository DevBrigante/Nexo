import CryptoKit
import Foundation

/// What `nexo codex` says in the socket of the agents, so that the service knows which Codex server is of which terminal. It has
/// nothing in common with `AgentRequest`, and cannot name a terminal either: the service finds it out by the process that asks.
public enum CodexRequest: Codable, Equatable, Sendable {
    /// By the program that is about to become Codex, still in its terminal.
    case open
    /// By the one that watches over the server, which has no terminal: this server of its own is starting under this name. Said
    /// again for each one that takes the place of another. The answer comes only when the server answers too.
    case serve(name: String, server: pid_t)
    /// The server of this name does not work, and Codex opens without it.
    case giveUp(name: String)
}

public enum CodexAnswer: Codable, Equatable, Sendable {
    /// The name that the server has to have.
    case opened(name: String)
    /// Done as asked. After `serve`, the terminal is linked.
    case done
    /// The server does not answer what Nexo asks of it.
    case unchecked
    /// `unrecognized` outside a terminal of Nexo.
    case refused(AgentRefusal)
}

/// What the person hears about a Codex that Nexo does not follow. The service is who knows of it.
public enum CodexNotice: Codable, Equatable, Sendable {
    /// It opened where `agent` worked before, and could go on with that if it were opened with `nexo codex`. Once for each terminal.
    case canContinue(TerminalID, from: Agent)
    /// `agent` asked for what was said to it, and nobody can tell which conversation it was. Nothing was sent. With `isChecked`
    /// false, Nexo does not know that version yet.
    case notRecognized(TerminalID, askedBy: Agent, isChecked: Bool)
}

extension AgentMessage {
    /// Whether it is of `nexo codex`, whatever its version is.
    public static func isOfCodex(_ frame: Frame) -> Bool {
        frame.kind == .control && (try? JSONDecoder().decode(CodexKey.self, from: frame.body))?.codex != nil
    }

    public static func encode(_ request: CodexRequest, version: Int = protocolVersion) throws -> Frame {
        Frame(kind: .control, body: try JSONEncoder().encode(CodexAsked(version: version, codex: request)))
    }

    /// `versionMismatch` comes before anything else in the request is looked at.
    public static func readCodexRequest(_ frame: Frame) -> Result<CodexRequest, AgentFailure> {
        guard let version = try? JSONDecoder().decode(CodexVersion.self, from: frame.body) else {
            return .failure(AgentFailure(.invalidRequest))
        }
        guard version.version == protocolVersion else { return .failure(AgentFailure(.versionMismatch)) }
        guard let asked = try? JSONDecoder().decode(CodexAsked.self, from: frame.body) else {
            return .failure(AgentFailure(.invalidRequest))
        }
        return .success(asked.codex)
    }

    public static func encode(_ answer: CodexAnswer) throws -> Frame {
        Frame(kind: .control, body: try JSONEncoder().encode(answer))
    }

    public static func readCodexAnswer(_ frame: Frame) -> CodexAnswer? {
        frame.kind == .control ? try? JSONDecoder().decode(CodexAnswer.self, from: frame.body) : nil
    }

    private struct Anything: Decodable { init(from decoder: any Decoder) {} }
    private struct CodexKey: Decodable { var codex: Anything? }
    private struct CodexVersion: Decodable { var version: Int }
    private struct CodexAsked: Codable {
        var version: Int
        var codex: CodexRequest
    }
}

/// How long each side waits while `nexo codex` opens. Whoever answers gives up before whoever asked, so that a wait that ended
/// is never taken for an answer, and Codex opens whatever happens to the service.
public enum CodexLimits {
    /// The service only looks at what is in memory. One that is stuck is found out here.
    public static let open = Duration.milliseconds(1500)
    /// For the service to look at the server and at the program.
    public static let check = Duration.seconds(6)
    public static let serve = Duration.milliseconds(6500)
    /// For the keeper to start the server and have it linked.
    public static let start = Duration.seconds(7)
    /// Only when the server left by itself, which the service does not know.
    public static let giveUp = Duration.milliseconds(500)
    /// For the keeper to say how it went.
    public static let keeper = Duration.seconds(8)
}

extension ServiceAddress {
    /// The servers of the Codex that `nexo codex` opened.
    public var codexFolder: URL { folder.appending(path: "codex", directoryHint: .isDirectory) }
    /// What the terminals of Nexo have at the end of their `PATH`.
    public var commandFolder: URL { base.appending(path: "bin", directoryHint: .isDirectory) }
}

/// The socket of the server of one Codex.
///
/// Codex leaves only a link where it is asked to listen. The socket itself, and a file it keeps locked, are in a folder that all
/// the Codex of this user share, under a name made from the path that was asked for. So what is ours there can be told apart.
public struct CodexSocket: Equatable, Sendable {
    public let folder: URL
    public let name: String

    /// `nil` for a name that `newName` does not make. It becomes part of a path.
    public init?(folder: URL, name: String) {
        guard name.utf8.count == 16, name.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return nil
        }
        self.folder = folder
        self.name = name
    }

    public static func newName() -> String {
        String(UUID().uuidString.lowercased().filter { $0 != "-" }.suffix(16))
    }

    /// Where Codex is asked to listen.
    public var path: String { folder.appending(path: "\(name).sock").path(percentEncoded: false) }
    public var address: String { "unix://" + path }

    /// Where the socket has to be, and nowhere else.
    var place: String? {
        guard let folder = realpath(folder.path(percentEncoded: false), nil) else { return nil }
        defer { free(folder) }
        let hash = SHA256.hash(data: Data("\(String(cString: folder))/\(name).sock".utf8))
        return "\(Self.sharedFolder)/\(hash.map { String(format: "%02x", $0) }.joined())"
    }

    static var sharedFolder: String { "/private/tmp/codex-daemon-\(getuid())" }

    /// The socket behind the link, when it can be no other: the link points to the place that comes from its own path, and only
    /// this user gets there.
    public func find() -> String? {
        guard let place, Self.target(of: path) == place, Self.isPrivateFolder(Self.sharedFolder), Self.isOurs(place, S_IFSOCK) else {
            return nil
        }
        return place
    }

    /// Takes away what a server that was killed left behind. One that answers is of someone: whoever asks for this may have a name
    /// that is not its own. The link may be gone, or not be there yet.
    public func clean() {
        if let place, Self.isPrivateFolder(Self.sharedFolder) {
            if Self.isOurs(place, S_IFSOCK) {
                if let descriptor = try? ServiceAddress.connect(toPath: place) {
                    close(descriptor)
                    return
                }
                unlink(place)
            }
            if Self.isOurs(place + ".lock", S_IFREG) { unlink(place + ".lock") }
        }
        if Self.isOurs(path, S_IFLNK) || Self.isOurs(path, S_IFSOCK) { unlink(path) }
    }

    /// The ones in the folder, whoever they are of now.
    public static func all(in folder: URL) -> [CodexSocket] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".sock") }.compactMap { CodexSocket(folder: folder, name: String($0.dropLast(5))) }
    }

    private static func target(of link: String) -> String? {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(link, &target, target.count - 1)
        return count > 0 ? String(decoding: target.prefix(count).map(UInt8.init(bitPattern:)), as: UTF8.self) : nil
    }

    private static func isOurs(_ path: String, _ kind: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == kind && info.st_uid == getuid()
    }

    private static func isPrivateFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }
}
