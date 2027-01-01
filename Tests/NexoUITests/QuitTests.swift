import AppKit
import CoreServices
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoStorage
import NexoTestSupport
import NexoUpdate
@testable import NexoUI
import Testing

/// The service of one folder. When it stops, the next connection starts another, as in the app.
final class RestartingService: @unchecked Sendable {
    let folder = TestFolder.new()
    private let lock = NSLock()
    private var _services: [TestService] = []
    private var _isDown = false
    private var _isMute = false
    private var _stall: Stall?
    private var _holdsLists = false
    private var _holdsSave = false
    private var _mutesSystemExit = false
    private var _requests: [Request] = []

    /// The service stops reading at this point, and goes on from there when it is `nil` again.
    enum Stall: CaseIterable { case everything, quit }

    private let timing: ServiceCore.Timing

    init(timing: ServiceCore.Timing = .init()) {
        self.timing = timing
        _services = [TestService(folder: folder, timing: timing)]
    }

    deinit {
        chmod(folder.path, 0o700)
        chmod(folder.appending(path: "text").path, 0o700)
        try? FileManager.default.removeItem(at: folder)
    }

    var services: [TestService] { lock.withLock { _services } }
    var current: TestService { services.last! }
    /// Nothing answers a new connection.
    var isDown: Bool {
        get { lock.withLock { _isDown } }
        set { lock.withLock { _isDown = newValue } }
    }
    /// The connections stay open, and nothing goes through.
    var isMute: Bool {
        get { lock.withLock { _isMute } }
        set { lock.withLock { _isMute = newValue } }
    }
    /// What the window sends from there on waits, and arrives late instead of being lost.
    var stall: Stall? {
        get { lock.withLock { _stall } }
        set { lock.withLock { _stall = newValue } }
    }

    /// Let update probes through and hold the actual saved quit.
    var holdsSave: Bool {
        get { lock.withLock { _holdsSave } }
        set { lock.withLock { _holdsSave = newValue } }
    }

    /// Drop `.systemExit` so a test can observe the remaining shutdown budget.
    var mutesSystemExit: Bool {
        get { lock.withLock { _mutesSystemExit } }
        set { lock.withLock { _mutesSystemExit = newValue } }
    }

    /// The list of terminals waits, and everything after it.
    var holdsLists: Bool {
        get { lock.withLock { _holdsLists } }
        set { lock.withLock { _holdsLists = newValue } }
    }
    /// All that the windows asked for, in order.
    var requests: [Request] { lock.withLock { _requests } }

    private func note(_ frame: Frame) async {
        guard frame.kind == .control, let request = try? Message.readCall(frame.body).request else { return }
        lock.withLock { _requests.append(request) }
        if case .quit(_, _, true, _) = request { while holdsSave { try? await Task.sleep(for: .milliseconds(10)) } }
        if case .list = request { while holdsLists { try? await Task.sleep(for: .milliseconds(10)) } }
    }

