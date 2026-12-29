import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

@Suite(.serialized, .timeLimit(.minutes(3))) struct LocalConversionTests {
    @Test(arguments: ["eol=crlf", "core.autocrlf", "ident", "working-tree-encoding=UTF-16LE"])
    func convertedCheckoutsUseGitStatusAndDiskBytes(conversion: String) async throws {
        let site = try await LocalSite(), disk = site.disk, project = site.project
        if conversion == "core.autocrlf" {
            try await disk.run(project, "config", conversion, "true")
        } else {
            try site.put(".gitattributes", "*.sample \(conversion)\n")
        }
        let encoding: String.Encoding = conversion.hasPrefix("working-tree") ? .utf16LittleEndian : .utf8
        let original = try #require("$Id$\nhello\n".data(using: encoding))
        let paths = ["a.sample", "b.sample", "clean.sample"]
        for path in paths { try original.write(to: URL(filePath: project + "/" + path)) }
        try await disk.run(project, "add", "-A")
        try await disk.run(project, "commit", "-m", "conversion")
        for path in paths { try FileManager.default.removeItem(atPath: project + "/" + path) }
        try await disk.run(project, "checkout", "--", ".")
        let index = URL(filePath: project + "/.git/index"), before = try Data(contentsOf: index)
        #expect(try await site.survey().preview.files.isEmpty)
        for path in paths.prefix(2) {
            let file = URL(filePath: project + "/" + path)
            let bytes = try Data(contentsOf: file)
            #expect(bytes != Data("$Id$\nhello\n".utf8))
            let text = try #require(String(data: bytes, encoding: encoding))
            let changed = try #require(text.replacingOccurrences(of: "hello", with: "edited").data(using: encoding))
            try changed.write(to: file)
        }
        let survey = try await site.survey()
        #expect(survey.preview.files.map(\.path) == ["a.sample", "b.sample"])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(try Data(contentsOf: index) == before)
        for path in paths {
            let contents = try Data(contentsOf: URL(filePath: project + "/" + path))
            #expect(try Data(contentsOf: URL(filePath: tree.path + "/" + path)) == contents)
        }
        let status = try await disk.run(project, "status", "--porcelain=v1", "--no-renames", "--ignore-submodules=all")
        #expect(status == " M a.sample\n M b.sample")
        #expect(try await disk.run(tree.path, "status", "--porcelain=v1", "--no-renames", "--ignore-submodules=all") == status)
        #expect(try await disk.run(tree.path, "diff", "--cached", "--name-only").isEmpty)
        #expect(await disk.worktrees(project).last?.creation == .done)
    }

    @Test(arguments: ["eol=crlf", "eol=lf", "ident", "core.autocrlf"], [false, true])
    func anUnnormalizedBlobDoesNotBlockSelectedChanges(conversion: String, selectSolution: Bool) async throws {
        let site = try await LocalSite(), disk = site.disk, project = site.project
        let solution = "first\r\nsecond\r\n"
        try site.put("z.sln", solution)
        try await disk.run(project, "add", "z.sln")
        try await disk.run(project, "commit", "-m", "before normalization")

        var attributes = "*.sln text eol=crlf\n"
        if conversion == "core.autocrlf" {
            try await disk.run(project, "config", conversion, "true")
        } else {
            attributes += "*.sample \(conversion)\n"
        }
        try site.put(".gitattributes", attributes)
        let names = [" leading.sample", "src/b c.sample"]
        for name in names { try site.put(name, "$Id$\nbase\n") }
        try await disk.run(project, "add", ".gitattributes", names[0], names[1])
        try await disk.run(project, "commit", "-m", "enable conversions")
        for name in names { try FileManager.default.removeItem(atPath: project + "/" + name) }
        try await disk.run(project, "checkout", "--", names[0], names[1])
        for name in names {
            let base = try String(contentsOfFile: project + "/" + name, encoding: .utf8)
            try site.put(name, base.replacingOccurrences(of: "base", with: "edited"))
        }
        try site.put("z.sln", "local\r\n")
        let survey = try await site.survey()
        #expect(survey.preview.files.map(\.path) == names + ["z.sln"])
        let ids = survey.preview.files.filter { selectSolution || $0.path != "z.sln" }.map(\.id)
        let count = disk.base + "/batches"
        let git = try disk.git(at: "cat-file --batch", "echo batch >> '\(count)'")
        let result = await site.maker(git).createWithFiles(site.plan, survey, ids)
        guard case .created(let tree) = result.outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: count, encoding: .utf8) == "batch\n")
        for name in names {
            let source = try Data(contentsOf: URL(filePath: project + "/" + name))
            #expect(try Data(contentsOf: URL(filePath: tree.path + "/" + name)) == source)
        }
        let expected = selectSolution ? "local\r\n" : solution
        #expect(try Data(contentsOf: URL(filePath: tree.path + "/z.sln")) == Data(expected.utf8))
        let status = try await disk.run(tree.path, "status", "--porcelain=v1", "--ignore-submodules=all", "--", "z.sln")
        #expect(status == " M z.sln")
        #expect(try await disk.run(tree.path, "diff", "--cached", "--name-only").isEmpty)
        #expect(await disk.worktrees(project).last?.creation == .done)
    }

    @Test func aLargeCheckoutDoesNotCountAgainstLocalChanges() async throws {
        let site = try await LocalSite()
        try site.put("large", "")
        let file = try FileHandle(forWritingTo: URL(filePath: site.project + "/large"))
        try file.truncate(atOffset: UInt64(LocalFilesPreview.fileLimit + 1))
        try file.close()
        try await site.disk.run(site.project, "add", "large")
        try await site.disk.run(site.project, "commit", "-m", "large base")
        try site.put("small")
        #expect(try await site.survey().preview.files.map(\.path) == ["small"])
        try site.put("large", "short")
        let survey = try await site.survey()
        #expect(survey.preview.files.map(\.path) == ["large", "small"])
        guard case .created(let tree) = await site.copy(survey).outcome else { throw NexoError.invalidResponse }
        #expect(try String(contentsOfFile: tree.path + "/large", encoding: .utf8) == "short")
    }
}
