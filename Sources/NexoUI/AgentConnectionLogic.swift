#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Single feature gate for the Codex row. `nexo codex` needs no setup, so the row is born ready, and nothing in the panel leads to
/// screen 04 (`cliAskCodex`) yet.
enum AgentConnectionFeature {
    static let includesCodex = true
}

/// Centralized copy for states whose wording is owned by Design.
enum AgentConnectionCopy {
    static func disabledByUserNote(for agent: AgentCLIKind) -> String {
        switch agent {
        case .claudeCode:
            "O plugin do Nexo está desativado no Claude Code. Para usar de novo, ative-o lá, em /plugin."
        case .antigravity:
            "O plugin do Nexo está desativado no Antigravity. Para usar de novo, ative-o lá, em Plugins."
        case .codex:
            "O auxiliar do Nexo está desativado no Codex."
        }
    }

    static func unreadableConfigNote(file: String, unchanged: Bool = true) -> String {
        if unchanged {
            return "Não deu para ler \(file). Nada mudou. Confira o arquivo e abra o painel de novo."
        }
        return "Não deu para ler \(file). Confira o arquivo e abra o painel de novo."
    }

    static func didNotRespondNote(for agent: AgentCLIKind) -> String {
        "O \(agent.displayName) não respondeu."
    }
}

/// The agent CLIs managed by the "Conexão entre agentes" panel.
/// Kept independent of `NexoProtocol` so this logic compiles and runs directly on Linux.
enum AgentCLIKind: String, CaseIterable, Hashable, Sendable {
    case claudeCode
    case codex
    case antigravity

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    var binaryName: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    var supportsReceivingWireQuestions: Bool {
        self != .antigravity
    }
}

/// Release channel identity for plugin isolation between production, staging, and debug builds.
enum AgentChannelIdentity: String, CaseIterable, Sendable {
    case production
    case staging
    case debug

    var appDisplayName: String {
        switch self {
        case .production: "Nexo"
        case .staging: "Nexo Homologação"
        case .debug: "Nexo Debug"
        }
    }

    var pluginName: String {
        switch self {
        case .production: "nexo"
        case .staging: "nexo-staging"
        case .debug: "nexo-debug"
        }
    }

    var claudeMarketplaceName: String {
        pluginName + "-local"
    }

    var claudePluginSpec: String {
        "\(pluginName)@\(claudeMarketplaceName)"
    }
}

/// Paths and identifiers for one app channel on one user account.
struct AgentChannelPaths: Equatable, Sendable {
    let channel: AgentChannelIdentity
    let dataBase: URL
    let home: String
    let mcpHelperPath: String
    let appVersion: String

    var cleanHome: String { AgentTextSanitizer.stripTrailingSlash(home) }
    var cleanDataBasePath: String { AgentTextSanitizer.stripTrailingSlash(dataBase.path(percentEncoded: false)) }
    var cleanMCPHelperPath: String { AgentTextSanitizer.stripTrailingSlash(mcpHelperPath) }

    var pluginsRoot: URL { dataBase.appending(path: "plugins", directoryHint: .isDirectory) }
    var claudePluginDirectory: URL { pluginsRoot.appending(path: "claude", directoryHint: .isDirectory) }
    var antigravityPluginDirectory: URL { pluginsRoot.appending(path: "antigravity", directoryHint: .isDirectory) }

    /// Paths without trailing slash, matching what Claude Code 2.1.358 and agy 1.6.5 accept and record.
    var claudePluginPath: String { AgentTextSanitizer.stripTrailingSlash(claudePluginDirectory.path(percentEncoded: false)) }
    var antigravityPluginPath: String { AgentTextSanitizer.stripTrailingSlash(antigravityPluginDirectory.path(percentEncoded: false)) }

    var claudeSettingsFile: URL {
        URL(filePath: cleanHome, directoryHint: .isDirectory)
            .appending(path: ".claude", directoryHint: .isDirectory)
            .appending(path: "settings.json", directoryHint: .notDirectory)
    }

    var claudePluginsFolder: URL {
        URL(filePath: cleanHome, directoryHint: .isDirectory)
            .appending(path: ".claude", directoryHint: .isDirectory)
            .appending(path: "plugins", directoryHint: .isDirectory)
    }

    var claudeKnownMarketplacesFile: URL {
        claudePluginsFolder.appending(path: "known_marketplaces.json", directoryHint: .notDirectory)
    }

    var claudeInstalledPluginsFile: URL {
        claudePluginsFolder.appending(path: "installed_plugins.json", directoryHint: .notDirectory)
    }

    var antigravityConfigFolder: URL {
        URL(filePath: cleanHome, directoryHint: .isDirectory)
            .appending(path: ".gemini", directoryHint: .isDirectory)
            .appending(path: "config", directoryHint: .isDirectory)
    }

    var antigravityInstalledPluginFolder: URL {
        antigravityConfigFolder
            .appending(path: "plugins", directoryHint: .isDirectory)
            .appending(path: channel.pluginName, directoryHint: .isDirectory)
    }

    var antigravityInstalledPluginPath: String {
        AgentTextSanitizer.stripTrailingSlash(antigravityInstalledPluginFolder.path(percentEncoded: false))
    }

    var antigravityImportManifestFile: URL {
        antigravityConfigFolder.appending(path: "import_manifest.json", directoryHint: .notDirectory)
    }

    var antigravityConfigFile: URL {
        antigravityConfigFolder.appending(path: "config.json", directoryHint: .notDirectory)
    }

    var codexConfigFile: URL {
        URL(filePath: cleanHome, directoryHint: .isDirectory)
            .appending(path: ".codex", directoryHint: .isDirectory)
            .appending(path: "config.toml", directoryHint: .notDirectory)
    }

    var antigravityDisplayInstalledPath: String {
        "~/.gemini/config/plugins/\(channel.pluginName)/"
    }

    /// Shell command placed in Antigravity `hooks.json` (`SessionStart` and `Stop`).
    var antigravityHookCommand: String {
        AgentTextSanitizer.posixSingleQuoted(cleanMCPHelperPath) + " antigravity-hook"
    }

    func normalizedPath(_ raw: String) -> String {
        let stripped = AgentTextSanitizer.stripTrailingSlash(raw)
        let resolved = URL(filePath: stripped).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        return AgentTextSanitizer.stripTrailingSlash(resolved)
    }
}

/// Parsed semantic version of a CLI binary.
struct AgentCLIVersion: Equatable, Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    static func < (lhs: AgentCLIVersion, rhs: AgentCLIVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var text: String { "\(major).\(minor).\(patch)" }

    /// Extracts the first `MAJOR.MINOR` or `MAJOR.MINOR.PATCH` token from `--version` output.
    static func parse(from output: String) -> AgentCLIVersion? {
        let cleaned = AgentTextSanitizer.sanitize(output, allowNewlines: false)
        for token in cleaned.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "vV(),;:[]"))
            let core = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
            let parts = core.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3 else { continue }
            guard let major = Int(parts[0]), let minor = Int(parts[1]),
                  major >= 0, minor >= 0 else { continue }
            let patch: Int
            if parts.count == 3 {
                guard let parsedPatch = Int(parts[2]), parsedPatch >= 0 else { continue }
                patch = parsedPatch
            } else {
                patch = 0
            }
            return AgentCLIVersion(major: major, minor: minor, patch: patch)
        }
        return nil
    }
}

/// Compatibility classification for a discovered CLI version.
enum AgentVersionStatus: Equatable, Sendable {
    case supported(AgentCLIVersion)
    case tooOld(AgentCLIVersion)
    case unrecognized(String)
    /// The CLI timed out, crashed, or exited non-zero on `--version`. Not treated as "version changed".
    case didNotRespond
}

/// Supported CLI version bounds, kept in one place for updates.
enum AgentVersionPolicy {
    static func evaluate(_ agent: AgentCLIKind, versionOutput: String) -> AgentVersionStatus {
        let cleaned = AgentTextSanitizer.sanitize(versionOutput, allowNewlines: false)
        guard !cleaned.isEmpty else { return .didNotRespond }
        guard let version = AgentCLIVersion.parse(from: cleaned) else {
            return .unrecognized(cleaned)
        }
        switch agent {
        case .claudeCode:
            if version < AgentCLIVersion(major: 2, minor: 0, patch: 0) { return .tooOld(version) }
            if version.major > 2 { return .unrecognized(version.text) }
            return .supported(version)
        case .antigravity:
            if version < AgentCLIVersion(major: 1, minor: 0, patch: 0) { return .tooOld(version) }
            if version.major > 1 { return .unrecognized(version.text) }
            return .supported(version)
        case .codex:
            // The same as `CodexConnection.Server.isChecked`, in the service.
            if version < AgentCLIVersion(major: 0, minor: 180, patch: 0) { return .tooOld(version) }
            if version.major > 0 { return .unrecognized(version.text) }
            return .supported(version)
        }
    }
}

/// Recorded last handoff refusal for a CLI, displayed below its name in the panel.
struct AgentRefusalRecord: Equatable, Sendable {
    let timeText: String
    let reason: String

    var panelNote: String { "Às \(timeText), nada foi enviado: \(reason)." }
}

/// Disk-observed installation state of one agent CLI.
enum AgentDiskState: Equatable, Sendable {
    case notInstalled
    case ready
    case disabledByUser
    case appMoved
    case pluginFolderMissing
    case foreignConflict
    case configUnreadable(file: String)
    case claudeMarketplaceOnly
    case antigravityFolderOnly
    case antigravityIncompleteCopy
}

/// Comparable pre-flight snapshot used to detect external changes between asking and running.
struct AgentPreFlightSnapshot: Equatable, Sendable {
    let agent: AgentCLIKind
    let executablePath: String
    let diskState: AgentDiskState
    let configFingerprint: String
    let commands: [[String]]
}

/// Concrete command plan presented in screens 03, 04, and 17 before execution.
struct AgentInstallPlan: Equatable, Sendable {
    let agent: AgentCLIKind
    let executablePath: String
    let isReinstall: Bool
    /// Each element is one command's argument list (excluding the executable itself).
    let commands: [[String]]
    /// Human-readable command lines shown in monospace in the confirmation dialog.
    let displayCommands: [String]
    /// Monospace target files shown in the confirmation dialog.
    let targetFiles: [String]
    let snapshot: AgentPreFlightSnapshot
}

