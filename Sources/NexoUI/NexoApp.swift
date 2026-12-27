import AppKit
import NexoCanvas
import NexoProtocol

@MainActor
public enum NexoApp {
    /// The only workspace of this version, in the home folder.
    static let project = UUID(uuidString: "6E65786F-0000-4000-8000-000000000001")!

    private static let delegate = AppDelegate()

    /// For the first line of the program. `PeerCheck` tells why. False when the system refuses.
    public static func dropInheritedSockets() -> Bool { PeerCheck.dropStandardSockets() }

    /// `--check-resources`: 0 when everything loads. Opens no window.
    public static func checkResources() -> Int32 {
        let missing = Resources.check()
        for name in missing { FileHandle.standardError.write(Data("missing resource: \(name)\n".utf8)) }
        return missing.isEmpty ? 0 : 1
    }

    /// `--check-service`: prints `ok` when this window and its service confirm each other, with the service of `NEXO_HOME`.
    /// `EX_TEMPFAIL` is a Mac that refuses the socket, where nothing was proved. Opens no window.
    public static func checkService() -> Never {
        let address = ServiceAddress.standard()
        guard !address.refusesSocket else { exit(EX_TEMPFAIL) }
        let launcher = ServiceLauncher(address: address, executable: serviceExecutable)
        Task.detached {
            try? await Task.sleep(for: .seconds(8))
            fail()
        }
        Task.detached {
            guard let channel = try? await launcher.connect(), channel.otherProcess == nil else { fail() }
            print("ok")
            exit(0)
        }
        dispatchMain()
    }

    private nonisolated static func fail() -> Never {
        FileHandle.standardError.write(Data("service not confirmed\n".utf8))
        exit(1)
    }

    /// The one next to this program.
    private static var serviceExecutable: URL {
        (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "nexo-service")
    }

    public static func run() {
        // Holding a key repeats the letter instead of opening the accent list, as in every terminal.
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        Fonts.register()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.mainMenu = menu()
        app.delegate = delegate
        app.run()
    }

    static func menu() -> NSMenu {
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            return item
        }
        // Without Shift, the key of + is =.
        let plusWithoutShift = NSMenuItem(title: "Aproximar", action: #selector(CanvasWindow.zoomCanvasIn), keyEquivalent: "=")
        plusWithoutShift.isHidden = true
        plusWithoutShift.allowsKeyEquivalentWhenHidden = true
        let redo = NSMenuItem(title: "Refazer", action: #selector(CanvasWindow.redoLayout), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        let neighbors = [
            ("Terminal à esquerda", #selector(CanvasWindow.focusTerminalToTheLeft), .left),
            ("Terminal à direita", #selector(CanvasWindow.focusTerminalToTheRight), .right),
            ("Terminal acima", #selector(CanvasWindow.focusTerminalAbove), .up),
            ("Terminal abaixo", #selector(CanvasWindow.focusTerminalBelow), .down),
        ].map { (title: String, action: Selector, direction: Direction) in
            let item = NSMenuItem(title: title, action: action, keyEquivalent: direction.key)
            item.keyEquivalentModifierMask = [.command, .option]
            return item
        }
        let menuBar = NSMenu()
        menuBar.addItem(submenu("Nexo", [
            NSMenuItem(title: "Ocultar Nexo", action: #selector(NSApplication.hide), keyEquivalent: "h"),
            .separator(),
            NSMenuItem(title: "Encerrar Nexo", action: #selector(NSApplication.terminate), keyEquivalent: "q"),
        ]))
        menuBar.addItem(submenu("Terminal", [
            NSMenuItem(title: "Fechar terminal", action: #selector(CanvasWindow.closeTerminal), keyEquivalent: "w"),
            .separator(),
        ] + neighbors))
        menuBar.addItem(submenu("Editar", [
            NSMenuItem(title: "Desfazer", action: #selector(CanvasWindow.undoLayout), keyEquivalent: "z"),
            redo,
            .separator(),
            NSMenuItem(title: "Copiar", action: #selector(TerminalScreenView.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Colar", action: #selector(TerminalScreenView.paste(_:)), keyEquivalent: "v"),
        ]))
        menuBar.addItem(submenu("Visualizar", [
            NSMenuItem(title: "Aproximar", action: #selector(CanvasWindow.zoomCanvasIn), keyEquivalent: "+"),
            plusWithoutShift,
            NSMenuItem(title: "Afastar", action: #selector(CanvasWindow.zoomCanvasOut), keyEquivalent: "-"),
            NSMenuItem(title: "Tamanho real", action: #selector(CanvasWindow.showActualSize), keyEquivalent: "0"),
            NSMenuItem(title: "Enquadrar tudo", action: #selector(CanvasWindow.fitAll), keyEquivalent: "9"),
        ]))
        return menuBar
    }

    @MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
        private var window: CanvasWindow?
        var controller: CanvasController?
        /// What to do once it may leave. The app asks again, and this time goes.
        var terminate: @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
        private var mayLeave = false

        func applicationDidFinishLaunching(_ notification: Notification) {
            let address = ServiceAddress.standard()
            let launcher = ServiceLauncher(address: address, executable: serviceExecutable)

            let window = CanvasWindow()
            let controller = CanvasController(canvasView: window.canvasView, environment: .init(
                connect: { try await launcher.connect() },
                layoutFile: LayoutFile(base: address.base, id: project),
                project: project,
                home: NSHomeDirectory(),
                clipboard: SystemClipboard(),
                secureInput: MacSecureInput(),
                chooseFolder: { [weak window] in
                    guard let window else { return nil }
                    return await chooseFolder(over: window)
                },
                quit: { NSApplication.shared.terminate(nil) },
                activate: { NSApplication.shared.activate() }
            ))
            window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
            // The red button is equivalent to ⌘Q.
            window.onClose = { NSApplication.shared.terminate(nil) }
            self.window = window
            self.controller = controller
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            Task { await controller.start() }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            // The folder panel would stay over the question.
            (window?.attachedSheet as? NSSavePanel)?.cancel(nil)
            return reply(systemExit: isSystemExit(NSAppleEventManager.shared().currentAppleEvent)) {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }

        /// The question is drawn on the canvas, and waiting for it inside AppKit would hold its clicks. So the first answer
        /// is no, and the app asks again when it may leave. Only macOS itself waits, and then there is no question.
        func reply(systemExit: Bool, whenReady: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
            guard let controller, !mayLeave else { return .terminateNow }
            Task {
                guard await controller.quit(systemExit: systemExit) else { return }
                mayLeave = true
                if systemExit { whenReady() } else { terminate() }
            }
            return systemExit ? .terminateLater : .terminateCancel
        }

        func applicationWillTerminate(_ notification: Notification) {
            controller?.shutDown()
        }
    }

    /// macOS says why it asks the app to quit when it is shutting down, restarting or logging out.
    static func isSystemExit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication else { return false }
        let key = AEKeyword(kAEQuitReason)
        guard let reason = event.attributeDescriptor(forKeyword: key) ?? event.paramDescriptor(forKeyword: key)
        else { return false }
        let reasons = [
            kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown,
        ].map { OSType($0) }
        return reasons.contains(reason.typeCodeValue) || reasons.contains(reason.enumCodeValue)
    }

    private static func chooseFolder(over window: NSWindow) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Localizar"
        return await panel.beginSheetModal(for: window) == .OK ? panel.url?.path : nil
    }
}
