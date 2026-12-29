import AppKit
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

private final class ClosableWindow: NSWindow {
    var wasClosed = false
    override func close() { wasClosed = true }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct AppChannelScreensTests {
    @Test(arguments: AppChannel.allCases) func `the window and the menu have the name of the channel`(channel: AppChannel) throws {
        #expect(CanvasWindow(channel: channel).title == channel.name)
        let item = try #require(NexoApp.menu(channel: channel).items.first), menu = try #require(item.submenu)
        #expect(item.title == channel.name && menu.title == channel.name)
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title)
            == ["Sobre o \(channel.name)", "Ocultar \(channel.name)", "Encerrar \(channel.name)"])
    }

    /// The version and the build are the ones of the `Info.plist`, which macOS reads.
    @Test func `the first item of the menu opens the panel about the app`() throws {
        let about = try #require(NexoApp.menu().items.first?.submenu?.items.first)
        let target = try #require(about.target as? NexoApp.AppDelegate), action = try #require(about.action)
        #expect(target.responds(to: action))
        #expect(about.keyEquivalent.isEmpty)
        for channel in AppChannel.allCases {
            let options = NexoApp.aboutOptions(channel: channel)
            #expect(options.count == 1 && options[.applicationName] as? String == channel.name)
        }
    }

    @Test func `⌘W closes the panel in front, and not the terminal behind it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try #require(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Fechar terminal"))
        #expect(!scene.window.validateMenuItem(close))
        _ = try await scene.open()
        var asked = 0
        scene.window.onCloseTerminal = { asked += 1 }

        let panel = ClosableWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        scene.window.otherWindow = panel
        #expect(scene.window.validateMenuItem(close))
        scene.window.closeTerminal(nil)
        #expect(panel.wasClosed && asked == 0)

        scene.window.otherWindow = nil
        #expect(scene.window.validateMenuItem(close))
        scene.window.closeTerminal(nil)
        #expect(asked == 1)
    }
}
