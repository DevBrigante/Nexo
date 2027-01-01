import Foundation
import NexoProtocol

struct ChatModelKey: Hashable, Sendable {
    let account: String
    let model: String
}

struct ChatModelChoice: Equatable, Sendable {
    var key: ChatModelKey
    /// `nil` for a model without this setting.
    var reasoning: String?
}

/// The accounts, what each one can run, and what is in use.
struct ChatModelState: Equatable, Sendable {
    struct Level: Equatable, Identifiable, Sendable {
        let id: String
        /// `Alto`.
        var name: String
    }

    struct Model: Equatable, Identifiable, Sendable {
        let id: String
        var name: String
        var isFast = false
        var levels: [Level] = []
        var defaultLevel: String?
    }

    struct Account: Equatable, Identifiable, Sendable {
        let id: String
        var agent: Agent
        /// `Trabalho`. Nothing when it is the only one of this agent.
        var name = ""
        /// `TR`.
        var badge = ""
        /// Of the short window, only with a reading: `5 h: 38% usado · 2 h 10`.
        var usage = ""
        var models: [Model] = []

        var title: String {
            let name = ChatPlainText.line(name, limit: 60)
            return name.isEmpty ? agent.displayName : "\(agent.displayName) · \(name)"
        }

        /// At most three letters, which is what fits.
        var shortBadge: String { String(ChatPlainText.line(badge, limit: 8).prefix(3)) }
    }

    var accounts: [Account] = []
    var choice: ChatModelChoice?
    var favorites: [ChatModelKey] = []
    /// There is a place to add an account. Without it the button would do nothing.
    var canAdd = true

    func account(_ id: String?) -> Account? { accounts.first { $0.id == id } }
    func model(_ key: ChatModelKey?) -> Model? { key.flatMap { key in account(key.account)?.models.first { $0.id == key.model } } }

    /// `Opus 5.6 · Alto`.
    var title: String {
        guard let choice, let model = model(choice.key) else { return "Escolher modelo" }
        let level = model.levels.first { $0.id == choice.reasoning }?.name
        return [model.name, level].compactMap { $0.map { ChatPlainText.line($0, limit: 60) } }.joined(separator: " · ")
    }

    var spoken: String {
        let account = account(choice?.key.account)
        return ["Modelo: \(title)", account?.title].compactMap(\.self).joined(separator: ", ")
    }
}

/// The menu while it is open. Nothing changes in the chat before Return or a click.
struct ChatModelMenuState: Equatable {
    enum Tab: Equatable { case favorites, account(String) }
    /// In the order of Tab.
    enum Focus: Equatable, CaseIterable { case search, rail, list, star, reasoning }

    struct Row: Equatable {
        let key: ChatModelKey
        let name: String
        let isFast: Bool
        let isFavorite: Bool
        let agent: Agent
        let badge: String
    }

