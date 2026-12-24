import AppKit
import NexoCanvas
import NexoProtocol

@MainActor
public enum NexoApp {
    /// The one in the home folder, which was the only project before there was a list of them.
    static let homeProject = UUID(uuidString: "6E65786F-0000-4000-8000-000000000001")!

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
        let menuBar = NSMenu()
        menuBar.addItem(submenu("Nexo", [
            NSMenuItem(title: "Ocultar Nexo", action: #selector(NSApplication.hide), keyEquivalent: "h"),
            .separator(),
            NSMenuItem(title: "Encerrar Nexo", action: #selector(NSApplication.terminate), keyEquivalent: "q"),
        ]))
        let switchProject = NSMenuItem(
            title: "Trocar de projeto…", action: #selector(CanvasWindow.switchProject), keyEquivalent: "o"
        )
        switchProject.keyEquivalentModifierMask = [.command, .shift]
        menuBar.addItem(submenu("Projeto", [
            NSMenuItem(title: "Abrir pasta…", action: #selector(CanvasWindow.openFolder), keyEquivalent: "o"),
            switchProject,
        ]))
        menuBar.addItem(submenu("Terminal", [
            NSMenuItem(title: "Fechar terminal", action: #selector(CanvasWindow.closeTerminal), keyEquivalent: "w"),
        ]))
        menuBar.addItem(submenu("Editar", [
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
        private var controller: WorkspaceController?

        func applicationDidFinishLaunching(_ notification: Notification) {
            let address = ServiceAddress.standard()
            let executable = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
                .resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "nexo-service")
            let launcher = ServiceLauncher(address: address, executable: executable)

            let window = CanvasWindow()
            let controller = WorkspaceController(canvasView: window.canvasView, environment: .init(
                connect: { try await launcher.connect() },
                base: address.base,
                home: NSHomeDirectory(),
                clipboard: SystemClipboard(),
                folderPicker: SystemFolderPicker(window: window)
            ))
            window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
            window.onOpenFolder = { [weak controller] in
                Task { await controller?.chooseFolder() }
            }
            window.onSwitchProject = { [weak controller] in controller?.togglePanel() }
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
