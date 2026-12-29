import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// Integrating in a repository from anyone, with programs of its own. As in `HostileRepositoryTests`, a Git without any care
/// has to fall into each trap first.
@Suite(.serialized, .timeLimit(.minutes(3))) struct HostileIntegrationTests {
    private struct Traps {
        let pair: Pair
        let traces: String

        init() async throws {
            pair = try await Pair()
            traces = try pair.disk.folder("traces")
        }

        func program(_ name: String, at path: String? = nil, then rest: String = "") throws -> String {
            try pair.disk.script(path ?? "program-" + name, "touch '\(traces)/\(name)'\n\(rest)")
        }

        func fired() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: traces)) }

        /// What a common merge runs. Then both branches and the folder go back to where they were.
        func careless(_ arguments: String = "") async throws -> Set<String> {
            let old = try await pair.commit(of: "main")
            try await pair.shell("git merge \(arguments) -m m feat/a >&2 || true", in: pair.project)
            let all = try fired()
            try await pair.shell("git merge --abort 2>/dev/null || true; git reset -q --hard \(old); git clean -fdq", in: pair.project)
            try clear()
            return all
        }

        func clear() throws { for name in try fired() { try FileManager.default.removeItem(atPath: traces + "/" + name) } }

        func set(_ name: String, _ value: String) async throws { try await pair.disk.run(pair.project, "config", name, value) }

        func expectRefusal(_ problem: IntegrationProblem, git: GitCommand? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            // Also looking at the files, for the test itself, would run them.
            let main = try await pair.commit(of: "main"), files = try pair.disk.files(pair.project)
            let outcome = try await pair.integrate(git: git)
            #expect(outcome == .problem(problem), sourceLocation: sourceLocation)
            #expect(try fired().isEmpty, sourceLocation: sourceLocation)
            #expect(try pair.disk.files(pair.project) == files, sourceLocation: sourceLocation)
            #expect(try await pair.commit(of: "main") == main, sourceLocation: sourceLocation)
        }
    }

    @Test(arguments: [true, false])
    func `no hook, monitor or signer of the repository runs`(isFast: Bool) async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit("echo f > a.txt; echo f > new.txt", in: pair.source)
        if !isFast { try await pair.commit("echo m > m.txt", in: pair.project) }
        let hooks = [
            "reference-transaction", "post-index-change", "post-merge", "pre-merge-commit", "prepare-commit-msg", "commit-msg", "post-checkout",
        ]
        _ = try pair.disk.folder("app/.git/hooks")
        for name in hooks { _ = try traps.program(name, at: "app/.git/hooks/" + name) }
        try await traps.set("core.fsmonitor", try traps.program("monitor", then: "exit 1"))
        try await traps.set("gpg.program", try traps.program("signer", then: "exit 1"))
        try await traps.set("core.editor", try traps.program("editor"))
        let sprung = try await traps.careless("--no-ff -S")
        try #require(sprung.isSuperset(of: ["reference-transaction", "post-index-change", "pre-merge-commit", "monitor", "signer"]))
        let outcome = try await pair.integrate()
        #expect(try traps.fired().isEmpty)
        // From here on it is the Git of the test that looks.
        try await pair.shell("rm -r .git/hooks; git config --unset core.fsmonitor", in: pair.project)
        try await pair.expectMerged(outcome, isFast: isFast)
    }

    /// Git makes no link there, and what one leads to may say anything of a rebase.
    @Test(arguments: ["rebase-merge", "rebase-apply", "worktrees/other"])
    func `a rebase behind a link may be of any branch`(name: String) async throws {
        let pair = try await Pair(), disk = pair.disk, files = FileManager.default, link = pair.project + "/.git/" + name
        try await disk.run(pair.project, "branch", "livre")
        try await pair.commit("echo f > f.txt", in: pair.source)
        let plan = try await pair.plan(into: "livre"), outside = disk.base + "/outside"
        if name == "worktrees/other" {
            try await disk.run(pair.project, "worktree", "add", "-b", "outra", disk.base + "/other")
            try files.moveItem(atPath: link, toPath: outside)
        }
        let rebase = try disk.folder(name == "worktrees/other" ? "outside/rebase-merge" : "outside")
        try "refs/heads/outra\n".write(toFile: rebase + "/head-name", atomically: true, encoding: .utf8)
        try files.createSymbolicLink(atPath: link, withDestinationPath: outside)
        try await pair.expectRefusal(.targetBusy, plan)
        try files.removeItem(atPath: link)
        guard case .merged = try await pair.integrate(plan) else { throw NexoError.invalidResponse }
    }

    /// The attributes that say so may be only in one of the sides, and the merge may bring them.
    @Test(arguments: ["smudge", "process"], ["source", "target", "both", "info"])
    func `a file that needs a filter is refused, and no filter runs`(kind: String, side: String) async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit((["source", "both"].contains(side) ? "echo '*.dat filter=evil' > .gitattributes; " : "") + "echo f > a.dat", in: pair.source)
        try await pair.commit((["target", "both"].contains(side) ? "echo '*.dat filter=evil' > .gitattributes; " : "") + "echo m > m.txt", in: pair.project)
        if side == "info" { try await pair.shell("mkdir -p .git/info; echo '*.dat filter=evil' >> .git/info/attributes", in: pair.project) }
        try await traps.set("filter.evil." + kind, try traps.program("filter", then: kind == "process" ? "exit 1" : "cat"))
        try #require(try await traps.careless() == ["filter"])
        try await traps.expectRefusal(.needsPrograms)
    }

    /// As with Git LFS set up for the whole Mac.
    @Test func `a filter of files that do not change is no reason to refuse, and does not run`() async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit("echo '*.dat filter=lfs' > .gitattributes; echo d > a.dat", in: pair.project)
        try await pair.disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("echo f > f.txt", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        let program = try traps.program("filter", then: "cat")
        for (name, value) in [("smudge", program), ("clean", program), ("process", program), ("required", "true")] {
            try await traps.set("filter.lfs." + name, value)
        }
        let outcome = try await pair.integrate()
        #expect(try traps.fired().isEmpty)
        try await pair.shell("git config --remove-section filter.lfs", in: pair.project)
        try await pair.expectMerged(outcome, isFast: false)
    }

    /// The driver runs already while Git merges the objects, without any folder.
    @Test(arguments: ["source", "target", "info", "default"])
    func `a merge that needs a program is refused, and it does not run`(place: String) async throws {
        let traps = try await Traps(), pair = traps.pair, says = "echo 'list merge=evil' > .gitattributes; "
        try await pair.commit("printf '1\\n2\\n3\\n4\\n5\\n' > list", in: pair.project)
        try await pair.disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit((place == "source" ? says : "") + "printf '0\\n2\\n3\\n4\\n5\\n' > list", in: pair.source)
        try await pair.commit((place == "target" ? says : "") + "printf '1\\n2\\n3\\n4\\n6\\n' > list", in: pair.project)
        if place == "info" { try await pair.shell("mkdir -p .git/info; echo 'list merge=evil' >> .git/info/attributes", in: pair.project) }
        try await traps.set("merge.evil.driver", try traps.program("driver"))
        if place == "default" { try await traps.set("merge.default", "evil") }
        // In a common merge only the attributes of the target count.
        let sprung = try await traps.careless()
        try #require(sprung == (place == "source" ? [] : ["driver"]))
        try await traps.expectRefusal(.needsPrograms)
    }

    @Test func `a merge driver of files that do not change does not run, and a branch that only moves needs none`() async throws {
        let traps = try await Traps(), pair = traps.pair
        try await traps.set("merge.evil.driver", try traps.program("driver"))
        try await pair.commit("echo 'other merge=evil' > .gitattributes; echo f > f.txt", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        try await pair.expectMerged(try await pair.integrate(), isFast: false)
        try await pair.disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("echo o > other", in: pair.source)
        try await traps.set("merge.default", "evil")
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
        #expect(try traps.fired().isEmpty)
    }

    @Test func `settings that change with the folder, and a clone without its files, are refused`() async throws {
        let traps = try await Traps(), pair = traps.pair, extra = pair.disk.base + "/extra"
        try await pair.commit("echo f > a.txt", in: pair.source)
        try "[core]\n\tfsmonitor = \(try traps.program("monitor"))\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try await traps.set("includeIf.onbranch:main.path", extra)
        try await traps.expectRefusal(.conditionalSettings)
        try await pair.disk.run(pair.project, "config", "--unset", "includeIf.onbranch:main.path")

        for (name, value) in [
            ("core.repositoryFormatVersion", "1"), ("remote.origin.promisor", "true"),
            ("remote.origin.url", "ext::" + (try traps.program("remote", then: "exit 1"))), ("protocol.ext.allow", "always"),
        ] { try await traps.set(name, value) }
        let blob = try await pair.disk.run(pair.source, "rev-parse", "HEAD:a.txt")
        try FileManager.default.removeItem(atPath: pair.project + "/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        try #require(try await traps.careless().contains("remote"))
        try await traps.expectRefusal(.partialClone)
    }

    /// The settings may change after they were read the first time.
    @Test func `a program that comes while the objects are looked at does not run`() async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit("echo f > a.txt", in: pair.source)
        try "* filter=evil\n".write(toFile: pair.project + "/.git/info-attributes", atomically: true, encoding: .utf8)
        let program = try traps.program("filter", then: "cat")
        let late = try pair.disk.git(at: "rev-list --objects", """
        git -C '\(pair.project)' config filter.evil.smudge '\(program)' >&2
        mkdir -p '\(pair.project)/.git/info'
        cp '\(pair.project)/.git/info-attributes' '\(pair.project)/.git/info/attributes'
        """)
        try await traps.expectRefusal(.needsPrograms, git: late)
        try #require(try await traps.careless() == ["filter"])
    }

    @Test func `settings that send the files to another folder send nothing`() async throws {
        let traps = try await Traps(), pair = traps.pair, away = try pair.disk.folder("away")
        try await pair.commit("echo f > a.txt; echo f > f.txt", in: pair.source)
        try await traps.set("core.worktree", away)
        let outcome = try await pair.integrate()
        #expect(try FileManager.default.contentsOfDirectory(atPath: away).isEmpty)
        try await pair.shell("git config --unset core.worktree", in: pair.project)
        // Git itself has a word on whether this is a worktree at all, and without one nothing changes.
        if case .merged = outcome {
            try await pair.expectMerged(outcome, isFast: true)
        } else {
            #expect(try await pair.disk.run(pair.project, "status", "--porcelain").isEmpty)
            #expect(!isPresent(pair.project + "/f.txt"))
        }
    }

    /// Git follows a link inside its own folder like any other.
    @Test(arguments: ["refs/heads", "refs/heads/main", "logs/refs/heads/main", "logs/HEAD", "logs", "index"])
    func `a link in the repository takes nothing out of it`(path: String) async throws {
        let traps = try await Traps(), pair = traps.pair, outside = pair.disk.base + "/outside", link = pair.project + "/.git/" + path
        try await pair.commit("echo f > a.txt", in: pair.source)
        let plan = try await pair.plan()
        try FileManager.default.moveItem(atPath: link, toPath: outside)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside)
        func kept() throws -> [String: Data] {
            isPresent(outside + "/.") ? try pair.disk.contents(outside) : ["": FileManager.default.contents(atPath: outside) ?? Data()]
        }
        let before = try kept(), files = try pair.disk.files(pair.project)
        guard case .problem = try await pair.integrate(plan) else { throw NexoError.invalidResponse }
        #expect(try kept() == before && pair.disk.files(pair.project) == files)
    }

    /// The folder of a submodule has a repository of its own, with settings that nobody looked at.
    @Test func `a submodule only changes its commit, and nothing in its folder runs or changes`() async throws {
        let traps = try await Traps(), pair = traps.pair, disk = pair.disk
        let (other, _) = try await disk.repository("other"), new = try await disk.run(other, "rev-parse", "HEAD")
        let old = try await disk.run(other, "rev-parse", "HEAD~1")
        try await pair.shell("git clone -q '\(other)' sub; git -C sub checkout -q \(old); git add sub 2>/dev/null; git commit -qm sub", in: pair.project)
        try await disk.run(pair.source, "reset", "--hard", "main")
        try await disk.run(pair.source, "update-index", "--cacheinfo", "160000,\(new),sub")
        try await disk.run(pair.source, "commit", "-m", "newer")
        try await pair.shell("git config core.fsmonitor '\(try traps.program("monitor", then: "exit 1"))'; echo mine > mine.txt", in: pair.project + "/sub")
        await #expect(throws: Never.self) { try await pair.shell("git status >/dev/null", in: pair.project) }
        try #require(try traps.fired() == ["monitor"])
        try traps.clear()

        let files = try disk.files(pair.project)
        guard case .merged(let result) = try await pair.integrate() else { throw NexoError.invalidResponse }
        #expect(try traps.fired().isEmpty)
        #expect(try await pair.commit(of: "main") == result.commit)
        #expect(try await disk.run(pair.project, "rev-parse", ":sub") == new)
        #expect(try disk.files(pair.project).filter { !$0.key.contains("/.git/") } == files.filter { !$0.key.contains("/.git/") })
        #expect(try await disk.run(pair.project + "/sub", "rev-parse", "HEAD") == old)
    }

    // MARK: A history that is not the one of the commits

    /// Writes in the file of the graph that `commit` came from `parent`, and `tip` from `commit`.
    private func forge(_ graph: String, _ tip: String, _ commit: String, from parent: String) throws {
        var bytes = [UInt8](try #require(FileManager.default.contents(atPath: graph)))
        func number(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        func set(_ value: Int, _ at: Int) { for i in 0..<4 { bytes[at + i] = UInt8(value >> (24 - 8 * i) & 0xFF) } }
        var chunks: [String: Int] = [:]
        // Each has a name and a place of eight bytes.
        for i in 0..<Int(bytes[6]) { chunks[String(decoding: bytes[(8 + 12 * i)..<(12 + 12 * i)], as: UTF8.self)] = number(16 + 12 * i) }
        let names = try #require(chunks["OIDL"]), data = try #require(chunks["CDAT"]), count = number(try #require(chunks["OIDF"]) + 255 * 4)
        func place(_ commit: String) throws -> Int {
            try #require((0..<count).first { i in
                bytes[(names + 20 * i)..<(names + 20 * i + 20)].map { String(format: "%02x", $0) }.joined() == commit
            })
        }
        let (tip, commit, parent) = (try place(tip), try place(commit), try place(parent)), level = number(data + 36 * parent + 28) >> 2
        set(parent, data + 36 * commit + 20)
        for (one, level) in [(commit, level + 1), (tip, level + 2)] { set(number(data + 36 * one + 28) & 3 | level << 2, data + 36 * one + 28) }
        try #require(chmod(graph, 0o644) == 0)
        try Data(bytes).write(to: URL(filePath: graph))
    }

    /// With any of them, Git goes from a branch to one that has nothing to do with it, and says that all went well.
    @Test(arguments: ["replace", "grafts", "graph"])
    func `a repository that tells another history is read by its commits`(way: String) async throws {
        let traps = try await Traps(), pair = traps.pair, project = pair.project
        try await pair.disk.run(project, "branch", "livre")
        try await pair.disk.run(pair.source, "switch", "--orphan", "alone")
        try await pair.commit("echo y > y.txt", in: pair.source)
        try await pair.commit("echo z > z.txt", in: pair.source)
        switch way {
        case "replace": try await pair.shell("git replace --graft alone~1 main", in: project)
        case "grafts": try await pair.shell("mkdir -p .git/info; echo $(git rev-parse alone~1 main) > .git/info/grafts", in: project)
        default:
            try await pair.shell("git -c commitGraph.generationVersion=1 commit-graph write --reachable", in: project)
            try forge(
                project + "/.git/objects/info/commit-graph", try await pair.commit(of: "alone"), try await pair.commit(of: "alone~1"),
                from: try await pair.commit(of: "main")
            )
        }
        try await pair.shell("git merge-base --is-ancestor main alone", in: project)
        for target in ["main", "livre"] {
            try await pair.expectRefusal(.unrelatedHistories, try await pair.plan("alone", into: target))
            // The comparison that comes before it does not show another history either.
            let report = await WorktreeComparer(git: pair.disk.git, limits: .init(compare: .seconds(60), summary: .seconds(30))).compare(
                WorktreeCompareRequest(project: project, sourcePath: pair.source, sourceBranch: "alone", targetBranch: target)
            )
            #expect(report == .problem(.unrelatedHistories))
        }
    }

    // MARK: Out of the repository

    /// Also for the objects of a merge, that Git writes before anything else.
    @Test(arguments: ["objects", "objects/pack", "objects/info", "objects/*", "packed-refs", "refs", "logs", "logs/refs"])
    func `a merge writes nothing where a link in the repository leads`(path: String) async throws {
        let traps = try await Traps(), pair = traps.pair, git = pair.project + "/.git/", outside = pair.disk.base + "/outside"
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        try await pair.disk.run(pair.project, "pack-refs", "--all")
        let plan = try await pair.plan()
        let path = path == "objects/*"
            ? "objects/" + (try #require(try FileManager.default.contentsOfDirectory(atPath: git + "objects").first { $0.count == 2 })) : path
        try FileManager.default.moveItem(atPath: git + path, toPath: outside)
        try FileManager.default.createSymbolicLink(atPath: git + path, withDestinationPath: outside)
        func kept() throws -> [String: Data] {
            isPresent(outside + "/.") ? try pair.disk.contents(outside) : ["": FileManager.default.contents(atPath: outside) ?? Data()]
        }
        let before = try kept()
        try await pair.expectRefusal(.failed, plan)
        #expect(try kept() == before)
    }

    /// Git adds to some of them in their place, and what it adds would be in the other one too.
    @Test(arguments: ["HEAD", "ORIG_HEAD", "index", "packed-refs", "logs/HEAD", "logs/ORIG_HEAD", "logs/refs/heads/main"])
    func `a file of the repository that has another name somewhere is not written`(path: String) async throws {
        let traps = try await Traps(), pair = traps.pair, file = pair.project + "/.git/" + path, outside = pair.disk.base + "/outside"
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.shell("git rev-parse main > .git/ORIG_HEAD; git pack-refs --all; [ -e '\(file)' ] || touch '\(file)'", in: pair.project)
        try #require(link(file, outside) == 0)
        let before = FileManager.default.contents(atPath: outside)
        try await pair.expectRefusal(.failed)
        #expect(FileManager.default.contents(atPath: outside) == before)
    }

    @Test func `another name for a branch is not where Git writes the way back`() async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.disk.run(pair.project, "branch", "outra", "main~1")
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.shell("echo 'ref: refs/heads/outra' > .git/ORIG_HEAD; git symbolic-ref ORIG_HEAD", in: pair.project)
        try await pair.expectRefusal(.failed)
    }

    // MARK: Settings that say less than there is

    @Test func `settings and marks that hide a change do not hide it`() async throws {
        for (setting, work) in [
            ("git config core.fileMode false", "chmod +x a.txt"), ("git update-index --assume-unchanged a.txt", "echo mine > a.txt"),
            ("git update-index --skip-worktree a.txt", "echo mine > a.txt"),
        ] {
            let pair = try await Pair()
            try await pair.commit("echo f > f.txt", in: pair.source)
            try await pair.shell(setting + "; " + work, in: pair.source)
            try await pair.expectRefusal(.sourceDirty)
        }
        let pair = try await Pair()
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.shell("git config core.fileMode false; chmod +x a.txt", in: pair.project)
        try await pair.expectRefusal(.targetDirty)
        try await pair.shell("chmod -x a.txt", in: pair.project)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test(arguments: [true, false])
    func `a file with a filter that this Mac does not have is refused`(isFast: Bool) async throws {
        let pair = try await Pair()
        try await pair.commit("echo '*.dat filter=lfs' > .gitattributes; echo version > a.dat", in: pair.source)
        if !isFast { try await pair.commit("echo m > m.txt", in: pair.project) }
        try await pair.expectRefusal(.needsPrograms)
    }

    @Test func `a clone without its files is known by every way of saying it`() async throws {
        let pair = try await Pair(), settings = pair.project + "/.git/config", kept = try #require(pair.text(settings))
        try await pair.commit("echo f > a.txt", in: pair.source)
        for line in ["promisor", "promisor = yes", "promisor = 1", "Promisor = TRUE", "promisor = on"] {
            try (kept + "[remote \"o.r\"]\n\t\(line)\n").write(toFile: settings, atomically: true, encoding: .utf8)
            try await pair.expectRefusal(.partialClone)
        }
        try (kept + "[remote \"o.r\"]\n\tpromisor = yes\n\tpromisor = off\n").write(toFile: settings, atomically: true, encoding: .utf8)
        try await pair.expectRefusal(.partialClone)
        try (kept + "[remote \"o.r\"]\n\tpromisor = off\n").write(toFile: settings, atomically: true, encoding: .utf8)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test func `options of the branch that talk of signatures are a reason to refuse, however they are written`() async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit("echo f > a.txt", in: pair.source)
        for options in [
            "\"--verify-signatures\"", "--no-ff\t--verify-signatures", "--verify-sig", "--ver\"ify-sig\"natures", "'-S'", "-qS", "--gpg-sign=x",
        ] {
            try await traps.set("branch.main.mergeOptions", options)
            try await pair.expectRefusal(.signatureRequired)
        }
        // Of another branch.
        try await traps.set("branch.MAIN.mergeOptions", "--verify-signatures")
        try await traps.set("branch.main.mergeOptions", "--stat -s ours")
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
        #expect(pair.text(pair.project + "/a.txt") == "f\n")
    }

    @Test func `attributes that change with the folder of Git are refused`() async throws {
        let traps = try await Traps(), pair = traps.pair, file = pair.disk.base + "/attributes"
        try await pair.commit("echo f > a.txt", in: pair.source)
        try "*.dat text\n".write(toFile: file, atomically: true, encoding: .utf8)
        for path in ["attributes", "../attributes", ".git/attributes"] {
            try await traps.set("core.attributesFile", path)
            try await pair.expectRefusal(.needsPrograms)
        }
        try await traps.set("core.attributesFile", file)
        try await pair.expectMerged(try await pair.integrate(), isFast: true)
    }

    @Test(arguments: ["text", "union", "binary"])
    func `a program with the name of a way of merging of Git does not run`(name: String) async throws {
        let traps = try await Traps(), pair = traps.pair
        try await pair.commit("echo 'list merge=\(name)' > .gitattributes; printf '1\\n2\\n3\\n4\\n5\\n' > list", in: pair.project)
        try await pair.disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("printf '0\\n2\\n3\\n4\\n5\\n' > list", in: pair.source)
        try await traps.set("merge.\(name).driver", try traps.program("driver"))
        try await pair.commit("printf '1\\n2\\n3\\n4\\n6\\n' > list", in: pair.project)
        try #require(try await traps.careless() == ["driver"])
        try await traps.expectRefusal(.needsPrograms)
    }

    /// Each branch already took the other one, so there are two commits where they went apart.
    /// From one of them nothing changed in the file.
    @Test(arguments: [true, false])
    func `a file that needs a program is found from every commit where the branches went apart`(isOfSource: Bool) async throws {
        let traps = try await Traps(), pair = traps.pair, author = "git -c user.name=Ana -c user.email=ana"
        try await pair.commit("echo 'list merge=evil' > .gitattributes; echo 1 > list; echo 1 > other", in: pair.project)
        try await pair.disk.run(pair.source, "reset", "--hard", "main")
        try await pair.commit("echo 2 > \(isOfSource ? "list" : "other")", in: pair.source)
        try await pair.commit("echo 2 > \(isOfSource ? "other" : "list")", in: pair.project)
        try await pair.shell("git branch theirs feat/a; \(author) merge -q -m m theirs", in: pair.project)
        try await pair.shell("\(author) merge -q -m m main~1", in: pair.source)
        try await pair.commit("echo f > f.txt", in: pair.source)
        try #require(try await pair.disk.run(pair.project, "merge-base", "--all", "main", Pair.branch).split(separator: "\n").count == 2)
        try await pair.expectMerged(try await pair.integrate(), isFast: false)

        try await pair.disk.run(pair.project, "reset", "--hard", "HEAD~1")
        try await traps.set("merge.evil.driver", try traps.program("driver"))
        try await traps.expectRefusal(.needsPrograms)
    }

    /// The project that is open may be in another worktree, with settings of its own.
    @Test func `a target that no worktree has goes by the settings of the repository`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await disk.run(pair.project, "branch", "livre")
        try await pair.commit("echo f > a.txt", in: pair.source)
        try await pair.commit("echo m > m.txt", in: pair.project)
        try await disk.run(pair.project, "branch", "-f", "livre", "main")
        try await disk.run(pair.project, "config", "extensions.worktreeConfig", "true")
        try await disk.run(pair.source, "config", "--worktree", "commit.gpgSign", "true")
        var plan = try await pair.plan(into: "livre")
        plan.project = pair.source
        guard case .merged(let result) = try await pair.integrate(plan) else { throw NexoError.invalidResponse }
        #expect(!result.wasFastForward && result.targetBranch == "livre")
    }

    /// Also when Git keeps those of the main one next to the ones of the repository.
    @Test func `a target that no worktree has does not go by the settings of the main one`() async throws {
        for (isOwn, isFast) in [(true, false), (true, true), (false, false)] {
            let traps = try await Traps(), pair = traps.pair, disk = pair.disk
            try await pair.commit("echo 'list merge=evil' > .gitattributes; printf '1\\n2\\n3\\n4\\n5\\n' > list", in: pair.project)
            try await disk.run(pair.source, "reset", "--hard", "main")
            try await disk.run(pair.project, "branch", "livre")
            try await pair.commit("printf '0\\n2\\n3\\n4\\n5\\n' > list", in: pair.source)
            if !isFast {
                try await disk.run(pair.project, "switch", "-q", "livre")
                try await pair.commit("printf '1\\n2\\n3\\n4\\n6\\n' > list", in: pair.project)
                try await disk.run(pair.project, "switch", "-q", "main")
            }
            try await disk.run(pair.project, "config", "extensions.worktreeConfig", "true")
            let place = isOwn ? "--worktree" : "--local"
            for (name, value) in [("commit.gpgSign", "true"), ("merge.evil.driver", try traps.program("driver")), ("user.name", "Outra")] {
                try await disk.run(pair.project, "config", place, name, value)
            }
            let plan = try await pair.plan(into: "livre")
            guard isOwn else {
                #expect(try await pair.integrate(plan) == .problem(.signatureRequired))
                continue
            }
            guard case .merged(let result) = try await pair.integrate(plan) else { throw NexoError.invalidResponse }
            #expect(result.wasFastForward == isFast)
            #expect(try await pair.commit(of: "livre") == result.commit)
            if !isFast {
                #expect(try await disk.run(pair.project, "log", "-1", "--format=%an %cn", "livre") == "Ana Ana")
                #expect(try await disk.run(pair.project, "show", "livre:list") == "0\n2\n3\n4\n6")
            }
            #expect(try await disk.run(pair.project, "log", "-1", "-g", "--format=%gs", "livre").hasPrefix("merge feat/a: "))
            // The main one still goes by its own.
            try await pair.commit("echo n > n.txt", in: pair.source)
            try await disk.run(pair.project, "-c", "commit.gpgSign=false", "commit", "--allow-empty", "-m", "newer")
            try await pair.expectRefusal(.signatureRequired)
        }
    }

    // MARK: Another repository inside

    @Test func `the folder of a submodule only gives its place when nothing is there`() async throws {
        for (change, isFull, problem) in [
            ("mkdir -p sub; echo f > sub/f", true, IntegrationProblem?.some(.wouldOverwrite)), ("rmdir sub; echo f > sub", true, .wouldOverwrite),
            ("mkdir -p sub; echo f > sub/f", false, nil), ("rmdir sub; echo f > sub", false, nil), ("", true, nil),
        ] {
            let traps = try await Traps(), pair = traps.pair, (other, _) = try await pair.disk.repository("other")
            try await pair.shell("git clone -q '\(other)' sub; git add sub 2>/dev/null; git commit -qm sub", in: pair.project)
            try await pair.disk.run(pair.source, "reset", "--hard", "main")
            try await pair.commit("git rm -q --cached sub; \(change)", in: pair.source)
            if !isFull { try await pair.shell("rm -rf sub; mkdir sub", in: pair.project) }
            let git = change.contains("> sub ") || change.hasSuffix("> sub") ? "sub" : nil
            if let problem {
                try await pair.expectRefusal(problem)
            } else if let git {
                // It is a common file now, and counts as one.
                let late = try pair.disk.git(at: Disk.merging, "git \"$@\"; code=$?; echo mine > '\(pair.project)/\(git)'; exit $code")
                #expect(try await pair.integrate(git: late) == .problem(.targetUnfinished))
                #expect(pair.text(pair.project + "/sub") == "mine\n")
            } else {
                guard case .merged = try await pair.integrate() else { throw NexoError.invalidResponse }
                #expect(isPresent(pair.project + "/sub/" + (isFull ? ".git" : "f")))
            }
        }
    }

    // MARK: How the repository keeps things

    @Test func `a repository that keeps its branches in one table is only integrated without a folder`() async throws {
        func keepsFiles(_ settings: String...) -> Bool {
            IntegrationSettings(Data(settings.map { "local\0\($0)\0" }.joined().utf8), target: "main").keepsBranchesInFiles
        }
        #expect(keepsFiles("core.bare\nfalse") && keepsFiles("extensions.refstorage\nfiles"))
        #expect(!keepsFiles("extensions.refstorage\nreftable") && !keepsFiles("extensions.refstorage"))

        let disk = try Disk(), project = try await disk.project(), source = disk.base + "/source"
        // An older Git does not know them, and refuses such a repository by itself.
        let (code, _) = try await runToEnd(
            disk.git.executable, ["-C", project, "refs", "migrate", "--ref-format=reftable"], environment: ["HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1"]
        )
        guard code == 0 else { return }
        try await disk.run(project, "worktree", "add", "-b", "feat/a", source)
        try await disk.run(source, "commit", "--allow-empty", "-m", "newer")
        let plan = WorktreeIntegrationPlan(
            project: project, sourcePath: source, sourceBranch: "feat/a", targetBranch: "main",
            expectedSourceCommit: try await disk.run(source, "rev-parse", "HEAD"), expectedTargetCommit: try await disk.run(project, "rev-parse", "HEAD")
        )
        let maker = WorktreeMaker(git: disk.git, limits: patient)
        #expect(await WorktreeIntegrator(git: disk.git, maker: maker, limits: patientIntegration).integrate(plan) == .problem(.unsupportedStorage))
        #expect(try await disk.run(project, "rev-parse", "HEAD") == plan.expectedTargetCommit)

        for (branch, hasSettings) in [("livre", false), ("outra", true)] {
            try await disk.run(project, "branch", branch)
            if hasSettings {
                try await disk.run(project, "config", "extensions.worktreeConfig", "true")
                try await disk.run(project, "config", "--worktree", "commit.gpgSign", "true")
            }
            var free = plan
            free.targetBranch = branch
            guard case .merged = await WorktreeIntegrator(git: disk.git, maker: maker, limits: patientIntegration).integrate(free)
            else { throw NexoError.invalidResponse }
            #expect(try await disk.run(project, "rev-parse", branch) == plan.expectedSourceCommit)
        }
    }

    /// The accent and the bar before it are one letter for Swift, and not for Git.
    @Test func `a branch whose name starts with an accent alone is the one that is integrated`() async throws {
        let pair = try await Pair(), other = pair.disk.base + "/other", name = "x/\u{301}a"
        #expect(LocalGit.branchName(ofReference: "refs/heads/\u{301}a")?.utf8.elementsEqual("\u{301}a".utf8) == true)
        try await pair.disk.run(pair.project, "worktree", "add", "-b", name, other)
        try await pair.commit("echo f > a.txt", in: pair.source)
        guard case .merged = try await pair.integrate(try await pair.plan(into: name)) else { throw NexoError.invalidResponse }
        #expect(pair.text(other + "/a.txt") == "f\n")
        #expect(try await pair.disk.run(other, "status", "--porcelain").isEmpty)
    }

    @Test func `looking at the folders of the person ends when it is late or stopped`() throws {
        let disk = try Disk(), folder = try disk.folder("place"), changes = [TreeChange(oldMode: "000000", newMode: "100644", path: Data("a".utf8))]
        func look(_ seconds: Int, _ stop: GitCommand.Stop = .init()) -> IntegrationPlaces {
            IntegrationPlaces(folder: folder, changes, until: .init(awakeFor: .seconds(seconds)), stop)
        }
        let stopped = GitCommand.Stop()
        stopped.ask()
        #expect(try !look(60).areTaken() && look(60).areOpen())
        #expect(throws: GitCommand.Failure.late) { try look(0).areTaken() }
        #expect(throws: GitCommand.Failure.stopped) { try look(60, stopped).areTaken() }
    }
}
