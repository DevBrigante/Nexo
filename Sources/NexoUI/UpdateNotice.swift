enum UpdateNotice: Equatable, Sendable {
    case searching, none(String), offline, available(String)
    case downloading(String, received: Int64, total: Int64), checking(String)
    case ready(String), done(String), problem(String, installing: Bool)

    var text: String {
        switch self {
        case .searching: return "Buscando atualizações…"
        case .none(let current): return "O Nexo já está na versão mais nova, a \(current)."
        case .offline: return "Não foi possível buscar atualizações. Confira a internet."
        case .available(let version): return "O Nexo \(version) está disponível."
        case .downloading(let version, let received, let total):
            let prefix = "Baixando o Nexo \(version)…"
            guard total > 0 else { return prefix }
            let unit: Int64 = 1_000_000
            return "\(prefix)  \(received / unit) de \(max(1, total / unit)) MB"
        case .checking(let version): return "Conferindo o Nexo \(version)…"
        case .ready(let version): return "O Nexo \(version) está pronto para instalar."
        case .done(let version): return "O Nexo foi atualizado para a versão \(version)."
        case .problem(let version, let installing):
            return "Não foi possível \(installing ? "instalar" : "preparar") o Nexo \(version)."
        }
    }

    var action: String? {
        switch self {
        case .searching, .downloading, .checking: "Cancelar"
        case .available, .ready: "Atualizar…"
        case .problem: "Ver detalhes"
        default: nil
        }
    }

    var isProgress: Bool {
        switch self {
        case .downloading, .checking: true
        default: false
        }
    }
}

extension UpdateFlow.State {
    var notice: UpdateNotice? {
        switch self {
        case .searching(automatic: false): .searching
        case .available(let offer, announce: true): .available(offer.release.version)
        case .downloading(let package, let received, let total):
            .downloading(package.release.version, received: received, total: total)
        case .checking(let package), .waiting(let package, _), .reviewing(let package): .checking(package.release.version)
        case .ready(let package): .ready(package.release.version)
        case .installationFailed(let offer, _): .problem(offer.release.version, installing: true)
        case .problem(let offer, let failure): .problem(offer.release.version, installing: failure == .installation)
        default: nil
        }
    }
}
