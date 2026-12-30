#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Single feature gate for the Codex row and screen 04 (`cliAskCodex`).
/// Flipped to `true` by 33c when `nexo codex` lands.
enum AgentConnectionFeature {
    static let includesCodex = false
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

    var pluginsRoot: URL { dataBase.appending(path: "plugins", directoryHint: .isDirectory) }
    var claudePluginDirectory: URL { pluginsRoot.appending(path: "claude", directoryHint: .isDirectory) }
    var antigravityPluginDirectory: URL { pluginsRoot.appending(path: "antigravity", directoryHint: .isDirectory) }

    var claudeSettingsFile: URL {
        URL(filePath: home, directoryHint: .isDirectory)
            .appending(path: ".claude", directoryHint: .isDirectory)
            .appending(path: "settings.json", directoryHint: .notDirectory)
    }

    var claudePluginsFolder: URL {
        URL(filePath: home, directoryHint: .isDirectory)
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
        URL(filePath: home, directoryHint: .isDirectory)
            .appending(path: ".gemini", directoryHint: .isDirectory)
            .appending(path: "config", directoryHint: .isDirectory)
    }

    var antigravityInstalledPluginFolder: URL {
        antigravityConfigFolder
            .appending(path: "plugins", directoryHint: .isDirectory)
            .appending(path: channel.pluginName, directoryHint: .isDirectory)
    }

    var antigravityImportManifestFile: URL {
        antigravityConfigFolder.appending(path: "import_manifest.json", directoryHint: .notDirectory)
    }

    var codexConfigFile: URL {
        URL(filePath: home, directoryHint: .isDirectory)
            .appending(path: ".codex", directoryHint: .isDirectory)
            .appending(path: "config.toml", directoryHint: .notDirectory)
    }

    var antigravityDisplayInstalledPath: String {
        "~/.gemini/config/plugins/\(channel.pluginName)/"
    }

    func normalizedPath(_ raw: String) -> String {
        URL(filePath: raw).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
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
    case unrecognized(String?)
}

/// Supported CLI version bounds, kept in one place for updates.
enum AgentVersionPolicy {
    static func evaluate(_ agent: AgentCLIKind, versionOutput: String) -> AgentVersionStatus {
        guard let version = AgentCLIVersion.parse(from: versionOutput) else {
            let raw = AgentTextSanitizer.sanitize(versionOutput, allowNewlines: false)
            return .unrecognized(raw.isEmpty ? nil : raw)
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
            if version < AgentCLIVersion(major: 0, minor: 1, patch: 0) { return .tooOld(version) }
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
    case appMoved
    case foreignConflict
    case claudeMarketplaceOnly
    case antigravityFolderOnly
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
    case revealInFinder(String)
    case connectCodex
    case disconnectCodex
}

/// Operational state of one discovered CLI in the panel.
enum AgentInstallStatus: Equatable, Sendable {
    case notInstalled(note: String? = nil)
    case installing
    case ready(justInstalled: Bool)
    case removing
    case appMoved
    case foreignConflict
    case installFailed(message: String, detail: String?)
    case removeFailed(message: String, detail: String?)
    case claudePartialInstall
    case claudePartialRemove
    case antigravityPartialInstall(folderPath: String, detail: String?)
    case antigravityPartialRemove(folderPath: String, detail: String?)
    case versionUnrecognized(isInstalled: Bool)
    case versionTooOld(isInstalled: Bool)
    case cliMissing
    /// Codex-specific states (hidden behind `AgentConnectionFeature.includesCodex`).
    case codexDefaultReady
    case codexConnected(openBeforeCount: Int)
    case codexConnectFailed
    case codexDisconnectFailed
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

        func actionDisplay(_ title: String, _ action: AgentRowAction, preposition: String = "no") -> ActionDisplay {
            let cleanTitle = title.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            return ActionDisplay(title: title, accessibilityLabel: "\(cleanTitle) \(preposition) \(name)", action: action)
        }

        switch entry.status {
        case .notInstalled(let note):
            primaryAction = actionDisplay("Instalar…", .install)
            noteText = note ?? entry.lastRefusal?.panelNote
            noteTone = .neutral

        case .installing:
            statusText = "Instalando…"
            statusTone = .neutral

        case .ready(let justInstalled):
            statusText = "Pronto"
            statusTone = .success
            primaryAction = actionDisplay("Remover…", .remove, preposition: "do")
            noteText = justInstalled ? "Vale quando o \(name) abrir de novo." : entry.lastRefusal?.panelNote
            noteTone = .neutral

        case .removing:
            statusText = "Removendo…"
            statusTone = .neutral

        case .appMoved:
            primaryAction = actionDisplay("Instalar de novo…", .reinstall)
            noteText = "O Nexo mudou de pasta. O auxiliar do \(name) aponta para o lugar antigo."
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
            secondaryAction = ActionDisplay(
                title: "Ligar também com “codex”…",
                accessibilityLabel: "Ligar também com “codex” no Codex",
                action: .connectCodex
            )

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
            primaryAction = actionDisplay("Tentar de novo", .disconnectCodex)
            noteText = "Não foi desligado. O Codex não conseguiu gravar em ~/.codex/config.toml, e a configuração continua como estava."
            noteTone = .failure
        }

        let available = isPaused ? "Em pausa" : "Disponível"
        let receiveValue = agent.supportsReceivingWireQuestions ? available : "Não disponível nesta CLI"
        let capabilities = [
            Capability(label: "Continuar entre agentes", value: available),
            Capability(label: "Fazer perguntas pelo cabo", value: available),
            Capability(label: "Receber perguntas pelo cabo", value: receiveValue),
        ]

        var spokenParts = [name]
        if let statusText { spokenParts.append(statusText) }
        if let fullDetail {
            spokenParts.append(fullDetail)
        } else if let noteText {
            spokenParts.append(noteText)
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
                    "command": paths.mcpHelperPath,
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
                    "command": paths.mcpHelperPath,
                    "args": [] as [String],
                ],
            ],
        ]

