import Foundation

public typealias LayoutReadResult = StoredReadResult<CanvasDocument>
public typealias LayoutError = StoredFileError

private let positionLimit: CGFloat = 1_000_000
private let sizeLimit: CGFloat = 100_000

public struct LayoutFile: Sendable {
    private let file: StoredFile<CanvasDocument>

    public init(base: URL, id: UUID) {
        file = StoredFile(
            base: base, subfolder: "projects", name: "\(id.uuidString.lowercased()).json",
            currentVersion: CanvasDocument.currentVersion, isValid: { Self.isValid($0, id) }
        )
    }

    public func read() -> LayoutReadResult { file.read() }
    public func write(_ d: CanvasDocument) throws { try file.write(d) }

    private static func isValid(_ d: CanvasDocument, _ id: UUID) -> Bool {
        guard d.id == id, d.version >= 1, d.version <= CanvasDocument.currentVersion,
              Set(d.nodes.map(\.terminal)).count == d.nodes.count
        else { return false }
        return d.nodes.allSatisfy { node in
            let origin = node.frame.origin
            let size = node.frame.size
            // Comparisons with NaN and infinity are false here.
            return abs(origin.x) <= positionLimit && abs(origin.y) <= positionLimit
                && size.width > 0 && size.width <= sizeLimit
                && size.height > 0 && size.height <= sizeLimit
        }
    }
}
