import CryptoKit
import Foundation
import NexoCanvas
import NexoProtocol
@testable import NexoService
import NexoStorage
import NexoTestSupport
import Testing

/// Captured with the 0.1.0 writers. Add a separate fixture for each later release.
@Test func release010Data() throws {
    let source = try #require(Bundle.module.url(forResource: "V1", withExtension: nil))
    let base = TestFolder.new()
    try FileManager.default.copyItem(at: source, to: base)
    let project = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let a = TerminalID(UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
    let b = TerminalID(UUID(uuidString: "44444444-4444-4444-8444-444444444444")!)
    let hashes = [
        "workspaces.json": "a163edaf5fad58dcd53d362eec0d1b8cd95b80e06cb55ebc2a83632fe1a74a0c",
        "projects/\(project).json": "55cbfa1c99d933ac2b32b49406316b2001ee4cda4fd2d927ce1faba4591eb251",
        "service/terminals.json": "a5d3431d5b87d87536716f269646809637b02c12e8fca3a2ac30ae2c2c3f64b8",
        "service/text/\(a.value).txt": "e2846b0042207ddee1e4107c689dd1870abc4b2be717cf602be1a0443d6cd9b2",
        "service/text/\(b.value).txt": "efd8761fd233601f8a58d06e6ca118b4d48a6c48a09982d804862c6c9c9f5ea7",
    ]
    func verify() throws {
        for (path, expected) in hashes {
            let data = try Data(contentsOf: base.appending(path: path))
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(actual == expected)
        }
    }
    try verify()
    try DataStore(base: base, appVersion: DataStore.initialAppVersion).openWindow().close()
    var workspace = Workspace(id: project, folder: "/demo/project")
    workspace.usesGit = true
    workspace.branch = "main"
    workspace.firstCommit = String(repeating: "a", count: 40)
    #expect(WorkspaceFile(base: base).read() == .current(WorkspaceList([workspace])))

    let area = CanvasArea(
        id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, folder: "/demo/topic", branch: "topic",
        identity: "topic", origin: "main", frame: CGRect(x: 980, y: 0, width: 560, height: 334)
    )
    let camera = SavedCamera(camera: Camera(origin: CGPoint(x: -100, y: 40), scale: 0.75), viewport: CGSize(width: 1400, height: 900))
    let layout = CanvasDocument(id: project, nodes: [
        CanvasNode(terminal: a.value, frame: CGRect(x: 0, y: 0, width: 720, height: 420)),
        CanvasNode(terminal: b.value, frame: area.frame, area: area.id),
    ], camera: camera, areas: [area], activeArea: area.id)
    #expect(LayoutFile(base: base, id: project).read() == .current(layout))

    let store = TerminalStore(folder: base.appending(path: "service"))
    let origin = TerminalStore.Origin(folder: area.folder, claim: WorktreeClaim(project: workspace.folder, identity: area.identity))
    let entries: [TerminalStore.Entry] = [
        .init(id: a, project: project, folder: workspace.folder, grid: Grid(columns: 80, rows: 24)),
        .init(id: b, project: project, folder: area.folder, grid: Grid(columns: 64, rows: 18), origin: origin),
    ]
    #expect(store.load() == TerminalStore.Loaded(entries: entries))
    #expect(store.text(a) == Data("Demo project\n".utf8))
    #expect(store.text(b) == Data("Demo topic\n".utf8))
    try verify()
}
