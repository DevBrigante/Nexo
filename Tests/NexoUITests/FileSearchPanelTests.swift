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
        #expect(opened == [.file(file.path)])
        model.clearSearch()
        #expect(model.results.isEmpty && model.displayedItems.isEmpty && model.confirmTitle == "Abrir")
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
        #expect(model.partialTitle != nil && model.confirmTitle == "Mostrar no Finder")
        model.query = "absent"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.results.isEmpty && model.partialTitle == nil && model.focusOrder.contains(.clearSearch))
        try FileManager.default.removeItem(at: folder)
        model.query = "main"
        try #require(await waitUntil { !model.isLoadingFiles })
        #expect(model.partialTitle == "Uma pasta não pôde ser lida")
        #expect(model.results.map(\.title) == ["main", "main-extra"])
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
