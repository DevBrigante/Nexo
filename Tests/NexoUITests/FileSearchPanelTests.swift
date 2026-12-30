import Foundation
import NexoCanvas
import NexoProtocol
import NexoTestSupport
import Testing
@testable import NexoUI

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct FileSearchPanelTests {
    private func makeModel(_ root: String, onOpen: @escaping (SearchItem.Action) -> Void = { _ in }) -> SearchPanelModel {
        let items = ["main", "main-extra"].map { name in
            SearchItem(
                target: .worktree(name), kind: .worktree, icon: .symbol(.branch), title: name,
                subtitleLeading: "Worktree", subtitleTrailing: "", searchableContext: nil, action: .area(UUID())
            )
        }
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: items, recentItems: [], onOpen: onOpen, onClose: {}
        )
        model.fileScope = .init(folder: root, name: "app", report: .noRepository)
        return model
    }

    @Test func appendFilesWithoutMovingSelection() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "main.md")
        try Data().write(to: file)
        var opened: [SearchItem.Action] = []
        let model = makeModel(folder.path) { opened.append($0) }
        model.fileScope = .init(folder: folder.path, name: "app", report: nil)
        model.query = "main"
        #expect(model.isLoadingFiles && model.results.map(\.title) == ["main", "main-extra"])
        model.moveSelection(delta: 1)
        model.fileScope = .init(folder: folder.path, name: "app", report: .noRepository)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.map(\.title) == ["main", "main-extra", "main.md"])
        #expect(model.selectedTarget == .worktree("main-extra") && model.confirmTitle == "Abrir")
        model.moveSelection(delta: 1)
        #expect(model.confirmTitle == "Mostrar no Finder")
        model.confirmSelection()
        #expect(await waitUntil { opened == [.file(file.path)] })
        model.clearSearch()
        #expect(model.results.isEmpty && model.displayedItems.isEmpty && model.confirmTitle == "Abrir")
    }

    @Test func scopeIgnoresOnlyChangesIrrelevantToFiles() {
        func scope(_ tree: Worktree) -> ProjectFileSearch.Scope {
            .init(folder: "/app", name: "app", report: .repository([tree], .complete))
        }
        var tree = Worktree(path: "/app", branch: "main", commit: "1111111")
        let main = scope(tree)
        tree.commit = "2222222"
        #expect(main == scope(tree))
        tree.branch = nil
        let detached = scope(tree)
        #expect(main != detached)
        tree.commit = "3333333"
        #expect(detached != scope(tree))
        tree.branch = "main"
        tree.folder = .missing
        #expect(main != scope(tree))
        tree.folder = .ready
        tree.creation = .underway
        #expect(main != scope(tree))
    }

    @Test func changedReportKeepsChosenFileThroughReplacement() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "report.txt")
        try Data().write(to: file)
        var opened: [SearchItem.Action] = []
        let model = makeModel(folder.path) { opened.append($0) }
        model.query = "report"
        try #require(await waitUntil { !model.isLoadingFiles })
        let chosen = try #require(model.selectedTarget)
        let scroll = model.scroll
        model.fileScope = .init(folder: folder.path, name: "updated", report: .noRepository)
        #expect(model.isLoadingFiles && model.selectedTarget == chosen && model.results.count == 1)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.first?.subtitleLeading == "updated")
        #expect(model.selectedTarget == chosen && model.scroll == scroll)
        model.confirmSelection()
        #expect(await waitUntil { opened == [.file(file.path)] })
    }

    @Test func typingKeepsOnlyMatchingFilesUntilTheNewAnswer() async throws {
        let folder = TestFolder.new(), source = folder.appending(path: "src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["first.md", "last.md"] { try Data().write(to: source.appending(path: name)) }
        let model = makeModel(folder.path)
        model.query = ".md"
        try #require(await waitUntil { !model.isLoadingFiles })
        try #require(model.results.count == 2)
        model.query = "SRC/last"
        #expect(model.isLoadingFiles && model.results.map(\.title) == ["last.md"])
        let target = try #require(model.selectedTarget)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.map(\.title) == ["last.md"] && model.selectedTarget == target)
        model.query = "absent"
        #expect(model.results.isEmpty && model.selectedTarget == nil)
        model.clearSearch()
        #expect(!model.isLoadingFiles)
    }

    @Test(arguments: [false, true])
    func newQueryRanksExactMatchesFirstAndHonorsExplicitSelection(chooseFile: Bool) async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["domain.swift", "main.swift"] { try Data().write(to: folder.appending(path: name)) }
        var opened: [SearchItem.Action] = []
        let model = makeModel(folder.path) { opened.append($0) }
        model.query = "domain.swift"
        try #require(await waitUntil { !model.isLoadingFiles })
        model.query = "main.swift"
        try #require(model.isLoadingFiles && model.results.map(\.title) == ["domain.swift"])
        if chooseFile { model.moveSelection(delta: 1) }
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.map(\.title) == ["main.swift", "domain.swift"])
        let expected = folder.appending(path: chooseFile ? "domain.swift" : "main.swift").path
        #expect(model.selectedTarget == .file(Data(expected.utf8)))
        model.confirmSelection()
        try #require(await waitUntil { !opened.isEmpty })
        #expect(opened == [.file(expected)])
    }

    @Test func sameQueryKeepsFileOrderEvenWhenABetterMatchAppears() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "domain.swift"))
        let model = makeModel(folder.path)
        model.query = "main.swift"
        try #require(await waitUntil { !model.isLoadingFiles })
        let choice = try #require(model.selectedTarget), scroll = model.scroll
        try Data().write(to: folder.appending(path: "main.swift"))
        model.fileScope = .init(folder: folder.path, name: "updated", report: .noRepository)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.map(\.title) == ["domain.swift", "main.swift"])
        #expect(model.selectedTarget == choice && model.scroll == scroll)
    }

    @Test func emptyIncompleteSearchKeepsTheUsualTextsAndAddsTheNotice() async throws {
        let model = makeModel(TestFolder.new().path)
        var announcements: [String] = []
        model.onAnnounce = { announcements.append($0) }
        model.query = "missing"
        try #require(await waitUntil { !model.isLoadingFiles })
        let notice = "Uma pasta não pôde ser lida. Pode faltar algum arquivo."
        #expect(model.results.isEmpty && model.fileNotice?.text == notice && model.fileNotice?.isWarning == true)
        #expect(model.noResultsTitle == "Nenhum resultado para “missing”")
        #expect(SearchPanelModel.noResultsHint == "Tente outro nome.")
        #expect(announcements == [model.loadingTitle, "Nenhum resultado. " + notice])
        // The card is as tall as what it says: the field, the title, the text, the button, the notice and the keys.
        #expect(model.emptyTitleLines == 1 && model.desiredHeight == 311)
        #expect(model.height(fitting: Metrics.SearchPanel.maxHeight) == 311)
    }

    @Test func legendOffersOnlyWhatTheRowsAllow() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "notes.md"))
        let model = makeModel(folder.path)
        // The key that closes is always there, and it is the button that closes.
        #expect(SearchPanelModel.closeLegend == "Esc  Fechar" && model.focusOrder.last == .close)
        #expect(model.legendKeys.isEmpty)
        model.query = "notes"
        #expect(model.isLoadingFiles && model.results.isEmpty && model.legendKeys.isEmpty)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.first?.icon == .symbol(.file))
        #expect(model.legendKeys == ["↑ ↓  Navegar", "↵  Mostrar no Finder"])
        model.query = "main"
        #expect(model.isLoadingFiles && model.legendKeys == ["↑ ↓  Navegar", "↵  Abrir"])
        model.query = "absent"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.legendKeys.isEmpty && model.focusOrder.last == .close)
    }

    @Test func theKeyThatClosesLooksLikeTheOthersUntilThePointerOrTheKeyboardGetsToIt() {
        for theme in Theme.allCases {
            let tokens = Tokens.of(theme)
            #expect(KeyButtonStyle.text(isUnderPointer: false, isFocused: false, tokens) == tokens.secondary)
            #expect(KeyButtonStyle.text(isUnderPointer: true, isFocused: false, tokens) == tokens.text)
            #expect(KeyButtonStyle.text(isUnderPointer: false, isFocused: true, tokens) == tokens.text)
            #expect(tokens.text != tokens.secondary)
        }
    }

    @Test(arguments: [
        (780, 126, 552), (690, 126, 552), (689, 125, 552), (632, 68, 552), (612, 48, 552), (611, 48, 551), (480, 48, 420), (40, 48, 0),
    ] as [(CGFloat, CGFloat, CGFloat)])
    func cardStaysBelowTheWindowButtonsAndAboveTheBottom(window: CGFloat, top: CGFloat, available: CGFloat) {
        let place = SearchPanelHostView.verticalPlace(in: window)
        #expect(place.top == top && place.available == available)
    }

    @Test func lowWindowHasTheCompactCardAndTheRowsThatFitInIt() {
        typealias P = Metrics.SearchPanel
        #expect(P.layout(windowHeight: 600) == .regular && P.layout(windowHeight: 599) == .compact)
        #expect(P.Layout.regular.width == 640 && P.Layout.regular.field == 56 && P.Layout.regular.row == 60)
        #expect(P.Layout.compact.width == 560 && P.Layout.compact.field == 46 && P.Layout.compact.row == 48)
        func items(_ count: Int) -> [SearchItem] {
            (0..<count).map { index in
                SearchItem(
                    target: .worktree("row-\(index)"), kind: .worktree, icon: .symbol(.branch), title: "row-\(index)",
                    subtitleLeading: "Worktree", subtitleTrailing: "", searchableContext: nil, action: .area(UUID())
                )
            }
        }
        let model = SearchPanelModel(theme: .light, projectName: "app", items: [], recentItems: [], onOpen: { _ in }, onClose: {})
        // What is left of 640 × 480 below the buttons of the window.
        let low = SearchPanelHostView.verticalPlace(in: Metrics.minWindow.height).available
        model.fit(.compact, width: P.Layout.compact.width)
        model.query = "row"
        // Six rows fit whole. With more, six and a half show.
        for (count, height) in [(1, 154), (6, 394), (7, 418), (40, 418)] as [(Int, CGFloat)] {
            model.items = items(count)
            #expect(model.height(fitting: low) == height, "\(count) rows")
        }
        // Under "Itens recentes" there is room for one less.
        model.query = ""
        for (count, height) in [(5, 375), (6, 399), (40, 399)] as [(Int, CGFloat)] {
            model.recentItems = items(count)
            #expect(model.height(fitting: low) == height, "\(count) recent rows")
        }
        // In a window of the usual size, seven rows fit whole.
        model.fit(.regular, width: P.Layout.regular.width)
        model.query = "row"
        for (count, height) in [(3, 312), (7, 552), (8, 522), (40, 522)] as [(Int, CGFloat)] {
            model.items = items(count)
            #expect(model.height(fitting: P.maxHeight) == height, "\(count) rows")
        }
    }

    @Test func endOfTheListFadesOnlyWhileRowsAreBelow() {
        let content: CGFloat = 1000, row = Metrics.SearchPanel.Layout.regular.row
        #expect(ListEnd.hidesRows(visibleEnd: 300, contentHeight: content))
        #expect(ListEnd.hidesRows(visibleEnd: content - row / 2, contentHeight: content))
        #expect(!ListEnd.hidesRows(visibleEnd: content, contentHeight: content))
        // A list shorter than its place.
        #expect(!ListEnd.hidesRows(visibleEnd: 300, contentHeight: 200))
    }

    @Test func barAtTheSideShowsHowFarDownAListThatGoesOnIs() throws {
        typealias P = Metrics.SearchPanel
        // The whole list shows.
        #expect(ListEnd.bar(offset: 0, visible: 300, content: 300) == nil)
        #expect(ListEnd.bar(offset: 0, visible: 300, content: 200) == nil)
        let top = try #require(ListEnd.bar(offset: 0, visible: 300, content: 600))
        let middle = try #require(ListEnd.bar(offset: 150, visible: 300, content: 600))
        let end = try #require(ListEnd.bar(offset: 300, visible: 300, content: 600))
        // Half of the list shows, and the bar is half of its place.
        #expect(top == ListEnd.Bar(y: P.scrollerInset, height: 148))
        #expect(middle.y == 76 && middle.height == 148)
        #expect(end.y + end.height == 300 - P.scrollerInset)
        // Pulled past an end, it stays there.
        #expect(ListEnd.bar(offset: -40, visible: 300, content: 600) == top)
        #expect(ListEnd.bar(offset: 340, visible: 300, content: 600) == end)
        // However long the list is, the bar can be seen.
        #expect(ListEnd.bar(offset: 0, visible: 300, content: 30_000)?.height == P.scrollerMinHeight)
    }

    @Test func newQueryAndPartialResults() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in 0...64 { try Data().write(to: folder.appending(path: "match-\(i)")) }
        let model = makeModel(folder.path)
        var announcements: [String] = []
        model.onAnnounce = { announcements.append($0) }
        model.query = "main"
        model.query = "match-"
        #expect(model.isLoadingFiles && model.results.isEmpty && !model.focusOrder.contains(.clearSearch))
        #expect(announcements.last == model.loadingTitle)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.count == 64 && model.selectedTarget == model.results.first?.target)
        #expect(model.fileNotice?.isWarning == false && model.confirmTitle == "Mostrar no Finder")
        let notice = "Mostrando só 64 arquivos. Digite mais para achar os outros."
        #expect(model.fileNotice?.text == notice)
        #expect(model.focusOrder == [.field, .list, .close])
        #expect(announcements.filter { $0.contains(notice) } == ["64 resultados. " + notice])
        model.query = "absent"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.isEmpty && model.fileNotice == nil && model.focusOrder.contains(.clearSearch))
        try FileManager.default.removeItem(at: folder)
        model.query = "main"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.fileNotice?.text == "Uma pasta não pôde ser lida. Pode faltar algum arquivo.")
        #expect(model.results.map(\.title) == ["main", "main-extra"])
    }

    @Test func incompleteScanTakesPrecedenceOverTheDisplayCutoff() {
        typealias Notice = SearchPanelModel.FileNotice
        let cases: [(ProjectFileSearch.Results, String)] = [
            (.init(unreadable: true), "Uma pasta não pôde ser lida. Pode faltar algum arquivo."),
            (.init(limited: true), "A busca atingiu o limite de arquivos. Pode faltar algum."),
            (.init(timedOut: true), "A busca de arquivos demorou demais. Pode faltar algum."),
            (.init(unreadable: true, limited: true), "Parte dos arquivos ficou fora da busca."),
            // No error to tell of.
            (.init(hasClosedFolders: true), "Parte dos arquivos ficou fora da busca."),
        ]
        for (result, text) in cases {
            var both = result
            both.hasMoreMatches = true
            for answer in [result, both] {
                #expect(Notice(answer)?.text == text && Notice(answer)?.isWarning == true)
            }
        }
        #expect(Notice(.init()) == nil)
    }

    @Test func vanishedFileRefreshesWithoutOpeningAReplacement() async throws {
        let folder = TestFolder.new(), file = folder.appending(path: "first.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: file)
        let model = makeModel(folder.path) { _ in Issue.record("A vanished file must not close the panel") }
        model.query = ".md"
        try #require(await waitUntil { !model.isLoadingFiles && model.selectedTarget != nil })
        try FileManager.default.removeItem(at: file)
        try Data().write(to: folder.appending(path: "second.md"))
        model.confirmSelection()
        try #require(await waitUntil { !model.isLoadingFiles && model.results.map(\.title) == ["second.md"] })
        #expect(model.query == ".md" && model.selectedTarget == nil)
        model.confirmSelection()
    }

    @Test func vanishedSelectionIsNeverReplacedByAFile() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "main"))
        let model = makeModel(folder.path) { _ in Issue.record("Unexpected action after selection vanished") }
        model.query = "main"
        model.items = []
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.count == 1 && model.selectedTarget == nil)
        model.confirmSelection()
    }
}
