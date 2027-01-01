import NexoProtocol
@testable import NexoUI
import Testing

struct ChatModelTests {
    private let state: ChatModelState = {
        let levels = ["Baixo", "Médio", "Alto"].map { ChatModelState.Level(id: $0, name: $0) }
        return ChatModelState(
            accounts: [
                .init(id: "trabalho", agent: .claudeCode, name: "Trabalho", badge: "TR", usage: "5 h: 38% usado", models: [
                    .init(id: "grande", name: "Opus 5.6", levels: levels, defaultLevel: "Médio"),
                    .init(id: "leve", name: "Haiku 5.5", isFast: true),
                ]),
                .init(id: "codex", agent: .codex, models: [
                    .init(id: "grande", name: "GPT Exemplo", levels: Array(levels.prefix(2)), defaultLevel: "Baixo"),
                ]),
            ],
            choice: ChatModelChoice(key: .init(account: "trabalho", model: "grande"), reasoning: "Alto"),
            favorites: [.init(account: "codex", model: "grande"), .init(account: "antiga", model: "x")]
        )
    }()

    @Test func `the button says the model and its level`() {
        #expect(state.title == "Opus 5.6 · Alto" && state.spoken == "Modelo: Opus 5.6 · Alto, Claude Code · Trabalho")
        #expect(ChatModelState().title == "Escolher modelo")
    }

    @Test func `the menu starts on what is in use and changes nothing by itself`() {
        let menu = ChatModelMenuState(state)
        #expect(menu.tab == .account("trabalho") && menu.focus == .search && menu.choice == state.choice)
        #expect(menu.title == "Claude Code · Trabalho" && menu.detail == "5 h: 38% usado")
        #expect(menu.rows.map(\.name) == ["Opus 5.6", "Haiku 5.5"])
    }

    @Test func `a model without levels has none to choose`() {
        var menu = ChatModelMenuState(state)
        menu.move(1)
        #expect(menu.levels.isEmpty && menu.choice == ChatModelChoice(key: .init(account: "trabalho", model: "leve")))
        menu.move(1)
        #expect(menu.choice?.key.model == "leve")
        // Back to the one in use, with the level it has.
        menu.move(-1)
        #expect(menu.choice == state.choice)
    }

    @Test func `another account keeps the level only when it has it`() {
        var menu = ChatModelMenuState(state)
        menu.open(.account("codex"))
        #expect(menu.choice == ChatModelChoice(key: .init(account: "codex", model: "grande"), reasoning: "Baixo"))
        menu.moveLevel(1)
        #expect(menu.reasoning == "Médio")
        menu.open(.favorites)
        // A favorite of an account that is gone is not shown.
        #expect(menu.rows.map(\.name) == ["GPT Exemplo"] && menu.detail == "1 conta")
    }

    @Test func `the search looks for each word`() {
        var menu = ChatModelMenuState(state)
        menu.query = "hai 5"
        #expect(menu.rows.map(\.name) == ["Haiku 5.5"] && menu.choice?.key.model == "leve")
        menu.query = "nada"
        #expect(menu.rows.isEmpty && menu.choice == nil && menu.levels.isEmpty)
        // With no row, the keys have only the search and the accounts.
        menu.moveFocus(1)
        menu.moveFocus(1)
        #expect(menu.focus == .search)
    }

    @Test func `tab goes through the areas and the arrows act in each one`() {
        var menu = ChatModelMenuState(state)
        var areas: [ChatModelMenuState.Focus] = []
        for _ in 0..<5 {
            menu.moveFocus(1)
            areas.append(menu.focus)
        }
        #expect(areas == [.rail, .list, .star, .reasoning, .search])
        menu.moveFocus(-1)
        menu.arrow(-1, isVertical: false)
        #expect(menu.reasoning == "Médio")
        menu.setFocus(.rail)
        menu.arrow(1, isVertical: true)
        #expect(menu.tab == .account("codex"))
        menu.arrow(1, isVertical: true)
        #expect(menu.tab == .account("codex"))
    }

    @Test func `the rail ends on the button that adds an account`() {
        var menu = ChatModelMenuState(state)
        menu.setFocus(.rail)
        menu.arrow(1, isVertical: true)
        #expect(menu.tab == .account("codex") && !menu.isAddMarked)
        menu.arrow(1, isVertical: true)
        menu.arrow(1, isVertical: true)
        #expect(menu.isAddMarked && menu.tab == .account("codex"))
        menu.arrow(-1, isVertical: true)
        #expect(!menu.isAddMarked && menu.tab == .account("codex"))
        menu.arrow(1, isVertical: true)
        menu.moveFocus(1)
        #expect(menu.focus == .list && !menu.isAddMarked)
        // Without any account it is right after the favorites.
        var empty = ChatModelMenuState(ChatModelState())
        empty.setFocus(.rail)
        empty.arrow(1, isVertical: true)
        #expect(empty.isAddMarked && empty.tab == .favorites)
    }

    @Test func `an account that goes away does not leave its rows`() {
        var menu = ChatModelMenuState(state), other = state
        menu.setFocus(.reasoning)
        other.accounts.removeAll { $0.id == "trabalho" }
        menu.update(other)
        #expect(menu.tab == .favorites && menu.markedRow?.name == "GPT Exemplo")
    }

    @Test func `only what was proved can be chosen`() {
        var permission = ChatPermissionState()
        #expect(permission.isAvailable(.ask) && !permission.isAvailable(.edits) && !permission.isAvailable(.full))
        #expect(permission.next(after: .ask, step: 1) == .ask)
        permission.obstacles = [.edits: .policy]
        #expect(permission.next(after: .ask, step: 1) == .full && permission.next(after: .full, step: -1) == .ask)
        #expect(permission.next(after: .full, step: 1) == .full)
        #expect(permission.obstacle(.edits, agent: .codex)
            == "Aceitar edições está bloqueado pela política da organização. Vale Pedir permissão.")
        permission.obstacles = [.full: .unproven, .ask: .policy]
        #expect(permission.obstacle(.full, agent: .antigravity)
            == "Acesso total ainda não está disponível no Antigravity. Vale Pedir permissão.")
        #expect(permission.isAvailable(.ask) && permission.obstacle(.ask, agent: .codex) == nil)
    }
}
