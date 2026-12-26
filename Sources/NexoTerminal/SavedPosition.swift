import Foundation
import SwiftTerm

/// The position a program saved with `ESC 7`, as the last sequence of a snapshot.
///
/// A narrower width keeps the blank row it is on. A window that did not know it would show other lines than the service from
/// then on. `ESC 7` is not enough to tell it, because after a resize the position may be above or below the screen.
///
/// The sequence is `CSI > above ; below ; column s`, in rows from the top of the screen. The engine ignores it, and a window
/// only looks for it in a snapshot, never in what a program writes.
extension Terminal {
    /// Empty when no program saved one.
    public var savedPosition: Data {
        guard buffer.hasSavedPosition, !isCurrentBufferAlternate else { return Data() }
        return Data("\u{1B}[>\(max(-buffer.savedY, 0));\(max(buffer.savedY, 0));\(buffer.savedX)s".utf8)
    }

    /// After reading the snapshot, which may save another position on the way to a pending wrap.
    public func restoreSavedPosition(from snapshot: Data) {
        var numbers: [Int] = []
        if let start = snapshot.lastIndex(of: 0x1B) {
            let sequence = String(decoding: snapshot[start...], as: UTF8.self)
            if sequence.hasPrefix("\u{1B}[>"), sequence.hasSuffix("s") {
                numbers = sequence.dropFirst(3).dropLast().split(separator: ";").compactMap { Int($0) }
            }
        }
        buffer.hasSavedPosition = numbers.count == 3
        guard buffer.hasSavedPosition else { return }
        buffer.savedY = numbers[1] - numbers[0]
        buffer.savedX = numbers[2]
    }
}