/// Kind of confirmation dialog opened from the panel.
enum AgentConfirmationRequest: Equatable, Sendable {
    case installClaude(AgentInstallPlan)
    case installAntigravity(AgentInstallPlan)
    case connectCodex(AgentInstallPlan)
    case remove(AgentCLIKind)
}

/// Visual tone for status labels and notes in the panel.
enum AgentNoteTone: Equatable, Sendable {
    case neutral
    case success
    case warning
    case failure
}

/// Actions a user can trigger from an agent row in the panel.
enum AgentRowAction: Equatable, Sendable {
    case install
    case reinstall
    case remove
    case retryInstall
    case retryRemove
    case retryVersionCheck
    case revealInFinder(String)
    case connectCodex
    case disconnectCodex
}

/// Operational state of one discovered CLI in the panel.
enum AgentInstallStatus: Equatable, Sendable {
    case notInstalled(note: String? = nil)
    case preparing
    case installing
    case ready(justInstalled: Bool)
    case disabledByUser
    case removing
    case appMoved
    case pluginFolderMissing
    case foreignConflict
    case configUnreadable(file: String, unchanged: Bool = true)
    case versionCheckFailed
    case installFailed(message: String, detail: String?)
    case removeFailed(message: String, detail: String?)
    case claudePartialInstall
    case claudePartialRemove
    case antigravityPartialInstall(folderPath: String, detail: String?)
    case antigravityPartialRemove(folderPath: String, detail: String?)
    case antigravityIncompleteCopy(folderPath: String)
    case versionUnrecognized(isInstalled: Bool)
    case versionTooOld(isInstalled: Bool)
    case cliMissing
    /// Codex-specific states (hidden behind `AgentConnectionFeature.includesCodex`).
    case codexDefaultReady
    case codexConnected(openBeforeCount: Int)
    case codexConnectFailed
    case codexDisconnectFailed

    /// Only failed/partial command outcomes and the "Removido…" leftover note stay sticky across panel reopens.
    /// Discovery states (`cliMissing`, version checks, `ready`, plain `notInstalled`) are never held sticky.
    var isStickyOutcome: Bool {
        switch self {
        case .installFailed, .removeFailed, .claudePartialInstall, .claudePartialRemove,
             .antigravityPartialInstall, .antigravityPartialRemove, .codexConnectFailed, .codexDisconnectFailed:
            return true
        case .notInstalled(let note):
            return note != nil
        case .preparing, .installing, .removing, .ready, .disabledByUser, .appMoved,
             .pluginFolderMissing, .foreignConflict, .configUnreadable, .versionCheckFailed,
             .antigravityIncompleteCopy, .versionUnrecognized, .versionTooOld, .cliMissing,
             .codexDefaultReady, .codexConnected:
            return false
        }
    }
}

/// Full model of one discovered agent row in the panel.
struct AgentEntryState: Equatable, Identifiable, Sendable {
    var id: AgentCLIKind { agent }
    let agent: AgentCLIKind
    var executablePath: String?
    var status: AgentInstallStatus
    var lastRefusal: AgentRefusalRecord?
}

/// Exact presentation derived from an `AgentEntryState` for rendering, tooltips, and VoiceOver.
struct AgentRowPresentation: Equatable, Sendable {
    struct Capability: Equatable, Sendable {
        let label: String
        let value: String
    }

    struct ActionDisplay: Equatable, Sendable {
        let title: String
        let accessibilityLabel: String
        let action: AgentRowAction
    }

    let agent: AgentCLIKind
    let name: String
    let statusText: String?
    let statusTone: AgentNoteTone
    let primaryAction: ActionDisplay?
    let noteText: String?
    let noteTone: AgentNoteTone
    /// When `cliErrorSuffix` is non-nil (Antigravity 07), visually clamped to 2 lines with full text in tooltip & VoiceOver.
    let cliErrorSuffix: String?
    /// Full tooltip / VoiceOver detail (including full untruncated `agy` error on 07 and 22).
    let fullDetail: String?
    let secondaryAction: ActionDisplay?
    let capabilities: [Capability]
    let accessibilitySummary: String

    static func make(from entry: AgentEntryState, paths: AgentChannelPaths) -> AgentRowPresentation {
        let agent = entry.agent
        let name = agent.displayName
        var statusText: String?
        var statusTone: AgentNoteTone = .neutral
        var primaryAction: ActionDisplay?
        var noteText: String?
        var noteTone: AgentNoteTone = .neutral
        var cliErrorSuffix: String?
        var fullDetail: String?
        var secondaryAction: ActionDisplay?
        var isPaused = false
        var isTooOld = false

        func actionDisplay(_ title: String, _ action: AgentRowAction, preposition: String = "no") -> ActionDisplay {
            let cleanTitle = title.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            return ActionDisplay(title: title, accessibilityLabel: "\(cleanTitle) \(preposition) \(name)", action: action)
        }

        switch entry.status {
        case .notInstalled(let note):
            primaryAction = actionDisplay("Instalar…", .install)
            noteText = note ?? entry.lastRefusal?.panelNote
            noteTone = .neutral

        case .preparing:
            statusText = "Preparando…"
            statusTone = .neutral

        case .installing:
            statusText = "Instalando…"
            statusTone = .neutral

        case .ready(let justInstalled):
            statusText = "Pronto"
            statusTone = .success
            primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            noteText = entry.lastRefusal?.panelNote ?? (justInstalled ? "Vale quando o \(name) abrir de novo." : nil)
            noteTone = .neutral

        case .disabledByUser:
            isPaused = true
            statusText = "Em pausa"
            statusTone = .warning
            primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            noteText = AgentConnectionCopy.disabledByUserNote(for: agent)
            noteTone = .neutral

        case .removing:
            statusText = "Removendo…"
            statusTone = .neutral

        case .appMoved:
            primaryAction = actionDisplay("Reinstalar…", .reinstall)
            noteText = "O Nexo mudou de pasta. O auxiliar do \(name) aponta para o lugar antigo."
            noteTone = .failure

        case .pluginFolderMissing:
            primaryAction = actionDisplay("Reinstalar…", .reinstall)
            noteText = "Faltam arquivos do auxiliar do \(name). Reinstale para voltar a usar."
            noteTone = .failure

        case .foreignConflict:
            noteTone = .failure
            switch agent {
            case .claudeCode:
                noteText = "Já existe uma origem \(paths.channel.claudeMarketplaceName) em ~/.claude/settings.json que não é deste app. Nada mudou."
            case .antigravity:
                noteText = "Já existe um plugin \(paths.channel.pluginName) em \(paths.antigravityDisplayInstalledPath) que não é deste app. Nada mudou."
            case .codex:
                noteText = "Já existe um item \(paths.channel.pluginName) em ~/.codex/config.toml que não é deste app. Nada mudou."
            }

        case .configUnreadable(let file, let unchanged):
            noteText = AgentConnectionCopy.unreadableConfigNote(file: file, unchanged: unchanged)
            noteTone = .failure

        case .versionCheckFailed:
            primaryAction = actionDisplay("Tentar de novo", .retryVersionCheck)
            noteText = AgentConnectionCopy.didNotRespondNote(for: agent)
            noteTone = .failure

        case .installFailed(let message, let detail):
            primaryAction = actionDisplay("Tentar de novo", .retryInstall)
            noteText = message
            noteTone = .failure
            if agent == .antigravity, let detail, !detail.isEmpty {
                cliErrorSuffix = "Erro do agy: \(detail)"
                fullDetail = "\(message) Erro do agy: \(detail)"
            }

        case .removeFailed(let message, let detail):
            primaryAction = actionDisplay("Tentar de novo", .retryRemove)
            noteText = message
            noteTone = .failure
            if agent == .antigravity, let detail, !detail.isEmpty {
                cliErrorSuffix = "Erro do agy: \(detail)"
                fullDetail = "\(message) Erro do agy: \(detail)"
            }

        case .claudePartialInstall:
            primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            noteText = "Ficou pela metade. A origem do Nexo entrou em ~/.claude/settings.json, mas o plugin não foi instalado. Remova e instale de novo."
            noteTone = .failure

        case .claudePartialRemove:
            primaryAction = actionDisplay("Tentar de novo", .retryRemove)
            noteText = "O plugin saiu, mas a origem do Nexo continua em ~/.claude/settings.json."
            noteTone = .failure

        case .antigravityPartialInstall(let folderPath, let detail):
            primaryAction = actionDisplay("Tentar de novo", .retryInstall)
            noteText = "A instalação falhou, e a pasta do Nexo não pôde ser apagada. Ela está em \(paths.antigravityDisplayInstalledPath), e o Antigravity ainda pode carregá-la."
            noteTone = .failure
            if let detail, !detail.isEmpty {
                fullDetail = "Erro do agy: \(detail)"
            }
            secondaryAction = ActionDisplay(
                title: "Mostrar no Finder",
                accessibilityLabel: "Mostrar pasta do Antigravity no Finder",
                action: .revealInFinder(folderPath)
            )

        case .antigravityPartialRemove(let folderPath, let detail):
            primaryAction = actionDisplay("Tentar de novo", .retryRemove)
            noteText = "A remoção falhou, e a pasta do Nexo não pôde ser apagada. Ela está em \(paths.antigravityDisplayInstalledPath), e o Antigravity ainda pode carregá-la."
            noteTone = .failure
            if let detail, !detail.isEmpty {
                fullDetail = "Erro do agy: \(detail)"
            }
            secondaryAction = ActionDisplay(
                title: "Mostrar no Finder",
                accessibilityLabel: "Mostrar pasta do Antigravity no Finder",
                action: .revealInFinder(folderPath)
            )

        case .antigravityIncompleteCopy(let folderPath):
            noteText = "A pasta \(paths.antigravityDisplayInstalledPath) está incompleta, e o Nexo não a apagou. Para instalar, confira a pasta, mova-a para o Lixo e abra o painel de novo."
            noteTone = .failure
            secondaryAction = ActionDisplay(
                title: "Mostrar no Finder",
                accessibilityLabel: "Mostrar pasta do Antigravity no Finder",
                action: .revealInFinder(folderPath)
            )

        case .versionUnrecognized(let isInstalled):
            isPaused = true
            statusText = "Em pausa"
            statusTone = .warning
            if isInstalled {
                primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            }
            noteTone = .neutral
            if agent == .codex {
                noteText = "O Codex mudou de versão, e esta versão do Nexo ainda não a reconhece. Por enquanto, “nexo codex” abre o Codex comum, sem ligação."
            } else {
                noteText = "O \(name) mudou de versão, e esta versão do Nexo ainda não a reconhece."
            }

        case .versionTooOld(let isInstalled):
            isTooOld = true
            if isInstalled {
                primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            }
            noteText = "Esta versão do \(name) não tem suporte à conexão."
            noteTone = .neutral

        case .cliMissing:
            noteText = "O \(name) não foi encontrado neste Mac."
            noteTone = .failure

        case .codexDefaultReady:
            statusText = "Pronto"
            statusTone = .success
            noteText = "Abra com “nexo codex”. O comando “codex” continua como é."
            noteTone = .neutral

        case .codexConnected(let openBeforeCount):
            statusText = "Pronto"
            statusTone = .success
            if openBeforeCount == 0 {
                noteText = "Ligado também com “codex”."
            } else if openBeforeCount == 1 {
                noteText = "Ligado também com “codex”. 1 Codex aberto antes disso não está ligado."
            } else {
                noteText = "Ligado também com “codex”. \(openBeforeCount) Codex abertos antes disso não estão ligados."
            }
            noteTone = .neutral
            secondaryAction = ActionDisplay(
                title: "Desligar com “codex”…",
                accessibilityLabel: "Desligar com “codex” no Codex",
                action: .disconnectCodex
            )

        case .codexConnectFailed:
            primaryAction = actionDisplay("Tentar de novo", .connectCodex)
            noteText = "Não foi ligado. O Codex não conseguiu gravar em ~/.codex/config.toml. “nexo codex” continua funcionando."
            noteTone = .failure

        case .codexDisconnectFailed:
            primaryAction = actionDisplay("Tentar de novo", .retryRemove)
            noteText = "Não foi desligado. O Codex não conseguiu gravar em ~/.codex/config.toml, e a configuração continua como estava."
            noteTone = .failure
        }

        let available: String
        if isTooOld {
            available = "Não disponível nesta versão"
        } else if isPaused {
            available = "Em pausa"
        } else {
            available = "Disponível"
        }
        let receiveValue = agent.supportsReceivingWireQuestions ? available : "Não disponível nesta CLI"
        let capabilities = [
            Capability(label: "Continuar entre agentes", value: available),
            Capability(label: "Fazer perguntas pelo cabo", value: available),
            Capability(label: "Receber perguntas pelo cabo", value: receiveValue),
        ]

        var spokenParts = [name]
        if let statusText { spokenParts.append(statusText) }
        if let noteText {
            if let fullDetail {
                if fullDetail.hasPrefix(noteText) {
                    spokenParts.append(fullDetail)
                } else {
                    spokenParts.append("\(noteText) \(fullDetail)")
                }
            } else {
                spokenParts.append(noteText)
            }
        } else if let fullDetail {
            spokenParts.append(fullDetail)
        }
        spokenParts.append(contentsOf: capabilities.map { "\($0.label): \($0.value)" })

        return AgentRowPresentation(
            agent: agent,
            name: name,
            statusText: statusText,
            statusTone: statusTone,
            primaryAction: primaryAction,
            noteText: noteText,
            noteTone: noteTone,
            cliErrorSuffix: cliErrorSuffix,
            fullDetail: fullDetail,
            secondaryAction: secondaryAction,
            capabilities: capabilities,
            accessibilitySummary: spokenParts.joined(separator: ". ")
        )
    }
}

