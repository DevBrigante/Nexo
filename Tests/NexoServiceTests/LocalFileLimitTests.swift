import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalFileLimitTests {
    @Test func onlyCopiesCompeteForTheTwoSlots() async throws {
        let first = try await LocalSite(), second = try await LocalSite(), third = try await LocalSite()
        for site in [first, second, third] { try site.put("edit") }
        let release = DispatchSemaphore(value: 0)
        let maker = first.maker(writes: LocalWrites(finish: { fd in
            _ = release.wait(timeout: .now() + 60)
            return close(fd)
        }))
        defer { release.signal(); release.signal() }
        let one = try await first.survey(), two = try await second.survey(), three = try await third.survey()
        let a = Task { await first.copy(one, with: maker) }, b = Task { await second.copy(two, with: maker) }
        try #require(await waitUntil { maker.folders.count == 2 })
        #expect(await third.copy(three, with: maker).outcome == .failed(.gitBusy, leavesWorktree: false))
        guard case .created = await maker.create(third.plan) else { throw NexoError.invalidResponse }
        release.signal()
        release.signal()
        guard case .created = await a.value.outcome, case .created = await b.value.outcome else { throw NexoError.invalidResponse }
    }

    @Test func fullListsAndSelectionsAreNeverSilentlyTruncated() async throws {
        let site = try await LocalSite()
        for i in 0..<1_000 { try site.put("item-\(i)", "") }
        let survey = try await site.survey()
        #expect(survey.choices.count == 1_000)
        let ids = survey.choices.map(\.file.id)
        #expect(try survey.select(site.plan, ids: Array(ids.prefix(500))).count == 500)
        #expect(throws: LocalFilesProblem.selectionTooLarge) {
            _ = try survey.select(site.plan, ids: Array(ids.prefix(501)))
        }
        try site.put("item-1000", "")
        #expect(try await site.inspect() == .blocked(.tooManyFiles))
        #expect(await site.maker().countLocalFiles(project: site.project, branch: "main", stop: .init()) == .blocked(.tooManyFiles))
        #expect(!isPresent(site.plan.folder))
    }

    @Test func fileAndAggregateBytes() async throws {
        let site = try await LocalSite()
        try site.put("large", "")
        let file = try FileHandle(forWritingTo: URL(filePath: site.project + "/large"))
        defer { try? file.close() }
        try file.truncate(atOffset: 50 << 20)
        let survey = try await site.survey()
        let choice = try #require(survey.choices.first)
        #expect(choice.file.size == 50 << 20)
        // Exercise the aggregate check without allocating half a gigabyte.
        var copies: [LocalChoice] = []
        for i in 0...10 {
            let item = LocalFile(id: UUID(), path: "item-\(i)", size: i == 10 ? 1 : choice.file.size)
            copies.append(LocalChoice(file: item, parents: choice.parents, reading: choice.reading, base: nil, tracked: false))
        }
        let full = LocalSurvey(
            plan: survey.plan, source: survey.source, destination: survey.destination, ancestor: survey.ancestor,
            index: survey.index, choices: copies, preview: survey.preview
        )
        let ids = copies.map(\.file.id)
        #expect(try full.select(site.plan, ids: Array(ids.prefix(10))).count == 10)
        #expect(throws: LocalFilesProblem.selectionTooLarge) { _ = try full.select(site.plan, ids: ids) }
        try file.truncate(atOffset: (50 << 20) + 1)
        try site.put("small")
        let mixed = try await site.survey()
        #expect(mixed.preview.files.map(\.path) == ["large", "small"])
        let large = try #require(mixed.preview.files.first)
        #expect(!large.isAvailable)
        #expect(throws: LocalFilesProblem.fileTooLarge) { _ = try mixed.select(site.plan, ids: [large.id]) }
        #expect(mixed.choices.map(\.file.path) == ["small"])
        let result = await site.maker().createWithFiles(site.plan, mixed, mixed.choices.map(\.file.id))
        guard case .created(let tree) = result.outcome else { throw NexoError.invalidResponse }
        #expect(isPresent(tree.path + "/small") && !isPresent(tree.path + "/large"))
    }

    @Test func unavailableSourceAndOverlappingDestination() async throws {
        var site = try await LocalSite()
        let plan = site.plan
        site.plan.folder = site.project + "/new"
        #expect(try await site.inspect() == .git(.folderInvalid))
        site.plan = plan
        try await site.disk.run(site.project, "checkout", "--detach")
        #expect(try await site.inspect() == .blocked(.unavailable))
        try await site.disk.run(site.project, "checkout", "main")
        try await site.disk.run(site.project, "sparse-checkout", "set", "none")
        #expect(try await site.inspect() == .blocked(.unsafeIndex))
    }

    @Test func gitlinksAreExcludedButDoNotPreventOtherChanges() async throws {
        let site = try await LocalSite()
        let commit = try await site.disk.run(site.project, "rev-parse", "HEAD")
        try await site.disk.run(site.project, "update-index", "--add", "--cacheinfo", "160000,\(commit),module")
        try await site.disk.run(site.project, "commit", "-m", "gitlink")
        try site.put("selected")
        let git = try site.disk.git(at: "status --porcelain", """
        case " $* " in
            *" --ignore-submodules=all "*) ;;
            *) exit 1 ;;
        esac
        """)
        let maker = site.maker(git)
        let survey = try await site.survey(maker)
        #expect(survey.preview.files.map(\.path) == ["selected"])
        guard case .created(let tree) = await site.copy(survey, with: maker).outcome else { throw NexoError.invalidResponse }
        #expect(isPresent(tree.path + "/selected"))
    }

    @Test(arguments: [false, true])
    func inspectionNeverRunsRepositoryPrograms(accentedFilter: Bool) async throws {
        let site = try await LocalSite(), disk = site.disk, project = site.project
        let folder = try disk.folder("hooks"), marker = disk.base + "/ran"
        let script = "touch '\(marker)'\ncat >/dev/null"
        for hook in ["reference-transaction", "post-checkout", "post-index-change", "post-merge"] {
            _ = try disk.script("hooks/" + hook, script)
        }
        try await disk.run(project, "config", "core.hooksPath", folder)
        try await disk.run(project, "branch", "control")
        try #require(isPresent(marker))
        try FileManager.default.removeItem(atPath: marker)
        let program = try disk.script("program", script)
        for key in ["core.fsmonitor", "diff.external", "diff.unsafe.textconv", "merge.unsafe.driver", "core.pager",
                    "credential.helper", "filter.we=ird.clean", "filter.lfs.process"] {
            try await disk.run(project, "config", key, program)
        }
        if accentedFilter { try await disk.run(project, "config", "filter.ú.smudge", program) }
        try site.put("a.txt")
        if accentedFilter {
            // The environment and the config file may spell the same accent with different bytes on macOS.
            // Only accept a refusal when Git itself shows that the override left a program enabled.
            func programs(_ options: GitCommand.Options) throws -> GitPrograms {
                let answer = try disk.git.run(
                    GitPrograms.question, in: project, until: .init(awakeFor: patient.check), limit: GitPrograms.limit, options
                )
                try #require(answer.code == 0)
                return try #require(GitPrograms(answer.data))
            }
            let configured = try programs(.init())
            if try !programs(.init(settings: configured.off)).isOff {
                #expect(try await site.inspect() == .git(.needsPrograms))
                #expect(!isPresent(marker) && !isPresent(site.plan.folder))
                return
            }
        }
        let survey = try await site.survey()
        guard case .created = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(!isPresent(marker))
        var next = site
        next.plan.start = .new(branch: "second", from: .branch("main"))
        next.plan.folder = disk.base + "/second"
        try site.put(".gitattributes", "a.txt filter=we=ird\n")
        #expect(try await next.inspect() == .git(.needsPrograms))
        #expect(!isPresent(marker))
    }
}
