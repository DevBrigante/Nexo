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
}