/// Writes and maintains Nexo's plugin folders inside the channel's data directory (`0700` dirs, `0600` files, `O_NOFOLLOW`).
enum AgentPluginWriter {
    enum WriteFailure: Error, Equatable, Sendable {
        case symlinkDetected
        case ioError
    }

    static func writeClaudePlugin(paths: AgentChannelPaths) throws(WriteFailure) {
        let root = paths.claudePluginDirectory
        let marketplaceFolder = root.appending(path: ".claude-plugin", directoryHint: .isDirectory)
        let pluginFolder = root.appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
        let pluginManifestFolder = pluginFolder.appending(path: ".claude-plugin", directoryHint: .isDirectory)

        try ensurePrivateDirectoryChain(from: paths.dataBase, to: marketplaceFolder)
        try ensurePrivateDirectoryChain(from: paths.dataBase, to: pluginManifestFolder)

        let marketplaceObject: [String: Any] = [
            "name": paths.channel.claudeMarketplaceName,
            "owner": ["name": paths.channel.appDisplayName],
            "plugins": [[
                "name": paths.channel.pluginName,
                "source": "./" + paths.channel.pluginName,
                "description": "Conecta o Claude Code aos outros agentes no Nexo.",
            ]],
        ]
        let pluginObject: [String: Any] = [
            "name": paths.channel.pluginName,
            "version": normalizedSemver(paths.appVersion),
            "description": "Conecta o Claude Code aos outros agentes no Nexo.",
        ]
        let mcpObject: [String: Any] = [
            "mcpServers": [
                paths.channel.pluginName: [
                    "command": paths.cleanMCPHelperPath,
                    "args": [] as [String],
                ],
            ],
        ]

        try writeJSONAtomically(marketplaceObject, to: marketplaceFolder.appending(path: "marketplace.json"))
        try writeJSONAtomically(pluginObject, to: pluginManifestFolder.appending(path: "plugin.json"))
        try writeJSONAtomically(mcpObject, to: pluginFolder.appending(path: ".mcp.json"))
    }

    static func writeAntigravityPlugin(paths: AgentChannelPaths) throws(WriteFailure) {
        let root = paths.antigravityPluginDirectory
        try ensurePrivateDirectoryChain(from: paths.dataBase, to: root)

        let pluginObject: [String: Any] = [
            "name": paths.channel.pluginName,
            "displayName": paths.channel.appDisplayName,
            "version": normalizedSemver(paths.appVersion),
            "description": "Conecta o Antigravity aos outros agentes no Nexo.",
            "author": "Nexo",
        ]
        let mcpObject: [String: Any] = [
            "mcpServers": [
                paths.channel.pluginName: [
                    "command": paths.cleanMCPHelperPath,
                    "args": [] as [String],
                ],
            ],
        ]
        let hookHandler: [String: Any] = [
            "type": "command",
            "command": paths.antigravityHookCommand,
            "timeout": 5,
        ]
        let hooksObject: [String: Any] = [
            paths.channel.pluginName: [
                "SessionStart": [hookHandler],
                "Stop": [hookHandler],
            ],
        ]

        try writeJSONAtomically(pluginObject, to: root.appending(path: "plugin.json"))
        try writeJSONAtomically(mcpObject, to: root.appending(path: "mcp_config.json"))
        try writeJSONAtomically(hooksObject, to: root.appending(path: "hooks.json"))
    }

    static func normalizedSemver(_ raw: String) -> String {
        if let parsed = AgentCLIVersion.parse(from: raw) {
            return parsed.text
        }
        return ["1", "0", "0"].joined(separator: ".")
    }

    static func ensurePrivateDirectoryChain(from base: URL, to target: URL) throws(WriteFailure) {
        let basePath = AgentTextSanitizer.stripTrailingSlash(base.standardizedFileURL.path(percentEncoded: false))
        let targetPath = AgentTextSanitizer.stripTrailingSlash(target.standardizedFileURL.path(percentEncoded: false))
        guard targetPath == basePath || targetPath.hasPrefix(basePath + "/") else {
            throw .ioError
        }
        let relative = targetPath == basePath ? "" : String(targetPath.dropFirst(basePath.count + 1))
        var current = basePath
        try ensureSinglePrivateDirectory(current)
        if !relative.isEmpty {
            for component in relative.split(separator: "/") {
                current += "/" + component
                try ensureSinglePrivateDirectory(current)
            }
        }
    }

    private static func ensureSinglePrivateDirectory(_ rawPath: String) throws(WriteFailure) {
        let path = AgentTextSanitizer.stripTrailingSlash(rawPath)
        var info = stat()
        if lstat(path, &info) == 0 {
            if (info.st_mode & S_IFMT) == S_IFLNK { throw .symlinkDetected }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw .ioError }
            if (info.st_mode & 0o077) != 0 { _ = chmod(path, info.st_mode & 0o7700) }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw .ioError
        }
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw .ioError }
        if (info.st_mode & 0o077) != 0 { _ = chmod(path, info.st_mode & 0o7700) }
    }

    private static func writeJSONAtomically(_ object: [String: Any], to fileURL: URL) throws(WriteFailure) {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else {
            throw .ioError
        }
        var payload = data
        payload.append(UInt8(ascii: "\n"))
        let directory = AgentTextSanitizer.stripTrailingSlash(fileURL.deletingLastPathComponent().path(percentEncoded: false))
        let targetPath = AgentTextSanitizer.stripTrailingSlash(fileURL.path(percentEncoded: false))
        var existing = stat()
        if lstat(targetPath, &existing) == 0, (existing.st_mode & S_IFMT) == S_IFLNK {
            throw .symlinkDetected
        }
        let tempPath = directory + "/." + UUID().uuidString + ".tmp"
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .ioError }
        defer { unlink(tempPath) }

        let written = payload.withUnsafeBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let count = Self.posixWrite(fd, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += count
            }
            return true
        }
        let chmodOK = fchmod(fd, 0o600) == 0
        let syncOK = fsync(fd) == 0
        _ = close(fd)
        guard written, chmodOK, syncOK else { throw .ioError }
        guard Self.posixRename(tempPath, targetPath) == 0 else { throw .ioError }
    }

    private static func posixWrite(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, pointer, count)
        #else
        Glibc.write(fd, pointer, count)
        #endif
    }

    private static func posixRename(_ from: String, _ to: String) -> Int32 {
        #if canImport(Darwin)
        Darwin.rename(from, to)
        #else
        Glibc.rename(from, to)
        #endif
    }
}

