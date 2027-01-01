import AppKit
import IOKit.pwr_mgt
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing

/// GitHub Actions has PTYs, so there the tests are never skipped. Some local sandboxes refuse one.
let hasPTY: Bool = {
    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
    let master = posix_openpt(O_RDWR | O_NOCTTY)
    if master >= 0 { close(master) }
    return master >= 0
}()

/// A fake shell: the test decides what it prints and what is in the foreground.
final class FakeProcess: TerminalProcess, @unchecked Sendable {
    let pid: pid_t
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var onOutput: ((Data) -> Void)?
    private var onFinish: (() -> Void)?
    private var _typed = Data()
    private var _terminated = false
    private var _inForeground = Foreground.shell
    private var _agentInFront: SeenAgent?
    private var _job = Foreground.shell
    private var _folder: String
    private var _answerToTyping: String?
    private var _resizes = 0
    private var _hidesInput = false

    init(pid: pid_t, folder: String, queue: DispatchQueue) {
        self.pid = pid
        self.queue = queue
        _folder = folder
    }

    var typed: String { lock.withLock { String(decoding: _typed, as: UTF8.self) } }
    var terminated: Bool { lock.withLock { _terminated } }
    var inForeground: Foreground {
        get { lock.withLock { _inForeground } }
        set { lock.withLock { _inForeground = newValue } }
    }
    /// The same, when the service has to know which process the agent is. It looks with the next output.
    func putInFront(_ seen: SeenAgent?) {
        lock.withLock {
            _agentInFront = seen
            _inForeground = seen.map { .program(name: $0.agent.displayName, agent: $0.agent) } ?? .shell
        }
        emit("x")
    }
    /// What the shell has in the background or suspended.
    var job: Foreground {
        get { lock.withLock { _job } }
        set { lock.withLock { _job = newValue } }
    }
    var folder: String {
        get { lock.withLock { _folder } }
        set { lock.withLock { _folder = newValue } }
    }

    /// What the program prints as soon as something is typed.
    var answerToTyping: String? {
        get { lock.withLock { _answerToTyping } }
        set { lock.withLock { _answerToTyping = newValue } }
    }

    func emit(_ text: String) { queue.async { self.onOutput?(Data(text.utf8)) } }
    func exit() { queue.async { self.onFinish?() } }

    func monitor(onOutput: @escaping (Data) -> Void, onFinish: @escaping () -> Void) {
        self.onOutput = onOutput
        self.onFinish = onFinish
    }

    func send(_ bytes: Data) {
        lock.withLock { _typed += bytes }
        // The responses to queries also come through here, and they are not typing.
        if let answerToTyping, bytes.first != 0x1B { emit(answerToTyping) }
    }
    /// How many times the window asked for another size.
    var resizes: Int { lock.withLock { _resizes } }
    func resize(_ grid: Grid) { lock.withLock { _resizes += 1 } }
    func foreground() -> Foreground { inForeground }
    func look() -> (foreground: Foreground, agent: SeenAgent?) { lock.withLock { (_inForeground, _agentInFront) } }
    func currentFolder() -> String? { folder }
    /// As a program that asks for a password. The service looks at it with the next output.
    var hidingInput: Bool {
        get { lock.withLock { _hidesInput } }
        set { lock.withLock { _hidesInput = newValue } }
    }
    func hidesInput() -> Bool { hidingInput }
    func background() -> Foreground { job }
    func hasPrograms() -> Bool { inForeground != .shell || job != .shell }
    var isGone: Bool { terminated }
    func terminate() { lock.withLock { _terminated = true } }
}

/// A Mac always on battery, wherever the real one is plugged.
struct BatteryPower: PowerSystem {
    func monitorSource(on queue: DispatchQueue, onChange: @escaping @Sendable (_ isPluggedIn: Bool) -> Void) {
        queue.async { onChange(false) }
    }
    func preventIdleSleep() -> IOPMAssertionID? { nil }
    func allowIdleSleep(_ assertion: IOPMAssertionID) {}
}

/// The real service, in the same process, with fake shells.
final class TestService: @unchecked Sendable {
    private let lock = NSLock()
    private var _shells: [FakeProcess] = []
    private var _channels: [Channel] = []
    private var _refusesToOpen = false
    private var _refusedFolders: Set<String> = []
    private var _exitsAtOnce = false
    /// While closed, opening a shell does not finish.
    let gate = DispatchSemaphore(value: 0)
    private var _holdsOpening = false
    private(set) var core: ServiceCore!

