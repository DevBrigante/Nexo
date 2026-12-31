import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoStorage
import Testing

@Suite(.serialized, .timeLimit(.minutes(2))) struct BranchServiceSessionTests {
    private func core(_ site: BranchSite, git: GitCommand? = nil, moves: FolderMoves = .init()) -> ServiceCore {
        let git = git ?? site.git, reader = WorktreeReader(git: git)
        let service = PrivateFolder(URL(filePath: site.root + "/service"))
        let maker = WorktreeMaker(
            git: git, journal: service.subfolder("removals"), moves: moves, branchStore: service.subfolder("branches"),
            programs: { [] }
        )
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, onFinish: {}, power: FakePower(),
            readWorktrees: { await reader.read($0) }, maker: maker
        )
    }

    private func preview(_ branch: String, _ site: BranchSite, _ client: NexoClient, removing: String? = nil) async throws -> BranchDeletionPreview {
        let request = BranchDeletionRequest(project: site.project, branch: branch, removingWorktree: removing)
        let report = try await client.request(.inspectBranchDeletion(request: request), as: BranchDeletionReport.self)
        guard case .ready(let preview) = report else { throw NexoError.invalidResponse }
        return preview
    }

    @Test func `opening registers the initial branch and deletion and undo confirmations belong to their window`() async throws {
        let site = try BranchSite(primary: "initial"), service = core(site)
        let (client, _) = try window(service), (other, _) = try window(service)
        defer { client.close(); other.close() }
        _ = try await client.request(.worktrees(folder: site.project), as: WorktreeReport.self)
        try site.run("switch", "-c", "later")
        try site.run("branch", "topic")
        let result = try await client.request(.branchOverview(project: site.project), as: BranchOverviewReport.self)
        guard case .available(let overview) = result else { throw NexoError.invalidResponse }
        #expect(overview.primary == "initial")
        let check = try await preview("topic", site, client)
        let delete = Request.deleteBranch(ticket: check.ticket, allowUnintegrated: false)
        #expect(try await other.request(delete, as: BranchDeletionOutcome.self) == .problem(.reviewExpired))
        let deletion = try await client.request(delete, as: BranchDeletionOutcome.self)
        guard case .deleted(branch: "topic", let undo) = deletion else { throw NexoError.invalidResponse }
        #expect(try await client.request(delete, as: BranchDeletionOutcome.self) == .problem(.reviewExpired))
        let restore = Request.undoBranchDeletion(ticket: undo)
        #expect(try await other.request(restore, as: BranchChangeOutcome.self) == .problem(.reviewExpired))
        let lock = site.repository.records.common + "/refs/heads/topic.lock"
        try Data().write(to: URL(filePath: lock))
        #expect(try await client.request(restore, as: BranchChangeOutcome.self) == .problem(.git(.gitBusy)))
        try FileManager.default.removeItem(atPath: lock)
        #expect(try await client.request(restore, as: BranchChangeOutcome.self)
            == .changed(BranchHead(branch: "topic", commit: check.commit)))
        #expect(try await client.request(restore, as: BranchChangeOutcome.self) == .problem(.reviewExpired))
    }

    @Test(arguments: [false, true])
    func `combined removal moves the folder first and reports a concurrent branch change`(_ races: Bool) async throws {
        let site = try BranchSite()
        let linked = site.root + "/linked", trash = site.root + "/trashed"
        try site.run("worktree", "add", "-b", "topic", linked)
        try site.run("commit", "--allow-empty", "-m", "later main")
        let newer = try site.head("main").commit
        let git = if races {
            try site.gitBefore("update-ref --no-deref -d", "'\(site.git.executable)' update-ref refs/heads/topic '\(newer)'")
        } else { site.git }
        let client = try window(core(site, git: git, moves: FolderMoves(trash: { place in
            try FileManager.default.moveItem(atPath: place, toPath: trash)
            return URL(filePath: trash)
        }))).0
        defer { client.close() }

        let list = try await client.request(.worktrees(folder: site.project), as: WorktreeReport.self)
        guard case .repository(let worktrees, _) = list else { throw NexoError.invalidResponse }
        let identity = try #require(worktrees.first { $0.path == linked }?.identity)
        let removal = try await client.request(
            .inspectRemoval(folder: linked, worktree: .init(project: site.project, identity: identity), projects: [site.project]),
            as: RemovalReport.self
        )
        guard case .clean(let folder) = removal else { throw NexoError.invalidResponse }
        let branch = try await preview("topic", site, client, removing: linked)
        #expect(branch.integratedIn == "main")

        let result = try await client.request(
            .removeWorktreeAndBranch(removal: folder.ticket, deletion: branch.ticket), as: WorktreeBranchRemoval.self
        )
        #expect(result.removal == .removed(branch: "topic"))
        #expect(!FileManager.default.fileExists(atPath: linked))
        #expect(FileManager.default.fileExists(atPath: trash + "/tracked"))
        if races {
            #expect(result.deletion == .problem(.branchChanged))
            #expect(try site.head("topic").commit == newer)
        } else {
            guard case .deleted(branch: "topic", let undo)? = result.deletion else { throw NexoError.invalidResponse }
            #expect(try await client.request(.undoBranchDeletion(ticket: undo), as: BranchChangeOutcome.self)
                == .changed(BranchHead(branch: "topic", commit: branch.commit)))
        }
    }
}
