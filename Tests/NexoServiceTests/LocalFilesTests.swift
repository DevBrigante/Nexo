import Foundation
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

struct LocalSite {
    let disk: Disk
    let project: String
    var plan: WorktreePlan

    init() async throws {
        disk = try Disk()
        project = try await disk.project()
        plan = WorktreePlan(project: project, start: .new(branch: "new", from: .branch("main")), folder: disk.base + "/new")
    }

    func put(_ path: String, _ text: String = "change") throws {
        try Data(text.utf8).write(to: URL(filePath: project + "/" + path))
    }

    func maker(_ git: GitCommand? = nil, writes: LocalWrites = LocalWrites()) -> WorktreeMaker {
        WorktreeMaker(git: git ?? disk.git, limits: patient, writes: writes)
    }

    func inspect(_ maker: WorktreeMaker? = nil) async throws -> LocalFilesReport {
        let result = await (maker ?? self.maker()).inspectLocalFiles(plan, 1, GitCommand.Stop())
        return try Message.readResponse(try #require(result.frame).body, as: LocalFilesReport.self)
    }

    func survey(_ maker: WorktreeMaker? = nil) async throws -> LocalSurvey {
        let result = await (maker ?? self.maker()).inspectLocalFiles(plan, 1, GitCommand.Stop())
        if let survey = result.survey { return survey }
        let frame = try #require(result.frame)
        let report = try Message.readResponse(frame.body, as: LocalFilesReport.self)
        return try #require(result.survey, "Inspection returned \(report)")
    }

    func copy(_ survey: LocalSurvey, with maker: WorktreeMaker? = nil) async -> LocalFilesOutcome {
        await (maker ?? self.maker()).createWithFiles(plan, survey, survey.preview.files.map(\.id))
    }
}

@Suite(.serialized, .timeLimit(.minutes(4))) struct LocalFilesTests {
    @Test func onlyTheChosenBaseContributesItsDiskBytesAndTheIndexStaysClean() async throws {
        var site = try await LocalSite()
        let disk = site.disk, source = disk.base + "/source", active = disk.base + "/active"
        for branch in ["source", "active"] {
            try await disk.run(site.project, "worktree", "add", "-b", branch, disk.base + "/" + branch)
        }
        site.plan.project = active + "/src"
        site.plan.start = .new(branch: "new", from: .branch("source"))
        try site.put("a.txt", "main")
        try Data("active".utf8).write(to: URL(filePath: active + "/a.txt"))
        let changed = URL(filePath: source + "/a.txt")
        try Data("staged".utf8).write(to: changed)
        try await disk.run(source, "add", "a.txt")
        let binary = Data([0, 1, 255, 0, 128])
        try binary.write(to: changed)
        try Data().write(to: URL(filePath: source + "/empty"))
        try #require(chmod(source + "/run.sh", 0o600) == 0)
        let record = try #require(WorktreeRecords.record(of: source))
        let before = try disk.files(source), index = try Data(contentsOf: URL(filePath: record + "/index"))
        let config = try Data(contentsOf: URL(filePath: site.project + "/.git/config"))
        let head = try await disk.run(source, "rev-parse", "HEAD"), stash = try await disk.run(source, "stash", "list")
        let survey = try await site.survey()
        #expect(survey.preview.sourceBranch == "source")
        #expect(survey.preview.files.map(\.path) == ["a.txt", "empty", "run.sh"])
        let ids = survey.preview.files.filter { $0.path != "empty" }.map(\.id)
        let result = await site.maker().createWithFiles(site.plan, survey, ids)
        guard case .created(let tree) = result.outcome else { throw NexoError.invalidResponse }
        #expect(tree.commit == head && tree.branch == "new")
        #expect(try Data(contentsOf: URL(filePath: tree.path + "/a.txt")) == binary)
        #expect(!isPresent(tree.path + "/empty"))
        #expect(access(tree.path + "/run.sh", X_OK) != 0)
        #expect(try await disk.run(tree.path, "diff", "--cached", "--name-only").isEmpty)
        #expect(try await disk.run(tree.path, "status", "--porcelain", "--ignore-submodules=all") == " M a.txt\n M run.sh")
        #expect(try disk.files(source) == before)
        #expect(try Data(contentsOf: URL(filePath: record + "/index")) == index)
        #expect(try Data(contentsOf: URL(filePath: site.project + "/.git/config")) == config)
        #expect(try await disk.run(source, "rev-parse", "HEAD") == head)
        #expect(try await disk.run(source, "stash", "list") == stash)
        #expect(try String(contentsOfFile: active + "/a.txt", encoding: .utf8) == "active")
        #expect(try String(contentsOfFile: site.project + "/a.txt", encoding: .utf8) == "main")
    }

    @Test func combiningMarkAfterSlashKeepsTheDirectoryBoundary() async throws {
        var site = try await LocalSite()
        let folder = "\u{0301}sub", path = "src/" + folder + "/edit.txt"
        _ = try site.disk.folder("app/src/" + folder)
        try site.put(path)
        site.plan.folder = site.project + "/" + folder
        #expect(try await site.inspect() == .git(.folderInvalid))
        site.plan.folder = site.disk.base + "/" + folder + "/new"
        #expect(try LocalFileSurvey.existingAncestor(of: site.plan.folder) == site.disk.base)
        let survey = try await site.survey()
        let file = try #require(survey.preview.files.first)
        #expect(file.path.utf8.elementsEqual(path.utf8))
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(tree.path.utf8.elementsEqual(site.plan.folder.utf8))
        #expect(try String(contentsOfFile: tree.path + "/" + path, encoding: .utf8) == "change")
    }

    /// As an entry written on Linux. With `core.precomposeUnicode`, Git may also report the same file composed, as a new one,
    /// and then neither spelling is offered.
    @Test func aDecomposedNameInTheIndexKeepsItsBytes() async throws {
        let site = try await LocalSite(), project = site.project, name = "cafe\u{0301}.txt"
        func isSpelled(_ path: String) -> Bool { path.utf8.elementsEqual(name.utf8) }
        try site.put(name, "base")
        try await site.disk.run(project, "-c", "core.precomposeUnicode=false", "add", "-A")
        try await site.disk.run(project, "commit", "-m", "decomposed name")
        let entries = try await site.disk.run(project, "ls-files", "-z").split(separator: "\0").map(String.init)
        try #require(entries.contains(where: isSpelled))
        try site.put(name, "edited")
        try site.put("a.txt")
        let status = try await site.disk.run(project, "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all")
        let reported = Set(status.split(separator: "\0").map { Data($0.utf8.dropFirst(3)) })
        let survey = try await site.survey()
        let paths = survey.preview.files.map(\.path)
        #expect(paths.contains("a.txt") && paths.allSatisfy { reported.contains(Data($0.utf8)) })
        let isOffered = paths.contains(name)
        #expect(isOffered == paths.contains(where: isSpelled) && paths.count == (isOffered ? 2 : 1))
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: tree.path + "/a.txt", encoding: .utf8) == "change")
        #expect(try String(contentsOfFile: tree.path + "/" + name, encoding: .utf8) == (isOffered ? "edited" : "base"))
        #expect(await site.disk.worktrees(project).last?.creation == .done)
    }

    @Test(arguments: [false, true])
    func decomposedAccentUsesGitsSpellingOrStopsBeforeCreation(tracked: Bool) async throws {
        let site = try await LocalSite(), project = site.project
        let name = "cafe\u{0301}.txt"
        if tracked {
            try site.put(name, "base")
            try await site.disk.run(project, "add", "-A")
            try await site.disk.run(project, "commit", "-m", "decomposed name")
        }
        try site.put(name, "edited")
        let status = try await site.disk.run(
            project, "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=all"
        )
        let prefix = tracked ? " M " : "?? "
        try #require(status == prefix + name + "\0")
        // String equality accepts NFC and NFD. The preview must use the bytes Git actually reported.
        let reported = Data(status.utf8.dropFirst(3).dropLast())
        let maker = site.maker()
        let answer = await maker.inspectLocalFiles(site.plan, 1, GitCommand.Stop())
        if let survey = answer.survey {
            try #require(survey.preview.files.count == 1)
            #expect(Data(survey.preview.files[0].path.utf8) == reported)
            let result = await site.copy(survey, with: maker)
            if case .created(let tree) = result.outcome {
                #expect(try String(contentsOfFile: tree.path + "/" + name, encoding: .utf8) == "edited")
                #expect(await site.disk.worktrees(project).last?.creation == .done)
                return
            }
            #expect(result.phase == .checking)
        } else {
            let frame = try #require(answer.frame)
            let report = try Message.readResponse(frame.body, as: LocalFilesReport.self)
            #expect(report == .git(.other) || report == .blocked(.reviewRequired) || report == .blocked(.unsafeIndex))
        }
        #expect(!isPresent(site.plan.folder))
        #expect(try await site.disk.branches(project) == ["main"])
        #expect(await site.disk.worktrees(project).count == 1)
    }

    @Test func aChunkOverlapIsNotAWordBoundary() async throws {
        let site = try await LocalSite()
        for offset in [0, 1, 126, 128, 129] {
            let prefix = String(repeating: " ", count: (64 << 10) - 130 + offset)
            try site.put("file-\(offset)", prefix + "task-list-item-checkbox-container" + String(repeating: " ", count: 160))
        }
        let survey = try await site.survey()
        #expect(survey.preview.files.count == 5)
        #expect(!survey.preview.hasProtected)
    }

    @Test func omittedNamesAndSecretsNeverReachTheWire() async throws {
        let site = try await LocalSite(), disk = site.disk, project = site.project
        try site.put(".env", "committed")
        try await disk.run(project, "add", ".env")
        try await disk.run(project, "commit", "-m", "fixture")
        #expect(try await site.survey().preview.hasProtected == false)
        try site.put(".env")
        #expect(try await site.survey().preview.hasProtected)
        try site.put("a.txt")
        try site.put(".gitignore", "ignored/\na.txt\n")
        try site.put(".git/info/exclude", "local.txt\n")
        try site.put("src/.gitignore", "*.dat\n!keep.dat\n")
        try Data("global.txt\n".utf8).write(to: URL(filePath: disk.base + "/ignore"))
        try await disk.run(project, "config", "--global", "core.excludesFile", disk.base + "/ignore")
        for folder in ["ignored", "out"] { _ = try disk.folder("app/" + folder) }
        for path in ["local.txt", "global.txt", "ignored/file", "src/no.dat", "src/keep.dat", "out/file", "Tokens.swift"] {
            try site.put(path)
        }
        let marker = "ghp_" + String(repeating: "A", count: 36)
        try site.put("crossing", String(repeating: " ", count: (64 << 10) - 2) + marker)
        let survey = try await site.survey()
        let text = String(decoding: try Message.encode(.success(LocalFilesReport.ready(survey.preview)), n: 1).body, as: UTF8.self)
        for secret in [".env", "a.txt", "local.txt", "global.txt", "ignored/file", "no.dat", "out/file", "crossing", marker] {
            #expect(!text.contains(secret))
        }
        #expect(survey.preview.hasProtected && survey.preview.hasIgnored)
        #expect(survey.preview.files.map(\.path) == [".gitignore", "Tokens.swift", "src/.gitignore", "src/keep.dat"])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: tree.path + "/.env", encoding: .utf8) == "committed")
        #expect(try String(contentsOfFile: tree.path + "/a.txt", encoding: .utf8) == "a\n")
    }

    @Test func renameDeletionRestoredDiskAndSpecialFiles() async throws {
        let site = try await LocalSite(), disk = site.disk, root = site.project
        try await disk.run(root, "mv", "a.txt", "moved")
        try await disk.run(root, "rm", "run.sh")
        try site.put("src/b c.txt")
        try await disk.run(root, "add", "src/b c.txt")
        try site.put("src/b c.txt", "b\r\n")
        try #require(mkfifo(root + "/pipe", 0o600) == 0)
        try #require(symlink("moved", root + "/alias") == 0)
        try site.put("one")
        try #require(link(root + "/one", root + "/two") == 0)
        for name in ["bad\n", "bad\t", "bad\u{202e}", "cafe", "café", ":(glob)*", "-á ;\""] { try site.put(name) }
        let survey = try await site.survey()
        #expect(Set(survey.preview.files.map(\.path)) == ["moved", "src/b c.txt", ":(glob)*", "-á ;\""])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(isPresent(tree.path + "/a.txt") && isPresent(tree.path + "/moved") && isPresent(tree.path + "/run.sh"))
        #expect(try await disk.run(tree.path, "diff", "--cached", "--name-only").isEmpty)
    }

    @Test func aLinkedAncestorCannotExposeItsFilesOrBlockOtherChoices() async throws {
        let site = try await LocalSite()
        let outside = try site.disk.folder("outside")
        try Data("outside".utf8).write(to: URL(filePath: outside + "/b c.txt"))
        try FileManager.default.moveItem(atPath: site.project + "/src", toPath: site.disk.base + "/saved")
        try #require(symlink(outside, site.project + "/src") == 0)
        try site.put(".git/info/exclude", "src\n")
        try site.put("other")
        #expect(try await site.survey().preview.files.map(\.path) == ["other"])
        #expect(try String(contentsOfFile: outside + "/b c.txt", encoding: .utf8) == "outside")
    }

    @Test func quarantinedFilesAreOfferedAndOnlyTheirContentsAreCopied() async throws {
        let site = try await LocalSite(), source = site.project + "/download"
        let attribute = "com.apple.quarantine", flag = Data("0081;00000000;Test;".utf8)
        let contents = Data("downloaded bytes".utf8)
        try contents.write(to: URL(filePath: source))
        let status = flag.withUnsafeBytes { bytes in
            setxattr(source, attribute, bytes.baseAddress, bytes.count, 0, 0)
        }
        try #require(status == 0)
        let survey = try await site.survey()
        try #require(survey.preview.files.map(\.path) == ["download"])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        let destination = tree.path + "/download"
        #expect(try Data(contentsOf: URL(filePath: destination)) == contents)
        #expect(getxattr(source, attribute, nil, 0, 0, 0) > 0)
        let result = getxattr(destination, attribute, nil, 0, 0, 0)
        let reason = errno
        #expect(result == -1 && reason == ENOATTR)
    }

    @Test func branchAvailabilityAndUnsafeGitStates() async throws {
        var site = try await LocalSite()
        let original = site.plan.start
        try await site.disk.run(site.project, "branch", "free")
        for start in [
            WorktreePlan.Start.existing(branch: "free"), .new(branch: "new", from: .branch("free")),
            .new(branch: "new", from: .commit(try await site.disk.run(site.project, "rev-parse", "HEAD"))),
        ] {
            site.plan.start = start
            #expect(try await site.inspect() == .blocked(.unavailable))
        }
        site.plan.start = original
        #expect(try await site.survey().preview.files.isEmpty)
        try site.put(".git/MERGE_HEAD")
        #expect(try await site.inspect() == .blocked(.operationUnderway))
        try FileManager.default.removeItem(atPath: site.project + "/.git/MERGE_HEAD")
        for flag in ["skip-worktree", "assume-unchanged"] {
            try await site.disk.run(site.project, "update-index", "--" + flag, "a.txt")
            #expect(try await site.inspect() == .blocked(.unsafeIndex))
            try await site.disk.run(site.project, "update-index", "--no-" + flag, "a.txt")
        }
        try site.put(".gitattributes", "a.txt filter=lfs\n")
        #expect(try await site.inspect() == .git(.needsPrograms))
        try await site.disk.run(site.project, "config", "remote.origin.promisor", "true")
        #expect(try await site.inspect() == .git(.filesMissing))
    }

    @Test func lateChangesInvalidateTheWholeSelectionBeforeWriting() async throws {
        let site = try await LocalSite()
        try site.put("a.txt", "123")
        for change in ["bytes", "inode", "ignore", "head", "link"] {
            let survey = try await site.survey()
            switch change {
            case "bytes": try site.put("a.txt", "321")
            case "inode": try Data("321".utf8).write(to: URL(filePath: site.project + "/a.txt"), options: .atomic)
            case "ignore": try site.put(".git/info/exclude", "a.txt\n")
            case "head": try await site.disk.run(site.project, "commit", "--allow-empty", "-m", "advance")
            default:
                try FileManager.default.removeItem(atPath: site.project + "/a.txt")
                try #require(symlink("run.sh", site.project + "/a.txt") == 0)
            }
            let result = await site.copy(survey)
            #expect(result.phase == .checking && result.problem == .reviewRequired)
            #expect(!isPresent(site.plan.folder))
            #expect(try await site.disk.branches(site.project) == ["main"])
            if change == "ignore" { try site.put(".git/info/exclude", "") }
        }
    }
}
