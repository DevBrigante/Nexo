import Foundation
@testable import NexoProtocol
import Testing

@Suite struct AppChannelTests {
    @Test func `each channel has a name and a folder of its own`() {
        #expect(AppChannel.allCases.map(\.name) == ["Nexo", "Nexo Homologação", "Nexo Debug"])
        let folders = AppChannel.allCases.map { ServiceAddress.standard(channel: $0, environment: [:]).base }
        #expect(folders.map(\.lastPathComponent) == ["Nexo", "Nexo Staging", "Nexo Debug"])
        #expect(folders.allSatisfy { $0.deletingLastPathComponent().path == URL.applicationSupportDirectory.path })
    }

    @Test(arguments: [
        nil, [:], ["CFBundleName": "Nexo", "CFBundleIdentifier": "local.nexo.desktop"],
        ["NexoChannel": ""], ["NexoChannel": "Production"], ["NexoChannel": "production "], ["NexoChannel": "beta"],
        ["nexochannel": "production"],
    ] as [[String: String]?])
    func `without a known channel it is the one of debug`(info: [String: String]?) {
        #expect(AppChannel(info: info) == .debug)
    }

    @Test func `a channel that is not text is the one of debug`() {
        #expect(AppChannel(info: ["NexoChannel": 1]) == .debug)
        #expect(AppChannel(info: ["NexoChannel": ["production"]]) == .debug)
    }

    /// These tests are in no app, as with `swift run`.
    @Test func `a program outside an app does not open the folder of production`() {
        #expect(AppChannel.current == .debug)
        #expect(ServiceAddress.standard(environment: [:]).base.lastPathComponent == "Nexo Debug")
        #expect(ServiceAddress.standard(environment: ["NEXO_HOME": ""]).base.lastPathComponent == "Nexo Debug")
    }

    @Test(arguments: AppChannel.allCases) func `NEXO_HOME comes before the channel`(channel: AppChannel) {
        let environment = ["NEXO_HOME": "/tmp/somewhere else"]
        #expect(ServiceAddress.standard(channel: channel, environment: environment).base.path == "/tmp/somewhere else")
        #expect(ServiceAddress.given(by: environment)?.base.path == "/tmp/somewhere else")
    }

    @Test func `nobody but the window chooses the folder of the service`() {
        #expect(ServiceAddress.given(by: [:]) == nil)
        #expect(ServiceAddress.given(by: ["NEXO_HOME": ""]) == nil)
    }
}
