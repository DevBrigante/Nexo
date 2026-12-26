import AppKit
import NexoCanvas
import NexoProtocol

@MainActor
public enum NexoApp {
    /// The only workspace of this version, in the home folder.
    static let project = UUID(uuidString: "6E65786F-0000-4000-8000-000000000001")!

    private static let delegate = AppDelegate()

    /// `--check-resources`: 0 when everything loads. Opens no window.
    public static func checkResources() -> Int32 {
        let missing = Resources.check()
        for name in missing { FileHandle.standardError.write(Data("missing resource: \(name)\n".utf8)) }
        return missing.isEmpty ? 0 : 1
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

    private final class AppDelegate: NSObject, NSApplicationDelegate {
        private var window: CanvasWindow?
        private var controller: CanvasController?

        func applicationDidFinishLaunching(_ notification: Notification) {
            let address = ServiceAddress.standard()
            let executable = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
                .resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "nexo-service")
            let launcher = ServiceLauncher(address: address, executable: executable)

            let window = CanvasWindow()
            let controller = CanvasController(canvasView: window.canvasView, environment: .init(
                connect: { try await launcher.connect() },
                layoutFile: LayoutFile(base: address.base, id: project),
                project: project,
                home: NSHomeDirectory(),
                clipboard: SystemClipboard()
            ))
            window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
            self.window = window
            self.controller = controller
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            Task { await controller.start() }
        }

        /// The red button is equivalent to ⌘Q.
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

        func applicationWillTerminate(_ notification: Notification) {
            controller?.shutDown()
        }
    }
}