/// Strictly read-only inspector for user CLI configuration files (never edits user configs).
/// Follows symlinks for user dotfiles (`settings.json`, `import_manifest.json`), distinguishes missing vs unreadable,
/// and enforces strict ownership without following a symlink on Nexo's own Antigravity plugin folder before cleanup.
enum AgentDiskInspector {
    private static let maxConfigBytes = 2 << 20

    struct Inspection: Equatable, Sendable {
        let diskState: AgentDiskState
        let fingerprint: String
    }

    private enum RawFileRead {
        case missing
        case unreadable
        case data(Data)
    }

    private enum JSONObjectRead {
        case missing
        case unreadable
        case object([String: Any], Data)
    }

    static func inspect(_ agent: AgentCLIKind, paths: AgentChannelPaths) -> Inspection {
        switch agent {
        case .claudeCode:
            return inspectClaude(paths: paths)
        case .antigravity:
            return inspectAntigravity(paths: paths)
        case .codex:
            return inspectCodex(paths: paths)
        }
    }

    private static func inspectClaude(paths: AgentChannelPaths) -> Inspection {
        let settingsRead = readUserJSON(paths.claudeSettingsFile)
        let knownRead = readUserJSON(paths.claudeKnownMarketplacesFile)
        let localMarketplaceData = readPrivateRegularFile(
            paths.claudePluginDirectory
                .appending(path: ".claude-plugin", directoryHint: .isDirectory)
                .appending(path: "marketplace.json", directoryHint: .notDirectory)
        )
        let localPluginData = readPrivateRegularFile(
            paths.claudePluginDirectory
                .appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
                .appending(path: ".claude-plugin", directoryHint: .isDirectory)
                .appending(path: "plugin.json", directoryHint: .notDirectory)
        )
        let localMCPData = readPrivateRegularFile(
            paths.claudePluginDirectory
                .appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
                .appending(path: ".mcp.json", directoryHint: .notDirectory)
        )

        let fingerprint = [
            jsonFingerprint(settingsRead),
            jsonFingerprint(knownRead),
            fingerprintPart(localMarketplaceData),
            fingerprintPart(localPluginData),
            fingerprintPart(localMCPData),
            paths.normalizedPath(paths.cleanMCPHelperPath),
        ].joined(separator: "|")

        if case .unreadable = settingsRead {
            return Inspection(diskState: .configUnreadable(file: "~/.claude/settings.json"), fingerprint: fingerprint)
        }
        if case .unreadable = knownRead {
            return Inspection(
                diskState: .configUnreadable(file: "~/.claude/plugins/known_marketplaces.json"),
                fingerprint: fingerprint
            )
        }

        let settingsJSON: [String: Any]? = if case .object(let obj, _) = settingsRead { obj } else { nil }
        let knownJSON: [String: Any]? = if case .object(let obj, _) = knownRead { obj } else { nil }

        let marketplaceName = paths.channel.claudeMarketplaceName
        let pluginSpec = paths.channel.claudePluginSpec
        let expectedMarketplaceDir = paths.normalizedPath(paths.claudePluginPath)

        let marketplaceOwnership = classifyClaudeMarketplace(
            name: marketplaceName,
            expectedDirectory: expectedMarketplaceDir,
            settingsJSON: settingsJSON,
            knownJSON: knownJSON,
            paths: paths
        )

        let enabledPlugins = settingsJSON?["enabledPlugins"] as? [String: Any]
        let enabledValue = enabledPlugins?[pluginSpec] as? Bool

        switch marketplaceOwnership {
        case .foreign:
            return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
        case .missing:
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        case .ours:
            if enabledValue == false {
                return Inspection(diskState: .disabledByUser, fingerprint: fingerprint)
            }
            guard enabledValue == true else {
                return Inspection(diskState: .claudeMarketplaceOnly, fingerprint: fingerprint)
            }
            // Claude Code 2.1.358 reads the plugin directly from our folder (`readFromFolder`).
            guard localMarketplaceData != nil,
                  localPluginData != nil,
                  let localMCPData,
                  let localCommand = extractMCPCommand(from: localMCPData, serverName: paths.channel.pluginName)
            else {
                return Inspection(diskState: .pluginFolderMissing, fingerprint: fingerprint)
            }
            let expectedHelper = paths.normalizedPath(paths.cleanMCPHelperPath)
            if paths.normalizedPath(localCommand) != expectedHelper {
                return Inspection(diskState: .appMoved, fingerprint: fingerprint)
            }
            return Inspection(diskState: .ready, fingerprint: fingerprint)
        }
    }

    private enum MarketplaceOwnership {
        case missing
        case ours
        case foreign
    }

    /// Checks BOTH `settings.json` and `known_marketplaces.json`. If either names a foreign source, returns `.foreign`.
    private static func classifyClaudeMarketplace(
        name: String,
        expectedDirectory: String,
        settingsJSON: [String: Any]?,
        knownJSON: [String: Any]?,
        paths: AgentChannelPaths
    ) -> MarketplaceOwnership {
        var sawOurs = false
        if let extra = settingsJSON?["extraKnownMarketplaces"] as? [String: Any],
           let entry = extra[name] {
            if matchesClaudeDirectory(entry, expectedDirectory: expectedDirectory, paths: paths) {
                sawOurs = true
            } else {
                return .foreign
            }
        }
        if let known = knownJSON?[name] {
            if matchesClaudeDirectory(known, expectedDirectory: expectedDirectory, paths: paths) {
                sawOurs = true
            } else {
                return .foreign
            }
        }
        return sawOurs ? .ours : .missing
    }

    private static func matchesClaudeDirectory(
        _ entry: Any,
        expectedDirectory: String,
        paths: AgentChannelPaths
    ) -> Bool {
        guard let dictionary = entry as? [String: Any] else { return false }
        if let source = dictionary["source"] as? [String: Any] {
            let sourceKind = source["source"] as? String
            if let rawPath = source["path"] as? String,
               sourceKind == nil || sourceKind == "directory" {
                let matchesSource = paths.normalizedPath(rawPath) == expectedDirectory
                if let installLocation = dictionary["installLocation"] as? String {
                    return matchesSource && paths.normalizedPath(installLocation) == expectedDirectory
                }
                return matchesSource
            }
            return false
        }
        if let rawPath = dictionary["path"] as? String {
            return paths.normalizedPath(rawPath) == expectedDirectory
        }
        if let installLocation = dictionary["installLocation"] as? String {
            return paths.normalizedPath(installLocation) == expectedDirectory
        }
        return false
    }

    private static func inspectAntigravity(paths: AgentChannelPaths) -> Inspection {
        let installedPath = paths.antigravityInstalledPluginPath
        let installedDir = paths.antigravityInstalledPluginFolder
        let manifestRead = readUserJSON(paths.antigravityImportManifestFile)
        let configRead = readUserJSON(paths.antigravityConfigFile)
        let pluginData = readPrivateRegularFile(installedDir.appending(path: "plugin.json"))
        let mcpData = readPrivateRegularFile(installedDir.appending(path: "mcp_config.json"))
        let hooksData = readPrivateRegularFile(installedDir.appending(path: "hooks.json"))

        let fingerprint = [
            jsonFingerprint(manifestRead),
            jsonFingerprint(configRead),
            fingerprintPart(pluginData),
            fingerprintPart(mcpData),
            fingerprintPart(hooksData),
            String(directoryKindCode(installedPath)),
            paths.normalizedPath(paths.cleanMCPHelperPath),
        ].joined(separator: "|")

        if case .unreadable = manifestRead {
            return Inspection(
                diskState: .configUnreadable(file: "~/.gemini/config/import_manifest.json"),
                fingerprint: fingerprint
            )
        }

        var info = stat()
        let exists = lstat(installedPath, &info) == 0
        guard exists else {
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        }
        guard isOwnedAntigravityPluginDirectory(paths: paths) else {
            if isLikelyIncompleteNexoAntigravityCopy(paths: paths, manifestRead: manifestRead) {
                return Inspection(diskState: .antigravityIncompleteCopy, fingerprint: fingerprint)
            }
            return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
        }

        // Antigravity requires BOTH the owned plugin folder AND an active entry in `import_manifest.json`.
        guard case .object(let manifestJSON, _) = manifestRead,
              hasAntigravityManifestImport(named: paths.channel.pluginName, in: manifestJSON)
        else {
            return Inspection(diskState: .antigravityFolderOnly, fingerprint: fingerprint)
        }

        guard let mcpData,
              let command = extractMCPCommand(from: mcpData, serverName: paths.channel.pluginName),
              let hooksData,
              let hookCommands = extractAntigravityHookCommands(from: hooksData, pluginName: paths.channel.pluginName)
        else {
            return Inspection(diskState: .antigravityFolderOnly, fingerprint: fingerprint)
        }

        let expectedHelper = paths.normalizedPath(paths.cleanMCPHelperPath)
        let expectedHook = paths.antigravityHookCommand
        if paths.normalizedPath(command) != expectedHelper
            || hookCommands.sessionStart != expectedHook
            || hookCommands.stop != expectedHook {
            return Inspection(diskState: .appMoved, fingerprint: fingerprint)
        }

        if case .object(let configJSON, _) = configRead,
           isAntigravityPluginDisabled(named: paths.channel.pluginName, in: configJSON) {
            return Inspection(diskState: .disabledByUser, fingerprint: fingerprint)
        }
        return Inspection(diskState: .ready, fingerprint: fingerprint)
    }

    static func hasAntigravityManifestEntry(paths: AgentChannelPaths) -> Bool {
        guard case .object(let manifestJSON, _) = readUserJSON(paths.antigravityImportManifestFile) else {
            return false
        }
        return hasAntigravityManifestImport(named: paths.channel.pluginName, in: manifestJSON)
    }

    private static func hasAntigravityManifestImport(named pluginName: String, in manifest: [String: Any]) -> Bool {
        guard let imports = manifest["imports"] as? [[String: Any]] else { return false }
        return imports.contains { ($0["name"] as? String) == pluginName }
    }

