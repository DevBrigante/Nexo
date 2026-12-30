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
        #expect(!AgentMessage.isOfCodex(Frame(kind: .control, body: Data(#"{"version":30}"#.utf8))))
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

    private static let hasSocket: Bool = {
        // On CI it is never skipped.
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
        let address = ServiceAddress(base: TestFolder.newForSocket())
        defer { try? FileManager.default.removeItem(at: address.base) }
        return !address.refusesSocket
    }()

    /// As when the terminal next to it starts a server with the name of this one, which the service refuses.
    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"))
    func `the socket of a server that is there is not taken away`() throws {
        let folder = TestFolder.new("sockets")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let socket = try #require(CodexSocket(folder: folder, name: CodexSocket.newName())), place = try #require(socket.place)
        // The one that all the Codex of this user share, and stays.
        mkdir(CodexSocket.sharedFolder, 0o700)
        defer { unlink(place) }
        let listener = try ServiceAddress(base: folder).startListening(at: URL(filePath: place))
        try FileManager.default.createSymbolicLink(atPath: socket.path, withDestinationPath: place)
        #expect(socket.find() == place)
        socket.clean()
        #expect(socket.find() == place)
        // Codex makes the link after the socket, and anyone may take it away.
        unlink(socket.path)
        socket.clean()
        #expect(access(place, F_OK) == 0)
        close(listener)
        socket.clean()
        #expect(CodexSocket.all(in: folder).isEmpty && access(place, F_OK) != 0)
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
