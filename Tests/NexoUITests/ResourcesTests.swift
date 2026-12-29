import CoreGraphics
import Foundation
import NexoProtocol
import NexoTestSupport
import Testing
@testable import NexoUI

@Suite("Resources")
struct ResourcesTests {
    @Test("nothing is missing")
    func nothingMissing() {
        #expect(Resources.check().isEmpty)
    }

    @Test("a missing file has no address")
    func missing() {
        #expect(Resources.url("does-not-exist.ttf") == nil)
        #expect(Resources.iconURL("does-not-exist.svg") == nil)
    }

    @Test("missing or damaged SVG resources fail the resource check")
    func damagedOrMissingIconsFailCheck() {
        let missing = Resources.check { file in
            if file == "codex-dark.svg" { return nil }
            guard let url = Resources.iconURL(file) else { return nil }
            return try? Data(contentsOf: url)
        }
        #expect(missing == ["icon-codex-dark.svg"])

        let damaged = Resources.check { file in
            if file == "Nexo.svg" { return Data("<svg>broken".utf8) }
            guard let url = Resources.iconURL(file) else { return nil }
            return try? Data(contentsOf: url)
        }
        #expect(damaged == ["icon-Nexo.svg"])
    }

    /// Whoever starts it chooses its output, and the service takes the last program to use a socket for who is there.
    @Test("the check of the resources complains to nobody through a socket it was handed")
    @MainActor func inheritedSocket() async throws {
        // Without the fonts there is a lot to complain about.
        let app = TestFolder.new().appending(path: "Nexo.app/Contents/MacOS/Nexo")
        try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: #require(builtProgram("Nexo")), to: app)
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        defer { ends.forEach { close($0) } }

        let script = #"exec "$0" --check-resources 2>&3"#
        let nexo = try ChildProcess(URL(filePath: "/bin/bash"), ["-c", script, app.path], descriptors: [ends[1]])
        #expect(await waitUntil { nexo.exitCode() != nil })
        #expect(nexo.exitCode() == 1)
        #expect(ProcessToken(peerOf: ends[0])?.pid == getpid())
        var byte: UInt8 = 0
        #expect(recv(ends[0], &byte, 1, MSG_DONTWAIT) == -1)
    }

    @Test("icons fit in the box", arguments: Icon.allCases)
    func icons(icon: Icon) {
        let rect = CGRect(x: 5, y: 7, width: 40, height: 40)
        let box = icon.path(in: rect).boundingBoxOfPath
        // The minus is a single line, without height.
        #expect(max(box.width, box.height) > 0)
        #expect(rect.contains(box))
    }

    @Test func `the X of a frame goes from 3 to 11 of its 14 points, as in the design`() {
        let size = Metrics.TerminalFrame.close
        let box = Icon.frameClose.path(in: CGRect(x: 0, y: 0, width: size, height: size)).boundingBoxOfPath
        for (side, expected) in [(box.minX, 3), (box.minY, 3), (box.maxX, 11), (box.maxY, 11)] as [(CGFloat, CGFloat)] {
            #expect(abs(side - expected) < 0.01)
        }
    }
}