    private(set) var models: ChatModelState
    private(set) var tab: Tab
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            isAddMarked = false
            markFirst()
        }
    }
    /// The model that Return would choose.
    private(set) var marked: ChatModelKey?
    private(set) var reasoning: String?
    private(set) var focus = Focus.search
    /// The keyboard is on the button that adds an account, at the end of the rail. The list stays as it was.
    private(set) var isAddMarked = false

    static let shortcutLimit = 8

    init(_ models: ChatModelState) {
        self.models = models
        tab = (models.choice?.key.account ?? models.accounts.first?.id).map(Tab.account) ?? .favorites
        marked = models.choice?.key
        reasoning = models.choice?.reasoning
        if markedRow == nil { markFirst() }
    }

    /// Favorites and the accounts. The button that adds another one comes after them.
    var tabs: [Tab] { [.favorites] + models.accounts.map { .account($0.id) } }

    var rows: [Row] {
        let all: [Row] = switch tab {
        case .favorites: models.favorites.compactMap(row)
        case .account(let id): models.account(id)?.models.compactMap { row(ChatModelKey(account: id, model: $0.id)) } ?? []
        }
        let words = query.split(whereSeparator: \.isWhitespace)
        return all.filter { row in
            words.allSatisfy { row.name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    private func row(_ key: ChatModelKey) -> Row? {
        guard let account = models.account(key.account), let model = models.model(key) else { return nil }
        return Row(
            key: key, name: ChatPlainText.line(model.name, limit: 80), isFast: model.isFast,
            isFavorite: models.favorites.contains(key), agent: account.agent, badge: account.shortBadge
        )
    }

    var markedRow: Row? { rows.first { $0.key == marked } }
    var levels: [ChatModelState.Level] { markedRow == nil ? [] : models.model(marked)?.levels ?? [] }

    var choice: ChatModelChoice? {
        guard let marked, markedRow != nil else { return nil }
        return ChatModelChoice(key: marked, reasoning: levels.isEmpty ? nil : reasoning)
    }

    var title: String {
        switch tab {
        case .favorites: "Favoritos"
        case .account(let id): models.account(id)?.title ?? ""
        }
    }

    var detail: String {
        switch tab {
        case .favorites:
            let accounts = Set(models.favorites.filter { models.model($0) != nil }.map(\.account)).count
            return accounts == 0 ? "" : ChatTexts.count(accounts, "conta", "contas")
        case .account(let id): return ChatPlainText.line(models.account(id)?.usage ?? "", limit: 60)
        }
    }

    // MARK: Changes

    /// The accounts may change with the menu open, and what the person had marked stays while it exists.
    mutating func update(_ models: ChatModelState) {
        self.models = models
        if case .account(let id) = tab, models.account(id) == nil { tab = .favorites }
        if markedRow == nil { markFirst() } else { keepLevel() }
        if !available.contains(focus) { setFocus(.search) }
    }

    mutating func open(_ tab: Tab) {
        isAddMarked = false
        guard tab != self.tab, tabs.contains(tab) else { return }
        self.tab = tab
        let current = models.choice?.key
        if let current, rows.contains(where: { $0.key == current }) { mark(current) } else { markFirst() }
    }

    mutating func moveTab(_ step: Int) {
        let tabs = tabs, index = tabs.firstIndex(of: tab) ?? 0
        open(tabs[min(max(0, index + step), tabs.count - 1)])
    }

    mutating func mark(_ key: ChatModelKey) {
        guard rows.contains(where: { $0.key == key }) else { return }
        marked = key
        keepLevel()
    }

    mutating func move(_ step: Int) {
        let rows = rows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.key == marked } ?? (step > 0 ? -1 : rows.count)
        mark(rows[min(max(0, index + step), rows.count - 1)].key)
    }

    mutating func choose(level: String) { if levels.contains(where: { $0.id == level }) { reasoning = level } }

    mutating func moveLevel(_ step: Int) {
        let levels = levels
        guard !levels.isEmpty else { return }
        let index = levels.firstIndex { $0.id == reasoning } ?? 0
        reasoning = levels[min(max(0, index + step), levels.count - 1)].id
    }

    private mutating func markFirst() {
        marked = rows.first?.key
        keepLevel()
    }

    /// The same level in the other model, or the one that this model starts with.
    private mutating func keepLevel() {
        let levels = levels
        guard !levels.contains(where: { $0.id == reasoning }) else { return }
        let chosen = marked == models.choice?.key ? models.choice?.reasoning : nil
        let start = chosen ?? models.model(marked)?.defaultLevel
        reasoning = levels.first { $0.id == start }?.id ?? levels.first?.id
    }

    // MARK: Keyboard

    private var available: [Focus] {
        Focus.allCases.filter { focus in
            switch focus {
            case .search, .rail: true
            case .list, .star: !rows.isEmpty
            case .reasoning: !levels.isEmpty
            }
        }
    }

    mutating func moveFocus(_ step: Int) {
        let areas = available, index = areas.firstIndex(of: focus) ?? 0
        setFocus(areas[(index + step + areas.count) % areas.count])
    }

    mutating func setFocus(_ focus: Focus) {
        guard available.contains(focus) else { return }
        self.focus = focus
        if focus != .rail { isAddMarked = false }
    }

    /// Up and down the rail: favorites, the accounts and the button that adds one.
    private mutating func moveInRail(_ step: Int) {
        if isAddMarked {
            if step < 0 { isAddMarked = false }
        } else if step > 0, tab == tabs.last {
            isAddMarked = models.canAdd
        } else {
            moveTab(step)
        }
    }

    /// The arrows, in the area that has the keyboard. In the search they go through the list.
    mutating func arrow(_ step: Int, isVertical: Bool) {
        switch focus {
        case .search, .list, .star: if isVertical { move(step) }
        case .rail: if isVertical { moveInRail(step) }
        case .reasoning: moveLevel(step)
        }
    }
}

enum ChatPermissionChoice: Equatable, Sendable, CaseIterable {
    case ask, edits, full

    var segment: String {
        switch self {
        case .ask: "Pedir"
        case .edits: "Edições"
        case .full: "Total"
        }
    }

    var title: String {
        switch self {
        case .ask: "Pedir permissão"
        case .edits: "Aceitar edições"
        case .full: "Acesso total"
        }
    }

    var explanation: String {
        switch self {
        case .ask: "Pede permissão para comandos e edições, salvo ações já liberadas nas regras da CLI."
        case .edits: "Edita arquivos da pasta sem perguntar. Outros comandos e ações externas seguem as regras e confirmações da CLI."
        case .full: "Permite comandos, edições e ações no Mac sem perguntar, conforme a CLI permitir."
        }
    }
}

struct ChatPermissionState: Equatable, Sendable {
    enum Obstacle: Equatable, Sendable {
        /// Nobody proved that this agent can do it.
        case unproven
        case policy
    }

    /// The one that the CLI confirmed. Only this one is on the screen.
    var mode = ChatPermissionChoice.ask
    /// Chosen, and not confirmed yet.
    var requested: ChatPermissionChoice?
    /// The ones that cannot be chosen. Everything but to ask starts here, until there is proof.
    var obstacles: [ChatPermissionChoice: Obstacle] = [.edits: .unproven, .full: .unproven]
    /// Why the last change did not happen.
    var failure: String?
    /// There is a place to choose how a new chat starts.
    var hasSettings = true

    func isAvailable(_ mode: ChatPermissionChoice) -> Bool { mode == .ask || obstacles[mode] == nil }

    func obstacle(_ mode: ChatPermissionChoice, agent: Agent) -> String? {
        guard mode != .ask, let obstacle = obstacles[mode] else { return nil }
        let current = "Vale \(self.mode.title)."
        return switch obstacle {
        case .unproven: "\(mode.title) ainda não está disponível no \(agent.displayName). \(current)"
        case .policy: "\(mode.title) está bloqueado pela política da organização. \(current)"
        }
    }

    /// The next one that can be chosen, or the same.
    func next(after mode: ChatPermissionChoice, step: Int) -> ChatPermissionChoice {
        let modes = ChatPermissionChoice.allCases
        guard step != 0, var index = modes.firstIndex(of: mode) else { return mode }
        while true {
            index += step.signum()
            guard modes.indices.contains(index) else { return mode }
            if isAvailable(modes[index]) { return modes[index] }
        }
    }
}
