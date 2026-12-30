import Foundation
import NexoStorage

/// The name the person writes for a file.
public struct MarkdownName: Equatable, Sendable {
    public enum Problem: Error, Equatable, Sendable {
        case empty, slash, invalid
    }

    /// With its extension.
    public let value: String

    /// In UTF-8. No disk of a Mac takes a longer one.
    private static let byteLimit = 255
    private static let endings = [".md", ".markdown"]

    public static func isMarkdown(_ name: String) -> Bool { ending(of: name) != nil }

    private static func ending(of name: String) -> Substring? {
        endings.first { name.lowercased().hasSuffix($0) }.map { name.suffix($0.count) }
    }

    /// Without the extension it gets the one of `old`, or the usual one.
    public init(_ written: String, inPlaceOf old: String = "") throws(Problem) {
        let name = written.trimmingCharacters(in: .whitespacesAndNewlines), ending = Self.ending(of: name)
        guard !name.dropLast(ending?.count ?? 0).allSatisfy(\.isWhitespace) else { throw .empty }
        // The Finder shows a colon as a slash.
        guard !name.contains(where: { $0 == "/" || $0 == ":" }) else { throw .slash }
        value = ending == nil ? name + (Self.ending(of: old) ?? ".md") : name
        // With a point first nobody would see it again.
        guard value.utf8.count <= Self.byteLimit, !value.hasPrefix("."),
              !value.unicodeScalars.contains(where: { [.control, .format, .lineSeparator, .paragraphSeparator]
                  .contains($0.properties.generalCategory) && $0 != "\u{200D}" })
        else { throw .invalid }
    }

    /// For a copy of this file, next to it.
    public static func copy(of name: String) -> String {
        let ending = ending(of: name) ?? ".md"
        return name.dropLast(isMarkdown(name) ? ending.count : 0) + "-copia" + ending
    }

    /// For a note that never was a file, from its title.
    public static func of(_ title: String) -> String {
        let plain = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let words = plain.split { !$0.isLetter && !$0.isNumber }
        var name = ""
        for word in words where name.count + word.count < 60 { name += (name.isEmpty ? "" : "-") + word }
        return (name.isEmpty ? "nota" : name) + ".md"
    }
}

/// The Markdown files in a folder of the person, and in the ones below it.
public struct MarkdownList: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let file: UserFile
        /// From the folder that was looked at. Empty in that one.
        public let folder: String
        public let modified: Date
        public let identity: UserFile.Identity
    }

    /// The last ones to change first.
    public var entries: [Entry] = []
    /// There may be others: the folder has too much to look at, or something in it does not open.
    public var isPartial = false

    /// What a program puts there by itself, and what nobody would choose from a list.
    private static let skipped: Set<String> = ["node_modules", "Pods", "DerivedData"]

    /// In the home folder. The Mac asks the person before a program looks into most of these, and what a program keeps in the
    /// first one is not theirs to choose from. One of them, or one inside it, may still be the folder that they chose.
    private static let ofTheMac = ["Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]

    /// No link is followed, and nothing hidden is looked at.
    public init(
        in folder: String, home: String = NSHomeDirectory(), entries limit: Int = 200, looking most: Int = 20_000
    ) throws(UserFile.Problem) {
        let root = try UserFile.real(folder), home = (try? UserFile.real(home)) ?? home
        let closed = Set(Self.ofTheMac.map { home + "/" + $0 })
        var next = [""], looked = 0
        // The nearest first, so that a limit leaves out what is deeper.
        while !next.isEmpty {
            let current = next.removeFirst()
            let path = current.isEmpty ? root : root + "/" + current
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
                if current.isEmpty { throw UserFile.Problem() }
                isPartial = true
                continue
            }
            for name in names.sorted() where !name.hasPrefix(".") {
                looked += 1
                guard looked <= most else {
                    isPartial = true
                    next = []
                    break
                }
                var info = stat()
                guard lstat(path + "/" + name, &info) == 0 else { continue }
                if info.st_mode & S_IFMT == S_IFDIR {
                    if closed.contains(path == "/" ? "/" + name : path + "/" + name) {
                        isPartial = true
                    } else if !Self.skipped.contains(name) {
                        next.append(current.isEmpty ? name : current + "/" + name)
                    }
                } else if info.st_mode & S_IFMT == S_IFREG, MarkdownName.isMarkdown(name) {
                    entries.append(Entry(
                        file: UserFile(folder: path, name: name), folder: current,
                        modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)),
                        identity: UserFile.Identity(info)
                    ))
                }
            }
        }
        entries.sort { ($1.modified, $0.file.path) < ($0.modified, $1.file.path) }
        if entries.count > limit {
            entries.removeLast(entries.count - limit)
            isPartial = true
        }
    }
}

extension MarkdownDisk {
    public func list(in folder: String, home: String) async -> Result<MarkdownList, UserFile.Problem> {
        await ask { () throws(UserFile.Problem) in try MarkdownList(in: folder, home: home) }
    }
}
