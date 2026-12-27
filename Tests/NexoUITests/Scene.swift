import AppKit
import IOKit.pwr_mgt
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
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
    /// As a program that asks for a password. The service looks at it with the next output.
    var hidingInput: Bool {
        get { lock.withLock { _hidesInput } }
        set { lock.withLock { _hidesInput = newValue } }
    }
    func hidesInput() -> Bool { hidingInput }
    func hasPrograms() -> Bool { inForeground != .shell }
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
    private var _exitsAtOnce = false
    /// While closed, opening a shell does not finish.
    let gate = DispatchSemaphore(value: 0)
    private var _holdsOpening = false
    private var core: ServiceCore!

    /// With a folder, the terminals come back in the next service that uses it.
    /// Each one with its own process ids.
    ///
    /// In the app a reading of the branch has 1 second. Here it shares the process with the heavy tests, and a late one would
    /// answer that there is no branch, which the preview does not ask again during a stroke.
    init(
        folder: URL? = nil, firstPID: Int = 1000, git: LocalGit = LocalGit(timeout: .seconds(30)),
        timing: ServiceCore.Timing = .init()
    ) {
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, store: folder.map { TerminalStore(folder: $0) },
            timing: timing, git: git, power: BatteryPower()
        ) {
            [unowned self] _, folder, _, queue throws(NexoError) in
            if holdsOpening { gate.wait() }
            if refusesToOpen { throw .shellFailedToOpen }
            return lock.withLock {
                let shell = FakeProcess(pid: pid_t(firstPID + _shells.count), folder: folder, queue: queue)
                _shells.append(shell)
                if _exitsAtOnce { shell.exit() }
                return shell
            }
        }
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

/// Says what it would ask macOS to do with the window, which only happens in one that is on a screen.
final class TestWindow: CanvasWindow {
    enum Action { case move, zoom, minimize, comeToFront }
    var actions: [Action] = []
    /// Stands for the folder panel, which only opens over a window that is on a screen.
    var folderPanel: NSWindow?

    override var attachedSheet: NSWindow? { folderPanel }
    override func performDrag(with event: NSEvent) { actions.append(.move) }
    override func zoom(_ sender: Any?) { actions.append(.zoom) }
    override func miniaturize(_ sender: Any?) { actions.append(.minimize) }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
    override func orderFrontRegardless() { actions.append(.comeToFront) }
}

/// A window that never appears, a service and a temporary folder.
@MainActor
final class Scene {
    let base: URL
    let home: String
    let clipboard = FakeClipboard()
    let secureInput = FakeSecureInput()
    let service: TestService
    let window: TestWindow
    let controller: CanvasController
    /// How many times the window asked the app to quit.
    private(set) var quitRequests = 0
    /// What the person picks in the folder panel, one for each time it opens.
    var chosenFolders: [String?] = []
    private var pressed: NSView?
    private let notifications = NotificationCenter()
    /// What VoiceOver was told.
    private(set) var announcements: [String] = []
    static let home = "/private/tmp"
    static let project = UUID()

    var canvas: CanvasView { window.canvasView }
    var layoutFile: LayoutFile { LayoutFile(base: base, id: Self.project) }
    var folder: URL { base.appending(path: "projects", directoryHint: .isDirectory) }
    var json: URL { folder.appending(path: "\(Self.project.uuidString.lowercased()).json") }

    /// In the app the service has 5 seconds to answer and loading waits 250 ms. Here it shares the process with the heavy
    /// tests, so only the tests about timeouts, relapses or loading pass short limits. The screen has room for any window,
    /// unless the test says otherwise.
    init(
        service: TestService = TestService(), base: URL? = nil, home: String = Scene.home, timeout: Duration = .seconds(60),
        versionSwitchTimeout: Duration = .seconds(60), relapse: Duration = .seconds(60),
        loadingDelay: Duration = .seconds(60), loadingLimit: Duration = .seconds(2), screen: CGRect = .infinite,
        connect: (@Sendable () async throws -> Channel)? = nil
    ) {
        Fonts.register()
        self.service = service
        self.home = home
        self.base = base ?? TestFolder.new()
        window = TestWindow(screenArea: screen, notifications: notifications)
        window.appearance = NSAppearance(named: .aqua)
        let person = Person()
        controller = CanvasController(canvasView: window.canvasView, environment: .init(
            connect: connect ?? { try service.connect() },
            layoutFile: LayoutFile(base: self.base, id: Self.project),
            project: Self.project, home: home, clipboard: clipboard, secureInput: secureInput,
            chooseFolder: { person.scene?.chosenFolders.removeFirst() ?? nil },
            quit: { person.scene?.quitRequests += 1 },
            timeout: timeout, versionSwitchTimeout: versionSwitchTimeout, relapse: relapse,
            loadingDelay: loadingDelay, loadingLimit: loadingLimit
        ))
        person.scene = self
        window.onCloseTerminal = { [weak controller] in controller?.closeFocused() }
        controller.environment.announce = { [weak self] in self?.announcements.append($0) }
        window.layoutIfNeeded()
    }

    /// Who answers for the scene, which does not exist yet when the controller needs it.
    private final class Person {
        weak var scene: Scene?
    }

    /// Closes this window and opens another, with the same service and the same folder.
    func reopen(screen: CGRect = .infinite, connect: (@Sendable () async throws -> Channel)? = nil) async -> Scene {
        controller.shutDown()
        let reopened = Scene(service: service, base: base, home: home, screen: screen, connect: connect)
        await reopened.controller.start()
        return reopened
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

extension DialogView {
    var cancelButton: ActionButton { buttons[0] }
    var confirmButton: ActionButton { buttons[buttons.count - 1] }
    var titles: [String] { buttons.map(\.label.text) }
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
