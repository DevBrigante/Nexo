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

    /// What a person, or an agent, does in the folder of the target.
    private static let commit = "git -c user.name=Ana -c user.email=ana commit -q --allow-empty -m theirs"

    /// Runs `work` in the project at the command that has `part`, before or after it. How it ended goes to `code`.
    private func gitWorking(_ pair: Pair, at part: String, isAfter: Bool = false, _ work: String) throws -> GitCommand {
        let text = "(cd '\(pair.project)'; \(work)) >&2; echo $? > '\(pair.disk.base)/code'"
        return try pair.disk.git(at: part, isAfter ? "git \"$@\"; code=$?; \(text); exit $code" : text)
    }

    /// Whether what `gitWorking` ran went well.
    private func wentWell(_ pair: Pair) throws -> Bool { try #require(pair.text(pair.disk.base + "/code")) == "0\n" }

    /// After the first look, and right before Git holds the branch.
    @Test(arguments: [false, true])
    func `a commit of the person right before the branch is held stays, and nothing is written`(isFast: Bool) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt; git rm -q run.sh", in: pair.source)
        if !isFast { try await pair.commit("echo m > m.txt", in: project) }
        try await pair.shell("echo mine > x.log", in: project)
        let old = try await pair.commit(of: "main"), files = try pair.disk.files(project)
        let outcome = try await pair.integrate(git: try gitWorking(pair, at: Disk.holding, Self.commit)), now = try await pair.commit(of: "main")
        #expect(try wentWell(pair) && now != old && outcome == .headChanged(branch: "main", currentCommit: now))
        #expect(try await pair.disk.run(project, "log", "-1", "--format=%s", "main") == "theirs")
        #expect(try pair.disk.files(project) == files && pair.locks().isEmpty)
        #expect(try await pair.disk.run(project, "status", "--porcelain").isEmpty)
    }

    /// The branch is held all the same, and the worktree is not.
    @Test(arguments: ["git switch -q -c other", "git switch -q -c other; git switch -q main", "git switch -q --detach"])
    func `a worktree that leaves the target right before the branch is held is left alone`(work: String) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt", in: pair.source)
        let old = try await pair.commit(of: "main"), files = try pair.disk.files(project)
        #expect(try await pair.integrate(git: try gitWorking(pair, at: Disk.holding, work)) == .problem(.failed))
        #expect(try wentWell(pair) && pair.disk.files(project) == files && pair.locks().isEmpty)
        #expect(try await pair.commit(of: "main") == old)
        if work.contains("other") { #expect(try await pair.commit(of: "other") == old) }
    }

    /// Right before Git writes, and right after.
    @Test(arguments: [false, true], [commit, "git switch -q -c other", "git update-ref refs/heads/main main~1", "git branch -M main x"])
    func `with the branch held, nobody moves it or takes the worktree out of it`(isAfter: Bool, work: String) async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt", in: pair.source)
        let old = try await pair.commit(of: "main"), new = try await pair.commit(of: Pair.branch)
        try await pair.expectMerged(try await pair.integrate(git: try gitWorking(pair, at: Disk.merging, isAfter: isAfter, work)), isFast: true)
        #expect(try !wentWell(pair))
        #expect(try await pair.commit(of: "main") == new)
        #expect(try await pair.disk.run(project, "rev-parse", "main@{1}") == old)
        // Git may have made it before it found out, and it is where the person was.
        if try await pair.disk.branches(project).contains("other") { #expect(try await pair.commit(of: "other") == old) }
    }

    /// Two that Git lets happen, and one new file that is in nobody's way.
    @Test func `what the person does to the files after they are written stays, and only the branch waits`() async throws {
        for (work, path, content) in [
            ("echo mine > a.txt", "a.txt", "mine\n"), ("echo mine > run.sh", "run.sh", "mine\n"),
            ("echo mine > added.txt; git add added.txt", "added.txt", "mine\n"), ("git reset -q --hard", "a.txt", "a\n"),
        ] {
            let pair = try await Pair(), project = pair.project
            try await pair.commit("echo f > a.txt; echo '# f' >> run.sh", in: pair.source)
            let old = try await pair.commit(of: "main"), git = try gitWorking(pair, at: Disk.merging, isAfter: true, work)
            #expect(try await pair.integrate(git: git) == .problem(.targetUnfinished))
            #expect(pair.text(project + "/" + path) == content)
            #expect(try await pair.commit(of: "main") == old && pair.locks().isEmpty)
            // What Git left for the commit that the person may still make, unless they took everything back.
            #expect(isPresent(project + "/.git/SQUASH_MSG") == !work.hasPrefix("git reset"))
        }
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt", in: pair.source)
        let git = try gitWorking(pair, at: Disk.merging, isAfter: true, "touch a.txt; echo mine > mine.txt")
        guard case .merged = try await pair.integrate(git: git) else { throw NexoError.invalidResponse }
        #expect(try await pair.disk.run(pair.project, "status", "--porcelain") == "?? mine.txt")
    }

    // MARK: What Git writes, and would take for another thing

    /// A file that Git gives back in another way than it takes it.
    struct Written: Sendable, CustomTestStringConvertible {
        var testDescription: String
        /// For `printf`, as it is in the commit.
        var content = "one\\r\\ntwo\\r\\n"
        var attributes = "", settings: [String] = []
        /// They are of this repository alone, and not of a commit.
        var isPrivate = false
        /// As it is in the folder. The same as in the commit when `nil`.
        var onDisk: String?

        static let all = [
            Written(testDescription: "eol", attributes: "*.win text eol=lf"),
            Written(testDescription: "both line breaks", content: "one\\r\\ntwo\\n", attributes: "*.win text eol=crlf", onDisk: "one\r\ntwo\r\n"),
            Written(
                testDescription: "autocrlf", content: "one\\r\\ntwo\\n", attributes: "*.win text", settings: ["core.autocrlf", "true"],
                onDisk: "one\r\ntwo\r\n"
            ),
            Written(testDescription: "autocrlf that only takes", attributes: "*.win text", settings: ["core.autocrlf", "input"]),
            Written(testDescription: "encoding", attributes: "*.win text eol=lf working-tree-encoding=ISO-8859-1"),
            Written(testDescription: "ident", content: "$Id: mine $\\n", attributes: "*.win ident"),
            Written(
                testDescription: "one folder at a time", content: "one\\r\\ntwo\\n",
                attributes: "/one.win text eol=crlf\ndeep/er/*.win text eol=crlf\n\"/ space.win\" text eol=crlf", onDisk: "one\r\ntwo\r\n"
            ),
            Written(
                testDescription: "one folder at a time, only here", content: "one\\r\\ntwo\\n",
                attributes: "/one.win text eol=crlf\ndeep/er/*.win text eol=crlf", isPrivate: true, onDisk: "one\r\ntwo\r\n"
            ),
        ]
    }

    private static let writtenNames = ["one.win", "-dash.win", " space.win", "deep/er/a b.win", "deep/er/ç.win"]

    /// The attributes come with the source, or are only in the target.
    private func pair(_ written: Written, isFast: Bool) async throws -> Pair {
        let pair = try await Pair(), names = Self.writtenNames.map { "'./\($0)'" }.joined(separator: " ")
        try await pair.shell("""
        mkdir -p deep/er
        for name in \(names); do printf '\(written.content)' > "$name"; done
        # Otherwise Git may look at them again, by the attributes of later.
        touch -t 202001010000 \(names)
        git -c core.autocrlf=false add -A
        git commit -qm files
        """, in: pair.source)
        if !written.settings.isEmpty { try await pair.disk.run(pair.project, "config", written.settings[0], written.settings[1]) }
        let folder = isFast ? pair.source : pair.project
        let file = written.isPrivate ? pair.project + "/.git/info/attributes" : folder + "/.gitattributes"
        try (written.attributes + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        try await pair.shell("git add -A; git commit -q --allow-empty -m attributes", in: folder)
        return pair
    }

    /// Somebody may touch the files too, and then Git looks inside them again.
    @Test(arguments: Written.all, [true, false])
    func `a file that Git writes in its own way is whole, as after a common merge`(written: Written, isFast: Bool) async throws {
        let names = Self.writtenNames
        for (isTouched, isLate) in [(false, false), (true, false), (true, true)] {
            let pair = try await pair(written, isFast: isFast), project = pair.project, copy = pair.disk.base + "/copy"
            try await pair.shell("cp -Rp '\(project)' '\(copy)'; git -C '\(copy)' merge -q --no-edit \(Pair.branch)", in: project)
            let touch = "touch -t 202101010000 \(names.map { "'./\($0)'" }.joined(separator: " "))"
            let git = !isTouched ? pair.disk.git : isLate
                ? try pair.disk.git(at: "status --porcelain=v1 -z --no-renames --untracked-files=no --ignore", "(cd '\(project)' && \(touch)) >&2")
                : try gitWorking(pair, at: Disk.merging, isAfter: true, touch)
            let outcome = try await pair.integrate(git: git)
            guard case .merged(let result) = outcome else {
                Issue.record("\(outcome), touched: \(isTouched), late: \(isLate)")
                continue
            }
            #expect(result.wasFastForward == isFast)
            #expect(try await pair.commit(of: "main") == result.commit)
            #expect(try pair.disk.files(project) == pair.disk.files(copy))
            #expect(try await pair.disk.run(project, "rev-parse", "main^{tree}") == pair.disk.run(copy, "rev-parse", "main^{tree}"))
            #expect(try pair.locks().isEmpty && !isPresent(project + "/.git/SQUASH_MSG"))
            if let onDisk = written.onDisk { #expect(pair.text(project + "/one.win")?.utf8.elementsEqual(onDisk.utf8) == true) }
            // Git itself takes them for changed. Without that, this would say nothing.
            try await pair.shell(touch, in: project)
            #expect(try await !pair.disk.run(project, "diff", "--name-only").isEmpty)
        }
    }

    /// The last one is what Git itself would keep of the file.
    @Test(arguments: ["echo mine >> one.win", "printf 'one\\ntwo\\n' > one.win", "rm one.win; ln -s a.txt one.win", "rm one.win", "chmod +x one.win"], [false, true])
    func `what the person does to a file that Git wrote in its own way is still seen`(work: String, isLate: Bool) async throws {
        let pair = try await pair(Written.all[0], isFast: true), project = pair.project
        let old = try await pair.commit(of: "main"), new = try await pair.commit(of: Pair.branch)
        let git = isLate
            ? try pair.disk.git(at: "status --porcelain=v1 -z --no-renames --untracked-files=no --ignore", "(cd '\(project)' && \(work)) >&2")
            : try gitWorking(pair, at: Disk.merging, isAfter: true, work)
        #expect(try await pair.integrate(git: git) == .problem(isLate ? .unconfirmed : .targetUnfinished))
        #expect(try await pair.commit(of: "main") == (isLate ? new : old))
        let text = pair.text(project + "/one.win")
        #expect(text?.utf8.elementsEqual("one\r\ntwo\r\n".utf8) != true || work.hasPrefix("chmod"))
    }

    /// Both what goes to Git and what comes back are more than it holds at once.
    @Test func `many files that Git writes in its own way, and a large one, are whole`() async throws {
        let pair = try await Pair()
        try await pair.shell("""
        mkdir many
        i=0; while [ $i -lt 1500 ]; do printf '%s\\r\\n' $i > many/a-long-name-to-fill-what-goes-to-git-$i.win; i=$((i+1)); done
        head -c 24000000 /dev/zero | tr '\\0' 'x' > large.win; printf '\\r\\n' >> large.win
        find many large.win -type f -exec touch -t 202001010000 {} +
        git add -A; git commit -qm files
        echo '*.win text eol=lf' > .gitattributes; git add .gitattributes; git commit -qm attributes
        """, in: pair.source)
        let git = try gitWorking(pair, at: Disk.merging, isAfter: true, "find many large.win -type f -exec touch -t 202101010000 {} +")
        guard case .merged(let result) = try await pair.integrate(git: git) else { throw NexoError.invalidResponse }
        #expect(try await pair.commit(of: "main") == result.commit)
        #expect(try pair.disk.files(pair.project) == pair.disk.files(pair.source))
    }

    /// The first question about the folder after the branch moved.
    @Test func `what happens after the branch moved is told as it is`() async throws {
        for (work, isMerged) in [
            (Self.commit, true), ("git switch -q -c other", false), ("echo mine > a.txt", false), ("git switch -q --detach", false),
        ] {
            let pair = try await Pair()
            try await pair.commit("echo f > a.txt", in: pair.source)
            let new = try await pair.commit(of: Pair.branch)
            let git = try pair.disk.git(at: "symbolic-ref --quiet HEAD", """
            if [ ! -e '\(pair.disk.base)/once' ] && [ "$(git -C '\(pair.project)' rev-parse main)" = \(new) ]; then
            touch '\(pair.disk.base)/once'
            (cd '\(pair.project)'; \(work)) >&2
            fi
            """)
            let outcome = try await pair.integrate(git: git)
            if isMerged {
                guard case .merged(let result) = outcome else { throw NexoError.invalidResponse }
                #expect(result.commit == new)
                #expect(try await pair.commit(of: "main~1") == new)
            } else {
                #expect(outcome == .problem(.unconfirmed), "\(work)")
                #expect(try await pair.commit(of: "main") == new)
            }
            try #require(isPresent(pair.disk.base + "/once"))
        }
    }

    /// Both for a branch that cannot be read, and for one that somebody took back at once.
    @Test func `a branch that cannot be read again, or went back, is not said to be integrated nor unfinished`() async throws {
        for isOpen in [true, false] {
            for work in ["exit 1", "git -C \"$P\" update-ref refs/heads/main main~1 >&2"] {
                let pair = try await Pair()
                if !isOpen { try await pair.disk.run(pair.project, "switch", "-c", "livre") }
                try await pair.commit("echo f > a.txt", in: pair.source)
                let new = try await pair.commit(of: Pair.branch)
                let git = try pair.disk.git(at: "for-each-ref", "P='\(pair.project)'; [ \"$(git -C \"$P\" rev-parse main)\" != \(new) ] || { \(work); }")
                #expect(try await pair.integrate(git: git) == .problem(.unconfirmed))
                #expect(try pair.locks().isEmpty)
            }
        }
    }

    /// The one that holds the branch may go away, or say nothing, and the branch itself tells.
    @Test func `the branch tells whether it moved, and not the command`() async throws {
        for isOpen in [true, false] {
            let pair = try await Pair(), project = pair.project
            if !isOpen { try await pair.disk.run(project, "switch", "-c", "livre") }
            try await pair.commit("echo f > a.txt", in: pair.source)
            let old = try await pair.commit(of: "main")
            try await pair.expectRefusal(.gitBusy, git: try pair.disk.git(at: Disk.holding, "exit 1"))
            // It ends at the word that would make the change, without a word.
            func saying(_ lines: Int) -> String {
                "{ i=0; while [ $i -lt \(lines) ]; do read -r line; echo \"$line\"; i=$((i+1)); done; [ \(lines) = 4 ] || read -r line; } | git \"$@\""
            }
            let left = try pair.disk.git(at: Disk.holding, saying(3) + "; exit 1")
            #expect(try await pair.integrate(git: left) == .problem(isOpen ? .targetUnfinished : .failed))
            #expect(try await pair.commit(of: "main") == old && pair.locks().isEmpty)
            if isOpen {
                #expect(pair.text(project + "/a.txt") == "f\n")
                try await pair.shell("git reset -q --hard", in: project)
                // Somebody else gets to the branch as soon as it is free, and then it is not where it was.
                let taken = try pair.disk.git(at: Disk.holding, saying(3) + "; (cd '\(project)'; \(Self.commit)) >&2; exit 1")
                #expect(try await pair.integrate(git: taken) == .problem(.unconfirmed))
                #expect(try await pair.commit(of: "main~1") == old && pair.locks().isEmpty)
                try await pair.shell("git reset -q --hard \(old)", in: project)
            }
            // It makes the change, and nobody hears of it.
            let silent = try pair.disk.git(at: Disk.holding, saying(4) + " | while read -r line; do [ \"$line\" = 'commit: ok' ] || echo \"$line\"; done; exit 1")
            guard case .merged(let result) = try await pair.integrate(git: silent) else { throw NexoError.invalidResponse }
            #expect(try await pair.commit(of: "main") == result.commit)
        }
    }

    @Test(arguments: ["refs/heads/main.lock", "HEAD.lock", "index.lock"])
    func `a lock of another Git is respected, and stays`(path: String) async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt", in: pair.source)
        let lock = pair.project + "/.git/" + path
        try "theirs".write(toFile: lock, atomically: false, encoding: .utf8)
        try await pair.expectRefusal(.gitBusy)
        try FileManager.default.removeItem(atPath: lock)
        // Also one that comes after the last look.
        if path == "index.lock" {
            #expect(try await pair.integrate(git: try gitWorking(pair, at: Disk.merging, "echo theirs > .git/index.lock")) == .problem(.gitBusy))
            #expect(try pair.locks() == ["index.lock"] && pair.text(pair.project + "/a.txt") == "a\n")
            try FileManager.default.removeItem(atPath: lock)
        }
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test func `a Git that is killed while it writes leaves what it wrote, and the branch where it was`() async throws {
        let pair = try await Pair(), project = pair.project
        try await pair.commit("echo f > a.txt; echo f > new.txt; echo f > z.txt", in: pair.source)
        try await pair.shell("echo mine > x.log", in: project)
        let old = try await pair.commit(of: "main")
        #expect(try await pair.integrate(git: try pair.disk.gitChanging("kill -9 $pid")) == .problem(.targetUnfinished))
        #expect(try await pair.commit(of: "main") == old)
        // Its own lock stays, as with any Git that is killed. The one of the branch does not.
        #expect(try pair.locks() == ["index.lock"])
        #expect(pair.text(project + "/x.log") == "mine\n" && pair.text(project + "/src/b c.txt") != nil)
    }

    @Test func `the message of another merge is of the person, and is a reason to wait`() async throws {
        let pair = try await Pair(), message = pair.project + "/.git/SQUASH_MSG"
        try await pair.commit("echo f > a.txt", in: pair.source)
        try "Squashed commit of the following:\n\ncommit \(try await pair.commit(of: Pair.branch))\nmine".write(toFile: message, atomically: true, encoding: .utf8)
        try await pair.expectRefusal(.targetBusy)
        try FileManager.default.removeItem(atPath: message)
        // One that takes the place of ours.
        let git = try gitWorking(pair, at: Disk.merging, isAfter: true, "echo mine > .git/SQUASH_MSG")
        guard case .merged = try await pair.integrate(git: git) else { throw NexoError.invalidResponse }
        #expect(pair.text(message) == "mine\n")
    }

    @Test func `a disk that never answers is only waited for until the deadline`() {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        #expect(IntegrationDisk.ask(until: .init(awakeFor: .seconds(60))) { 1 } == 1)
        #expect(IntegrationDisk.ask(until: .init(awakeFor: .milliseconds(50))) { gate.wait() } == nil)
        #expect(IntegrationDisk.ask(until: .init(awakeFor: .seconds(60))) { 2 } == 2)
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
        // The Finder may come meanwhile, and that is nothing that Git wrote.
        let seen = try pair.disk.git(at: Disk.merging, """
        mkdir '\(project)/only'; echo finder > '\(project)/only/.DS_Store'
        echo 'fatal: No space left on device' >&2; exit 128
        """)
        #expect(try await pair.integrate(git: seen) == .problem(.noSpace))
        try FileManager.default.removeItem(atPath: project + "/only")
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test func `only the first line of Git, whole, tells that no file was written`() {
        let changes = "error: Your local changes to the following files would be overwritten by merge:"
        #expect(GitCommand.obstacle(Data((changes + "\n\ta.txt\n").utf8)) == .changes)
        for words in ["error: unable to write file \(changes)\n", "error: x\n\(changes)\n", changes + " x\n", ""] {
            #expect(GitCommand.obstacle(Data(words.utf8)) == nil)
        }
    }

    @Test func `a target that is opened right before the branch is held is found, and then nobody opens it`() async throws {
        let pair = try await Pair(), disk = pair.disk, other = disk.base + "/other"
        try await disk.run(pair.project, "branch", "livre")
        try await pair.commit("echo f > a.txt", in: pair.source)
        let open = "git worktree add -q '\(other)' livre", plan = try await pair.plan(into: "livre"), files = try disk.files(pair.project)
        #expect(try await pair.integrate(plan, git: try gitWorking(pair, at: Disk.holding, open)) == .problem(.failed))
        #expect(try wentWell(pair) && disk.files(other) == files && pair.locks().isEmpty)
        #expect(try await pair.commit(of: "livre") == plan.expectedTargetCommit)
        #expect(try await disk.run(other, "status", "--porcelain").isEmpty)
        try await disk.run(pair.project, "worktree", "remove", other)

        let held = try disk.gitHeld(pair.project, "livre", "(cd '\(pair.project)'; \(open)); echo $? > '\(disk.base)/code'")
        guard case .merged = try await pair.integrate(plan, git: held) else { throw NexoError.invalidResponse }
        #expect(try !wentWell(pair))
        #expect(await disk.worktrees(pair.project).allSatisfy { $0.branch != "livre" })
    }

    /// A worktree that already exists may go to the branch even while it is held.
    @Test func `a worktree that goes to the target at the last moment is found, before or after`() async throws {
        for isLate in [false, true] {
            let pair = try await Pair(), disk = pair.disk, other = disk.base + "/other", move = "git -C '\(other)' switch -q livre"
            try await disk.run(pair.project, "branch", "livre")
            try await disk.run(pair.project, "worktree", "add", "-b", "outra", other)
            try await pair.commit("echo f > a.txt", in: pair.source)
            let plan = try await pair.plan(into: "livre"), files = try disk.files(other)
            // The last word to the one that holds the branch is after every look.
            let git = try isLate
                ? disk.git(at: Disk.holding, "{ i=0; while read -r line; do i=$((i+1)); [ $i != 4 ] || \(move) >&2; echo \"$line\"; done; } | git \"$@\"; exit $?")
                : disk.gitHeld(pair.project, "livre", move)
            #expect(try await pair.integrate(plan, git: git) == .problem(isLate ? .unconfirmed : .failed))
            #expect(try await disk.run(other, "symbolic-ref", "HEAD") == "refs/heads/livre")
            #expect(try await pair.commit(of: "livre") == (isLate ? plan.expectedSourceCommit : plan.expectedTargetCommit))
            #expect(try disk.files(other) == files && pair.locks().isEmpty)
        }
    }

    /// During the merge of the objects, and with the branch already held.
    @Test func `files that change after the first look are found`() async throws {
        for isHeld in [false, true] {
            for isSource in [false, true] {
                let pair = try await Pair(), folder = isSource ? pair.source : pair.project, work = "echo mine > '\(folder)/a.txt'"
                try await pair.commit("echo f > a.txt", in: pair.source)
                let main = try await pair.commit(of: "main")
                let git = isHeld ? try pair.disk.gitHeld(pair.project, "main", work) : try pair.disk.git(at: "rev-list --objects", work)
                #expect(try await pair.integrate(git: git) == .problem(isSource ? .sourceDirty : .targetDirty))
                #expect(try await pair.commit(of: "main") == main && pair.locks().isEmpty)
                #expect(pair.text(folder + "/a.txt") == "mine\n")
            }
        }
    }

    /// The source is not held: somebody may be working there.
    @Test func `a commit in the source after the last look is not part of what was asked`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt", in: pair.source)
        let seen = try await pair.commit(of: Pair.branch)
        let git = try pair.disk.git(at: Disk.merging, "(cd '\(pair.source)'; echo later > a.txt; \(Self.commit) -a) >&2")
        try await pair.expectMerged(try await pair.integrate(git: git), isFast: true)
        #expect(try await pair.commit(of: "main") == seen)
        #expect(try await pair.commit(of: Pair.branch + "~1") == seen)
        #expect(pair.text(pair.project + "/a.txt") == "f\n")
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
                let plan = try await pair.plan(), before = try pair.everything()
                let (git, note, release) = try holding(pair.disk, part), stop = GitCommand.Stop()
                let maker = WorktreeMaker(git: git, limits: patient)
                let integrator = WorktreeIntegrator(git: git, maker: maker, limits: patientIntegration)
                async let merging = integrator.integrate(plan, stop: stop)
                try await arrival(note)
                #expect(maker.isWriting == isLate)
                if isEnding { integrator.stop() } else { stop.ask() }
                if isLate { try letGo(release) }
                let outcome = await merging
                #expect(!maker.isWriting)
                if isLate {
                    try await pair.expectMerged(outcome, isFast: true)
                } else {
                    #expect(outcome == .problem(.cancelled))
                    try letGo(release)
                    #expect(try pair.everything() == before)
                }
                if isEnding { #expect(await integrator.integrate(plan) == .problem(.cancelled)) }
            }
        }
    }

    @Test func `one that takes too long before it writes is ended`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), before = try pair.everything(), (git, _, release) = try holding(pair.disk, "rev-list --objects")
        var limits = patientIntegration
        limits.contents = .milliseconds(500)
        let outcome = await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git), limits: limits).integrate(plan)
        try letGo(release)
        #expect(outcome == .problem(.timedOut))
        #expect(try pair.everything() == before)
    }

    /// The Git that holds the branch, the one that would write the files, and the one that would only move the branch.
    @Test(arguments: [(Disk.holding, true), (Disk.merging, true), (Disk.holding, false)])
    func `one that takes too long to start writing is ended, and says that it was late`(part: String, isOpen: Bool) async throws {
        let pair = try await Pair()
        if !isOpen { try await pair.disk.run(pair.project, "switch", "-c", "livre") }
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(), before = try pair.everything(), (git, _, release) = try holding(pair.disk, part)
        var limits = patientIntegration
        limits.files = .seconds(3)
        let outcome = await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git), limits: limits).integrate(plan)
        try letGo(release)
        #expect(outcome == .problem(.timedOut))
        #expect(try pair.everything() == before)
    }

    /// As with the service: nobody is there to say that the change should be made.
    @Test func `a change that is held and forgotten changes nothing and leaves no lock`() async throws {
        let pair = try await Pair(), project = pair.project, record = project + "/.git"
        try await pair.commit("echo f > f.txt", in: pair.source)
        let old = try await pair.commit(of: "main"), new = try await pair.commit(of: Pair.branch), before = try pair.everything()
        func hold(from old: String) throws -> GitCommand.Held {
            try pair.disk.git.hold(
                "main", from: old, to: new, note: "note", ["--git-dir", record, "--work-tree", project], in: project,
                until: .init(awakeFor: .seconds(60)), .init()
            )
        }
        func forget() throws {
            guard case .ready = try hold(from: old) else { throw NexoError.invalidResponse }
            #expect(try pair.locks() == [])
        }
        do {
            guard case .ready(let change) = try hold(from: old) else { throw NexoError.invalidResponse }
            #expect(try pair.locks() == ["HEAD.lock", "refs/heads/main.lock"])
            // Another one does not get it meanwhile.
            guard case .refused(let answer) = try hold(from: old) else { throw NexoError.invalidResponse }
            #expect(answer.complaint == .busy)
            withExtendedLifetime(change) {}
        }
        #expect(try pair.everything() == before)
        guard case .refused = try hold(from: new) else { throw NexoError.invalidResponse }
        #expect(try pair.everything() == before)

        guard case .ready(let change) = try hold(from: old) else { throw NexoError.invalidResponse }
        #expect(try change.make(until: .init(awakeFor: .seconds(60))) == nil)
        #expect(try await pair.commit(of: "main") == new && pair.locks().isEmpty)
        #expect(throws: GitCommand.Failure.self) { try change.make(until: .init(awakeFor: .seconds(60))) }
    }

    /// The end of the service, as Git sees it.
    @Test func `when the one that holds a change is killed, Git gives it up`() async throws {
        let pair = try await Pair()
        try await pair.commit("echo f > f.txt", in: pair.source)
        let before = try pair.everything(), note = pair.disk.base + "/note"
        try await pair.shell("""
        /bin/sh -c 'printf "start\\nupdate refs/heads/main %s %s\\nprepare\\n" "$1" "$2"; echo $$ > "$3"; exec sleep 60' - \
            "$(git rev-parse feat/a)" "$(git rev-parse main)" '\(note)' | git update-ref --stdin >/dev/null &
        while [ ! -e .git/refs/heads/main.lock ] || [ ! -s '\(note)' ]; do sleep 0.05; done
        kill -9 "$(cat '\(note)')"
        wait
        """, in: pair.project)
        #expect(try pair.everything() == before)
    }
}
