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
        #expect(model.desiredHeight == Metrics.SearchPanel.minHeight)
        #expect(model.height(fitting: Metrics.SearchPanel.maxHeight) == Metrics.SearchPanel.minHeight)
    }

    @Test func legendOffersOnlyWhatTheRowsAllow() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "notes.md"))
        let model = makeModel(folder.path), onlyClose = "Esc  Fechar"
        #expect(model.legend == onlyClose)
        model.query = "notes"
        #expect(model.isLoadingFiles && model.results.isEmpty && model.legend == onlyClose)
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.first?.icon == .symbol(.file))
        #expect(model.legend == "↑ ↓  Navegar       ↵  Mostrar no Finder       Esc  Fechar")
        model.query = "main"
        #expect(model.isLoadingFiles && model.legend == "↑ ↓  Navegar       ↵  Abrir       Esc  Fechar")
        model.query = "absent"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.legend == onlyClose)
    }

    @Test(arguments: [
        (780, 126, 520), (658, 126, 520), (657, 125, 520), (600, 68, 520), (584, 52, 520), (583, 52, 519), (480, 52, 416), (40, 52, 0),
    ] as [(CGFloat, CGFloat, CGFloat)])
    func cardStaysBelowTheWindowButtonsAndAboveTheBottom(window: CGFloat, top: CGFloat, available: CGFloat) {
        let place = SearchPanelHostView.verticalPlace(in: window)
        #expect(place.top == top && place.available == available)
    }

    @Test func dividerShowsOnlyWhileRowsAreBelow() {
        typealias P = Metrics.SearchPanel
        let content: CGFloat = 1000, lastRowEnd = content - P.listBottom
        #expect(MoreRowsDivider.hidesRows(visibleEnd: 300, contentHeight: content))
        #expect(MoreRowsDivider.hidesRows(visibleEnd: lastRowEnd - P.rowHeight / 2, contentHeight: content))
        #expect(!MoreRowsDivider.hidesRows(visibleEnd: lastRowEnd, contentHeight: content))
        #expect(!MoreRowsDivider.hidesRows(visibleEnd: content, contentHeight: content))
        // A list shorter than its place.
        #expect(!MoreRowsDivider.hidesRows(visibleEnd: 300, contentHeight: 200))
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
