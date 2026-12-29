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