    private func waitForStall(_ frame: Frame) async {
        if stall == .quit {
            guard frame.kind == .control, case .quit = try? Message.readCall(frame.body).request else { return }
        }
        while stall != nil { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// The service dies, and the next one reads the disk.
    func crash(refusingToOpen: Bool = false, in folders: Set<String> = []) {
        let next = TestService(folder: folder, firstPID: 1000 * (services.count + 1), timing: timing)
        next.refusesToOpen = refusingToOpen
        next.refusedFolders = folders
        let old = lock.withLock {
            _services.append(next)
            return _services[_services.count - 2]
        }
        old.crash()
    }

    @Sendable func connect() async throws -> Channel {
        while isDown { try await Task.sleep(for: .milliseconds(10)) }
        let (windowSide, near) = try TestService.pair()
        let far = try current.connect()
        Task {
            while let frame = try? await near.next() {
                await note(frame)
                await waitForStall(frame)
                let drops = mutesSystemExit && frame.kind == .control
                    && (try? Message.readCall(frame.body).request) == .systemExit
                if !isMute && !drops { far.send(frame) }
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { if !isMute { near.send(frame) } }
            near.close()
        }
        return windowSide
    }

    var listed: [String] {
        struct Contents: Decodable {
            struct Entry: Decodable { var folder: String }
            var terminals: [Entry]
        }
        let data = try? Data(contentsOf: folder.appending(path: "terminals.json"))
        return data.flatMap { try? JSONDecoder().decode(Contents.self, from: $0) }?.terminals.map(\.folder) ?? []
    }

    func text(_ id: TerminalID) -> String? {
        try? String(contentsOf: folder.appending(path: "text/\(id.value.uuidString.lowercased()).txt"), encoding: .utf8)
    }
}

@MainActor
extension Scene {
    /// Leaves as ⌘Q does, without waiting for the answer.
    func startQuitting() -> Task<Bool, Never> { Task { await controller.quit() } }

    func startQuittingAndEndAll() async throws -> Bool {
        let quitting = startQuitting()
        click(try await dialog("Encerrar o Nexo?").buttons[2])
        return await quitting.value
    }

    func drag(from start: CGPoint, to end: CGPoint) {
        mouse(.leftMouseDown, start.x, start.y)
        mouse(.leftMouseDragged, end.x, end.y)
        mouse(.leftMouseUp, end.x, end.y)
    }

    func dialog(_ title: String) async throws -> DialogView {
        try #require(await waitUntil { self.canvas.dialog?.title.text == title }, "\(canvas.dialog?.title.text ?? "none")")
        window.layoutIfNeeded()
        return try #require(canvas.dialog)
    }

    func notice(_ text: String) async throws -> NoticeView {
        try #require(await waitUntil { self.canvas.notice?.text.text == text }, "\(canvas.notice?.text.text ?? "none")")
        window.layoutIfNeeded()
        return try #require(canvas.notice)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct QuitFlowTests {
    @MainActor private final class Script {
        var layout: [Bool] = []
        var notes: [Bool] = []
        var files: [QuitFlow.FilesLeft] = []
        /// Each time the files were asked for, whether the person had said to wait for them.
        var insisted: [Bool] = []
        /// How many of `ends` had come when the notes were last saved.
        var endsBeforeNotes: Int?
        var ends: [QuitFlow.EndResult] = []
        var answers: [QuitFlow.Answer] = []
        var asked: [QuitFlow.Question] = []
        var requests: [(confirmed: QuitFlow.Confirmed, saving: Bool)] = []

        func run() async -> Bool {
            await QuitFlow(
                saveLayout: { self.layout.isEmpty ? true : self.layout.removeFirst() },
                end: { self.requests.append(($0, $1)); return self.ends.removeFirst() },
                ask: { self.asked.append($0); return self.answers.removeFirst() },
                saveNotes: {
                    self.endsBeforeNotes = self.requests.count
                    return self.notes.isEmpty ? true : self.notes.removeFirst()
                },
                saveFiles: {
                    self.insisted.append($0)
                    return self.files.isEmpty ? .none : self.files.removeFirst()
                }
            ).run()
        }
    }

    private static let npm = RunningProgram(id: TerminalID(), program: "npm", folder: "/tmp/api")
    private static let vim = RunningProgram(id: TerminalID(), program: "vim", folder: "/tmp/docs")

    @Test(arguments: [QuitFlow.EndResult.ended, .noService])
    func `without anything running, or without a service, it leaves without asking`(end: QuitFlow.EndResult) async {
        let script = Script()
        script.ends = [end]
        #expect(await script.run())
        #expect(script.asked.isEmpty)
    }

    @Test func `a program that was not in the question is asked about again`() async {
        let script = Script()
        script.ends = [.busy([Self.npm]), .busy([Self.npm, Self.vim]), .ended]
        script.answers = [.endAll, .endAll]
        #expect(await script.run())
        #expect(script.asked == [.running([Self.npm]), .running([Self.npm, Self.vim])])
        #expect(script.requests.map(\.confirmed.terminals) == [[], [Self.npm.id], [Self.npm.id, Self.vim.id]])
    }

    @Test func `a chat that started another turn while the person read is asked about again`() async {
        let chat = RunningChat.sample(), script = Script()
        var next = chat
        next.identity.turn = UUID()
        script.ends = [.busy([Self.npm], chats: [chat]), .busy([Self.npm], chats: [next]), .ended]
        script.answers = [.endAll, .endAll]
        #expect(await script.run())
        #expect(script.asked == [.running([Self.npm], chats: [chat]), .running([Self.npm], chats: [next])])
        #expect(script.requests.map(\.confirmed) == [
            .init(), .init(terminals: [Self.npm.id], chats: [chat.identity]), .init(terminals: [Self.npm.id], chats: [next.identity]),
        ])
    }

    @Test func `a chat that the disk refuses holds the exit, until the person gives it up`() async {
        let script = Script()
        script.ends = [.chatNotSaved, .chatNotSaved, .ended]
        script.answers = [.retry, .leaveWithoutSaving]
        #expect(await script.run())
        #expect(script.asked == [.chatNotSaved, .chatNotSaved] && script.requests.map(\.saving) == [true, true, false])
    }

    @Test(arguments: [(.cancel, false), (.leaveRunning, true)] as [(QuitFlow.Answer, Bool)])
    func `the other answers end nothing`(answer: QuitFlow.Answer, leaves: Bool) async {
        let script = Script()
        script.ends = [.busy([Self.npm])]
        script.answers = [answer]
        #expect(await script.run() == leaves)
        #expect(script.requests.count == 1)
    }

    @Test func `a file that is late is waited for once more, and then only the person says that it may stay in a draft`() async {
        let script = Script()
        script.files = [.late(["a.md"]), .none]
        script.answers = [.saveAndLeave]
        script.ends = [.ended]
        #expect(await script.run())
        #expect(script.asked == [.filesLate(["a.md"])] && script.insisted == [false, true])

        let stuck = Script()
        stuck.files = [.late(["a.md"]), .late(["a.md"])]
        stuck.answers = [.saveAndLeave, .leaveWithoutSaving]
        stuck.ends = [.ended]
        #expect(await stuck.run())
        #expect(stuck.asked == [.filesLate(["a.md"]), .filesUndecided(["a.md"])] && stuck.requests.count == 1)
    }

    @Test(arguments: [.late(["a.md"]), .undecided(["a.md", "b.md"]), .lost, .chatNotSaved] as [QuitFlow.FilesLeft])
    func `a file without what the person wrote holds the exit, and giving up ends nothing`(left: QuitFlow.FilesLeft) async {
        let script = Script()
        script.files = [left]
        script.answers = [.cancel]
        #expect(await !script.run())
        #expect(script.asked.count == 1 && script.requests.isEmpty)
    }

    @Test func `with a file that waits for the person, leaving keeps the draft`() async {
        let script = Script()
        script.files = [.undecided(["a.md"])]
        script.answers = [.leaveWithoutSaving]
        script.ends = [.ended]
        #expect(await script.run())
        #expect(script.asked == [.filesUndecided(["a.md"])] && script.insisted == [false])
        // What the buttons say is what they do.
        #expect(QuitFlow.Question.filesLate([]).answers == [.cancel, .saveAndLeave])
        #expect(DialogContent.question(.filesLate(["a.md"]), home: "/").buttons.map(\.title) == ["Cancelar", "Salvar e sair"])
        // Nobody knows yet whether the terminals go on.
        #expect(DialogContent.question(.filesLate(["a.md"]), home: "/").secondary.isEmpty)
        #expect(QuitFlow.Question.filesUndecided([]).answers == [.cancel, .leaveWithoutSaving])
        let content = DialogContent.question(.filesUndecided(["a.md", "b.md"]), home: "/")
        #expect(content.title == "Sair sem salvar 2 notas?")
        #expect(content.buttons.map(\.title) == ["Cancelar", "Sair e manter rascunho"])
    }

    @Test func `a layout that is not saved holds the exit until it is`() async {
        let script = Script()
        script.layout = [false, false, true]
        script.answers = [.retry, .retry]
        script.ends = [.ended]
        #expect(await script.run())
        #expect(script.asked == [.layoutNotSaved, .layoutNotSaved])
        #expect(script.requests.map(\.saving) == [true])

        let stays = Script()
        stays.layout = [false]
        stays.answers = [.cancel]
        #expect(await stays.run() == false)
        #expect(stays.requests.isEmpty)
    }

    @Test func `notes that are not saved hold the exit before anything ends`() async {
        let script = Script()
        script.notes = [false, false, true]
        script.answers = [.retry, .retry]
        script.ends = [.ended]
        #expect(await script.run())
        #expect(script.asked == [.notesNotSaved, .notesNotSaved] && script.endsBeforeNotes == 0)
        // The service saves its own all the same.
        #expect(script.requests.map(\.saving) == [true])

        let stays = Script()
        stays.notes = [false]
        stays.answers = [.cancel]
        #expect(await stays.run() == false && stays.requests.isEmpty)
    }

    @Test func `leaving without saving still asks about the programs`() async {
        let script = Script()
        script.layout = [false]
        script.answers = [.leaveWithoutSaving, .endAll]
        script.ends = [.busy([Self.npm]), .ended]
        #expect(await script.run())
        #expect(script.asked == [.layoutNotSaved, .running([Self.npm])])
        #expect(script.requests.map(\.saving) == [false, false])
    }

    @Test func `a text that is not saved is tried again, or left behind`() async {
        let script = Script()
        script.ends = [.busy([Self.npm]), .notSaved, .notSaved, .ended]
        script.answers = [.endAll, .retry, .leaveWithoutSaving]
        #expect(await script.run())
        #expect(script.requests.map(\.confirmed.terminals) == [[], [Self.npm.id], [Self.npm.id], [Self.npm.id]])
        #expect(script.requests.map(\.saving) == [true, true, true, false])
    }

    @Test(arguments: [(.cancel, false), (.leaveAnyway, true)] as [(QuitFlow.Answer, Bool)])
    func `a silent service is told to the person`(answer: QuitFlow.Answer, leaves: Bool) async {
        let script = Script()
        script.ends = [.silent]
        script.answers = [answer]
        #expect(await script.run() == leaves)
        #expect(script.asked == [.silentService])
    }
}

extension RunningChat {
    static func sample(_ title: String = "Corrigir login", project: UUID? = UUID(), folder: String = "/tmp/api") -> RunningChat {
        RunningChat(
            identity: .init(chat: .init(id: UUID(), project: project), instance: UUID(), turn: UUID()), provider: .codex, title: title,
            folder: folder, activity: .working
        )
    }
}

@Suite struct DialogContentTests {
    private static var package: UpdateFlow.Package { .init(release: UpdateRelease(version: "1.2")!, id: UUID()) }

    @MainActor @Test func `chats come after the programs, and the texts speak only of what there is`() {
        let npm = RunningProgram(id: TerminalID(), program: "npm", folder: "/tmp/api")
        let chats = [RunningChat.sample(), .sample("", project: nil, folder: "/tmp/chat-folders/1")]
        let both = DialogContent.question(.running([npm], chats: chats), home: "/")
        #expect(both.text == "Em execução  ·  1 programa e 2 chats")
        #expect(both.programs == [
            .init(name: "npm", folder: "api", fullFolder: "/tmp/api"),
            .init(name: "Codex · Corrigir login", folder: "api", fullFolder: "/tmp/api"),
            .init(name: "Codex", folder: "Sem projeto", fullFolder: "Sem projeto"),
        ])
        #expect(both.secondary.hasSuffix("30 minutos depois que tudo terminar."))
        #expect(both.note?.hasPrefix("Encerrar tudo interrompe os programas e os chats.") == true)
        let only = DialogContent.question(.running([], chats: [chats[0]]), home: "/")
        #expect(only.text == "Em execução  ·  1 chat" && only.secondary.hasSuffix("depois que o último chat terminar."))
        #expect(only.note == "Encerrar tudo interrompe os chats. Ao reabrir, as conversas continuam guardadas. Nada roda de novo sozinho.")
        #expect(both.buttons.map(\.title) == ["Cancelar", "Deixar rodando", "Encerrar tudo"])
    }

