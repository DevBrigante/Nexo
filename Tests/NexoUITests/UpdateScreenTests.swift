import AppKit
import NexoCanvas
import NexoProtocol
@testable import NexoUI
import NexoUpdate
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct UpdateScreenTests {
    private let notes = """
    A busca ficou mais rápida em projetos grandes.
    O painel de worktrees mostra as ações na própria linha, com o nome da pasta e a branch.
    A pergunta de sair mostra todos os programas em execução.
    """
    private var long: String { notes + "\nO mapa acompanha a janela ao mudar de tamanho.\nCorreções no teclado e no VoiceOver." }
    private var package: UpdateFlow.Package { .init(release: UpdateRelease(version: "1.2")!, id: UUID()) }

    private func found(_ notes: String) -> UpdateFlow.State {
        .found(.init(release: UpdateRelease(version: "1.2", notes: notes)!))
    }

    private func loss(_ count: Int, _ branches: [String]) -> UpdateFlow.State {
        let programs = (0..<count).map { index in
            RunningProgram(id: TerminalID(), program: ["Claude Code", "Codex", "Antigravity"][index % 3],
                           folder: index == 2 ? "/timeout" : "/filtros")
        }
        let conflicts = branches.map { UpdateLoss.Conflict(project: UUID(), branch: $0, choices: [Data([1]): .target]) }
        return .confirm(package, UpdateLoss(programs: programs, conflicts: conflicts))
    }

    private func content(_ state: UpdateFlow.State, busy: Bool = false) throws -> DialogContent {
        try #require(DialogContent.update(state, current: "1.1", folder: "Aplicativos", home: "/", busy: busy))
    }

    @Test(arguments: Theme.allCases)
    func `every update question fits with its text and both buttons visible`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let offer = UpdateFlow.Offer(release: package.release)
        let retry = ["Agora não", "Tentar de novo"], later = ["Depois", "Atualizar"]
        let stop = ["Depois", "Encerrar tudo e atualizar"]
        // The last two are how tall the card is, in a window of the usual height and in a low one.
        let cases: [(UpdateFlow.State, Bool, String, String, [String], CGFloat, CGFloat)] = [
            (.ask, false, "Buscar atualizações automaticamente?", "Para isso, o Nexo acessa a internet.",
             ["Só pelo menu", "Buscar automaticamente"], 232, 201),
            (found(notes), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 363, 316),
            (found(long), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 420, 369),
            (found(""), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 252, 219),
            (found(notes), true, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 392, 341),
            (loss(3, []), false, "Encerrar tudo e atualizar?", "Em execução  ·  3 programas", stop, 368, 320),
            (loss(0, ["filtros"]), false, "Descartar e atualizar?", "Há conflitos sem salvar em filtros.",
             ["Depois", "Descartar e atualizar"], 252, 219),
            (loss(3, ["filtros"]), false, "Encerrar tudo e atualizar?", "Em execução  ·  3 programas", stop, 397, 345),
            (.details(offer, .interrupted), false, "O download foi interrompido", "O Nexo continua na versão 1.1.", retry, 203, 176),
            (.details(offer, .badPackage), false, "O pacote não passou na conferência",
             "Nada foi instalado. O Nexo continua na versão 1.1.", retry, 203, 176),
            (.details(offer, .noSpace), false, "Falta espaço para atualizar", "O Nexo continua na versão 1.1.", retry, 203, 176),
            (.details(offer, .noAccess), false, "Sem permissão para atualizar o Nexo", "O Nexo continua na versão 1.1.", retry, 223, 194),
            (.details(offer, .installation), false, "O Nexo 1.2 não foi instalado", "O Nexo continua na versão 1.1.", retry, 203, 176),
            (.notSaved(package, noSpace: true), false, "Não foi possível salvar os terminais",
             "A atualização parou, e nada foi encerrado.", ["Voltar", "Tentar de novo"], 203, 176),
            (.chatNotSaved(package, noSpace: false), false, "Não foi possível salvar os chats",
             "A atualização parou, e nada foi encerrado.", ["Voltar", "Tentar de novo"], 203, 176),
        ]
        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            let isLow = size == Metrics.minWindow, margin: CGFloat = isLow ? 24 : 28, width: CGFloat = isLow ? 490 : 539
            for (state, busy, title, text, buttons, regular, low) in cases {
                let height = isLow ? low : regular
                var answer: Int?
                let view = DialogView(try content(state, busy: busy), theme: theme) { answer = $0 }
                scene.canvas.show(dialog: view)
                scene.window.layoutIfNeeded()
                #expect(view.title.text == title && view.text.text == text && view.titles == buttons)
                #expect(view.title.color == Tokens.of(theme).text.ns && view.title.font.pointSize == (isLow ? 19 : 23))
                #expect(view.card.frame.width == width && abs(view.card.frame.height - height) <= 1, "\(title) \(view.card.frame)")
                #expect(view.bounds.contains(view.card.frame))
                #expect(view.text.frame.minX == margin && view.title.frame.minX == margin)
                #expect(view.confirmButton.frame.maxX == width - margin && view.confirmButton.frame.height == (isLow ? 34 : 42))
                #expect(view.confirmButton.frame.maxY == view.card.bounds.height - margin)
                #expect(view.cancelButton.frame.maxX + 10 == view.confirmButton.frame.minX)
                let parts: [NSView?] = [view.text, view.scrollArea, view.warning, view.secondary, view.note, view.busyHint, view.cancelButton]
                let visible = parts.compactMap { $0 }
                for (first, next) in zip(visible, visible.dropFirst()) { #expect(first.frame.maxY <= next.frame.minY) }
                if case .found(let offer) = state {
                    #expect((view.releaseNotes == nil) == offer.release.notes.isEmpty)
                    #expect((view.releaseNotes?.canScroll == true) == (offer.release.notes == long))
                    #expect(view.note?.text == "Se ele não abrir de novo, abra pela pasta Aplicativos.")
                    #expect(view.busyHint?.text == (busy ? "Há programas rodando. O Nexo pergunta antes de encerrar." : nil))
                }
                if let list = view.programList {
                    #expect(list.frame.minY == (isLow ? 80 : 93) && list.frame.height == (isLow ? 75 : 84))
                    #expect(list.items.map(\.folder) == ["filtros", "filtros", "timeout"])
                    #expect(list.rows.first?.folderArea.frame.minX == (isLow ? 150 : 165))
                }
                #expect(scene.window.firstResponder === view.cancelButton)
                scene.key("\t", code: 48)
                #expect(scene.window.firstResponder === view.confirmButton)
                if size == Metrics.window { scene.esc() } else { scene.click(view.closeButton) }
                #expect(answer == 0)
                scene.canvas.show(dialog: nil)
            }
        }
    }

    @Test(arguments: Theme.allCases)
    func `the keyboard visits and scrolls notes and every running program`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        scene.window.setContentSize(Metrics.minWindow)
        for state in [found(long), loss(15, []), loss(15, ["filtros", "timeout"])] {
            let view = DialogView(try content(state), theme: theme) { _ in }
            scene.canvas.show(dialog: view)
            scene.window.layoutIfNeeded()
            let list = try #require(view.scrollArea)
            #expect(list.canScroll && list.showsBottomFade && !list.showsTopFade)
            #expect(view.card.bounds.contains(view.confirmButton.frame))
            if let programs = view.programList {
                #expect(programs.rows.count == 15)
                #expect(programs.rows.last?.accessibilityValue() as? String == "Antigravity, filtros")
                if let warning = view.warning {
                    #expect(warning.text == "Também se perdem as escolhas nos conflitos de filtros e timeout.")
                }
            } else {
                let labels = list.documentView.subviews.compactMap { $0.accessibilityValue() as? String }
                #expect(labels.joined(separator: "\n") == long)
                #expect(list.scrollView.accessibilityLabel() == "Novidades")
            }
            scene.key("\t", [.shift], code: 48)
            #expect(scene.window.firstResponder === list)
            scene.key(Direction.down.key, [.function, .numericPad], code: 125)
            #expect(list.scrollOffset > 0 && list.showsTopFade)
            scene.key(String(UnicodeScalar(NSEndFunctionKey)!), [.function], code: 119)
            #expect(!list.showsBottomFade && list.scrollOffset == list.maxScrollOffset)
            scene.key(Direction.up.key, [.function, .numericPad], code: 126)
            #expect(list.showsBottomFade)
            scene.key("\t", code: 48)
            #expect(scene.window.firstResponder === view.cancelButton)
            scene.canvas.show(dialog: nil)
        }
        #expect(try content(loss(0, ["filtros", "timeout"])).text == "Há conflitos sem salvar em filtros e timeout.")
    }

    @Test(arguments: Theme.allCases)
    func `update notices and saving use the canvas geometry and theme`(theme: Theme) throws {
        let scene = Scene(), tokens = Tokens.of(theme)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let cases: [(UpdateNotice, String, String?, ColorValue)] = [
            (.searching, "Buscando atualizações…", "Cancelar", tokens.text),
            (.none("1.1"), "O Nexo já está na versão mais nova, a 1.1.", nil, tokens.success),
            (.offline, "Não foi possível buscar atualizações. Confira a internet.", nil, tokens.error),
            (.available("1.2"), "O Nexo 1.2 está disponível.", "Atualizar…", tokens.text),
            (.downloading("1.2", received: 7_000_000, total: 18_000_000),
             "Baixando o Nexo 1.2…  7 de 18 MB", "Cancelar", tokens.text),
            (.checking("1.2"), "Conferindo o Nexo 1.2…", "Cancelar", tokens.text),
            (.ready("1.2"), "O Nexo 1.2 está pronto para instalar.", "Atualizar…", tokens.text),
            (.done("1.2"), "O Nexo foi atualizado para a versão 1.2.", nil, tokens.success),
            (.problem("1.2", installing: false), "Não foi possível preparar o Nexo 1.2.", "Ver detalhes", tokens.error),
        ]
        // In the middle of the desk, which has the rail beside it only in a wide window.
        for (size, middle, end) in [
            (Metrics.window, 600, 746), (Metrics.minWindow, 320, 456),
        ] as [(CGSize, CGFloat, CGFloat)] {
            scene.window.setContentSize(size)
            for (state, text, action, color) in cases {
                scene.canvas.show(notice: .update(state))
                scene.window.layoutIfNeeded()
                let view = try #require(scene.canvas.notice)
                #expect(view.text.text == text && view.button?.label.text == action)
                #expect(view.tint == color && view.text.color == tokens.text.ns && view.text.font.pointSize == 15)
                #expect(view.text.frame.width == view.text.naturalWidth, "\(text) \(view.frame)")
                #expect(abs(view.frame.midX - middle) <= 1)
                #expect(view.frame.height == 52 && view.frame.maxY == end)
            }
            scene.canvas.show(notice: nil)
        }
        scene.window.setContentSize(Metrics.window)
        let saving = LoadingView.savingUpdate(theme: theme)
        scene.canvas.show(loading: saving)
        scene.window.layoutIfNeeded()
        #expect(saving.title.text == "Preparando a atualização" && saving.subtitle.text == "Salvando os terminais…")
        #expect(saving.title.color == tokens.text.ns && saving.subtitle.color == tokens.secondary.ns)
        #expect(saving.frame == scene.canvas.desk)
        #expect(saving.subviews.contains { $0.frame == CGRect(x: 343, y: 342, width: 322, height: 8) })
        #expect(scene.canvas.accessibilityChildren()?.first as? LoadingView === saving)
    }
}
