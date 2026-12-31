import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

/// The protection of macOS for the keyboard, with one that only counts in its place.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct SecureInputTests {
    /// The window of the app in use, with two terminals and the keyboard in the first.
    private func open(_ service: TestService = TestService()) async throws -> (Scene, asking: TerminalFrameView, other: TerminalFrameView) {
        let scene = Scene(service: service)
        await scene.controller.start()
        scene.comeToFront()
        scene.window.becomeKey()
        scene.window.becomeMain()
        let asking = try await scene.open(at: 100, 76), other = try await scene.open(at: 560, 420)
        scene.click(asking.surface)
        try #require(asking.isFocused)
        return (scene, asking, other)
    }

    private func ask(_ scene: Scene, _ index: Int = 0, _ hides: Bool = true) async throws {
        let shell = scene.service.shells[index], frameView = scene.canvas.frameViews.first { $0.state.pid == shell.pid }
        shell.hidingInput = hides
        shell.emit(hides ? "Senha:" : "\r\nfim\r\n")
        try #require(await waitUntil { frameView?.state.hidesInput == hides })
    }

    @Test func `it is on only while the program hides what is typed`() async throws {
        let (scene, asking, _) = try await open()
        scene.service.shells[0].emit("text")
        try #require(await waitUntil { asking.text.contains("text") })
        #expect(scene.secureInput.enables == 0)

        try await ask(scene)
        #expect(scene.secureInput.isOn)
        scene.type("abc123")
        try await ask(scene, 0, false)
        #expect(!scene.secureInput.isOn)
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == 1 && scene.secureInput.disables == 1)
    }

    @Test func `a terminal without the keyboard never turns it on`() async throws {
        let (scene, _, other) = try await open()
        try await ask(scene, 1)
        #expect(scene.secureInput.enables == 0)
        scene.click(other.surface)
        #expect(scene.secureInput.isOn)
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == 1 && scene.secureInput.disables == 1)
    }

    enum Exit: CaseIterable { case otherTerminal, canvas, otherApp, notKey, notMain, question }

    @Test(arguments: Exit.allCases)
    func `it is off as soon as the keys go elsewhere, and on again when they come back`(exit: Exit) async throws {
        let (scene, asking, other) = try await open()
        try await ask(scene)
        #expect(scene.secureInput.isOn)
        // Nothing waits here: the other app must not find it on.
        switch exit {
        case .otherTerminal: scene.click(other.surface)
        case .canvas: scene.click(at: CGPoint(x: 400, y: 700))
        case .otherApp: scene.leaveFront()
        case .notKey: scene.window.resignKey()
        case .notMain: scene.window.resignMain()
        case .question:
            scene.service.shells[0].inForeground = .program(name: "sudo", agent: nil)
            scene.click(asking.closeButton)
            try #require(await waitUntil { scene.canvas.dialog != nil })
        }
        #expect(!scene.secureInput.isOn)

        switch exit {
        case .otherTerminal, .canvas: scene.click(asking.surface)
        case .otherApp: scene.comeToFront()
        case .notKey: scene.window.becomeKey()
        case .notMain: scene.window.becomeMain()
        case .question: scene.click(try #require(scene.canvas.dialog).cancelButton)
        }
        #expect(scene.secureInput.isOn)
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == 2 && scene.secureInput.disables == 2)
    }

    /// The terminal goes on asking, out of view or behind the panel, and what is typed is not for it.
    @Test func `it is off behind the panel and in another project, and on again on the way back`() async throws {
        let place = TestFolder.new("secure")
        defer { try? FileManager.default.removeItem(at: place) }
        let projects = try ["a", "b"].map { name in
            let folder = place.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Workspace(id: UUID(), folder: folder.path)
        }
        let scene = Scene(projects: projects)
        await scene.controller.start()
        scene.comeToFront()
        scene.window.becomeKey()
        scene.window.becomeMain()
        try await scene.open()
        try await ask(scene)
        #expect(scene.secureInput.isOn)

        try #require(scene.controller.openPanel())
        #expect(!scene.secureInput.isOn)
        scene.controller.closePanel()
        #expect(scene.secureInput.isOn)

        await scene.controller.enter(projects[1].id)
        #expect(scene.canvas.frameViews.isEmpty && !scene.secureInput.isOn)
        await scene.controller.enter(projects[0].id)
        #expect(await waitUntil { scene.secureInput.isOn })
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == scene.secureInput.disables)
    }

    enum End: CaseIterable { case closed, exited, serviceGone, leaving }

    @Test(arguments: End.allCases)
    func `it is off when the terminal, the service or the app ends`(end: End) async throws {
        let (scene, asking, _) = try await open()
        try await ask(scene)
        #expect(scene.secureInput.isOn)
        switch end {
        case .closed: scene.click(asking.closeButton)
        case .exited: scene.service.shells[0].exit()
        case .serviceGone:
            // The next one would bring the terminal back, still asking.
            scene.controller.environment.connect = { throw NexoError.serviceUnavailable }
            scene.service.crash()
        case .leaving: scene.controller.shutDown()
        }
        if end != .leaving {
            // In the same turn in which the window hears of it.
            try #require(await waitUntil {
                end == .serviceGone ? scene.canvas.notice != nil || !asking.isFocused : scene.canvas.frameViews.count == 1
            })
        }
        #expect(!scene.secureInput.isOn)
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == scene.secureInput.disables)
    }

    @Test func `quitting turns it off, whatever the answer`() async throws {
        let (scene, _, _) = try await open()
        scene.service.shells[0].inForeground = .program(name: "sudo", agent: nil)
        try await ask(scene)
        #expect(scene.secureInput.isOn)
        let staying = scene.startQuitting()
        let question = try await scene.dialog("Encerrar o Nexo?")
        #expect(!scene.secureInput.isOn)
        scene.click(question.cancelButton)
        #expect(await !staying.value)
        #expect(scene.secureInput.isOn)

        #expect(try await scene.startQuittingAndEndAll())
        scene.controller.shutDown()
        #expect(scene.secureInput.enables == scene.secureInput.disables)
    }

    /// The window opens with the question already there.
    @Test func `a window that finds the password still being asked turns it on`() async throws {
        let (scene, _, _) = try await open()
        try await ask(scene)
        let reopened = await scene.reopen()
        #expect(!scene.secureInput.isOn && reopened.secureInput.enables == 0)
        reopened.comeToFront()
        reopened.window.becomeKey()
        reopened.window.becomeMain()
        #expect(reopened.secureInput.isOn)
        reopened.controller.shutDown()
        #expect(reopened.secureInput.enables == 1 && reopened.secureInput.disables == 1)
    }

    /// What macOS refused did not happen, and is not undone either.
    @Test func `a refusal is not counted`() {
        final class Refusing: SecureInputSystem {
            var refuses = true
            var calls: [Bool] = []
            func enable() -> Bool { calls.append(true); return !refuses }
            func disable() -> Bool { calls.append(false); return !refuses }
        }
        let system = Refusing(), input = SecureInput(system: system)
        input.set(true)
        #expect(!input.isOn)
        input.set(false)
        #expect(system.calls == [true])
        system.refuses = false
        input.set(true)
        input.set(true)
        system.refuses = true
        input.set(false)
        #expect(input.isOn)
        system.refuses = false
        input.set(false)
        #expect(!input.isOn)
        #expect(system.calls == [true, true, false, false])
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `with a real shell, only the password turns it on`() async throws {
        let scene = Scene(service: TestService(realShell: ()))
        await scene.controller.start()
        scene.comeToFront()
        scene.window.becomeKey()
        scene.window.becomeMain()
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0]
        // What the shell prints stays apart from the macros, which would write it in the log.
        func shows(_ text: String) async -> Bool { await waitUntil { frameView.text.contains(text) } }
        scene.type("echo rea''dy")
        #expect(await shows("ready"))
        #expect(scene.secureInput.enables == 0)

        scene.type("/bin/sh -c 'stty -echo; printf Sen\"\"ha:; read -r x; stty echo; echo f\"\"im'")
        #expect(await shows("Senha:"))
        #expect(await waitUntil(.milliseconds(500)) { scene.secureInput.isOn })
        scene.type("abc123")
        #expect(await shows("fim"))
        #expect(await waitUntil(.milliseconds(500)) { !scene.secureInput.isOn })
        #expect(scene.secureInput.enables == 1 && scene.secureInput.disables == 1)
        let leaked = frameView.text.contains("abc123")
        #expect(!leaked)
        scene.controller.shutDown()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct ClosedTextTests {
    private static let text = "Não foi possível apagar o texto de um terminal fechado."

    @Test func `the notice can be dismissed, comes back for another terminal, and leaves by itself`() async throws {
        let service = RestartingService(timing: .init(retry: .seconds(1)))
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        for x in [100, 370, 640] as [CGFloat] {
            let count = scene.canvas.frameViews.count
            scene.drawArea(CGRect(x: x, y: 100, width: 250, height: 200))
            try #require(await waitUntil { scene.canvas.frameViews.count == count + 1 })
        }
        let frames = scene.canvas.frameViews, texts = service.folder.appending(path: "text").path
        try #require(await waitUntil { frames.allSatisfy { service.text($0.id) != nil } })
        chmod(texts, 0o500)

        scene.click(frames[0].closeButton)
        var notice = try await scene.notice(Self.text)
        #expect(notice.notice.tone == .error && notice.button?.label.text == "Voltar")
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil)
        // Not for the same text, also after the service has tried again.
        try await Task.sleep(for: .seconds(2))
        #expect(scene.canvas.notice == nil)

        scene.click(frames[1].closeButton)
        notice = try await scene.notice(Self.text)
        chmod(texts, 0o700)
        #expect(await waitUntil(.seconds(12)) { scene.canvas.notice == nil })
        #expect(service.text(frames[0].id) == nil && service.text(frames[1].id) == nil)
        #expect(service.text(frames[2].id) != nil)
        scene.controller.shutDown()
    }
}
