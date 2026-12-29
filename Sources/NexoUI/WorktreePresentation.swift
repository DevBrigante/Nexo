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

    /// The second line of a row: what there is to know of the worktree, and then its folder. The first is short, and the
    /// folder may have any length and gives way.
    static func subtitleParts(of worktree: Worktree) -> (state: String?, folder: String) {
        let state = [
            FolderBadge(worktree.folder)?.text, worktree.isMain ? "Principal" : nil, worktree.branch == nil ? detached : nil,
        ].compactMap { $0 }
        return (state.isEmpty ? nil : state.joined(separator: subtitleSeparator), folderName(of: worktree))
    }

    static func subtitle(of worktree: Worktree) -> String {
        let parts = subtitleParts(of: worktree)
        return [parts.state, parts.folder].compactMap { $0 }.joined(separator: subtitleSeparator)
    }

    /// Main first; the others by title without case, and by path on a tie.
    static func sorted(_ worktrees: [Worktree]) -> [Worktree] {
        worktrees.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            let order = title(of: a).caseInsensitiveCompare(title(of: b))
            if order != .orderedSame { return order == .orderedAscending }
            return a.path < b.path
        }
    }

    /// Without its folder there is nowhere to open a terminal, and all that is left to show is the area it already has.
    static func isEnabled(_ worktree: Worktree, onCanvas: Set<String>) -> Bool {
        worktree.folder == .ready || worktree.isCurrent || onCanvas.contains(worktree.path)
    }

    static func matches(_ worktree: Worktree, activeFolder: String?) -> Bool {
        activeFolder == nil ? worktree.isCurrent : worktree.path == activeFolder
    }

    static func truncatedNotice(count: Int) -> String {
        "Mostrando \(count) worktrees."
    }
}
