import Foundation

/// Where one folder is in another.
enum FolderPlace {
    /// Paths are cut by the bytes, as the disk does: for Swift, a mark after a bar makes one character with it.
    private static let bar = UInt8(ascii: "/")

    static func isAbsolute(_ path: String) -> Bool { path.utf8.first == bar }

    /// The folder that something is in, and its name there. `nil` for the root.
    static func split(_ path: String) -> (parent: String, name: String)? {
        guard path != "/", let last = path.utf8.lastIndex(of: bar) else { return nil }
        return (last == path.startIndex ? "/" : String(path[..<last]), String(path[path.utf8.index(after: last)...]))
    }

    /// Without the slash that the panel of macOS may leave at the end, and Git never does.
    static func normal(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// What comes after `folder`, from the slash on: empty for the folder itself, and `nil` for what is not in it. Only by how
    /// they are written.
    static func writtenRest(of path: String, in folder: String) -> String? {
        if path == folder { return "" }
        if folder == "/" { return isAbsolute(path) ? path : nil }
        // As many bars as in the folder, whatever way the accents of each one are written.
        var bars = folder.utf8.count { $0 == bar }
        for i in path.utf8.indices where path.utf8[i] == bar {
            if bars == 0 { return String(path[..<i]) == folder ? String(path[i...]) : nil }
            bars -= 1
        }
        return nil
    }

    /// The same, by what the folders are on the disk: Git and macOS may write the same one in two ways, with other capital
    /// letters or through a link. What is not there goes by its name, in the closest folder that is. May block.
    static func rest(of path: String, in folder: String) -> String? {
        if let rest = writtenRest(of: path, in: folder) { return rest }
        var place = GitCommand.resolved(path) ?? path, rest = ""
        while true {
            if isSame(place, folder) { return rest }
            guard let (parent, name) = split(place) else { return nil }
            (place, rest) = (parent, "/" + name + rest)
        }
    }

    /// Without links, as far as it is there. What is not goes by its name. May block.
    static func resolved(_ path: String) -> String {
        var place = path, rest = ""
        while true {
            if let found = GitCommand.resolved(place) { return found == "/" && !rest.isEmpty ? rest : found + rest }
            guard let (parent, name) = split(place) else { return path }
            (place, rest) = (parent, "/" + name + rest)
        }
    }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        switch (file(one), file(other)) {
        case (let one?, let other?): return one == other
        case (nil, nil):
            guard let (parent, name) = split(one), let (otherParent, otherName) = split(other), name == otherName
            else { return false }
            return isSame(parent, otherParent)
        default: return false
        }
    }

    private struct File: Equatable {
        var device: dev_t
        var number: ino_t
    }

    private static func file(_ path: String) -> File? {
        var info = stat()
        return stat(path, &info) == 0 ? File(device: info.st_dev, number: info.st_ino) : nil
    }
}