    /// Distinguishes a cut/truncated copy of Nexo's own plugin folder from a genuinely foreign plugin,
    /// without relaxing the strict deletion criteria in `isOwnedAntigravityPluginDirectory`.
    private static func isLikelyIncompleteNexoAntigravityCopy(
        paths: AgentChannelPaths,
        manifestRead: JSONObjectRead,
        expectedUID: uid_t = getuid()
    ) -> Bool {
        let folderPath = paths.antigravityInstalledPluginPath
        var folderInfo = stat()
        guard lstat(folderPath, &folderInfo) == 0,
              (folderInfo.st_mode & S_IFMT) == S_IFDIR,
              folderInfo.st_uid == expectedUID
        else { return false }

        let folder = paths.antigravityInstalledPluginFolder
        let pluginURL = folder.appending(path: "plugin.json")
        let pluginPath = AgentTextSanitizer.stripTrailingSlash(pluginURL.path(percentEncoded: false))
        let mcpURL = folder.appending(path: "mcp_config.json")
        let mcpPath = AgentTextSanitizer.stripTrailingSlash(mcpURL.path(percentEncoded: false))

        var mcpInfo = stat()
        let mcpExists = lstat(mcpPath, &mcpInfo) == 0
        if mcpExists {
            guard (mcpInfo.st_mode & S_IFMT) == S_IFREG else { return false }
            if let mcpData = readPrivateRegularFile(mcpURL),
               parseJSONObject(mcpData) != nil {
                // Valid JSON in mcp_config.json that does not point to Nexo's server/helper is foreign.
                guard let command = extractMCPCommand(from: mcpData, serverName: paths.channel.pluginName),
                      URL(filePath: AgentTextSanitizer.stripTrailingSlash(command)).lastPathComponent == "nexo-mcp"
                else {
                    return false
                }
            }
        }

        var pluginInfo = stat()
        if lstat(pluginPath, &pluginInfo) == 0 {
            guard (pluginInfo.st_mode & S_IFMT) == S_IFREG else { return false }
            if let pluginData = readPrivateRegularFile(pluginURL),
               let pluginJSON = parseJSONObject(pluginData) {
                return (pluginJSON["name"] as? String) == paths.channel.pluginName
                    && (pluginJSON["author"] as? String) == "Nexo"
            }
            // Truncated/unparseable `plugin.json` inside a user-owned folder with no foreign `mcp_config.json`.
            return true
        }

        // `plugin.json` is absent: treat as cut Nexo copy only if folder is empty or contains exclusively Nexo plugin files.
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folderPath) else { return false }
        if names.isEmpty { return true }
        let expectedNames: Set<String> = ["mcp_config.json", "hooks.json", ".DS_Store"]
        guard names.allSatisfy({ expectedNames.contains($0) || ($0.hasPrefix(".") && $0.hasSuffix(".tmp")) }) else {
            return false
        }
        let inManifest: Bool = if case .object(let manifestJSON, _) = manifestRead {
            hasAntigravityManifestImport(named: paths.channel.pluginName, in: manifestJSON)
        } else {
            false
        }
        return inManifest || mcpExists || names.contains("hooks.json")
    }

    private static func isAntigravityPluginDisabled(named pluginName: String, in config: [String: Any]) -> Bool {
        if let disabled = config["disabledPlugins"] as? [String], disabled.contains(pluginName) {
            return true
        }
        if let plugins = config["plugins"] as? [String: Any],
           let entry = plugins[pluginName] as? [String: Any] {
            if (entry["enabled"] as? Bool) == false || (entry["disabled"] as? Bool) == true {
                return true
            }
        }
        return false
    }

    private static func extractAntigravityHookCommands(
        from data: Data,
        pluginName: String
    ) -> (sessionStart: String, stop: String)? {
        guard let root = parseJSONObject(data),
              let definition = root[pluginName] as? [String: Any],
              let startHandlers = definition["SessionStart"] as? [[String: Any]],
              let stopHandlers = definition["Stop"] as? [[String: Any]],
              let startCommand = startHandlers.first?["command"] as? String,
              let stopCommand = stopHandlers.first?["command"] as? String
        else { return nil }
        return (sessionStart: startCommand, stop: stopCommand)
    }

    private static func inspectCodex(paths: AgentChannelPaths) -> Inspection {
        let configRead = readUserRawFile(paths.codexConfigFile)
        let fingerprint = [
            rawFingerprint(configRead),
            paths.normalizedPath(paths.cleanMCPHelperPath),
        ].joined(separator: "|")
        switch configRead {
        case .missing:
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        case .unreadable:
            return Inspection(diskState: .configUnreadable(file: "~/.codex/config.toml"), fingerprint: fingerprint)
        case .data(let configData):
            guard let text = String(data: configData, encoding: .utf8) else {
                return Inspection(diskState: .configUnreadable(file: "~/.codex/config.toml"), fingerprint: fingerprint)
            }
            let sectionHeader = "[mcp_servers.\(paths.channel.pluginName)]"
            guard text.contains(sectionHeader) else {
                return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
            }
            if text.contains(paths.cleanMCPHelperPath) {
                return Inspection(diskState: .ready, fingerprint: fingerprint)
            }
            if text.contains("nexo-mcp") {
                return Inspection(diskState: .appMoved, fingerprint: fingerprint)
            }
            return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
        }
    }

    static func claudePluginVersion(paths: AgentChannelPaths) -> String? {
        let pluginFile = paths.claudePluginDirectory
            .appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
            .appending(path: ".claude-plugin", directoryHint: .isDirectory)
            .appending(path: "plugin.json", directoryHint: .notDirectory)
        guard let data = readPrivateRegularFile(pluginFile),
              let json = parseJSONObject(data) else { return nil }
        return json["version"] as? String
    }

    /// Strict ownership check before deleting a leftover Antigravity plugin folder on CLI failure:
    /// target folder itself MUST be a real directory (never a symlink, verified without trailing slash) owned by `expectedUID`;
    /// ancestor dotfiles directories MAY be symlinks; `plugin.json` MUST be a regular file (`O_NOFOLLOW`) naming this channel
    /// with `"author": "Nexo"`. If `mcp_config.json` is present, its server command must also point to `nexo-mcp`
    /// (partial copies with only `plugin.json` are still recognized as ours).
    static func isOwnedAntigravityPluginDirectory(
        paths: AgentChannelPaths,
        expectedUID: uid_t = getuid()
    ) -> Bool {
        let folderPath = paths.antigravityInstalledPluginPath
        var folderInfo = stat()
        guard lstat(folderPath, &folderInfo) == 0,
              (folderInfo.st_mode & S_IFMT) == S_IFDIR,
              folderInfo.st_uid == expectedUID
        else { return false }

        guard let pluginData = readPrivateRegularFile(paths.antigravityInstalledPluginFolder.appending(path: "plugin.json")),
              let pluginJSON = parseJSONObject(pluginData),
              (pluginJSON["name"] as? String) == paths.channel.pluginName,
              (pluginJSON["author"] as? String) == "Nexo"
        else { return false }

        let mcpURL = paths.antigravityInstalledPluginFolder.appending(path: "mcp_config.json")
        var mcpInfo = stat()
        let mcpPath = AgentTextSanitizer.stripTrailingSlash(mcpURL.path(percentEncoded: false))
        if lstat(mcpPath, &mcpInfo) == 0 {
            guard let mcpData = readPrivateRegularFile(mcpURL),
                  let command = extractMCPCommand(from: mcpData, serverName: paths.channel.pluginName),
                  URL(filePath: AgentTextSanitizer.stripTrailingSlash(command)).lastPathComponent == "nexo-mcp"
            else { return false }
        }
        return true
    }

    /// Removes stale `.leaving-<uuid>` folders left behind inside `pluginsRoot` if the app closed between rename and deletion.
    /// Only inspects direct children of a real `pluginsRoot` directory owned by `expectedUID`, never follows symlinks,
    /// and deletes only real directories owned by `expectedUID`.
    static func cleanStaleLeavingDirectories(
        paths: AgentChannelPaths,
        expectedUID: uid_t = getuid()
    ) {
        let rootPath = AgentTextSanitizer.stripTrailingSlash(paths.pluginsRoot.path(percentEncoded: false))
        var rootInfo = stat()
        guard lstat(rootPath, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              rootInfo.st_uid == expectedUID
        else { return }

        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: rootPath) else { return }
        for name in entries where name.hasPrefix(".leaving-") {
            let candidate = rootPath + "/" + name
            var childInfo = stat()
            guard lstat(candidate, &childInfo) == 0,
                  (childInfo.st_mode & S_IFMT) == S_IFDIR,
                  childInfo.st_uid == expectedUID
            else { continue }
            try? FileManager.default.removeItem(atPath: candidate)
        }
    }

    /// Removes ONLY our verified Antigravity plugin folder after a failed `agy` command, never touching `import_manifest.json`.
    /// Returns `true` if the folder is verified gone afterward.
    static func removeOwnedAntigravityPluginDirectoryIfPresent(
        paths: AgentChannelPaths,
        expectedUID: uid_t = getuid()
    ) -> Bool {
        cleanStaleLeavingDirectories(paths: paths, expectedUID: expectedUID)
        let folderPath = paths.antigravityInstalledPluginPath
        var info = stat()
        if lstat(folderPath, &info) != 0 {
            return errno == ENOENT
        }
        guard isOwnedAntigravityPluginDirectory(paths: paths, expectedUID: expectedUID) else {
            return false
        }
        // It leaves in one step or stays whole. Deleting it in place empties it first, and what is left when the folder
        // around it is locked could no longer be told as ours.
        let ensuredRoot = (try? AgentPluginWriter.ensurePrivateDirectoryChain(from: paths.dataBase, to: paths.pluginsRoot)) != nil
        if ensuredRoot {
            let leaving = paths.pluginsRoot.appending(path: ".leaving-\(UUID().uuidString)").path(percentEncoded: false)
            if rename(folderPath, leaving) == 0 {
                try? FileManager.default.removeItem(atPath: leaving)
            } else if errno == EXDEV {
                try? FileManager.default.removeItem(atPath: folderPath)
            }
        }
        return lstat(folderPath, &info) != 0 && errno == ENOENT
    }

    private static func extractMCPCommand(from data: Data, serverName: String) -> String? {
        guard let root = parseJSONObject(data),
              let servers = root["mcpServers"] as? [String: Any],
              let server = servers[serverName] as? [String: Any],
              let command = server["command"] as? String
        else { return nil }
        return command
    }

    private static func parseJSONObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Reads a user config file, following symlinks (dotfiles) and distinguishing missing from unreadable/invalid JSON.
    private static func readUserJSON(_ url: URL) -> JSONObjectRead {
        switch readUserRawFile(url) {
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .data(let data):
            guard let object = parseJSONObject(data) else { return .unreadable }
            return .object(object, data)
        }
    }

    private static func readUserRawFile(_ url: URL) -> RawFileRead {
        let path = AgentTextSanitizer.stripTrailingSlash(url.path(percentEncoded: false))
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .unreadable
        }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= maxConfigBytes
        else { return .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maxConfigBytes + 1), data.count <= maxConfigBytes else {
            return .unreadable
        }
        return .data(data)
    }

    /// Reads a file inside Nexo's own plugin directory without following symlinks.
    private static func readPrivateRegularFile(_ url: URL) -> Data? {
        let path = AgentTextSanitizer.stripTrailingSlash(url.path(percentEncoded: false))
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= maxConfigBytes
        else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maxConfigBytes + 1), data.count <= maxConfigBytes else {
            return nil
        }
        return data
    }

    private static func directoryKindCode(_ rawPath: String) -> Int {
        let path = AgentTextSanitizer.stripTrailingSlash(rawPath)
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return 1
        case S_IFLNK: return 2
        case S_IFREG: return 3
        default: return 4
        }
    }

    private static func jsonFingerprint(_ read: JSONObjectRead) -> String {
        switch read {
        case .missing: "missing"
        case .unreadable: "unreadable"
        case .object(_, let data): fingerprintPart(data)
        }
    }

    private static func rawFingerprint(_ read: RawFileRead) -> String {
        switch read {
        case .missing: "missing"
        case .unreadable: "unreadable"
        case .data(let data): fingerprintPart(data)
        }
    }

    private static func fingerprintPart(_ data: Data?) -> String {
        guard let data else { return "missing" }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(data.count):\(String(hash, radix: 16))"
    }
}

