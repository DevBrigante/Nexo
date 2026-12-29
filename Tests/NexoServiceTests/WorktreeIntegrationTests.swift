import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// Time for a busy machine, where the limits of the app would say something about the machine.
let patientIntegration = WorktreeIntegration.Limits(check: .seconds(60), contents: .seconds(60), adding: .seconds(60), files: .seconds(60))

extension Disk {
    /// In the command that changes the files and the branch of a target that is open, and in no other.
    static let merging = "merge --quiet --ff-only"

    /// Runs `text` in the middle of that command, after Git looked at every file and before it moves the branch.
    func gitChanging(_ text: String) throws -> GitCommand {
        try "* filter=late\n".write(toFile: base + "/late-attributes", atomically: true, encoding: .utf8)
        let filter = try script("late.sh", """
        /bin/cat
        [ ! -e '\(base)/once' ] || exit 0
        /usr/bin/touch '\(base)/once'
        unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
        git() { '\(git.executable)' "$@"; }
        { \(text); } >/dev/null 2>&1
        """)
        return try git(at: Self.merging, """
        git -c core.attributesFile='\(base)/late-attributes' -c filter.late.smudge='\(filter)' "$@"
        exit $?
        """)
    }
}

/// A project in `main`, and a worktree in `feat/a` that left it one commit ago.
struct Pair {
    let disk: Disk
    let project: String
    let source: String
    static let branch = "feat/a"

    init(_ disk: Disk? = nil) async throws {
        self.disk = try disk ?? Disk()
        project = try await self.disk.project()
        source = self.disk.base + "/source"
        try "*.log\n".write(toFile: project + "/.gitignore", atomically: true, encoding: .utf8)
        try await self.disk.run(project, "add", "-A")
        try await self.disk.run(project, "commit", "-m", "ignore")
        try await self.disk.run(project, "worktree", "add", "-b", Self.branch, source)
        try await self.disk.run(project, "config", "user.name", "Ana")
        try await self.disk.run(project, "config", "user.email", "ana")
    }

    /// Runs `script` in the folder, and makes a commit with everything, also what is ignored.
    func commit(_ script: String, in folder: String) async throws {
        try await shell(script, in: folder)
        try await disk.run(folder, "add", "-A", "-f")
        try await disk.run(folder, "commit", "--allow-empty", "-m", "change")
    }

    func shell(_ script: String, in folder: String) async throws {
        let (code, output) = try await runToEnd(
            "/bin/sh", ["-e", "-c", "git() { '\(disk.git.executable)' \"$@\"; }\ncd \"$0\"\n" + script, folder],
            environment: ["HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
        )
        try #require(code == 0, "\(output)")
    }

    func plan(from source: String? = nil, _ branch: String = Pair.branch, into target: String = "main") async throws -> WorktreeIntegrationPlan {
        WorktreeIntegrationPlan(
            project: project, sourcePath: source ?? self.source, sourceBranch: branch, targetBranch: target,
            expectedSourceCommit: try await commit(of: branch), expectedTargetCommit: try await commit(of: target)
        )
    }

    func commit(of branch: String) async throws -> String { try await disk.run(project, "rev-parse", "refs/heads/" + branch) }

    func integrate(
        _ plan: WorktreeIntegrationPlan? = nil, git: GitCommand? = nil, busy folders: [String] = []
    ) async throws -> IntegrationOutcome {
        let git = git ?? disk.git, plan = if let plan { plan } else { try await self.plan() }
        return await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: patientIntegration)
            .integrate(plan) { folders }
    }

    /// Everything that the person has: the branches, the index and the files of both worktrees, also the ignored ones. The
    /// objects of Git are not here: one that no branch has changes nothing.
    func everything() async throws -> [String: String] {
        var all = ["branches": try await disk.run(project, "for-each-ref"), "list": try await disk.run(project, "worktree", "list", "--porcelain")]
        for (name, folder) in [("project", project), ("source", source)] where isPresent(folder) {
            for (path, content) in try disk.files(folder) { all[name + "/" + path] = content }
            all[name + " index"] = try await disk.run(folder, "ls-files", "-s", "-v")
            all[name + " head"] = try await disk.run(folder, "rev-parse", "HEAD")
        }
        return all
    }

