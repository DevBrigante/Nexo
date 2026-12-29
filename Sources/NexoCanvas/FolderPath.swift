/// Absolute paths, only as text: nothing here goes to the disk.
public enum FolderPath {
    /// The list of projects may have one more slash at the start. See `WorkspaceList.adopt`.
    static func normal(_ path: String) -> String {
        let path: String = "/" + path.drop { $0 == "/" }
        return path != "/" && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// What comes after `folder`, from the slash on: empty for the folder itself, and `nil` for what is not in it.
    public static func rest(of path: String, in folder: String) -> String? {
        let path = normal(path), folder = normal(folder)
        if folder == "/" { return path }
        if path == folder { return "" }
        return path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count)) : nil
    }

    /// `rest` is as `rest(of:in:)` tells it.
    static func joining(_ folder: String, _ rest: String) -> String {
        let folder = normal(folder)
        return folder == "/" && !rest.isEmpty ? rest : folder + rest
    }
}
