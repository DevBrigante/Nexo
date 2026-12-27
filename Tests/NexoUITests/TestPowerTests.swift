import Foundation
import IOKit.pwr_mgt
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

/// The window tests run the real service, and must not keep awake the Mac they run on.
@MainActor
@Suite(.timeLimit(.minutes(2)), .enabled(if: hasAssertion() != nil, "the system refused to list the assertions"))
struct TestPowerTests {
    @Test func `a busy shell in a window test asks nothing of the real Mac`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        try #require(await waitUntil { frameView.state.program == "sleep" })
        // The answer comes after the service finished the check that saw the program.
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })

        // Another test in this process may hold a real one for an instant. One of this shell would stay while it is busy.
        #expect(await waitUntil(.seconds(10)) { hasAssertion() == false })
        #expect(scene.service.shells[0].inForeground == .program(name: "sleep", agent: nil))
    }
}

/// `nil` when the system refuses.
private func hasAssertion() -> Bool? {
    var list: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess else { return nil }
    let processes = list?.takeRetainedValue() as? [Int: [[String: Any]]] ?? [:]
    return processes[Int(getpid())]?.contains {
        $0[kIOPMAssertionNameKey] as? String == "Nexo: programa em uso no terminal"
    } ?? false
}