    /// With a folder, the terminals come back in the next service that uses it.
    /// Each one with its own process ids.
    ///
    /// In the app a reading of the branch has 1 second. Here it shares the process with the heavy tests, and a late one would
    /// answer that there is no branch, which the preview does not ask again during a stroke. For the same reason the disk has
    /// more time to answer, and the list waits for it. `inspectFolder` and `readWorktrees` stand for it and for `git`. The
    /// worktrees of the second one are not on the disk, and every one is what it says unless `checkWorktree` knows better.
    /// `claude` is what every Claude Code is doing, each one in a conversation of its own. The conversations of whoever
    /// runs the tests are never read.
    init(
        folder: URL? = nil, firstPID: Int = 1000, git branches: LocalGit = LocalGit(timeout: .seconds(30)),
        timing: ServiceCore.Timing = .init(), inspectFolder: FolderInspecting? = nil,
        readWorktrees: WorktreeReading? = nil, checkWorktree: WorktreeChecking? = nil,
        comparer: WorktreeComparer? = nil, claude: ClaudeSession.Moment? = nil
    ) {
        var timing = timing
        timing.listLimit = .seconds(60)
        // Away from the settings of whoever runs the tests, which `git` may not even be allowed to read.
        let git = GitCommand(home: FileManager.default.temporaryDirectory.path)
        let inspector = FolderInspector(git: git, presenceTimeout: .seconds(60), gitPatience: .seconds(60))
        let reader = WorktreeReader(git: git, timeout: .seconds(30)), isOnDisk = readWorktrees == nil
        var lookInto: FolderLooking = { await inspector.look(into: $0) }
        if let inspectFolder { lookInto = { await inspectFolder($0, .git(knownCommit: nil)) } }
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, store: folder.map { TerminalStore(folder: $0) },
            timing: timing, git: branches, power: BatteryPower(),
            opener: { [unowned self] _, folder, _, queue throws(NexoError) in
                if holdsOpening { gate.wait() }
                if refusesToOpen || refusedFolders.contains(folder) { throw .shellFailedToOpen }
                return lock.withLock {
                    let shell = FakeProcess(pid: pid_t(firstPID + _shells.count), folder: folder, queue: queue)
                    _shells.append(shell)
                    if _exitsAtOnce { shell.exit() }
                    return shell
                }
            },
            inspectFolder: inspectFolder ?? { await inspector.inspect($0, $1) },
            lookInto: lookInto,
            readWorktrees: readWorktrees ?? { await reader.read($0) },
            checkWorktree: checkWorktree ?? { isOnDisk ? await reader.isStill($0, $1) : true },
            maker: WorktreeMaker(git: git),
            comparer: comparer ?? WorktreeComparer(git: git),
            findConversation: { _ in .nothing }, lookAtLeft: { _ in nil },
            lookAtClaude: { run in claude.map { ClaudeSession.Moment(id: "\($0.id)\(run.pid).", isIdle: $0.isIdle) } }
        )
    }

    /// With `/bin/zsh -f` in real PTYs, and nothing in `shells`.
    init(realShell: Void) {
        core = ServiceCore(shell: {
            var shell = UserShell(path: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"])
            shell.options = ["-f"]
            return shell
        }, power: BatteryPower())
    }

    var shells: [FakeProcess] { lock.withLock { _shells } }
    var connections: Int { lock.withLock { _channels.count } }
    var refusesToOpen: Bool {
        get { lock.withLock { _refusesToOpen } }
        set { lock.withLock { _refusesToOpen = newValue } }
    }
    /// The same, only in these.
    var refusedFolders: Set<String> {
        get { lock.withLock { _refusedFolders } }
        set { lock.withLock { _refusedFolders = newValue } }
    }
    /// The shell opens and exits before anyone can type.
    var exitsAtOnce: Bool {
        get { lock.withLock { _exitsAtOnce } }
        set { lock.withLock { _exitsAtOnce = newValue } }
    }
    var holdsOpening: Bool {
        get { lock.withLock { _holdsOpening } }
        set { lock.withLock { _holdsOpening = newValue } }
    }

    /// With `otherProcess`, the window did not recognize the service.
    static func pair(otherProcess: ProcessToken? = nil) throws -> (Channel, Channel) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        return (
            Channel(descriptor: ends[0], inputLimit: Frame.serviceToWindowLimit, otherProcess: otherProcess),
            Channel(descriptor: ends[1], inputLimit: Frame.windowToServiceLimit)
        )
    }

    @Sendable func connect() throws -> Channel {
        let (windowSide, serviceSide) = try Self.pair()
        lock.withLock { _channels.append(serviceSide) }
        Task { [core] in await core!.serve(serviceSide) }
        return windowSide
    }

    /// What the window sees when the service dies.
    func crash() { lock.withLock { _channels }.forEach { $0.close() } }
}

