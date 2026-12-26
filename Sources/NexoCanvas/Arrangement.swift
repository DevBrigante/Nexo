import CoreGraphics
import Foundation

/// What can be done at once to the places of the selected terminals. No size changes.
public enum Arrangement: Sendable {
    /// All the tops go to the highest one.
    case alignTop
    /// The first and the last stay, and what is between each one and the next gets even.
    case distribute

    /// Where each of them goes. With nothing to do, where it already is.
    func placing(_ frames: [UUID: CGRect]) -> [UUID: CGRect] {
        switch self {
        case .alignTop:
            guard let top = frames.values.map(\.minY).min() else { return frames }
            return frames.mapValues { CGRect(x: $0.minX, y: top, width: $0.width, height: $0.height) }
        case .distribute:
            return Self.distributing(frames)
        }
    }

    private static func distributing(_ frames: [UUID: CGRect]) -> [UUID: CGRect] {
        guard frames.count > 2 else { return frames }
        func spread(_ centers: [CGFloat]) -> CGFloat { (centers.max() ?? 0) - (centers.min() ?? 0) }
        let isAcross = spread(frames.values.map(\.midX)) >= spread(frames.values.map(\.midY))
        let axis: AlignmentGuide.Axis = isAcross ? .vertical : .horizontal
        let ordered = frames.map { (terminal: $0.key, extent: Extent.across(axis, $0.value)) }.sorted {
            // The same terminals always end in the same places.
            let middles = ($0.extent.start + $0.extent.length / 2, $1.extent.start + $1.extent.length / 2)
            return middles.0 == middles.1 ? $0.terminal.uuidString < $1.terminal.uuidString : middles.0 < middles.1
        }
        let first = ordered[0].extent, last = ordered[ordered.count - 1].extent, between = ordered[1..<(ordered.count - 1)]

        // In whole points, no gap differs from another by more than one. Negative when they do not fit.
        let free = (last.start - first.end - between.map(\.extent.length).reduce(0, +) + roundingError).rounded(.down)
        var placed = frames, taken = first.end
        for (index, item) in between.enumerated() {
            let gaps = (free * CGFloat(index + 1) / CGFloat(ordered.count - 1)).rounded(.up)
            let start = taken + gaps
            taken += item.extent.length
            if isAcross { placed[item.terminal]?.origin.x = start } else { placed[item.terminal]?.origin.y = start }
        }
        return placed
    }
}