    @MainActor @Test func `the same chat with another title is not a new loss, and another turn is`() {
        let chat = RunningChat.sample(), loss = UpdateLoss(chats: [chat])
        var renamed = chat, next = chat
        renamed.title = "Outro"
        renamed.activity = .waiting
        next.identity.turn = UUID()
        #expect(!loss.isEmpty && loss == UpdateLoss(chats: [renamed]))
        #expect(loss != UpdateLoss(chats: [next]) && loss != UpdateLoss())
    }

    @MainActor @Test func `an update speaks of the terminals only when one is running`() throws {
        let npm = RunningProgram(id: TerminalID(), program: "npm", folder: "/tmp/api"), chat = RunningChat.sample()
        func note(_ loss: UpdateLoss) throws -> String? {
            try #require(DialogContent.update(.confirm(Self.package, loss), current: "1.1", folder: "Apps", home: "/", busy: false)).note
        }
        #expect(try note(UpdateLoss(chats: [chat])) == "Encerrar tudo e atualizar interrompe os chats. As conversas continuam guardadas. Nada roda de novo sozinho.")
        let terminals = " Os terminais voltam com o texto anterior, prontos para novos comandos. Nada roda de novo sozinho."
        #expect(try note(UpdateLoss(programs: [npm])) == "Encerrar tudo e atualizar interrompe os programas." + terminals)
        #expect(try note(UpdateLoss(programs: [npm], chats: [chat])) == "Encerrar tudo e atualizar interrompe os programas e os chats." + terminals)
    }

    @MainActor @Test(arguments: [true, false])
    func `an update that could not save says what it was`(noSpace: Bool) throws {
        for (state, title) in [
            (UpdateFlow.State.notSaved(Self.package, noSpace: noSpace), "Não foi possível salvar os terminais"),
            (.chatNotSaved(Self.package, noSpace: noSpace), "Não foi possível salvar os chats"),
        ] {
            let content = try #require(DialogContent.update(state, current: "1.1", folder: "Apps", home: "/", busy: false))
            #expect(content.title == title && content.text == "A atualização parou, e nada foi encerrado.")
            #expect(content.secondary == (noSpace ? "Libere espaço e tente de novo." : "Tente de novo."))
            #expect(content.buttons.map(\.title) == ["Voltar", "Tentar de novo"])
        }
    }

    @MainActor @Test(arguments: [(1, "Há um chat trabalhando em feat/login."), (2, "Há dois chats trabalhando em feat/login.")])
    func `a chat that works keeps its worktree`(count: Int, text: String) {
        let content = DialogContent.notRemoved(.blocked(.chats(count), name: "feat/login"))
        #expect(content.title == "Worktree em uso" && content.text == text)
        #expect(content.buttons.map(\.title) == ["Voltar"])
    }

    @Test func `the list keeps every terminal, strips controls and names folders`() {
        let home = "/casa/pessoa"
        func items(_ programs: [(String?, String)]) -> [ProgramList.Item] {
            ProgramList.items(programs.map { (name: $0.0, folder: $0.1) }, home: home)
        }
        #expect(ProgramList.heading(count: 1) == "Em execução  ·  1 programa")
        #expect(ProgramList.heading(count: 5) == "Em execução  ·  5 programas")

        let long = String(repeating: "x", count: 30)
        let eight = items([
            (long, "/tmp/api"), (nil, "/tmp/docs"), ("vim", home), ("", "/4"),
            ("e", "/5"), ("f", "/6"), ("g", "/7"), ("h", "\(home)/app-pedidos/filtros"),
        ])
        #expect(eight.count == 8)
        #expect(eight[0] == .init(name: long, folder: "api", fullFolder: "/tmp/api"))
        #expect(eight[1] == .init(name: "Um programa", folder: "docs", fullFolder: "/tmp/docs"))
        #expect(eight[2] == .init(name: "vim", folder: "~", fullFolder: "~"))
        #expect(eight[3] == .init(name: "Um programa", folder: "4", fullFolder: "/4"))
        #expect(eight[7] == .init(name: "h", folder: "filtros", fullFolder: "~/app-pedidos/filtros"))
        #expect(items([("np\u{1B}m\n", "/tmp/a\u{7}pi")]) == [.init(name: "npm", folder: "api", fullFolder: "/tmp/api")])
    }