/// Git for the repositories of a test, which does not know the settings of whoever runs it. Waits outside the main thread,
/// which every test of the window needs.
func runGit(_ git: GitCommand, home: String, in folder: String, _ arguments: [String]) async throws -> String {
    let (code, output) = try await withCheckedThrowingContinuation { continuation in
        DispatchQueue(label: "nexo.run-git").async {
            continuation.resume(with: Result {
                let process = Process(), output = Pipe()
                process.executableURL = URL(filePath: git.executable)
                process.arguments = ["-C", folder, "-c", "user.name=Test", "-c", "user.email=test"] + arguments
                process.environment = ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                try process.run()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            })
        }
    }
    try #require(code == 0, "git \(arguments.first ?? "")")
    return output.trimmingCharacters(in: .newlines)
}

/// Stands between a window and the service, and keeps the first snapshot until it is released.
actor SnapshotHolder {
    private(set) var isHolding = false
    private var released = false

    func release() { released = true }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() { far.send(frame) }
            far.close()
        }
        Task {
            while let frame = try? await far.next() {
                if frame.kind == .snapshot { await hold() }
                near.send(frame)
            }
            near.close()
        }
        return windowSide
    }

    private func hold() async {
        isHolding = true
        while !released { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

/// Stands between a window and the service, and knows which questions about folders still have no answer. The service
/// answers each one when it can, so an answer to something asked later says nothing about them.
actor FolderAnswers {
    private(set) var asked = 0
    private var waiting: Set<Int> = []
    var areAllThere: Bool { waiting.isEmpty }

    func connect(to far: Channel) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        waiting = []
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body), case .inspectFolder = call.request {
                    asked += 1
                    waiting.insert(call.n)
                }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() {
                near.send(frame)
                if frame.kind == .control, let n = try? Message.readNumber(frame.body) { waiting.remove(n) }
            }
            near.close()
        }
        return windowSide
    }
}

/// What happened, in order. A reference, so that a task of any thread may write in it.
final class Record<Item: Sendable>: Sendable {
    private let items = Mutex<[Item]>([])
    var all: [Item] { items.withLock { $0 } }
    func add(_ item: Item) { items.withLock { $0.append(item) } }
}

final class FakeClipboard: Clipboard {
    var text: String? { didSet { changeCount += 1 } }
    private(set) var changeCount = 0
}

/// Counts what the real one would ask of macOS.
@MainActor
final class FakeSecureInput: SecureInputSystem {
    private(set) var enables = 0
    private(set) var disables = 0
    var isOn: Bool { enables > disables }

    func enable() -> Bool {
        enables += 1
        return true
    }

    func disable() -> Bool {
        disables += 1
        return true
    }
}

/// Chooses, in this order, what the test put in `answers`. `nil`, or nothing left, is giving up.
final class FakeFolderPicker: FolderPicker {
    var answers: [String?] = []
    private(set) var questions: [String] = []
    /// What happens on the disk while the person chooses.
    var whilePicking: (() throws -> Void)?
    /// The person takes this long to choose.
    var isOpen = false

    func pick(message: String, prompt: String) async -> String? {
        questions.append(message)
        do { try whilePicking?() } catch { Issue.record("the disk did not change") }
        while isOpen { try? await Task.sleep(for: .milliseconds(10)) }
        return answers.isEmpty ? nil : answers.removeFirst()
    }

    func pickMarkdown(message: String, prompt: String, folders: Bool) async -> String? {
        await pick(message: message, prompt: prompt)
    }

    func pickImage(message: String, prompt: String) async -> String? { await pick(message: message, prompt: prompt) }
}

/// Says what it would ask macOS to do with the window, which only happens in one that is on a screen.
final class TestWindow: CanvasWindow {
    enum Action { case move, zoom, minimize, comeToFront }
    var actions: [Action] = []
    /// The pixels per point of its screen, when the test does not leave it to the machine.
    var scale: CGFloat?
    /// Stands for the folder panel, which only opens over a window that is on a screen.
    var folderPanel: NSWindow?
    /// Where the pointer is, when the test does not leave it to the machine.
    var pointer: CGPoint?

