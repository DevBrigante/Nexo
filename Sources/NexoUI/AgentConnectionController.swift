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
    /// `nil` for one that Nexo does not connect.
    init?(_ agent: Agent) {
        switch agent {
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        case .openCode: return nil
        }
    }
}

extension AgentRefusalRecord {
    init(_ refusal: HandoffRefusal, at date: Date) {
        timeText = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(identifier: "pt_BR")))
        reason = switch refusal.reason {
        case .unknown, .toResume: "a conversa não foi identificada"
        case .unreadable: "não deu para ler a conversa"
        case .shared: "a conversa ficou aberta em dois terminais"
        case .notGathered: "não deu para reunir o trabalho"
        }
    }
}

/// Coordinates the "Conexão entre agentes" lateral panel, confirmation dialogs, and background CLI operations.
/// Closing the panel never cancels an in-flight installation or removal; reopening shows the live or final result.
/// Closing the panel while preparing a confirmation cancels that prompt so no dialog appears later.
@MainActor
final class AgentConnectionController {
    private struct StickyOutcome {
        let status: AgentInstallStatus
        let diskState: AgentDiskState
    }

    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment

    private var entries: [AgentEntryState] = []
    private var lastRefusals: [AgentCLIKind: AgentRefusalRecord] = [:]
    private var lastOutcome: [AgentCLIKind: StickyOutcome] = [:]
    /// Agents that finished installing in this session and should keep "Vale quando abrir de novo."
    /// across panel reopens until the first refusal, next action, or the plugin stops being `.ready`.
    private var recentlyInstalled: Set<AgentCLIKind> = []
    private var isDiscovering = false
    private var discoverGeneration = 0
    private var panelSessionID = 0
    private var preparing: [AgentCLIKind: AgentInstallStatus] = [:]
    private var inFlight: [AgentCLIKind: Task<Void, Never>] = [:]
    private weak var panelModel: AgentConnectionPanelModel?

    init(
        canvasView: CanvasView,
        questions: QuestionBoard,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.questions = questions
        self.environment = environment
    }

