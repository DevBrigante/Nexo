import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoStorage
import NexoTestSupport
import Testing

struct BranchSite {
    let git: GitCommand
    let root: String
    let project: String
    let initial: InitialBranches

    init(primary: String = "main") throws {
        let url = TestFolder.new("local-branches")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        root = try #require(GitCommand.resolved(url.path))
        project = root + "/project"
        git = try #require(GitCommand(home: root))
        initial = InitialBranches(folder: PrivateFolder(URL(filePath: root + "/branch-state")))
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: false)
        try run("init", "-b", primary)
        try run("config", "user.name", "Test User")
        try run("config", "user.email", "test")
        try write("tracked", "base")
        try run("add", "tracked")
        try run("commit", "-m", "base")
        initial.remember(primary, in: repository.records.common)
    }

    var repository: WorktreeCreation.Repository { WorktreeCreation.Repository(project: project)! }
    var history: BranchHistory { BranchHistory(git: git, stop: GitCommand.Stop(), initial: initial) }
    var deletion: BranchDeletion { BranchDeletion(git: git, stop: GitCommand.Stop(), history: history) }

    @discardableResult
    func run(_ args: String..., in folder: String? = nil, code: Int32 = 0) throws -> String {
        let answer = try git.run(args, in: folder ?? project, until: .init(awakeFor: .seconds(30)), limit: 1 << 20, .init())
        try #require(answer.code == code, "\(args), exit \(answer.code)")
        return answer.text.trimmingCharacters(in: .newlines)
    }

    func write(_ path: String, _ text: String) throws {
        let full = URL(filePath: project + "/" + path)
        try FileManager.default.createDirectory(at: full.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: full)
    }

    func head(_ branch: String? = nil) throws -> BranchHead {
        let ref = branch.map { "refs/heads/" + $0 } ?? "HEAD"
        return BranchHead(branch: branch, commit: try run("rev-parse", "--verify", ref))
    }

    func checkout(
        _ change: BranchChange, from branch: String? = "main", writing: Bool = false, allow: Bool = false,
        busy: [String] = [], with git: GitCommand? = nil
    ) throws -> BranchChangeOutcome {
        let plan = BranchChangePlan(
            worktree: WorktreeClaim(project: project, identity: Worktree.mainIdentity), folder: project,
            expectedHead: try head(branch), change: change
        )
        let operation = BranchCheckout(git: git ?? self.git, stop: GitCommand.Stop(), history: history, plan: plan) {
            busy.map { BranchCheckout.RunningProgram(folder: $0, name: "Editor") }
        }
        return operation.run(in: repository, writing: writing, allowRunningProgram: allow) { true }
    }

    func inspectDeletion(_ branch: String, removing: String? = nil) throws -> (BranchDeletion.Snapshot, [BranchCommit]) {
        try deletion.inspect(.init(project: project, branch: branch, removingWorktree: removing))
    }

    func remove(_ seen: BranchDeletion.Snapshot, allow: Bool = false, using git: GitCommand? = nil) -> BranchDeletion.Result {
        BranchDeletion(git: git ?? self.git, stop: GitCommand.Stop(), history: history)
            .remove(seen, allowUnintegrated: allow, afterRemovingWorktree: false) { true }
    }

    func gitBefore(_ pattern: String, _ action: String) throws -> GitCommand {
        let path = root + "/git-script"
        let script = """
        #!/bin/sh
        case "$*" in
          *"\(pattern)"*) (cd '\(project)' && { \(action); }) || exit 1 ;;
        esac
        exec '\(git.executable)' "$@"
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try #require(chmod(path, 0o700) == 0)
        return GitCommand(executable: path, home: root)
    }
}

@Suite(.serialized, .timeLimit(.minutes(3))) struct BranchChangesTests {
    @Test func `the initial branch survives reopening and the primary order protects every candidate`() throws {
        let site = try BranchSite(primary: "initial")
        let reopened = InitialBranches(folder: PrivateFolder(URL(filePath: site.root + "/branch-state")))
        try site.run("switch", "-c", "later")
        reopened.remember("later", in: site.repository.records.common)
        let history = BranchHistory(git: site.git, stop: GitCommand.Stop(), initial: reopened)
        func overview() throws -> BranchOverview {
            try #require(history.overview(site.repository, until: .init(awakeFor: .seconds(30))))
        }
        #expect(try overview().primary == "initial")
        try site.run("branch", "master")
        #expect(try overview().primary == "master")
        try site.run("branch", "main")
        #expect(try overview().primary == "main")
        try site.run("branch", "default")
        try site.run("update-ref", "refs/remotes/origin/default", "HEAD")
        try site.run("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/default")
        let shown = try overview()
        #expect(shown.primary == "default")
        #expect(Set(shown.branches.filter(\.isProtected).map(\.name)) == ["initial", "main", "master", "default"])
        #expect(shown.branches.first { $0.name == "later" }?.integratedIn == "default")
        #expect(shown.integrationTarget(for: "later", origin: "master") == "master")
        #expect(shown.integrationTarget(for: "later", origin: "missing") == "default")
        for branch in ["initial", "main", "master", "default"] {
            #expect(throws: BranchProblem.protectedBranch) { try site.inspectDeletion(branch) }
        }
    }

    @Test func `deletion requires a readable primary`() throws {
        let site = try BranchSite(primary: "old")
        try site.run("switch", "-c", "new")
        try site.run("branch", "-d", "old")
        try site.run("branch", "topic")
        #expect(throws: BranchProblem.noPrimary) { try site.inspectDeletion("topic") }
    }

    @Test func `switch distinguishes tracked and new files and preserves same-base changes`() throws {
        let site = try BranchSite()
        try site.run("branch", "target")
        let target = try site.head("target")
        try site.write("new", "untracked")
        #expect(try site.checkout(.switchTo(target)) == .problem(.untrackedFiles(1)))
        try site.write("tracked", "edited")
        #expect(try site.checkout(.switchTo(target), writing: true, allow: true, busy: [site.project])
            == .problem(.changes(tracked: 1, untracked: 1)))
        #expect(try site.checkout(.create(name: "different-base", base: target), writing: true)
            == .problem(.changes(tracked: 1, untracked: 1)))
        #expect(try site.checkout(.create(name: "new-branch", base: nil)) == .ready(tracked: 1, untracked: 1))
        let previous = try site.head("main")
        #expect(try site.checkout(.create(name: "new-branch", base: nil), writing: true, busy: [site.project])
            == .changed(BranchHead(branch: "new-branch", commit: previous.commit)))
        #expect(try site.run("status", "--porcelain") == " M tracked\n?? new")
    }

    @Test func `program confirmation and read-only checks leave the reflog alone`() throws {
        let site = try BranchSite()
        try site.run("switch", "-c", "target")
        try site.write("tracked", "target")
        try site.run("commit", "-am", "target")
        try site.run("switch", "main")
        let target = try site.head("target")
        let reflog = try site.run("reflog", "show", "--format=%gs", "HEAD")
        #expect(try site.checkout(.switchTo(target), busy: [site.project]) == .problem(.programRunning(name: "Editor")))
        #expect(try site.checkout(.switchTo(target), writing: true, busy: [site.project]) == .problem(.programRunning(name: "Editor")))
        #expect(try site.checkout(.create(name: "another", base: target), writing: true, busy: [site.project]) == .problem(.programRunning(name: "Editor")))
        #expect(try site.run("reflog", "show", "--format=%gs", "HEAD") == reflog)
        #expect(try site.checkout(.switchTo(target), writing: true, allow: true, busy: [site.project]) == .changed(target))
        #expect(try String(contentsOfFile: site.project + "/tracked", encoding: .utf8) == "target")
    }

    enum Ignored: String, CaseIterable, Sendable {
        case file, ancestor, directory, trackedDirectory, symbolicLink, emptyDirectory
    }

    @Test(arguments: Ignored.allCases)
    func `ignored files stay put when a branch needs their place`(_ form: Ignored) throws {
        let site = try BranchSite()
        try site.write(".gitignore", "/ignored\n")
        if form == .trackedDirectory { try site.write("ignored/known", "tracked child") }
        try site.run("add", "-f", ".gitignore")
        if form == .trackedDirectory { try site.run("add", "-f", "ignored/known") }
        try site.run("commit", "-m", "ignore rules")
        try site.run("switch", "-c", "target")
        if form == .trackedDirectory { try site.run("rm", "-r", "ignored") }
        try site.write(form == .ancestor ? "ignored/file" : "ignored", "from Git")
        try site.run("add", "-f", "ignored")
        try site.run("commit", "-m", "introduce path")
        try site.run("switch", "main")
        let local: String
        switch form {
        case .file, .ancestor:
            local = "ignored"
            try site.write(local, "local")
        case .directory, .trackedDirectory:
            local = "ignored/a"
            try site.write(local, "local")
            try site.write("ignored/sub/b", "another local file")
        case .symbolicLink:
            local = "ignored"
            try site.write("outside", "outside")
            try site.run("add", "outside")
            try site.run("commit", "-m", "track outside fixture")
            try FileManager.default.createSymbolicLink(atPath: site.project + "/ignored", withDestinationPath: "outside")
        case .emptyDirectory:
            local = "ignored/"
            try FileManager.default.createDirectory(atPath: site.project + "/ignored", withIntermediateDirectories: false)
        }
        let target = try site.head("target"), remaining = form == .directory || form == .trackedDirectory ? 1 : 0
        let expected = BranchChangeOutcome.problem(.wouldOverwrite(first: local, remaining: remaining))
        #expect(try site.checkout(.switchTo(target)) == expected)
        #expect(try site.checkout(.switchTo(target), writing: true) == expected)
        #expect(try site.checkout(.create(name: "new-branch", base: target), writing: true) == expected)
        #expect(try site.run("symbolic-ref", "--short", "HEAD") == "main")
        #expect(FileManager.default.fileExists(atPath: site.project + "/" + local))
        if form == .symbolicLink {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: site.project + "/ignored") == "outside")
            #expect(try String(contentsOfFile: site.project + "/outside", encoding: .utf8) == "outside")
        }
    }

    @Test func `an orphaned detached HEAD can be named but cannot be abandoned`() throws {
        let site = try BranchSite()
        let main = try site.head("main")
        try site.run("checkout", "--detach", "HEAD")
        #expect(try site.checkout(.switchTo(main), from: nil) == .ready(tracked: 0, untracked: 0))
        try site.run("commit", "--allow-empty", "-m", "orphan one")
        try site.run("commit", "--allow-empty", "-m", "orphan two")
        let detached = try site.head()
        let overview = try #require(site.history.overview(site.repository, until: .init(awakeFor: .seconds(30))))
        #expect(overview.folders.first?.detachedCommits == 2)
        #expect(try site.checkout(.switchTo(main), from: nil, writing: true) == .problem(.detachedCommits(2)))
        #expect(try site.checkout(.create(name: "different-base", base: main), from: nil) == .problem(.detachedCommits(2)))
        #expect(try site.checkout(.create(name: "saved", base: nil), from: nil, writing: true)
            == .changed(BranchHead(branch: "saved", commit: detached.commit)))
    }

    @Test func `names keep their case and cannot shadow another ref or become an option`() throws {
        let site = try BranchSite()
        try site.run("branch", "Feature/topic")
        #expect(try site.checkout(.create(name: "feature/TOPIC", base: nil), writing: true) == .problem(.git(.branchExists)))
        #expect(try site.checkout(.create(name: "feature", base: nil)) == .problem(.git(.nameConflict(branch: "Feature/topic"))))
        #expect(try site.checkout(.create(name: "--force", base: nil)) == .problem(.git(.invalidName)))
        #expect(try site.checkout(.create(name: " ", base: nil)) == .problem(.git(.blankName)))
        let wrong = BranchHead(branch: "feature/topic", commit: try site.head("Feature/topic").commit)
        #expect(try site.checkout(.switchTo(wrong)) == .problem(.branchMissing))
    }

    @Test func `hooks and filters cannot run and sparse or partial indexes are refused`() throws {
        let site = try BranchSite()
        try site.run("switch", "-c", "filtered")
        try site.write(".gitattributes", "tracked filter=example\n")
        try site.run("add", ".gitattributes")
        try site.run("commit", "-m", "add filter")
        try site.run("switch", "main")
        let target = try site.head("filtered")
        let mark = site.root + "/ran-program"
        try site.run("config", "filter.example.clean", "touch '" + mark + "'; cat")
        try site.run("config", "filter.example.smudge", "touch '" + mark + "'; cat")
        #expect(try site.checkout(.switchTo(target), writing: true) == .problem(.git(.needsPrograms)))
        #expect(!FileManager.default.fileExists(atPath: mark))
        let hooks = site.project + "/.git/hooks/post-checkout"
        try Data("#!/bin/sh\ntouch '\(mark)'\n".utf8).write(to: URL(filePath: hooks))
        try #require(chmod(hooks, 0o700) == 0)
        try site.run("config", "core.sparseCheckout", "true")
        #expect(try site.checkout(.create(name: "other", base: nil)) == .problem(.sparseCheckout))
        try site.run("config", "core.sparseCheckout", "false")
        try site.run("update-index", "--assume-unchanged", "tracked")
        #expect(try site.checkout(.create(name: "other", base: nil)) == .problem(.sparseCheckout))
        try site.run("update-index", "--no-assume-unchanged", "tracked")
        let result = try site.checkout(.create(name: "other", base: nil), writing: true)
        let other = try site.head("other")
        #expect(result == .changed(other))
        #expect(!FileManager.default.fileExists(atPath: mark))
    }

    @Test func `an administrative symlink and a submodule are distinct refusals`() throws {
        let site = try BranchSite()
        let common = site.repository.records.common
        let ref = common + "/refs/heads/other"
        let missing = site.root + "/missing-ref"
        try FileManager.default.createSymbolicLink(atPath: ref, withDestinationPath: missing)
        #expect(try site.checkout(.create(name: "other", base: nil), writing: true) == .problem(.unsafePath))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: ref) == missing)
        #expect(!FileManager.default.fileExists(atPath: missing))
        try FileManager.default.removeItem(atPath: ref)
        let original = common + "/index-original"
        try FileManager.default.moveItem(atPath: common + "/index", toPath: original)
        try FileManager.default.createSymbolicLink(atPath: common + "/index", withDestinationPath: original)
        #expect(try site.checkout(.create(name: "other", base: nil), writing: true) == .problem(.unsafePath))
        try FileManager.default.removeItem(atPath: common + "/index")
        try FileManager.default.moveItem(atPath: original, toPath: common + "/index")
        try site.run("branch", "target")
        try site.run("switch", "target")
        let commit = try site.head("target").commit
        try site.run("update-index", "--add", "--cacheinfo", "160000," + commit + ",module")
        try site.run("commit", "-m", "gitlink")
        try site.run("switch", "main")
        #expect(try site.checkout(.switchTo(site.head("target")), writing: true) == .problem(.submodule))
    }

    @Test func `a program outside Nexo also requires confirmation before switching`() async throws {
        let site = try BranchSite()
        try site.run("branch", "target")
        let target = try site.head("target"), project = site.project
        let plan = BranchChangePlan(
            worktree: .init(project: project, identity: Worktree.mainIdentity), folder: project,
            expectedHead: try site.head("main"), change: .switchTo(target)
        )
        let maker = WorktreeMaker(git: site.git, programs: { [project] })
        #expect(await maker.changeBranch(plan, writing: true, runningPrograms: { [] }) == .problem(.programRunning(name: nil)))
        #expect(try site.run("symbolic-ref", "--short", "HEAD") == "main")
        #expect(await maker.changeBranch(plan, writing: true, allowRunningProgram: true, runningPrograms: { [] }) == .changed(target))
    }

    @Test func `an attached branch and an unfinished rebase or bisect are reserved`() throws {
        let site = try BranchSite(), linked = site.root + "/linked"
        try site.run("worktree", "add", "-b", "topic", linked)
        #expect(throws: BranchProblem.branchInUse) { try site.inspectDeletion("topic") }
        #expect(try site.checkout(.switchTo(site.head("topic"))) == .problem(.branchInUse))
        try site.write("tracked", "main")
        try site.run("commit", "-am", "main")
        try Data("topic".utf8).write(to: URL(filePath: linked + "/tracked"))
        try site.run("commit", "-am", "topic", in: linked)
        try site.run("rebase", "main", in: linked, code: 1)
        #expect(throws: BranchProblem.operationUnderway) { try site.inspectDeletion("topic") }
        #expect(try site.checkout(.switchTo(site.head("topic"))) == .problem(.branchInUse))
        try site.run("rebase", "--abort", in: linked)
        try site.run("commit", "--allow-empty", "-m", "after topic", in: linked)
        try site.run("bisect", "start", "HEAD", "HEAD~2", in: linked)
        #expect(throws: BranchProblem.operationUnderway) { try site.inspectDeletion("topic") }
        #expect(try site.checkout(.switchTo(site.head("topic"))) == .problem(.branchInUse))
        try site.run("bisect", "reset", in: linked)
        #expect(throws: BranchProblem.branchInUse) { try site.inspectDeletion("topic") }
    }

    @Test(arguments: ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "BISECT_LOG", "BISECT_START"])
    func `worktree operations block switching before program confirmation`(_ marker: String) throws {
        let site = try BranchSite()
        try site.run("branch", "topic")
        try site.write(".git/" + marker, "in progress")
        #expect(try site.checkout(.switchTo(site.head("topic")), writing: true, busy: [site.project]) == .problem(.operationUnderway))
    }

    @Test func `a changed target ref is rejected before checkout`() throws {
        let site = try BranchSite()
        try site.run("branch", "topic")
        try site.run("commit", "--allow-empty", "-m", "advance")
        let target = try site.head("topic"), current = try site.head("main")
        let race = try site.gitBefore("update-ref --stdin", "'\(site.git.executable)' update-ref refs/heads/topic '\(current.commit)'")
        let reflog = try site.run("reflog", "--format=%gs", "HEAD")
        #expect(try site.checkout(.switchTo(target), writing: true, with: race) == .problem(.branchChanged))
        #expect(try site.run("symbolic-ref", "--short", "HEAD") == "main")
        #expect(try site.run("reflog", "--format=%gs", "HEAD") == reflog)
    }

    @Test func `Git still protects an ignored file added immediately before a checkout`() throws {
        let site = try BranchSite()
        try site.write(".gitignore", "/folder/local\n")
        try site.write("folder/tracked", "base")
        try site.run("add", "-A")
        try site.run("commit", "-m", "track a directory")
        try site.run("switch", "-c", "topic")
        try site.run("rm", "-r", "folder")
        try site.write("folder", "flat file")
        try site.run("add", "folder")
        try site.run("commit", "-m", "replace directory")
        try site.run("switch", "main")
        let race = try site.gitBefore("checkout --no-overwrite-ignore", "echo 'new data' > folder/local")
        #expect(try site.checkout(.switchTo(site.head("topic")), writing: true, with: race) == .problem(.unconfirmed))
        #expect(try site.run("symbolic-ref", "--short", "HEAD") == "main")
        #expect(try String(contentsOfFile: site.project + "/folder/local", encoding: .utf8) == "new data\n")
    }

    @Test func `the reviewed containing branch must still contain the commit`() throws {
        let site = try BranchSite()
        try site.run("switch", "-c", "topic")
        try site.run("commit", "--allow-empty", "-m", "topic")
        try site.run("branch", "retained")
        try site.run("switch", "main")
        let (seen, _) = try site.inspectDeletion("topic")
        #expect(seen.integratedIn == "retained")
        try site.run("branch", "-f", "retained", "main")
        guard case .problem(.branchChanged) = site.remove(seen) else { Issue.record("Accepted a moved containing branch"); return }
        #expect(try site.head("topic").commit == seen.commit)
    }

    @Test func `a squash leaves commits outside and confirmation covers commits beyond the preview`() throws {
        let site = try BranchSite()
        try site.run("switch", "-c", "topic")
        var commits: [String] = []
        for i in 1...5 {
            try site.write("tracked", "change \(i)")
            try site.run("commit", "-am", "change \(i)")
            commits.append(try site.head().commit)
        }
        try site.run("switch", "main")
        try site.run("merge", "--squash", "topic")
        try site.run("commit", "-m", "squashed")
        let (seen, preview) = try site.inspectDeletion("topic")
        #expect(seen.integratedIn == nil && seen.exclusive == Set(commits))
        #expect(preview.map(\.commit) == Array(commits.reversed().prefix(3)))
        #expect(preview.map(\.subject) == ["change 5", "change 4", "change 3"])
        guard case .problem(.confirmationRequired) = site.remove(seen) else { Issue.record("Deleted without confirmation"); return }
        try site.run("branch", "retained", commits[0])
        guard case .problem(.branchChanged) = site.remove(seen, allow: true) else { Issue.record("Accepted stale confirmation"); return }
        #expect(try site.head("topic").commit == commits.last)
        let (fresh, _) = try site.inspectDeletion("topic")
        guard case .deleted = site.remove(fresh, allow: true) else { Issue.record("Did not delete after review"); return }
    }

    @Test func `delete is compare-and-swap and undo preserves tracking only when the name is free`() throws {
        let site = try BranchSite()
        let oldCommit = try site.head().commit
        try site.run("branch", "topic")
        try site.run("remote", "add", "origin", "https://example.invalid/project")
        try site.run("update-ref", "refs/remotes/origin/upstream", oldCommit)
        try site.run("config", "branch.topic.remote", "origin")
        try site.run("config", "branch.topic.merge", "refs/heads/upstream")
        try site.run("commit", "--allow-empty", "-m", "advance")
        let newer = try site.head().commit
        let (seen, _) = try site.inspectDeletion("topic")
        let race = try site.gitBefore("update-ref --no-deref -d", "'\(site.git.executable)' update-ref refs/heads/topic '\(newer)'")
        guard case .problem(.branchChanged) = site.remove(seen, using: race) else { Issue.record("Lost the concurrent update"); return }
        #expect(try site.head("topic").commit == newer)
        let (confirmed, _) = try site.inspectDeletion("topic")
        let reflog = try site.run("reflog", "--format=%gs", "HEAD")
        guard case .deleted(let undo) = site.remove(confirmed) else { Issue.record("Did not delete"); return }
        #expect(try site.run("reflog", "--format=%gs", "HEAD") == reflog)
        try site.run("branch", "topic", oldCommit)
        #expect(site.deletion.undo(undo) { true } == .problem(.git(.branchExists)))
        #expect(try site.head("topic").commit == oldCommit)
        try site.run("update-ref", "-d", "refs/heads/topic", oldCommit)
        #expect(site.deletion.undo(undo) { true } == .changed(BranchHead(branch: "topic", commit: newer)))
        #expect(try site.run("config", "--get", "branch.topic.remote") == "origin")
        #expect(try site.run("config", "--get", "branch.topic.merge") == "refs/heads/upstream")
        #expect(try site.run("rev-parse", "--symbolic-full-name", "topic@{upstream}") == "refs/remotes/origin/upstream")
    }

    @Test func `comparison and integration work with neither branch checked out`() async throws {
        let site = try BranchSite()
        try site.run("branch", "destination")
        try site.run("switch", "-c", "topic")
        try site.write("tracked", "topic")
        try site.run("commit", "-am", "topic")
        try site.run("switch", "main")
        let source = try site.head("topic"), destination = try site.head("destination")
        let diff = await WorktreeComparer(git: site.git).compare(
            WorktreeCompareRequest(project: site.project, sourcePath: nil, sourceBranch: "topic", targetBranch: "destination")
        )
        guard case .diff(let report) = diff else { Issue.record("Missing diff for a branch without a worktree"); return }
        #expect(report.header.sourceCommit == source.commit)
        #expect(report.header.targetCommit == destination.commit)
        let plan = WorktreeIntegrationPlan(
            project: site.project, sourcePath: nil, sourceBranch: "topic", targetBranch: "destination",
            expectedSourceCommit: source.commit, expectedTargetCommit: destination.commit
        )
        let reflog = try site.run("reflog", "--format=%gs", "HEAD")
        let outcome = await WorktreeIntegrator(git: site.git, maker: WorktreeMaker(git: site.git)).integrate(plan)
        #expect(outcome == .merged(MergeResult(
            sourceBranch: "topic", targetBranch: "destination", commit: source.commit, wasFastForward: true
        )))
        #expect(try site.head("destination").commit == source.commit)
        #expect(try site.head("main").commit == destination.commit)
        #expect(try site.run("reflog", "--format=%gs", "HEAD") == reflog)
        #expect(try String(contentsOfFile: site.project + "/tracked", encoding: .utf8) == "base")
    }
}
