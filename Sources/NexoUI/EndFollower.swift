import CoreGraphics

/// Keeps a list at its end, also while it grows, until the person goes up in it. Going back to the end starts it again.
struct EndFollower: Equatable {
    struct Place: Equatable {
        /// From the top of the content to the top of what shows.
        var offset: CGFloat
        /// Of what shows, and of all there is.
        var height: CGFloat, content: CGFloat

        /// Up to the rounding of the scale.
        var isAtEnd: Bool { offset + height >= content - 1 }
    }

    private(set) var isFollowing = true

    /// Whether to go to the end now. `isScrolling` is a gesture of the person. A wheel without gestures and the keys do not say so, and
    /// then going up counts when no change of size explains it.
    mutating func moved(from old: Place, to new: Place, isScrolling: Bool) -> Bool {
        if new.isAtEnd {
            isFollowing = true
            return false
        }
        if new.offset < old.offset, isScrolling || new.content >= old.content && new.height <= old.height { isFollowing = false }
        return isFollowing
    }
}