    @MainActor @Test(arguments: [
        (1, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (2, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (3, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (4, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (5, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (6, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (7, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (8, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (9, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (10, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (11, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (12, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (13, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (15, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        // Another build with the same number.
        (16, "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."),
        (17, "Este Nexo é mais antigo, e os terminais podem não voltar."),
    ])
    func `the end of the question about another version depends on which one it is`(version: Int, ending: String) {
        let service = HelloResponse(version: version, terminals: [.init(program: nil, folder: "/tmp")])
        let content = DialogContent.otherVersion(service, home: "/", windowVersion: 16)
        #expect(content.title == "Os terminais abertos são de outra versão do Nexo")
        #expect(content.text == "Nenhum programa está rodando.")
        #expect(content.secondary == ending)
        #expect(content.buttons.map(\.title) == ["Sair", "Encerrar e continuar"])
    }

    @MainActor @Test(arguments: Theme.allCases)
    func `every question shows whole in the smallest window`(theme: Theme) {
        Fonts.register()
        let long = "a-program-with-a-long-name-" + String(repeating: "x", count: 30)
        let many = (1...8).map { _ in RunningProgram(id: TerminalID(), program: long, folder: "/tmp/" + long) }
        let version = HelloResponse(version: 4, terminals: many.map { .init(program: $0.program, folder: $0.folder) })
        for content in [
            DialogContent.closing(TerminalID(), program: "npm", folder: "/tmp", home: "/"), .question(.running(many), home: "/"),
            .question(.running(many, chats: [.sample(long, folder: "/tmp/" + long), .sample()]), home: "/"),
            .question(.running([], chats: [.sample()]), home: "/"), .notRemoved(.blocked(.chats(12), name: "feat/" + long)),
            .question(.layoutNotSaved, home: "/"), .question(.textNotSaved, home: "/"), .question(.chatNotSaved, home: "/"),
            .question(.notesNotSaved, home: "/"),
            .question(.silentService, home: "/"),
            .damagedLayout, .otherVersion(version, home: "/"), .otherVersionNotSaved,
        ] {
            let dialog = DialogView(content, theme: theme) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
            dialog.layout()
            #expect(dialog.bounds.contains(dialog.card.frame), "\(content.title)")
            #expect(dialog.title.frame.width >= dialog.title.naturalWidth, "\(content.title)")
            let labels = [dialog.text, dialog.secondary] + [dialog.note].compactMap(\.self)
            for (above, below) in zip(labels, labels.dropFirst()) { #expect(above.frame.maxY <= below.frame.minY) }
            for label in labels {
                // More lines than it may have would be cut.
                let unlimited = TextLabel(label.text, font: label.font, color: label.color, lines: 100)
                unlimited.linePitch = label.linePitch
                unlimited.leadIn = label.leadIn
                if let pitch = label.linePitch {
                    #expect(label.frame.height == CGFloat(unlimited.lineCount(forWidth: label.frame.width)) * pitch, "\(label.text)")
                } else {
                    #expect(label.frame.height == unlimited.height(forWidth: label.frame.width), "\(label.text)")
                }
            }
            if let list = dialog.programList {
                #expect(list.frame.minY >= dialog.text.frame.maxY)
                #expect(list.frame.maxY <= dialog.secondary.frame.minY)
                #expect(list.frame.height > 0)
            }
            for (button, title) in zip(dialog.buttons, dialog.titles) {
                #expect(button.frame.width >= button.label.naturalWidth, "\(title)")
                #expect(button.frame.minY >= labels[labels.count - 1].frame.maxY && button.frame.minX >= 0)
            }
            for (left, right) in zip(dialog.buttons, dialog.buttons.dropFirst()) { #expect(left.frame.maxX < right.frame.minX) }
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct QuitTests {
    /// `claude` in filtros and `npm` in api, both in the foreground, and an idle one in docs.
    private func busyScene() async throws -> (Scene, RestartingService, [FakeProcess]) {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        for (index, folder) in ["filtros", "api", "docs"].enumerated() {
            scene.drawArea(CGRect(x: 100 + CGFloat(index) * 230, y: 100, width: 540, height: 342))
            try #require(await waitUntil { scene.canvas.frameViews.count == index + 1 })
            service.current.shells[index].folder = "/tmp/\(folder)"
        }
        let shells = service.current.shells
        try #require(shells.count == 3)
        shells[0].inForeground = .program(name: "claude", agent: nil)
        shells[1].inForeground = .program(name: "npm", agent: nil)
        return (scene, service, shells)
    }

    @Test func `with nothing running it saves, ends everything and leaves without asking`() async throws {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0], shell = service.current.shells[0]
        shell.emit("last line")
        try #require(await waitUntil { frameView.text.contains("last line") })
        let places = scene.controller.document
        #expect(await scene.controller.quit())
        #expect(scene.canvas.dialog == nil)
        #expect(shell.terminated)
        #expect(service.text(frameView.id) == "last line")
        // The connection closes because it was asked to, and nothing starts again.
        service.crash()
        try await Task.sleep(for: .milliseconds(200))
        #expect(service.current.connections == 0)
        #expect(scene.canvas.notice == nil)

        let reopened = Scene(base: scene.base, connect: service.connect)
        await reopened.controller.start()
        #expect(reopened.controller.document == places)
        #expect(reopened.canvas.frameViews.map(\.frame) == [frameView.frame])
        #expect(reopened.canvas.frameViews.map(\.state.pid) == service.current.shells.map(\.pid))
        #expect(await waitUntil {
            reopened.canvas.frameViews[0].text.contains(/last line\s+── Sessão restaurada  ·  \d\d:\d\d ─/)
        })
        #expect(service.current.shells[0].typed.isEmpty)
        #expect(reopened.canvas.notice == nil)
    }

    enum Choice: CaseIterable { case cancel, esc, x, leaveRunning, endAll }

    @Test(arguments: Choice.allCases)
    func `with something running it asks, and does what the person says`(choice: Choice) async throws {
        let (scene, _, shells) = try await busyScene()
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(dialog.text.text == "Em execução  ·  2 programas")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("claude", "filtros"), ("npm", "api")], by: ==))
        #expect(dialog.secondary.text == "Deixar rodando fecha só a janela. O Nexo se encerra 30 minutos depois que o último programa terminar.")
        #expect(dialog.note?.text == "Encerrar tudo interrompe os programas. Ao reabrir, os terminais voltam com o texto anterior, prontos para novos comandos. Nada roda de novo sozinho.")
        #expect(dialog.titles == ["Cancelar", "Deixar rodando", "Encerrar tudo"])
        // Asking again changes nothing.
        #expect(await scene.controller.quit() == false)
        #expect(scene.canvas.dialog === dialog)
        switch choice {
        case .cancel: scene.click(dialog.buttons[0])
        case .esc: scene.esc()
        case .x: scene.click(dialog.closeButton)
        case .leaveRunning: scene.click(dialog.buttons[1])
        case .endAll: scene.click(dialog.buttons[2])
        }
        #expect(await quitting.value == (choice == .leaveRunning || choice == .endAll))
        #expect(scene.canvas.dialog == nil)
        #expect(shells.allSatisfy { $0.terminated == (choice == .endAll) })
        if choice == .cancel {
            #expect(scene.canvas.frameViews.last?.isFocused == true)
            scene.key("a")
            #expect(await waitUntil { shells[2].typed == "a" })
        }
    }

    @Test func `the keyboard goes through the three buttons in both directions`() async throws {
        let (scene, _, shells) = try await busyScene()
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        func focused() -> Int? { dialog.buttons.firstIndex { scene.window.firstResponder === $0 } }
        #expect(focused() == 0)
        for expected in [1, 2, 0] {
            scene.key("\t", code: 48)
            #expect(focused() == expected)
        }
        for expected in [2, 1] {
            scene.key("\u{19}", .shift, code: 48)
            #expect(focused() == expected)
        }
        scene.key("\r", code: 36)
        #expect(scene.canvas.dialog === dialog)
        scene.key(" ", code: 49)
        #expect(await quitting.value)
        #expect(shells.allSatisfy { !$0.terminated })
    }

    @Test func `a program that starts while the question is open stops everything from ending`() async throws {
        let (scene, _, shells) = try await busyScene()
        let quitting = scene.startQuitting()
        var dialog = try await scene.dialog("Encerrar o Nexo?")
        shells[2].inForeground = .program(name: "vim", agent: nil)
        scene.click(dialog.buttons[2])
        try #require(await waitUntil { scene.canvas.dialog != nil })
        dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(dialog.text.text == "Em execução  ·  3 programas")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("claude", "filtros"), ("npm", "api"), ("vim", "docs")], by: ==))
        #expect(shells.allSatisfy { !$0.terminated })
        scene.click(dialog.buttons[2])
        #expect(await quitting.value)
        #expect(shells.allSatisfy { $0.terminated })
    }

    @Test func `the question about leaving takes the place of the one about closing`() async throws {
        let (scene, _, shells) = try await busyScene()
        let busy = scene.canvas.frameViews[1]
        // The next one covers its X.
        scene.click(at: CGPoint(x: busy.frame.minX + 60, y: 117))
        scene.click(busy.closeButton)
        _ = try await scene.dialog("Fechar este terminal?")
        let quitting = scene.startQuitting()
        _ = try await scene.dialog("Encerrar o Nexo?")
        scene.esc()
        #expect(scene.canvas.dialog == nil)
        #expect(await quitting.value == false)
        #expect(shells.allSatisfy { !$0.terminated })
        // The answer that never came closes nothing.
        #expect(scene.canvas.frameViews.count == 3)
    }

    /// What was moved and resized is what comes back, and the history of the last window does not.
    @Test func `the terminals come back where they were left, with nothing to undo`() async throws {
        let (scene, service, shells) = try await busyScene()
        shells.forEach { $0.inForeground = .shell }
        let ids = scene.canvas.frameViews.map(\.id), first = scene.canvas.frameViews[0]
        // By the header, and then by the left edge.
        scene.drag(from: CGPoint(x: 180, y: 117), to: CGPoint(x: 180, y: 417))
        scene.drag(from: CGPoint(x: 100, y: 600), to: CGPoint(x: 140, y: 600))
        let place = CGRect(x: 140, y: 400, width: 500, height: 342)
        #expect(first.frame == place)
        #expect(await scene.controller.quit())
        service.crash()

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        #expect(Set(again.canvas.frameViews.map(\.id)) == Set(ids) && again.canvas.frameViews.count == 3)
        #expect(again.canvas.frameView(first.id)?.frame == place)
        #expect(again.canvas.frameView(first.id)?.state.grid == TerminalFrameView.grid(for: place.size))
        let canvas = try #require(again.window.controller)
        #expect(!canvas.canUndoLayout && !canvas.canRedoLayout)
        canvas.undoLayout()
        #expect(again.canvas.frameView(first.id)?.frame == place && again.canvas.frameViews.count == 3)
    }

    enum Unfinished: CaseIterable { case move, resize, lasso, selection }

    /// The gesture ends there, without changing anything, and what is on the canvas is what is saved.
    @Test(arguments: Unfinished.allCases, [true, false])
    func `a selection or a gesture halfway through does not hold the exit`(unfinished: Unfinished, isBusy: Bool) async throws {
        let (scene, _, shells) = try await busyScene()
        if !isBusy { shells.forEach { $0.inForeground = .shell } }
        let frames = scene.canvas.frameViews, places = frames.map(\.frame)
        switch unfinished {
        case .move:
            scene.mouse(.leftMouseDown, 180, 117)
            scene.mouse(.leftMouseDragged, 230, 217)
            #expect(frames[0].frame != places[0])
        case .resize:
            scene.mouse(.leftMouseDown, 100, 300)
            scene.mouse(.leftMouseDragged, 160, 300)
            #expect(frames[0].frame != places[0])
        case .lasso:
            scene.mouse(.leftMouseDown, 110, 700)
            scene.mouse(.leftMouseDragged, 400, 300)
        case .selection:
            scene.canvas.arrange.onSelect?([frames[0].elementID, frames[1].elementID])
        }
        let quitting = scene.startQuitting()
        if isBusy {
            let dialog = try await scene.dialog("Encerrar o Nexo?")
            #expect(dialog.cancelButton.isAccessibilityFocused())
            scene.esc()
            #expect(await quitting.value == false)
            #expect(scene.canvas.dialog == nil && scene.canvas.arrange.previousPlaces.isEmpty)
            let selected = Set(frames.filter(\.isSelected).map(\.id))
            #expect(selected == (unfinished == .selection ? [frames[0].id, frames[1].id] : []))
            #expect(try await scene.startQuittingAndEndAll())
        } else {
            #expect(await quitting.value)
        }
        #expect(shells.allSatisfy { $0.terminated })
        // The late release of the button changes nothing.
        scene.mouse(.leftMouseUp, 230, 217)
        #expect(frames.map(\.frame) == places)
        guard case .current(let saved) = scene.layoutFile.read() else { return try #require(Bool(false), "no layout") }
        #expect(Set(saved.nodes.map { TerminalID($0.id) }) == Set(frames.map(\.id)) && saved.nodes.count == 3)
        for (frame, place) in zip(frames, places) {
            #expect(saved.nodes.first { $0.id == frame.id.value }?.frame == place)
        }
    }

    enum Cover: CaseIterable { case question, loading, folderPanel }

    @Test(arguments: Cover.allCases)
    func `⌘W does not reach the enlarged terminal while something covers it`(cover: Cover) async throws {
        let (scene, _, shells) = try await busyScene()
        let idle = scene.canvas.frameViews[2], id = idle.id
        scene.click(idle.enlargeButton)
        try #require(scene.canvas.enlarged === idle)
        let item = try #require(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.items.first)
        #expect(scene.window.validateMenuItem(item))

        var quitting: Task<Bool, Never>?
        switch cover {
        case .question:
            quitting = scene.startQuitting()
            _ = try await scene.dialog("Encerrar o Nexo?")
        case .loading: scene.canvas.show(loading: LoadingView(project: "app-pedidos", progress: 0, theme: .light))
        case .folderPanel: scene.window.folderPanel = NSPanel()
        }
        #expect(!scene.window.validateMenuItem(item))
        scene.window.closeTerminal(nil)
        // Time for a request that should not exist to arrive.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!shells[2].terminated)
        #expect(scene.canvas.enlarged === idle && scene.canvas.frameViews.count == 3)

        switch cover {
        case .question:
            scene.canvas.dialog.map { scene.click($0.buttons[0]) }
            #expect(await quitting?.value == false)
        case .loading: scene.canvas.show(loading: nil)
        case .folderPanel: scene.window.folderPanel = nil
        }
        #expect(scene.window.validateMenuItem(item))
        scene.window.closeTerminal(nil)
        #expect(await waitUntil { shells[2].terminated && scene.canvas.frameView(id) == nil })
        #expect(!shells[0].terminated && !shells[1].terminated)
    }

    // MARK: Ways to leave

    @Test func `the red button asks to leave, and the window stays`() throws {
        let scene = Scene()
        var asked = 0
        scene.window.onClose = { asked += 1 }
        scene.window.orderFront(nil)
        // `performClick` and `performClose` wait in a loop of their own, which also stops the one of the tests: the process
        // ends there, as if every test had passed.
        let button = try #require(scene.window.standardWindowButton(.closeButton))
        #expect(button.sendAction(button.action, to: button.target))
        #expect(asked == 1)
        #expect(scene.window.isVisible)
        scene.window.orderOut(nil)
    }

    @Test func `the app says no until it may leave, and then asks again`() async throws {
        let (scene, _, shells) = try await busyScene()
        let delegate = NexoApp.AppDelegate()
        var terminations = 0
        delegate.controller = scene.controller
        delegate.terminate = { terminations += 1 }
        #expect(delegate.reply(systemExit: false) {} == .terminateCancel)
        scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[0])
        try await Task.sleep(for: .milliseconds(50))
        #expect(terminations == 0)

        #expect(delegate.reply(systemExit: false) {} == .terminateCancel)
        scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[2])
        #expect(await waitUntil { terminations == 1 })
        #expect(delegate.reply(systemExit: false) {} == .terminateNow)
        #expect(shells.allSatisfy { $0.terminated })
    }

    @Test func `the question comes to the front of the other apps`() async throws {
        let (scene, _, shells) = try await busyScene()
        var hadQuestion: [Bool] = []
        scene.controller.environment.activate = { hadQuestion.append(scene.canvas.dialog != nil) }
        let quitting = scene.startQuitting()
        scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[0])
        #expect(await quitting.value == false)
        // Once, before the question shows.
        #expect(hadQuestion == [false])
        #expect(scene.window.actions == [.comeToFront])

        // Without a question the window stays where it is.
        shells.forEach { $0.inForeground = .shell }
        #expect(await scene.controller.quit())
        #expect(hadQuestion.count == 1 && scene.window.actions == [.comeToFront])
    }

    @Test func `the Mac shutting down is told apart from the person quitting`() {
        func event(_ reason: Int?, asParameter: Bool = false, id: AEEventID = kAEQuitApplication) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: kCoreEventClass, eventID: id, targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
            )
            if let reason {
                let value = NSAppleEventDescriptor(typeCode: OSType(reason)), key = AEKeyword(kAEQuitReason)
                if asParameter { event.setParam(value, forKeyword: key) } else { event.setAttribute(value, forKeyword: key) }
            }
            return event
        }
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown] {
            #expect(NexoApp.isSystemExit(event(Int(reason))))
            #expect(NexoApp.isSystemExit(event(Int(reason), asParameter: true)))
        }
        #expect(!NexoApp.isSystemExit(nil))
        #expect(!NexoApp.isSystemExit(event(nil)))
        #expect(!NexoApp.isSystemExit(event(Int(kAEShutDown), id: kAEOpenDocuments)))
    }

    @Test func `when the Mac shuts down it saves and leaves without asking`() async throws {
        let (scene, service, shells) = try await busyScene()
        let ids = scene.canvas.frameViews.map(\.id)
        shells[1].emit("last line")
        try #require(await waitUntil { scene.canvas.frameView(ids[1])?.text.contains("last line") == true })
        // One question was already open.
        let quitting = scene.startQuitting()
        _ = try await scene.dialog("Encerrar o Nexo?")
        let delegate = NexoApp.AppDelegate()
        var ready = false
        delegate.controller = scene.controller
        delegate.terminate = { Issue.record("macOS is the one waiting") }
        #expect(delegate.reply(systemExit: true) { ready = true } == .terminateLater)
        #expect(await waitUntil { ready })
        #expect(scene.canvas.dialog == nil)
        #expect(await quitting.value == false)
        #expect(shells.allSatisfy { $0.terminated })
        #expect(service.text(ids[1]) == "last line")
        #expect(service.listed.count == 3)
    }

    @Test func `a silent service does not hold the Mac for more than 3 seconds`() async throws {
        let (scene, service, shells) = try await busyScene()
        service.isMute = true
        let limit = scene.controller.environment.systemExitLimit, start = ContinuousClock.now
        // On a slow machine this wakes up as late as the timer of the app. What is left is the time the app takes, without
        // the time the Mac is asleep.
        let alarm = Task.detached {
            try? await Task.sleep(until: start + limit, clock: .continuous)
            return await MainActor.run { SuspendingClock.now }
        }
        #expect(await scene.controller.quit(systemExit: true))
        let end = SuspendingClock.now
        #expect(limit + (end - (await alarm.value)) < .seconds(3))
        #expect(scene.canvas.dialog == nil)
        #expect(shells.allSatisfy { !$0.terminated })
    }

    // MARK: Failures

    @Test func `a silent service is told after the wait, and the person decides`() async throws {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        // What is typed waits for the first snapshot, and a mute service loses it.
        service.current.shells[0].emit("ready")
        try #require(await waitUntil { scene.canvas.frameViews[0].text.contains("ready") })
        // Not before: a slow machine may need more than this to connect.
        scene.controller.environment.timeout = .seconds(1)
        for leaves in [false, true] {
            service.isMute = true
            let quitting = scene.startQuitting()
            let dialog = try await scene.dialog("O serviço do Nexo não respondeu")
            #expect(dialog.text.text == "Os terminais podem continuar rodando.")
            #expect(dialog.titles == ["Voltar", "Sair assim mesmo"])
            scene.click(dialog.buttons[leaves ? 1 : 0])
            #expect(await quitting.value == leaves)
            #expect(scene.canvas.dialog == nil && scene.canvas.frameViews.count == 1)
            guard !leaves else { break }
            // The window goes on as before.
            service.isMute = false
            scene.key("a")
            #expect(await waitUntil { service.current.shells[0].typed == "a" })
        }
        #expect(!service.current.shells[0].terminated)
    }

    @Test(arguments: RestartingService.Stall.allCases, [false, true])
    func `after the person stays, a service that answers again ends nothing`(
        stall: RestartingService.Stall, isRunning: Bool
    ) async throws {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let shell = service.current.shells[0]
        shell.emit("ready")
        try #require(await waitUntil { scene.canvas.frameViews[0].text.contains("ready") })

        // Only the request that stalls has little time. A slow machine may need more for the others.
        func stallService() {
            service.stall = stall
            scene.controller.environment.timeout = .seconds(1)
        }
        if isRunning { shell.inForeground = .program(name: "npm", agent: nil) } else { stallService() }
        let quitting = scene.startQuitting()
        if isRunning {
            let dialog = try await scene.dialog("Encerrar o Nexo?")
            stallService()
            scene.click(dialog.buttons[2])
        }
        scene.click(try await scene.dialog("O serviço do Nexo não respondeu").buttons[0])
        #expect(await quitting.value == false)
        service.stall = nil
        // It arrives after everything that was waiting.
        scene.key("a")
        _ = await waitUntil(.seconds(10)) { shell.typed == "a" || shell.terminated }
        try #require(!shell.terminated)
        #expect(shell.typed == "a")
        #expect(service.current.shells.count == 1 && scene.canvas.frameViews.map(\.state.pid) == [shell.pid])
        #expect(scene.canvas.notice == nil)

        scene.controller.environment.timeout = .seconds(60)
        let again = scene.startQuitting()
        if isRunning { scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[2]) }
        #expect(await again.value)
        #expect(shell.terminated)
    }

    @Test func `quitting while it connects waits for the service`() async throws {
        let service = RestartingService()
        service.isDown = true
        let scene = Scene(connect: service.connect)
        let start = Task { await scene.controller.start() }
        let quitting = scene.startQuitting()
        try await Task.sleep(for: .milliseconds(100))
        #expect(scene.canvas.dialog == nil)
        service.isDown = false
        #expect(await quitting.value)
        await start.value
        #expect(service.services.count == 1 && scene.canvas.dialog == nil)
    }

    private func holdDataCheck(_ scene: Scene, clock: ManualClock) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        let open = scene.controller.environment.openData
        scene.controller.environment.silenceClock = clock
        scene.controller.environment.openData = { base, version, willCapture in
            _ = gate.wait(timeout: .now() + .seconds(30))
            return try open(base, version, willCapture)
        }
        return gate
    }

    @Test func `quitting during the data check still asks about running programs`() async throws {
        let (first, service, shells) = try await busyScene()
        first.controller.shutDown()
        let scene = Scene(base: first.base, connect: service.connect)
        let clock = ManualClock(), gate = holdDataCheck(scene, clock: clock)
        defer { gate.signal() }
        let start = Task { await scene.controller.start() }
        let quitting = scene.startQuitting()
        try #require(await waitUntil { clock.waits == [.seconds(60)] })
        #expect(scene.canvas.toolbar.isHidden && !scene.canvas.takesCommands)
        #expect(await scene.controller.quit() == false)
        gate.signal()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("claude", "filtros"), ("npm", "api")], by: ==))
        scene.click(dialog.cancelButton)
        #expect(await quitting.value == false)
        await start.value
        #expect(shells.allSatisfy { !$0.terminated })
        scene.controller.shutDown()
    }

