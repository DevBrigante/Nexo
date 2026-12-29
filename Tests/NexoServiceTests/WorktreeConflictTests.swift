import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

extension Pair {
    /// Both sides change what `base` left in the two of them.
    init(base: String, source: String, target: String) async throws {
        try await self.init()
        try await commit(base, in: project)
        try await disk.run(self.source, "reset", "--hard", "main")
        try await commit(source, in: self.source)
        try await commit(target, in: project)
    }

    /// The files in conflict, that nothing changed, and that nothing is left where Git worked.
    func conflicts(git: GitCommand? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [ConflictFile] {
        let before = try everything()
        let outcome = try await integrate(git: git)
        #expect(try everything() == before, sourceLocation: sourceLocation)
        guard case .conflicts(let files) = outcome else {
            Issue.record("\(outcome)", sourceLocation: sourceLocation)
            return []
        }
        return files
    }

    func read(_ path: String, _ plan: WorktreeIntegrationPlan? = nil, git: GitCommand? = nil) async throws -> ConflictReport {
        let git = git ?? disk.git, plan = if let plan { plan } else { try await self.plan() }
        return await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: patientIntegration)
            .readConflict(ConflictQuery(plan: plan, path: Data(path.utf8)))
    }

    func finish(
        _ choices: KeyValuePairs<String, ConflictChoice.Side>, _ plan: WorktreeIntegrationPlan? = nil, git: GitCommand? = nil,
        busy folders: [String] = []
    ) async throws -> IntegrationOutcome {
        let git = git ?? disk.git, plan = if let plan { plan } else { try await self.plan() }
        return await WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: patientIntegration)
            .integrate(plan, choosing: choices.map { ConflictChoice(path: Data($0.key.utf8), side: $0.value) }) { folders }
    }

    func expectFinishRefused(
        _ problem: IntegrationProblem, _ choices: KeyValuePairs<String, ConflictChoice.Side>, git: GitCommand? = nil,
        busy folders: [String] = [], sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = try everything()
        #expect(try await finish(choices, git: git, busy: folders) == .problem(problem), sourceLocation: sourceLocation)
        #expect(try everything() == before, sourceLocation: sourceLocation)
    }

    /// Both branches back to where they were.
    func goBack(to plan: WorktreeIntegrationPlan) async throws {
        try await disk.run(project, "reset", "--hard", plan.expectedTargetCommit)
    }
}