/// Plans install/uninstall commands and executes them with re-read checks, disk truth after every step, rollback, and error translation.
struct AgentConnectionService: Sendable {
    static let commandTimeout = Duration.seconds(30)
    static let versionTimeout = Duration.seconds(5)
    static let commandOutputLimit = 64 << 10
    static let versionOutputLimit = 4 << 10

    enum PrepareResult: Equatable, Sendable {
        case confirm(AgentConfirmationRequest)
        case blocked(AgentInstallStatus)
    }

    enum ExecuteInstallResult: Equatable, Sendable {
        case finished(AgentInstallStatus)
        /// Disk state or command plan changed while the confirmation dialog was open: ask again.
        case changedNeedsReconfirmation(AgentConfirmationRequest)
    }

    let paths: AgentChannelPaths
    let runner: any AgentCLIRunning
    let includesCodex: Bool

    init(
        paths: AgentChannelPaths,
        runner: any AgentCLIRunning = SystemAgentCLIRunner(),
        includesCodex: Bool = AgentConnectionFeature.includesCodex
    ) {
        self.paths = paths
        self.runner = runner
        self.includesCodex = includesCodex
    }

    /// Updates Nexo's own Claude Code plugin folder on app launch when the plugin is already installed and its folder
    /// points to an older helper path or version, with no prompt and no CLI command. Never re-enables a disabled plugin
    /// and never recreates a missing plugin folder silently.
    @discardableResult
    func syncInstalledClaudePluginIfNeeded() -> Bool {
        let inspection = AgentDiskInspector.inspect(.claudeCode, paths: paths)
        switch inspection.diskState {
        case .appMoved:
            return (try? AgentPluginWriter.writeClaudePlugin(paths: paths)) != nil
        case .ready:
            guard AgentDiskInspector.claudePluginVersion(paths: paths) != AgentPluginWriter.normalizedSemver(paths.appVersion) else {
                return false
            }
            return (try? AgentPluginWriter.writeClaudePlugin(paths: paths)) != nil
        default:
            return false
        }
    }

    /// Discovers installed CLIs in the user's shell PATH, checks versions, and reads disk states.
    func discover(previousRefusals: [AgentCLIKind: AgentRefusalRecord] = [:]) async -> [AgentEntryState] {
        let searchPaths = await runner.searchPaths(home: paths.cleanHome)
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.cleanHome, paths: searchPaths)
        let candidates: [AgentCLIKind] = includesCodex
            ? [.claudeCode, .codex, .antigravity]
            : [.claudeCode, .antigravity]

