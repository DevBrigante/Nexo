import Foundation

/// Where one folder is in another.
enum FolderPlace {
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
        if folder == "/" { return path.hasPrefix("/") ? path : nil }
        return path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count)) : nil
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

    /// `nil` for the root.
    private static func split(_ path: String) -> (parent: String, name: String)? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        return (slash == path.startIndex ? "/" : String(path[..<slash]), String(path[path.index(after: slash)...]))
    }
}