/// One at a time: the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WorktreeConflictTests {
    private static let numbers = "seq 40 > n.txt; echo same > same.txt"

    // MARK: What is chosen

    @Test func `a choice only counts where both sides changed the same lines, and the rest of both stays`() async throws {
        let pair = try await Pair(
            base: Self.numbers, source: "sed -i.old -e s/^5$/s5/ -e s/^20$/s20/ -e s/^35$/s35/ n.txt; rm n.txt.old; echo s > s.txt",
            target: "sed -i.old -e s/^5$/m5/ -e s/^20$/m20/ -e s/^12$/m12/ n.txt; rm n.txt.old; echo m > m.txt"
        )
        #expect(try await pair.conflicts() == [ConflictFile(path: "n.txt", kind: .contents)])
        func common(_ range: ClosedRange<Int>) -> ConflictSegment {
            .common(range.map { [12: "m12", 35: "s35"][$0] ?? String($0) })
        }
        let before = try pair.everything()
        #expect(try await pair.read("n.txt") == .text(ConflictText(segments: [
            common(1...4), .conflict(target: ["m5"], source: ["s5"]), common(6...19), .conflict(target: ["m20"], source: ["s20"]),
            common(21...40),
        ])))
        #expect(try pair.everything() == before)
        let plan = try await pair.plan()
        for (side, letter) in [(ConflictChoice.Side.target, "m"), (.source, "s")] {
            try await pair.expectMerged(try await pair.finish(["n.txt": side]), isFast: false)
            let wanted = (1...40).map { [5: letter + "5", 12: "m12", 20: letter + "20", 35: "s35"][$0] ?? String($0) }
            #expect(pair.text(pair.project + "/n.txt") == wanted.joined(separator: "\n") + "\n")
            #expect(pair.text(pair.project + "/s.txt") == "s\n" && pair.text(pair.project + "/m.txt") == "m\n")
            #expect(try await pair.disk.run(pair.project, "log", "-1", "--format=%P|%an|%s")
                == "\(plan.expectedTargetCommit) \(plan.expectedSourceCommit)|Ana|Merge branch 'feat/a' into main")
            #expect(try await pair.commit(of: Pair.branch) == plan.expectedSourceCommit)
            try await pair.goBack(to: plan)
        }
    }

    struct Case: CustomTestStringConvertible, Sendable {
        var testDescription: String
        var base = "echo base > base.txt", source: String, target: String
        var path = "f", kind = ConflictFile.Kind.contents
        var text: ConflictText
        /// What each choice leaves, without the file when it is `nil`.
        var ofTarget: String?, ofSource: String?
        var isExecutable = false
    }

    private static func conflict(_ target: [String], _ source: [String]) -> ConflictText {
        ConflictText(segments: [.conflict(target: target, source: source)])
    }

    static let cases = [
        Case(
            testDescription: "a new file in both", source: "echo s > f", target: "echo m > f", kind: .addedInBoth,
            text: conflict(["m"], ["s"]), ofTarget: "m\n", ofSource: "s\n"
        ),
        Case(
            testDescription: "taken away in the source", base: "echo a > f", source: "rm f", target: "echo m > f", kind: .deletedInSource,
            text: conflict(["m"], []), ofTarget: "m\n", ofSource: nil
        ),
        Case(
            testDescription: "taken away in the target", base: "mkdir d; echo a > d/f", source: "echo s > d/f", target: "rm -r d", path: "d/f",
            kind: .deletedInTarget, text: conflict([], ["s"]), ofTarget: nil, ofSource: "s\n"
        ),
        Case(
            testDescription: "taken away, and emptied", base: "echo a > f", source: "rm f", target: ": > f", kind: .deletedInSource,
            text: conflict([], []), ofTarget: "", ofSource: nil
        ),
        Case(
            testDescription: "one side ends in the middle of a line", base: "printf 'x\\na\\n' > f", source: "printf 'x\\ns' > f",
            target: "printf 'x\\nm\\n' > f",
            text: ConflictText(segments: [.common(["x"]), .conflict(target: ["m"], source: ["s"])], sourceEndsWithoutNewline: true),
            ofTarget: "x\nm\n", ofSource: "x\ns"
        ),
        Case(
            testDescription: "only the last line break is another", source: "printf same > f", target: "printf 'same\\n' > f", kind: .addedInBoth,
            text: ConflictText(segments: [.conflict(target: ["same"], source: ["same"])], sourceEndsWithoutNewline: true),
            ofTarget: "same\n", ofSource: "same"
        ),
        Case(
            testDescription: "the line breaks of Windows", base: "printf 'x\\r\\na\\r\\ny\\r\\n' > f", source: "printf 'x\\r\\ns\\r\\ny\\r\\n' > f",
            target: "printf 'x\\r\\nm\\r\\ny\\r\\n' > f",
            text: ConflictText(segments: [.common(["x"]), .conflict(target: ["m"], source: ["s"]), .common(["y"])]),
            ofTarget: "x\r\nm\r\ny\r\n", ofSource: "x\r\ns\r\ny\r\n"
        ),
        Case(
            testDescription: "only the line breaks are others", source: "printf 'x\\r\\n' > f", target: "printf 'x\\n' > f", kind: .addedInBoth,
            text: conflict(["x"], ["x␍"]), ofTarget: "x\n", ofSource: "x\r\n"
        ),
        Case(
            testDescription: "one that can be run", base: "echo a > f", source: "echo s > f; chmod +x f", target: "echo m > f",
            text: conflict(["m"], ["s"]), ofTarget: "m\n", ofSource: "s\n", isExecutable: true
        ),
        Case(
            testDescription: "text with marks of its own", base: "printf '<<<<<<< x\\na\\n=======\\nb\\n>>>>>>> y\\n' > f",
            source: "printf '<<<<<<< x\\ns\\n=======\\nb\\n>>>>>>> y\\n' > f", target: "printf '<<<<<<< x\\nm\\n=======\\nb\\n>>>>>>> y\\n' > f",
            text: ConflictText(segments: [
                .common(["<<<<<<< x"]), .conflict(target: ["m"], source: ["s"]), .common(["=======", "b", ">>>>>>> y"]),
            ]),
            ofTarget: "<<<<<<< x\nm\n=======\nb\n>>>>>>> y\n", ofSource: "<<<<<<< x\ns\n=======\nb\n>>>>>>> y\n"
        ),
        Case(
            testDescription: "a title underlined as a mark, in one side", source: "printf 'Title\\n=======\\ns\\n' > f",
            target: "printf 'm\\n' > f", kind: .addedInBoth, text: conflict(["m"], ["Title", "=======", "s"]),
            ofTarget: "m\n", ofSource: "Title\n=======\ns\n"
        ),
        Case(
            testDescription: "marks of another size", base: "echo a > f; echo 'f conflict-marker-size=3' > .gitattributes", source: "echo s > f",
            target: "echo m > f", text: conflict(["m"], ["s"]), ofTarget: "m\n", ofSource: "s\n"
        ),
        Case(
            testDescription: "merged as text because the attributes say so", base: "echo a > f; echo 'f merge=text' > .gitattributes",
            source: "echo s > f", target: "echo m > f", text: conflict(["m"], ["s"]), ofTarget: "m\n", ofSource: "s\n"
        ),
        Case(
            testDescription: "renamed in the source", base: "seq 9 > old", source: "git mv old f; sed -i.old s/5/s/ f; rm f.old",
            target: "sed -i.old s/5/m/ old; rm old.old",
            text: ConflictText(segments: [
                .common(["1", "2", "3", "4"]), .conflict(target: ["m"], source: ["s"]), .common(["6", "7", "8", "9"]),
            ]),
            ofTarget: "1\n2\n3\n4\nm\n6\n7\n8\n9\n", ofSource: "1\n2\n3\n4\ns\n6\n7\n8\n9\n"
        ),
        Case(
            testDescription: "renamed in the target", base: "seq 9 > old", source: "sed -i.old s/5/s/ old; rm old.old",
            target: "git mv old f; sed -i.old s/5/m/ f; rm f.old",
            text: ConflictText(segments: [
                .common(["1", "2", "3", "4"]), .conflict(target: ["m"], source: ["s"]), .common(["6", "7", "8", "9"]),
            ]),
            ofTarget: "1\n2\n3\n4\nm\n6\n7\n8\n9\n", ofSource: "1\n2\n3\n4\ns\n6\n7\n8\n9\n"
        ),
        Case(
            testDescription: "two files that got the same name", base: "seq 9 > x; seq 20 29 > y", source: "seq 9 > f; echo s >> f; rm x",
            target: "seq 20 29 > f; echo m >> f; rm y", kind: .addedInBoth,
            text: conflict((20...29).map(String.init) + ["m"], (1...9).map(String.init) + ["s"]),
            ofTarget: (20...29).map { "\($0)\n" }.joined() + "m\n", ofSource: (1...9).map { "\($0)\n" }.joined() + "s\n"
        ),
    ]

    @Test(arguments: cases)
    func `each side leaves what it has`(one: Case) async throws {
        let pair = try await Pair(base: one.base, source: one.source, target: one.target), file = pair.project + "/" + one.path
        // Whatever the person likes to see in a conflict, the marks are the same.
        for (name, value) in [("merge.conflictStyle", "zdiff3"), ("merge.renames", "false"), ("diff.algorithm", "patience"), ("merge.verbosity", "5")] {
            try await pair.disk.run(pair.project, "config", name, value)
        }
        #expect(try await pair.conflicts() == [ConflictFile(path: one.path, kind: one.kind)])
        #expect(try await pair.read(one.path) == .text(one.text))
        let plan = try await pair.plan()
        for (side, wanted) in [(ConflictChoice.Side.target, one.ofTarget), (.source, one.ofSource)] {
            try await pair.expectMerged(try await pair.finish([one.path: side]), isFast: false)
            #expect(pair.text(file) == wanted && isPresent(file) == (wanted != nil))
            #expect(access(file, X_OK) == 0 || !one.isExecutable)
            #expect(!isPresent(pair.project + "/old"))
            try await pair.goBack(to: plan)
        }
    }

    @Test func `every file goes to its own side, whatever its name is`() async throws {
        let names = ["-flag", ":(top)x", "a b \"c\"", "açaí", "two\nlines", "d/*"]
        func write(_ text: String) -> String {
            "mkdir -p d; " + names.map { "printf '\(text)\\n' > './\($0)'" }.joined(separator: "; ")
        }
        let pair = try await Pair(base: write("a"), source: write("s"), target: write("m"))
        let files = try await pair.conflicts()
        #expect(files.map(\.pathBytes) == names.map { Data($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) })
        #expect(files.first { $0.rawPath != nil } == ConflictFile(path: "twolines", rawPath: Data("two\nlines".utf8), kind: .contents))
        for name in names { #expect(try await pair.read(name) == .text(Self.conflict(["m"], ["s"]))) }
        try await pair.expectMerged(try await pair.finish([
            "two\nlines": .source, "-flag": .source, ":(top)x": .target, "a b \"c\"": .source, "açaí": .target, "d/*": .source,
        ]), isFast: false)
        #expect(names.map { pair.text(pair.project + "/" + $0) } == ["s\n", "m\n", "s\n", "m\n", "s\n", "s\n"])
    }

    /// Two commits that were each merged in the other side.
    @Test func `branches that were merged both ways have the conflict of what they are now`() async throws {
        let pair = try await Pair(base: "seq 9 > f", source: "sed -i.old s/5/s5/ f; rm f.old", target: "sed -i.old s/5/m5/ f; rm f.old")
        try await pair.shell("""
        m=$(git rev-parse main) s=$(git rev-parse feat/a)
        git update-ref refs/heads/main $(git commit-tree main^{tree} -p $m -p $s -m x)
        git update-ref refs/heads/feat/a $(git commit-tree feat/a^{tree} -p $s -p $m -m x)
        """, in: pair.project)
        #expect(try await pair.disk.run(pair.project, "merge-base", "--all", "main", Pair.branch).split(separator: "\n").count == 2)
        #expect(try await pair.conflicts().map(\.path) == ["f"])
        #expect(try await pair.read("f") == .text(ConflictText(segments: [
            .common(["1", "2", "3", "4"]), .conflict(target: ["m5"], source: ["s5"]), .common(["6", "7", "8", "9"]),
        ])))
        try await pair.expectMerged(try await pair.finish(["f": .source]), isFast: false)
        #expect(pair.text(pair.project + "/f") == "1\n2\n3\n4\ns5\n6\n7\n8\n9\n")
    }

    @Test func `a target that no worktree has gets what was chosen, and no folder changes`() async throws {
        let pair = try await Pair(), disk = pair.disk
        try await disk.run(pair.project, "switch", "-c", "livre")
        try await pair.commit("echo m > a.txt", in: pair.project)
        try await disk.run(pair.project, "switch", "main")
        try await pair.commit("echo s > a.txt", in: pair.source)
        let plan = try await pair.plan(into: "livre"), files = try disk.files(pair.project)
        #expect(try await pair.integrate(plan) == .conflicts([ConflictFile(path: "a.txt", kind: .contents)]))
        guard case .merged = try await pair.finish(["a.txt": .source], plan, busy: [pair.project]) else { throw NexoError.invalidResponse }
        #expect(try await disk.run(pair.project, "show", "livre:a.txt") == "s")
        #expect(try disk.files(pair.project) == files)
    }

    // MARK: What is not resolved here

    @Test(arguments: [
        // Two names, one name for two things, and a folder.
        ("seq 9 > f", "git mv f g; echo s >> g", "git mv f h; echo m >> h"), ("seq 9 > f", "rm f", "git mv f g; echo m >> g"),
        ("echo a > f", "rm f; mkdir f; echo s > f/s", "echo m > f"),
        ("mkdir d; seq 9 > d/a; seq 20 29 > d/b", "echo s > d/new", "git mv d e"),
        // Not a file.
        ("ln -s a f", "ln -sfn s f", "ln -sfn m f"), ("echo a > f", "rm f; ln -s s f", "echo m > f"), ("ln -s a f", "rm f", "ln -sfn m f"),
        // Not a text.
        ("printf '\\0a' > f", "printf '\\0s' > f", "printf '\\0m' > f"), ("printf '\\377a' > f", "printf '\\377s' > f", "printf '\\377m' > f"),
        ("printf '\\377a' > f", "rm f", "printf '\\377m' > f"), ("echo a > f", "printf 's\\0' > f", "rm f"),
        ("echo a > f; echo 'f -merge' > .gitattributes", "echo s > f", "echo m > f"),
        ("echo a > f; echo 'f merge=binary' > .gitattributes", "echo s > f", "echo m > f"),
        // Whether it can be run is in conflict too, or alone.
        ("", "echo s > f; chmod +x f", "echo m > f"), ("", "echo a > f; chmod +x f", "echo a > f"),
        // One that is, and one that is not.
        ("echo a > e; ln -s a f", "echo s > e; ln -sfn s f", "echo m > e; ln -sfn m f"),
    ])
    func `a conflict that is not a choice between two texts refuses it all`(base: String, source: String, target: String) async throws {
        let pair = try await Pair(base: base, source: source, target: target)
        try await pair.expectRefusal(.unsupportedConflict)
        for path in ["e", "f", "g", "h"] {
            guard case .problem = try await pair.read(path) else { throw NexoError.invalidResponse }
        }
        try await pair.expectFinishRefused(.unsupportedConflict, ["f": .source])
    }

    @Test func `a submodule in conflict is not resolved here`() async throws {
        let pair = try await Pair()
        for (folder, letter) in [(pair.source, "a"), (pair.project, "b")] {
            try await pair.shell("""
            git update-index --add --cacheinfo 160000,\(String(repeating: letter, count: 40)),sub; mkdir sub; git commit -qm sub
            """, in: folder)
        }
        try await pair.expectRefusal(.unsupportedConflict)
    }

    @Test func `the files and what is in each one have limits, and nothing is cut to fit`() async throws {
        func many(_ count: Int, _ text: String) -> String { "for i in $(seq \(count)); do echo \(text) > f$i; done" }
        let pair = try await Pair(base: many(201, "a"), source: many(201, "s"), target: many(200, "m"))
        #expect(try await pair.conflicts().count == 200)
        try await pair.commit("echo m > f201", in: pair.project)
        try await pair.expectRefusal(.unsupportedConflict)

        for (large, small) in [("seq 19998; echo x", "seq 20001"), ("printf '%01048575d\\n' 1", "printf '%01048576d\\n' 1")] {
            let pair = try await Pair(base: "echo a > f", source: "(\(large)) > f", target: "echo m > f")
            #expect(try await pair.conflicts().count == 1)
            guard case .text = try await pair.read("f") else { throw NexoError.invalidResponse }
            try await pair.commit("(\(small)) > f", in: pair.source)
            try await pair.expectRefusal(.unsupportedConflict)
        }
    }

    @Test func `all the files together have a limit, counted before any is read and the same for every request`() async throws {
        // 3 and 2 bytes, 3 and 2 of the same ones again, and 5 that only one side has.
        let pair = try await Pair(
            base: "echo a > f; echo a > g; echo aaaaaaaaaa > h", source: "echo s > f; echo s > g; rm h",
            target: "echo mm > f; echo mm > g; echo mmmm > h"
        )
        let plan = try await pair.plan(), note = pair.disk.base + "/sides", path = Data("f".utf8), before = try pair.everything()
        let git = try pair.disk.git(at: " -X ", "touch '\(note)'")
        let choices = ["f", "g", "h"].map { ConflictChoice(path: Data($0.utf8), side: .target) }
        func integrator(_ bytes: Int) -> WorktreeIntegrator {
            var limits = patientIntegration
            limits.conflictBytes = bytes
            return WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: limits)
        }
        let below = integrator(14)
        #expect(await below.integrate(plan) == .problem(.unsupportedConflict))
        #expect(await below.readConflict(ConflictQuery(plan: plan, path: path)) == .problem(.unsupportedConflict))
        #expect(await below.integrate(plan, choosing: choices) == .problem(.unsupportedConflict))
        #expect(try !isPresent(note) && pair.everything() == before)

        let exact = integrator(15)
        guard case .conflicts(let files) = await exact.integrate(plan) else { throw NexoError.invalidResponse }
        #expect(files.count == 3)
        #expect(await exact.readConflict(ConflictQuery(plan: plan, path: path)) == .text(Self.conflict(["mm"], ["s"])))
        try await pair.expectMerged(await exact.integrate(plan, choosing: choices), isFast: false)
        #expect(WorktreeIntegration.Limits().conflictBytes == 40 << 20)
    }

    // MARK: What Git answers

    /// An object says its size before what is in it, and Git repeats that without reading the rest.
    @Test func `sizes that are too large to add are only too large`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), note = pair.disk.base + "/asked"
        let sizes = "while read -r name; do echo \"$name blob \(Int.max)\"; done; exit 0"
        let git = try pair.disk.git(at: "cat-file --batch-check", sizes)
        try await pair.expectRefusal(.unsupportedConflict, git: git)
        try await pair.expectFinishRefused(.unsupportedConflict, ["f": .source], git: git)
        // Also when they come only with the question about what the person sees.
        let later = try pair.disk.git(at: "cat-file --batch-check", "if [ -e '\(note)' ]; then \(sizes); fi; touch '\(note)'")
        #expect(try await pair.read("f", git: later) == .problem(.unsupportedConflict))
    }

    @Test func `only a conflict needs a Git that chooses a side`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f")
        // The one of this Mac does.
        #expect(try await pair.conflicts().count == 1)
        let old = try pair.disk.git(at: " version", "echo 'git version 2.42.4'; exit 0")
        let unknown = try pair.disk.git(at: " -X ", "exit 129")
        for git in [old, unknown] {
            try await pair.expectRefusal(.gitTooOld, git: git)
            #expect(try await pair.read("f", git: git) == .problem(.gitTooOld))
            try await pair.expectFinishRefused(.gitTooOld, ["f": .source], git: git)
        }
        try await pair.commit("echo s > f; echo new > new", in: pair.project)
        for git in [old, unknown] {
            let plan = try await pair.plan()
            try await pair.expectMerged(try await pair.integrate(git: git), isFast: false)
            try await pair.goBack(to: plan)
        }
    }

    /// Git is not the one that is not trusted here, but what is written is only what was seen.
    @Test(arguments: [
        // The tree of the other side, a file that is not in conflict, one more, one less and a mode.
        "git merge-tree --write-tree -z -X theirs main feat/a; exit $?", "echo z > same.txt", "echo z > z", "rm same.txt", "chmod +x f",
        // The right one, and Git says that the conflict is still there.
        "git merge-tree --write-tree -X ours main feat/a | tr -d '\\n'; git merge-tree --write-tree -z main feat/a | tail -c +41; exit 1",
        // Something in the file that no side has, and what the person sees nothing of.
        "echo z > f", "printf 'm\\nz\\n' > f",
    ])
    func `sides that do not match what Git left in conflict refuse it all`(answer: String) async throws {
        let pair = try await Pair(base: "echo a > f; echo same > same.txt", source: "echo s > f", target: "echo m > f")
        let other = pair.disk.base + "/other"
        try await pair.disk.run(pair.project, "worktree", "add", "--detach", other, "main")
        let git: GitCommand
        if answer.hasPrefix("git") {
            git = try pair.disk.git(at: " -X ours", "unset GIT_INDEX_FILE; cd '\(pair.project)'; " + answer)
        } else {
            try await pair.shell(answer + "; git add -A", in: other)
            let tree = try await pair.disk.run(other, "write-tree")
            git = try pair.disk.git(at: " -X ours", "printf '\(tree)\\0'; exit 0")
        }
        try await pair.expectRefusal(.unsupportedConflict, git: git)
        #expect(try await pair.read("f", git: git) == .problem(.unsupportedConflict))
        try await pair.expectFinishRefused(.unsupportedConflict, ["f": .target], git: git)
    }

    // MARK: The end

    @Test func `the choices are of the files in conflict, once each and no other`() async throws {
        let pair = try await Pair(
            base: "echo a > f; echo a > g; echo a > h", source: "echo s > f; echo s > g; echo s > h", target: "echo m > f; rm g"
        )
        let wrong: [KeyValuePairs<String, ConflictChoice.Side>] = [
            [:], ["f": .source], ["f": .source, "f": .source], ["f": .source, "g": .source, "f": .source], ["f": .source, "h": .source],
            ["f": .source, "g": .source, "h": .source], ["f": .source, "g": .source, "gone": .target], ["f": .source, "G": .source],
        ]
        for choices in wrong { try await pair.expectFinishRefused(.failed, choices) }
        #expect(try await pair.read("h") == .problem(.failed))
        try await pair.expectMerged(try await pair.finish(["g": .target, "f": .source]), isFast: false)
        #expect(!isPresent(pair.project + "/g") && pair.text(pair.project + "/f") == "s\n" && pair.text(pair.project + "/h") == "s\n")
        // Without a conflict there is nothing to choose.
        try await pair.commit("echo more > more", in: pair.source)
        try await pair.expectFinishRefused(.failed, ["f": .source])
        try await pair.commit("echo other > other", in: pair.project)
        try await pair.expectFinishRefused(.failed, ["f": .source])
    }

    @Test func `a branch that moves after the person saw the conflict is told, and nothing is written`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), seen = try await pair.plan()
        try await pair.commit("echo m2 > f", in: pair.project)
        let target = try await pair.commit(of: "main"), before = try pair.everything()
        #expect(try await pair.read("f", seen) == .headChanged(branch: "main", currentCommit: target))
        #expect(try await pair.finish(["f": .source], seen) == .headChanged(branch: "main", currentCommit: target))
        #expect(try pair.everything() == before)
        try await pair.goBack(to: seen)
        try await pair.commit("echo s2 > f", in: pair.source)
        let source = try await pair.commit(of: Pair.branch)
        #expect(try await pair.read("f", seen) == .sourceChanged(branch: Pair.branch, currentCommit: source))
        #expect(try await pair.finish(["f": .source], seen) == .sourceChanged(branch: Pair.branch, currentCommit: source))
        #expect(try await pair.commit(of: "main") == seen.expectedTargetCommit)
    }

    /// The person would choose for nothing.
    @Test(arguments: [
        ("echo x >> a.txt", IntegrationProblem.targetDirty), ("git config commit.gpgSign true", .signatureRequired),
        ("git config --unset user.email", .missingIdentity), ("echo x > .git/SQUASH_MSG", .targetBusy),
        ("git config merge.default mine", .needsPrograms), ("git config merge.mine.driver 'touch hacked'", .needsPrograms),
        ("echo mine > g", .wouldOverwrite), ("mkdir g; echo mine > g/mine.log", .wouldOverwrite),
    ])
    func `what would stop it at the end stops it at the start`(work: String, problem: IntegrationProblem) async throws {
        let pair = try await Pair(
            base: "echo 'f merge=mine' > .gitattributes; echo a > f; echo a > g", source: "echo s > f; echo s > g",
            target: "echo m > f; git rm -q g; echo /g > .gitignore"
        )
        #expect(try await pair.conflicts().count == 2)
        try await pair.shell(work, in: pair.project)
        try await pair.expectRefusal(problem)
        try await pair.expectFinishRefused(problem, ["f": .source, "g": .source])
        // Looking at a file has nothing to do with the folder of the target.
        let isOfPrograms = problem == .needsPrograms
        #expect(try await pair.read("f") == (isOfPrograms ? .problem(.needsPrograms) : .text(Self.conflict(["m"], ["s"]))))
        #expect(!isPresent(pair.project + "/hacked"))
    }

    @Test func `a program in the target and a filter of a file in conflict are reasons to refuse from the start`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f")
        try await pair.expectRefusal(.targetTerminalRunning, busy: [pair.project])
        try await pair.expectFinishRefused(.targetTerminalRunning, ["f": .source], busy: [pair.project])
        try await pair.commit("echo 'f filter=mine' > .gitattributes", in: pair.source)
        try await pair.disk.run(pair.project, "config", "filter.mine.smudge", "touch '\(pair.disk.base)/hacked'")
        try await pair.expectRefusal(.needsPrograms)
        try await pair.expectFinishRefused(.needsPrograms, ["f": .source])
        #expect(!isPresent(pair.disk.base + "/hacked"))
    }

    // MARK: The same way of writing

    @Test func `no hook, monitor or signer runs`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), ran = pair.disk.base + "/ran"
        let program = try pair.disk.script("ran.sh", "/usr/bin/touch '\(ran)'\nexit 0")
        try await pair.shell("""
        mkdir -p .git/hooks
        for h in pre-merge-commit prepare-commit-msg commit-msg post-merge post-checkout reference-transaction post-index-change pre-commit
        do cp '\(program)' .git/hooks/$h; done
        git config core.fsmonitor '\(program)'; git config gpg.program '\(program)'
        """, in: pair.project)
        unlink(ran)
        #expect(try await pair.conflicts().count == 1)
        guard case .text = try await pair.read("f") else { throw NexoError.invalidResponse }
        guard case .merged = try await pair.finish(["f": .source]) else { throw NexoError.invalidResponse }
        #expect(!isPresent(ran))
        #expect(pair.text(pair.project + "/f") == "s\n")
    }

    @Test(arguments: ["echo mine > g", "echo x >> f"])
    func `what the person does right before it is written stays`(work: String) async throws {
        let pair = try await Pair(
            base: "echo a > f; echo a > g", source: "echo s > f; echo s > g", target: "echo m > f; git rm -q g; echo /g > .gitignore"
        )
        let old = try await pair.commit(of: "main"), git = try pair.disk.gitHeld(pair.project, "main", "cd '\(pair.project)'; " + work)
        let outcome = try await pair.finish(["f": .source, "g": .source], git: git)
        #expect(outcome == .problem(work.hasSuffix("g") ? .wouldOverwrite : .targetDirty))
        #expect(pair.text(pair.project + (work.hasSuffix("g") ? "/g" : "/f")) == (work.hasSuffix("g") ? "mine\n" : "m\nx\n"))
        #expect(try await pair.commit(of: "main") == old)
        #expect(try pair.locks().isEmpty)
    }

    @Test func `with the branch held nobody moves it, and a commit right before that is told`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), old = try await pair.plan()
        let note = pair.disk.base + "/moved"
        let held = try pair.disk.git(at: Disk.merging, """
        git "$@"; code=$?
        (cd '\(pair.project)'; git -c user.name=Ana -c user.email=ana commit -qm theirs && touch '\(note)') >&2
        exit $code
        """)
        try await pair.expectMerged(try await pair.finish(["f": .source], git: held), isFast: false)
        #expect(!isPresent(note))
        try await pair.goBack(to: old)
        let late = try pair.disk.git(at: Disk.holding, """
        (cd '\(pair.project)'; echo m2 > f; git commit -qam theirs) >&2
        exec '\(pair.disk.git.executable)' "$@"
        """)
        let outcome = try await pair.finish(["f": .source], git: late)
        #expect(outcome == .headChanged(branch: "main", currentCommit: try await pair.commit(of: "main")))
        #expect(pair.text(pair.project + "/f") == "m2\n")
        #expect(try pair.locks().isEmpty)
    }

    @Test func `files that stop halfway stay where they are, and the branch too`() async throws {
        let pair = try await Pair(
            base: "for i in 1 2 3 4 5; do echo a > f$i; done", source: "for i in 1 2 3 4 5; do echo s > f$i; done",
            target: "for i in 1 2 3 4 5; do echo m > f$i; done"
        )
        let old = try await pair.commit(of: "main"), git = try pair.disk.gitChanging("kill -9 $pid")
        let outcome = try await pair.finish(["f1": .source, "f2": .source, "f3": .source, "f4": .source, "f5": .source], git: git)
        #expect(outcome == .problem(.targetUnfinished))
        #expect(try await pair.commit(of: "main") == old)
    }

    @Test func `nothing is left in the place where Git worked`() async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), note = pair.disk.base + "/places"
        let git = try pair.disk.git(at: "update-index", "dirname \"$GIT_INDEX_FILE\" >> '\(note)'; ls -l \"$(dirname \"$GIT_INDEX_FILE\")\" >> '\(note).list'")
        #expect(try await pair.conflicts(git: git).count == 1)
        try await pair.expectMerged(try await pair.finish(["f": .target], git: git), isFast: false)
        let places = try #require(pair.text(note)).split(separator: "\n").map(String.init)
        #expect(places.count == 2 && places.allSatisfy { !isPresent($0) })
        // Of nobody else meanwhile.
        let lists = try #require(pair.text(note + ".list")).split(separator: "\n").filter { $0.contains("index-") }
        #expect(!lists.isEmpty && lists.allSatisfy { $0.hasPrefix("-rw-------") })
    }

    @Test(arguments: [" -X theirs", "cat-file --batch"])
    func `stopping it while it looks at the sides changes nothing`(part: String) async throws {
        let pair = try await Pair(base: "echo a > f", source: "echo s > f", target: "echo m > f"), note = pair.disk.base + "/note"
        let git = try pair.disk.git(at: part, "touch '\(note)'; exec /bin/sleep 60"), plan = try await pair.plan(), before = try pair.everything()
        let integrator = WorktreeIntegrator(git: git, maker: WorktreeMaker(git: git, limits: patient), limits: patientIntegration)
        let choices = [ConflictChoice(path: Data("f".utf8), side: .source)]
        for choosing in [nil, choices] {
            unlink(note)
            let stop = GitCommand.Stop(), work = Task { await integrator.integrate(plan, choosing: choosing, stop: stop) }
            try #require(await waitUntil { isPresent(note) })
            stop.ask()
            #expect(await work.value == .problem(.cancelled))
        }
        unlink(note)
        let reading = Task { await integrator.readConflict(ConflictQuery(plan: plan, path: Data("f".utf8))) }
        try #require(await waitUntil { isPresent(note) })
        integrator.stop()
        #expect(await reading.value == .problem(.cancelled))
        #expect(await integrator.readConflict(ConflictQuery(plan: plan, path: Data("f".utf8))) == .problem(.cancelled))
        #expect(try pair.everything() == before)
    }
}
