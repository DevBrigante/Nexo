import Foundation
import NexoProtocol

/// How worktrees are ordered, titled and described wherever they appear.
enum WorktreePresentation {
    static let maxBranchLength = 255
    static let subtitleSeparator = "  ·  "

    static func cleanBranch(_ text: String) -> String {
        truncateMiddle(CleanName.withoutControls(text), to: maxBranchLength)
    }

    static func title(of worktree: Worktree) -> String {
        cleanBranch(worktree.title)
    }

    static func folderName(of worktree: Worktree) -> String {
        ProgramList.name(ofFolder: worktree.path, home: "")
    }

    /// Whether both are the same worktree. Another one may take the folder of one that left.
    static func isSame(_ one: Worktree, _ other: Worktree) -> Bool {
        one.path == other.path && one.identity == other.identity
    }

    static let detached = "Sem branch ativa"
    static let checking = "Conferindo…"
    static let createTitle = "Nova worktree"
    static func actionsTitle(of worktree: Worktree) -> String { "Ações de \(title(of: worktree))" }

    /// The second line of a row: what there is to know of the worktree, and then its folder (or diff summary when available).
    /// The first is short, and the folder may have any length and gives way.
    /// `isOnly` is for a project with no other worktree.
    static func subtitleParts(
        of worktree: Worktree, isOnly: Bool, summary: WorktreeDiffSummary? = nil,
        isCleanOnly: Bool = false, hasUniqueTitle: Bool = false, isChecking: Bool = false
    ) -> (state: String?, folder: String) {
        if isChecking { return (nil, checking) }
        let main = isOnly ? "Principal" : "Branch principal"
        if let creation = creationText(worktree.creation) { return (creation, folderName(of: worktree)) }
        if isOnly, isCleanOnly, worktree.isMain, worktree.folder == .ready, worktree.branch != nil {
            return (main, "sem alterações")
        }
        if !worktree.isMain, worktree.branch != nil, let summary, let text = panelSummary(summary) {
            return (FolderBadge(worktree.folder)?.text, text)
        }
        if !worktree.isMain, worktree.branch == nil, worktree.folder == .ready, hasUniqueTitle {
            return (nil, detached)
        }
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

    static func subtitle(
        of worktree: Worktree, isOnly: Bool, summary: WorktreeDiffSummary? = nil,
        isCleanOnly: Bool = false, hasUniqueTitle: Bool = false
    ) -> String {
        let parts = subtitleParts(
            of: worktree, isOnly: isOnly, summary: summary, isCleanOnly: isCleanOnly, hasUniqueTitle: hasUniqueTitle
        )
        return [parts.state, parts.folder].compactMap { $0 }.joined(separator: subtitleSeparator)
    }

    /// What VoiceOver says of a row, whether it reads it or the arrows get to it.
    static func spokenName(
        of worktree: Worktree, isOnly: Bool, summary: WorktreeDiffSummary? = nil,
        isCleanOnly: Bool = false, hasUniqueTitle: Bool = false, isChecking: Bool = false
    ) -> String {
        if isChecking { return "\(title(of: worktree)), \(checking)" }
        if worktree.creation == .done, !worktree.isMain, worktree.branch != nil, let summary, summary.files > 0 {
            let parts = [FolderBadge(worktree.folder)?.text, spokenDiffSummary(summary)].compactMap { $0 }
            return "\(title(of: worktree)), \(parts.joined(separator: ", "))"
        }
        return "\(title(of: worktree)), \(subtitle(of: worktree, isOnly: isOnly, isCleanOnly: isCleanOnly, hasUniqueTitle: hasUniqueTitle))"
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

    // MARK: Comparison

    /// Unicode minus sign (U+2212), as used in the design.
    static let minusSign = "\u{2212}"

    static func canCompare(_ worktree: Worktree, targetBranch: String?) -> Bool {
        guard !worktree.isMain, worktree.creation == .done, worktree.folder == .ready, let source = worktree.branch,
              let targetBranch, !targetBranch.isEmpty else { return false }
        return source != targetBranch
    }

    static func diffCounts(added: Int, removed: Int) -> String {
        "+\(added)  \(minusSign)\(removed)"
    }

    static func changedFilesLabel(_ count: Int) -> String {
        count == 1 ? "1 arquivo alterado" : "\(count) arquivos alterados"
    }

    static func panelSummary(_ summary: WorktreeDiffSummary) -> String? {
        guard summary.files > 0 else { return nil }
        let files = changedFilesLabel(summary.files)
        guard summary.addedLines > 0 || summary.removedLines > 0 else { return files }
        return "\(files)   \(diffCounts(added: summary.addedLines, removed: summary.removedLines))"
    }

    static func areaSummary(_ summary: WorktreeDiffSummary) -> String? {
        guard summary.addedLines > 0 || summary.removedLines > 0 else { return nil }
        return diffCounts(added: summary.addedLines, removed: summary.removedLines)
    }

    static func modalSummary(added: Int, removed: Int, files: Int) -> String {
        "\(diffCounts(added: added, removed: removed))   \(modalFiles(files))"
    }

    static func modalFiles(_ count: Int) -> String { count == 1 ? "em 1 arquivo" : "em \(count) arquivos" }

    static func spokenDiffSummary(_ summary: WorktreeDiffSummary) -> String {
        let files = changedFilesLabel(summary.files)
        guard summary.addedLines > 0 || summary.removedLines > 0 else { return files }
        return "\(files), \(spokenLineCounts(added: summary.addedLines, removed: summary.removedLines))"
    }

    static func spokenModalSummary(added: Int, removed: Int, files: Int) -> String {
        let filesText = files == 1 ? "1 arquivo" : "\(files) arquivos"
        return "\(spokenLineCounts(added: added, removed: removed)) em \(filesText)"
    }

    static func spokenLineCounts(added: Int, removed: Int) -> String {
        let addedText = added == 1 ? "1 linha adicionada" : "\(added) linhas adicionadas"
        let removedText = removed == 1 ? "1 removida" : "\(removed) removidas"
        return "\(addedText), \(removedText)"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        let kib: Int64 = 1024
        let mib = kib * 1024
        let gib = mib * 1024
        if value < kib { return "\(value) B" }
        if value < mib { return "\(Int((Double(value) / Double(kib)).rounded())) KB" }
        if value < gib { return "\(Int((Double(value) / Double(mib)).rounded())) MB" }
        return "\(Int((Double(value) / Double(gib)).rounded())) GB"
    }

    static func binaryTitle(path: String, oldBytes: Int64?, newBytes: Int64?) -> String {
        let name = CleanName.withoutControls(URL(filePath: path).lastPathComponent)
        let label = name.isEmpty ? CleanName.withoutControls(path) : name
        switch (oldBytes, newBytes) {
        case (let old?, let new?): return "\(label)   ·   \(formatBytes(old)) → \(formatBytes(new))"
        case (nil, let new?): return "\(label)   ·   \(formatBytes(new))"
        case (let old?, nil): return "\(label)   ·   \(formatBytes(old)) → removido"
        case (nil, nil): return label
        }
    }

    static func spokenFile(_ file: DiffFile) -> String {
        switch file.kind {
        case .binary:
            let sizes: String = switch (file.oldBytes, file.newBytes) {
            case (let old?, let new?): "\(formatBytes(old)) para \(formatBytes(new))"
            case (nil, let new?): formatBytes(new)
            case (let old?, nil): "\(formatBytes(old)), removido"
            case (nil, nil): ""
            }
            return sizes.isEmpty ? "\(file.path), arquivo binário" : "\(file.path), arquivo binário, \(sizes)"
        case .tooLarge:
            return "\(file.path), arquivo grande demais"
        case .symlink:
            return "\(file.path), link simbólico"
        case .submodule:
            return "\(file.path), submódulo"
        case .text:
            return "\(file.path), \(spokenLineCounts(added: file.addedLines, removed: file.removedLines))"
        }
    }

    // MARK: Conflicts

    static func pendingConflicts(_ count: Int) -> String {
        count == 1 ? "1 conflito pendente" : "\(count) conflitos pendentes"
    }

    static func resolvedConflicts(_ count: Int, of total: Int) -> String {
        "\(count) de \(total) " + (total == 1 ? "resolvido" : "resolvidos")
    }

    static func spokenConflict(_ path: String, isResolved: Bool) -> String {
        "\(path), \(isResolved ? "resolvido" : "conflito pendente")"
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