    override var mouseLocationOutsideOfEventStream: NSPoint { pointer ?? super.mouseLocationOutsideOfEventStream }
    /// The window of the app that has the keyboard, when it is not this one.
    var otherWindow: NSWindow?

    override var attachedSheet: NSWindow? { folderPanel }
    override var keyboardOwner: NSWindow? { otherWindow }
    override var backingScaleFactor: CGFloat { scale ?? super.backingScaleFactor }
    override func performDrag(with event: NSEvent) { actions.append(.move) }
    override func zoom(_ sender: Any?) { actions.append(.zoom) }
    override func miniaturize(_ sender: Any?) { actions.append(.minimize) }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
    override func orderFrontRegardless() { actions.append(.comeToFront) }
}

/// The tests about terminals name them by the id the service knows.
extension CanvasView {
    func place(_ frames: [TerminalID: CGRect]) {
        place(Dictionary(uniqueKeysWithValues: frames.map { ($0.key.value, $0.value) }))
    }

    func show(enlarged id: TerminalID) { show(enlarged: id.value) }

    func show(selection: Set<TerminalID>, canUndo: Bool) {
        show(selection: Set(selection.map(\.value)), canUndo: canUndo)
    }
}

extension CanvasController {
    /// Comes back when nothing is about to be told: whatever waits, waits for something else.
    func finishTelling() async {
        while let telling { await telling.value }
    }
}

/// A window that never appears, a service and a temporary folder, with one project unless the test says otherwise.
@MainActor
final class Scene {
    let base: URL
    let home: String
    let clipboard = FakeClipboard()
    let secureInput = FakeSecureInput()
    let picker = FakeFolderPicker()
    private(set) var revealedFolders: [String] = []
    private(set) var revealedFiles: [String] = []
    let service: TestService
    /// What the canvas shows besides the terminals, which in the app is nothing.
    private let elementTypes: [ElementType]
    private let asksWhatToOpen: Bool
    private let channel: AppChannel
    let window: TestWindow
    let controller: WorkspaceController
    /// How many times the window asked the app to quit.
    private(set) var quitRequests = 0
    private var pressed: NSView?
    private let notifications = NotificationCenter()
    /// What VoiceOver was told, with its priority.
    private(set) var announced: [(text: String, priority: NSAccessibilityPriorityLevel)] = []
    var announcements: [String] { announced.map(\.text) }
    static let home = "/private/tmp"
    static let project = UUID()

    var canvas: CanvasView { window.canvasView }
    var layoutFile: LayoutFile { LayoutFile(base: base, id: Self.project) }
    var listFile: WorkspaceFile { WorkspaceFile(base: base) }
    var folder: URL { base.appending(path: "projects", directoryHint: .isDirectory) }
    var json: URL { folder.appending(path: "\(Self.project.uuidString.lowercased()).json") }

