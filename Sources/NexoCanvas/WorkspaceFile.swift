import Foundation

/// `workspaces.json`. The only place with the folder of each project.
public struct WorkspaceFile: Sendable {
    private let file: StoredFile<WorkspaceList>

    public init(base: URL) {
        file = StoredFile(
            base: base, name: "workspaces.json", currentVersion: WorkspaceList.currentVersion, isValid: \.isValid
        )
    }

    public func read() -> StoredReadResult<WorkspaceList> { file.read() }
    public func write(_ list: WorkspaceList) throws { try file.write(list) }
}
