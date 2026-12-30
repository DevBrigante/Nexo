import Foundation

/// Which conversation a running Claude Code is in, by the file it keeps about itself. The person changes the conversation of the
/// same process with `/clear`, so it is read again every time.
///
/// Nothing of the conversation is read here.
public enum ClaudeSession {
    public struct Found: Equatable, Sendable {
        public let id: String
        /// `nil` while nothing was said in it.
        public let conversation: URL?

        public init(id: String, conversation: URL?) {
            self.id = id
            self.conversation = conversation
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Not there yet, or not anymore.
        case missing
        /// Not a plain file of this user, too large, or half written.
        case unreadable
        case unknownFormat
        /// Of another process that had the same number.
        case otherProcess
        /// It says another folder than the one the process is in.
        case otherFolder
        /// More than one file has the name of this conversation.
        case ambiguous
    }

    static let limit = 256 << 10
    private static let maxProjects = 20_000

    private struct Record: Decodable {
        var pid: Int
        var sessionId: String
        var cwd: String
        var procStart: Start
    }

    /// A text or a number, by the version and the system.
    struct Start: Decodable {
        var text: String

        init(_ text: String) { self.text = text }

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int64.self) {
                text = String(number)
            } else {
                text = try container.decode(String.self)
            }
        }
    }

    /// `folder` is where the process is, as the system tells. `home` is the one of the account: a variable of the process could
    /// say another, and then its file is not found.
    public static func find(_ run: ProcessRun, in folder: String, home: URL) throws(Failure) -> Found {
        let settings = home.appending(path: ".claude")
        let data = try contents(of: settings.appending(path: "sessions/\(run.pid).json"))
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else {
            // It may be in the middle of a write, and then not even the end is there.
            throw (try? JSONSerialization.jsonObject(with: data)) == nil ? .unreadable : .unknownFormat
        }
        // It becomes the name of a file.
        guard isIdentifier(record.sessionId), record.cwd.hasPrefix("/") else { throw .unknownFormat }
        guard record.pid == Int(run.pid) else { throw .otherProcess }
        guard let isSame = isStart(record.procStart, of: run) else { throw .unknownFormat }
        guard isSame else { throw .otherProcess }
        guard realFolder(record.cwd) == realFolder(folder) else { throw .otherFolder }
        return Found(id: record.sessionId, conversation: try conversation(record.sessionId, in: record.cwd, home: home))
    }

    /// `nil` when there is none with this name. `folder` is where it most likely is.
    public static func conversation(_ id: String, in folder: String?, home: URL) throws(Failure) -> URL? {
        guard isIdentifier(id) else { throw .unknownFormat }
        let projects = home.appending(path: ".claude/projects")
        func file(_ project: String) -> URL? {
            let file = projects.appending(path: project).appending(path: "\(id).jsonl")
            var info = stat()
            guard lstat(file.path(percentEncoded: false), &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid() else { return nil }
            return file
        }
        if let folder, let found = file(projectName(folder)) { return found }
        // It stays where it began when the session goes to another folder, and a long name is cut in a way that only Claude knows.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: projects.path(percentEncoded: false))) ?? []
        let found = names.prefix(maxProjects).compactMap(file)
        guard found.count <= 1 else { throw .ambiguous }
        return found.first
    }

    static func projectName(_ folder: String) -> String {
        // One dash for each unit of UTF-16, as JavaScript counts.
        String(decoding: folder.utf16.map { unit in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: unit
            default: 0x2D
            }
        }, as: UTF16.self)
    }

    private static func isIdentifier(_ text: String) -> Bool { text.utf8.count == 36 && UUID(uuidString: text) != nil }

    /// `nil` when it is in no way of telling the time that is known here. Two are: a number since 1970, and what `ps` prints, as
    /// in `Tue Dec 29 23:45:01 2026`, in the time of this Mac or in UTC. The names in it depend on the language of the person, so
    /// only the numbers count. `ps` gives no fraction.
    static func isStart(_ start: Start, of run: ProcessRun, zone: TimeZone = .current) -> Bool? {
        let text = start.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = Int64(text), text.allSatisfy(\.isNumber) {
            switch text.count {
            case 10: return number == run.seconds
            case 13: return number / 1000 == run.seconds
            case 16: return number / 1_000_000 == run.seconds
            default: return nil
            }
        }
        let words = text.split { !$0.isNumber && $0 != ":" }.map(String.init)
        guard let time = words.first(where: { $0.contains(":") }), let year = words.first(where: { $0.count == 4 }),
              let day = words.first(where: { $0.count <= 2 }).flatMap({ Int($0) }), words.count == 3 else { return nil }
        let clock = time.split(separator: ":").compactMap { Int($0) }
        guard clock.count == 3 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(run.seconds))
        return [zone, .gmt].contains { zone in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.year, .day, .hour, .minute, .second], from: date)
            return parts.year == Int(year) && parts.day == day && [parts.hour, parts.minute, parts.second] == clock
        }
    }

    private static func realFolder(_ folder: String) -> String? {
        guard let path = realpath(folder, nil) else { return nil }
        defer { free(path) }
        return String(cString: path)
    }

    private static func contents(of file: URL) throws(Failure) -> Data {
        // Without waiting: a pipe with this name would hold whoever opens it.
        let descriptor = open(file.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? .missing : .unreadable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= off_t(limit) else { throw .unreadable }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .unreadable }
            if count == 0 { return data }
            data += chunk.prefix(count)
            guard data.count <= limit else { throw .unreadable }
        }
    }
}