    var isOpen: Bool { canvasView.agentConnectionPanel != nil }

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
        return AgentConnectionService(paths: channelPaths, runner: runner)
    }

    /// Updates Nexo's own Claude Code plugin folder on launch when already installed and the app moved,
    /// without prompting or invoking any CLI.
    func syncInstalledPluginsOnLaunch() {
        let service = makeService()
        Task.detached(priority: .utility) {
            service.syncInstalledClaudePluginIfNeeded()
        }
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
        panelSessionID += 1
        restorePreparingStatuses()
        canvasView.show(sidePanel: nil)
        panelModel = nil
    }

    /// The last one of each CLI shows below its name in the panel.
    func record(_ refusal: HandoffRefusal, at date: Date = .now) {
        guard let agent = AgentCLIKind(refusal.to) else { return }
        let record = AgentRefusalRecord(refusal, at: date)
        lastRefusals[agent] = record
        recentlyInstalled.remove(agent)
        if let index = entries.firstIndex(where: { $0.agent == agent }) {
            entries[index].lastRefusal = record
            if entries[index].status == .ready(justInstalled: true) {
                entries[index].status = .ready(justInstalled: false)
            }
            syncPanelModel()
        }
    }

    private func presentPanel(refreshing: Bool) {
        panelSessionID += 1
        let shouldShowDiscovering = refreshing && entries.isEmpty && inFlight.isEmpty && preparing.isEmpty
        if shouldShowDiscovering { isDiscovering = true }
        let model = AgentConnectionPanelModel(
            theme: canvasView.theme,
            paths: channelPaths,
            entries: entries,
            isDiscovering: isDiscovering,
            onAction: { [weak self] action in
                self?.handle(action)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        model.onAnnounce = { [weak self] text in
            self?.environment().announce(text)
        }
        panelModel = model
        canvasView.show(sidePanel: AgentConnectionPanelHostView(model: model))
        if refreshing { refresh() }
    }

    /// Refreshes discovery off the main actor while preserving any in-flight operation and sticky command result.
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
        let paths = channelPaths
        let preserved = Dictionary(uniqueKeysWithValues: entries.map { ($0.agent, $0) })
        var merged: [AgentEntryState] = []
        for var entry in discovered {
            // A refusal may have arrived while discovery was running.
            entry.lastRefusal = lastRefusals[entry.agent]
            if inFlight[entry.agent] != nil || preparing[entry.agent] != nil, let live = preserved[entry.agent] {
                entry.status = live.status
            } else if let host = AgentPluginHost(entry.agent),
                      let sticky = lastOutcome[entry.agent],
                      acceptsStickyOutcome(entry.status) {
                let currentDisk = AgentDiskInspector.inspect(host, paths: paths).diskState
                if currentDisk == sticky.diskState {
                    entry.status = sticky.status
                } else {
                    lastOutcome.removeValue(forKey: entry.agent)
                }
            }
            if entry.status == .ready(justInstalled: false) {
                if recentlyInstalled.contains(entry.agent), entry.lastRefusal == nil {
                    entry.status = .ready(justInstalled: true)
                }
            } else if entry.status != .ready(justInstalled: true),
                      inFlight[entry.agent] == nil,
                      preparing[entry.agent] == nil {
                recentlyInstalled.remove(entry.agent)
            }
            merged.append(entry)
        }
        // Keep any entry that currently has an in-flight task even if discovery lagged.
        for (agent, existing) in preserved where inFlight[agent] != nil && !merged.contains(where: { $0.agent == agent }) {
            merged.append(existing)
        }
        entries = merged
    }

    /// Sticky command outcomes apply only when fresh discovery found the CLI in an accepted version and readable config.
    private func acceptsStickyOutcome(_ discoveredStatus: AgentInstallStatus) -> Bool {
        switch discoveredStatus {
        case .cliMissing, .versionTooOld, .versionUnrecognized, .versionCheckFailed,
             .configUnreadable, .foreignConflict, .antigravityIncompleteCopy:
            return false
        default:
            return true
        }
    }

    private func handle(_ action: AgentRowAction) {
        switch action {
        case .revealInFinder(let folderPath):
            environment().revealFolder(folderPath)

        case .install(let host), .reinstall(let host), .retryInstall(let host):
            guard beginAction(for: host.cli) else { return }
            startInstallPreparation(for: host)

        case .remove(let host):
            guard beginAction(for: host.cli) else { return }
            askRemovalConfirmation(for: host)

        case .retryRemove(let host):
            guard beginAction(for: host.cli) else { return }
            startRemoval(for: host)

        case .retryVersionCheck(let agent):
            guard beginAction(for: agent) else { return }
            startVersionRecheck(for: agent)
        }
    }

    /// Forgets the last outcome of a CLI. False while something of it is still running.
    private func beginAction(for agent: AgentCLIKind) -> Bool {
        guard inFlight[agent] == nil, preparing[agent] == nil else { return false }
        lastOutcome.removeValue(forKey: agent)
        recentlyInstalled.remove(agent)
        return true
    }

    private func startInstallPreparation(for host: AgentPluginHost) {
        let agent = host.cli
        let previousStatus = entries.first(where: { $0.agent == agent })?.status ?? .notInstalled()
        preparing[agent] = previousStatus
        let session = panelSessionID
        discoverGeneration += 1
        updateStatus(.preparing, for: agent)

        let service = makeService()
        Task { [weak self] in
            let prepared = await service.prepareInstall(for: host)
            guard let self else { return }
            let saved = self.preparing.removeValue(forKey: agent)
            // If the panel was closed, reopened, or another question took over, abandon the prompt quietly.
            guard self.isOpen,
                  self.panelSessionID == session,
                  self.questions.canAsk,
                  self.canvasView.modal == nil,
                  self.inFlight[agent] == nil
            else {
                if let saved, self.inFlight[agent] == nil {
                    self.updateStatus(saved, for: agent)
                }
                return
            }
            switch prepared {
            case .blocked(let status):
                self.lookForQuestionHook(of: host)
                self.updateStatus(status, for: agent)
                self.announceOutcome(status, for: agent)
            case .confirm(let request):
                if let saved {
                    self.updateStatus(saved, for: agent)
                }
                self.askInstallConfirmation(request)
            }
        }
    }

    private func startVersionRecheck(for agent: AgentCLIKind) {
        let previousStatus = entries.first(where: { $0.agent == agent })?.status ?? .versionCheckFailed
        preparing[agent] = previousStatus
        discoverGeneration += 1
        updateStatus(.preparing, for: agent)

        let service = makeService()
        Task { [weak self] in
            let fresh = await service.recheckAgent(agent)
            guard let self else { return }
            self.preparing.removeValue(forKey: agent)
            self.discoverGeneration += 1
            if let index = self.entries.firstIndex(where: { $0.agent == agent }) {
                self.entries[index].takesQuestions = fresh.takesQuestions
                self.entries[index].lacksQuestionHook = fresh.lacksQuestionHook
            }
            self.updateStatus(fresh.status, for: agent)
            self.announceOutcome(fresh.status, for: agent)
        }
    }

    private func askInstallConfirmation(_ request: AgentConfirmationRequest) {
        guard questions.canAsk, canvasView.modal == nil else { return }
        let content = DialogContent.agentConfirmation(request)
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard answer == 1 else {
                self.reopenPanelIfPossible()
                return
            }
            switch request {
            case .installClaude(let plan), .installAntigravity(let plan):
                self.startInstall(plan: plan)
            case .remove(let host):
                self.startRemoval(for: host)
            }
        }
    }

    private func askRemovalConfirmation(for host: AgentPluginHost) {
        guard questions.canAsk, canvasView.modal == nil else { return }
        let content = DialogContent.agentConfirmation(.remove(host))
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard answer == 1 else {
                self.reopenPanelIfPossible()
                return
            }
            self.startRemoval(for: host)
        }
    }

    private func startInstall(plan: AgentInstallPlan) {
        let agent = plan.host.cli
        guard inFlight[agent] == nil else { return }
        // Invalidate any earlier discovery so it cannot overwrite the running or finished status.
        discoverGeneration += 1
        lastOutcome.removeValue(forKey: agent)
        updateStatus(.installing, for: agent)
        reopenPanelIfPossible()
        environment().announce("Instalando auxiliar no \(agent.displayName).")

        let service = makeService()
        inFlight[agent] = Task { [weak self] in
            let result = await service.executeInstall(confirmed: plan)
            guard let self else { return }
            self.inFlight.removeValue(forKey: agent)
            self.discoverGeneration += 1
            switch result {
            case .changedNeedsReconfirmation(let updatedRequest):
                self.refresh()
                if self.questions.canAsk, self.canvasView.modal == nil {
                    self.askInstallConfirmation(updatedRequest)
                }
            case .finished(let finalStatus):
                if finalStatus == .ready(justInstalled: true) {
                    // Keep "Vale quando abrir de novo." across panel reopens until a refusal, next action,
                    // or the plugin stops being ready.
                    self.recentlyInstalled.insert(agent)
                    self.lastRefusals.removeValue(forKey: agent)
                    if let index = self.entries.firstIndex(where: { $0.agent == agent }) {
                        self.entries[index].lastRefusal = nil
                    }
                } else {
                    self.recentlyInstalled.remove(agent)
                }
                self.recordStickyOutcome(finalStatus, for: plan.host)
                self.lookForQuestionHook(of: plan.host)
                self.updateStatus(finalStatus, for: agent)
                self.announceOutcome(finalStatus, for: agent)
            }
        }
    }

    private func startRemoval(for host: AgentPluginHost) {
        let agent = host.cli
        guard inFlight[agent] == nil else { return }
        discoverGeneration += 1
        lastOutcome.removeValue(forKey: agent)
        updateStatus(.removing, for: agent)
        reopenPanelIfPossible()
        environment().announce("Removendo auxiliar do \(agent.displayName).")

        let service = makeService()
        inFlight[agent] = Task { [weak self] in
            let finalStatus = await service.executeUninstall(for: host)
            guard let self else { return }
            self.inFlight.removeValue(forKey: agent)
            self.discoverGeneration += 1
            self.recordStickyOutcome(finalStatus, for: host)
            self.lookForQuestionHook(of: host)
            self.updateStatus(finalStatus, for: agent)
            self.announceOutcome(finalStatus, for: agent)
        }
    }

    private func recordStickyOutcome(_ status: AgentInstallStatus, for host: AgentPluginHost) {
        guard status.isStickyOutcome else {
            lastOutcome.removeValue(forKey: host.cli)
            return
        }
        let diskState = AgentDiskInspector.inspect(host, paths: channelPaths).diskState
        lastOutcome[host.cli] = StickyOutcome(status: status, diskState: diskState)
    }

    /// A command that failed may have left the plugin as it was.
    private func lookForQuestionHook(of host: AgentPluginHost) {
        guard let index = entries.firstIndex(where: { $0.agent == host.cli }) else { return }
        entries[index].lacksQuestionHook = !AgentDiskInspector.inspect(host, paths: channelPaths).hasQuestionHook
    }

    private func restorePreparingStatuses() {
        guard !preparing.isEmpty else { return }
        let saved = preparing
        preparing.removeAll()
        for (agent, status) in saved where inFlight[agent] == nil {
            updateStatus(status, for: agent)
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
        case .ready, .notInstalled, .codexDefaultReady, .disabledByUser:
            let message = presentation.noteText ?? "\(agent.displayName): \(presentation.statusText ?? "atualizado")."
            environment().announce(message)
        case .installFailed, .removeFailed, .claudePartialInstall, .claudePartialRemove,
             .antigravityPartialInstall, .antigravityPartialRemove, .antigravityIncompleteCopy,
             .foreignConflict, .configUnreadable, .versionCheckFailed, .appMoved,
             .pluginFolderMissing, .claudeOutdated, .cliMissing:
            let spoken: String?
            if let note = presentation.noteText, let detail = presentation.fullDetail, !detail.hasPrefix(note) {
                spoken = "\(note) \(detail)"
            } else {
                spoken = presentation.fullDetail ?? presentation.noteText
            }
            if let spoken {
                environment().announceError(spoken)
            }
        case .preparing, .installing, .removing, .versionUnrecognized, .versionTooOld:
            break
        }
    }
}
