import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// What is in the way of the new files, what happens while they are written, and who else is there meanwhile.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeIntegrationWritingTests {
    // MARK: What Git would write over without a word

    /// What the source does, and what the target has that Git ignores.
    @Test(arguments: [
        ("echo f > x.log", "echo mine > x.log"),
        // The same content is still of the person.
        ("echo f > x.log", "echo f > x.log"),
        ("echo f > x.log", "mkdir x.log; echo mine > x.log/deep.log"),
        ("echo f > x.log", "ln -s /nowhere x.log"),
        ("echo f > x.log", "echo mine > other.log; ln -s other.log x.log"),
        ("mkdir x.log; echo f > x.log/f", "echo mine > x.log"),
        ("mkdir -p x.log/y; echo f > x.log/y/f", "mkdir x.log; echo mine > x.log/y"),
        ("mkdir x.log; echo f > x.log/f", "mkdir ../outside; echo mine > ../outside/f; ln -s ../outside x.log"),
        ("git rm -rq src; echo f > src", "echo mine > src/mine.log"),
        ("git rm -rq src; ln -s a.txt src", "mkdir src/deep; echo mine > src/deep/mine.log"),
        ("ln -s a.txt x.log", "echo mine > x.log"),
    ])
    func `something ignored in the place of a new file is refused, and stays`(change: String, ignored: String) async throws {
        for isFast in [true, false] {
            let pair = try await Pair()
            try await pair.commit(change, in: pair.source)
            if !isFast { try await pair.commit("echo m > m.txt", in: pair.project) }
            try await pair.shell(ignored, in: pair.project)
            try #require(try await pair.disk.run(pair.project, "status", "--porcelain").isEmpty)
            let outside = pair.text(pair.disk.base + "/outside/f")
            try await pair.expectRefusal(.wouldOverwrite)
            #expect(pair.text(pair.disk.base + "/outside/f") == outside)
        }
    }

    @Test func `what is ignored and in no way stays, also in a folder that the merge takes away`() async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("git rm -rq src; echo f > near.log; mkdir empty; echo f > empty/f", in: pair.source)
        try await pair.shell("echo mine > src/mine.log; mkdir src/deep; echo mine > src/deep/mine.log; echo mine > far.log; mkdir empty", in: project)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
        for path in ["src/mine.log", "src/deep/mine.log", "far.log"] { #expect(pair.text(project + "/" + path) == "mine\n") }
        #expect(!isPresent(project + "/src/b c.txt") && pair.text(project + "/near.log") == "f\n")
        #expect(pair.text(project + "/empty/f") == "f\n")
    }

    @Test func `a file and a folder of Git change places when nothing of the person is there`() async throws {
        let pair = try await Pair()
        try await pair.commit("git rm -rq src; echo f > src; rm a.txt; mkdir a.txt; echo f > a.txt/f; rm link; mkdir link; echo f > link/f", in: pair.source)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
        #expect(try pair.disk.files(pair.project) == pair.disk.files(pair.source))
    }

    /// On a disk that takes both for the same file, Git itself makes one of the other.
    @Test func `a name that only changes its case or its accents is moved, or refused, and loses nothing`() async throws {
        for (old, new) in [("a.txt", "A.txt"), ("src/açaí/\"d\".txt", "src/açaí/\"D\".txt")] {
            let pair = try await Pair()
            let text = pair.text(pair.project + "/" + old)
            try FileManager.default.moveItem(atPath: pair.source + "/" + old, toPath: pair.source + "/moving")
            try FileManager.default.moveItem(atPath: pair.source + "/moving", toPath: pair.source + "/" + new)
            try await pair.disk.run(pair.source, "rm", "--cached", "-q", old)
            try await pair.commit("", in: pair.source)
            try await pair.expectMerged(try await pair.integrate(), isFast: true)
            #expect(pair.text(pair.project + "/" + new) == text)
        }
    }

    @Test func `a new file with the name of an ignored one, in capital letters, takes it only where it is another file`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > X.LOG", in: pair.source)
        try await pair.shell("echo mine > x.log", in: pair.project)
        if isPresent(pair.project + "/X.LOG") {
            try await pair.expectRefusal(.wouldOverwrite)
        } else {
            try await pair.expectMerged(try await pair.integrate(), isFast: true)
            #expect(pair.text(pair.project + "/x.log") == "mine\n" && pair.text(pair.project + "/X.LOG") == "f\n")
        }
    }

    /// Made in the index, because the disk may not take both.
    @Test func `two new files that are the same one on the disk are refused where they are`() async throws {
        for (one, other, isAlways) in [("new.txt", "NEW.txt", false), ("caf\u{e9}", "cafe\u{301}", true), ("dir", "DIR/f", false)] {
            let pair = try await Pair(), disk = pair.disk
            let blob = try await disk.run(pair.source, "rev-parse", "HEAD:a.txt")
            for name in [one, other] {
                try await disk.run(pair.source, "-c", "core.precomposeUnicode=false", "update-index", "--add", "--cacheinfo", "100644,\(blob),\(name)")
            }
            try await disk.run(pair.source, "commit", "-m", "twins")
            let commit = try await pair.commit(of: Pair.branch)
            // Its folder would never be clean on such a disk.
            try await disk.run(pair.source, "reset", "--hard", "HEAD~1")
            try await disk.run(pair.source, "switch", "-c", "limpa")
            let clean = disk.base + "/clean"
            try await disk.run(pair.project, "worktree", "add", "--no-checkout", clean, Pair.branch)
            try await disk.run(clean, "reset", "--hard", commit)
            let isBlind = isPresent(pair.project + "/.GIT")
            let outcome = try await pair.integrate(try await pair.plan(from: clean))
            if isBlind {
                #expect([.problem(.wouldOverwrite), .problem(.sourceDirty)].contains(outcome), "\(one)")
            } else if isAlways {
                #expect(outcome == .problem(.wouldOverwrite))
            } else {
                try await pair.expectMerged(outcome, isFast: true)
            }
        }
    }

    /// After the last look of the app, and right before the command of Git.
    @Test(arguments: [
        ("echo mine > x.log", "x.log"), ("mkdir x.log; echo mine > x.log/deep.log", "x.log/deep.log"),
        ("echo mine > dir.log", "dir.log"), ("echo mine > src/mine.log", "src/mine.log"),
    ])
    func `an ignored file that comes after the last look is found by Git, and stays`(work: String, path: String) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > x.log; mkdir dir.log; echo f > dir.log/f; git rm -rq src; echo f > src", in: pair.source)
        let old = try await pair.commit(of: "main")
        let late = try pair.disk.git(at: Disk.merging, "(cd '\(project)'; \(work))")
        #expect(try await pair.integrate(git: late) == .problem(.wouldOverwrite))
        #expect(pair.text(project + "/" + path) == "mine\n" && pair.text(project + "/a.txt") == "a\n")
        #expect(try await pair.commit(of: "main") == old)
        #expect(try await pair.disk.run(project, "status", "--porcelain").isEmpty)
    }

    @Test func `a file that changes after the last look is found by Git, and stays`() async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt", in: pair.source)
        let old = try await pair.commit(of: "main"), dirty = try pair.disk.git(at: Disk.merging, "echo mine > '\(project)/a.txt'")
        #expect(try await pair.integrate(git: dirty) == .problem(.targetDirty))
        #expect(pair.text(project + "/a.txt") == "mine\n" && !isPresent(project + "/new.txt"))
        #expect(try await pair.commit(of: "main") == old)
    }

    // MARK: What changes in the middle

    /// A commit in the target while Git writes the files, which it only finds when it moves the branch.
    @Test(arguments: [false, true])
    func `a branch that moves in the middle keeps the commit of the person, and the files go back`(isFast: Bool) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt; git rm -q run.sh", in: pair.source)
        if !isFast { try await pair.commit("echo m > m.txt", in: project) }
        try await pair.shell("echo mine > x.log", in: project)
        let old = try await pair.commit(of: "main"), files = try pair.disk.files(project)
        let git = try pair.disk.gitChanging("""
        cd '\(project)'
        git update-ref refs/heads/main $(git -c user.name=Ana -c user.email=ana commit-tree -p main -m theirs 'main^{tree}')
        """)
        let outcome = try await pair.integrate(git: git), now = try await pair.commit(of: "main")
        #expect(now != old && outcome == .headChanged(branch: "main", currentCommit: now))
        #expect(try await pair.disk.run(project, "log", "-1", "--format=%s", "main") == "theirs")
        #expect(try pair.disk.files(project) == files)
        #expect(try await pair.disk.run(project, "status", "--porcelain").isEmpty)
    }

    /// Git goes ahead from there too. No file is lost, and it does not say that all went well.
    @Test func `a branch that goes back, or gives its place to another one, right before is not taken for a success`() async throws {
        for (work, problem) in [
            ("git update-ref refs/heads/main main~1; git read-tree -m -u HEAD~0", IntegrationProblem.unconfirmed),
            ("git switch -q -c other", .targetUnfinished),
        ] {
            let pair = try await Pair(), project = pair.project
            try await pair.commit("echo f > a.txt", in: pair.source)
            try await pair.disk.run(project, "commit", "--allow-empty", "-m", "empty")
            let git = try pair.disk.git(at: Disk.merging, "(cd '\(project)'; \(work)) >&2")
            #expect(try await pair.integrate(git: git) == .problem(problem))
            #expect(pair.text(project + "/a.txt") == "f\n")
        }
    }

    /// Git could not move the branch, with the files already there.
    private func gitStopping(_ pair: Pair, then work: String) throws -> GitCommand {
        let lock = pair.project + "/.git/refs/heads/main.lock"
        return try pair.disk.git(at: Disk.merging, """
        touch '\(lock)'
        git "$@"
        code=$?
        rm '\(lock)'
        cd '\(pair.project)'
        { \(work); } >/dev/null 2>&1
        exit $code
        """)
    }

    @Test func `a branch that is locked stays, and the files go back`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt; echo f > new.txt; git rm -q run.sh", in: pair.source)
        try await pair.shell("echo mine > x.log", in: pair.project)
        try await pair.expectRefusal(.gitBusy, git: try gitStopping(pair, then: ":"))
    }

    /// The new files are already part of what they did.
    @Test func `a commit that the person makes with the new files in the middle keeps them`() async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt", in: pair.source)
        let outcome = try await pair.integrate(git: try gitStopping(pair, then: "git -c user.name=Ana -c user.email=ana commit -qm theirs"))
        #expect(outcome == .headChanged(branch: "main", currentCommit: try await pair.commit(of: "main")))
        #expect(try await pair.disk.run(project, "log", "-1", "--format=%s", "main") == "theirs")
        #expect(pair.text(project + "/a.txt") == "f\n" && pair.text(project + "/new.txt") == "f\n")
        #expect(try await pair.disk.run(project, "status", "--porcelain").isEmpty)
    }

    @Test(arguments: [
        ("echo mine > a.txt", "a.txt"), ("echo mine > mine.txt", "mine.txt"), ("echo mine > added.txt; git add added.txt", "added.txt"),
        ("echo mine > run.sh", "run.sh"),
    ])
    func `files that the person changed in the middle are not taken back`(work: String, path: String) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; git rm -q run.sh", in: pair.source)
        let old = try await pair.commit(of: "main")
        #expect(try await pair.integrate(git: try gitStopping(pair, then: work)) == .problem(.targetUnfinished))
        #expect(pair.text(project + "/" + path) == "mine\n")
        #expect(try await pair.commit(of: "main") == old)
    }

    @Test func `the branch tells whether it moved, and not the command`() async throws {
        for isOpen in [true, false] {
            let pair = try await Pair(), part = isOpen ? Disk.merging : "update-ref -m Nexo"
            if !isOpen { try await pair.disk.run(pair.project, "switch", "-c", "livre") }
            try await pair.commit("echo f > a.txt", in: pair.source)
            try await pair.expectRefusal(.failed, git: try pair.disk.git(at: part, "exit 1"))
            let outcome = try await pair.integrate(git: try pair.disk.git(at: part, "git \"$@\"; exit 1"))
            guard case .merged(let result) = outcome else { throw NexoError.invalidResponse }
            #expect(try await pair.commit(of: "main") == result.commit)
        }
    }

    /// A limit on the size of a file stops Git in the same place as a full disk: in the middle of a file.
    @Test func `files that stop halfway leave everything where it is, the branch too, and say so`() async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; head -c 300000 /dev/urandom > big.bin; echo f > z.txt", in: pair.source)
        try await pair.shell("echo mine > x.log", in: project)
        let old = try await pair.commit(of: "main")
        let small = try pair.disk.git(at: Disk.merging, "trap '' XFSZ; ulimit -f 100; git \"$@\"; exit $?")
        #expect(try await pair.integrate(git: small) == .problem(.targetUnfinished))
        #expect(try await pair.commit(of: "main") == old)
        #expect(pair.text(project + "/a.txt") == "f\n" && pair.text(project + "/x.log") == "mine\n" && pair.text(project + "/src/b c.txt") != nil)
        #expect(!isPresent(project + "/.git/index.lock"))
        try await pair.shell("git reset -q --hard; git clean -fdq", in: project)

        // It says no before the first file.
        let full = try pair.disk.git(at: Disk.merging, "echo 'fatal: No space left on device' >&2; exit 128")
        try await pair.expectRefusal(.noSpace, git: full)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test func `only the first line of Git, whole, tells that no file was written`() {
        let changes = "error: Your local changes to the following files would be overwritten by merge:"
        #expect(GitCommand.obstacle(Data((changes + "\n\ta.txt\n").utf8)) == .changes)
        for words in ["error: unable to write file \(changes)\n", "error: x\n\(changes)\n", changes + " x\n", ""] {
            #expect(GitCommand.obstacle(Data(words.utf8)) == nil)
        }
    }

    @Test func `a target that is opened or changed right before is found`() async throws {
        let pair = try await Pair(), disk = pair.disk, once = disk.base + "/once", other = disk.base + "/other"
        try await disk.run(pair.project, "branch", "livre")
        try await pair.commit("echo f > a.txt", in: pair.source)
        // The first look is over once the objects are looked at.
        func late(_ text: String) throws -> GitCommand { try disk.git(at: "rev-list --objects", "[ -e '\(once)' ] || { touch '\(once)'; \(text); } >&2") }
        let opened = try late("git -C '\(pair.project)' worktree add '\(other)' livre")
        let plan = try await pair.plan(into: "livre"), files = try disk.files(pair.project)
        #expect(try await pair.integrate(plan, git: opened) == .problem(.failed))
        #expect(try await pair.commit(of: "livre") == plan.expectedTargetCommit)
        #expect(try disk.files(other) == files)

        for (work, problem) in [("echo mine > '\(pair.project)/a.txt'", IntegrationProblem.targetDirty), ("echo mine > '\(pair.source)/a.txt'", .sourceDirty)] {
            try FileManager.default.removeItem(atPath: once)
            let main = try await pair.commit(of: "main")
            #expect(try await pair.integrate(git: try late(work)) == .problem(problem))
            #expect(try await pair.commit(of: "main") == main)
            #expect(pair.text((problem == .targetDirty ? pair.project : pair.source) + "/a.txt") == "mine\n")
            try await disk.run(pair.project, "checkout", "--", "a.txt")
        }
    }

    // MARK: One at a time, and stopping

    /// Holds the first command that has `part` until `release` is there, and leaves `note` when it gets there.
    private func holding(_ disk: Disk, _ part: String) throws -> (git: GitCommand, note: String, release: String) {
        let note = disk.base + "/note", release = disk.base + "/release"
        return (try disk.git(at: part, "touch '\(note)'; while [ ! -e '\(release)' ]; do /bin/sleep 0.05; done"), note, release)
    }

    private func arrival(_ note: String) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !isPresent(note) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func letGo(_ release: String) throws { try #require(FileManager.default.createFile(atPath: release, contents: nil)) }

    @Test func `a repository does one thing at a time, and the others are told`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), (git, note, release) = try holding(disk, "rev-list --objects")
        let maker = WorktreeMaker(git: git, limits: patient)
        let integrator = WorktreeIntegrator(git: git, maker: maker, limits: patientIntegration)
        let new = WorktreePlan(project: pair.source, start: .new(branch: "nova", from: .branch("main")), folder: disk.base + "/new")
        async let merging = integrator.integrate(plan)
        try await arrival(note)
        #expect(await integrator.integrate(plan) == .problem(.gitBusy))
        #expect(await maker.create(new) == .failed(.gitBusy, leavesWorktree: false))
        try letGo(release)
        try await pair.expectMerged(await merging, isFast: true)
        guard case .created = await maker.create(new) else { throw NexoError.invalidResponse }

        // And the other way around.
        try await pair.commit("echo g > g.txt", in: pair.source)
        for path in [note, release] { try FileManager.default.removeItem(atPath: path) }
        let (slow, _, _) = try holding(disk, Disk.filling), other = WorktreeMaker(git: slow, limits: patient)
        let second = WorktreePlan(project: pair.project, start: .new(branch: "outra", from: .branch("main")), folder: disk.base + "/second")
        let again = try await pair.plan()
        async let making = other.create(second)
        try await arrival(note)
        let blocked = WorktreeIntegrator(git: slow, maker: other, limits: patientIntegration)
        #expect(await blocked.integrate(again) == .problem(.gitBusy))
        try letGo(release)
        guard case .created = await making else { throw NexoError.invalidResponse }
        try await pair.expectMerged(await blocked.integrate(again), isFast: true)
    }

    @Test func `stopping it before it writes changes nothing, and later it goes to the end`() async throws {
        for (part, isLate) in [("rev-list --objects", false), (Disk.merging, true)] {
            for isEnding in [true, false] {
                let pair = try await Pair()
                try await pair.commit("echo f > f.txt", in: pair.source)
                let plan = try await pair.plan(), before = try await pair.everything()
                let (git, note, release) = try holding(pair.disk, part), stop = GitCommand.Stop()
                let integrator = WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: patientIntegration)
                async let merging = integrator.integrate(plan, stop: stop)
                try await arrival(note)
                #expect(integrator.isWriting == isLate)
                if isEnding { integrator.stop() } else { stop.ask() }
                if isLate { try letGo(release) }
                let outcome = await merging
                #expect(!integrator.isWriting)
                if isLate {
                    try await pair.expectMerged(outcome, isFast: true)
                } else {
                    #expect(outcome == .problem(.cancelled))
                    try letGo(release)
                    #expect(try await pair.everything() == before)
                }
                if isEnding { #expect(await integrator.integrate(plan) == .problem(.cancelled)) }
            }
        }
    }

    @Test func `one that takes too long before it writes is ended`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), before = try await pair.everything(), (git, _, release) = try holding(pair.disk, "rev-list --objects")
        var limits = patientIntegration
        limits.contents = .milliseconds(500)
        let outcome = await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git), limits: limits).integrate(plan)
        try letGo(release)
        #expect(outcome == .problem(.timedOut))
        #expect(try await pair.everything() == before)
    }
}
