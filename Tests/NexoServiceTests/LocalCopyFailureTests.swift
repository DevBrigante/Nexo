import Foundation
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalCopyFailureTests {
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
        guard case .failed = result.outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: outside + "/b c.txt", encoding: .utf8) == "sentinel")
        let folder = change == "parent" ? "/away" : "/src"
        #expect(try String(contentsOfFile: target + folder + "/b c.txt", encoding: .utf8) == "b\r\n")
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
