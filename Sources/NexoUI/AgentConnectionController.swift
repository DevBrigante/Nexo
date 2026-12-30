import AppKit
import NexoProtocol

extension AppChannel {
    var agentIdentity: AgentChannelIdentity {
        switch self {
        case .production: .production
        case .staging: .staging
        case .debug: .debug
        }
    }
}

extension AgentCLIKind {
    init(_ agent: Agent) {
        self = switch agent {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

extension AgentRefusalRecord {
    init(_ refusal: HandoffRefusal, at date: Date) {
        timeText = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(identifier: "pt_BR")))
        reason = switch refusal.reason {
        case .unknown: "a conversa não foi identificada"
        case .unreadable: "não deu para ler a conversa"
        case .notGathered: "não deu para reunir o trabalho"
        }
    }
}

/// Coordinates the "Conexão entre agentes" lateral panel, confirmation dialogs, and background CLI operations.
/// Closing the panel never cancels an in-flight installation or removal; reopening shows the live or final result.
@MainActor
final class AgentConnectionController {
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment
    private let includesCodex: Bool

    private var entries: [AgentEntryState] = []
    private var lastRefusals: [AgentCLIKind: AgentRefusalRecord] = [:]
    private var isDiscovering = false
    private var discoverGeneration = 0
    private var inFlight: [AgentCLIKind: Task<Void, Never>] = [:]
    private weak var panelModel: AgentConnectionPanelModel?

    init(
        canvasView: CanvasView,
        questions: QuestionBoard,
        environment: @escaping () -> WindowEnvironment,
        includesCodex: Bool = AgentConnectionFeature.includesCodex
    ) {
        self.canvasView = canvasView
        self.questions = questions
        self.environment = environment
        self.includesCodex = includesCodex
    }

    var isOpen: Bool { canvasView.agentConnectionPanel != nil }
    var hasInFlightOperations: Bool { !inFlight.isEmpty }

    private var channelPaths: AgentChannelPaths {
        let env = environment()
        return AgentChannelPaths(
            channel: env.channel.agentIdentity,
            dataBase: env.base,
            home: env.home,
            mcpHelperPath: env.mcpHelperExecutable.path(percentEncoded: false),
            appVersion: env.appVersion
        )
    }

    private func makeService() -> AgentConnectionService {
        let env = environment()
        let runner = env.agentCLIRunner ?? SystemAgentCLIRunner(fixedSearchPaths: env.agentSearchPaths)
        return AgentConnectionService(paths: channelPaths, runner: runner, includesCodex: includesCodex)
    }

    func toggle() {
        if isOpen { close() } else { open() }
    }

    @discardableResult
    func open() -> Bool {
        guard canvasView.canOpenAgentConnectionPanel else { return false }
        presentPanel(refreshing: true)
        return true
    }

    func close() {
        canvasView.show(agentConnectionPanel: nil)
        panelModel = nil
    }

    /// The last one of each CLI shows below its name in the panel.
    func record(_ refusal: HandoffRefusal, at date: Date = .now) {
        let agent = AgentCLIKind(refusal.to), record = AgentRefusalRecord(refusal, at: date)
        lastRefusals[agent] = record
        if let index = entries.firstIndex(where: { $0.agent == agent }) {
            entries[index].lastRefusal = record
            syncPanelModel()
        }
    }