    /// That it is refused, and that nothing at all changes.
    func expectRefusal(
        _ problem: IntegrationProblem, _ plan: WorktreeIntegrationPlan? = nil, git: GitCommand? = nil, busy folders: [String] = [],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = try await everything()
        let outcome = try await integrate(plan, git: git, busy: folders)
        #expect(outcome == .problem(problem), sourceLocation: sourceLocation)
        #expect(try await everything() == before, sourceLocation: sourceLocation)
    }

    /// That the target has both, and that its folder is as in the commit.
    func expectMerged(_ outcome: IntegrationOutcome, isFast: Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        guard case .merged(let result) = outcome else {
            Issue.record("\(outcome)", sourceLocation: sourceLocation)
            return
        }
        #expect(result.wasFastForward == isFast && result.sourceBranch == Self.branch && result.targetBranch == "main", sourceLocation: sourceLocation)
        #expect(try await commit(of: "main") == result.commit, sourceLocation: sourceLocation)
        #expect(try await disk.run(project, "status", "--porcelain").isEmpty, sourceLocation: sourceLocation)
        #expect(try await disk.run(project, "symbolic-ref", "HEAD") == "refs/heads/main", sourceLocation: sourceLocation)
        #expect(try await disk.run(project, "fsck", "--no-dangling").isEmpty, sourceLocation: sourceLocation)
    }

