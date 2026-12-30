import CoreGraphics
@testable import NexoUI
import Testing

/// A list that says each time where it is now.
private final class FakeList {
    private var follower = EndFollower()
    private var place: EndFollower.Place
    var isFollowing: Bool { follower.isFollowing }

    init(_ offset: CGFloat = 0, _ height: CGFloat = 0, _ content: CGFloat = 0) {
        place = EndFollower.Place(offset: offset, height: height, content: content)
    }

    /// Whether it is told to go to the end.
    func move(_ offset: CGFloat, _ height: CGFloat, _ content: CGFloat, isScrolling: Bool = false) -> Bool {
        let new = EndFollower.Place(offset: offset, height: height, content: content)
        defer { place = new }
        return follower.moved(from: place, to: new, isScrolling: isScrolling)
    }
}

@Suite struct EndFollowerTests {
    @Test func `it goes to the end while the list takes its size, and as it grows`() {
        let list = FakeList()
        // What comes later is a little taller than what was expected.
        #expect(!list.move(0, 500, 480) && list.move(0, 500, 540) && !list.move(40, 500, 540))
        // Something new, and then a shorter window.
        #expect(list.move(40, 500, 640) && !list.move(140, 500, 640) && list.move(140, 300, 640) && !list.move(340, 300, 640))
        // Not quite there yet.
        #expect(list.move(340, 300, 900) && list.move(500, 300, 900) && !list.move(600, 300, 900))
        // A list that got shorter takes it up by itself.
        #expect(list.move(200, 300, 520) && list.isFollowing)
    }

    @Test(arguments: [true, false]) func `it leaves alone who went up, until they come back`(isScrolling: Bool) {
        let list = FakeList(500, 300, 800)
        #expect(!list.move(499.5, 300, 800, isScrolling: isScrolling) && list.isFollowing)
        #expect(!list.move(400, 300, 800, isScrolling: isScrolling) && !list.isFollowing)
        #expect(!list.move(400, 300, 1000) && !list.move(650, 300, 1000, isScrolling: isScrolling) && !list.isFollowing)
        #expect(!list.move(700, 300, 1000, isScrolling: isScrolling) && list.isFollowing)
    }

    /// The rows that come into view say how tall they are only then.
    @Test func `a gesture up counts also when the list changes its size with it`() {
        let list = FakeList(500, 300, 800)
        #expect(!list.move(420, 300, 760, isScrolling: true) && !list.isFollowing)
    }
}