    private func presentPanel(refreshing: Bool) {
        let shouldShowDiscovering = refreshing && entries.isEmpty && inFlight.isEmpty
        if shouldShowDiscovering { isDiscovering = true }
        let model = AgentConnectionPanelModel(
            theme: canvasView.theme,
            paths: channelPaths,
            entries: entries,
            isDiscovering: isDiscovering,
            onAction: { [weak self] action, agent in
                self?.handle(action, for: agent)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        model.onAnnounce = { [weak self] text in
            self?.environment().announce(text)
        }
        panelModel = model
        canvasView.show(agentConnectionPanel: AgentConnectionPanelHostView(model: model))
        if refreshing { refresh() }
    }

    /// Refreshes discovery off the main actor while preserving any in-flight installing/removing status.
    func refresh() {
        discoverGeneration += 1
        let generation = discoverGeneration
        let service = makeService()
        let refusals = lastRefusals
        Task { [weak self] in
            let discovered = await service.discover(previousRefusals: refusals)
            guard let self, self.discoverGeneration == generation else { return }
            self.isDiscovering = false
            self.mergeDiscovered(discovered)
            self.syncPanelModel()
        }
    }

    private func mergeDiscovered(_ discovered: [AgentEntryState]) {
        let preserved = Dictionary(uniqueKeysWithValues: entries.map { ($0.agent, $0) })
        var merged: [AgentEntryState] = []
        for var entry in discovered {
            // One may have come while the CLIs were being looked for.
            entry.lastRefusal = lastRefusals[entry.agent]
            if inFlight[entry.agent] != nil, let live = preserved[entry.agent] {
                entry.status = live.status
            } else if case .ready(justInstalled: true) = preserved[entry.agent]?.status,
                      case .ready = entry.status {
                entry.status = .ready(justInstalled: true)
            }
            merged.append(entry)
        }
        // Keep any entry that currently has an in-flight task even if discovery lagged.
        for (agent, existing) in preserved where inFlight[agent] != nil && !merged.contains(where: { $0.agent == agent }) {
            merged.append(existing)
        }
        entries = merged
    }

    private func handle(_ action: AgentRowAction, for agent: AgentCLIKind) {
        switch action {
        case .revealInFinder(let folderPath):
            environment().revealFolder(folderPath)

        case .install, .reinstall, .retryInstall, .connectCodex:
            guard inFlight[agent] == nil else { return }
            startInstallPreparation(for: agent)

        case .remove, .disconnectCodex:
            guard inFlight[agent] == nil else { return }
            askRemovalConfirmation(for: agent)

        case .retryRemove:
            guard inFlight[agent] == nil else { return }
            startRemoval(for: agent)
        }
    }

    private func startInstallPreparation(for agent: AgentCLIKind) {
        let service = makeService()
        Task { [weak self] in
            let prepared = await service.prepareInstall(for: agent)
            guard let self, !self.questions.isClosed else { return }
            switch prepared {
            case .blocked(let status):
                self.updateStatus(status, for: agent)
                self.announceOutcome(status, for: agent)
            case .confirm(let request):
                self.askInstallConfirmation(request)
            }
        }
    }

    private func askInstallConfirmation(_ request: AgentConfirmationRequest) {
        let content = DialogContent.agentConfirmation(request, channel: channelPaths.channel)
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard answer == 1 else {
                self.reopenPanelIfPossible()
                return
            }
            switch request {
            case .installClaude(let plan), .installAntigravity(let plan), .connectCodex(let plan):
                self.startInstall(plan: plan)
            case .remove(let agent):
                self.startRemoval(for: agent)
            }
        }
    }

    private func askRemovalConfirmation(for agent: AgentCLIKind) {
        let content = DialogContent.agentConfirmation(.remove(agent), channel: channelPaths.channel)
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard answer == 1 else {
                self.reopenPanelIfPossible()
                return
            }
            self.startRemoval(for: agent)
        }
    }

    private func startInstall(plan: AgentInstallPlan) {
        let agent = plan.agent
        updateStatus(.installing, for: agent)
        reopenPanelIfPossible()
        environment().announce("Instalando auxiliar no \(agent.displayName).")

        let service = makeService()
        inFlight[agent] = Task { [weak self] in
            let result = await service.executeInstall(confirmed: plan)
            guard let self else { return }
            self.inFlight.removeValue(forKey: agent)
            switch result {
            case .changedNeedsReconfirmation(let updatedRequest):
                self.refresh()
                if !self.questions.isClosed {
                    self.askInstallConfirmation(updatedRequest)
                }
            case .finished(let finalStatus):
                self.updateStatus(finalStatus, for: agent)
                self.announceOutcome(finalStatus, for: agent)
            }
        }
    }

    private func startRemoval(for agent: AgentCLIKind) {
        updateStatus(.removing, for: agent)
        reopenPanelIfPossible()
        environment().announce("Removendo auxiliar do \(agent.displayName).")

        let service = makeService()
        inFlight[agent] = Task { [weak self] in
            let finalStatus = await service.executeUninstall(for: agent)
            guard let self else { return }
            self.inFlight.removeValue(forKey: agent)
            self.updateStatus(finalStatus, for: agent)
            self.announceOutcome(finalStatus, for: agent)
        }
    }

    private func reopenPanelIfPossible() {
        guard !questions.isClosed, !questions.isLeaving, canvasView.canOpenAgentConnectionPanel else { return }
        if !isOpen {
            presentPanel(refreshing: false)
        } else {
            syncPanelModel()
        }
    }

    private func updateStatus(_ status: AgentInstallStatus, for agent: AgentCLIKind) {
        if let index = entries.firstIndex(where: { $0.agent == agent }) {
            entries[index].status = status
        } else {
            entries.append(AgentEntryState(
                agent: agent,
                executablePath: nil,
                status: status,
                lastRefusal: lastRefusals[agent]
            ))
        }
        syncPanelModel()
    }

    private func syncPanelModel() {
        guard let panelModel else { return }
        panelModel.paths = channelPaths
        panelModel.entries = entries
        panelModel.isDiscovering = isDiscovering
    }

    private func announceOutcome(_ status: AgentInstallStatus, for agent: AgentCLIKind) {
        let presentation = AgentRowPresentation.make(
            from: AgentEntryState(agent: agent, executablePath: nil, status: status),
            paths: channelPaths
        )
        switch status {
        case .ready, .notInstalled, .codexDefaultReady, .codexConnected:
            let message = presentation.noteText ?? "\(agent.displayName): \(presentation.statusText ?? "atualizado")."
            environment().announce(message)
        case .installFailed, .removeFailed, .claudePartialInstall, .claudePartialRemove,
             .antigravityPartialInstall, .antigravityPartialRemove, .foreignConflict,
             .appMoved, .cliMissing, .codexConnectFailed, .codexDisconnectFailed:
            if let text = presentation.fullDetail ?? presentation.noteText {
                environment().announceError(text)
            }
        case .installing, .removing, .versionUnrecognized, .versionTooOld:
            break
        }
    }
}
