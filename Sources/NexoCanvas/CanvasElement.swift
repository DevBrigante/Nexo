import CoreGraphics

/// A type of element this build shows on the canvas. Each one is declared with the rest of its own code, and the model knows
/// the ones it was made with. What is of any other type keeps its place in the file, and nothing else reaches it.
public struct CanvasElement: Equatable, Sendable {
    /// What its places have in the file.
    public let kind: CanvasNode.Kind
    /// In document points. Creating and resizing use this one.
    public let minimumSize: CGSize

    public init(kind: CanvasNode.Kind, minimumSize: CGSize) {
        self.kind = kind
        self.minimumSize = minimumSize
    }

    public static let terminal = CanvasElement(kind: .terminal, minimumSize: CGSize(width: 140, height: 130))
}
