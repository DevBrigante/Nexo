import AppKit
import NexoCanvas
import NexoProtocol
import Testing
@testable import NexoUI

/// The numbers are the ones of the design, for a canvas of 1120 × 780.
@MainActor
@Suite("Text positions")
struct TextPositionTests {
    init() { Fonts.register() }

    /// Where the letters sit in a text of the design. `top` is the one of its box, which is 1.25 times as tall as the letter.
    private func line(_ top: CGFloat, _ size: CGFloat, isMono: Bool = false) -> CGFloat {
        let (above, below): (CGFloat, CGFloat) = isMono ? (1.02, 0.3) : (0.96875, 0.2412)
        return top + size * (1.25 + above - below) / 2
    }

    /// The same, for a text the design centers in a taller box.
    private func line(middle: CGFloat, _ size: CGFloat, isMono: Bool = false) -> CGFloat {
        line(middle - size * 1.25 / 2, size, isMono: isMono)
    }

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 0.5 }

    @Test func `the texts of the bars, the frame and the notice sit where the design has them`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.canvas.show(notice: .shellFailedToOpen)
        scene.window.layoutIfNeeded()
        let notice = try #require(scene.canvas.notice), action = try #require(notice.button).label
        let frame = scene.shownFrame(frameView), percentage = scene.canvas.zoomControls.percentage.label
        func place(_ label: TextLabel) -> CGPoint {
            scene.canvas.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
        }
        for (name, label, expected) in [
            ("project", scene.canvas.workspaceBar.name, line(22, 13)), ("worktree", scene.canvas.worktreeBar.name, line(736, 13)),
            ("scale", percentage, line(736, 13)), ("shell", frameView.name, line(frame.minY + 8, 14)),
            // The footer of the design starts 26 points above the end of the frame.
            ("folder", frameView.folder, line(frame.maxY - 26 + 5, 11, isMono: true)),
            ("notice", notice.text, line(668, 13)), ("action", action, line(668, 13)),
        ] as [(String, TextLabel, CGFloat)] {
            #expect(isClose(place(label).y, expected), "\(name): \(place(label).y) of \(expected)")
        }
        #expect(place(percentage).x == 984)

        let area = AreaView(
            AreaDisplay(
                id: nil, title: "main", isDetached: false, folder: "", areaFrame: CGRect(x: 0, y: 32, width: 300, height: 200),
                isEmpty: false, isHighlighted: true
            ), theme: .light, showsEmptyContent: false
        )
        #expect(isClose(area.titleLabel.baseline, line(0, 14)))

        let empty = AreaView(
            AreaDisplay(
                id: nil, title: "main", isDetached: false, folder: "~/a", areaFrame: CGRect(x: 0, y: 32, width: 510, height: 300),
                isEmpty: true, isHighlighted: true
            ), theme: .light, showsEmptyContent: true
        )
        // The path is in a box of 21 points, 168 below the dashed line.
        #expect(isClose(empty.pathLabel.baseline, line(middle: CanvasMetrics.areaLabel + 178.5, 14, isMono: true)))
    }

    @Test func `the tags have the size and the text of the design`() {
        // The right edge of the area is at 700, and its bottom at 400.
        let area = CGRect(x: 200, y: 200, width: 500, height: 200), window = CGRect(origin: .zero, size: Metrics.window)
        for (text, metrics, expected, middle, isMono) in [
            ("428 × 405", .size, CGRect(x: 600, y: 414, width: 104, height: 25), 13, true),
            ("Mínimo · 120 × 110", .minimumSize, CGRect(x: 526, y: 414, width: 178, height: 26), 13, true),
            ("2 terminais", .count, CGRect(x: 570, y: 409, width: 130, height: 28), 15, false),
        ] as [(String, Metrics.Tag, CGRect, CGFloat, Bool)] {
            let tag = TagView(font: isMono ? Fonts.sizeTag : Fonts.lassoCount, theme: .light)
            tag.show(text, as: metrics, below: area, in: window)
            tag.layout()
            #expect(tag.frame.minY == expected.minY && tag.frame.height == expected.height, "\(text)")
            // AppKit and the browser do not measure a text exactly the same.
            #expect(abs(tag.frame.maxX - expected.maxX) <= 1 && abs(tag.frame.width - expected.width) <= 4, "\(tag.frame)")
            #expect(isClose(tag.text.baseline, line(middle: middle, isMono ? 12 : 13, isMono: isMono)), "\(text)")
        }
    }

    @Test func `the texts of a project that is coming back sit where the design has them`() {
        let loading = LoadingView(project: "app-pedidos", progress: 0.5, theme: .light)
        loading.frame = CGRect(origin: .zero, size: Metrics.window)
        loading.layout()
        #expect(isClose(loading.title.baseline, line(middle: 335.5, 19)))
        #expect(isClose(loading.subtitle.baseline, line(middle: 434.5, 14)))
    }

    @Test func `the hint of an empty canvas starts where the design has it, and fits in the smallest window`() {
        for (hint, middle, size) in [(.noGit, 575, 13), (.noCommits, 559.5, 14)] as [(EmptyCanvasView.GitHint, CGFloat, CGFloat)] {
            let view = EmptyCanvasView(theme: .light)
            view.show(name: "biblioteca", folder: "/tmp/biblioteca", home: "/tmp", gitHint: hint)
            view.frame = CGRect(origin: .zero, size: Metrics.window)
            view.layout()
            #expect(view.hint.frame.minX == 397 && isClose(view.hint.baseline, line(460, 14)), "\(view.hint.frame), \(view.hint.baseline)")
            #expect(isClose(view.title.baseline, line(middle: 362.5, 27)))
            #expect(isClose(view.path.baseline, line(middle: 403.5, 14, isMono: true)))
            #expect(isClose(view.footnote.baseline, line(middle: middle, size)))

            view.frame.size = Metrics.minWindow
            view.layout()
            #expect(view.bounds.contains(view.hint.frame) && view.hint.frame.width >= view.hint.naturalWidth)
        }
    }

    @Test(arguments: [1, 2])
    func `the letters are drawn on their line, and on whole pixels`(scale: Int) throws {
        let scene = Scene(), label = TextLabel("HHH", font: Fonts.frameTitle, color: .black)
        scene.window.scale = CGFloat(scale)
        scene.canvas.addSubview(label)
        label.place(x: 300, midY: 317, width: 60)
        let image = try scene.screenshot(pixelsPerPoint: scale)
        func hasInk(_ y: Int, darkerThan limit: UInt8) -> Bool {
            (300 * scale..<345 * scale).contains { image.color($0, y).r < limit }
        }
        let last = try #require((300 * scale..<335 * scale).last { hasInk($0, darkerThan: 100) })
        let end = CGFloat(last + 1) / CGFloat(scale)
        #expect(isClose(end, label.baseline) && isClose(label.baseline, line(308, 14)), "\(end) of \(label.baseline)")
        // Not even a light trace below them. The lines of the grid are much lighter than this.
        #expect(!hasInk(last + 1, darkerThan: 200))
    }
}
