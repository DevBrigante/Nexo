import AppKit
import CoreText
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

    @Test func `the first recent row, the button without results and the legend of the search sit where the design has them`() async throws {
        let scene = Scene()
        let recent = SearchItem(
            target: .worktree("path:/wt/filtros"), kind: .worktree, icon: .symbol(.branch), title: "feat/filtros",
            subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: nil, action: .area(UUID())
        )
        let model = SearchPanelModel(
            theme: .light, projectName: "app-pedidos", items: [], recentItems: [recent], onOpen: { _ in }, onClose: {}
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        let background = Tokens.of(.light).dialogBackground
        /// Where something is drawn below the hint, in this column.
        func top(_ x: Int) async throws -> Int? {
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            let screenshot = try scene.screenshot(panel)
            try #require(screenshot.color(x, 325).isClose(background))
            return (325..<430).first { !screenshot.color(x, $0).isClose(background) }
        }
        /// The middle of what is drawn of the legend, against the same text in its place of the design. That is the same with
        /// recent items, with results and without them, when it only tells how to close.
        func checkLegend(_ state: String, _ legend: String = "↑ ↓  Navegar       ↵  Abrir       Esc  Fechar") throws {
            let text = NSAttributedString(string: legend, attributes: [.font: Fonts.rowSubtitle])
            let letters = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(text), .useGlyphPathBounds)
            let screenshot = try scene.screenshot(panel)
            let drawn = (442..<482).filter { y in (308..<620).contains { !screenshot.color($0, y).isClose(background) } }
            let first = try #require(drawn.first), last = try #require(drawn.last)
            let middle = CGFloat(first + last + 1) / 2, expected = line(449, 12) - letters.midY
            #expect(abs(middle - expected) <= 1.5, "\(state): \(middle) of \(expected)")
            // Nothing more is drawn after the last letter.
            let columns = (308..<820).filter { x in (first...last).contains { !screenshot.color(x, $0).isClose(background) } }
            let end = CGFloat(try #require(columns.last) + 1), expectedEnd = 308 + letters.maxX
            #expect(abs(end - expectedEnd) <= 2, "\(state): \(end) of \(expectedEnd)")
        }
        // Between the text of the row and its arrow.
        try #require(await waitUntil { (try? await top(700)) != nil })
        let row = try #require(try await top(700))
        #expect(abs(CGFloat(row) - 334) <= 1.5, "\(row)")
        try checkLegend("recent")
        #expect(panel.cardFrame.height == Metrics.SearchPanel.minHeight)

        model.query = "reembolso"
        try #require(await waitUntil { (try? await top(700)) == nil })
        // Between the edge of the button and its text.
        let button = try #require(try await top(325))
        #expect(abs(CGFloat(button) - 353.5) <= 1.5, "\(button)")
        #expect(panel.cardFrame.height == Metrics.SearchPanel.minHeight)
        try checkLegend("no results", "Esc  Fechar")

        model.items = (0..<3).map { index in
            SearchItem(
                target: .worktree("path:/wt/\(index)"), kind: .worktree, icon: .symbol(.branch), title: "reembolso-\(index)",
                subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: nil, action: .area(UUID())
            )
        }
        model.query = "reembolso-"
        // The first row, which is selected, now covers a place that was empty.
        try #require(await waitUntil { (try? scene.screenshot(panel).color(700, 300).isClose(background)) == false })
        #expect(panel.cardFrame.height == Metrics.SearchPanel.minHeight)
        try checkLegend("results")
    }

    /// Everything counts from the top of the card.
    @Test func `the texts of the form of a worktree and of the list of the branches sit where the design has them`() {
        let form = WorktreeFormView(theme: .light, clipboard: FakeClipboard()) { _ in }
        form.frame = CGRect(origin: .zero, size: Metrics.window)
        func expect(_ texts: [(String, CGFloat, CGFloat, CGFloat)], in card: NSView) {
            card.superview?.layoutSubtreeIfNeeded()
            func labels(_ view: NSView) -> [TextLabel] {
                view.subviews.filter { !$0.isHidden }.flatMap { view in (view as? TextLabel).map { [$0] } ?? labels(view) }
            }
            for (text, x, top, size) in texts {
                guard let label = labels(card).first(where: { $0.text == text }) else {
                    Issue.record("no \(text)")
                    continue
                }
                let place = card.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
                #expect(place.x == x && isClose(place.y, line(top, size)), "\(text): \(place) of \(line(top, size))")
            }
        }
        var state = WorktreeFormState(base: "main", folder: "~/worktrees/app-pedidos/exportar")
        state.files.count = .ready(3, source: "main, em ~/app-pedidos")
        form.show(state)
        expect([
            ("Nova worktree", 22, 18, 18), ("Partir de", 26, 77, 13), ("main", 37, 108, 14), ("Nova branch", 26, 150, 13),
            ("Usar existente", 313, 148, 13), ("Pasta de destino", 26, 223, 13),
            ("O terminal pode ser criado na área depois.", 26, 305, 13), ("Arquivos locais", 26, 377, 14),
            ("Incluir alterações sem commit", 52, 412, 14),
            ("3 arquivos de main, em ~/app-pedidos", 52, 434, 13),
            ("Ficam de fora arquivos de ambiente, credenciais,", 26, 463, 13), ("caches e saídas de build.", 26, 483, 13),
        ], in: form.card)
        #expect(form.card.frame == CGRect(x: 307, y: 64, width: 506, height: 645), "\(form.card.frame)")
        #expect(form.card.frame.minX + form.confirmButton.frame.minX == 599 && form.card.frame.minX + form.backButton.frame.minX == 486)
        state.files.choice = .on(count: 2)
        state.problem = FieldProblem(.folderOccupied)
        form.show(state)
        expect([("2 de 3 arquivos de main, em ~/app-pedidos", 52, 434, 13)], in: form.card)
        #expect(form.filesAction.frame.maxX == 477 && form.filesAction.frame.minX > form.filesDetail.frame.maxX)
        state.files.choice = .off
        state.problem = FieldProblem(.blankName)
        form.show(state)
        expect([
            ("Usar existente", 313, 148, 13), ("Dê um nome à nova branch.", 26, 235, 13), ("Pasta de destino", 26, 264, 13),
            // What comes after the fields stays where it is.
            ("Arquivos locais", 26, 377, 14),
        ], in: form.card)
        state.problem = FieldProblem(.branchMissing)
        form.show(state)
        // The name of the field and what is beside it go down together.
        expect([("Nova branch", 26, 191, 13), ("Usar existente", 313, 189, 13)], in: form.card)

        let list = BranchListView(theme: .light) { _ in }
        list.frame = CGRect(origin: .zero, size: Metrics.window)
        list.show(BranchListState(footer: .warning("Todas as branches estão em uso."), confirm: "Nova branch"))
        expect([("Usar branch existente", 22, 18, 18), ("Todas as branches estão em uso.", 25, 297, 13)], in: list.card)

        let files = LocalFilesView(theme: .light) { _ in }
        files.frame = CGRect(origin: .zero, size: Metrics.window)
        let chosen = LocalFile(id: UUID(), path: "Sources/App.swift", size: 1)
        files.show(LocalFilesState(source: "main", target: "feat/exportar", content: .files(LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "feat/exportar", files: [chosen], hasProtected: true, hasIgnored: true
        )), picked: [chosen.id]))
        expect([
            ("Alterações locais", 22, 18, 18), ("Excluídos da cópia", 25, 315, 14),
            ("Credenciais, variáveis de ambiente e caches", 25, 351, 14), ("Outros arquivos ignorados pelo Git", 25, 384, 14),
            ("1 de 1 arquivo selecionado", 25, 458, 13),
        ], in: files.card)
        #expect(files.route.text == "main   →   feat/exportar" && files.route.frame.minX == 25)
        #expect(isClose(files.route.baseline, line(82, 14, isMono: true)))
        #expect(files.card.frame == CGRect(x: 299, y: 90, width: 522, height: 591), "\(files.card.frame)")
        #expect(files.backButton.frame.minX == 173 && files.confirmButton.frame.minX == 305)
        #expect(files.backButton.frame.minY == 517 && files.line.frame.minY == 283 && files.hosting.frame.minY == 127)
    }

    /// What `strokes` in the 20 × 20 box of an icon covers in the design, where the lines are 1.5 points wide.
    private func icon(_ x: CGFloat, _ y: CGFloat, size: CGFloat, strokes: CGRect) -> CGRect {
        let scale = CGAffineTransform(translationX: x, y: y).scaledBy(x: size / 20, y: size / 20)
        return strokes.applying(scale).insetBy(dx: -0.75, dy: -0.75)
    }

    /// The smallest rectangle with everything that matches in `area`, in points.
    private func place(
        in area: CGRect, _ image: NSBitmapImageRep, where matches: (ColorValue) -> Bool
    ) throws -> CGRect {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        var found = CGRect.null
        for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
            for x in Int(area.minX * scale)..<Int(area.maxX * scale) where matches(image.color(x, y)) {
                found = found.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        try #require(!found.isNull, "nothing in \(area)")
        return found.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        isClose(a.minX, b.minX) && isClose(a.minY, b.minY) && isClose(a.maxX, b.maxX) && isClose(a.maxY, b.maxY)
    }

    @Test func `the comparison header, state messages and destination note sit on their design lines`() async throws {
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: "a", targetCommit: "b", mergeBase: "b", sourceStatus: .clean
        )
        let binary = DiffFile(path: "logo.png", change: .modified, kind: .binary, oldBytes: 32_768, newBytes: 41_984)
        // Letters that end where the line does.
        let text = DiffFile(path: "src/pedidos/Lista.tsx", change: .modified, kind: .text, hunks: [
            DiffHunk(header: "HHHH", lines: [DiffLine(kind: .removed, text: "HHHH")]),
        ])
        let single = WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 1, files: [binary])
        let diff = WorktreeDiff(header: header, addedLines: 24, removedLines: 8, totalFiles: 2, files: [text, binary])
        let scene = Scene(), tokens = Tokens.of(.light), pixels = 4
        scene.window.scale = CGFloat(pixels)
        // Half way from the color of an icon, of the bar or of the code to what is behind counts as drawn.
        let isIcon = { (color: ColorValue) in color.r < 176 }, isBar = { (color: ColorValue) in color.r < 235 }
        let isCode = { (color: ColorValue) in color.r < 138 }
        func labels(_ view: NSView) -> [TextLabel] {
            view.subviews.filter { !$0.isHidden }.flatMap { child in
                (child as? TextLabel).map { [$0] } ?? labels(child)
            }
        }
        // The last one is what the lines of the icon cover in its box.
        for (content, title, subtitle, strokes) in [
            (
                .loading, "Comparando com main…", "Lendo as alterações da worktree.",
                CGRect(x: 2, y: 2, width: 16, height: 16)
            ),
            (
                .identical(header), "A mesma versão nas duas branches", "Não há alterações para integrar.",
                CGRect(x: 4, y: 5, width: 12, height: 9)
            ),
            (
                .diff(single, selectedIndex: 0), "logo.png   ·   32 KB → 41 KB", "A comparação em texto não está disponível.",
                CGRect(x: 2, y: 4, width: 16, height: 13)
            ),
            (.diff(diff, selectedIndex: 0), "", "", .zero),
        ] as [(WorktreeCompareState.Content, String, String, CGRect)] {
            let state = WorktreeCompareState(sourceBranch: "feat/filtros", targetBranch: "main", content: content)
            let modal = WorktreeCompareView(state: state, theme: .light) { _ in }
            scene.canvas.show(dialog: modal)
            let note = "O destino é main. A worktree será mantida."
            try #require(await waitUntil {
                scene.window.layoutIfNeeded()
                return labels(modal.card).contains { $0.text == (state.showsFileList ? note : subtitle) && !$0.frame.isEmpty }
            })
            func position(_ text: String, expected: CGFloat) throws -> CGPoint {
                let label = try #require(labels(modal.card).first { $0.text == text })
                let point = modal.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
                #expect(isClose(point.y, expected), "\(text) at \(point.y), expected \(expected)")
                return point
            }
            let source = try position("feat/filtros", expected: line(177, 15))
            let destination = try position("main", expected: line(177, 15))
            #expect(source.x == 145 && abs(destination.x - 296) <= 2)
            let action = state.isSingleBinary ? modal.revealButton : modal.integrateButton
            for (button, title, place) in [
                (modal.backButton, "Fechar", CGRect(x: 639, y: 607, width: 140, height: 32)),
                (action, state.isSingleBinary ? "Ver arquivo" : "Integrar em main", CGRect(x: 792, y: 607, width: 183, height: 32)),
            ] {
                #expect(button.label.text == title && modal.convert(button.bounds, from: button) == place, "\(title)")
                #expect(isClose(modal.convert(CGPoint(x: 0, y: button.label.baseline), from: button).y, line(middle: 623, 13)))
            }
            var image = try scene.screenshot(pixelsPerPoint: pixels)
            func expect(_ name: String, in area: CGRect, at expected: CGRect, where matches: (ColorValue) -> Bool) throws {
                let found = try place(in: area, image, where: matches)
                #expect(isClose(found, expected), "\(name) at \(found), expected \(expected)")
            }
            // From 260 to the target at 296. AppKit and the browser do not measure the name before it exactly the same.
            try expect(
                "arrow", in: CGRect(x: destination.x - 42, y: 170, width: 38, height: 32),
                at: icon(destination.x - 36, 177, size: 18, strokes: CGRect(x: 3, y: 4, width: 14, height: 12)), where: isIcon
            )
            if state.showsFileList {
                let summary = try position("+24  −8   em 2 arquivos", expected: line(178, 13))
                let message = try position(note, expected: line(523, 14))
                #expect(summary.x == 759 && message.x == 380)

                let code = CGRect(x: 357, y: 250, width: 640, height: 90), first = CGRect(x: 367, y: 267, width: 621, height: 30)
                try #require(await waitUntil {
                    guard let shown = try? scene.screenshot(pixelsPerPoint: pixels) else { return false }
                    image = shown
                    return image.color(Int(first.midX) * pixels, Int(first.midY) * pixels).isClose(tokens.diffContextBackground)
                })
                try expect("first line", in: code, at: first) { $0.isClose(tokens.diffContextBackground) }
                try expect("second line", in: code, at: first.offsetBy(dx: 0, dy: 30)) { $0.isClose(tokens.diffRemovedBackground) }
                let letter = NSAttributedString(string: "H", attributes: [.font: Fonts.diffCode])
                let edge = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(letter), .useGlyphPathBounds).minX
                let letters = try place(in: first, image, where: isCode)
                #expect(isClose(letters.minX, 381 + edge), "code starts at \(letters.minX), expected \(381 + edge)")
                let codeLine = line(273, 13, isMono: true)
                #expect(isClose(letters.maxY, codeLine), "code sits at \(letters.maxY), expected \(codeLine)")

                // Between the two horizontal lines.
                try expect(
                    "line beside the files", in: CGRect(x: 350, y: 210, width: 10, height: 376),
                    at: CGRect(x: 355, y: 210, width: 1, height: 374)
                ) { $0.isClose(tokens.frameBorder) }
            } else {
                _ = try position(title, expected: line(middle: 373.5, 18))
                _ = try position(subtitle, expected: line(middle: 417.5, 14))
                try expect(
                    "icon", in: CGRect(x: 520, y: 280, width: 74, height: 70), at: icon(537, 294, size: 39, strokes: strokes),
                    where: isIcon
                )
                if content == .loading {
                    try expect(
                        "bar", in: CGRect(x: 360, y: 465, width: 400, height: 30), at: CGRect(x: 382, y: 478, width: 355, height: 4),
                        where: isBar
                    )
                }
            }
        }
    }

    @Test func `the merged notice and changed branch dialog match the integration designs`() throws {
        let request = WorktreeCompareRequest(
            project: "/project", sourcePath: "/worktree", sourceBranch: "feat/filtros", targetBranch: "main"
        )
        let notice = NoticeView(.merged(request), theme: .light) {}
        notice.place(in: CGRect(origin: .zero, size: Metrics.window))
        notice.layoutSubtreeIfNeeded()
        let action = try #require(notice.button)
        #expect(isClose(notice.frame.minX, 365.2) && notice.frame.minY == 654)
        #expect(isClose(notice.frame.width, 389.6) && notice.frame.height == 46)
        #expect(isClose(notice.frame.minX + notice.text.frame.minX, 382.2))
        #expect(isClose(notice.frame.minY + notice.text.baseline, line(668, 13)))
        let actionX = notice.frame.minX + action.frame.midX - action.label.naturalWidth / 2
        #expect(isClose(actionX, 668.8) && isClose(notice.frame.minY + action.label.baseline, line(668, 13)))
        #expect(notice.text.color == Tokens.of(.light).success.ns && action.label.font == Fonts.noticeAction)

        let dialog = DialogView(.branchChanged("main"), theme: .light) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.window)
        dialog.layoutSubtreeIfNeeded()
        let card = dialog.card.frame
        #expect(card == CGRect(x: 315, y: 251, width: 490, height: 258))
        #expect(card.minX + dialog.title.frame.minX == 337 && card.minY + dialog.title.frame.minY == 269)
        #expect(card.minX + dialog.text.frame.minX == 338 && card.minY + dialog.text.frame.minY == 337)
        #expect(card.minX + dialog.secondary.frame.minX == 338 && card.minY + dialog.secondary.frame.minY == 367)
        #expect(dialog.buttons.map { $0.frame.offsetBy(dx: card.minX, dy: card.minY) } == [
            CGRect(x: 454, y: 444, width: 110, height: 32), CGRect(x: 576, y: 444, width: 204, height: 32),
        ])
        #expect(dialog.buttons.allSatisfy { isClose(card.minY + $0.frame.minY + $0.label.baseline, line(middle: 460, 13)) })
    }

    @Test func `both sides of a conflict, and what a choice gives, sit where the designs have them`() async throws {
        let scene = Scene(), tokens = Tokens.of(.light)
        let target = "  const status = loja.filtro ?? ''", source = "  const status = params.get('status') ?? ''"
        let file = ConflictFile(path: "src/pedidos/Lista.tsx", kind: .contents)
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: "a", targetCommit: "b", mergeBase: "b", sourceStatus: .clean
        )
        let other = DiffFile(path: "test/Lista.test.tsx", change: .modified, kind: .text)
        var state = WorktreeConflictState(
            WorktreeCompareRequest(project: "/project", sourcePath: "/worktree", sourceBranch: "feat/filtros", targetBranch: "main"),
            conflicts: [file],
            diff: WorktreeDiff(header: header, addedLines: 0, removedLines: 0, totalFiles: 2, files: [other])
        )
        state.text = ConflictText(segments: [
            .common(["function Lista() {", "  const [params] = useSearchParams()"]),
            .conflict(target: [target], source: [source]),
            .common(["  return <Pedidos status={status} />", "}"]),
        ])
        let view = WorktreeConflictView(state: state, theme: .light) { _ in }
        scene.canvas.show(dialog: view)
        func labels(_ view: NSView) -> [TextLabel] {
            view.subviews.filter { !$0.isHidden }.flatMap { child in
                (child as? TextLabel).map { [$0] } ?? labels(child)
            }
        }
        func expect(_ text: String, x: CGFloat, baseline: CGFloat, font: NSFont, color: ColorValue) async throws {
            // SwiftUI may take a turn to have the new one.
            try #require(await waitUntil {
                scene.window.layoutIfNeeded()
                return labels(view.card).contains { $0.text == text && !$0.frame.isEmpty }
            }, "no \(text)")
            let label = try #require(labels(view.card).first { $0.text == text && $0.font == font }, "\(text) in another font")
            let point = view.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
            #expect(isClose(point.x, x) && isClose(point.y, baseline), "\(text) at \(point), expected \(x), \(baseline)")
            #expect(label.color == color.ns, "\(text)")
        }
        func expect(_ button: ActionButton, _ text: String, at place: CGRect) {
            #expect(button.label.text == text && view.convert(button.bounds, from: button) == place, "\(text)")
            #expect(isClose(view.convert(CGPoint(x: 0, y: button.label.baseline), from: button).y, line(middle: place.midY, 13)))
        }
        func expectRows(_ rows: [(String, ColorValue, ColorValue)], from first: CGRect, x: CGFloat, middle: CGFloat, size: CGFloat) throws {
            #expect(view.lines.rows.count == rows.count)
            for (index, (text, color, background)) in rows.enumerated() {
                let row = try #require(view.lines.table.view(atColumn: 0, row: index, makeIfNecessary: true) as? CodeLine)
                row.layoutSubtreeIfNeeded()
                let expected = first.offsetBy(dx: 0, dy: first.height * CGFloat(index))
                #expect(isClose(view.convert(row.bounds, from: row), expected), "\(text)")
                let baseline = view.convert(CGPoint(x: row.label.frame.minX, y: row.label.baseline), from: row)
                #expect(isClose(baseline.x, x) && isClose(baseline.y, line(expected.minY + middle, size, isMono: true)), "\(text)")
                #expect(row.label.text == text && row.label.color == color.ns && view.lines.rows[index].background(tokens) == background)
            }
        }

        let card = view.card
        #expect(card.frame == CGRect(x: 118, y: 97, width: 884, height: 565))
        try await expect("Resolver conflito", x: 140, baseline: line(115, 18), font: Fonts.formTitle, color: tokens.text)
        try await expect("feat/filtros", x: 145, baseline: line(177, 15), font: Fonts.diffBranches, color: tokens.text)
        try await expect("1 conflito pendente", x: 759, baseline: line(178, 13), font: Fonts.diffSummary, color: tokens.error)
        try await expect("src/pedidos/Lista.tsx", x: 380, baseline: line(232, 13, isMono: true), font: Fonts.diffCode, color: tokens.text)
        try await expect(
            "Escolha uma versão para revisar o resultado.", x: 380, baseline: line(447, 14), font: Fonts.secondaryText,
            color: tokens.secondary
        )
        let abort = CGRect(x: 639, y: 607, width: 140, height: 32), proceed = CGRect(x: 792, y: 607, width: 183, height: 32)
        expect(view.targetButton, "Usar main", at: CGRect(x: 380, y: 488, width: 132, height: 32))
        expect(view.sourceButton, "Usar feat/filtros", at: CGRect(x: 523, y: 488, width: 171, height: 32))
        expect(view.backButton, "Abortar", at: abort)
        expect(view.confirmButton, "Continuar", at: proceed)
        let context = tokens.diffContextBackground
        try expectRows([
            ("main", tokens.text, context), (target, tokens.error, tokens.diffRemovedBackground), ("", tokens.text, context),
            ("feat/filtros", tokens.text, context), (source, tokens.success, tokens.diffAddedBackground),
        ], from: CGRect(x: 367, y: 267, width: 621, height: 30), x: 381, middle: 6, size: 13)

        state.choices[file.pathBytes] = .source
        view.show(state)
        try await expect("1 de 1 resolvido", x: 759, baseline: line(178, 13), font: Fonts.diffSummary, color: tokens.success)
        expect(view.reviewButton, "Rever as versões", at: CGRect(x: 379, y: 496, width: 173, height: 32))
        expect(view.backButton, "Abortar", at: abort)
        expect(view.confirmButton, "Continuar", at: proceed)
        #expect(view.lines.rows.allSatisfy { [.kept, .chosen].contains($0.style) })
        let kept = tokens.previewKeptBackground
        try expectRows([
            ("function Lista() {", tokens.text, kept), ("  const [params] = useSearchParams()", tokens.text, kept),
            (source, tokens.text, tokens.previewChosenBackground), ("  return <Pedidos status={status} />", tokens.text, kept),
            ("}", tokens.text, kept),
        ], from: CGRect(x: 368, y: 272, width: 619, height: 31), x: 385, middle: 6, size: 14)
    }

    @Test func `the questions that end a conflict sit where the designs have them`() {
        // The top of the title, of the text and of what is below it.
        for (content, card, x, tops, buttons) in [
            (
                .abortIntegration, CGRect(x: 315, y: 251, width: 490, height: 258), 337, (269, 337, 367),
                [CGRect(x: 454, y: 444, width: 110, height: 32), CGRect(x: 576, y: 444, width: 204, height: 32)]
            ),
            (
                .resolved(source: "feat/filtros", target: "main"), CGRect(x: 341, y: 253, width: 438, height: 260), 363,
                (271, 330, 354),
                [CGRect(x: 483, y: 455, width: 94, height: 32), CGRect(x: 585, y: 455, width: 171, height: 32)]
            ),
        ] as [(DialogContent, CGRect, CGFloat, (CGFloat, CGFloat, CGFloat), [CGRect])] {
            let dialog = DialogView(content, theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.window)
            dialog.layoutSubtreeIfNeeded()
            #expect(dialog.card.frame == card, "\(content.title)")
            for (label, x, top, size) in [
                (dialog.title, x, tops.0, 18), (dialog.text, x + 1, tops.1, 14), (dialog.secondary, x + 1, tops.2, 14),
            ] as [(TextLabel, CGFloat, CGFloat, CGFloat)] {
                #expect(isClose(card.minX + label.frame.minX, x), "\(label.text)")
                #expect(isClose(card.minY + label.baseline, line(top, size)), "\(label.text)")
            }
            #expect(dialog.buttons.map { $0.frame.offsetBy(dx: card.minX, dy: card.minY) } == buttons, "\(content.title)")
        }
        // The last lines are 24 points apart, and the names are as light as they are.
        let resolved = DialogView(.resolved(source: "feat/filtros", target: "main"), theme: .light) { _ in }
        #expect(resolved.text.text == "feat/filtros → main" && resolved.text.font == Fonts.secondaryText)
        #expect(resolved.secondary.linePitch == 24)
    }

    @Test func `the questions about a worktree sit where the design has them, and are lighter than the others`() {
        let folder = "/casa/worktrees/app-pedidos/exportar"
        for (problem, card, text, secondary, buttons, weight) in [
            (.gitBusy, CGRect(x: 315, y: 251, width: 490, height: 258), 337, 367, [454, 576], 500),
            (.noSpace, CGRect(x: 315, y: 251, width: 490, height: 258), 337, 367, [454, 576], 500),
            (.folderOccupied, CGRect(x: 341, y: 253, width: 438, height: 260), 330, 354, [483, 585], 400),
        ] as [(WorktreeProblem, CGRect, CGFloat, CGFloat, [CGFloat], CGFloat)] {
            let dialog = DialogView(.notCreated(problem, folder: folder, home: "/casa", leavesWorktree: true), theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.window)
            dialog.layout()
            #expect(dialog.card.frame == card, "\(dialog.card.frame)")
            #expect(card.minY + dialog.text.frame.minY == text && card.minY + dialog.secondary.frame.minY == secondary)
            #expect(dialog.buttons.map { $0.frame.minX + card.minX } == buttons)
            #expect(dialog.title.font == Fonts.inter(18, weight: 400) && dialog.text.font == Fonts.inter(14, weight: weight))
            #expect(dialog.secondary.font == Fonts.inter(14, weight: 400))
            #expect(dialog.secondary.frame.width == (problem == .folderOccupied ? 321 : 444))
            #expect(dialog.buttons.allSatisfy { $0.label.font == Fonts.inter(13, weight: 400) })
        }
        let other = DialogView(.damagedLayout, theme: .light) { _ in }
        #expect(other.secondary.linePitch == nil && other.title.font == Fonts.dialogTitle)
        #expect(other.buttons.allSatisfy { $0.label.font == Fonts.button })
    }

    /// Only what is drawn tells where AppKit puts the second line.
    @Test func `both lines about a folder with something in it sit where the design has them`() throws {
        let scene = Scene(), scale = 4
        scene.window.scale = CGFloat(scale)
        let dialog = DialogView(.notCreated(.folderOccupied, folder: "/casa/a", home: "/casa"), theme: .light) { _ in }
        scene.canvas.show(dialog: dialog)
        var image = try scene.screenshot(pixelsPerPoint: scale)
        #expect(dialog.card.frame.minY + dialog.secondary.frame.minY == 354)
        // "…Escolha outro" and "caminho…sobrescrevê-los.". One word more in the first would take it to 703.
        for (top, expected) in [(354, 642), (378, 668)] as [(Int, CGFloat)] {
            let last = (364 * scale..<770 * scale).last { x in
                ((top * scale)..<((top + 20) * scale)).contains { image.color(x, $0).r < 176 }
            }
            let end = CGFloat(try #require(last) + 1) / CGFloat(scale)
            // AppKit and the browser do not measure a text exactly the same.
            #expect(abs(end - expected) <= 4, "\(end) of \(expected)")
        }

        // One word for each line, in letters that end where the line does.
        dialog.secondary.text = Array(repeating: String(repeating: "H", count: 25), count: 2).joined(separator: " ")
        image = try scene.screenshot(pixelsPerPoint: scale)
        // The box of each line, on the screen. Half way from the letters to the card counts as a letter.
        for top in [354, 378] {
            let last = ((top * scale)..<((top + 20) * scale)).last { y in
                (364 * scale..<400 * scale).contains { image.color($0, y).r < 176 }
            }
            let end = CGFloat(try #require(last) + 1) / CGFloat(scale)
            #expect(isClose(end, line(CGFloat(top), 14)), "\(end) of \(line(CGFloat(top), 14))")
        }
    }

    @Test func `the arrow of a field is where the design has it`() throws {
        let form = WorktreeFormView(theme: .light, clipboard: FakeClipboard()) { _ in }
        form.frame = CGRect(origin: .zero, size: Metrics.window)
        form.layout()
        form.folder.layout()
        let button = try #require(form.folder.button)
        // 18 × 18, from 757 on the screen and 9 below the top of the field.
        #expect(form.card.frame.minX + form.folder.frame.minX + button.frame.midX == 766 && button.frame.midY == 18)
        #expect(Metrics.WorktreeForm.icon == 18 && form.folder.bounds.contains(button.frame))
    }

    @Test func `the texts of an area whose worktree is being made sit where the design has them`() {
        let area = AreaView(
            AreaDisplay(
                id: nil, title: "feat/exportar", isDetached: false, folder: "~/a",
                areaFrame: CGRect(x: 0, y: 32, width: 560, height: 334), isEmpty: true, isHighlighted: true, origin: "main",
                isPreparing: true
            ), theme: .light, showsEmptyContent: true
        )
        #expect(isClose(area.titleLabel.baseline, line(0, 14)) && isClose(area.originLabel.baseline, line(1, 13)))
        #expect(isClose(area.pathLabel.baseline, line(middle: CanvasMetrics.areaLabel + 178.5, 14, isMono: true)))
        #expect(isClose(area.statusLabel.baseline, line(middle: CanvasMetrics.areaLabel + 232.5, 14)))
        #expect(area.statusLabel.frame.minX == 12 && area.statusLabel.frame.width == 536)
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
