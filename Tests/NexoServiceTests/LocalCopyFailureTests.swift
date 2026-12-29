import Foundation
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalCopyFailureTests {
    @Test func unsupportedVolumeIsRefusedBeforeAddingTheWorktree() async throws {
        var site = try await LocalSite()
        let base = site.disk.base, checked = Flag()
        site.plan.folder = base + "/missing/new"
        try site.put("a.txt")
        let writes = LocalWrites(supportsRenames: { folder in
            if folder == base { checked.set() }
            return false
        })
        let maker = site.maker(writes: writes)
        let result = await site.copy(try await site.survey(), with: maker)
        #expect(checked.isSet && result.phase == .checking)
        #expect(result.outcome == .failed(.folderInvalid, leavesWorktree: false))
        #expect(!isPresent(base + "/missing"))
        #expect(try await site.disk.branches(site.project) == ["main"])
        guard case .created = await maker.create(site.plan) else { throw NexoError.invalidResponse }
    }

    @Test(arguments: [ENOSPC, EDQUOT, EACCES])
    func writeFailureKeepsTheFirstPublicationAndTheLock(reason: Int32) async throws {
        let site = try await LocalSite()
        try site.put("a.txt", "first")
        try site.put("next", "second")
        try site.put("third")
        let survey = try await site.survey(), target = site.plan.folder
        let writes = LocalWrites(write: { fd, buffer, count in
            if buffer.load(as: UInt8.self) == UInt8(ascii: "s") {
                errno = reason
                return -1
            }
            return Darwin.write(fd, buffer, count)
        })
        let result = await site.copy(survey, with: site.maker(writes: writes))
        #expect(result.phase == .copying)
        #expect(result.outcome == .failed(reason == EACCES ? .denied : .noSpace, leavesWorktree: true))
        #expect(try String(contentsOfFile: target + "/a.txt", encoding: .utf8) == "first")
        #expect(!isPresent(target + "/next") && !isPresent(target + "/third"))
        #expect(await site.disk.worktrees(site.project).last?.creation == .unfinished)
        let restarted = site.maker()
        #expect(await restarted.isUnfinished(target + "/src"))
        #expect(try String(contentsOfFile: site.project + "/next", encoding: .utf8) == "second")
        #expect(try await site.disk.branches(site.project) == ["main", "new"])
    }

    @Test func shortWritesAndAnInterruptedWriteContinueAtTheRightOffset() async throws {
        let site = try await LocalSite(), interrupted = Flag()
        try site.put("nested", "all bytes exactly once")
        let writes = LocalWrites(write: { fd, buffer, _ in
            if !interrupted.isSet {
                interrupted.set()
                errno = EINTR
                return -1
            }
            return Darwin.write(fd, buffer, 1)
        })
        let survey = try await site.survey()
        guard case .created(let tree) = await site.copy(survey, with: site.maker(writes: writes)).outcome
        else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: tree.path + "/nested", encoding: .utf8) == "all bytes exactly once")
    }

    @Test func closeFailureLeavesOnlyTheTemporaryCopy() async throws {
        let site = try await LocalSite()
        try site.put("a.txt")
        let writes = LocalWrites(finish: { fd in
            close(fd)
            errno = ENOSPC
            return -1
        })
        let result = await site.copy(try await site.survey(), with: site.maker(writes: writes))
        #expect(result.outcome == .failed(.noSpace, leavesWorktree: true))
        #expect(try String(contentsOfFile: site.plan.folder + "/a.txt", encoding: .utf8) == "a\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: site.plan.folder).contains { $0.hasPrefix(".nexo-copy-") })
    }

    enum Conversion: CaseIterable { case stuck, cancelled, missingObject }

    @Test(arguments: Conversion.allCases)
    func aConversionThatDoesNotEndWellLeavesTheCheckoutAlone(_ conversion: Conversion) async throws {
        let site = try await LocalSite(), project = site.project, target = site.plan.folder
        let started = site.disk.base + "/started"
        let object = try await site.disk.run(project, "rev-parse", "HEAD:a.txt")
        try site.put("a.txt")
        try site.put("later")
        let survey = try await site.survey()
        try #require(survey.preview.files.map(\.path) == ["a.txt", "later"])
        let lost = "\(project)/.git/objects/\(object.prefix(2))/\(object.dropFirst(2))"
        let git = try site.disk.git(at: "cat-file --batch", conversion == .missingObject
            ? "rm -f '\(lost)'; echo $$ > '\(started)'" : "echo $$ > '\(started)'; exec /bin/sleep 120")
        var limits = patient
        if conversion == .stuck { limits.files = .seconds(10) }
        let maker = WorktreeMaker(git: git, limits: limits)
        let copying = Task { await site.copy(survey, with: maker) }
        func pid() -> Int32? {
            (try? String(contentsOfFile: started, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .newlines)) }
        }
        let isStarted = await waitUntil { pid() != nil }
        if conversion == .cancelled || !isStarted { maker.stop() }
        let result = await copying.value, process = try #require(pid())
        #expect(await waitUntil { kill(process, 0) != 0 && errno == ESRCH })

        #expect(result.phase == .copying)
        #expect(result.problem == (conversion == .missingObject ? .reviewRequired : nil))
        let problem: WorktreeProblem = switch conversion {
        case .stuck: .tooSlow
        case .cancelled: .interrupted
        case .missingObject: .other
        }
        #expect(result.outcome == .failed(problem, leavesWorktree: true))
        #expect(try String(contentsOfFile: target + "/a.txt", encoding: .utf8) == "a\n")
        #expect(!isPresent(target + "/later"))
        #expect(try !FileManager.default.contentsOfDirectory(atPath: target).contains { $0.hasPrefix(".nexo-copy-") })
        #expect(LocalGit.content(of: project + "/.git/worktrees/new/locked") == WorktreeCreation.copyLockReason)
        #expect(await site.disk.worktrees(project).last?.creation == .unfinished)
        #expect(try String(contentsOfFile: project + "/a.txt", encoding: .utf8) == "change")
        #expect(try String(contentsOfFile: project + "/later", encoding: .utf8) == "change")
    }

    @Test func aChangedSelectedCheckoutCannotBecomeTheBaseline() async throws {
        let site = try await LocalSite(), target = site.plan.folder
        try site.put("a.txt")
        try site.put("another")
        let git = try site.disk.git(at: Disk.filling, """
        git "$@" || exit 1
        printf 'outside' > '\(target)/a.txt'
        exit 0
        """)
        let result = await site.copy(try await site.survey(), with: site.maker(git))
        #expect(result.phase == .copying && result.problem == .reviewRequired)
        #expect(result.outcome == .failed(.other, leavesWorktree: true))
        #expect(try String(contentsOfFile: target + "/a.txt", encoding: .utf8) == "outside")
        #expect(!isPresent(target + "/another"))
    }

    @Test func anOccupiedNewNameStopsTheBatchBeforeTheFirstSwap() async throws {
        let site = try await LocalSite(), target = site.plan.folder
        try site.put("a.txt")
        try site.put("later")
        let git = try site.disk.git(at: Disk.filling, """
        git "$@" || exit 1
        ln -s absent '\(target)/later' || exit 1
        exit 0
        """)
        let result = await site.copy(try await site.survey(), with: site.maker(git))
        #expect(result.phase == .copying && result.problem == .reviewRequired)
        #expect(result.outcome == .failed(.other, leavesWorktree: true))
        #expect(try String(contentsOfFile: target + "/a.txt", encoding: .utf8) == "a\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target + "/later") == "absent")
    }

    @Test(arguments: ["a.txt", "late"])
    func anEditArrivingAfterCheckoutSurvivesExclusiveRenameOrSwap(path: String) async throws {
        let site = try await LocalSite(), destination = site.plan.folder + "/" + path
        try site.put(path)
        let writes = LocalWrites(finish: { fd in
            try? Data("outside".utf8).write(to: URL(filePath: destination))
            return close(fd)
        })
        let result = await site.copy(try await site.survey(), with: site.maker(writes: writes))
        #expect(result.phase == .copying)
        guard case .failed(_, leavesWorktree: true) = result.outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "outside")
        #expect(try String(contentsOfFile: site.project + "/" + path, encoding: .utf8) == "change")
    }

    @Test(arguments: [true, false])
    func editsAfterSwapArePreserved(outgoing: Bool) async throws {
        let site = try await LocalSite(), target = site.plan.folder
        try site.put("a.txt")
        let writes = LocalWrites(afterSwap: { temporary in
            let path = target + "/" + (outgoing ? temporary : "a.txt")
            try? Data("external edit".utf8).write(to: URL(filePath: path))
        })
        let result = await site.copy(try await site.survey(), with: site.maker(writes: writes))
        #expect(result.problem == .reviewRequired && result.phase == .copying)
        #expect(result.outcome == .failed(.other, leavesWorktree: true))
        #expect(try String(contentsOfFile: target + "/a.txt", encoding: .utf8) == "external edit")
        #expect(await site.disk.worktrees(site.project).last?.creation == .unfinished)
    }

    @Test(arguments: ["ignore", "leaf", "parent", "lock", "head"])
    func replacementAfterReadingStopsPublication(change: String) async throws {
        let site = try await LocalSite(), project = site.project, target = site.plan.folder
        let outside = try site.disk.folder("outside")
        try Data("sentinel".utf8).write(to: URL(filePath: outside + "/b c.txt"))
        try site.put("src/b c.txt")
        let writes = LocalWrites(finish: { fd in
            switch change {
            case "ignore":
                try? Data("src/b c.txt\n".utf8).write(to: URL(filePath: project + "/.git/info/exclude"))
            case "leaf":
                unlink(project + "/src/b c.txt")
                symlink(outside + "/b c.txt", project + "/src/b c.txt")
            case "parent":
                rename(target + "/src", target + "/away")
                symlink(outside, target + "/src")
            default:
                let path = project + "/.git/worktrees/new/" + (change == "lock" ? "locked" : "HEAD")
                try? Data("other".utf8).write(to: URL(filePath: path))
            }
            return close(fd)
        })
        let result = await site.copy(try await site.survey(), with: site.maker(writes: writes))
        #expect(result.phase == .copying)
        #expect(result.problem == .reviewRequired)
        // Git's record remains locked even if the replacement lock no longer belongs to Nexo.
        #expect(result.outcome == .failed(.other, leavesWorktree: change != "lock"))
        let lock = LocalGit.content(of: project + "/.git/worktrees/new/locked")
        #expect(lock == (change == "lock" ? "other" : WorktreeCreation.copyLockReason))
        #expect(try String(contentsOfFile: outside + "/b c.txt", encoding: .utf8) == "sentinel")
        let folder = change == "parent" ? "/away" : "/src"
        #expect(try String(contentsOfFile: target + folder + "/b c.txt", encoding: .utf8) == "b\r\n")
    }

    @Test(arguments: ["transient", "persistent", "index", "head"])
    func aSourceIndexLockDuringCopy(change: String) async throws {
        let site = try await LocalSite(), record = site.project + "/.git", waited = Flag()
        let lock = record + "/index.lock"
        try site.put("a.txt")
        try await site.disk.run(site.project, "add", "a.txt")
        let staged = try Data(contentsOf: URL(filePath: record + "/index"))
        try await site.disk.run(site.project, "reset", "--", "a.txt")
        let previous = try await site.disk.run(site.project, "rev-parse", "HEAD^")
        let writes = LocalWrites(finish: { fd in
            try? staged.write(to: URL(filePath: lock))
            return close(fd)
        }, retryIndex: {
            waited.set()
            switch change {
            case "index": rename(lock, record + "/index")
            case "head":
                try? Data((previous + "\n").utf8).write(to: URL(filePath: record + "/refs/heads/main"))
                unlink(lock)
            case "persistent": usleep(20_000)
            default: unlink(lock)
            }
        })
        let result = await site.copy(try await site.survey(), with: site.maker(writes: writes))
        #expect(waited.isSet)
        if change == "transient" {
            guard case .created = result.outcome else { throw NexoError.invalidResponse }
        } else {
            #expect(result.outcome == .failed(change == "persistent" ? .gitBusy : .other, leavesWorktree: true))
            if change != "persistent" { #expect(result.problem == .reviewRequired) }
            #expect(try String(contentsOfFile: site.plan.folder + "/a.txt", encoding: .utf8) == "a\n")
        }
    }

    @Test func failedUnlockIsDistinctFromFailedCopy() async throws {
        let site = try await LocalSite()
        try site.put("new")
        let maker = site.maker(try site.disk.git(at: "worktree unlock", "exit 1"))
        let result = await site.copy(try await site.survey(), with: maker)
        #expect(result.phase == .unlocking && result.outcome == .failed(.other, leavesWorktree: true))
        #expect(try String(contentsOfFile: site.plan.folder + "/new", encoding: .utf8) == "change")
    }
}
