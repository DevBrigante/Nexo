import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// A repository from anyone, with programs of its own. Each one leaves a trace, and a Git without any care has to fall into
/// it first: without that, a test would pass with a trap that does not work.
private struct Traps {
    let disk: Disk
    let project: String
    let traces: String

    init() async throws {
        disk = try Disk()
        project = try await disk.project("trap")
        traces = try disk.folder("traces")
        _ = try disk.folder("trap/.git/hooks")
    }

    func fired() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: traces)) }

    func clear() throws {
        for name in try fired() { try FileManager.default.removeItem(atPath: traces + "/" + name) }
    }

    func program(_ name: String, at path: String? = nil, then rest: String = "") throws -> String {
        try disk.script(path ?? "program-\(name)", "touch '\(traces)/\(name)'\n\(rest)")
    }

    func write(_ text: String, _ path: String) throws {
        try text.write(toFile: project + "/" + path, atomically: true, encoding: .utf8)
    }

    /// Some of the programs are not good filters, and Git complains.
    func careless(_ arguments: String..., environment: [String: String] = [:]) async {
        _ = try? await runToEnd(
            disk.git.executable, ["-C", project, "-c", "user.name=Test", "-c", "user.email=test"] + arguments,
            environment: [
                "HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin", "TMPDIR": disk.base,
            ].merging(environment) { $1 }
        )
    }

    /// One file for each filter, in a commit.
    func filtered(_ attributes: String, _ names: [String]) async throws {
        try write(attributes, ".gitattributes")
        for name in names { try write(name + "\n", name) }
        try await disk.run(project, "add", "-A")
        try await disk.run(project, "commit", "-m", "filtered")
    }

    func make(at folder: String = "/new") async -> WorktreeOutcome {
        await disk.make(project, .new(branch: "nova", from: .branch("main")), at: disk.base + folder)
    }
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct HostileRepositoryTests {
    @Test func `the hooks and the monitor of a repository do not run while a worktree is made in it`() async throws {
        let traps = try await Traps(), disk = traps.disk, hooks = try disk.folder("hooks")
        for name in ["post-checkout", "reference-transaction", "post-index-change"] {
            _ = try traps.program(name, at: "trap/.git/hooks/" + name)
        }
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        #expect(try traps.fired() == ["post-checkout", "reference-transaction", "post-index-change"])
        _ = try traps.program("hooks-path", at: "hooks/post-checkout")
        await traps.careless("config", "core.hooksPath", hooks)
        await traps.careless("worktree", "add", "-b", "two", disk.base + "/two")
        await traps.careless("config", "core.fsmonitor", try traps.program("monitor", then: "exit 1"))
        await traps.careless("status")
        await traps.careless("config", "hook.evil.command", try traps.program("setting"))
        for event in ["post-checkout", "reference-transaction", "post-index-change"] {
            await traps.careless("config", "--add", "hook.evil.event", event)
        }
        await traps.careless("worktree", "add", "-b", "three", disk.base + "/three")
        // Only a newer Git has hooks that are settings.
        let sprung = try traps.fired().subtracting(["setting"])
        try #require(sprung == ["post-checkout", "reference-transaction", "post-index-change", "hooks-path", "monitor"])

        for keepsHooksPath in [true, false] {
            if !keepsHooksPath { await traps.careless("config", "--unset", "core.hooksPath") }
            try traps.clear()
            let settings = FileManager.default.contents(atPath: traps.project + "/.git/config")
            let place = keepsHooksPath ? "/first" : "/second", start = WorktreePlan.Start.new(branch: "nova" + place, from: .branch("main"))
            guard case .created(let made) = await disk.make(traps.project, start, at: disk.base + place) else {
                throw NexoError.invalidResponse
            }
            #expect(try traps.fired().isEmpty)
            #expect(try disk.files(made.path) == disk.files(traps.project))
            #expect(FileManager.default.contents(atPath: traps.project + "/.git/config") == settings)
        }
    }

    /// The four ways a filter is found: by its commands, by the one that stays running, in a file the settings include, and
    /// with a name that looks like something else.
    @Test(arguments: ["plain", "long", "included", "we=ird"])
    func `a repository whose files need a program is refused, and nothing runs or changes`(name: String) async throws {
        let traps = try await Traps(), disk = traps.disk
        try await traps.filtered("*.dat filter=\(name)\n", ["a.dat"])
        let program = try traps.program("filter", then: name == "long" ? "exit 1" : "cat")
        switch name {
        case "long": try await disk.run(traps.project, "config", "filter.long.process", program)
        case "included":
            try "[filter \"included\"]\n\tsmudge = \(program)\n".write(toFile: disk.base + "/extra", atomically: true, encoding: .utf8)
            try await disk.run(traps.project, "config", "include.path", disk.base + "/extra")
        default: try await disk.run(traps.project, "config", "filter.\(name).smudge", program)
        }
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        try #require(try traps.fired() == ["filter"])
        try traps.clear()

        let before = try disk.contents(traps.project)
        #expect(await traps.make() == .failed(.needsPrograms, leavesWorktree: false))
        #expect(try traps.fired().isEmpty)
        #expect(!isPresent(disk.base + "/new"))
        #expect(try disk.contents(traps.project) == before)
    }

    /// As with Git LFS set up for the whole Mac: what matters is whether the files of this commit use it.
    @Test func `a filter that changes no file of the commit is no reason to refuse, and does not run`() async throws {
        let traps = try await Traps(), disk = traps.disk
        try await traps.filtered("*.psd filter=lfs\n*.nb filter=notebook\n*.off filter=lfs\nb.off -filter\n", ["a.nb", "b.off"])
        let program = try traps.program("filter", then: "cat")
        for (name, value) in [
            ("filter.lfs.smudge", program), ("filter.lfs.process", program), ("filter.lfs.required", "true"),
            ("filter.notebook.clean", program), ("filter.notebook.smudge", "cat"),
        ] { try await disk.run(traps.project, "config", name, value) }
        try traps.write("changed\n", "a.nb")
        await traps.careless("add", "a.nb")
        try #require(try traps.fired() == ["filter"])
        await traps.careless("reset", "--hard")
        try traps.clear()
        guard case .created(let made) = await traps.make() else { throw NexoError.invalidResponse }
        #expect(try traps.fired().isEmpty)
        #expect(try disk.files(made.path) == disk.files(traps.project))

        // Another branch of the same repository has one.
        try traps.write("image\n", "a.psd")
        let plain = ["-c", "filter.lfs.process=", "-c", "filter.lfs.required=false"]
        await traps.careless(plain[0], plain[1], plain[2], plain[3], "add", "a.psd")
        await traps.careless(plain[0], plain[1], plain[2], plain[3], "commit", "-m", "image")
        try traps.clear()
        let start = WorktreePlan.Start.new(branch: "outra", from: .branch("main"))
        #expect(await disk.make(traps.project, start, at: disk.base + "/other") == .failed(.needsPrograms, leavesWorktree: false))
        guard case .created = await disk.make(traps.project, .new(branch: "outra", from: .commit(made.commit)), at: disk.base + "/other")
        else { throw NexoError.invalidResponse }
        #expect(try traps.fired().isEmpty)
    }

    /// The refusal comes first, and this is what is left if it fails. Two of the names are the same for Swift, and not for Git.
    @Test func `every filter that is turned off stays off, whatever its name`() async throws {
        let traps = try await Traps(), disk = traps.disk, names = ["plain", "long", "we=ird", "a.b", "\u{E9}", "e\u{301}"]
        let attributes = names.enumerated().map { "\($0).dat filter=\($1)\n" }.joined()
        try await traps.filtered(attributes, names.indices.map { "\($0).dat" })
        // By hand: on its way to Git, a name may be written in the other of the two ways.
        var settings = ""
        for (i, name) in names.enumerated() {
            let program = try traps.program("filter-\(i)", then: name == "long" ? "exit 1" : "cat")
            settings += "[filter \"\(name)\"]\n\t\(name == "long" ? "process" : "smudge") = \(program)\n\trequired = true\n"
        }
        let file = traps.project + "/.git/config"
        try (try String(contentsOfFile: file, encoding: .utf8) + settings).write(toFile: file, atomically: true, encoding: .utf8)
        for i in names.indices {
            try FileManager.default.removeItem(atPath: traps.project + "/\(i).dat")
            await traps.careless("checkout", "--", "\(i).dat")
        }
        try #require(try traps.fired().count == names.count)
        try traps.clear()

        func programs(_ options: GitCommand.Options = .init()) throws -> GitPrograms {
            let answer = try disk.git.run(
                GitPrograms.question, in: traps.project, until: .init(awakeFor: .seconds(60)), limit: GitPrograms.limit, options
            )
            return try #require(GitPrograms(answer.data))
        }
        let found = try programs(), off = GitCommand.Options(settings: found.off, isWriting: true)
        #expect(!found.isOff && !found.isConditional && found.off.count == names.count * 4)
        #expect(try programs(off).isOff)
        // The one of the program that failed is already gone.
        for i in names.indices { try? FileManager.default.removeItem(atPath: traps.project + "/\(i).dat") }
        let answer = try disk.git.run(
            ["reset", "--hard", "--quiet"], in: traps.project, until: .init(awakeFor: .seconds(60)), limit: 1024, off
        )
        #expect(answer.code == 0)
        #expect(try traps.fired().isEmpty)
        for i in names.indices { #expect(isPresent(traps.project + "/\(i).dat")) }
    }

    /// Looking at the settings from the project would not show this one.
    @Test func `a repository whose settings change with the folder is refused`() async throws {
        let traps = try await Traps(), disk = traps.disk
        try await traps.filtered("*.dat filter=hidden\n", ["a.dat"])
        let program = try traps.program("filter", then: "cat"), extra = disk.base + "/extra"
        try "[filter \"hidden\"]\n\tsmudge = \(program)\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try await disk.run(traps.project, "config", "includeIf.gitdir:**/worktrees/**.path", extra)
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        try #require(try traps.fired() == ["filter"])
        try traps.clear()
        let before = try disk.contents(traps.project)
        #expect(await traps.make() == .failed(.conditionalSettings, leavesWorktree: false))
        #expect(try disk.contents(traps.project) == before)

        // In the settings of the person it is theirs, and no reason to refuse. But it was not there for the look before.
        try await disk.run(traps.project, "config", "--unset", "includeIf.gitdir:**/worktrees/**.path")
        try "[includeIf \"gitdir:**/worktrees/**\"]\n\tpath = \(extra)\n"
            .write(toFile: disk.base + "/.gitconfig", atomically: true, encoding: .utf8)
        #expect(await traps.make() == .failed(.other, leavesWorktree: true))
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.base + "/new") == [".git"])
        #expect(try traps.fired().isEmpty)
    }

    @Test func `settings that send the files to another folder send nothing`() async throws {
        let traps = try await Traps(), disk = traps.disk, away = try disk.folder("away")
        try await disk.run(traps.project, "config", "core.worktree", away)
        await traps.careless("reset", "--hard")
        try #require(try !disk.files(away).isEmpty)
        for name in try FileManager.default.contentsOfDirectory(atPath: away) {
            try FileManager.default.removeItem(atPath: away + "/" + name)
        }
        guard case .created(let made) = await traps.make() else { throw NexoError.invalidResponse }
        #expect(try disk.files(away).isEmpty)
        #expect(try disk.files(made.path).count == 7)

        // The new worktree may also get one of its own, right before its files come.
        let late = try disk.git(at: "reset --hard", """
        git -C '\(traps.project)' config extensions.worktreeConfig true
        git config --file '\(traps.project)/.git/worktrees/late/config.worktree' core.worktree '\(away)'
        """)
        let start = WorktreePlan.Start.new(branch: "tarde", from: .branch("main"))
        guard case .created(let last) = await disk.make(traps.project, start, at: disk.base + "/late", git: late) else {
            throw NexoError.invalidResponse
        }
        #expect(try disk.files(away).isEmpty)
        #expect(try disk.files(last.path).count == 7)
    }

    /// A clone without all the files gets them when they are needed, from where its settings say.
    @Test func `a repository that would fetch its files starts nothing, and is refused`() async throws {
        let traps = try await Traps(), disk = traps.disk
        let blob = try await disk.run(traps.project, "rev-parse", "HEAD:a.txt")
        try FileManager.default.removeItem(atPath: traps.project + "/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        for (name, value) in [
            ("core.repositoryFormatVersion", "1"), ("extensions.partialClone", "origin"), ("remote.origin.promisor", "true"),
            ("remote.origin.url", "ext::" + (try traps.program("remote", then: "exit 1"))), ("protocol.ext.allow", "always"),
        ] { try await disk.run(traps.project, "config", name, value) }
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        try #require(try traps.fired() == ["remote"])
        try traps.clear()
        #expect(await traps.make() == .failed(.filesMissing, leavesWorktree: false))
        #expect(try traps.fired().isEmpty)
        #expect(!isPresent(disk.base + "/new"))
    }

    @Test func `settings that cannot be read are not taken as none`() {
        func line(_ scope: String, _ key: String, _ value: String? = nil) -> Data {
            Data((scope + "\0" + key + (value.map { "\n" + $0 } ?? "") + "\0").utf8)
        }
        #expect(GitPrograms(Data())?.isOff == true)
        #expect(GitPrograms(Data("local\0core.bare\nfalse".utf8)) == nil)
        #expect(GitPrograms(Data("local\0".utf8)) == nil)
        #expect(GitPrograms(line("local", "nothing", "x")) == nil)
        #expect(GitPrograms(Data("local\0filter.".utf8) + Data([0xFF]) + Data(".smudge\nx\0".utf8)) == nil)
        // The last one counts, and so does one without a value.
        let hook = line("local", "hook.a.command", "x")
        #expect(GitPrograms(hook)?.isOff == false)
        #expect(GitPrograms(hook + line("command", "hook.a.enabled", "false"))?.isOff == true)
        #expect(GitPrograms(hook + line("command", "hook.a.enabled", "false") + line("command", "hook.a.enabled"))?.isOff == false)
        #expect(GitPrograms(line("local", "hook.jobs", "2"))?.off.isEmpty == true)
        for (scope, isConditional) in [("system", false), ("global", false), ("local", true), ("worktree", true)] {
            #expect(GitPrograms(line(scope, "includeif.onbranch:a.b.path", "/x"))?.isConditional == isConditional)
        }
        func changed(_ variable: String, _ value: String, _ name: String = "lfs") -> [String]? {
            GitPrograms(line("global", "filter.\(name).\(variable)", value))?.changedFiles
        }
        #expect(changed("clean", "x") == [] && changed("smudge", "cat") == [] && changed("required", "true") == [])
        #expect(changed("smudge", "x") == [":(attr:filter=lfs)"] && changed("process", "x") == [":(attr:filter=lfs)"])
        #expect(changed("smudge", "x", "a b") == [".", ":(exclude,attr:!filter)", ":(exclude,attr:-filter)"])
    }
}
