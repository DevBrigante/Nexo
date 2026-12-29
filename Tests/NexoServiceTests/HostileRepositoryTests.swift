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

    init(_ site: RemovalSite) throws {
        (disk, project) = (site.disk, site.project)
        traces = try disk.folder("traces")
        _ = try disk.folder("app/.git/hooks")
        _ = try disk.folder("app/.git/info")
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

    /// Only a newer Git has hooks that are settings.
    func hasSettingHooks() async throws -> Bool {
        let answer = try await runToEnd(disk.git.executable, [
            "-C", project, "-c", "core.hooksPath=/dev/null", "-c", "hook.probe.command=true", "-c", "hook.probe.event=post-checkout",
            "hook", "run", "post-checkout",
        ], environment: ["HOME": disk.base, "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"])
        return answer.code == 0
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
        var sprung: Set = ["post-checkout", "reference-transaction", "post-index-change", "hooks-path", "monitor"]
        if try await traps.hasSettingHooks() { sprung.insert("setting") }
        try #require(try traps.fired() == sprung)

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

    /// It has settings of its own, that nobody looks at.
    @Test(arguments: [false, true], [false, true])
    func `no program of a submodule runs while a worktree with it is looked at`(hasGitFile: Bool, isInstalled: Bool) async throws {
        let site = try await RemovalSite(), traps = try Traps(site), disk = site.disk, found = try #require(await site.look().found)
        let module = try await disk.repository("trees/exportar/module").folder, files = FileManager.default
        try "*.txt filter=evil\n".write(toFile: module + "/.gitattributes", atomically: true, encoding: .utf8)
        try "x\n".write(toFile: module + "/x.txt", atomically: true, encoding: .utf8)
        try await disk.run(module, "add", "-A")
        try await disk.run(module, "commit", "-m", "x")
        let commit = try await disk.run(module, "rev-parse", "HEAD")
        if hasGitFile {
            let own = isInstalled ? site.project + "/.git/worktrees/exportar/modules/module" : disk.base + "/module.git"
            try files.createDirectory(atPath: (own as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try files.moveItem(atPath: module + "/.git", toPath: own)
            try "gitdir: \(own)\n".write(toFile: module + "/.git", atomically: true, encoding: .utf8)
        }
        try await disk.run(site.place, "update-index", "--add", "--cacheinfo", "160000,\(commit),module")
        try await disk.run(site.place, "commit", "-m", "module")
        for (name, rest) in [("clean", "cat"), ("process", "exit 1")] {
            try await disk.run(module, "config", "filter.evil." + name, traps.program(name, then: rest))
        }
        try await disk.run(module, "config", "core.fsmonitor", traps.program("monitor", then: "exit 1"))
        var date = 1_000_000.0
        /// Git has to read the file again, and it may already know the last date.
        func touch() throws {
            date += 1000
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: module + "/x.txt")
        }
        try touch()
        await traps.careless("-C", site.place, "status", "--ignore-submodules=none")
        try await disk.run(module, "config", "--unset", "filter.evil.process")
        try touch()
        await traps.careless("-C", site.place, "status", "--ignore-submodules=none")
        try #require(try traps.fired() == ["clean", "process", "monitor"])

        for hasProcess in [false, true] {
            if hasProcess { try await disk.run(module, "config", "filter.evil.process", disk.base + "/program-process") }
            try touch()
            try traps.clear()
            #expect(await site.look().problem == .hasSubmodule)
            #expect(await site.maker().remove(found, site.place, site.claim) { _ in nil }.look?.problem == .hasSubmodule)
            #expect(try traps.fired().isEmpty)
            // Without all this care, the one of the app would run them too.
            await traps.careless(
                "-c", "core.fsmonitor=false", "-C", site.place, "status", "--ignore-submodules=none",
                environment: ["GIT_OPTIONAL_LOCKS": "0"]
            )
            try #require(try traps.fired().isSuperset(of: [hasProcess ? "process" : "clean"]))
            try traps.clear()
            try site.leaveHalfway()
            #expect(await site.maker().recover().isEmpty && isPresent(site.place + "/module/x.txt"))
            #expect(try traps.fired().isEmpty)
        }
    }

    /// Git reads them again when it takes the record away.
    @Test func `what only the settings of the worktree have is turned off to the end`() async throws {
        let site = try await RemovalSite(), traps = try Traps(site)
        try await site.disk.run(site.project, "config", "extensions.worktreeConfig", "true")
        try await site.disk.run(site.place, "config", "--worktree", "hook.evil.command", traps.program("setting"))
        try await site.disk.run(site.place, "config", "--worktree", "hook.evil.event", "reference-transaction")
        let found = try #require(await site.look().found)
        #expect(found.off.contains { $0.name == "hook.evil.enabled" && $0.value == "false" })
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        #expect(try traps.fired().isEmpty)
    }

    /// Looking at it, taking it away, bringing it back and what the next service does.
    @Test func `no program of a repository runs while a worktree of it leaves`() async throws {
        let site = try await RemovalSite(), traps = try Traps(site), disk = site.disk
        let events = ["post-checkout", "reference-transaction", "post-index-change"]
        for name in events { _ = try traps.program(name, at: "app/.git/hooks/" + name) }
        await traps.careless("config", "core.fsmonitor", try traps.program("monitor", then: "exit 1"))
        await traps.careless("config", "hook.evil.command", try traps.program("setting"))
        for event in events { await traps.careless("config", "--add", "hook.evil.event", event) }
        let filter = try traps.program("filter", then: "cat")
        for name in ["clean", "smudge", "process"] { await traps.careless("config", "filter.evil." + name, filter) }
        try traps.write("a.txt filter=evil\n", ".git/info/attributes")
        /// Git has to read the file again, and to write what it found.
        func touch() throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: site.place + "/a.txt")
        }
        try touch()
        await traps.careless("-C", site.place, "status")
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        var sprung = Set(events + ["monitor", "filter"])
        if try await traps.hasSettingHooks() { sprung.insert("setting") }
        try #require(try traps.fired() == sprung)

        try traps.clear()
        try touch()
        #expect(await site.look().problem == .git(.needsPrograms))
        // Of a file that this worktree does not have.
        try traps.write("*.psd filter=evil\n", ".git/info/attributes")
        #expect(try await site.remove(site.maker(site.moves(refusesTrash: true))).outcome == .refused)
        #expect(try site.whole() == [.home])
        try touch()
        #expect(try await site.remove(site.maker()).outcome == .removed(branch: "feat/exportar"))
        #expect(await site.maker().recover().isEmpty)
        #expect(try site.whole() == [.trash])
        #expect(try traps.fired().isEmpty)
        try await site.expectBranch()
    }

    /// Each worktree may have settings of its own, and the ones of another are not in the list of what is turned off.
    @Test func `the hooks that only the main worktree has do not run for a project in another`() async throws {
        let traps = try await Traps(), disk = traps.disk, linked = disk.base + "/linked"
        let program = try traps.program("setting")
        try await disk.run(traps.project, "worktree", "add", "-b", "linked", linked)
        try await disk.run(traps.project, "config", "extensions.worktreeConfig", "true")
        try await disk.run(traps.project, "config", "--worktree", "hook.evil.command", program)
        for event in ["post-checkout", "reference-transaction", "post-index-change"] {
            try await disk.run(traps.project, "config", "--worktree", "--add", "hook.evil.event", event)
        }
        // With it, the files of the commit are looked at.
        try await disk.run(traps.project, "config", "filter.lfs.smudge", try traps.program("filter", then: "cat"))
        try traps.clear()
        await traps.careless("read-tree", "HEAD")
        try #require(try traps.fired() == (try await traps.hasSettingHooks() ? ["setting"] : []))
        try traps.clear()
        for (project, branch) in [(linked, "a"), (traps.project, "b")] {
            let start = WorktreePlan.Start.new(branch: branch, from: .branch("main"))
            guard case .created = await disk.make(project, start, at: disk.base + "/" + branch) else { throw NexoError.invalidResponse }
            #expect(try traps.fired().isEmpty, "\(branch)")
        }
    }

    /// Git follows a link inside its own folder like any other.
    @Test(arguments: [
        ("worktrees", true), ("refs/heads/feat", true), ("logs/refs/heads/feat", true), ("logs/refs", true),
        ("logs/refs/heads/feat/nova", false),
    ], ["feat/nova", "feat/\u{301}nova"])
    func `a link in the repository takes nothing out of it`(link place: (path: String, isFolder: Bool), branch: String) async throws {
        let (path, isFolder) = (place.path.replacing("feat/nova", with: branch), place.isFolder)
        let traps = try await Traps(), disk = traps.disk, outside = try disk.folder("outside"), files = FileManager.default
        let link = traps.project + "/.git/" + path, target = isFolder ? outside : outside + "/file"
        if !isFolder { try Data().write(to: URL(filePath: target)) }
        let above = "/" + GitCommand.parts(link).dropLast().joined(separator: "/")
        try files.createDirectory(atPath: above, withIntermediateDirectories: true)
        // `logs/refs` is there, with what Git keeps of `main`.
        try? files.removeItem(atPath: link)
        try files.createSymbolicLink(atPath: link, withDestinationPath: target)
        let before = try disk.files(outside), start = WorktreePlan.Start.new(branch: branch, from: .branch("main"))
        #expect(await disk.make(traps.project, start, at: disk.base + "/new") == .failed(.other, leavesWorktree: false))
        #expect(try disk.files(outside) == before && !isPresent(disk.base + "/new"))
        #expect(try await disk.branches(traps.project) == ["main"])
        // It comes while the files are looked at.
        try files.removeItem(atPath: link)
        let late = try disk.git(at: "rev-list", "rm -rf '\(link)'; ln -s '\(target)' '\(link)'")
        #expect(await disk.make(traps.project, start, at: disk.base + "/new", git: late) == .failed(.other, leavesWorktree: false))
        #expect(try disk.files(outside) == before)

        // Git finds no way back from a record that is out of it, and takes away what it wrote there.
        guard path != "worktrees" else { return }
        await traps.careless("worktree", "add", "-b", branch, disk.base + "/careless")
        try #require(try disk.files(outside) != before)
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

    /// The refusal comes first, and this is what is left if it fails.
    @Test func `every filter that is turned off stays off, whatever its name`() async throws {
        let traps = try await Traps(), disk = traps.disk, names = ["plain", "long", "we=ird", "a.b"]
        let attributes = names.enumerated().map { "\($0).dat filter=\($1)\n" }.joined()
        try await traps.filtered(attributes, names.indices.map { "\($0).dat" })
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
        let found = try programs(), index = disk.base + "/index", place = try disk.folder("place")
        let off = GitCommand.Options(settings: found.off, index: index, isWriting: true)
        #expect(!found.isOff && !found.isConditional && found.off.count == names.count * 4)
        #expect(try programs(off).isOff)
        let answer = try disk.git.run(
            ["--git-dir", traps.project + "/.git", "--work-tree", place, "read-tree", "-m", "-u", "HEAD"], in: place,
            until: .init(awakeFor: .seconds(60)), limit: 1024, off
        )
        #expect(answer.code == 0)
        #expect(try traps.fired().isEmpty)
        for i in names.indices { #expect(isPresent(place + "/\(i).dat")) }
    }

    /// The two ways of writing the same letter. By hand, so that the bytes are these.
    private static let accents = ["\u{E9}", "e\u{301}"]

    private func addPrograms(_ traps: Traps, named name: String) throws {
        let file = traps.project + "/.git/config"
        let settings = """
        [hook "\(name)"]
        \tcommand = \(try traps.program("hook"))
        \tevent = reference-transaction
        \tevent = post-checkout
        \tevent = post-index-change
        [filter "\(name)"]
        \tsmudge = \(try traps.program("filter", then: "cat"))

        """
        try (try String(contentsOfFile: file, encoding: .utf8) + settings).write(toFile: file, atomically: true, encoding: .utf8)
    }

    /// On its way to Git, a name may be written in the other of the two ways, and then nothing is turned off.
    @Test(arguments: accents)
    func `a program whose name has an accent is turned off, or nothing is made`(name: String) async throws {
        let traps = try await Traps(), disk = traps.disk
        try addPrograms(traps, named: name)
        await traps.careless("worktree", "add", "-b", "one", disk.base + "/one")
        try #require(try traps.fired() == (try await traps.hasSettingHooks() ? ["hook"] : []))
        try traps.clear()
        let before = try disk.contents(traps.project), outcome = await traps.make()
        #expect(try traps.fired().isEmpty)
        if case .created(let made) = outcome {
            #expect(try disk.files(made.path) == disk.files(traps.project))
        } else {
            #expect(outcome == .failed(.needsPrograms, leavesWorktree: false))
            #expect(try disk.contents(traps.project) == before && !isPresent(disk.base + "/new"))
        }
    }

    /// What any reason for a setting not to get there would do, and a program that comes while the files are looked at.
    @Test(arguments: [true, false])
    func `a program that stays on is found before anything is made`(isLate: Bool) async throws {
        let traps = try await Traps(), disk = traps.disk, file = traps.project + "/.git/config"
        let plain = try String(contentsOfFile: file, encoding: .utf8)
        try addPrograms(traps, named: "\u{E9}")
        let git: GitCommand
        if isLate {
            let settings = disk.base + "/settings"
            try FileManager.default.moveItem(atPath: file, toPath: settings)
            try plain.write(toFile: file, atomically: true, encoding: .utf8)
            git = try disk.git(at: "rev-list", "/bin/cp '\(settings)' '\(file)'")
        } else {
            git = try disk.git(at: "", """
            i=0
            while [ $i -lt "${GIT_CONFIG_COUNT:-0}" ]; do
                eval "key=\\$GIT_CONFIG_KEY_$i"
                key=$(printf %s "$key" | /usr/bin/sed 's/\u{E9}/e\u{301}/')
                export "GIT_CONFIG_KEY_$i=$key"
                i=$((i + 1))
            done
            """)
        }
        let start = WorktreePlan.Start.new(branch: "nova", from: .branch("main")), before = try disk.contents(traps.project)
        #expect(await disk.make(traps.project, start, at: disk.base + "/new", git: git) == .failed(.needsPrograms, leavesWorktree: false))
        #expect(try traps.fired().isEmpty)
        #expect(!isPresent(disk.base + "/new"))
        #expect(try await disk.branches(traps.project) == ["main"])
        if !isLate { #expect(try disk.contents(traps.project) == before) }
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
        let late = try disk.git(at: Disk.filling, """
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
        for (value, isPartial) in [(nil, true), ("yes", true), ("1", true), ("TRUE", true), ("off", false), ("", false)] as [(String?, Bool)] {
            #expect(GitPrograms(line("local", "remote.o.promisor", value))?.isPartialClone == isPartial)
        }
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

    @Test func `comparing a hostile repository runs no diff driver, textconv, filter, hook or pager and neutralizes hostile text`() async throws {
        let traps = try await Traps(), disk = traps.disk
        let worktree = disk.base + "/wt-hostile"
        try await disk.run(traps.project, "worktree", "add", "-b", "feat/ação-ç", worktree)

        // Commit hostile files: leading dash, spaces/quotes/shell metachars, ANSI escape and BiDi override, plus tab indentation.
        try "*.txt diff=trap filter=trap\n".write(toFile: worktree + "/.gitattributes", atomically: true, encoding: .utf8)
        let hostileName = "a b \"c\" ; $(touch pwn).txt"
        try "\tlet safe = \"\u{1B}[31mred\u{202E}evil\"\n".write(toFile: worktree + "/-flag.txt", atomically: true, encoding: .utf8)
        try "hello\n".write(toFile: worktree + "/" + hostileName, atomically: true, encoding: .utf8)
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "hostile files")

        // Install traps across every diff/status/hook vector.
        try await disk.run(traps.project, "config", "diff.external", try traps.program("ext-diff"))
        try await disk.run(traps.project, "config", "diff.trap.command", try traps.program("diff-cmd"))
        try await disk.run(traps.project, "config", "diff.trap.textconv", try traps.program("textconv", then: "cat"))
        try await disk.run(traps.project, "config", "filter.trap.clean", try traps.program("clean", then: "cat"))
        try await disk.run(traps.project, "config", "filter.trap.smudge", try traps.program("smudge", then: "cat"))
        try await disk.run(traps.project, "config", "core.fsmonitor", try traps.program("monitor", then: "exit 1"))
        try await disk.run(traps.project, "config", "core.pager", try traps.program("pager", then: "cat"))
        try await disk.run(traps.project, "config", "core.editor", try traps.program("editor"))
        _ = try traps.program("post-index-change", at: "trap/.git/hooks/post-index-change")

        // Prove a careless git diff triggers the external diff trap first.
        await traps.careless("diff", "main...feat/ação-ç")
        try #require(try traps.fired().contains("ext-diff"))
        try traps.clear()

        let request = WorktreeCompareRequest(
            project: traps.project, sourcePath: worktree, sourceBranch: "feat/ação-ç", targetBranch: "main"
        )
        let comparer = WorktreeComparer(git: disk.git, limits: WorktreeComparison.Limits(compare: .seconds(60), summary: .seconds(30)))
        let report = await comparer.compare(request)
        let sum = await comparer.summary(request)

        // Zero traps fired during both full comparison and lightweight summary.
        #expect(try traps.fired().isEmpty)
        #expect(sum == .summary(WorktreeDiffSummary(files: 3, addedLines: 3, removedLines: 0)))

        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        #expect(diff.files.map({ $0.path }).contains("-flag.txt"))
        #expect(diff.files.map({ $0.path }).contains(hostileName))
        let flagFile = try #require(diff.files.first(where: { $0.path == "-flag.txt" }))
        let addedLine = try #require(flagFile.hunks.first?.lines.first(where: { $0.kind == .added }))
        // Tab expanded to 4 spaces; ESC and BiDi override U+202E stripped.
        #expect(addedLine.text == "+    let safe = \"[31mredevil\"")
        #expect(!addedLine.text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }))

        // Conditional settings (`includeIf` in local scope) and partial clones are refused without running anything.
        try await disk.run(traps.project, "config", "includeIf.onbranch:feat/.path", disk.base + "/extra")
        #expect(await comparer.compare(request) == .problem(.conditionalSettings))
        #expect(await comparer.summary(request) == .unavailable)
        try await disk.run(traps.project, "config", "--unset", "includeIf.onbranch:feat/.path")

        try await disk.run(traps.project, "config", "extensions.partialClone", "origin")
        #expect(await comparer.compare(request) == .problem(.partialClone))
        #expect(await comparer.summary(request) == .unavailable)
        #expect(try traps.fired().isEmpty)
    }
}
