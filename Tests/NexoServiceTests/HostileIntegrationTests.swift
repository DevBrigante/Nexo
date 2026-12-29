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
        try await traps.expectRefusal(.failed, git: late)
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

        let main = try await pair.commit(of: "main"), files = try disk.files(pair.project)
        // Going back works with it too.
        let lock = pair.project + "/.git/refs/heads/main.lock"
        let locked = try disk.git(at: Disk.merging, "touch '\(lock)'; git \"$@\"; code=$?; rm '\(lock)'; exit $code")
        #expect(try await pair.integrate(git: locked) == .problem(.gitBusy))
        #expect(try await pair.commit(of: "main") == main)
        #expect(try await disk.run(pair.project, "rev-parse", ":sub") == old)
        guard case .merged(let result) = try await pair.integrate() else { throw NexoError.invalidResponse }
        #expect(try traps.fired().isEmpty)
        #expect(try await pair.commit(of: "main") == result.commit)
        #expect(try await disk.run(pair.project, "rev-parse", ":sub") == new)
        #expect(try disk.files(pair.project).filter { !$0.key.contains("/.git/") } == files.filter { !$0.key.contains("/.git/") })
        #expect(try await disk.run(pair.project + "/sub", "rev-parse", "HEAD") == old)
    }
}
