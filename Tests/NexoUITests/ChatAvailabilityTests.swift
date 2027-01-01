import NexoProtocol
@testable import NexoUI
import Testing

struct ChatAvailabilityTests {
    @Test func `the app that people use has no chats, and every other has`() {
        #expect(AppChannel.allCases.filter { !$0.showsChat } == [.production])
    }
}
