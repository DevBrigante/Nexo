import Foundation
import NexoStorage

/// Which file something on the canvas shows. Inside the folder of the project it goes along when that folder moves.
public struct FileReference: Codable, Hashable, Sendable {
    /// From the folder of the project, or from the root of the disk when it starts with a slash.
    public let path: String

    /// `nil` when it cannot be the path of a file, or would leave the folder of the project unseen.
    public init?(_ path: String) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst(path.hasPrefix("/") ? 1 : 0)
        guard path.utf8.count <= 1024, !path.utf8.contains(0), !parts.isEmpty, parts.allSatisfy({ !["", ".", ".."].contains($0) })
        else { return nil }
        self.path = path
    }

    /// `project` is the real path of its folder.
    public init?(_ file: UserFile, project: String) {
        let inside = project.hasSuffix("/") ? project : project + "/"
        self.init(file.path.hasPrefix(inside) ? String(file.path.dropFirst(inside.count)) : file.path)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let reference = Self(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a file")
        }
        self = reference
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(path)
    }

    public var isInProject: Bool { !path.hasPrefix("/") }
    public var name: String { String(path[(path.lastIndex(of: "/").map(path.index(after:)) ?? path.startIndex)...]) }

    /// The same folder, and another name.
    public func renamed(to name: String) -> FileReference? {
        name.contains("/") ? nil : Self(String(path.dropLast(self.name.count)) + name)
    }

    /// It asks the disk where the folder of the project is, which may take long.
    public func file(inProject folder: String) throws(UserFile.Problem) -> UserFile {
        if isInProject { return try UserFile(in: folder, path) }
        return UserFile(folder: path.count == name.count + 1 ? "/" : String(path.dropLast(name.count + 1)), name: name)
    }
}
