import AppKit
import IOKit.pwr_mgt
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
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
    private var _folder: String
    private var _answerToTyping: String?
    private var _resizes = 0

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
    func currentFolder() -> String? { folder }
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
    /// While closed, opening a shell does not finish.
    let gate = DispatchSemaphore(value: 0)
    private var _holdsOpening = false
    private var core: ServiceCore!

    /// `inspectFolder` stands for the disk and Git. Without it, they are the ones of this Mac, and the disk has more time to
    /// answer than in the app: see `Scene`.
    init(inspectFolder: FolderInspecting? = nil) {
        let inspector = FolderInspector(git: LocalGit(), presenceTimeout: .seconds(60))
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, power: BatteryPower(),
            opener: { [unowned self] _, folder, _, queue throws(NexoError) in
                if holdsOpening { gate.wait() }
                if refusesToOpen { throw .shellFailedToOpen }
                return lock.withLock {
                    let shell = FakeProcess(pid: pid_t(1000 + _shells.count), folder: folder, queue: queue)
                    _shells.append(shell)
                    return shell
                }
            },
            inspectFolder: inspectFolder ?? { await inspector.inspect($0, $1) }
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
    var holdsOpening: Bool {
        get { lock.withLock { _holdsOpening } }
        set { lock.withLock { _holdsOpening = newValue } }
    }

    static func pair() throws -> (Channel, Channel) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        return (
            Channel(descriptor: ends[0], inputLimit: Frame.serviceToWindowLimit),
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
func runGit(_ git: LocalGit, home: String, in folder: String, _ arguments: [String]) async throws -> String {
    let (code, output) = try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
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

final class FakeClipboard: Clipboard {
    var text: String?
}

/// Chooses, in this order, what the test put in `answers`. `nil`, or nothing left, is giving up.
final class FakeFolderPicker: FolderPicker {
    var answers: [String?] = []
    private(set) var questions: [String] = []

    func pick(message: String, prompt: String) async -> String? {
        questions.append(message)
        return answers.isEmpty ? nil : answers.removeFirst()
    }
}

/// Says what it would ask macOS to do with the window, which only happens in one that is on a screen.
final class TestWindow: CanvasWindow {
    enum Action { case move, zoom, minimize }
    var actions: [Action] = []
    /// The pixels per point of its screen, when the test does not leave it to the machine.
    var scale: CGFloat?
    /// Stands for the folder picker of the Mac, which hangs from the window.
    var pickerSheet: NSWindow?

    override var attachedSheet: NSWindow? { pickerSheet ?? super.attachedSheet }
    override var backingScaleFactor: CGFloat { scale ?? super.backingScaleFactor }
    override func performDrag(with event: NSEvent) { actions.append(.move) }
    override func zoom(_ sender: Any?) { actions.append(.zoom) }
    override func miniaturize(_ sender: Any?) { actions.append(.minimize) }
}

/// A window that never appears, a service and a temporary folder, with one project unless the test says otherwise.
@MainActor
final class Scene {
    let base: URL
    let clipboard = FakeClipboard()
    let picker = FakeFolderPicker()
    private(set) var revealedFolders: [String] = []
    let service: TestService
    let window: TestWindow
    let controller: WorkspaceController
    private var pressed: NSView?
    static let home = "/private/tmp"
    static let project = UUID()

    var canvas: CanvasView { window.canvasView }
    var layoutFile: LayoutFile { LayoutFile(base: base, id: Self.project) }
    var listFile: WorkspaceFile { WorkspaceFile(base: base) }
    var folder: URL { base.appending(path: "projects", directoryHint: .isDirectory) }
    var json: URL { folder.appending(path: "\(Self.project.uuidString.lowercased()).json") }

    /// In the app the service has 5 seconds to answer. Here it shares the process with the heavy tests, and only the tests
    /// about a silent service need a short limit. The screen has room for any window, unless the test says otherwise.
    /// `projects` go to the list of a new folder. With `base`, the files there stay as they are.
    init(
        service: TestService = TestService(), base: URL? = nil, timeout: Duration = .seconds(60),
        openingDelay: Duration = .milliseconds(300), noticeDuration: Duration = .seconds(5),
        screen: CGRect = .infinite, projects: [Workspace]? = [Workspace(id: project, folder: home)],
        connect: (@Sendable () async throws -> Channel)? = nil
    ) {
        Fonts.register()
        self.service = service
        self.base = base ?? FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID())", directoryHint: .isDirectory)
        window = TestWindow(screenArea: screen)
        window.appearance = NSAppearance(named: .aqua)
        var reveal: ((String) -> Void)?
        controller = WorkspaceController(canvasView: window.canvasView, environment: .init(
            connect: connect ?? { try service.connect() },
            base: self.base, home: Self.home, clipboard: clipboard, folderPicker: picker,
            revealFolder: { reveal?($0) },
            timeout: timeout, openingDelay: openingDelay, noticeDuration: noticeDuration
        ))
        reveal = { [weak self] folder in self?.revealedFolders.append(folder) }
        if base == nil, let projects { try! listFile.write(WorkspaceList(projects)) }
        window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
        window.onOpenFolder = { [weak controller] in Task { await controller?.chooseFolder() } }
        window.onSwitchProject = { [weak controller] in controller?.togglePanel() }
        window.layoutIfNeeded()
    }

    /// Closes this window and opens another, with the same service and the same folder.
    func reopen(screen: CGRect = .infinite, connect: (@Sendable () async throws -> Channel)? = nil) async -> Scene {
        controller.shutDown()
        let reopened = Scene(service: service, base: base, screen: screen, connect: connect)
        await reopened.controller.start()
        return reopened
    }

    /// The same, with this layout in the file.
    func reopen(with document: CanvasDocument, screen: CGRect = .infinite) async throws -> Scene {
        controller.shutDown()
        try layoutFile.write(document)
        return await reopen(screen: screen)
    }

    // MARK: Gestures, in canvas points

    /// AppKit does not dispatch clicks in a window that never appeared. What the window does not keep goes straight to the
    /// view under the pointer, and stays with it until released, as in a visible window.
    func mouse(_ kind: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) {
        let event = NSEvent.mouseEvent(
            with: kind, location: canvas.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
        )!
        window.layoutIfNeeded()
        if window.keeps(event) { return }
        switch kind {
        case .leftMouseDown:
            pressed = canvas.hitTest(canvas.convert(CGPoint(x: x, y: y), to: canvas.superview))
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

    func scroll(_ x: CGFloat, _ y: CGFloat, at point: CGPoint = CGPoint(x: 50, y: 700)) {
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

    static let icon = CGPoint(x: 560, y: 31)

    /// Clicks the icon, which turns the tool on or off.
    func pickTool() {
        mouse(.leftMouseDown, Self.icon.x, Self.icon.y)
        mouse(.leftMouseUp, Self.icon.x, Self.icon.y)
    }

    /// Draws from the top left corner to the opposite one.
    func drawArea(_ area: CGRect = CGRect(x: 290, y: 283, width: 540, height: 342), pickingTool: Bool = true) {
        if pickingTool { pickTool() }
        mouse(.leftMouseDown, area.minX, area.minY)
        mouse(.leftMouseDragged, area.maxX, area.maxY)
        mouse(.leftMouseUp, area.maxX, area.maxY)
    }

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

/// How long `work` keeps the processor. On a busy machine the clock on the wall also counts the wait for it, which says
/// nothing about the work.
func processorTime(_ work: () -> Void) -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    work()
    return .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
}

/// Waits for a condition, with a timeout. Returns whether it happened. The default only ends a test that is stuck: on a
/// machine with few cores, the heavy tests can hold every thread for more than 10 seconds.
@MainActor
func waitUntil(_ timeout: Duration = .seconds(60), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
