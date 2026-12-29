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
        let cases: [(UpdateFlow.State, Bool, String, String, [String], CGFloat)] = [
            (.ask, false, "Buscar atualizações automaticamente?", "Para isso, o Nexo acessa a internet.",
             ["Só pelo menu", "Buscar automaticamente"], 258),
            (found(notes), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 366),
            (found(long), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 418),
            (found(""), false, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 270),
            (found(notes), true, "Nexo 1.2 disponível", "Você usa a versão 1.1.", later, 392),
            (loss(3, []), false, "Encerrar tudo e atualizar?", "Em execução  ·  3 programas", stop, 366),
            (loss(0, ["filtros"]), false, "Descartar e atualizar?", "Há conflitos sem salvar em filtros.",
             ["Depois", "Descartar e atualizar"], 274),
            (loss(3, ["filtros"]), false, "Encerrar tudo e atualizar?", "Em execução  ·  3 programas", stop, 396),
            (.details(offer, .interrupted), false, "O download foi interrompido", "O Nexo continua na versão 1.1.", retry, 258),
            (.details(offer, .badPackage), false, "O pacote não passou na conferência",
             "Nada foi instalado. O Nexo continua na versão 1.1.", retry, 258),
            (.details(offer, .noSpace), false, "Falta espaço para atualizar", "O Nexo continua na versão 1.1.", retry, 258),
            (.details(offer, .noAccess), false, "Sem permissão para atualizar o Nexo", "O Nexo continua na versão 1.1.", retry, 258),
            (.details(offer, .installation), false, "O Nexo 1.2 não foi instalado", "O Nexo continua na versão 1.1.", retry, 258),
            (.notSaved(package, noSpace: true), false, "Não foi possível salvar os terminais",
             "A atualização parou, e nada foi encerrado.", ["Voltar", "Tentar de novo"], 258),
        ]
        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            for (state, busy, title, text, buttons, height) in cases {
                var answer: Int?
                let view = DialogView(try content(state, busy: busy), theme: theme) { answer = $0 }
                scene.canvas.show(dialog: view)
                scene.window.layoutIfNeeded()
                #expect(view.title.text == title && view.text.text == text && view.titles == buttons)
                #expect(view.title.color == Tokens.of(theme).text.ns && view.title.font.pointSize == 18)
                #expect(view.card.frame.width == 490 && abs(view.card.frame.height - height) <= 1, "\(title) \(view.card.frame)")
                #expect(view.bounds.contains(view.card.frame))
                #expect(view.text.frame.minX == 23 && view.title.frame.minX == 22)
                #expect(view.confirmButton.frame.maxX == 465 && view.confirmButton.frame.height == 32)
                #expect(view.confirmButton.frame.maxY == view.card.bounds.height - 33)
                #expect(view.cancelButton.frame.maxX + 12 == view.confirmButton.frame.minX)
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
                    #expect(list.frame.minY == 102 && list.frame.height == 75)
                    #expect(list.items.map(\.folder) == ["filtros", "filtros", "timeout"])
                    #expect(list.rows.first?.folderArea.frame.minX == 150)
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
        let cases: [(UpdateNotice, String, String?, CGFloat, NSColor)] = [
            (.searching, "Buscando atualizações…", "Cancelar", 321.2, tokens.text.ns),
            (.none("1.1"), "O Nexo já está na versão mais nova, a 1.1.", nil, 290, tokens.success.ns),
            (.offline, "Não foi possível buscar atualizações. Confira a internet.", nil, 381, tokens.error.ns),
            (.available("1.2"), "O Nexo 1.2 está disponível.", "Atualizar…", 375.2, tokens.text.ns),
            (.downloading("1.2", received: 7_000_000, total: 18_000_000),
             "Baixando o Nexo 1.2…  7 de 18 MB", "Cancelar", 397.2, tokens.text.ns),
            (.checking("1.2"), "Conferindo o Nexo 1.2…", "Cancelar", 321.2, tokens.text.ns),
            (.ready("1.2"), "O Nexo 1.2 está pronto para instalar.", "Atualizar…", 451.2, tokens.text.ns),
            (.done("1.2"), "O Nexo foi atualizado para a versão 1.2.", nil, 279, tokens.success.ns),
            (.problem("1.2", installing: false), "Não foi possível preparar o Nexo 1.2.", "Ver detalhes", 467.2, tokens.error.ns),
        ]
        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            for (state, text, action, width, color) in cases {
                scene.canvas.show(notice: .update(state))
                scene.window.layoutIfNeeded()
                let view = try #require(scene.canvas.notice)
                #expect(view.text.text == text && view.button?.label.text == action)
                #expect(view.text.color == color && view.text.font.pointSize == 13)
                #expect(abs(view.frame.width - width) <= 2, "\(text) \(view.frame)")
                #expect(abs(view.frame.midX - size.width / 2) <= 1)
                #expect(view.frame.height == 46 && view.frame.maxY == size.height - 80)
            }
            scene.canvas.show(notice: nil)
        }
        scene.window.setContentSize(Metrics.window)
        let saving = LoadingView.savingUpdate(theme: theme)
        scene.canvas.show(loading: saving)
        scene.window.layoutIfNeeded()
        #expect(saving.title.text == "Preparando a atualização" && saving.subtitle.text == "Salvando os terminais…")
        #expect(saving.title.color == tokens.text.ns && saving.subtitle.color == tokens.secondary.ns)
        #expect(saving.subviews.contains { $0.frame == CGRect(x: 399, y: 391, width: 322, height: 4) })
        #expect(scene.canvas.accessibilityChildren()?.first as? LoadingView === saving)
    }
}
