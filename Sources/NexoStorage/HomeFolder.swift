import Foundation

/// What Nexo does not look into by itself, when who asks for a list of files is in the home folder.
public enum HomeFolder {
    /// The Mac asks the person before a program looks into most of these, and what programs keep in the first one is not of the
    /// person to choose from.
    private static let closed = ["Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]

    /// The paths of these folders from `root`, which may be the home folder or one above it. Empty for any other: one of them, or
    /// one inside it, may be the folder that the person chose.
    public static func closedFolders(from root: String, home: String) -> Set<String> {
        guard let way = path(of: home, from: root) else { return [] }
        return Set(closed.map { way.isEmpty ? $0 : way + "/" + $0 })
    }

    /// Empty for `root` itself, and `nil` for what is not in it.
    public static func path(of folder: String, from root: String) -> String? {
        func parts(_ path: String) -> [Substring] { ((try? UserFile.real(path)) ?? path).split(separator: "/") }
        let root = parts(root), folder = parts(folder)
        return folder.starts(with: root) ? folder.dropFirst(root.count).joined(separator: "/") : nil
    }
}