        try writeJSONAtomically(pluginObject, to: root.appending(path: "plugin.json"))
        try writeJSONAtomically(mcpObject, to: root.appending(path: "mcp_config.json"))
    }

    static func normalizedSemver(_ raw: String) -> String {
        if let parsed = AgentCLIVersion.parse(from: raw) {
            return parsed.text
        }
        return ["1", "0", "0"].joined(separator: ".")
    }

    private static func ensurePrivateDirectoryChain(from base: URL, to target: URL) throws(WriteFailure) {
        func trimTrailingSlash(_ path: String) -> String {
            path != "/" && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        let basePath = trimTrailingSlash(base.standardizedFileURL.path(percentEncoded: false))
        let targetPath = trimTrailingSlash(target.standardizedFileURL.path(percentEncoded: false))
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

    private static func ensureSinglePrivateDirectory(_ path: String) throws(WriteFailure) {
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
        let directory = fileURL.deletingLastPathComponent().path(percentEncoded: false)
        let targetPath = fileURL.path(percentEncoded: false)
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
/// Also performs strict ownership verification before deleting a leftover Antigravity plugin folder on failure.
enum AgentDiskInspector {
    private static let maxConfigBytes = 2 << 20

    struct Inspection: Equatable, Sendable {
        let diskState: AgentDiskState
        let fingerprint: String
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
        let settingsData = readRegularFile(paths.claudeSettingsFile)
        let knownData = readRegularFile(paths.claudeKnownMarketplacesFile)
        let installedData = readRegularFile(paths.claudeInstalledPluginsFile)
        let localMCPData = readRegularFile(
            paths.claudePluginDirectory
                .appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
                .appending(path: ".mcp.json", directoryHint: .notDirectory)
        )

        let settingsJSON = settingsData.flatMap(parseJSONObject)
        let knownJSON = knownData.flatMap(parseJSONObject)
        let installedJSON = installedData.flatMap(parseJSONObject)

        let marketplaceName = paths.channel.claudeMarketplaceName
        let pluginSpec = paths.channel.claudePluginSpec
        let expectedMarketplaceDir = paths.normalizedPath(paths.claudePluginDirectory.path(percentEncoded: false))

        let marketplaceOwnership = classifyClaudeMarketplace(
            name: marketplaceName,
            expectedDirectory: expectedMarketplaceDir,
            settingsJSON: settingsJSON,
            knownJSON: knownJSON,
            paths: paths
        )

        let enabledPlugins = settingsJSON?["enabledPlugins"] as? [String: Any]
        let isEnabled = (enabledPlugins?[pluginSpec] as? Bool) == true
        let installedEntryPath = findClaudeInstalledPluginPath(spec: pluginSpec, installedJSON: installedJSON)

        let fingerprint = [
            fingerprintPart(settingsData),
            fingerprintPart(knownData),
            fingerprintPart(installedData),
            fingerprintPart(localMCPData),
            paths.normalizedPath(paths.mcpHelperPath),
        ].joined(separator: "|")

        switch marketplaceOwnership {
        case .foreign:
            return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
        case .missing:
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        case .ours:
            if !isEnabled {
                return Inspection(diskState: .claudeMarketplaceOnly, fingerprint: fingerprint)
            }
            let expectedHelper = paths.normalizedPath(paths.mcpHelperPath)
            // Check cached installed copy first (if recorded), and always check our source plugin folder.
            if let installedEntryPath {
                let cachedMCP = URL(filePath: installedEntryPath, directoryHint: .isDirectory)
                    .appending(path: ".mcp.json", directoryHint: .notDirectory)
                if let cachedCommand = readMCPCommand(from: cachedMCP, serverName: paths.channel.pluginName),
                   paths.normalizedPath(cachedCommand) != expectedHelper {
                    return Inspection(diskState: .appMoved, fingerprint: fingerprint)
                }
            }
            if let localMCPData,
               let localCommand = extractMCPCommand(from: localMCPData, serverName: paths.channel.pluginName),
               paths.normalizedPath(localCommand) != expectedHelper {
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

    private static func classifyClaudeMarketplace(
        name: String,
        expectedDirectory: String,
        settingsJSON: [String: Any]?,
        knownJSON: [String: Any]?,
        paths: AgentChannelPaths
    ) -> MarketplaceOwnership {
        if let extra = settingsJSON?["extraKnownMarketplaces"] as? [String: Any],
           let entry = extra[name] {
            if matchesClaudeDirectory(entry, expectedDirectory: expectedDirectory, paths: paths) {
                return .ours
            }
            return .foreign
        }
        if let known = knownJSON?[name] {
            if matchesClaudeDirectory(known, expectedDirectory: expectedDirectory, paths: paths) {
                return .ours
            }
            return .foreign
        }
        return .missing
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
                return paths.normalizedPath(rawPath) == expectedDirectory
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

    private static func findClaudeInstalledPluginPath(spec: String, installedJSON: [String: Any]?) -> String? {
        guard let plugins = installedJSON?["plugins"] as? [String: Any],
              let entries = plugins[spec] else { return nil }
        if let list = entries as? [[String: Any]] {
            return list.first?["installPath"] as? String
        }
        if let single = entries as? [String: Any] {
            return single["installPath"] as? String
        }
        return nil
    }

    private static func inspectAntigravity(paths: AgentChannelPaths) -> Inspection {
        let installedDir = paths.antigravityInstalledPluginFolder
        let manifestData = readRegularFile(paths.antigravityImportManifestFile)
        let pluginData = readRegularFile(installedDir.appending(path: "plugin.json"))
        let mcpData = readRegularFile(installedDir.appending(path: "mcp_config.json"))

        let fingerprint = [
            fingerprintPart(manifestData),
            fingerprintPart(pluginData),
            fingerprintPart(mcpData),
            String(directoryKindCode(installedDir.path(percentEncoded: false))),
            paths.normalizedPath(paths.mcpHelperPath),
        ].joined(separator: "|")

        var info = stat()
        let exists = lstat(installedDir.path(percentEncoded: false), &info) == 0
        guard exists else {
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        }
        guard isOwnedAntigravityPluginDirectory(paths: paths) else {
            return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
        }
        let expectedHelper = paths.normalizedPath(paths.mcpHelperPath)
        if let mcpData,
           let command = extractMCPCommand(from: mcpData, serverName: paths.channel.pluginName),
           paths.normalizedPath(command) != expectedHelper {
            return Inspection(diskState: .appMoved, fingerprint: fingerprint)
        }
        return Inspection(diskState: .ready, fingerprint: fingerprint)
    }

    private static func inspectCodex(paths: AgentChannelPaths) -> Inspection {
        let configData = readRegularFile(paths.codexConfigFile)
        let fingerprint = [
            fingerprintPart(configData),
            paths.normalizedPath(paths.mcpHelperPath),
        ].joined(separator: "|")
        guard let configData, let text = String(data: configData, encoding: .utf8) else {
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        }
        let sectionHeader = "[mcp_servers.\(paths.channel.pluginName)]"
        guard text.contains(sectionHeader) else {
            return Inspection(diskState: .notInstalled, fingerprint: fingerprint)
        }
        if text.contains(paths.mcpHelperPath) {
            return Inspection(diskState: .ready, fingerprint: fingerprint)
        }
        if text.contains("nexo-mcp") {
            return Inspection(diskState: .appMoved, fingerprint: fingerprint)
        }
        return Inspection(diskState: .foreignConflict, fingerprint: fingerprint)
    }

    /// Strict ownership check before deleting a leftover Antigravity plugin folder on CLI failure:
    /// real directory (never a symlink), owned by current user, parent chain not symlinks,
    /// `plugin.json` names this channel with author `"Nexo"`, and `mcp_config.json` points to `nexo-mcp`.
    static func isOwnedAntigravityPluginDirectory(paths: AgentChannelPaths) -> Bool {
        let pluginsParent = paths.antigravityInstalledPluginFolder.deletingLastPathComponent()
        let configParent = pluginsParent.deletingLastPathComponent()
        for ancestor in [configParent, pluginsParent] {
            var ancestorInfo = stat()
            guard lstat(ancestor.path(percentEncoded: false), &ancestorInfo) == 0,
                  (ancestorInfo.st_mode & S_IFMT) == S_IFDIR
            else { return false }
        }
        let folderPath = paths.antigravityInstalledPluginFolder.path(percentEncoded: false)
        var folderInfo = stat()
        guard lstat(folderPath, &folderInfo) == 0,
              (folderInfo.st_mode & S_IFMT) == S_IFDIR,
              folderInfo.st_uid == getuid()
        else { return false }

        guard let pluginData = readRegularFile(paths.antigravityInstalledPluginFolder.appending(path: "plugin.json")),
              let pluginJSON = parseJSONObject(pluginData),
              (pluginJSON["name"] as? String) == paths.channel.pluginName,
              (pluginJSON["author"] as? String) == "Nexo"
        else { return false }

        guard let mcpData = readRegularFile(paths.antigravityInstalledPluginFolder.appending(path: "mcp_config.json")),
              let command = extractMCPCommand(from: mcpData, serverName: paths.channel.pluginName),
              URL(filePath: command).lastPathComponent == "nexo-mcp"
        else { return false }

        return true
    }

    /// Removes ONLY our verified Antigravity plugin folder after a failed `agy` command, never touching `import_manifest.json`.
    /// Returns `true` if the folder is verified gone afterward.
    static func removeOwnedAntigravityPluginDirectoryIfPresent(paths: AgentChannelPaths) -> Bool {
        let folderURL = paths.antigravityInstalledPluginFolder
        let folderPath = folderURL.path(percentEncoded: false)
        var info = stat()
        if lstat(folderPath, &info) != 0 {
            return errno == ENOENT
        }
        guard isOwnedAntigravityPluginDirectory(paths: paths) else {
            return false
        }
        try? FileManager.default.removeItem(at: folderURL)
        return lstat(folderPath, &info) != 0 && errno == ENOENT
    }

    private static func readMCPCommand(from fileURL: URL, serverName: String) -> String? {
        guard let data = readRegularFile(fileURL) else { return nil }
        return extractMCPCommand(from: data, serverName: serverName)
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

    private static func readRegularFile(_ url: URL) -> Data? {
        let path = url.path(percentEncoded: false)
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

    private static func directoryKindCode(_ path: String) -> Int {
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return 1
        case S_IFLNK: return 2
        case S_IFREG: return 3
        default: return 4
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

/// Plans install/uninstall commands and executes them with re-read checks, rollback, and error translation.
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

    /// Discovers installed CLIs in the user's shell PATH, checks versions, and reads disk states.
    func discover(previousRefusals: [AgentCLIKind: AgentRefusalRecord] = [:]) async -> [AgentEntryState] {
        let searchPaths = await runner.searchPaths(home: paths.home)
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.home, paths: searchPaths)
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

    /// Prepares the plugin folder and builds the confirmation request for installing (or reinstalling) an agent.
    func prepareInstall(for agent: AgentCLIKind) async -> PrepareResult {
        let searchPaths = await runner.searchPaths(home: paths.home)
        guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
            return .blocked(.cliMissing)
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.home, paths: searchPaths)
        let versionStatus = await checkVersion(agent, executable: executable, environment: environment)
        let inspection = AgentDiskInspector.inspect(agent, paths: paths)

        switch versionStatus {
        case .supported:
            break
        case .unrecognized:
            return .blocked(.versionUnrecognized(isInstalled: isInstalledState(inspection.diskState)))
        case .tooOld:
            return .blocked(.versionTooOld(isInstalled: isInstalledState(inspection.diskState)))
        }

        if inspection.diskState == .foreignConflict {
            return .blocked(.foreignConflict)
        }

        do {
            switch agent {
            case .claudeCode:
                try AgentPluginWriter.writeClaudePlugin(paths: paths)
            case .antigravity:
                try AgentPluginWriter.writeAntigravityPlugin(paths: paths)
            case .codex:
                break
            }
        } catch {
            return .blocked(writePluginFailureStatus(for: agent))
        }

        let freshInspection = AgentDiskInspector.inspect(agent, paths: paths)
        if freshInspection.diskState == .foreignConflict {
            return .blocked(.foreignConflict)
        }

        let plan = buildInstallPlan(
            for: agent,
            executable: executable,
            inspection: freshInspection
        )
        switch agent {
        case .claudeCode:
            return .confirm(.installClaude(plan))
        case .antigravity:
            return .confirm(.installAntigravity(plan))
        case .codex:
            return .confirm(.connectCodex(plan))
        }
    }

    /// Re-reads state before running; if changed, returns `.changedNeedsReconfirmation`; otherwise executes with rollback.
    func executeInstall(confirmed plan: AgentInstallPlan) async -> ExecuteInstallResult {
        let searchPaths = await runner.searchPaths(home: paths.home)
        guard let executable = runner.findExecutable(named: plan.agent.binaryName, in: searchPaths) else {
            return .finished(.cliMissing)
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.home, paths: searchPaths)
        let currentInspection = AgentDiskInspector.inspect(plan.agent, paths: paths)
        if currentInspection.diskState == .foreignConflict {
            return .finished(.foreignConflict)
        }

        let freshPlan = buildInstallPlan(
            for: plan.agent,
            executable: executable,
            inspection: currentInspection
        )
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

        switch plan.agent {
        case .claudeCode:
            return .finished(await runClaudeInstall(plan: plan, environment: environment))
        case .antigravity:
            return .finished(await runAntigravityInstall(plan: plan, environment: environment))
        case .codex:
            return .finished(await runCodexConnect(plan: plan, environment: environment))
        }
    }

    /// Executes removal for the given agent, with partial-failure handling and verified Antigravity folder cleanup.
    func executeUninstall(for agent: AgentCLIKind) async -> AgentInstallStatus {
        let searchPaths = await runner.searchPaths(home: paths.home)
        guard let executable = runner.findExecutable(named: agent.binaryName, in: searchPaths) else {
            return .cliMissing
        }
        let environment = SystemAgentCLIRunner.commandEnvironment(home: paths.home, paths: searchPaths)
        let currentInspection = AgentDiskInspector.inspect(agent, paths: paths)
        if currentInspection.diskState == .foreignConflict {
            return .foreignConflict
        }

        switch agent {
        case .claudeCode:
            return await runClaudeUninstall(executable: executable, diskState: currentInspection.diskState, environment: environment)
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

        switch agent {
        case .claudeCode:
            let folderPath = paths.claudePluginDirectory.path(percentEncoded: false)
            let displayFolder = AgentTextSanitizer.shellDisplayPath(folderPath, home: paths.home)
            if inspection.diskState == .appMoved {
                commands = [
                    ["plugin", "uninstall", paths.channel.claudePluginSpec],
                    ["plugin", "install", paths.channel.claudePluginSpec],
                ]
                displayCommands = [
                    "claude plugin uninstall \(paths.channel.claudePluginSpec)",
                    "claude plugin install \(paths.channel.claudePluginSpec)",
                ]
            } else {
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
            let folderPath = paths.antigravityPluginDirectory.path(percentEncoded: false)
            let displayFolder = AgentTextSanitizer.shellDisplayPath(folderPath, home: paths.home)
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
            let displayHelper = AgentTextSanitizer.shellDisplayPath(paths.mcpHelperPath, home: paths.home)
            commands = [
                ["mcp", "add", paths.channel.pluginName, "--", paths.mcpHelperPath],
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
            commands: commands,
            displayCommands: displayCommands,
            targetFiles: targetFiles,
            snapshot: snapshot
        )
    }

    // MARK: Execution

    private func runClaudeInstall(plan: AgentInstallPlan, environment: [String: String]) async -> AgentInstallStatus {
        guard plan.commands.count == 2 else {
            return .installFailed(
                message: "Não foi instalado. O Claude Code não conseguiu gravar em ~/.claude/settings.json. O plugin do Nexo não está ligado.",
                detail: nil
            )
        }
        let step1 = await runCommand(executable: plan.executablePath, arguments: plan.commands[0], environment: environment)
        switch step1 {
        case .failure(let failure):
            if failure == .notFound { return .cliMissing }
            return .installFailed(
                message: translateClaudeInstallFailure(failure: failure, result: nil),
                detail: nil
            )
        case .success(let output1) where output1.exitCode != 0:
            let afterStep1 = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
            if afterStep1 == .foreignConflict { return .foreignConflict }
            if afterStep1 == .claudeMarketplaceOnly { return .claudePartialInstall }
            return .installFailed(
                message: translateClaudeInstallFailure(failure: nil, result: output1),
                detail: sanitizedDetail(output1)
            )
        case .success:
            break
        }

        let step2 = await runCommand(executable: plan.executablePath, arguments: plan.commands[1], environment: environment)
        switch step2 {
        case .success(let output2) where output2.exitCode == 0:
            return .ready(justInstalled: true)
        case .failure(.notFound):
            return .cliMissing
        case .failure(let failure):
            return await rollbackClaudeMarketplace(
                executable: plan.executablePath,
                environment: environment,
                failure: failure,
                result: nil,
                wasReinstall: plan.snapshot.diskState == .appMoved
            )
        case .success(let output2):
            return await rollbackClaudeMarketplace(
                executable: plan.executablePath,
                environment: environment,
                failure: nil,
                result: output2,
                wasReinstall: plan.snapshot.diskState == .appMoved
            )
        }
    }

    private func rollbackClaudeMarketplace(
        executable: String,
        environment: [String: String],
        failure: AgentCLIRunFailure?,
        result: AgentCLIRunResult?,
        wasReinstall: Bool
    ) async -> AgentInstallStatus {
        let removeResult = await runCommand(
            executable: executable,
            arguments: ["plugin", "marketplace", "remove", paths.channel.claudeMarketplaceName],
            environment: environment
        )
        let afterRollback = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
        let rollbackSucceeded: Bool
        if case .success(let output) = removeResult, output.exitCode == 0 {
            rollbackSucceeded = afterRollback != .claudeMarketplaceOnly
        } else {
            rollbackSucceeded = afterRollback == .notInstalled
        }
        if !rollbackSucceeded || afterRollback == .claudeMarketplaceOnly {
            return wasReinstall ? .claudePartialRemove : .claudePartialInstall
        }
        return .installFailed(
            message: translateClaudeInstallFailure(failure: failure, result: result),
            detail: result.flatMap(sanitizedDetail)
        )
    }

    private func runClaudeUninstall(
        executable: String,
        diskState: AgentDiskState,
        environment: [String: String]
    ) async -> AgentInstallStatus {
        if diskState != .claudeMarketplaceOnly {
            let step1 = await runCommand(
                executable: executable,
                arguments: ["plugin", "uninstall", paths.channel.claudePluginSpec],
                environment: environment
            )
            switch step1 {
            case .failure(.notFound):
                return .cliMissing
            case .failure(let failure):
                return .removeFailed(message: translateClaudeRemoveFailure(failure: failure, result: nil), detail: nil)
            case .success(let output1) where output1.exitCode != 0:
                return .removeFailed(
                    message: translateClaudeRemoveFailure(failure: nil, result: output1),
                    detail: sanitizedDetail(output1)
                )
            case .success:
                break
            }
        }

        let step2 = await runCommand(
            executable: executable,
            arguments: ["plugin", "marketplace", "remove", paths.channel.claudeMarketplaceName],
            environment: environment
        )
        switch step2 {
        case .success(let output2) where output2.exitCode == 0:
            return .notInstalled()
        case .failure(.notFound):
            return .cliMissing
        case .failure, .success:
            let remaining = AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState
            if remaining == .notInstalled { return .notInstalled() }
            return .claudePartialRemove
        }
    }

    private func runAntigravityInstall(plan: AgentInstallPlan, environment: [String: String]) async -> AgentInstallStatus {
        guard let arguments = plan.commands.first else {
            return .installFailed(message: "Não foi instalado. Nada do Nexo ficou no Antigravity.", detail: nil)
        }
        let outcome = await runCommand(executable: plan.executablePath, arguments: arguments, environment: environment)
        switch outcome {
        case .success(let output) where output.exitCode == 0:
            return .ready(justInstalled: true)
        case .failure(.notFound):
            return .cliMissing
        case .failure(let failure):
            return handleAntigravityFailure(isInstall: true, detail: translateGenericRunFailure(failure))
        case .success(let output):
            return handleAntigravityFailure(isInstall: true, detail: sanitizedDetail(output))
        }
    }

    private func runAntigravityUninstall(executable: String, environment: [String: String]) async -> AgentInstallStatus {
        let outcome = await runCommand(
            executable: executable,
            arguments: ["plugin", "uninstall", paths.channel.pluginName],
            environment: environment
        )
        switch outcome {
        case .success(let output) where output.exitCode == 0:
            return .notInstalled()
        case .failure(.notFound):
            return .cliMissing
        case .failure(let failure):
            return handleAntigravityFailure(isInstall: false, detail: translateGenericRunFailure(failure))
        case .success(let output):
            return handleAntigravityFailure(isInstall: false, detail: sanitizedDetail(output))
        }
    }

    private func handleAntigravityFailure(isInstall: Bool, detail: String?) -> AgentInstallStatus {
        let folderPath = paths.antigravityInstalledPluginFolder.path(percentEncoded: false)
        let isGone = AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths)
        if isInstall {
            if isGone {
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
        switch outcome {
        case .success(let output) where output.exitCode == 0:
            return .codexConnected(openBeforeCount: 0)
        case .failure(.notFound):
            return .cliMissing
        case .failure, .success:
            return .codexConnectFailed
        }
    }

    private func runCodexDisconnect(executable: String, environment: [String: String]) async -> AgentInstallStatus {
        let outcome = await runCommand(
            executable: executable,
            arguments: ["mcp", "remove", paths.channel.pluginName],
            environment: environment
        )
        switch outcome {
        case .success(let output) where output.exitCode == 0:
            return .codexDefaultReady
        case .failure(.notFound):
            return .cliMissing
        case .failure, .success:
            return .codexDisconnectFailed
        }
    }

    // MARK: Inspection & Error Translation

    private func inspectEntryStatus(
        _ agent: AgentCLIKind,
        executable: String,
        environment: [String: String]
    ) async -> AgentInstallStatus {
        let inspection = AgentDiskInspector.inspect(agent, paths: paths)
        let versionStatus = await checkVersion(agent, executable: executable, environment: environment)

        switch versionStatus {
        case .unrecognized:
            return .versionUnrecognized(isInstalled: isInstalledState(inspection.diskState))
        case .tooOld:
            return .versionTooOld(isInstalled: isInstalledState(inspection.diskState))
        case .supported:
            break
        }

        switch (agent, inspection.diskState) {
        case (.codex, .notInstalled):
            return .codexDefaultReady
        case (.codex, .ready):
            return .codexConnected(openBeforeCount: 0)
        case (_, .notInstalled):
            return .notInstalled()
        case (_, .ready):
            return .ready(justInstalled: false)
        case (_, .appMoved):
            return .appMoved
        case (_, .foreignConflict):
            return .foreignConflict
        case (_, .claudeMarketplaceOnly):
            return .claudePartialInstall
        case (_, .antigravityFolderOnly):
            return .antigravityPartialInstall(
                folderPath: paths.antigravityInstalledPluginFolder.path(percentEncoded: false),
                detail: nil
            )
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
                timeout: Self.versionTimeout,
                outputLimit: Self.versionOutputLimit
            )
            let combined = output.stdout.isEmpty ? output.stderr : output.stdout
            guard output.exitCode == 0 else {
                return .unrecognized(AgentTextSanitizer.sanitize(combined, allowNewlines: false))
            }
            return AgentVersionPolicy.evaluate(agent, versionOutput: combined)
        } catch {
            return .unrecognized(nil)
        }
    }

    private func isInstalledState(_ state: AgentDiskState) -> Bool {
        switch state {
        case .ready, .appMoved, .claudeMarketplaceOnly, .antigravityFolderOnly:
            return true
        case .notInstalled, .foreignConflict:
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