    /// In the app the service has 5 seconds to answer and loading waits 250 ms. Here it shares the process with the heavy
    /// tests, so only the tests about timeouts, relapses or loading pass short limits. The screen has room for any window,
    /// unless the test says otherwise. `projects` go to the list of a new folder, and `nil` leaves it without a list. With
    /// `base`, the files there stay as they are. `Scene.project` is always in `home`. A drawing opens the shell at once unless the
    /// test is about the question that comes before it, and `asksWhatToOpen` says so.
    init(
        service: TestService = TestService(), base: URL? = nil, home: String = Scene.home, timeout: Duration = .seconds(60),
        versionSwitchTimeout: Duration = .seconds(60), relapse: Duration = .seconds(60),
        loadingDelay: Duration = .seconds(60), loadingLimit: Duration = .seconds(2),
        openingDelay: Duration = .milliseconds(300), noticeDuration: Duration = .seconds(5), screen: CGRect = .infinite,
        projects: [Workspace]? = [Workspace(id: project, folder: home)], elementTypes: [ElementType] = [],
        asksWhatToOpen: Bool = false, updates: UpdateFlow? = nil, channel: AppChannel = .current,
        connect: (@Sendable () async throws -> Channel)? = nil
    ) {
        Fonts.register()
        DisplayOptions.override = DisplayOptions()
        self.service = service
        self.elementTypes = elementTypes
        self.asksWhatToOpen = asksWhatToOpen
        self.channel = channel
        self.home = home
        self.base = base ?? TestFolder.new()
        window = TestWindow(screenArea: screen, notifications: notifications)
        window.appearance = NSAppearance(named: .aqua)
        let person = Person()
        controller = WorkspaceController(canvasView: window.canvasView, environment: .init(
            connect: connect ?? { try service.connect() },
            base: self.base, home: home, clipboard: clipboard, secureInput: secureInput, folderPicker: picker,
            elementTypes: elementTypes, asksWhatToOpen: asksWhatToOpen, shellName: { "zsh" }, revealFolder: { person.scene?.revealedFolders.append($0) },
            revealFile: { person.scene?.revealedFiles.append($0) },
            quit: { person.scene?.quitRequests += 1 },
            timeout: timeout, openingDelay: openingDelay, noticeDuration: noticeDuration,
            versionSwitchTimeout: versionSwitchTimeout, relapse: relapse, loadingDelay: loadingDelay,
            loadingLimit: loadingLimit, channel: channel
        ), updates: updates)
        person.scene = self
        if base == nil || !FileManager.default.fileExists(atPath: self.base.path) {
            let inPlace = projects?.map { $0.id == Self.project ? Workspace(id: Self.project, folder: home) : $0 }
            if let inPlace { try! listFile.write(WorkspaceList(inPlace)) }
        }
        window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
        window.onOpenFolder = { [weak controller] in Task { await controller?.chooseFolder() } }
        window.onNewWorkspace = { [weak controller] in controller?.newWorkspace() }
        window.onSwitchProject = { [weak controller] in controller?.togglePanel() }
        if let chats = controller.chats { window.onNewChat = { [weak chats] in chats?.newChat() } }
        window.opener = controller.opener
        controller.environment.announce = { [weak self] in self?.announced.append(($0, .medium)) }
        controller.environment.announceError = { [weak self] in self?.announced.append(($0, .high)) }
        controller.environment.silenceLimit = .seconds(60)
        window.layoutIfNeeded()
    }

    /// Who answers for the scene, which does not exist yet when the controller needs it.
    private final class Person {
        weak var scene: Scene?
    }

    /// Closes this window and opens another, with the same service and the same folder.
    func reopen(screen: CGRect = .infinite, connect: (@Sendable () async throws -> Channel)? = nil) async -> Scene {
        controller.shutDown()
        let reopened = Scene(
            service: service, base: base, home: home, screen: screen, elementTypes: elementTypes, asksWhatToOpen: asksWhatToOpen,
            channel: channel, connect: connect
        )
        await reopened.controller.start()
        return reopened
    }

