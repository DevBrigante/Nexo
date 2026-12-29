import Foundation
import NexoProtocol

/// What the person filled in to make a worktree. It outlives the form, which may close halfway.
struct WorktreeDraft: Equatable {
    /// The folder of the project.
    let project: String
    let home: String
    var base: WorktreePlan.Base
    /// The branch chosen among the ones that exist.
    var existing: String?
    /// Of the new branch.
    private(set) var name = ""
    /// As the person wrote it. Until then the folder follows the name.
    private(set) var writtenFolder: String?
    /// Where the suggested folder goes.
    private var parent: String
    /// The one the suggestion follows. It stays while the field of the name is empty.
    private var lastName = ""
    /// The suggested folders that did not serve.
    private var refused: Set<String> = []
    /// What goes with the new branch without a commit. `nil` when nothing does.
    var files: LocalFilesChoice?

    init(project: String, home: String, base: WorktreePlan.Base) {
        self.project = project
        self.home = home
        self.base = base
        let all = Self.joining(home, "worktrees"), name = ProgramList.name(ofFolder: project, home: "")
        // The one of the disk itself has no name to give.
        parent = name == "/" ? all : Self.joining(all, name)
    }

    /// Nobody typed anything that a name could have.
    var isNameBlank: Bool { name.allSatisfy(\.isWhitespace) }

    mutating func rename(to text: String) {
        // The same letters may come in two forms, and Git would take them for two names. The keyboard of the Mac gives this one.
        name = text.precomposedStringWithCanonicalMapping
        if !isNameBlank { lastName = name }
    }

    // MARK: The folder

    mutating func writeFolder(_ text: String) { writtenFolder = text }

    /// The new folder goes inside this one, and follows the name again.
    mutating func choose(parent folder: String) {
        parent = Self.withoutEnd(folder)
        writtenFolder = nil
    }

    /// The suggested folder of this plan did not serve. `false` when there is no other, as for what the person wrote.
    mutating func avoidFolder(of plan: WorktreePlan) -> Bool {
        let before = folder(for: plan.branch)
        refused.insert(plan.folder)
        return folder(for: plan.branch) != before
    }

    /// What the field says.
    var shownFolder: String { writtenFolder ?? shown(suggestion(for: lastName)) }

    /// Where a worktree of this branch would go.
    func folder(for branch: String) -> String { writtenFolder.map(expanded) ?? suggestion(for: branch) }

    func shown(_ folder: String) -> String { TerminalFrameView.abbreviate(folder, home: home) }

    /// Named after the last part of the branch or, when that one is taken, after all of it.
    private func suggestion(for branch: String) -> String {
        guard let last = branch.split(separator: "/").last else { return parent }
        let short = Self.joining(parent, String(last))
        return refused.contains(short) ? Self.joining(parent, branch.replacingOccurrences(of: "/", with: "-")) : short
    }

    private func expanded(_ text: String) -> String {
        if text == "~" { return home }
        return Self.withoutEnd(text.hasPrefix("~/") ? home + text.dropFirst() : text)
    }

    private static func joining(_ folder: String, _ name: String) -> String { folder == "/" ? "/" + name : folder + "/" + name }

    private static func withoutEnd(_ folder: String) -> String {
        var folder = folder
        while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
        return folder
    }

    // MARK: The plan

    /// `nil` without a name.
    var newPlan: WorktreePlan? {
        guard !isNameBlank else { return nil }
        return WorktreePlan(project: project, start: .new(branch: name, from: base), folder: folder(for: name))
    }

    /// What was chosen is for another plan, or can no longer be asked for.
    var needsFilesReview: Bool {
        guard let files else { return false }
        return files.list == nil || files.list?.plan != newPlan
    }

    var existingPlan: WorktreePlan? {
        existing.map { WorktreePlan(project: project, start: .existing(branch: $0), folder: folder(for: $0)) }
    }
}

/// The files the person chose to take to a new worktree.
struct LocalFilesChoice: Equatable {
    /// What the service had to offer, and for which plan.
    struct List: Equatable {
        let plan: WorktreePlan
        let preview: LocalFilesPreview
    }

    /// `nil` once the service no longer takes anything of it.
    private(set) var list: List?
    private(set) var picked: Set<UUID>

    init(_ list: List, picked: Set<UUID>) {
        self.list = list
        self.picked = picked
    }

    /// As they were listed.
    var ids: [UUID] { list?.preview.files.map(\.id).filter(picked.contains) ?? [] }

    /// The service takes each list once.
    mutating func forget() {
        list = nil
        picked = []
    }
}

extension WorktreePlan {
    var branch: String {
        switch start {
        case .new(let branch, _), .existing(let branch): branch
        }
    }

    /// What the area says of where it came from. A branch that existed came from nowhere.
    var origin: String? {
        if case .new(_, let base) = start { base.title } else { nil }
    }

    /// The branch this worktree started from, persisted on the area as default comparison target.
    var originBranch: String? {
        if case .new(_, .branch(let name)) = start { name } else { nil }
    }

    var isNew: Bool {
        if case .new = start { true } else { false }
    }
}

extension WorktreePlan.Base {
    /// A commit is told as in the list of the worktrees.
    var title: String {
        switch self {
        case .branch(let name): WorktreePresentation.cleanBranch(name)
        case .commit(let commit): String(commit.prefix(7))
        }
    }
}