    @Test func `system exit does not wait for the data check`() async throws {
        let scene = Scene(), gate = holdDataCheck(scene, clock: ManualClock())
        defer { gate.signal() }
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.isOpeningData })
        for action in [#selector(CanvasWindow.openFolder), #selector(CanvasWindow.toggleWorktreePanel)] {
            #expect(!scene.window.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        #expect(await scene.controller.quit(systemExit: true))
        gate.signal()
        await start.value
        #expect(scene.service.connections == 0 && scene.canvas.dialog == nil)
        scene.controller.shutDown()
    }

    @Test(arguments: [true, false])
    func `a slow data check gives a choice before the service is contacted`(leave: Bool) async throws {
        let scene = Scene(), clock = ManualClock(), gate = holdDataCheck(scene, clock: clock)
        defer { gate.signal() }
        let start = Task { await scene.controller.start() }
        let quitting = scene.startQuitting()
        try #require(await waitUntil { clock.waits == [.seconds(60)] })
        clock.advance(by: .seconds(60))
        let dialog = try await scene.dialog("O serviço do Nexo não respondeu")
        gate.signal()
        try #require(await waitUntil { FileManager.default.fileExists(atPath: scene.base.appending(path: "data-version.json").path) })
        #expect(scene.service.connections == 0 && scene.canvas.dialog === dialog)
        scene.click(dialog.buttons[leave ? 1 : 0])
        #expect(await quitting.value == leave)
        await start.value
        #expect(scene.service.connections == (leave ? 0 : 1))
        scene.controller.shutDown()
    }

    @Test func `cancelling a timed out quit keeps the data question`() async throws {
        let scene = Scene(), clock = ManualClock()
        scene.controller.environment.openData = { _, _, _ in throw DataStore.Problem.unreadable }
        let gate = holdDataCheck(scene, clock: clock)
        defer { gate.signal() }
        let start = Task { await scene.controller.start() }
        let firstQuit = scene.startQuitting()
        try #require(await waitUntil { clock.waits == [.seconds(60)] })
        clock.advance(by: .seconds(60))
        scene.click(try await scene.dialog("O serviço do Nexo não respondeu").cancelButton)
        #expect(await firstQuit.value == false)

        let quitting = scene.startQuitting()
        try #require(await waitUntil { clock.waits == [.seconds(60)] })
        clock.advance(by: .seconds(60))
        let leaving = try await scene.dialog("O serviço do Nexo não respondeu")
        gate.signal()
        try #require(await waitUntil { scene.controller.isOpeningPaused })
        #expect(scene.canvas.dialog === leaving)
        scene.click(leaving.cancelButton)
        #expect(await quitting.value == false)
        _ = try await scene.dialog("Não foi possível abrir os dados do Nexo")
        scene.controller.environment.timeout = .zero
        #expect(await scene.controller.quit())
        await start.value
        #expect(scene.canvas.dialog == nil && scene.service.connections == 0)
        scene.controller.shutDown()
    }

    @Test func `quitting while it connects to nobody ends in the question`() async throws {
        let service = RestartingService()
        service.isDown = true
        let scene = Scene(timeout: .milliseconds(500), connect: service.connect)
        let start = Task { await scene.controller.start() }
        let quitting = scene.startQuitting()
        scene.click(try await scene.dialog("O serviço do Nexo não respondeu").buttons[1])
        #expect(await quitting.value)
        await start.value
    }

    @Test func `without a service it saves the layout and leaves without asking`() async throws {
        let service = RestartingService()
        service.isDown = true
        let scene = Scene(timeout: .milliseconds(200), connect: service.connect)
        let document = CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: UUID(), frame: CGRect(x: 200, y: 150, width: 540, height: 342)),
        ])
        try scene.layoutFile.write(document)
        // One damaged place, so that there is something to save.
        let text = try String(contentsOf: scene.json, encoding: .utf8)
        try text.replacing("\"nodes\" : [", with: "\"nodes\" : [ {},").write(to: scene.json, atomically: true, encoding: .utf8)
        await scene.controller.start()
        _ = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(await scene.controller.quit())
        #expect(scene.canvas.dialog == nil)
        #expect(scene.layoutFile.read() == .current(document))
    }

    enum Unsaved: CaseIterable { case layout, session }

    @Test(arguments: Unsaved.allCases)
    func `what cannot be saved is told in use, and holds the exit until it can`(what: Unsaved) async throws {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        for x in [100, 560] as [CGFloat] {
            scene.drawArea(CGRect(x: x, y: 100, width: 540, height: 342))
            try #require(await waitUntil { scene.canvas.frameViews.last?.frame.minX == x })
        }
        let ids = scene.canvas.frameViews.map(\.id), shells = service.current.shells
        try #require(await waitUntil { ids.allSatisfy { service.text($0) == "" } && service.listed.count == 2 })
        let locked = what == .layout ? [scene.folder.path] : [service.folder.path, service.folder.path + "/text"]
        locked.forEach { chmod($0, 0o500) }

        let title: String, secondary: String
        if what == .layout {
            scene.mouse(.leftMouseDown, 110, 110)
            scene.mouse(.leftMouseUp, 110, 110)
            #expect(try await scene.notice("Não foi possível salvar o layout neste Mac.").button?.label.text == "Tentar de novo")
            (title, secondary) = ("Não foi possível salvar o layout", "Libere espaço e tente salvar as posições de novo.")
        } else {
            shells[0].emit("important")
            try #require(await waitUntil { scene.canvas.frameView(ids[0])?.text.contains("important") == true })
            (title, secondary) = ("Não foi possível salvar o texto dos terminais", "Libere espaço e tente de novo.")
        }
        for goesBack in [true, false] {
            let quitting = scene.startQuitting()
            let dialog = try await scene.dialog(title)
            #expect(dialog.text.text == "Os terminais continuam ativos no Mac.")
            #expect(dialog.secondary.text == secondary)
            #expect(dialog.note?.text == "Ao sair sem salvar, o que mudou desde a última gravação se perde.")
            #expect(dialog.titles == ["Voltar", "Sair sem salvar", "Tentar de novo"])
            #expect(scene.window.firstResponder === dialog.buttons[0])
            #expect(shells.allSatisfy { !$0.terminated })
            if goesBack {
                scene.click(dialog.buttons[0])
                #expect(await quitting.value == false)
                if what == .session {
                    let notice = try await scene.notice("Não foi possível salvar o texto dos terminais neste Mac.")
                    #expect(notice.button == nil)
                }
                continue
            }
            // Still locked, it asks once more.
            scene.click(dialog.buttons[2])
            try #require(await waitUntil { scene.canvas.dialog != nil && scene.canvas.dialog !== dialog })
            locked.forEach { chmod($0, 0o700) }
            scene.window.layoutIfNeeded()
            scene.click(try #require(scene.canvas.dialog).buttons[2])
            #expect(await quitting.value)
        }
        #expect(shells.allSatisfy { $0.terminated })
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
        #expect(service.listed.count == 2)
        #expect(service.text(ids[0]) == (what == .layout ? "" : "important"))
    }

    @Test(arguments: Unsaved.allCases)
    func `leaving without saving ends everything and keeps what was on the disk`(what: Unsaved) async throws {
        let service = RestartingService()
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        for x in [100, 560] as [CGFloat] {
            scene.drawArea(CGRect(x: x, y: 100, width: 540, height: 342))
            try #require(await waitUntil { scene.canvas.frameViews.last?.frame.minX == x })
        }
        let ids = scene.canvas.frameViews.map(\.id), shells = service.current.shells
        try #require(await waitUntil { ids.allSatisfy { service.text($0) == "" } && service.listed.count == 2 })
        let before = try Data(contentsOf: scene.json)
        let locked = what == .layout ? [scene.folder.path] : [service.folder.path, service.folder.path + "/text"]
        locked.forEach { chmod($0, 0o500) }
        shells[0].emit("to lose")
        try #require(await waitUntil { scene.canvas.frameView(ids[0])?.text.contains("to lose") == true })
        if what == .layout {
            scene.mouse(.leftMouseDown, 110, 110)
            scene.mouse(.leftMouseUp, 110, 110)
        }
        let quitting = scene.startQuitting()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        #expect(await quitting.value)
        locked.forEach { chmod($0, 0o700) }
        scene.controller.shutDown()
        #expect(shells.allSatisfy { $0.terminated })
        #expect(try Data(contentsOf: scene.json) == before)
        #expect(service.text(ids[0]) == "")
    }
}