    /// Comes back when the window has dealt with everything it had asked about folders.
    func wait(for answers: FolderAnswers) async throws {
        // What was asked goes out in order, and what arrives is read in order: this comes after what is on its way.
        _ = try await controller.connection.client?.request(.clock, as: Int.self)
        try #require(await waitUntil { await answers.areAllThere })
        _ = try await controller.connection.client?.request(.clock, as: Int.self)
        // Whoever waited for an answer already has it, and goes on in a turn of its own.
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The same, with this layout in the file.
    func reopen(with document: CanvasDocument, screen: CGRect = .infinite) async throws -> Scene {
        controller.shutDown()
        try layoutFile.write(document)
        return await reopen(screen: screen)
    }

    /// Another app comes to the front. Only this window hears of it: the other tests may be in the middle of a gesture.
    func leaveFront() { notifications.post(name: NSApplication.didResignActiveNotification, object: nil) }
    func comeToFront() { notifications.post(name: NSApplication.didBecomeActiveNotification, object: nil) }

    // MARK: Gestures, in canvas points

    /// AppKit does not dispatch clicks in a window that never appeared. What the window does not keep goes straight to the
    /// view under the pointer, and stays with it until released, as in a visible window.
    func mouse(
        _ kind: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1, _ modifiers: NSEvent.ModifierFlags = []
    ) {
        let event = NSEvent.mouseEvent(
            with: kind, location: canvas.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
        )!
        window.layoutIfNeeded()
        if window.keeps(event) { return }
        switch kind {
        case .leftMouseDown:
            pressed = canvas.hitTest(canvas.convert(CGPoint(x: x, y: y), to: canvas.superview))
            // AppKit does not come back from a press in a text before the release, which here only comes after it.
            // Nor may the release wait in the queue: a loop of AppKit also stops the one of the tests.
            if let text = pressed, text is NSTextView || (text as? NSTextField)?.isEditable == true {
                window.makeFirstResponder(text)
                pressed = nil
            }
            pressed?.mouseDown(with: event)
        case .leftMouseDragged: pressed?.mouseDragged(with: event)
        default:
            pressed?.mouseUp(with: event)
            pressed = nil
        }
    }

    /// What macOS tells about the pointer. A tracking area gets it also when something else covers it.
    func pointer(_ kind: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
        let location = canvas.convert(point, to: nil)
        guard kind == .mouseMoved else {
            return NSEvent.enterExitEvent(
                with: kind, location: location, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, trackingNumber: 0, userData: nil
            )!
        }
        return NSEvent.mouseEvent(
            with: kind, location: location, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0
        )!
    }

    /// Each step of `scroll` and each `pinch` is a gesture of its own.
    private var time: TimeInterval = 0

    func scroll(_ x: CGFloat, _ y: CGFloat, at point: CGPoint = Scene.empty) {
        time += 1
        canvas.navigate(PointerGesture(kind: .scroll(CGSize(width: x, height: y)), point: point, time: time))
    }

    func pinch(to scale: CGFloat, at point: CGPoint) {
        time += 1
        canvas.navigate(PointerGesture(kind: .magnify(scale / canvas.camera.scale), point: point, time: time))
    }

    /// One event of two fingers on the trackpad.
    func fingers(_ x: CGFloat, _ y: CGFloat, at point: CGPoint, _ phase: NSEvent.Phase = .changed, inertia: NSEvent.Phase = []) {
        time += 1
        canvas.navigate(PointerGesture(
            kind: .scroll(CGSize(width: x, height: y)), point: point, phase: phase, momentum: inertia, time: time
        ))
    }

    /// Where this terminal is on the screen, in canvas points.
    func shownFrame(_ frameView: TerminalFrameView) -> CGRect { canvas.convert(frameView.bounds, from: frameView) }

    func center(_ view: NSView) -> CGPoint {
        window.layoutIfNeeded()
        return canvas.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
    }

    func click(_ view: NSView) { click(at: center(view)) }

    /// The three dots of the worktree in this folder, in the panel that is open.
    func menuButton(of path: String) async throws -> WorktreeMenuButton {
        func find(in view: NSView) -> WorktreeMenuButton? {
            if let button = view as? WorktreeMenuButton { return button.worktree.path == path ? button : nil }
            for subview in view.subviews {
                if let button = find(in: subview) { return button }
            }
            return nil
        }
        let panel = try #require(canvas.worktreePanel)
        try #require(await waitUntil {
            self.window.layoutIfNeeded()
            return find(in: panel) != nil
        })
        return try #require(find(in: panel))
    }

    /// Runs this in place of the loop of AppKit that shows a menu, which would hold the test.
    func whenMenuOpens(_ action: @escaping (NSMenu) -> Void) {
        canvas.worktreePanel?.showMenu = { menu, _, _ in action(menu) }
    }

    /// What the three dots of this worktree show.
    func openMenu(of path: String) async throws -> NSMenu {
        let button = try await menuButton(of: path)
        var opened: NSMenu?
        whenMenuOpens { opened = $0 }
        try #require(button.accessibilityPerformPress())
        return try #require(opened)
    }

    func removalQuestion(of branch: String) async throws -> RemovalQuestionView {
        try #require(await waitUntil { (self.canvas.modal as? RemovalQuestionView)?.branch.text == branch })
        window.layoutIfNeeded()
        return try #require(canvas.modal as? RemovalQuestionView)
    }

    func click(at point: CGPoint, clicks: Int = 1) {
        mouse(.leftMouseDown, point.x, point.y, clicks: clicks)
        mouse(.leftMouseUp, point.x, point.y, clicks: clicks)
    }

    func doubleClick(_ point: CGPoint) {
        for clicks in 1...2 { click(at: point, clicks: clicks) }
    }

    /// A whole line, with Return.
    func type(_ line: String) {
        key(line)
        key("\r", code: 36)
    }

    /// Numbers, one per line, with the cursor after the last one.
    func print(_ numbers: ClosedRange<Int>, in shell: FakeProcess, _ frameView: TerminalFrameView) async throws {
        shell.emit("\u{1B}[2K\r" + numbers.map(String.init).joined(separator: "\r\n"))
        try #require(await waitUntil { frameView.lastLine == numbers.upperBound })
    }

    func key(
        _ text: String, without: String? = nil, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 0, isRepeat: Bool = false
    ) {
        window.sendEvent(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: without ?? text, isARepeat: isRepeat, keyCode: code
        )!)
    }

    func esc() { key("\u{1B}", code: 53) }

    /// The button that creates.
    static let icon = CGPoint(x: 48, y: 108)
    /// Of the desk, below where the terminals of the tests are.
    nonisolated static let empty = CGPoint(x: 110, y: 750)

    /// Turns the tool on, in the menu of the button that creates, or off, with the button alone.
    func pickTool(_ element: CanvasElement = .terminal) { pick(.element(element)) }

    func pick(_ choice: CreateMenuView.Choice) {
        click(at: Self.icon)
        if let item = canvas.createMenu?.item(choice) { click(item) }
    }

    /// On the rail, or in the menu of a window without it.
    func pressMap() {
        if canvas.isNarrow { pick(.map) } else { click(canvas.toolbar.mapButton) }
    }

    func pressSearch() {
        if canvas.isNarrow { pick(.search) } else { click(canvas.searchButton) }
    }

    /// The card of the map, which has the zoom.
    func openMap() {
        if canvas.mapPanel == nil { pressMap() }
    }

    /// Draws from the top left corner to the opposite one.
    func drawArea(_ area: CGRect = CGRect(x: 290, y: 283, width: 540, height: 342), pickingTool: Bool = true) {
        if pickingTool { pickTool() }
        mouse(.leftMouseDown, area.minX, area.minY)
        mouse(.leftMouseDragged, area.maxX, area.maxY)
        mouse(.leftMouseUp, area.maxX, area.maxY)
    }

    /// Of a terminal that `open` made, and of any one that takes the whole window of the tests.
    nonisolated static let grid = Grid(columns: 62, rows: 13), enlargedGrid = Grid(columns: 127, rows: 30)

    /// Opens a terminal with its top left corner here.
    @discardableResult
    func open(at x: CGFloat = 290, _ y: CGFloat = 283, pickingTool: Bool = true) async throws -> TerminalFrameView {
        let before = canvas.frameViews.count
        drawArea(CGRect(x: x, y: y, width: 540, height: 342), pickingTool: pickingTool)
        try #require(await waitUntil { self.canvas.frameViews.count == before + 1 })
        let frameView = try #require(canvas.frameViews.last)
        // Only after attaching does what the shell prints arrive as output.
        service.shells.last?.emit("%")
        try #require(await waitUntil { frameView.text.hasPrefix("%") })
        return frameView
    }

    /// What is on the screen.
    func screenshot(_ view: NSView? = nil, pixelsPerPoint: Int = 1) throws -> NSBitmapImageRep {
        let view = view ?? canvas
        window.layoutIfNeeded()
        canvas.frameViews.forEach { $0.surface.screen.publishFrame() }
        let screenshot = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * pixelsPerPoint,
            pixelsHigh: Int(view.bounds.height) * pixelsPerPoint,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        screenshot.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: screenshot)
        return screenshot
    }
}

