import AppKit
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

/// Stands for a window that has the keyboard, and never appears. Closing it is only counted.
final class FrontWindow: NSWindow {
    enum Kind { case panel, withoutCloseButton, sheet, withSheet }

    private var over: NSWindow?
    private var under: NSWindow?
    var closings = 0

    convenience init(_ kind: Kind) {
        let style: NSWindow.StyleMask = kind == .withoutCloseButton ? [.titled] : [.titled, .closable]
        self.init(contentRect: .zero, styleMask: style, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        if kind == .sheet { over = NSWindow() }
        if kind == .withSheet { under = NSWindow() }
    }

    override var sheetParent: NSWindow? { over }
    override var attachedSheet: NSWindow? { under }
    override func close() { closings += 1 }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct AppChannelScreensTests {
    @Test(arguments: AppChannel.allCases) func `the window and the menu have the name of the channel`(channel: AppChannel) throws {
        #expect(CanvasWindow(channel: channel).title == channel.name)
        let item = try #require(NexoApp.menu(channel: channel).items.first), menu = try #require(item.submenu)
        #expect(item.title == channel.name && menu.title == channel.name)
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title)
            == ["Sobre o \(channel.name)", "Conexão entre agentes…", "Enviar feedback…", "Ocultar \(channel.name)", "Encerrar \(channel.name)"])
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

    // MARK: ⌘W

    private func closeItem() throws -> NSMenuItem {
        try #require(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Fechar terminal"))
    }

    @Test(arguments: [false, true])
    func `⌘W closes the panel in front, with or without a terminal behind it`(hasTerminal: Bool) async throws {
        let scene = Scene(), close = try closeItem(), panel = FrontWindow(.panel)
        await scene.controller.start()
        if hasTerminal { _ = try await scene.open() }
        #expect(scene.window.validateMenuItem(close) == hasTerminal)
        var asked = 0
        scene.window.onCloseTerminal = { asked += 1 }

        scene.window.otherWindow = panel
        #expect(scene.window.validateMenuItem(close))
        scene.window.closeTerminal(nil)
        #expect(panel.closings == 1 && asked == 0)

        scene.window.otherWindow = nil
        #expect(scene.window.validateMenuItem(close) == hasTerminal)
    }

    @Test func `⌘W with the canvas in front closes the terminal, and never the window`() async throws {
        let scene = Scene(), close = try closeItem()
        await scene.controller.start()
        _ = try await scene.open()
        var asked = 0
        scene.window.onCloseTerminal = { asked += 1 }
        scene.window.otherWindow = scene.window
        // Or it would hold itself, and outlive the test.
        defer { scene.window.otherWindow = nil }
        #expect(scene.window.validateMenuItem(close))
        scene.window.closeTerminal(nil)
        #expect(asked == 1)
        #expect(CanvasWindow.panel(withKeyboard: scene.window) == nil)
    }

    /// Without a terminal, nothing else enables the item.
    @Test(arguments: [.withoutCloseButton, .sheet, .withSheet] as [FrontWindow.Kind])
    func `⌘W does not close a window without a close button, a sheet, or one that has a sheet`(kind: FrontWindow.Kind) async throws {
        let scene = Scene(), close = try closeItem(), front = FrontWindow(kind)
        await scene.controller.start()
        scene.window.otherWindow = front
        #expect(!scene.window.validateMenuItem(close))
        scene.window.closeTerminal(nil)
        #expect(front.closings == 0)
    }

    /// AppKit goes from the window of the canvas to the delegate of the app when that window is minimized.
    @Test func `without the window of the canvas, the app itself closes the panel`() throws {
        let delegate = NexoApp.AppDelegate(), close = try closeItem(), panel = FrontWindow(.panel)
        let about = try #require(NexoApp.menu().items.first?.submenu?.items.first)
        #expect(close.target == nil && delegate.responds(to: close.action))

        delegate.keyboardOwner = { panel }
        #expect(delegate.validateMenuItem(close) && delegate.validateMenuItem(about))
        delegate.closeTerminal(nil)
        #expect(panel.closings == 1)

        for front in [nil, FrontWindow(.sheet)] {
            delegate.keyboardOwner = { front }
            #expect(!delegate.validateMenuItem(close) && delegate.validateMenuItem(about))
            delegate.closeTerminal(nil)
            #expect((front?.closings ?? 0) == 0)
        }
    }

    // MARK: The program

    @Test func `the service looks for the plugin by the name that it is installed with`() {
        for channel in AppChannel.allCases { #expect(channel.pluginName == channel.agentIdentity.pluginName) }
    }

    private func answers(_ program: URL, to channel: AppChannel) async throws -> Bool {
        let nexo = try ChildProcess(program, ["--check-channel", channel.rawValue])
        try #require(await waitUntil { nexo.exitCode() != nil })
        return nexo.exitCode() == 0
    }

    @Test(arguments: AppChannel.allCases) func `the app is of the channel in its bundle`(channel: AppChannel) async throws {
        let contents = TestFolder.new().appending(path: "\(channel.name).app/Contents")
        let program = contents.appending(path: "MacOS/Nexo")
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: #require(builtProgram("Nexo")), to: program)
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/info-plist.sh")
        let plist = try await run("/bin/bash", [script.path, channel.rawValue, "1"])
        try #require(plist.code == 0)
        try plist.output.write(to: contents.appending(path: "Info.plist"), atomically: true, encoding: .utf8)
        for other in AppChannel.allCases { #expect(try await answers(program, to: other) == (other == channel)) }
    }

    @Test func `the program outside an app is the one of debug`() async throws {
        let program = try #require(builtProgram("Nexo"))
        for channel in AppChannel.allCases { #expect(try await answers(program, to: channel) == (channel == .debug)) }
    }

    @Test func `the check of the service needs to be told a folder`() async throws {
        let home = TestFolder.new()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let nexo = try ChildProcess(
            #require(builtProgram("Nexo")), ["--check-service"], environment: ["NEXO_HOME": "", "CFFIXED_USER_HOME": home.path]
        )
        #expect(await waitUntil { nexo.exitCode() != nil })
        #expect(nexo.exitCode() == EX_USAGE)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support").path))
    }
}
