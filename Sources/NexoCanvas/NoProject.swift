import Foundation
import NexoStorage

/// The canvas that has no project. Its terminals open in the home folder, but it is not the project of that folder, which the
/// person may also open.
public enum NoProject {
    public static let name = "Sem projeto"
    /// For when a project of the list already has the id that this canvas always had.
    public static let otherID = UUID(uuidString: "6E65786F-0000-4000-8000-000000000002")!

    /// Never in the list, and with nothing of Git: nobody looks for a repository in the home folder.
    public static func workspace(_ id: UUID, home: String) -> Workspace {
        var workspace = Workspace(id: id, folder: home)
        workspace.look = WorkspaceLook(displayName: name)
        workspace.usesGit = false
        return workspace
    }
}

/// `no-project.json`: what the person already did with the canvas without a project. With anything else in it, or if another user
/// could open it, it is as if it were not there.
public struct NoProjectFile: Sendable {
    public static let name = "no-project.json"
    private static let version = 1
    private static let readLimit = 1024

    public struct State: Equatable, Sendable {
        /// The person already closed the welcome, or did something that closes it.
        public var isWelcomeSeen = false
        /// It was the last one on the screen, and not a project.
        public var isLastOpen = false

        public init(isWelcomeSeen: Bool = false, isLastOpen: Bool = false) {
            self.isWelcomeSeen = isWelcomeSeen
            self.isLastOpen = isLastOpen
        }
    }

    private struct Contents: Codable {
        var version: Int
        var isWelcomeSeen: Bool
        var isLastOpen: Bool
    }

    private let folder: PrivateFolder

    public init(base: URL) {
        folder = PrivateFolder(base)
    }

    public func read() -> State {
        guard case .data(let data) = folder.readOwn(Self.name, limit: Self.readLimit),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == ["version", "isWelcomeSeen", "isLastOpen"],
              let contents = try? JSONDecoder().decode(Contents.self, from: data), contents.version == Self.version
        else { return State() }
        return State(isWelcomeSeen: contents.isWelcomeSeen, isLastOpen: contents.isLastOpen)
    }

    private var isOfNewerVersion: Bool {
        guard case .data(let data) = folder.readOwn(Self.name, limit: Self.readLimit),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = fields["version"] as? Int else { return false }
        return version > Self.version
    }

    /// False when the disk did not take it, or when a newer version has more to say in it, and then the file is as it was.
    @discardableResult
    public func write(_ state: State) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let contents = Contents(version: Self.version, isWelcomeSeen: state.isWelcomeSeen, isLastOpen: state.isLastOpen)
        guard !isOfNewerVersion, let data = try? encoder.encode(contents) else { return false }
        do {
            try folder.write(Self.name, data)
            return true
        } catch {
            return false
        }
    }
}