extension NSBitmapImageRep {
    func color(_ x: Int, _ y: Int) -> ColorValue {
        var values = [Int](repeating: 0, count: 4)
        getPixel(&values, atX: x, y: y)
        return ColorValue(r: UInt8(values[0]), g: UInt8(values[1]), b: UInt8(values[2]))
    }

    /// The red of a pixel with this color behind it. A screenshot leaves the empty cells of a terminal
    /// transparent, or with what is under the frame, and that depends on how AppKit draws the shadow.
    func red(_ x: Int, _ y: Int, over background: ColorValue) -> Int {
        var values = [Int](repeating: 0, count: 4)
        getPixel(&values, atX: x, y: y)
        // The colors are already multiplied by the alpha.
        return values[0] + Int(background.r) * (255 - values[3]) / 255
    }

    func has(_ color: ColorValue, in area: CGRect) -> Bool {
        (Int(area.minY)..<Int(area.maxY)).contains { y in
            (Int(area.minX)..<Int(area.maxX)).contains { x in self.color(x, y).isClose(color) }
        }
    }
}

extension ColorValue {
    /// Converting between color spaces may be off by one step.
    func isClose(_ other: ColorValue) -> Bool {
        func isClose(_ a: UInt8, _ b: UInt8) -> Bool { abs(Int(a) - Int(b)) <= 1 }
        return isClose(r, other.r) && isClose(g, other.g) && isClose(b, other.b)
    }

    /// Core Graphics rounds a gradient in its own way, and the middle of a pixel is not where the color was asked for.
    func isNear(_ other: ColorValue, _ slack: Int = 4) -> Bool {
        [\ColorValue.r, \.g, \.b].allSatisfy { abs(Int(self[keyPath: $0]) - Int(other[keyPath: $0])) <= slack }
    }
}

