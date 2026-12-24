import CoreGraphics
import Testing
@testable import NexoUI

@Suite("Resources")
struct ResourcesTests {
    @Test("nothing is missing")
    func nothingMissing() {
        #expect(Resources.check().isEmpty)
    }

    @Test("a missing file has no address")
    func missing() {
        #expect(Resources.url("does-not-exist.ttf") == nil)
    }

    @Test("icons fit in the box", arguments: Icon.allCases)
    func icons(icon: Icon) {
        let rect = CGRect(x: 5, y: 7, width: 40, height: 40)
        let box = icon.path(in: rect).boundingBoxOfPath
        // The minus is a single line, without height.
        #expect(max(box.width, box.height) > 0)
        #expect(rect.contains(box))
    }
}
