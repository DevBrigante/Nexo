import AppKit
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let useMouse = "\u{1B}[?1000h\u{1B}[?1006h", useFullScreen = "\u{1B}[?1049h", leaveFullScreen = "\u{1B}[?1049l"

/// What scrolls during a gesture, and the bytes that reach the program.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ScrollTests {
    /// Two terminals with 200 lines each, at the end of the text. The first has the keyboard.
    private func twoTerminals() async throws -> (Scene, TerminalFrameView, TerminalFrameView) {
        let scene = Scene()
        await scene.controller.start()
        let a = try await scene.open(at: 20, 100), b = try await scene.open(at: 570, 100)
        for (shell, frameView) in zip(scene.service.shells, [a, b]) { try await scene.print(1...200, in: shell, frameView) }
        scene.click(a.folder)
        try #require(a.isFocused && !b.isFocused)
        return (scene, a, b)
    }

    enum Place: CaseIterable {
        case grid, unfocused, toolbar, text, header
        case enlarged, enlargedWithoutKeyboard, besideEnlarged

        var isEnlarged: Bool { [.enlarged, .enlargedWithoutKeyboard, .besideEnlarged].contains(self) }
    }

    @Test(arguments: Place.allCases)
    func `a gesture stays with who had it at the start, up to the end of the inertia`(place: Place) async throws {
        let (scene, a, b) = try await twoTerminals()
        if place.isEnlarged { scene.click(a.enlargeButton) }
        if place == .enlargedWithoutKeyboard {
            scene.click(at: CGPoint(x: 600, y: 760))
            #expect(!a.isFocused)
        }
        let grid = CGPoint(x: 600, y: 700)
        let start = switch place {
        case .grid, .besideEnlarged: place == .grid ? grid : CGPoint(x: 10, y: 400)
        case .unfocused: scene.center(b.surface)
        case .toolbar: scene.center(scene.canvas.toolbar)
        case .text, .enlarged, .enlargedWithoutKeyboard: scene.center(a.surface)
        case .header: scene.center(a.name)
        }
        // Later the pointer is over someone else.
        let later = [.grid, .unfocused, .toolbar, .besideEnlarged].contains(place) ? scene.center(a.surface) : CGPoint(x: 10, y: 700)
        let camera = scene.canvas.camera
        scene.fingers(0, 0, at: start, .began)
        for _ in 0..<10 { scene.fingers(3, 10, at: later) }
        scene.fingers(0, 0, at: later, .ended)
        scene.fingers(3, 50, at: later, [], inertia: .began)
        scene.fingers(3, 40, at: later, [], inertia: .changed)
        scene.fingers(0, 0, at: later, [], inertia: .ended)

        // 190 points are 10 lines.
        let moved = camera.panned(by: CGSize(width: 36, height: 190))
        switch place {
        case .grid, .unfocused, .toolbar:
            #expect(scene.canvas.camera == moved)
            #expect(a.lastLine == 200 && b.lastLine == 200)
        case .text, .header, .enlarged, .enlargedWithoutKeyboard:
            #expect(scene.canvas.camera == camera)
            #expect(a.lastLine == 190 && b.lastLine == 200)
        case .besideEnlarged:
            #expect(scene.canvas.camera == camera)
            #expect(a.lastLine == 200 && b.lastLine == 200)
        }
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `the steps of a wheel are one gesture while they come close together`() async throws {
        let (scene, a, _) = try await twoTerminals()
        let text = scene.center(a.surface), grid = CGPoint(x: 600, y: 700), camera = scene.canvas.camera
        func step(_ time: TimeInterval, _ point: CGPoint) {
            scene.canvas.navigate(PointerGesture(kind: .scroll(CGSize(width: 0, height: 19)), point: point, time: time))
        }
        step(10, grid)
        step(10.2, text)
        step(10.4, text)
        #expect(scene.canvas.camera == camera.panned(by: CGSize(width: 0, height: 57)) && a.lastLine == 200)
        step(10.8, scene.center(a.surface))
        step(11, grid)
        #expect(scene.canvas.camera == camera.panned(by: CGSize(width: 0, height: 57)) && a.lastLine == 198)
    }

    enum Interruption: CaseIterable { case enlarging, leaving, closing }

    @Test(arguments: Interruption.allCases, [true, false])
    func `what is left of a gesture is lost when the terminal enlarges, goes back or closes`(
        interruption: Interruption, overTerminal: Bool
    ) async throws {
        let (scene, a, b) = try await twoTerminals()
        if interruption == .leaving { scene.click(a.enlargeButton) }
        let point = overTerminal ? scene.center(a.surface) : CGPoint(x: 600, y: 700)
        scene.fingers(0, 0, at: point, .began)
        scene.fingers(0, 19, at: point)
        scene.canvas.navigate(PointerGesture(kind: .magnify(1), point: point, phase: .began, time: 0))
        let camera = scene.canvas.camera
        switch interruption {
        case .enlarging: scene.click(a.enlargeButton)
        case .leaving: scene.esc()
        case .closing:
            guard overTerminal else { return }
            scene.service.shells[0].exit()
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        }
        let line = a.lastLine
        scene.fingers(0, 190, at: point)
        scene.fingers(0, 190, at: point, [], inertia: .changed)
        if interruption != .closing {
            scene.canvas.navigate(PointerGesture(kind: .magnify(2), point: point, phase: .changed, time: 0))
        }
        #expect(scene.canvas.camera == camera)
        #expect(a.lastLine == line && b.lastLine == 200)
    }

    @Test func `a gesture that the question interrupts does not go on after it`() async throws {
        let (scene, a, _) = try await twoTerminals()
        let point = scene.center(a.surface)
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.fingers(0, 0, at: point, .began)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.fingers(0, 190, at: point)
        scene.esc()
        #expect(scene.canvas.dialog == nil)
        scene.fingers(0, 190, at: point, [], inertia: .changed)
        #expect(a.lastLine == 200)
    }

    // MARK: What the program gets

    enum Asked: CaseIterable {
        case mouse, fullScreen, fullScreenWithApplicationCursor, shell

        var modes: String {
            switch self {
            case .mouse: useMouse
            case .fullScreen: useFullScreen
            case .fullScreenWithApplicationCursor: useFullScreen + "\u{1B}[?1h"
            case .shell: ""
            }
        }
    }

    /// `points` are on the screen, in events of 10.
    @Test(arguments: Asked.allCases, [(1, false, 190), (0.5, false, 95), (0.5, true, 190)] as [(CGFloat, Bool, CGFloat)])
    func `the program gets what it asked for, one for each line`(
        asked: Asked, view: (scale: CGFloat, isEnlarged: Bool, points: CGFloat)
    ) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        try await scene.print(1...200, in: shell, frameView)
        scene.pinch(to: view.scale, at: .zero)
        if view.isEnlarged {
            scene.click(frameView.enlargeButton)
            try #require(await waitUntil { frameView.columns == 125 })
        }
        shell.emit(asked.modes + "\r\nready")
        try #require(await waitUntil { frameView.text.contains("ready") })

        // The third column of the second line.
        let place = frameView.surface.convert(CGPoint(x: 15 + 20, y: 15 + 28), to: scene.canvas)
        scene.fingers(0, 0, at: place, .began)
        for _ in 0..<Int(view.points / 10) { scene.fingers(0, 10, at: place) }
        scene.fingers(0, view.points.truncatingRemainder(dividingBy: 10), at: place)
        let expected = switch asked {
        case .mouse: String(repeating: "\u{1B}[<64;3;2M", count: 10)
        case .fullScreen: String(repeating: "\u{1B}[A", count: 10)
        case .fullScreenWithApplicationCursor: String(repeating: "\u{1B}OA", count: 10)
        case .shell: ""
        }
        // The one above "ready" was the last.
        if asked == .shell { #expect(frameView.lastLine == 191) } else { #expect(frameView.text.contains("ready")) }
        try #require(await waitUntil { shell.typed == expected })
        scene.fingers(0, -19 * (view.isEnlarged ? 1 : view.scale), at: place)
        let down = switch asked {
        case .mouse: "\u{1B}[<65;3;2M"
        case .fullScreen: "\u{1B}[B"
        case .fullScreenWithApplicationCursor: "\u{1B}OB"
        case .shell: ""
        }
        #expect(await waitUntil { shell.typed == expected + down })
        scene.key(String(UnicodeScalar(NSPageUpFunctionKey)!), .function, code: 116)
        #expect(await waitUntil { shell.typed == expected + down + "\u{1B}[5~" })
    }

    @Test(arguments: [(1, 199), (0.5, 198)] as [(CGFloat, Int)])
    func `a step of a common wheel is 19 points of the screen`(scale: CGFloat, line: Int) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        try await scene.print(1...200, in: scene.service.shells[0], frameView)
        scene.pinch(to: scale, at: .zero)
        scene.scroll(0, 19, at: scene.center(frameView.surface))
        #expect(frameView.lastLine == line)
    }

    /// At 300% a line takes three steps, and slow ones are not the same gesture.
    @Test func `slow steps of a wheel add up`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 20, 100)
        try await scene.print(1...200, in: scene.service.shells[0], frameView)
        scene.pinch(to: 3, at: .zero)
        for _ in 0..<6 { scene.scroll(0, 19, at: CGPoint(x: 300, y: 500)) }
        #expect(frameView.lastLine == 198)
    }

    @Test(arguments: [useMouse, useFullScreen])
    func `when the program leaves in the middle of the gesture, the prompt gets nothing`(modes: String) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        try await scene.print(1...200, in: shell, frameView)
        shell.emit(modes + "ready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        let place = scene.center(frameView.surface)
        scene.fingers(0, 0, at: place, .began)
        scene.fingers(0, 19, at: place)
        try #require(await waitUntil { !shell.typed.isEmpty })
        let typed = shell.typed
        shell.emit("\u{1B}[?1000l" + leaveFullScreen + "\u{1B}[2K\rprompt")
        try #require(await waitUntil { frameView.text.contains("prompt") })
        let text = frameView.text
        for _ in 0..<5 { scene.fingers(0, 19, at: place) }
        scene.fingers(0, 190, at: place, [], inertia: .changed)
        scene.key("a")
        #expect(await waitUntil { shell.typed == typed + "a" })
        #expect(frameView.text == text)
    }

    // MARK: History

    @Test(arguments: [false, true])
    func `the history goes back 5000 lines, also after reopening, and the canvas never takes the rest`(reopening: Bool) async throws {
        var scene = Scene()
        await scene.controller.start()
        var frameView = try await scene.open(at: 100, 100)
        try await scene.print(1...6000, in: scene.service.shells[0], frameView)
        if reopening {
            scene = await scene.reopen()
            frameView = try #require(scene.canvas.frameViews.first)
            try #require(await waitUntil { frameView.lastLine == 6000 })
        }
        let camera = scene.canvas.camera, place = scene.center(frameView.surface), bar = frameView.surface.historyBar
        #expect(bar.isHidden)
        scene.fingers(0, 0, at: place, .began)
        for _ in 0..<12 { scene.fingers(0, 19_000, at: place) }
        // Thirteen lines on the screen, and 5000 above.
        #expect(frameView.firstLine == 988)
        #expect(scene.canvas.camera == camera)
        #expect(!bar.isHidden && bar.frame.width == 4 && bar.frame.maxX == 534 && bar.frame.minY == 15)
        #expect(bar.frame.minX > frameView.surface.screen.frame.maxX)
        #expect(frameView.columns == 63 && frameView.rows == 13)
        // It answers at once on the way back.
        scene.fingers(0, -19, at: place)
        #expect(frameView.firstLine == 989)
        for _ in 0..<12 { scene.fingers(0, -19_000, at: place) }
        #expect(frameView.lastLine == 6000 && bar.isHidden)
        #expect(scene.canvas.camera == camera)
        #expect(scene.service.shells[0].resizes == 0)
    }

    /// With room left in the history, and with each new line dropping an old one.
    @Test(arguments: [200, 6000])
    func `new output and another focus leave the text where it is, and typing or pasting goes to the end`(lines: Int) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 20, 100), shell = scene.service.shells[0]
        let other = try await scene.open(at: 570, 100)
        try await scene.print(1...lines, in: shell, frameView)
        scene.click(frameView.folder)
        func goUp() { scene.scroll(0, 19 * 100, at: scene.center(frameView.surface)) }
        goUp()
        let text = frameView.text
        #expect(frameView.lastLine == lines - 100)
        shell.emit((1...50).map { "\r\nnew \($0)" }.joined())
        shell.folder = "/private/var"
        try #require(await waitUntil { frameView.state.folder == "/private/var" })
        #expect(frameView.text == text)
        scene.click(other.folder)
        #expect(!frameView.isFocused && frameView.text == text && !frameView.surface.historyBar.isHidden)

        scene.click(frameView.folder)
        scene.key("a")
        #expect(frameView.text.contains("new 50") && frameView.surface.historyBar.isHidden)
        goUp()
        #expect(!frameView.text.contains("new 50"))
        scene.clipboard.text = "pasted"
        frameView.surface.screen.paste(self)
        #expect(frameView.text.contains("new 50"))
        #expect(await waitUntil { shell.typed == "apasted" })
    }

    @Test func `when the program erases the history under the reader, the new text shows`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        for erase in ["\u{1B}[H\u{1B}[2J\u{1B}[3J", "\u{1B}c"] {
            try await scene.print(1...200, in: shell, frameView)
            scene.scroll(0, 190, at: scene.center(frameView.surface))
            shell.emit(erase + "clean")
            try #require(await waitUntil { frameView.text.contains("clean") })
            #expect(frameView.surface.historyBar.isHidden)
            try await scene.print(1...100, in: shell, frameView)
        }
    }

    @Test func `a selection dragged past the edge scrolls the history`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 200)
        try await scene.print(1...200, in: scene.service.shells[0], frameView)
        let text = scene.center(frameView.surface)
        scene.mouse(.leftMouseDown, text.x, text.y)
        scene.mouse(.leftMouseDragged, text.x, 100)
        #expect(await waitUntil(.seconds(5)) { (frameView.lastLine ?? 200) < 195 })
        scene.mouse(.leftMouseUp, text.x, 100)
        #expect(!frameView.surface.historyBar.isHidden)
    }

    @Test(arguments: Theme.allCases)
    func `the bar stands out from the text`(theme: Theme) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        try await scene.print(1...30, in: scene.service.shells[0], frameView)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        scene.scroll(0, 190, at: scene.center(frameView.surface))
        let bar = scene.canvas.convert(frameView.surface.historyBar.bounds, from: frameView.surface.historyBar)
        #expect(try scene.screenshot().color(Int(bar.midX), Int(bar.midY)).isClose(Tokens.of(theme).frameIcons))
    }

    @Test(.enabled(if: hasPTY)) func `a real shell keeps its size while its history scrolls`() async throws {
        let scene = Scene(service: TestService(realShell: ()))
        await scene.controller.start()
        scene.drawArea(CGRect(x: 100, y: 100, width: 540, height: 342))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0]
        scene.type("seq 1 6000; echo \"<$(stty size)>\"")
        let printed = await waitUntil(.seconds(20)) { frameView.text.contains("<13 63>") }
        #expect(printed)
        scene.scroll(0, 200_000, at: scene.center(frameView.surface))
        let first = try #require(frameView.firstLine)
        #expect((980...1000).contains(first))
        #expect(!frameView.surface.historyBar.isHidden)
        scene.type("echo \"[$(stty size)]\"")
        let same = await waitUntil(.seconds(20)) { frameView.text.contains("[13 63]") }
        #expect(same)
    }
}
