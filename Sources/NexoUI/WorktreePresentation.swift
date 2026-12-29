import Foundation
import NexoProtocol

/// How worktrees are ordered, titled and described wherever they appear.
enum WorktreePresentation {
    static let maxBranchLength = 255
    static let subtitleSeparator = "  ·  "

    static func cleanBranch(_ text: String) -> String {
        String(CleanName.withoutControls(text).prefix(maxBranchLength))
    }

    static func title(of worktree: Worktree) -> String {
        cleanBranch(worktree.title)
    }

    static func folderName(of worktree: Worktree) -> String {
        ProgramList.name(ofFolder: worktree.path, home: "")
    }

    static let detached = "Sem branch ativa"
    static let createTitle = "Nova worktree"

    /// The second line of a row: what there is to know of the worktree, and then its folder. The first is short, and the
    /// folder may have any length and gives way.
    /// `isOnly` is for a project with no other worktree.
    static func subtitleParts(of worktree: Worktree, isOnly: Bool) -> (state: String?, folder: String) {
        let main = isOnly ? "Principal" : "Branch principal"
        if let creation = creationText(worktree.creation) { return (creation, folderName(of: worktree)) }
        let state = [
            FolderBadge(worktree.folder)?.text, worktree.isMain ? main : nil, worktree.branch == nil ? detached : nil,
        ].compactMap { $0 }
        return (state.isEmpty ? nil : state.joined(separator: subtitleSeparator), folderName(of: worktree))
    }

    /// Of one that is not whole. Until it is, nothing else about it matters.
    private static func creationText(_ creation: Worktree.Creation) -> String? {
        switch creation {
        case .done: nil
        case .underway: "Preparando…"
        case .unfinished: "Criação interrompida"
        }
    }

    static func subtitle(of worktree: Worktree, isOnly: Bool) -> String {
        let parts = subtitleParts(of: worktree, isOnly: isOnly)
        return [parts.state, parts.folder].compactMap { $0 }.joined(separator: subtitleSeparator)
    }

    /// What VoiceOver says of a row, whether it reads it or the arrows get to it.
    static func spokenName(of worktree: Worktree, isOnly: Bool) -> String {
        "\(title(of: worktree)), \(subtitle(of: worktree, isOnly: isOnly))"
    }

    /// As Git tells them, with the main one, which it tells first, at the end.
    static func ordered(_ worktrees: [Worktree]) -> [Worktree] {
        beyondMain(worktrees) + worktrees.filter(\.isMain)
    }

    static func beyondMain(_ worktrees: [Worktree]) -> [Worktree] { worktrees.filter { !$0.isMain } }

    /// Without its folder there is nowhere to open a terminal, and all that is left to show is the area it already has.
    /// One that is not whole gets no terminal, and no area either.
    static func isEnabled(_ worktree: Worktree, hasArea: Bool) -> Bool {
        guard worktree.creation == .done else { return false }
        return worktree.folder == .ready || worktree.isCurrent || hasArea
    }

    static func isEnabled(_ worktree: Worktree, onCanvas: Set<String>) -> Bool {
        isEnabled(worktree, hasArea: onCanvas.contains(worktree.path))
    }

    static func matches(_ worktree: Worktree, activeFolder: String?) -> Bool {
        activeFolder == nil ? worktree.isCurrent : worktree.path == activeFolder
    }

    static func truncatedNotice(count: Int) -> String {
        "Mostrando \(count) worktrees."
    }

    // MARK: Branches

    static func truncatedBranchesNotice(count: Int) -> String {
        "Mostrando \(count) branches."
    }

    static func subtitle(of place: BranchPlace) -> String {
        switch place {
        case .free: "Disponível"
        case .area(_, terminals: 0): "Já aberta" + subtitleSeparator + "Ir para a área"
        case .area(_, terminals: 1): "Em uso" + subtitleSeparator + "1 terminal"
        case .area(_, let terminals): "Em uso" + subtitleSeparator + "\(terminals) terminais"
        case .elsewhere(let worktree, folder: _):
            worktree.flatMap { creationText($0.creation) } ?? "Já aberta em outra pasta"
        case .unknown: "Em uso" + subtitleSeparator + "Pasta não identificada"
        }
    }
}

/// Where a branch is, for the one who wants to use it.
enum BranchPlace: Equatable {
    /// No worktree has it.
    case free
    /// In a worktree that can come to the canvas.
    case area(Worktree, terminals: Int)
    /// In a folder where the canvas cannot go now, or that is not in the list of the worktrees.
    case elsewhere(Worktree?, folder: String)
    /// In use, and the repository does not tell a folder that can be shown.
    case unknown
}
