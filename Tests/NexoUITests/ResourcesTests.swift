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

    @Test("missing, unsupported, damaged, or visually empty SVG resources fail the resource check")
    func damagedOrMissingIconsFailCheck() {
        func loader(overriding target: String, with data: Data?) -> (String) -> Data? {
            { file in
                if file == target { return data }
                guard let url = Resources.iconURL(file) else { return nil }
                return try? Data(contentsOf: url)
            }
        }

        let missing = Resources.check(iconLoader: loader(overriding: "codex-dark.svg", with: nil))
        #expect(missing == ["icon-codex-dark.svg: missing"])

        // The file ends in the middle of a tag.
        let cutSVG = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><path d="M1 1"#
        let damaged = Resources.check(iconLoader: loader(overriding: "Nexo.svg", with: Data(cutSVG.utf8)))
        #expect(damaged.count == 1 && damaged[0].hasPrefix("icon-Nexo.svg: invalid XML"))

        let unsupportedSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <circle cx="10" cy="10" r="5" fill="#000000"/>
        </svg>
        """
        let unsupported = Resources.check(iconLoader: loader(overriding: "claude-code-light.svg", with: Data(unsupportedSVG.utf8)))
        #expect(unsupported == ["icon-claude-code-light.svg: unsupported element <circle>"])

        // A valid path outside the viewBox produces a completely transparent image and must be rejected.
        let outsideViewBoxSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <path d="M30 30L40 30L40 40Z" fill="#000000"/>
        </svg>
        """
        let empty = Resources.check(iconLoader: loader(overriding: "codex-light.svg", with: Data(outsideViewBoxSVG.utf8)))
        #expect(empty == ["icon-codex-light.svg: empty"])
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

    @Test(arguments: DeskIcon.allCases)
    func `the icons of the window fit in their box, with the thickness of the line`(icon: DeskIcon) {
        let parts = icon.parts
        #expect(!parts.isEmpty)
        for part in parts {
            let half = (part.thickness ?? 0) / 2, drawn = part.path.boundingBoxOfPath.insetBy(dx: -half, dy: -half)
            #expect(drawn.width > 0 && drawn.height > 0 && CGRect(x: 0, y: 0, width: 24, height: 24).contains(drawn))
        }
    }

    @Test("icons fit in the box", arguments: Icon.allCases)
    func icons(icon: Icon) {
        let rect = CGRect(x: 5, y: 7, width: 40, height: 40)
        let box = icon.path(in: rect).boundingBoxOfPath
        // The minus is a single line, without height.
        #expect(max(box.width, box.height) > 0)
        #expect(rect.contains(box))
    }

    @Test func `a file is an upright sheet, unlike a folder`() {
        let box = Icon.file.path(in: CGRect(x: 0, y: 0, width: 20, height: 20)).boundingBoxOfPath
        #expect(box == CGRect(x: 4, y: 2, width: 12, height: 16))
    }

    @Test func `the X of a frame goes from 6.5 to 17.5 of a box of 24, as in the design`() {
        let size = Metrics.TerminalFrame.close
        let box = Icon.frameClose.path(in: CGRect(x: 0, y: 0, width: size, height: size)).boundingBoxOfPath
        for (side, expected) in [(box.minX, 6.5), (box.minY, 6.5), (box.maxX, 17.5), (box.maxY, 17.5)] as [(CGFloat, CGFloat)] {
            #expect(abs(side - expected * size / 24) < 0.01)
        }
    }
}
