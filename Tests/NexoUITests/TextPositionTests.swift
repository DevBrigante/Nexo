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
        let (above, below): (CGFloat, CGFloat) = isMono ? (1.005, 0.295) : (0.97, 0.25)
        return top + size * (1.25 + above - below) / 2
    }

    /// The same, for a text the design centers in a taller box.
    private func line(middle: CGFloat, _ size: CGFloat, isMono: Bool = false) -> CGFloat {
        line(middle - size * 1.25 / 2, size, isMono: isMono)
    }

    /// Outside centered controls the top of the line box falls on a whole point.
    private func alignedLine(middle: CGFloat, _ size: CGFloat, isMono: Bool = false) -> CGFloat {
        line((middle - size * 1.25 / 2).rounded(.down), size, isMono: isMono)
    }

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 0.5 }

    /// The lines that have something drawn in them, from the top.
    private func drawnLines(of label: TextLabel, pitch: CGFloat) throws -> [Bool] {
        let image = try #require(label.bitmapImageRepForCachingDisplay(in: label.bounds))
        label.cacheDisplay(in: label.bounds, to: image)
        let scale = CGFloat(image.pixelsHigh) / label.bounds.height
        return (0..<Int((label.bounds.height / pitch).rounded())).map { line in
            // Away from the edges of the line, where the letters of another one may get to.
            let rows = Int((CGFloat(line) + 0.4) * pitch * scale)..<Int((CGFloat(line) + 0.8) * pitch * scale)
            return rows.contains { y in
                (0..<image.pixelsWide).contains { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.5 }
            }
        }
    }

    @Test func `the text of a dialog shows all the lines it has room for`() throws {
        let programs = (1...4).map { RunningProgram(id: TerminalID(), program: "agente \($0)", folder: "/p/loja") }
        let dialog = DialogView(.question(.running(programs), home: "/p"), theme: .dark) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.window)
        dialog.layout()
        let note = try #require(dialog.note)
        #expect(try drawnLines(of: note, pitch: 20) == [true, true, true])
    }

    @Test func `the texts of the bars, the frame and the notice sit where the design has them`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        // The zoom is in the card of the map.
        scene.openMap()
        scene.canvas.show(notice: .shellFailedToOpen)
        scene.window.layoutIfNeeded()
        let notice = try #require(scene.canvas.notice), action = try #require(notice.button).label
        let frame = scene.shownFrame(frameView), percentage = scene.canvas.zoomControls.percentage.label
        func place(_ label: TextLabel) -> CGPoint {
            scene.canvas.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
        }
        for (name, label, expected) in [
            ("project", try #require(scene.canvas.workspaceStrip.openTab).name, alignedLine(middle: 34, 15)),
            ("worktree", scene.canvas.worktreeBar.name, alignedLine(middle: 34, 15)),
            ("scale", percentage, line(middle: scene.canvas.zoomControls.frame.midY, 15)),
            ("shell", frameView.name, line(middle: frame.minY + 28, 16)),
            // The footer starts 34 points above the end of the frame.
            ("folder", frameView.folder, line(middle: frame.maxY - 34 + 15, 12.5)),
            ("notice", notice.text, alignedLine(middle: 720, 15)), ("action", action, line(middle: 720, 14)),
        ] as [(String, TextLabel, CGFloat)] {
            #expect(isClose(place(label).y, expected), "\(name): \(place(label).y) of \(expected)")
        }
        // Between the two buttons of the zoom.
        #expect(place(percentage).x == 836)

        let area = AreaView(
            AreaDisplay(
                id: nil, title: "main", isDetached: false, folder: "", areaFrame: CGRect(x: 0, y: 32, width: 300, height: 200),
                isEmpty: false, isHighlighted: true
            ), theme: .light, showsEmptyContent: false
        )
        // The icon starts 12 points after the terminals do, and the name after it.
        #expect(isClose(area.titleLabel.baseline, line(middle: 11.5, 15)) && area.titleLabel.frame.minX == 36)

        let empty = AreaView(
            AreaDisplay(
                id: nil, title: "main", isDetached: false, folder: "~/a", areaFrame: CGRect(x: 0, y: 32, width: 510, height: 300),
                isEmpty: true, isHighlighted: true
            ), theme: .light, showsEmptyContent: true
        )
        // Inside the area, with the path a little above its middle.
        #expect(isClose(empty.titleLabel.baseline, line(middle: CanvasMetrics.areaLabel + 23.5, 15)))
        #expect(empty.titleLabel.frame.minX == 44)
        #expect(isClose(empty.pathLabel.baseline, line(middle: CanvasMetrics.areaLabel + 133, 13, isMono: true)))
    }

    @Test func `the tags have the size and the text of the design`() {
        // The right edge of the area is at 700, and its bottom at 400.
        let area = CGRect(x: 200, y: 200, width: 500, height: 200), window = CGRect(origin: .zero, size: Metrics.window)
        for (text, metrics, height, margin) in [
            ("428 × 405", .size, 28, 13), ("Mínimo · 120 × 110", .size, 28, 13), ("2 terminais", .count, 30, 14),
        ] as [(String, Metrics.Tag, CGFloat, CGFloat)] {
            let tag = TagView(theme: .light)
            tag.show(text, as: metrics, below: area, in: window)
            tag.layout()
            #expect(tag.frame.minY == 412 && tag.frame.height == height, "\(text)")
            #expect(tag.frame.width == tag.text.naturalWidth + margin * 2, "\(text)")
            // The size is in the middle, and the count near the end.
            let place = height == 28 ? tag.frame.midX - 450 : tag.frame.maxX - 683
            #expect(abs(place) <= 1, "\(tag.frame)")
            #expect(isClose(tag.text.baseline, line(middle: height / 2, 13)), "\(text)")
        }
    }

    @Test func `the texts of a project that is coming back sit where the design has them`() {
        let loading = LoadingView(project: "app-pedidos", progress: 0.5, theme: .light)
        loading.frame = CGRect(origin: .zero, size: Metrics.window)
        loading.layout()
        #expect(isClose(loading.title.baseline, line(middle: 354, 23)))
        #expect(isClose(loading.subtitle.baseline, line(middle: 424, 15)))
    }

    @Test func `the hint of an empty canvas starts where the design has it, and fits in the smallest window`() {
        for hint in [EmptyCanvasView.GitHint.noGit, .noCommits] {
            let view = EmptyCanvasView(theme: .light)
            view.show(name: "biblioteca", folder: "/tmp/biblioteca", home: "/tmp", gitHint: hint)
            view.frame = CGRect(origin: .zero, size: Metrics.window)
            view.layout()
            #expect(view.hint.frame.midX == 560 && isClose(view.hint.baseline, line(middle: 474, 16)), "\(view.hint.frame)")
            #expect(isClose(view.title.baseline, line(middle: 390, 30)))
            #expect(isClose(view.path.baseline, line(middle: 426, 13.5, isMono: true)))
            #expect(isClose(view.footnote.baseline, line(middle: 503, 15)))

            view.frame.size = Metrics.minWindow
            view.layout()
            #expect(view.bounds.contains(view.hint.frame) && view.hint.frame.width >= view.hint.naturalWidth)
        }
    }

    @Test func `the first recent row, the button without results and the keys of the search sit where the design has them`() async throws {
        typealias P = Metrics.SearchPanel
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
        /// What takes a click, from the top down. Everything counts from the corner of the card.
        func buttons() -> [CGRect] {
            func areas(_ view: NSView) -> [ClickArea] {
                view.subviews.flatMap { view in (view as? ClickArea).map { [$0] } ?? areas(view) }
            }
            scene.window.layoutIfNeeded()
            let card = panel.cardFrame
            return areas(panel).map { panel.convert($0.bounds, from: $0).offsetBy(dx: -card.minX, dy: -card.minY) }
                .sorted { $0.minY < $1.minY }
        }
        func isRow(_ area: CGRect, top: CGFloat) -> Bool {
            isClose(area.minX, 14) && isClose(area.minY, top) && isClose(area.width, 612) && isClose(area.height, 60)
        }
        /// The key that closes is the last thing in the card, in the line of the other keys, and what takes its click is taller
        /// than that line. Alone, it starts where the keys start.
        func checkClose(_ state: String, height: CGFloat, isAlone: Bool) throws {
            let close = try #require(buttons().last)
            #expect(panel.cardFrame.height == height, "\(state): \(panel.cardFrame.height)")
            #expect(isClose(close.midY, height - 28) && isClose(close.height, P.closeHit), "\(state): \(close)")
            #expect(close.width >= P.closeHit && (isAlone ? isClose(close.minX, 22) : close.minX > 22), "\(state): \(close)")
            #expect(close.maxX < 640 - 14 && close.maxY < height, "\(state): \(close)")
        }
        // The card is 640 wide, in the middle of a window of 1120, and 126 from its top.
        try #require(await waitUntil { buttons().count == 2 })
        #expect(panel.cardFrame.origin == CGPoint(x: 240, y: 126) && panel.cardFrame.width == 640)
        // Below the field and "Itens recentes".
        #expect(isRow(buttons()[0], top: 114), "\(buttons())")
        try checkClose("recent", height: 226, isAlone: false)

        model.query = "reembolso"
        try #require(await waitUntil { buttons().count == 2 && buttons()[0].height == Metrics.Button.smallHeight })
        // Below the title and the text, as far from the side as they are.
        let clear = buttons()[0]
        #expect(isClose(clear.minX, 32) && isClose(clear.minY, 165), "\(clear)")
        try checkClose("no results", height: 271, isAlone: true)

        model.items = (0..<3).map { index in
            SearchItem(
                target: .worktree("path:/wt/\(index)"), kind: .worktree, icon: .symbol(.branch), title: "reembolso-\(index)",
                subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: nil, action: .area(UUID())
            )
        }
        model.query = "reembolso-"
        try #require(await waitUntil { buttons().count == 4 })
        for (index, top) in [80, 140, 200].enumerated() { #expect(isRow(buttons()[index], top: CGFloat(top)), "\(buttons())") }
        try checkClose("results", height: 312, isAlone: false)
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
            for (text, x, middle, size) in texts {
                guard let label = labels(card).first(where: { $0.text == text }) else {
                    Issue.record("no \(text)")
                    continue
                }
                let place = card.convert(CGPoint(x: label.frame.minX, y: label.baseline), from: label.superview)
                #expect(place.x == x && isClose(place.y, alignedLine(middle: middle, size)), "\(text): \(place) of \(middle)")
            }
        }
        var state = WorktreeFormState(base: "main", folder: "~/worktrees/app-pedidos/exportar")
        state.files.count = .ready(3, source: "main, em ~/app-pedidos")
        form.show(state)
        expect([
            ("Nova worktree", 28, 42.5, 23), ("Partir de", 29, 88.5, 13.5), ("main", 47, 125, 14), ("Nova branch", 29, 171.5, 13.5),
            ("Usar existente", 440, 171.5, 13.5), ("Pasta de destino", 29, 254.5, 13.5),
            ("O terminal pode ser criado na área depois.", 29, 348, 13.5), ("Arquivos locais", 29, 431.5, 15),
            ("Incluir alterações sem commit", 58, 472, 15),
            ("3 arquivos de main, em ~/app-pedidos", 58, 496, 13.5),
            ("Ficam de fora arquivos de ambiente, credenciais,", 29, 528.5, 13.5), ("caches e saídas de build.", 29, 550.5, 13.5),
        ], in: form.card)
        #expect(form.card.frame == CGRect(x: 281, y: 36, width: 558, height: 709), "\(form.card.frame)")
        #expect(form.existingButton.frame.maxX == 529 && form.existingButton.frame.maxX == form.branch.frame.maxX)
        #expect(form.confirmButton.frame.maxX == 529 && form.backButton.frame.maxX == form.confirmButton.frame.minX - 10)
        #expect(form.confirmButton.frame.minY == 636 && form.confirmButton.frame.height == 42 && form.line.frame.minY == 598)
        state.files.choice = .on(count: 2)
        state.problem = FieldProblem(.folderOccupied)
        form.show(state)
        expect([
            ("2 de 3 arquivos de main, em ~/app-pedidos", 58, 496, 13.5),
            ("Escolha uma pasta vazia ou um caminho novo.", 29, 348, 13.5),
        ], in: form.card)
        #expect(form.filesAction.frame.maxX == 529 && form.filesAction.frame.minX > form.filesDetail.frame.maxX)
        state.files.choice = .off
        state.problem = FieldProblem(.blankName)
        form.show(state)
        expect([
            ("Usar existente", 440, 171.5, 13.5), ("Dê um nome à nova branch.", 29, 247, 13.5),
            ("Pasta de destino", 29, 278.5, 13.5),
            // What comes after the fields stays where it is.
            ("Arquivos locais", 29, 431.5, 15),
        ], in: form.card)
        state.problem = FieldProblem(.branchMissing)
        form.show(state)
        // The name of the field and what is beside it go down together.
        expect([("Nova branch", 29, 195.5, 13.5), ("Usar existente", 440, 195.5, 13.5)], in: form.card)

        let list = BranchListView(theme: .light) { _ in }
        list.frame = CGRect(origin: .zero, size: Metrics.window)
        list.show(BranchListState(footer: .warning("Todas as branches estão em uso."), confirm: "Nova branch"))
        expect([("Usar branch existente", 28, 42.5, 23), ("Todas as branches estão em uso.", 28, 138, 13.5)], in: list.card)
        // As tall as what it has.
        #expect(list.card.frame.size == CGSize(width: 487, height: 236) && list.confirmButton.frame.minY == 166)

        let files = LocalFilesView(theme: .light) { _ in }
        files.frame = CGRect(origin: .zero, size: Metrics.window)
        let chosen = LocalFile(id: UUID(), path: "Sources/App.swift", size: 1)
        files.show(LocalFilesState(source: "main", target: "feat/exportar", content: .files(LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "feat/exportar", files: [chosen], hasProtected: true, hasIgnored: true
        )), picked: [chosen.id]))
        expect([
            ("Alterações locais", 28, 42.5, 23), ("Excluídos da cópia", 28, 205, 15),
            ("Credenciais, variáveis de ambiente e caches", 28, 237, 15), ("Outros arquivos ignorados pelo Git", 28, 265, 15),
            ("1 de 1 arquivo selecionado", 28, 301, 13.5),
        ], in: files.card)
        #expect(files.route.text == "main   →   feat/exportar" && files.route.frame.minX == 28)
        #expect(isClose(files.route.baseline, alignedLine(middle: 91, 13.5, isMono: true)))
        #expect(files.card.frame == CGRect(x: 273, y: 191, width: 575, height: 399), "\(files.card.frame)")
        #expect(files.confirmButton.frame.maxX == 547 && files.backButton.frame.maxX == files.confirmButton.frame.minX - 10)
        #expect(files.backButton.frame.minY == 329 && files.line.frame.minY == 172 && files.hosting.frame.minY == 114)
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
        let isIcon = { (color: ColorValue) in color.r < 170 }, isBar = { (color: ColorValue) in color.r < 235 }
        let isArrow = { (color: ColorValue) in color.r < 139 }, isCode = { (color: ColorValue) in color.r < 162 }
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
                // Of a page, with lines of 2.5.
                CGRect(x: 4.75, y: 2.67, width: 10.92, height: 14.66)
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
            #expect(modal.card.frame == CGRect(x: 60, y: 70, width: 1000, height: 640))
            let source = try position("feat/filtros", expected: line(middle: 149, 15))
            let destination = try position("main", expected: line(middle: 149, 15))
            let sourceWidth = try #require(labels(modal.card).first { $0.text == "feat/filtros" }).naturalWidth
            #expect(source.x == 88 && isClose(destination.x, source.x + sourceWidth + 41))
            let action = state.isSingleBinary ? modal.revealButton : modal.integrateButton
            #expect(action.label.text == (state.isSingleBinary ? "Ver arquivo" : "Integrar em main"))
            #expect(modal.backButton.label.text == "Fechar")
            // Each as wide as its text.
            var end: CGFloat = 1032
            for button in [action, modal.backButton] {
                let place = modal.convert(button.bounds, from: button)
                #expect(place.maxX == end && place.minY == 640 && place.height == 42 && place.width == button.label.naturalWidth + 38)
                #expect(isClose(modal.convert(CGPoint(x: 0, y: button.label.baseline), from: button).y, line(middle: 661, 15)))
                end = place.minX - 10
            }
            var image = try scene.screenshot(pixelsPerPoint: pixels)
            func expect(_ name: String, in area: CGRect, at expected: CGRect, where matches: (ColorValue) -> Bool) throws {
                let found = try place(in: area, image, where: matches)
                #expect(isClose(found, expected), "\(name) at \(found), expected \(expected)")
            }
            // 12 points from each name.
            try expect(
                "arrow", in: CGRect(x: destination.x - 38, y: 133, width: 34, height: 32),
                at: icon(destination.x - 29, 140.5, size: 17, strokes: CGRect(x: 3, y: 4, width: 14, height: 12)), where: isArrow
            )
            if state.showsFileList {
                for (text, size, isMono) in [("+24", 13, true), ("−8", 13, true), ("em 2 arquivos", 15, false)] as [(String, CGFloat, Bool)] {
                    _ = try position(text, expected: line(middle: 149, size, isMono: isMono))
                }
                let counted = try #require(labels(modal.card).first { $0.text == "em 2 arquivos" })
                #expect(isClose(modal.convert(counted.bounds, from: counted).maxX, 1032))
                #expect(try position(note, expected: line(middle: 661, 13.5)).x == 88)

                // The files have 240, and 18 are before what changed.
                let code = CGRect(x: 340, y: 210, width: 710, height: 100), first = CGRect(x: 346, y: 227, width: 686, height: 30)
                let second = first.offsetBy(dx: 0, dy: 30)
                try #require(await waitUntil {
                    guard let shown = try? scene.screenshot(pixelsPerPoint: pixels) else { return false }
                    image = shown
                    return image.color(Int(second.midX) * pixels, Int(second.midY) * pixels).isClose(tokens.diffRemovedBackground)
                })
                try expect("second line", in: code, at: second) { $0.isClose(tokens.diffRemovedBackground) }
                let letter = NSAttributedString(string: "H", attributes: [.font: Fonts.comparedLine])
                let edge = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(letter), .useGlyphPathBounds).minX
                let letters = try place(in: first, image, where: isCode)
                #expect(isClose(letters.minX, 366 + edge), "code starts at \(letters.minX), expected \(366 + edge)")
                let codeLine = line(middle: first.midY, 13.5, isMono: true)
                #expect(isClose(letters.maxY, codeLine), "code sits at \(letters.maxY), expected \(codeLine)")
            } else {
                _ = try position(title, expected: line(middle: 354, 21))
                _ = try position(subtitle, expected: line(middle: 393, 15))
                try expect(
                    "icon", in: CGRect(x: 523, y: 258, width: 74, height: 68), at: icon(540, 272, size: 40, strokes: strokes),
                    where: isIcon
                )
                if content == .loading {
                    try expect(
                        "bar", in: CGRect(x: 350, y: 431, width: 420, height: 30),
                        at: CGRect(x: 364.5, y: 444, width: 391, height: 4),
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
        #expect(notice.frame.minY == 694 && notice.frame.height == 52 && notice.text.frame.minX == 49)
        #expect(isClose(notice.frame.minY + notice.text.baseline, alignedLine(middle: 720, 15)))
        #expect(isClose(notice.frame.minY + action.label.baseline, line(middle: 720, 14)))
        #expect(notice.tint == Tokens.of(.light).success && action.label.font == Fonts.inter(14, weight: 600))

        let dialog = DialogView(.branchChanged("main"), theme: .light) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.window)
        dialog.layoutSubtreeIfNeeded()
        let card = dialog.card.frame
        #expect(card == CGRect(x: 291, y: 289, width: 539, height: 203))
        #expect(card.minX + dialog.title.frame.minX == 319 && card.minY + dialog.title.frame.minY == 317)
        #expect(card.minX + dialog.text.frame.minX == 319 && card.minY + dialog.text.frame.minY == 353)
        #expect(card.minX + dialog.secondary.frame.minX == 319 && card.minY + dialog.secondary.frame.minY == 382)
        #expect(dialog.buttons.map { $0.frame.offsetBy(dx: card.minX, dy: card.minY) } == [
            CGRect(x: 447, y: 422, width: 121, height: 42), CGRect(x: 578, y: 422, width: 224, height: 42),
        ])
        #expect(dialog.buttons.allSatisfy { isClose(card.minY + $0.frame.minY + $0.label.baseline, line(middle: 443, 15)) })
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
        /// `x` is where it starts, or ends when it `isAtEnd`.
        func expect(_ button: ActionButton, _ text: String, x: CGFloat, y: CGFloat, isAtEnd: Bool = false) {
            let place = view.convert(button.bounds, from: button)
            #expect(button.label.text == text && isClose(isAtEnd ? place.maxX : place.minX, x) && isClose(place.minY, y), "\(text): \(place)")
            #expect(place.height == 42 && isClose(place.width, button.label.naturalWidth + 38), "\(text): \(place)")
            #expect(isClose(view.convert(CGPoint(x: 0, y: button.label.baseline), from: button).y, line(middle: place.midY, 15)))
        }
        /// The two at the end of the card.
        func expectFooter() {
            expect(view.confirmButton, "Continuar", x: 1032, y: 640, isAtEnd: true)
            expect(view.backButton, "Abortar", x: view.card.frame.minX + view.confirmButton.frame.minX - 10, y: 640, isAtEnd: true)
        }
        func expectRows(_ rows: [(String, String?, ColorValue)]) throws {
            let first = CGRect(x: 346, y: 227, width: 686, height: 30)
            #expect(view.lines.rows.count == rows.count)
            for (index, (text, sign, background)) in rows.enumerated() {
                let row = try #require(view.lines.table.view(atColumn: 0, row: index, makeIfNecessary: true) as? CodeLine)
                row.layoutSubtreeIfNeeded()
                let expected = first.offsetBy(dx: 0, dy: first.height * CGFloat(index))
                #expect(isClose(view.convert(row.bounds, from: row), expected), "\(text)")
                let baseline = view.convert(CGPoint(x: row.label.frame.minX, y: row.label.baseline), from: row)
                // The names of the branches have the letters of a text, and the lines start after the place of the sign.
                let isName = view.lines.rows[index].isHeading
                #expect(isClose(baseline.x, isName ? 366 : 382), "\(text)")
                #expect(isClose(baseline.y, line(middle: expected.midY, isName ? 15 : 13.5, isMono: !isName)), "\(text)")
                #expect(row.label.text == text && row.label.color == tokens.text.ns)
                #expect(view.lines.rows[index].background(tokens) == background && row.sign.isHidden == (sign == nil), "\(text)")
                guard let sign else { continue }
                #expect(row.sign.text == sign && row.sign.color == (sign == "+" ? tokens.success : tokens.error).ns)
                #expect(isClose(view.convert(row.sign.bounds, from: row.sign).minX, 366))
            }
        }

        let card = view.card
        #expect(card.frame == CGRect(x: 60, y: 70, width: 1000, height: 640))
        try await expect("Resolver conflito", x: 88, baseline: line(middle: 112.5, 23), font: Fonts.inter(23, weight: 600), color: tokens.text)
        try await expect("feat/filtros", x: 88, baseline: line(middle: 149, 15), font: Fonts.strongControl, color: tokens.text)
        func expectCounter(_ text: String, _ color: ColorValue) async throws {
            try #require(await waitUntil {
                scene.window.layoutIfNeeded()
                return labels(view.card).contains { $0.text == text && !$0.frame.isEmpty }
            }, "no \(text)")
            let label = try #require(labels(view.card).first { $0.text == text })
            #expect(label.font == Fonts.control && label.color == color.ns)
            #expect(isClose(view.convert(label.bounds, from: label).maxX, 1032))
        }
        try await expectCounter("1 conflito pendente", tokens.error)
        try await expect("src/pedidos/Lista.tsx", x: 366, baseline: line(middle: 204, 14), font: Fonts.comparedPath, color: tokens.secondary)
        // What the person does comes right after the lines.
        var end: CGFloat { view.card.frame.minY + view.lines.frame.maxY }
        #expect(view.lines.frame.height >= 150 && end < 420)
        try await expect(
            "Escolha uma versão para revisar o resultado.", x: 366, baseline: line(middle: end + 30, 15), font: Fonts.inter(15, weight: 400),
            color: tokens.secondary
        )
        expect(view.targetButton, "Usar main", x: 366, y: end + 54)
        expect(view.sourceButton, "Usar feat/filtros", x: 60 + view.targetButton.frame.maxX + 10, y: end + 54)
        expectFooter()
        let context = tokens.diffContextBackground, minus = WorktreePresentation.minusSign
        try expectRows([
            ("main", nil, context), (target, minus, tokens.diffRemovedBackground), ("", nil, context),
            ("feat/filtros", nil, context), (source, "+", tokens.diffAddedBackground),
        ])

        state.choices[file.pathBytes] = .source
        view.show(state)
        try await expectCounter("1 de 1 resolvido", tokens.success)
        expect(view.reviewButton, "Rever as versões", x: 366, y: end + 20)
        expectFooter()
        #expect(view.lines.rows.allSatisfy { [.kept, .chosen].contains($0.style) })
        let kept = tokens.previewKeptBackground
        try expectRows([
            ("function Lista() {", nil, kept), ("  const [params] = useSearchParams()", nil, kept),
            (source, "+", tokens.previewChosenBackground), ("  return <Pedidos status={status} />", nil, kept), ("}", nil, kept),
        ])
    }

    @Test func `the questions that end a conflict sit where the designs have them`() {
        // The top of the title, of the text and of what is below it.
        for (content, card, x, tops, buttons) in [
            (
                .abortIntegration, CGRect(x: 291, y: 289, width: 539, height: 203), 319, (317, 353, 382),
                [CGRect(x: 447, y: 422, width: 121, height: 42), CGRect(x: 578, y: 422, width: 224, height: 42)]
            ),
            (
                .resolved(source: "feat/filtros", target: "main"), CGRect(x: 319, y: 279, width: 482, height: 223), 347,
                (307, 343, 372),
                [CGRect(x: 472, y: 432, width: 103, height: 42), CGRect(x: 585, y: 432, width: 188, height: 42)]
            ),
        ] as [(DialogContent, CGRect, CGFloat, (CGFloat, CGFloat, CGFloat), [CGRect])] {
            let dialog = DialogView(content, theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.window)
            dialog.layoutSubtreeIfNeeded()
            #expect(dialog.card.frame == card, "\(content.title)")
            for (label, x, top, size) in [
                (dialog.title, x, tops.0, 23), (dialog.text, x, tops.1, 15), (dialog.secondary, x, tops.2, 15),
            ] as [(TextLabel, CGFloat, CGFloat, CGFloat)] {
                #expect(isClose(card.minX + label.frame.minX, x), "\(label.text)")
                #expect(isClose(card.minY + label.baseline, line(top, size)), "\(label.text)")
            }
            #expect(dialog.buttons.map { $0.frame.offsetBy(dx: card.minX, dy: card.minY) } == buttons, "\(content.title)")
        }
        // The names are as light as the last lines.
        let resolved = DialogView(.resolved(source: "feat/filtros", target: "main"), theme: .light) { _ in }
        #expect(resolved.text.text == "feat/filtros → main" && resolved.text.font == Fonts.inter(15, weight: 400))
        #expect(resolved.secondary.linePitch == 20)
    }

    @Test func `the questions about a worktree sit where the design has them, with a lighter first line`() {
        let folder = "/casa/worktrees/app-pedidos/exportar"
        for (problem, card, text, secondary, buttons, weight) in [
            (.gitBusy, CGRect(x: 291, y: 289, width: 539, height: 203), 353, 382, [447, 578], 500),
            (.noSpace, CGRect(x: 291, y: 289, width: 539, height: 203), 353, 382, [447, 578], 500),
            (.folderOccupied, CGRect(x: 319, y: 279, width: 482, height: 223), 343, 372, [472, 585], 400),
        ] as [(WorktreeProblem, CGRect, CGFloat, CGFloat, [CGFloat], CGFloat)] {
            let dialog = DialogView(.notCreated(problem, folder: folder, home: "/casa", leavesWorktree: true), theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.window)
            dialog.layout()
            #expect(dialog.card.frame == card, "\(dialog.card.frame)")
            #expect(card.minY + dialog.text.frame.minY == text && card.minY + dialog.secondary.frame.minY == secondary)
            #expect(dialog.buttons.map { $0.frame.minX + card.minX } == buttons)
            #expect(dialog.title.font == Fonts.inter(23, weight: 600) && dialog.text.font == Fonts.inter(15, weight: weight))
            #expect(dialog.secondary.font == Fonts.inter(15, weight: 400))
            #expect(isClose(dialog.secondary.frame.width, problem == .folderOccupied ? 344 : 483))
        }
    }

    /// Only what is drawn tells where AppKit puts the second line.
    @Test func `both lines about a folder with something in it sit where the design has them`() throws {
        let scene = Scene(), scale = 4
        scene.window.scale = CGFloat(scale)
        let dialog = DialogView(.notCreated(.folderOccupied, folder: "/casa/a", home: "/casa"), theme: .light) { _ in }
        scene.canvas.show(dialog: dialog)
        var image = try scene.screenshot(pixelsPerPoint: scale)
        #expect(dialog.card.frame.minY + dialog.secondary.frame.minY == 372)
        // "…Escolha outro" and "caminho…sobrescrevê-los.". One word more in the first would take it to 695.
        for (top, expected) in [(372, 631.5), (392, 659.75)] as [(Int, CGFloat)] {
            let last = (347 * scale..<770 * scale).last { x in
                ((top * scale)..<((top + 20) * scale)).contains { image.color(x, $0).r < 176 }
            }
            let end = CGFloat(try #require(last) + 1) / CGFloat(scale)
            // AppKit and the browser do not measure a text exactly the same.
            #expect(abs(end - expected) <= 4, "\(end) of \(expected)")
        }

        // One word for each line, in letters that end where the line does.
        dialog.secondary.text = Array(repeating: String(repeating: "H", count: 25), count: 2).joined(separator: " ")
        image = try scene.screenshot(pixelsPerPoint: scale)
        // AppKit rounds the line height up before adding the fractional spacing between lines.
        let font = Fonts.inter(15, weight: 400)
        let natural = font.ascender - font.descender + font.leading
        let pitch = natural.rounded(.up) + (20 - natural)
        let first = 372 + font.ascender.rounded(.up)
        for (index, top) in [372, 392].enumerated() {
            let last = ((top * scale)..<((top + 20) * scale)).last { y in
                (347 * scale..<383 * scale).contains { image.color($0, y).r < 176 }
            }
            let end = CGFloat(try #require(last) + 1) / CGFloat(scale)
            let expected = first + CGFloat(index) * pitch
            #expect(isClose(end, expected), "\(end) of \(expected)")
        }
    }

    @Test func `the arrow of a field is where the design has it`() throws {
        let form = WorktreeFormView(theme: .light, clipboard: FakeClipboard()) { _ in }
        form.frame = CGRect(origin: .zero, size: Metrics.window)
        form.layout()
        form.folder.layout()
        let button = try #require(form.folder.button)
        // 18 × 18, from 777 on the screen and 13 below the top of the field.
        #expect(form.card.frame.minX + form.folder.frame.minX + button.frame.midX == 786 && button.frame.midY == 22)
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
        let top = line(middle: CanvasMetrics.areaLabel + 23.5, 15), middle = CanvasMetrics.areaLabel + 167
        #expect(isClose(area.titleLabel.baseline, top) && isClose(area.originLabel.baseline, top))
        #expect(isClose(area.statusLabel.baseline, line(middle: middle + 22, 15)))
        #expect(isClose(area.pathLabel.baseline, line(middle: middle + 49, 13, isMono: true)))
        #expect(area.statusLabel.frame.minX == 24 && area.statusLabel.frame.width == 512)
    }

    @Test(arguments: [1, 2])
    func `the letters are drawn on their line, and on whole pixels`(scale: Int) throws {
        let scene = Scene(), label = TextLabel("HHH", font: Fonts.alertText, color: .black)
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