    func text(_ path: String) -> String? { FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) } }
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeIntegrationTests {
    // MARK: What is integrated

    @Test func `a target that is behind only moves, without an author, and its folder gets the files`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo b > a.txt; mkdir new; echo n > new/n.txt; rm run.sh; rm link; echo l > link", in: pair.source)
        for name in ["user.name", "user.email"] { try await disk.run(pair.project, "config", "--unset", name) }
        let source = try disk.files(pair.source), commit = try await pair.commit(of: Pair.branch), old = try await pair.commit(of: "main")
        // Git takes one that was only touched for a changed one.
        try await pair.shell("touch -t 203001010000 a.txt", in: pair.project)
        let outcome = try await pair.integrate()
        try await pair.expectMerged(outcome, isFast: true)
        #expect(outcome == .merged(MergeResult(sourceBranch: Pair.branch, targetBranch: "main", commit: commit, wasFastForward: true)))
        #expect(try disk.files(pair.project) == source && disk.files(pair.source) == source)
        #expect(try await disk.run(pair.source, "status", "--porcelain").isEmpty)
        // The person finds the way back in what Git keeps of the branch and of the folder.
        for name in ["main", "HEAD"] { #expect(try await disk.run(pair.project, "rev-parse", name + "@{1}") == old) }
        #expect(await disk.worktrees(pair.project).count == 2)
    }

    @Test func `branches that went apart get a commit of the person with both as parents, and no signature`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo b > \"src/b c.txt\"; echo s > s.txt", in: pair.source)
        try await pair.commit("echo m > m.txt; mv a.txt moved.txt", in: pair.project)
        let (source, target) = (try await pair.commit(of: Pair.branch), try await pair.commit(of: "main")), before = try disk.files(pair.source)
        try await pair.expectMerged(try await pair.integrate(), isFast: false)
        #expect(try await disk.run(pair.project, "log", "-1", "--format=%P|%an <%ae>|%cn <%ce>|%s|%G?")
            == "\(target) \(source)|Ana <ana>|Ana <ana>|Merge branch 'feat/a' into main|N")
        #expect(pair.text(pair.project + "/s.txt") == "s\n" && pair.text(pair.project + "/m.txt") == "m\n")
        #expect(pair.text(pair.project + "/src/b c.txt") == "b\n" && !isPresent(pair.project + "/a.txt"))
        #expect(try disk.files(pair.source) == before)
        #expect(try await pair.commit(of: Pair.branch) == source)
        // Nothing is left of the way.
        #expect(await disk.worktrees(pair.project).map(\.path) == [pair.project, pair.source])
        try await pair.expectRefusal(.nothingToMerge)
    }

    @Test(arguments: [true, false])
    func `a target that no worktree has only moves its branch`(isFast: Bool) async throws {
        let pair = try await Pair(), disk = pair.disk
        try await disk.run(pair.project, "branch", "livre")
        try await pair.commit("echo b > a.txt", in: pair.source)
        if !isFast {
            try await disk.run(pair.project, "switch", "livre")
            try await pair.commit("echo m > m.txt", in: pair.project)
            try await disk.run(pair.project, "switch", "main")
        }
        // What is in the folder of another branch does not matter.
        try await pair.shell("echo mine > a.txt; echo mine > new.txt", in: pair.project)
        let files = try disk.files(pair.project), main = try await pair.commit(of: "main")
        guard case .merged(let result) = try await pair.integrate(try await pair.plan(into: "livre"), busy: [pair.project]) else {
            throw NexoError.invalidResponse
        }
        #expect(result.wasFastForward == isFast && result.targetBranch == "livre")
        #expect(try await pair.commit(of: "livre") == result.commit)
        #expect(try await pair.commit(of: "main") == main)
        #expect(try await disk.run(pair.project, "show", "livre:a.txt") == "b")
        #expect(try disk.files(pair.project) == files)
    }

    @Test func `the target may be in a linked worktree, and the source in the main one`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo m > m.txt", in: pair.project)
        let plan = WorktreeIntegrationPlan(
            project: pair.source, sourcePath: pair.project, sourceBranch: "main", targetBranch: Pair.branch,
            expectedSourceCommit: try await pair.commit(of: "main"), expectedTargetCommit: try await pair.commit(of: Pair.branch)
        )
        guard case .merged = try await pair.integrate(plan) else { throw NexoError.invalidResponse }
        #expect(pair.text(pair.source + "/m.txt") == "m\n")
        #expect(try await disk.run(pair.source, "status", "--porcelain").isEmpty)
    }

    /// Git takes the ones of the branch before those of the command.
    @Test(arguments: [
        ("pull.twohead", "ours"), ("branch.main.mergeOptions", "-s ours"), ("branch.main.mergeOptions", "--no-ff --squash --autostash"),
        ("branch.main.mergeOptions", "--no-commit --log --edit --stat"), ("merge.ff", "false"), ("merge.autoStash", "true"),
    ])
    func `no setting of how to merge leaves anything of the source out`(name: String, value: String) async throws {
        for isFast in [true, false] {
            let pair = try await Pair()
            try await pair.commit("echo f > a.txt; echo f > new.txt", in: pair.source)
            if !isFast { try await pair.commit("echo m > m.txt", in: pair.project) }
            try await pair.disk.run(pair.project, "config", name, value)
            try await pair.expectMerged(try await pair.integrate(), isFast: isFast)
            #expect(pair.text(pair.project + "/a.txt") == "f\n" && pair.text(pair.project + "/new.txt") == "f\n")
        }
    }

    @Test func `it leaves behind what a common merge does, and starts no cleaning`() async throws {
        let pair = try await Pair(), disk = pair.disk, project = pair.project, trace = disk.base + "/trace"
        try await pair.commit("echo f > a.txt", in: pair.source)
        for (name, value) in [("gc.auto", "1"), ("maintenance.auto", "true"), ("gc.autoDetach", "false")] {
            try await disk.run(project, "config", name, value)
        }
        let old = try await pair.commit(of: "main"), new = try await pair.commit(of: Pair.branch)
        func left() async throws -> [String] {
            [
                try await disk.run(project, "log", "-1", "-g", "--format=%gs %H", "main"),
                try await disk.run(project, "log", "-1", "-g", "--format=%gs %H", "HEAD"), try await disk.run(project, "rev-parse", "ORIG_HEAD"),
                try FileManager.default.contentsOfDirectory(atPath: project + "/.git").sorted().joined(separator: " "),
            ]
        }
        let git = try disk.git(at: Disk.merging, "GIT_TRACE='\(trace)' git \"$@\"; exit $?")
        try await pair.expectMerged(try await pair.integrate(git: git), isFast: true)
        let ours = try await left()
        #expect(ours[2] == old)
        #expect(try #require(pair.text(trace)).contains("run_command") == false)

        try await pair.shell("git reset -q --hard \(old); rm .git/ORIG_HEAD '\(trace)'; GIT_TRACE='\(trace)' git merge -q --ff-only \(new)", in: project)
        try #require(try #require(pair.text(trace)).contains("run_command"))
        #expect(try await left() == ours)
    }

    @Test func `names of every kind get there as they are, and do nothing else`() async throws {
        let pair = try await Pair(), branch = "feat/-ação;$(touch${IFS}hacked)"
        try await pair.disk.run(pair.source, "branch", "-m", branch)
        let names = ["-flag.txt", "a b \"c\" ; $(touch hacked).txt", "two\nlines", ":(top)x", "*.txt", "açaí/ç"]
        try FileManager.default.createDirectory(atPath: pair.source + "/açaí", withIntermediateDirectories: true)
        for name in names { try name.write(toFile: pair.source + "/" + name, atomically: true, encoding: .utf8) }
        try await pair.commit("", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        guard case .merged(let result) = try await pair.integrate(try await pair.plan(branch)) else { throw NexoError.invalidResponse }
        #expect(result.sourceBranch == branch)
        for name in names { #expect(pair.text(pair.project + "/" + name) == name) }
        #expect(try await pair.disk.run(pair.project, "log", "-1", "--format=%s") == "Merge branch '\(branch)' into main")
        #expect(!isPresent(pair.project + "/hacked") && !isPresent(pair.disk.base + "/hacked"))
    }

    // MARK: What is refused, with nothing changed

    @Test(arguments: [
        ("echo f > a.txt", "echo m > a.txt"), ("rm a.txt", "echo m > a.txt"), ("echo f > a.txt", "rm a.txt"),
        ("ln -sf other link", "ln -sf another link"), ("rm a.txt; mkdir a.txt; echo f > a.txt/f", "echo m > a.txt"),
        ("printf '\\0f' > n.bin", "printf '\\0m' > n.bin"),
        ("echo f > n.dat; echo '*.dat -merge' > .gitattributes", "echo m > n.dat; echo '*.dat -merge' > .gitattributes"),
    ])
    func `any conflict is refused`(source: String, target: String) async throws {
        let pair = try await Pair()
        try await pair.commit(source, in: pair.source)
        try await pair.commit(target, in: pair.project)
        try await pair.expectRefusal(.hasConflicts)
    }

    /// `git merge` in the folder of the target would go by these too.
    @Test func `the ways of merging that Git itself has come from the target`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo 'list merge=union' > .gitattributes; printf '1\\n' > list", in: pair.project)
        try await disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("echo f >> list", in: pair.source)
        try await pair.commit("echo m >> list", in: pair.project)
        let old = try disk.git(at: " version", "echo 'git version 2.39.5 (Apple Git-154)'; exit 0")
        try await pair.expectRefusal(.gitTooOld, git: old)
        try await pair.expectMerged(try await pair.integrate(), isFast: false)
        #expect(pair.text(pair.project + "/list") == "1\nm\nf\n")

        // With nothing like that, the older one is enough.
        try await disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("echo s > s.txt", in: pair.source)
        try await pair.commit("echo n > n.txt", in: pair.project)
        for version in ["echo 'git version 2.37.9'; exit 0", "echo 'git version unknown'; exit 0"] {
            try await pair.expectRefusal(.gitTooOld, git: try disk.git(at: " version", version))
        }
        try await pair.expectRefusal(.gitTooOld, git: try disk.git(at: "merge-tree", "exit 129"))
        try await pair.expectMerged(try await pair.integrate(git: old), isFast: false)
    }

    @Test func `a branch that is not where the person saw it says where it is`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > f.txt", in: pair.source)
        let seen = try await pair.plan()
        try await pair.commit("echo m > m.txt", in: pair.project)
        var before = try await pair.everything()
        #expect(try await pair.integrate(seen) == .headChanged(branch: "main", currentCommit: try await pair.commit(of: "main")))
        #expect(try await pair.everything() == before)

        let again = try await pair.plan()
        try await pair.commit("echo f > g.txt", in: pair.source)
        before = try await pair.everything()
        #expect(try await pair.integrate(again) == .sourceChanged(branch: Pair.branch, currentCommit: try await pair.commit(of: Pair.branch)))
        #expect(try await pair.everything() == before)
    }

    @Test(arguments: ["echo x >> a.txt", "echo x > new.txt", "echo x >> a.txt; git add a.txt", "rm a.txt", "chmod +x a.txt", "git rm -q --cached a.txt"])
    func `work without a commit in either worktree is refused, and stays`(work: String) async throws {
        for isSource in [true, false] {
            let pair = try await Pair()
            try await pair.commit("echo f > f.txt", in: pair.source)
            try await pair.shell(work, in: isSource ? pair.source : pair.project)
            try await pair.expectRefusal(isSource ? .sourceDirty : .targetDirty)
        }
    }

    @Test func `settings that hide work do not hide it`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo ff > a.txt", in: pair.source)
        for (name, value) in [("status.showUntrackedFiles", "no"), ("core.checkStat", "minimal"), ("core.trustctime", "false"), ("core.untrackedCache", "true")] {
            try await disk.run(pair.project, "config", name, value)
        }
        // The same size and the same time as the one of the commit. Git only counts whole seconds of when it was really changed.
        try await pair.shell("touch -t 202001010000 a.txt; git update-index --refresh; sleep 1.1; echo b > a.txt; touch -t 202001010000 a.txt", in: pair.project)
        try await pair.expectRefusal(.targetDirty)
        try await pair.shell("echo a > a.txt; echo mine > mine.txt", in: pair.project)
        try await pair.expectRefusal(.targetDirty)
    }

    @Test func `an operation of Git in the middle is refused`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo f > f.txt", in: pair.source)
        for (start, end) in [
            ("git bisect start", "git bisect reset"), ("git update-ref MERGE_HEAD feat/a", "rm .git/MERGE_HEAD"),
            ("git update-ref CHERRY_PICK_HEAD feat/a", "rm .git/CHERRY_PICK_HEAD"),
            ("mkdir .git/sequencer", "rmdir .git/sequencer"), ("mkdir .git/rebase-apply", "rmdir .git/rebase-apply"),
        ] {
            try await pair.shell(start, in: pair.project)
            try await pair.expectRefusal(.targetBusy)
            try await pair.shell(end, in: pair.project)
        }
        // A rebase in another worktree goes back to its branch when it ends, and no list shows it there.
        let other = disk.base + "/other"
        try await disk.run(pair.project, "worktree", "add", "-b", "livre", other)
        try await pair.commit("echo l > a.txt", in: other)
        try await pair.commit("echo m > a.txt", in: pair.project)
        try await pair.shell("git rebase main || true", in: other)
        try #require(await disk.worktrees(pair.project).contains { $0.path == other && $0.branch == nil })
        try await pair.expectRefusal(.targetBusy, try await pair.plan(into: "livre"))
    }

    @Test(arguments: ["git update-index --assume-unchanged a.txt", "git update-index --skip-worktree a.txt", "git config core.sparseCheckout true"])
    func `a target where Git does not look at every file is refused`(setting: String) async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.shell(setting + "; case \"$0\" in *sparse*) ;; *) echo mine > a.txt;; esac", in: pair.project)
        if setting.contains("sparse") { try await pair.shell("echo a > a.txt", in: pair.project) }
        try await pair.expectRefusal(.targetPartial)
    }

    @Test func `a program in the target is a reason to wait, and one in another worktree is not`() async throws {
        let pair = try await Pair(), inside = pair.project + "/inside"
        try await pair.commit("echo f > f.txt", in: pair.source)
        for folder in [pair.project, pair.project + "/src", pair.project + "/src/gone"] {
            try await pair.expectRefusal(.targetTerminalRunning, busy: [pair.source, folder])
        }
        // The folder of another worktree may be in the one of the target.
        try await pair.shell("echo /inside >> .git/info/exclude", in: pair.project)
        try await pair.disk.run(pair.project, "worktree", "add", "-b", "dentro", inside)
        try await pair.expectMerged(try await pair.integrate(busy: [pair.source, inside, inside + "/src", pair.disk.base]), isFast: true)
    }

    @Test func `a target open twice, or in a folder that is gone, is refused`() async throws {
        let pair = try await Pair(), disk = pair.disk, other = disk.base + "/other"
        try await pair.commit("echo f > f.txt", in: pair.source)
        try await disk.run(pair.project, "worktree", "add", "-f", other, "main")
        try await pair.expectRefusal(.targetOpenTwice)
        try await disk.run(pair.project, "worktree", "remove", other)
        try await disk.run(pair.project, "worktree", "add", "-b", "livre", other)
        try FileManager.default.moveItem(atPath: other, toPath: other + "-away")
        try await pair.expectRefusal(.targetMissing, try await pair.plan(into: "livre"))
        // It says that it has no files, and it does.
        try await disk.run(pair.project, "config", "core.bare", "true")
        var plan = try await pair.plan()
        plan.project = pair.source
        #expect(try await pair.integrate(plan) == .problem(.targetMissing))
        #expect(try await pair.commit(of: "main") == plan.expectedTargetCommit)
    }

    @Test func `what was asked has to make sense`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.expectRefusal(.nothingToMerge)
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan()
        func expect(_ problem: IntegrationProblem, _ change: (inout WorktreeIntegrationPlan) -> Void) async throws {
            var changed = plan
            change(&changed)
            try await pair.expectRefusal(problem, changed)
        }
        try await expect(.notRepository) { $0.project = "/" }
        try await expect(.notRepository) { $0.project = "relative" }
        try await expect(.sourceMissing) { $0.sourcePath = disk.base + "/gone" }
        try await expect(.sourceMissing) { $0.sourcePath = disk.base }
        try await expect(.sameBranch) { $0.targetBranch = $0.sourceBranch }
        for name in ["gone", "-x", "main~1", "HEAD", ""] { try await expect(.branchMissing) { $0.targetBranch = name } }
        try await expect(.detachedHead) { $0.sourcePath = pair.project }
        try await disk.run(pair.source, "switch", "--detach")
        try await pair.expectRefusal(.detachedHead)
        try await disk.run(pair.source, "switch", Pair.branch)

        try await disk.run(pair.source, "switch", "--orphan", "alone")
        try await pair.commit("echo z > z.txt", in: pair.source)
        try await pair.expectRefusal(.unrelatedHistories, try await pair.plan("alone"))
        #expect(await WorktreeIntegrator(git: nil, maker: WorktreeMaker(git: nil)).integrate(plan) == .problem(.failed))
    }

    @Test func `a commit needs an author, and one that has to be signed is not made`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo f > f.txt", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        try await disk.run(pair.project, "config", "--unset", "user.email")
        try await pair.expectRefusal(.missingIdentity)
        try await disk.run(pair.project, "config", "user.email", "ana")

        let settings = disk.base + "/.gitconfig"
        try await disk.run(pair.project, "config", "branch.main.mergeOptions", "--no-ff --verify-signatures")
        try await pair.expectRefusal(.signatureRequired)
        try await disk.run(pair.project, "config", "branch.main.mergeOptions", "-Sabc")
        try await pair.expectRefusal(.signatureRequired)
        try await disk.run(pair.project, "config", "--unset", "branch.main.mergeOptions")
        for text in ["[commit]\n\tgpgSign = true\n", "[commit]\n\tgpgsign\n", "[merge]\n\tverifySignatures = yes\n"] {
            try text.write(toFile: settings, atomically: true, encoding: .utf8)
            try await pair.expectRefusal(.signatureRequired)
        }
        try FileManager.default.removeItem(atPath: settings)
        try await disk.run(pair.project, "config", "commit.gpgSign", "true")
        try await pair.expectRefusal(.signatureRequired)
        try await disk.run(pair.project, "config", "commit.gpgSign", "false")
        try await pair.expectMerged(try await pair.integrate(), isFast: false)
    }

    @Test func `a commit without one of its files is refused before anything is written`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo b > a.txt; echo only-here > z.txt", in: pair.source)
        let blob = try await pair.disk.run(pair.source, "rev-parse", "HEAD:z.txt")
        try FileManager.default.removeItem(atPath: pair.project + "/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        try await pair.expectRefusal(.filesMissing)
    }

    @Test func `a folder where nobody may write is refused before anything is written`() async throws {
        let pair = try await Pair(), closed = pair.project + "/src"
        try await pair.commit("echo b > a.txt; echo b > \"src/b c.txt\"", in: pair.source)
        try #require(chmod(closed, 0o555) == 0)
        defer { chmod(closed, 0o755) }
        try await pair.expectRefusal(.noAccess)
    }
}
