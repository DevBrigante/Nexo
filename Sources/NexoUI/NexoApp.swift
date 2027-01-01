import AppKit
import NexoCanvas
import NexoFeedback
import NexoProtocol
import NexoStorage
import NexoUpdate

@MainActor
public enum NexoApp {
    private static let delegate = AppDelegate()
    private static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? DataStore.initialAppVersion

    /// For the first line of the program. `PeerCheck` tells why. False when the system refuses.
    public static func dropInheritedSockets() -> Bool { PeerCheck.dropStandardSockets() }

    /// `--check-resources`: 0 when everything loads. Opens no window.
    public static func checkResources() -> Int32 {
        let missing = Resources.check()
        for name in missing { FileHandle.standardError.write(Data("missing resource: \(name)\n".utf8)) }
        return missing.isEmpty ? 0 : 1
    }

    /// `--check-channel <channel>`: 0 when this is the app of that channel. Opens no window.
    public static func checkChannel(_ name: String?) -> Int32 {
        AppChannel.current.rawValue == name ? 0 : 1
    }

    /// `--check-service`: prints `ok` when this window and its service confirm each other, with the service of `NEXO_HOME`.
    /// `EX_USAGE` is without that folder, `EX_UNAVAILABLE` when its data do not open, and `EX_TEMPFAIL` a Mac that refuses the
    /// socket, where nothing was proved. Opens no window.
    public static func checkService() -> Never {
        guard let address = ServiceAddress.given() else { exit(EX_USAGE) }
        guard let access = try? DataStore(base: address.base, appVersion: appVersion).openWindow() else { exit(EX_UNAVAILABLE) }
        guard !address.refusesSocket else { exit(EX_TEMPFAIL) }
        let launcher = ServiceLauncher(address: address, executable: serviceExecutable)
        Task.detached {
            try? await Task.sleep(for: .seconds(8))
            fail()
        }
        Task.detached {
            defer { withExtendedLifetime(access) {} }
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

    /// The MCP helper packaged beside `Nexo` and `nexo-service`.
    static var mcpHelperExecutable: URL {
        (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "nexo-mcp")
    }

    public static func run() {
        // Holding a key repeats the letter instead of opening the accent list, as in every terminal.
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        Fonts.register()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        delegate.updates = makeUpdates()
        app.mainMenu = menu(updates: delegate.updates, connectsTerminals: true, hasNotes: true)
        app.delegate = delegate
        app.run()
    }

    static func makeUpdates(
        channel: AppChannel = .current,
        bundle: Bundle = .main,
        defaults: UserDefaults = .standard
    ) -> UpdateFlow? {
        guard channel == .production,
              let configuration = UpdateConfiguration.from(info: bundle.infoDictionary)
        else { return nil }
        let current = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? DataStore.initialAppVersion
        guard let engine = SparkleUpdateEngine(
            bundleURL: bundle.bundleURL,
            configuration: configuration,
            currentVersion: current
        ) else { return nil }
        return UpdateFlow(
            engine: engine,
            current: current,
            folder: installFolderName(for: bundle.bundleURL),
            history: UpdateHistory(defaults: defaults)
        )
    }

    static func installFolderName(for bundleURL: URL) -> String {
        let parent = bundleURL.deletingLastPathComponent().standardizedFileURL
        if parent.path == "/Applications" { return "Aplicativos" }
        let display = FileManager.default.displayName(atPath: parent.path)
        return display.isEmpty ? "Aplicativos" : display
    }

    static func updates(for channel: AppChannel, _ updates: UpdateFlow?) -> UpdateFlow? {
        channel == .production ? updates : nil
    }

    /// `connectsTerminals` is for when there is something to carry what they ask each other, and `hasNotes` for when the canvas
    /// has them.
    static func menu(
        channel: AppChannel = .current, updates: UpdateFlow? = nil, connectsTerminals: Bool = false, hasNotes: Bool = false
    ) -> NSMenu {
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
        let about = NSMenuItem(title: "Sobre o \(channel.name)", action: #selector(AppDelegate.showAbout), keyEquivalent: "")
        about.target = delegate
        let menuBar = NSMenu()
        let updateItems = Self.updates(for: channel, updates).map { UpdateMenu($0).items } ?? []
        menuBar.addItem(submenu(channel.name, [
            about,
            .separator(),
        ] + updateItems + [
            NSMenuItem(
                title: "Conexão entre agentes…",
                action: #selector(CanvasWindow.toggleAgentConnectionPanel),
                keyEquivalent: ""
            ),
            NSMenuItem(title: "Enviar feedback…", action: #selector(CanvasWindow.sendFeedback), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "Ocultar \(channel.name)", action: #selector(NSApplication.hide), keyEquivalent: "h"),
            .separator(),
            NSMenuItem(title: "Encerrar \(channel.name)", action: #selector(NSApplication.terminate), keyEquivalent: "q"),
        ]))
        let switchProject = NSMenuItem(
            title: "Trocar de projeto…", action: #selector(CanvasWindow.switchProject), keyEquivalent: "o"
        )
        switchProject.keyEquivalentModifierMask = [.command, .shift]
        let project = submenu("Projeto", [
            NSMenuItem(title: "Novo projeto…", action: #selector(CanvasWindow.newWorkspace), keyEquivalent: ""),
            NSMenuItem(title: "Abrir pasta…", action: #selector(CanvasWindow.openFolder), keyEquivalent: "o"),
            switchProject,
            NSMenuItem(title: "Worktrees…", action: #selector(CanvasWindow.toggleWorktreePanel), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "Ação do aviso", action: #selector(CanvasWindow.performNoticeAction), keyEquivalent: ""),
        ])
        if connectsTerminals { project.submenu?.delegate = ConversationsMenu.shared }
        menuBar.addItem(project)
        if channel.showsChat {
            menuBar.addItem(submenu("Chat", [
                NSMenuItem(title: "Novo chat", action: #selector(CanvasWindow.newChat), keyEquivalent: "t"),
            ]))
        }
        let connect = NSMenuItem(
            title: "Conectar a outro terminal…", action: #selector(CanvasWindow.connectTerminal), keyEquivalent: ""
        )
        menuBar.addItem(submenu("Terminal", [
            NSMenuItem(title: "Fechar terminal", action: #selector(CanvasWindow.closeTerminal), keyEquivalent: "w"),
            NSMenuItem(title: "Ampliar terminal", action: #selector(CanvasWindow.toggleEnlargedTerminal), keyEquivalent: ""),
            NSMenuItem(title: "Ir para o canvas", action: #selector(CanvasWindow.returnFocusToCanvas), keyEquivalent: ""),
        ] + (connectsTerminals ? [connect] : []) + [
            .separator(),
        ] + neighbors + [
            .separator(),
            NSMenuItem(title: "Perguntar o que abrir", action: #selector(CanvasWindow.askWhatToOpen), keyEquivalent: ""),
        ]))
        if hasNotes {
            menuBar.addItem(submenu("Nota", [
                NSMenuItem(title: "Opções da nota…", action: #selector(CanvasWindow.showNoteOptions), keyEquivalent: ""),
                NSMenuItem(
                    title: "Marcar ou desmarcar tarefa", action: #selector(CanvasWindow.toggleNoteTask), keyEquivalent: "\r"
                ),
                .separator(),
                NSMenuItem(title: "Abrir Markdown…", action: #selector(CanvasWindow.openMarkdown), keyEquivalent: ""),
            ]))
        }
        let group = NSMenuItem(title: "Agrupar…", action: #selector(CanvasWindow.groupTerminals), keyEquivalent: "")
        menuBar.addItem(submenu("Editar", [
            NSMenuItem(title: "Desfazer", action: #selector(CanvasWindow.undoLayout), keyEquivalent: "z"),
            redo,
            .separator(),
        ] + (connectsTerminals ? [group, .separator()] : []) + [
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

    /// macOS takes the version and the build from the `Info.plist`. Outside a bundle it would call every channel Nexo.
    static func aboutOptions(channel: AppChannel = .current) -> [NSApplication.AboutPanelOptionKey: Any] {
        [.applicationName: channel.name]
    }

    @MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
        private var window: CanvasWindow?
        var controller: WorkspaceController?
        var updates: UpdateFlow?
        /// What to do once it may leave. The app asks again, and this time goes.
        var terminate: @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
        private var mayLeave = false
        /// Who has the keyboard in the app.
        var keyboardOwner: @MainActor () -> NSWindow? = { NSApplication.shared.keyWindow }
        private var panelInFront: NSWindow? { CanvasWindow.panel(withKeyboard: keyboardOwner()) }

        func applicationDidFinishLaunching(_ notification: Notification) {
            let address = ServiceAddress.standard()
            let launcher = ServiceLauncher(address: address, executable: serviceExecutable)

            let window = CanvasWindow()
            let controller = WorkspaceController(canvasView: window.canvasView, environment: .init(
                connect: { try await launcher.connect() },
                base: address.base,
                home: NSHomeDirectory(),
                clipboard: SystemClipboard(),
                secureInput: MacSecureInput(),
                folderPicker: SystemFolderPicker(window: window),
                appVersion: appVersion,
                connectIfRunning: { try await launcher.connectIfRunning() },
                wires: { ConnectedWires($0) },
                groups: { ConnectedGroups($0) },
                elementTypes: [NoteFrameView.type, MarkdownFrameView.type],
                openLink: { NSWorkspace.shared.open($0) },
                macNotifications: SystemNotifications.current(),
                quit: { NSApplication.shared.terminate(nil) },
                activate: { NSApplication.shared.activate() },
                channel: .current,
                mcpHelperExecutable: mcpHelperExecutable,
                feedbackSender: FeedbackTransport(endpoint: FeedbackEndpoint(info: Bundle.main.infoDictionary)),
                pictureOnClipboard: { IncomingPrint(.general, isTyping: $0) }
            ), updates: NexoApp.updates(for: .current, updates))
            window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
            window.onOpenFolder = { [weak controller] in
                Task { await controller?.chooseFolder() }
            }
            window.onNewWorkspace = { [weak controller] in controller?.newWorkspace() }
            window.onSwitchProject = { [weak controller] in controller?.togglePanel() }
            window.onOpenMarkdown = { [weak controller] in controller?.files.askFile() }
            if let chats = controller.chats { window.onNewChat = { [weak chats] in chats?.newChat() } }
            window.opener = controller.opener
            // The red button is equivalent to ⌘Q.
            window.onClose = { NSApplication.shared.terminate(nil) }
            self.window = window
            self.controller = controller
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
            Task.immediate { await controller.start() }
        }

        @objc func showAbout(_ sender: Any?) {
            NSApplication.shared.orderFrontStandardAboutPanel(options: NexoApp.aboutOptions())
        }

        /// ⌘W gets here only without the window of the canvas to take it, as when that is minimized.
        @objc func closeTerminal(_ sender: Any?) { panelInFront?.close() }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            menuItem.action != #selector(closeTerminal) || panelInFront != nil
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
            if systemExit {
                controller.updates?.leave()
            } else if controller.updates?.isEnding == true {
                return .terminateCancel
            }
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
}
