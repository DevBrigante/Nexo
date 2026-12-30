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
        /// Not a plain file or folder of this user, reached through a link, too large, or half written.
        case unreadable
        case unknownFormat
        /// Of another process that had the same number.
        case otherProcess
        /// It says another folder than the one the process is in, or one of the two is not there to compare.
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
        guard let sessions = try OwnFolder.ofClaude(in: home)?.folder("sessions") else { throw .missing }
        let data = try sessions.contents(of: "\(run.pid).json", limit: limit)
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else {
            // It may be in the middle of a write, and then not even the end is there.
            throw (try? JSONSerialization.jsonObject(with: data)) == nil ? .unreadable : .unknownFormat
        }
        // It becomes the name of a file.
        guard isIdentifier(record.sessionId), record.cwd.hasPrefix("/") else { throw .unknownFormat }
        guard record.pid == Int(run.pid) else { throw .otherProcess }
        guard let isSame = isStart(record.procStart, of: run) else { throw .unknownFormat }
        guard isSame else { throw .otherProcess }
        guard let said = realPath(record.cwd), let real = realPath(folder), said == real else { throw .otherFolder }
        return Found(id: record.sessionId, conversation: try conversation(record.sessionId, in: record.cwd, home: home))
    }

    /// `nil` when there is none with this name, and never when there may be one that cannot be read. `folder` is where it most
    /// likely is. The path that comes has no links.
    public static func conversation(_ id: String, in folder: String?, home: URL) throws(Failure) -> URL? {
        guard isIdentifier(id) else { throw .unknownFormat }
        let name = "\(id).jsonl"
        guard let projects = try OwnFolder.ofClaude(in: home)?.folder("projects") else { return nil }
        if let folder, let found = try projects.folder(projectName(folder))?.file(name) { return found }
        // It stays where it began when the session goes to another folder, and a long name is cut in a way that only Claude knows.
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: projects.path), names.count <= maxProjects
        else { throw .unreadable }
        var found: [URL] = [], isUncertain = false
        for project in names where !projects.hasFile(project) {
            do throws(Failure) {
                if let file = try projects.folder(project)?.file(name) { found.append(file) }
            } catch {
                isUncertain = true
            }
        }
        guard found.count <= 1 else { throw .ambiguous }
        guard !found.isEmpty || !isUncertain else { throw .unreadable }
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
    /// in `Tue Dec 29 23:45:01 2026`, in the time of this Mac or in UTC. The month is in the language of the terminal, which is
    /// most likely one of `languages`. `ps` gives no fraction.
    static func isStart(
        _ start: Start, of run: ProcessRun, zone: TimeZone = .current, languages: [Locale] = ownLanguages
    ) -> Bool? {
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
        // The first is the day of the week, and in some languages it looks like a month: `mar.` is a Tuesday.
        let months = Set(text.split { !$0.isLetter }.dropFirst().flatMap { self.months(called: String($0), in: languages) })
        guard !months.isEmpty else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(run.seconds))
        return [zone, .gmt].contains { zone in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            return parts.year == Int(year) && parts.month.map(months.contains) == true && parts.day == day
                && [parts.hour, parts.minute, parts.second] == clock
        }
    }

    /// The one of the system, the ones of this Mac and the one of who has none.
    static let ownLanguages = [Locale(identifier: "en_US_POSIX"), .current] + Locale.preferredLanguages.map(Locale.init(identifier:))

    /// From 1. More than one when the word is cut too short to tell.
    private static func months(called word: String, in languages: [Locale]) -> [Int] {
        guard word.count >= 3 else { return [] }
        return languages.flatMap { language in
            func plain(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: language) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = language
            let word = plain(word)
            return [calendar.monthSymbols, calendar.shortMonthSymbols].flatMap { names in
                names.indices.filter { plain(names[$0]).hasPrefix(word) }.map { $0 + 1 }
            }
        }
    }

    /// `nil` when it is not there, or the system does not tell.
    fileprivate static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}

/// A folder of this user, which stays the same one whatever happens to its name. Nothing in it is reached through a link: what
/// another program leaves there could take whoever reads it to any file.
private final class OwnFolder {
    let path: String
    private let descriptor: Int32

    /// `nil` when it is not there. This one may be a link, for who keeps the settings in another place, and is followed once.
    static func ofClaude(in home: URL) throws(ClaudeSession.Failure) -> OwnFolder? {
        guard let path = ClaudeSession.realPath(home.appending(path: ".claude").path(percentEncoded: false)) else {
            if errno == ENOENT { return nil }
            throw .unreadable
        }
        return try OwnFolder(path, open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC))
    }

    private init(_ path: String, _ descriptor: Int32) throws(ClaudeSession.Failure) {
        self.path = path
        self.descriptor = descriptor
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_uid == getuid() else { throw .unreadable }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// `nil` when there is nothing there.
    func folder(_ name: String) throws(ClaudeSession.Failure) -> OwnFolder? {
        guard try has(name) else { return nil }
        return try OwnFolder("\(path)/\(name)", openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    /// `nil` when there is nothing there. What is there has to be a plain file.
    func file(_ name: String) throws(ClaudeSession.Failure) -> URL? {
        guard try has(name) else { return nil }
        guard let info = info(of: name), info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw .unreadable }
        return URL(filePath: "\(path)/\(name)", directoryHint: .notDirectory)
    }

    func hasFile(_ name: String) -> Bool { info(of: name).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }

    /// Also a link. A name longer than the disk takes is not there.
    private func has(_ name: String) throws(ClaudeSession.Failure) -> Bool {
        if info(of: name) != nil { return true }
        guard errno == ENOENT || errno == ENAMETOOLONG else { throw .unreadable }
        return false
    }

    private func info(of name: String) -> stat? {
        var info = stat()
        return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    func contents(of name: String, limit: Int) throws(ClaudeSession.Failure) -> Data {
        // Without waiting: a pipe with this name would hold whoever opens it.
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw errno == ENOENT ? .missing : .unreadable }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= off_t(limit) else { throw .unreadable }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let count = read(file, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .unreadable }
            if count == 0 { return data }
            data += chunk.prefix(count)
            guard data.count <= limit else { throw .unreadable }
        }
    }
}
