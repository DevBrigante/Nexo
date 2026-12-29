import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

/// Agents work in the source while the list is being made.
@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalInspectionTests {
    /// Runs `text` once in each reading, after the index was read and before Git tells what changed. `$n` is the reading.
    private func git(_ site: LocalSite, _ text: String) throws -> (git: GitCommand, readings: () -> Int) {
        let note = site.disk.base + "/readings"
        let git = try site.disk.git(at: "status --porcelain", """
        echo reading >> '\(note)'
        n=$(($(wc -l < '\(note)')))
        \(text)
        """)
        return (git, { ((try? String(contentsOfFile: note, encoding: .utf8)) ?? "").split(separator: "\n").count })
    }

    private func add(_ name: String, in site: LocalSite) -> String {
        "echo \"$n\" > '\(site.project)'/\(name) && git -C '\(site.project)' add \(name) || exit 1"
    }

    @Test(arguments: [1, 3])
    func aSourceThatSettlesIsReadAgain(changes: Int) async throws {
        let site = try await LocalSite()
        try site.put("a.txt")
        let (git, readings) = try git(site, "if [ $n -le \(changes) ]; then \(add("late", in: site)); fi")
        let survey = try await site.survey(site.maker(git))
        #expect(readings() == changes + 1)
        #expect(survey.preview.files.map(\.path) == ["a.txt", "late"])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: tree.path + "/late", encoding: .utf8) == "\(changes)\n")
    }

    @Test func aSourceThatNeverSettlesIsRefusedAfterThreeMoreReadings() async throws {
        let site = try await LocalSite()
        let (git, readings) = try git(site, add("late", in: site))
        #expect(try await site.inspect(site.maker(git)) == .blocked(.reviewRequired))
        #expect(readings() == 4)
        #expect(!isPresent(site.plan.folder))
        #expect(try await site.disk.branches(site.project) == ["main"])
    }

    @Test func anotherRefusalIsNotReadAgain() async throws {
        let site = try await LocalSite()
        try site.put(".gitattributes", "a.txt filter=lfs\n")
        let (git, readings) = try git(site, "")
        #expect(try await site.inspect(site.maker(git)) == .git(.needsPrograms))
        #expect(readings() == 1)
    }

    /// Four readings would take longer than all of them have.
    @Test func everyReadingSharesOneDeadline() async throws {
        let site = try await LocalSite()
        let (git, readings) = try git(site, "/bin/sleep 1\n" + add("late", in: site))
        var limits = patient
        limits.contents = .milliseconds(2500)
        #expect(try await site.inspect(WorktreeMaker(git: git, limits: limits)) == .git(.tooSlow))
        #expect(readings() < 4)
    }

    /// A change between the choice and the creation is for the person to see.
    @Test func theCheckBeforeCreatingIsNotRepeated() async throws {
        let site = try await LocalSite()
        try site.put("a.txt")
        let survey = try await site.survey()
        let (git, readings) = try git(site, "if [ $n -eq 1 ]; then \(add("late", in: site)); fi")
        let result = await site.copy(survey, with: site.maker(git))
        #expect(result.phase == .checking && result.problem == .reviewRequired)
        #expect(readings() == 1)
        #expect(!isPresent(site.plan.folder))
    }
}