extension Surface {
    /// All the colors of the background, over an opaque one.
    func colors(over background: ColorValue) -> [ColorValue] {
        let all: [AlphaColor] = switch fill {
        case .solid(let color): [color]
        case .linear(let gradient): Self.steps(gradient.stops)
        case .radial(_, let stops): Self.steps(stops)
        }
        return all.map { color in
            let painted = color.over(background)
            return overlay?.over(painted) ?? painted
        }
    }

    /// The background at a point of a piece without a round gradient, with the light at its start and away from its edges.
    func color(at point: CGPoint, in rect: CGRect) -> ColorValue? {
        var color: ColorValue
        switch fill {
        case .solid(let plain): color = plain.color
        case .linear(let gradient): color = gradient.color(at: point, in: rect).color
        case .radial: return nil
        }
        if let spot {
            let x = (point.x - rect.minX - spot.x) / spot.radius.width, y = (point.y - rect.midY) / spot.radius.height
            color = AlphaColor(color: spot.color.color, alpha: spot.color.alpha * max(0, 1 - hypot(x, y))).over(color)
        }
        return overlay?.over(color) ?? color
    }

    private static func steps(_ stops: [SurfaceGradient.Stop]) -> [AlphaColor] {
        zip(stops, stops.dropFirst()).flatMap { a, b in
            (0...64).map { a.color.mixed(with: b.color, CGFloat($0) / 64) }
        }
    }

    /// Whether the background has this color somewhere.
    func paints(_ color: ColorValue, over background: ColorValue = ColorValue(0xFFFFFF)) -> Bool {
        colors(over: background).contains { $0.isNear(color) }
    }

    /// Whether the background, tinted by `glow` at `distance` points outside its piece, has this color somewhere.
    func paints(
        _ color: ColorValue, with glow: Surface.Shade?, at distance: CGFloat, over background: ColorValue = ColorValue(0xFFFFFF)
    ) -> Bool {
        guard let glow else { return paints(color, over: background) }
        let tint = AlphaColor(color: glow.color.color, alpha: glow.color.alpha * shadeShare(at: distance, blur: glow.blur))
        return colors(over: background).contains { tint.over($0).isNear(color) }
    }
}

extension DialogView {
    var cancelButton: ActionButton { buttons[0] }
    var confirmButton: ActionButton { buttons[buttons.count - 1] }
    var titles: [String] { buttons.map(\.label.text) }
    /// What it says between the title and the buttons.
    var lines: [TextLabel] { [text, secondary, note].compactMap(\.self).filter { !$0.text.isEmpty } }
    /// Program rows displayed in the scrollable list, as `(name, folder)`.
    var programItems: [ProgramList.Item] { programList?.items ?? [] }
}

extension TerminalFrameView {
    var text: String { surface.screen.accessibilityValue() as? String ?? "" }
    var columns: Int { surface.screen.terminalDimensions.cols }
    var rows: Int { surface.screen.terminalDimensions.rows }
    /// The lines in view that are only a number.
    private var numbers: [Int] { text.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
    var firstLine: Int? { numbers.first }
    var lastLine: Int? { numbers.last }
}

extension TerminalScreenView {
    /// Behind the empty cells. SwiftTerm leaves it to the layer, which AppKit does not put in an image.
    var layerBackground: ColorValue? {
        guard let parts = layer?.backgroundColor?.components, parts.count == 4, parts[3] == 1 else { return nil }
        return ColorValue(r: UInt8((parts[0] * 255).rounded()), g: UInt8((parts[1] * 255).rounded()), b: UInt8((parts[2] * 255).rounded()))
    }

    /// SwiftTerm draws the last published frame, and publishes on its own only while the window is on a screen. Without
    /// this the image comes out blank.
    func publishFrame() {
        suspendsRenderingWhenNotVisible = false
        viewDidUnhide()
    }
}

/// Waits for a condition, with a timeout. Returns whether it happened. The default only ends a test that is stuck: on a
/// machine with few cores, the heavy tests can hold every thread for more than 10 seconds.
/// The time the Mac spends asleep does not count: nothing runs then, and everything waiting would fail at once.
@MainActor
func waitUntil(_ timeout: Duration = .seconds(60), _ condition: () async -> Bool) async -> Bool {
    let deadline = SuspendingClock.now + timeout
    while SuspendingClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// How long this keeps the processor. The clock would also count the time the other tests of the process take.
func processorTime(_ work: () -> Void) -> Duration {
    func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
    let start = now()
    work()
    return .nanoseconds(Int64(now() - start))
}
