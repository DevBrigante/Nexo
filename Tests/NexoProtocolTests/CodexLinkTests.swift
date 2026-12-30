import Foundation
@testable import NexoProtocol
import NexoTestSupport
import Testing

@Suite struct CodexLinkTests {
    @Test func `the requests of nexo codex are not mistaken for the ones of an agent`() throws {
        for request in [CodexRequest.open, .serve(name: "0123456789abcdef", server: 42), .giveUp(name: "0123456789abcdef")] {
            let frame = try AgentMessage.encode(request)
            #expect(AgentMessage.isOfCodex(frame) && AgentMessage.readCodexRequest(frame) == .success(request))
            guard case .failure = AgentMessage.readRequest(frame) else { Issue.record("read as of an agent"); continue }
        }
        #expect(!AgentMessage.isOfCodex(Frame(kind: .control, body: Data(#"{"version":28}"#.utf8))))
        #expect(!AgentMessage.isOfCodex(Frame(kind: .control, body: Data("codex".utf8))))
        for answer in [CodexAnswer.opened(name: "0123456789abcdef"), .done, .unchecked, .refused(.unrecognized)] {
            #expect(AgentMessage.readCodexAnswer(try AgentMessage.encode(answer)) == answer)
        }
    }

    @Test func `another version comes before what is asked`() throws {
        let other = try AgentMessage.encode(.open, version: protocolVersion + 1)
        #expect(AgentMessage.isOfCodex(other) && AgentMessage.readCodexRequest(other) == .failure(AgentFailure(.versionMismatch)))
        let unknown = Frame(kind: .control, body: Data(#"{"version":\#(protocolVersion),"codex":{"steal":{}}}"#.utf8))
        #expect(AgentMessage.isOfCodex(unknown) && AgentMessage.readCodexRequest(unknown) == .failure(AgentFailure(.invalidRequest)))
    }

    @Test func `the name of a server cannot lead anywhere else`() {
        let folder = URL(filePath: "/tmp/a", directoryHint: .isDirectory)
        for name in ["", "../../../../abcd", "0123456789ABCDEF", "0123456789abcde", "0123456789abcdef0", "0123456789abcd/."] {
            #expect(CodexSocket(folder: folder, name: name) == nil)
        }
        let name = CodexSocket.newName()
        #expect(CodexSocket(folder: folder, name: name)?.address == "unix:///tmp/a/\(name).sock" && name != CodexSocket.newName())
    }

    @Test func `only what is of this server is taken away`() throws {
        let folder = TestFolder.new("sockets"), files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let precious = folder.appending(path: "precious")
        try Data("x".utf8).write(to: precious)
        let link = try #require(CodexSocket(folder: folder, name: "0123456789abcdef"))
        let file = try #require(CodexSocket(folder: folder, name: "fedcba9876543210"))
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: precious.path)
        try Data("y".utf8).write(to: URL(filePath: file.path))
        // The link leads to something else, and the other one is no socket.
        #expect(link.find() == nil && file.find() == nil)
        #expect(Set(CodexSocket.all(in: folder).map(\.name)) == [link.name, file.name])
        link.clean()
        file.clean()
        #expect(CodexSocket.all(in: folder) == [file] && files.fileExists(atPath: precious.path))
    }
}