        var entries: [AgentEntryState] = []
        for agent in candidates {
            guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
                continue
            }
            let status = await inspectEntryStatus(agent, executable: executable, environment: environment)
            entries.append(AgentEntryState(
                agent: agent,
                executablePath: executable,
                status: status,
                lastRefusal: previousRefusals[agent]
            ))
        }
        return entries
    }

    /// Re-runs ONLY the version check and disk inspection for one CLI (used by "Tentar de novo" on `.versionCheckFailed`).
    func recheckAgent(_ agent: AgentCLIKind) async -> AgentInstallStatus {
        let searchPaths = await runner.searchPaths(home: paths.cleanHome)
        guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
            return .cliMissing
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.cleanHome, paths: searchPaths)
        return await inspectEntryStatus(agent, executable: executable, environment: environment)
    }

    /// Read-only preparation: validates CLI, version, and disk state, and builds the confirmation request.
    /// Never writes the plugin folder before the user confirms.
    func prepareInstall(for agent: AgentCLIKind) async -> PrepareResult {
        let searchPaths = await runner.searchPaths(home: paths.cleanHome)
        guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
            return .blocked(.cliMissing)
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.cleanHome, paths: searchPaths)
        let inspection = AgentDiskInspector.inspect(agent, paths: paths)

        if case .configUnreadable(let file) = inspection.diskState {
            return .blocked(.configUnreadable(file: file))
        }
        if inspection.diskState == .foreignConflict {
            return .blocked(.foreignConflict)
        }
        if inspection.diskState == .antigravityIncompleteCopy {
            return .blocked(.antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath))
        }
        if inspection.diskState == .disabledByUser {
            return .blocked(.disabledByUser)
        }

        let versionStatus = await checkVersion(agent, executable: executable, environment: environment)
        switch versionStatus {
        case .supported:
            break
        case .didNotRespond:
            return .blocked(.versionCheckFailed)
        case .unrecognized:
            return .blocked(.versionUnrecognized(isInstalled: isInstalledState(inspection.diskState)))
        case .tooOld:
            return .blocked(.versionTooOld(isInstalled: isInstalledState(inspection.diskState)))
        }

        let plan = buildInstallPlan(for: agent, executable: executable, inspection: inspection)
        switch agent {
        case .claudeCode:
            return .confirm(.installClaude(plan))
        case .antigravity:
            return .confirm(.installAntigravity(plan))
        case .codex:
            return .confirm(.connectCodex(plan))
        }
    }

    /// Re-reads disk state before writing or executing; if changed, returns `.changedNeedsReconfirmation`;
    /// otherwise writes the plugin folder and executes commands, deciding final status from disk.
    func executeInstall(confirmed plan: AgentInstallPlan) async -> ExecuteInstallResult {
        let searchPaths = await runner.searchPaths(home: paths.cleanHome)
        guard let executable = runner.findExecutable(named: plan.agent.binaryName, in: searchPaths) else {
            return .finished(.cliMissing)
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.cleanHome, paths: searchPaths)
        let currentInspection = AgentDiskInspector.inspect(plan.agent, paths: paths)
        if case .configUnreadable(let file) = currentInspection.diskState {
            return .finished(.configUnreadable(file: file))
        }
        if currentInspection.diskState == .foreignConflict {
            return .finished(.foreignConflict)
        }
        if currentInspection.diskState == .antigravityIncompleteCopy {
            return .finished(.antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath))
        }
        if currentInspection.diskState == .disabledByUser {
            return .finished(.disabledByUser)
        }

        let freshPlan = buildInstallPlan(for: plan.agent, executable: executable, inspection: currentInspection)
        if freshPlan.snapshot != plan.snapshot {
            switch plan.agent {
            case .claudeCode:
                return .changedNeedsReconfirmation(.installClaude(freshPlan))
            case .antigravity:
                return .changedNeedsReconfirmation(.installAntigravity(freshPlan))
            case .codex:
                return .changedNeedsReconfirmation(.connectCodex(freshPlan))
            }
        }

        // Clean any leftover `.leaving-<uuid>` directories from an earlier interrupted removal.
        AgentDiskInspector.cleanStaleLeavingDirectories(paths: paths)

        // Write our own plugin folder ONLY after the user confirmed and pre-flight matched.
        do {
            switch plan.agent {
            case .claudeCode:
                try AgentPluginWriter.writeClaudePlugin(paths: paths)
            case .antigravity:
                try AgentPluginWriter.writeAntigravityPlugin(paths: paths)
            case .codex:
                break
            }
        } catch {
            return .finished(writePluginFailureStatus(for: plan.agent))
        }

        switch plan.agent {
        case .claudeCode:
            return .finished(await runClaudeInstall(plan: plan, environment: environment))
        case .antigravity:
            return .finished(await runAntigravityInstall(plan: plan, environment: environment))
        case .codex:
            return .finished(await runCodexConnect(plan: plan, environment: environment))
        }
    }

    /// Executes removal for the given agent, always re-reading disk afterwards to decide the real resulting state.
    func executeUninstall(for agent: AgentCLIKind) async -> AgentInstallStatus {
        let searchPaths = await runner.searchPaths(home: paths.cleanHome)
        guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
            return .cliMissing
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.cleanHome, paths: searchPaths)
        let currentInspection = AgentDiskInspector.inspect(agent, paths: paths)
        if case .configUnreadable(let file) = currentInspection.diskState {
            return .configUnreadable(file: file)
        }
        if currentInspection.diskState == .foreignConflict {
            return .foreignConflict
        }
        if currentInspection.diskState == .antigravityIncompleteCopy {
            return .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath)
        }
        if currentInspection.diskState == .notInstalled {
            return .notInstalled()
        }

        AgentDiskInspector.cleanStaleLeavingDirectories(paths: paths)

        switch agent {
        case .claudeCode:
            return await runClaudeUninstall(
                executable: executable,
                initialState: currentInspection.diskState,
                environment: environment
            )
        case .antigravity:
            return await runAntigravityUninstall(executable: executable, environment: environment)
        case .codex:
            return await runCodexDisconnect(executable: executable, environment: environment)
        }
    }

    // MARK: Planning

    func buildInstallPlan(
        for agent: AgentCLIKind,
        executable: String,
        inspection: AgentDiskInspector.Inspection
    ) -> AgentInstallPlan {
        let commands: [[String]]
        let displayCommands: [String]
        let targetFiles: [String]
        let isReinstall: Bool

        switch agent {
        case .claudeCode:
            let folderPath = paths.claudePluginPath
            let displayFolder = AgentTextSanitizer.shellDisplayPath(folderPath, home: paths.cleanHome)
            if inspection.diskState == .appMoved || inspection.diskState == .pluginFolderMissing {
                isReinstall = true
                commands = [
                    ["plugin", "uninstall", paths.channel.claudePluginSpec],
                    ["plugin", "install", paths.channel.claudePluginSpec],
                ]
                displayCommands = [
                    "claude plugin uninstall \(paths.channel.claudePluginSpec)",
                    "claude plugin install \(paths.channel.claudePluginSpec)",
                ]
            } else {
                isReinstall = false
                commands = [
                    ["plugin", "marketplace", "add", folderPath],
                    ["plugin", "install", paths.channel.claudePluginSpec],
                ]
                displayCommands = [
                    "claude plugin marketplace add \\",
                    "  \(displayFolder)",
                    "claude plugin install \(paths.channel.claudePluginSpec)",
                ]
            }
            targetFiles = ["~/.claude/settings.json", "~/.claude/plugins/"]

        case .antigravity:
            let folderPath = paths.antigravityPluginPath
            let displayFolder = AgentTextSanitizer.shellDisplayPath(folderPath, home: paths.cleanHome)
            isReinstall = inspection.diskState == .appMoved || inspection.diskState == .pluginFolderMissing
            commands = [
                ["plugin", "install", folderPath],
            ]
            displayCommands = [
                "agy plugin install \\",
                "  \(displayFolder)",
            ]
            targetFiles = [
                paths.antigravityDisplayInstalledPath,
                "~/.gemini/config/import_manifest.json",
            ]

        case .codex:
            let displayHelper = AgentTextSanitizer.shellDisplayPath(paths.cleanMCPHelperPath, home: paths.cleanHome)
            isReinstall = inspection.diskState == .appMoved
            commands = [
                ["mcp", "add", paths.channel.pluginName, "--", paths.cleanMCPHelperPath],
            ]
            displayCommands = [
                "codex mcp add \(paths.channel.pluginName) -- \\",
                "  \(displayHelper)",
            ]
            targetFiles = ["~/.codex/config.toml"]
        }

        let snapshot = AgentPreFlightSnapshot(
            agent: agent,
            executablePath: executable,
            diskState: inspection.diskState,
            configFingerprint: inspection.fingerprint,
            commands: commands
        )
        return AgentInstallPlan(
            agent: agent,
            executablePath: executable,
            isReinstall: isReinstall,
            commands: commands,
            displayCommands: displayCommands,
            targetFiles: targetFiles,
            snapshot: snapshot
        )
    }

    // MARK: Execution (disk is always re-read as the source of truth)

    private func runClaudeInstall(plan: AgentInstallPlan, environment: [String: String]) async -> AgentInstallStatus {
        guard plan.commands.count == 2 else {
            return .installFailed(
                message: "Não foi instalado. O Claude Code não conseguiu gravar em ~/.claude/settings.json. O plugin do Nexo não está ligado.",
                detail: nil
            )
        }
        let step1 = await runCommand(executable: plan.executablePath, arguments: plan.commands[0], environment: environment)
        let afterStep1 = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
        if case .configUnreadable(let file) = afterStep1 { return .configUnreadable(file: file, unchanged: false) }
        if afterStep1 == .foreignConflict { return .foreignConflict }

        if plan.isReinstall {
            // Reinstall step 1 is `plugin uninstall`: only proceed to step 2 if uninstall actually cleared the plugin.
            let step1Failed: Bool
            let step1Failure: AgentCLIRunFailure?
            let step1Output: AgentCLIRunResult?
            switch step1 {
            case .failure(.notFound): return .cliMissing
            case .failure(let failure):
                step1Failed = true; step1Failure = failure; step1Output = nil
            case .success(let output):
                step1Failed = output.exitCode != 0; step1Failure = nil; step1Output = output
            }
            if step1Failed {
                // `executeInstall` already refreshed our plugin folder before running `uninstall`.
                // If disk confirms the plugin is installed and pointing to the current helper, trust disk.
                if afterStep1 == .ready { return .ready(justInstalled: true) }
                if afterStep1 == .disabledByUser { return .disabledByUser }
                if afterStep1 != .claudeMarketplaceOnly && afterStep1 != .notInstalled {
                    return .installFailed(
                        message: translateClaudeInstallFailure(failure: step1Failure, result: step1Output),
                        detail: step1Output.flatMap(sanitizedDetail)
                    )
                }
            }
        } else {
            // Fresh install step 1 is `marketplace add`.
            let step1Succeeded: Bool
            let step1Failure: AgentCLIRunFailure?
            let step1Output: AgentCLIRunResult?
            switch step1 {
            case .failure(.notFound): return .cliMissing
            case .failure(let failure):
                step1Succeeded = false; step1Failure = failure; step1Output = nil
            case .success(let output):
                step1Succeeded = output.exitCode == 0; step1Failure = nil; step1Output = output
            }

            if !step1Succeeded {
                if afterStep1 == .ready { return .ready(justInstalled: true) }
                if afterStep1 == .claudeMarketplaceOnly {
                    return await rollbackClaudeMarketplace(
                        executable: plan.executablePath,
                        environment: environment,
                        failure: step1Failure,
                        result: step1Output,
                        wasReinstall: false
                    )
                }
                return .installFailed(
                    message: translateClaudeInstallFailure(failure: step1Failure, result: step1Output),
                    detail: step1Output.flatMap(sanitizedDetail)
                )
            }
            // Exited 0, but verify disk actually has the marketplace (or already ready).
            if afterStep1 == .ready { return .ready(justInstalled: true) }
            if afterStep1 != .claudeMarketplaceOnly {
                return .installFailed(
                    message: translateClaudeInstallFailure(failure: nil, result: step1Output),
                    detail: step1Output.flatMap(sanitizedDetail)
                )
            }
        }

        let step2 = await runCommand(executable: plan.executablePath, arguments: plan.commands[1], environment: environment)
        let afterStep2 = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
        if case .configUnreadable(let file) = afterStep2 { return .configUnreadable(file: file, unchanged: false) }
        if afterStep2 == .foreignConflict { return .foreignConflict }
        // Regardless of exit code or timeout, if disk confirms installed and ready, trust disk.
        if afterStep2 == .ready { return .ready(justInstalled: true) }
        if afterStep2 == .disabledByUser { return .disabledByUser }

        let step2Failure: AgentCLIRunFailure?
        let step2Output: AgentCLIRunResult?
        switch step2 {
        case .failure(.notFound): return .cliMissing
        case .failure(let failure):
            step2Failure = failure; step2Output = nil
        case .success(let output):
            step2Failure = nil; step2Output = output
        }

        if afterStep2 == .claudeMarketplaceOnly {
            return await rollbackClaudeMarketplace(
                executable: plan.executablePath,
                environment: environment,
                failure: step2Failure,
                result: step2Output,
                wasReinstall: plan.isReinstall
            )
        }
        return .installFailed(
            message: translateClaudeInstallFailure(failure: step2Failure, result: step2Output),
            detail: step2Output.flatMap(sanitizedDetail)
        )
    }

    private func rollbackClaudeMarketplace(
        executable: String,
        environment: [String: String],
        failure: AgentCLIRunFailure?,
        result: AgentCLIRunResult?,
        wasReinstall: Bool
    ) async -> AgentInstallStatus {
        _ = await runCommand(
            executable: executable,
            arguments: ["plugin", "marketplace", "remove", paths.channel.claudeMarketplaceName],
            environment: environment
        )
        let afterRollback = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
        if case .configUnreadable(let file) = afterRollback { return .configUnreadable(file: file, unchanged: false) }
        if afterRollback == .claudeMarketplaceOnly {
            return wasReinstall ? .claudePartialRemove : .claudePartialInstall
        }
        return .installFailed(
            message: translateClaudeInstallFailure(failure: failure, result: result),
            detail: result.flatMap(sanitizedDetail)
        )
    }

    private func runClaudeUninstall(
        executable: String,
        initialState: AgentDiskState,
        environment: [String: String]
    ) async -> AgentInstallStatus {
        if initialState != .claudeMarketplaceOnly {
            let step1 = await runCommand(
                executable: executable,
                arguments: ["plugin", "uninstall", paths.channel.claudePluginSpec],
                environment: environment
            )
            let afterStep1 = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
            if case .configUnreadable(let file) = afterStep1 { return .configUnreadable(file: file, unchanged: false) }
            if afterStep1 == .notInstalled { return .notInstalled() }
            if afterStep1 != .claudeMarketplaceOnly {
                switch step1 {
                case .failure(.notFound):
                    return .cliMissing
                case .failure(let failure):
                    return .removeFailed(message: translateClaudeRemoveFailure(failure: failure, result: nil), detail: nil)
                case .success(let output):
                    return .removeFailed(
                        message: translateClaudeRemoveFailure(failure: nil, result: output),
                        detail: sanitizedDetail(output)
                    )
                }
            }
        }

        let step2 = await runCommand(
            executable: executable,
            arguments: ["plugin", "marketplace", "remove", paths.channel.claudeMarketplaceName],
            environment: environment
        )
        let afterStep2 = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
        if case .configUnreadable(let file) = afterStep2 { return .configUnreadable(file: file, unchanged: false) }
        if afterStep2 == .notInstalled { return .notInstalled() }
        if case .failure(.notFound) = step2 { return .cliMissing }
        return .claudePartialRemove
    }

    private func runAntigravityInstall(plan: AgentInstallPlan, environment: [String: String]) async -> AgentInstallStatus {
        guard let arguments = plan.commands.first else {
            return .installFailed(message: "Não foi instalado. Nada do Nexo ficou no Antigravity.", detail: nil)
        }
        let outcome = await runCommand(executable: plan.executablePath, arguments: arguments, environment: environment)
        let afterDisk = AgentDiskInspector.inspect(.antigravity, paths: paths).diskState
        if case .configUnreadable(let file) = afterDisk { return .configUnreadable(file: file, unchanged: false) }
        if afterDisk == .foreignConflict { return .foreignConflict }
        if afterDisk == .antigravityIncompleteCopy {
            return .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath)
        }
        // Regardless of exit code or timeout, if BOTH folder (with hooks + mcp) AND manifest are valid on disk, it succeeded.
        if afterDisk == .ready { return .ready(justInstalled: true) }
        if afterDisk == .disabledByUser { return .disabledByUser }

        switch outcome {
        case .failure(.notFound):
            return .cliMissing
        case .failure(let failure):
            return handleAntigravityFailure(
                isInstall: true,
                isReinstall: plan.isReinstall,
                detail: translateGenericRunFailure(failure)
            )
        case .success(let output):
            return handleAntigravityFailure(
                isInstall: true,
                isReinstall: plan.isReinstall,
                detail: sanitizedDetail(output)
            )
        }
    }

    private func runAntigravityUninstall(executable: String, environment: [String: String]) async -> AgentInstallStatus {
        let outcome = await runCommand(
            executable: executable,
            arguments: ["plugin", "uninstall", paths.channel.pluginName],
            environment: environment
        )
        let afterDisk = AgentDiskInspector.inspect(.antigravity, paths: paths).diskState
        if case .configUnreadable(let file) = afterDisk { return .configUnreadable(file: file, unchanged: false) }
        if afterDisk == .foreignConflict { return .foreignConflict }
        if afterDisk == .antigravityIncompleteCopy {
            return .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath)
        }
        // If disk confirms the plugin folder is gone (even if command timed out or was already removed in terminal), it is removed.
        if afterDisk == .notInstalled { return .notInstalled() }

        switch outcome {
        case .failure(.notFound):
            return .cliMissing
        case .failure(let failure):
            return handleAntigravityFailure(
                isInstall: false,
                isReinstall: false,
                detail: translateGenericRunFailure(failure)
            )
        case .success(let output):
            return handleAntigravityFailure(
                isInstall: false,
                isReinstall: false,
                detail: sanitizedDetail(output)
            )
        }
    }

    private func handleAntigravityFailure(isInstall: Bool, isReinstall: Bool, detail: String?) -> AgentInstallStatus {
        let folderPath = paths.antigravityInstalledPluginPath
        let isGone = AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths)
        if isInstall {
            if isGone {
                if isReinstall {
                    return .installFailed(
                        message: "Não foi reinstalado. O auxiliar saiu do Antigravity, e pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json.",
                        detail: detail
                    )
                }
                if AgentDiskInspector.hasAntigravityManifestEntry(paths: paths) {
                    return .installFailed(
                        message: "Não foi instalado. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json.",
                        detail: detail
                    )
                }
                return .installFailed(
                    message: "Não foi instalado. Nada do Nexo ficou no Antigravity.",
                    detail: detail
                )
            }
            return .antigravityPartialInstall(folderPath: folderPath, detail: detail)
        } else {
            if isGone {
                return .notInstalled(
                    note: "Removido. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json."
                )
            }
            return .antigravityPartialRemove(folderPath: folderPath, detail: detail)
        }
    }

    private func runCodexConnect(plan: AgentInstallPlan, environment: [String: String]) async -> AgentInstallStatus {
        guard let arguments = plan.commands.first else { return .codexConnectFailed }
        let outcome = await runCommand(executable: plan.executablePath, arguments: arguments, environment: environment)
        let afterDisk = AgentDiskInspector.inspect(.codex, paths: paths).diskState
        if afterDisk == .ready { return .codexConnected(openBeforeCount: 0) }
        if case .failure(.notFound) = outcome { return .cliMissing }
        return .codexConnectFailed
    }

    private func runCodexDisconnect(executable: String, environment: [String: String]) async -> AgentInstallStatus {
        let outcome = await runCommand(
            executable: executable,
            arguments: ["mcp", "remove", paths.channel.pluginName],
            environment: environment
        )
        let afterDisk = AgentDiskInspector.inspect(.codex, paths: paths).diskState
        if afterDisk == .notInstalled { return .codexDefaultReady }
        if case .failure(.notFound) = outcome { return .cliMissing }
        return .codexDisconnectFailed
    }

    // MARK: Inspection & Error Translation

    private func inspectEntryStatus(
        _ agent: AgentCLIKind,
        executable: String,
        environment: [String: String]
    ) async -> AgentInstallStatus {
        // Nothing of Nexo is kept in the folder of Codex, so there is nothing to look for there.
        let diskState = agent == .codex ? .notInstalled : AgentDiskInspector.inspect(agent, paths: paths).diskState
        if case .configUnreadable(let file) = diskState {
            return .configUnreadable(file: file)
        }
        if diskState == .foreignConflict {
            return .foreignConflict
        }
        if diskState == .antigravityIncompleteCopy {
            return .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath)
        }

        let versionStatus = await checkVersion(agent, executable: executable, environment: environment)
        switch versionStatus {
        case .didNotRespond:
            return .versionCheckFailed
        case .unrecognized:
            return .versionUnrecognized(isInstalled: isInstalledState(diskState))
        case .tooOld:
            return .versionTooOld(isInstalled: isInstalledState(diskState))
        case .supported:
            break
        }

        switch (agent, diskState) {
        case (.codex, .notInstalled):
            return .codexDefaultReady
        case (_, .notInstalled):
            return .notInstalled()
        case (_, .ready):
            return .ready(justInstalled: false)
        case (_, .disabledByUser):
            return .disabledByUser
        case (_, .appMoved):
            return .appMoved
        case (_, .pluginFolderMissing):
            return .pluginFolderMissing
        case (_, .foreignConflict):
            return .foreignConflict
        case (_, .configUnreadable(let file)):
            return .configUnreadable(file: file)
        case (_, .claudeMarketplaceOnly):
            return .claudePartialInstall
        case (_, .antigravityFolderOnly):
            return .antigravityPartialInstall(
                folderPath: paths.antigravityInstalledPluginPath,
                detail: nil
            )
        case (_, .antigravityIncompleteCopy):
            return .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath)
        }
    }

    private func checkVersion(
        _ agent: AgentCLIKind,
        executable: String,
        environment: [String: String]
    ) async -> AgentVersionStatus {
        do {
            let output = try await runner.run(
                executable: executable,
                arguments: ["--version"],
                environment: environment,
                workingDirectory: paths.cleanHome,
                timeout: Self.versionTimeout,
                outputLimit: Self.versionOutputLimit
            )
            guard output.exitCode == 0 else { return .didNotRespond }
            let combined = output.stdout.isEmpty ? output.stderr : output.stdout
            return AgentVersionPolicy.evaluate(agent, versionOutput: combined)
        } catch {
            return .didNotRespond
        }
    }

    private func isInstalledState(_ state: AgentDiskState) -> Bool {
        switch state {
        case .ready, .disabledByUser, .appMoved, .pluginFolderMissing, .claudeMarketplaceOnly, .antigravityFolderOnly:
            return true
        case .notInstalled, .foreignConflict, .configUnreadable, .antigravityIncompleteCopy:
            return false
        }
    }

    private func writePluginFailureStatus(for agent: AgentCLIKind) -> AgentInstallStatus {
        switch agent {
        case .claudeCode:
            return .installFailed(
                message: "Não foi instalado. O Nexo não conseguiu preparar a pasta do plugin. O plugin do Nexo não está ligado.",
                detail: nil
            )
        case .antigravity:
            return .installFailed(
                message: "Não foi instalado. Nada do Nexo ficou no Antigravity.",
                detail: "não foi possível preparar a pasta do plugin"
            )
        case .codex:
            return .codexConnectFailed
        }
    }

    private func runCommand(
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) async -> Result<AgentCLIRunResult, AgentCLIRunFailure> {
        do {
            let result = try await runner.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                workingDirectory: paths.cleanHome,
                timeout: Self.commandTimeout,
                outputLimit: Self.commandOutputLimit
            )
            return .success(result)
        } catch {
            return .failure(error)
        }
    }

    private func sanitizedDetail(_ result: AgentCLIRunResult) -> String? {
        let cleaned = AgentTextSanitizer.sanitize(result.combinedErrorText, allowNewlines: false)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func translateClaudeInstallFailure(failure: AgentCLIRunFailure?, result: AgentCLIRunResult?) -> String {
        if let failure {
            switch failure {
            case .timedOut:
                return "Não foi instalado. O Claude Code demorou demais para responder. O plugin do Nexo não está ligado."
            case .outputLimitExceeded, .terminated, .notStarted, .notFound:
                return "Não foi instalado. O Claude Code não concluiu a instalação. O plugin do Nexo não está ligado."
            }
        }
        return "Não foi instalado. O Claude Code não conseguiu gravar em ~/.claude/settings.json. O plugin do Nexo não está ligado."
    }

    private func translateClaudeRemoveFailure(failure: AgentCLIRunFailure?, result: AgentCLIRunResult?) -> String {
        if let failure, failure == .timedOut {
            return "Não foi removido. O Claude Code demorou demais para responder."
        }
        return "Não foi removido. O Claude Code não conseguiu gravar em ~/.claude/settings.json."
    }

    private func translateGenericRunFailure(_ failure: AgentCLIRunFailure) -> String {
        switch failure {
        case .timedOut: "tempo esgotado"
        case .outputLimitExceeded: "saída grande demais"
        case .terminated: "comando interrompido"
        case .notStarted: "não foi possível iniciar o comando"
        case .notFound: "comando não encontrado"
        }
    }
}
