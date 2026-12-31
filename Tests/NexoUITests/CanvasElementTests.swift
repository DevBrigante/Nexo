import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

// MARK: The element

/// Exists only here: something on the canvas that is not a terminal, that the app has no button for, and that the service
/// never hears of. It is all that a new type has to write.
final class CardView: ElementFrameView {
    /// Smaller than any terminal, on both sides.
    static let element = CanvasElement(kind: .other("test-card"), minimumSize: CGSize(width: 60, height: 40))
    static let type = ElementType(element: element) { CardView($0, $1) }
    static let bar: CGFloat = 20

    let text = CardText()
    let removeButton: IconButton
    /// What it knew of its place when it was made.
    let node: CanvasNode
    private(set) var gestures = 0
    private(set) var scrolled = CGSize.zero
    private(set) var shownTheme: Theme
    /// Where what is inside sets the cursor by itself.
    var link = CGRect.zero
    /// As a text being written does.
    var keepsEsc = false

    init(_ node: CanvasNode, _ theme: Theme) {
        removeButton = IconButton(.frameClose, size: 8, label: "Tirar o cartão", theme: theme)
        shownTheme = theme
        self.node = node
        super.init(Self.element, id: node.id, content: text, headerHeight: Self.bar, radius: 6, theme: theme)
        addSubview(text)
        addSubview(removeButton)
        updateAccessibility()
        text.onClick = { [weak self] in self?.onClick?() }
        text.onFocusChange = { [weak self] in self?.isFocused = $0 }
        removeButton.onClick = { [weak self] in self?.onRemove?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var spokenName: String { "Cartão" }
    override var takesEsc: Bool { keepsEsc }
    override func contentCursor(at point: CGPoint) -> NSCursor? { link.contains(point) ? nil : .iBeam }
    override func updateHover() { removeButton.updateHover() }
    override func findPointer() { removeButton.findPointer() }
    override func beginScroll() { gestures += 1 }
    override func scroll(by delta: CGSize, at point: CGPoint) {
        scrolled = CGSize(width: scrolled.width + delta.width, height: scrolled.height + delta.height)
    }

    override func searchItem(in place: String?) -> SearchItem? {
        SearchItem(
            target: .element(elementID), kind: .element, icon: .symbol(.check), title: spokenName, subtitleLeading: place,
            subtitleTrailing: "", searchableContext: nil, action: .element(elementID)
        )
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        shownTheme = theme
        removeButton.apply(theme)
    }

    override func layout() {
        super.layout()
        text.frame = CGRect(x: 0, y: Self.bar, width: bounds.width, height: max(0, bounds.height - Self.bar))
        removeButton.frame = CGRect(x: bounds.width - 16, y: 4, width: 12, height: 12)
    }
}

/// What is inside, with a keyboard of its own.
final class CardText: NSView {
    var onClick: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    private(set) var typed = ""

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        onFocusChange?(true)
        return true
    }
    override func resignFirstResponder() -> Bool {
        onFocusChange?(false)
        return true
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func keyDown(with event: NSEvent) { typed += event.characters ?? "" }
}

// MARK: The canvas around it

private let scales: [CGFloat] = [0.42, 1, 1.56]
/// A terminal, a card to its right that starts lower, and another card under the terminal.
private let terminalPlace = CGRect(x: 100, y: 200, width: 180, height: 120)
private let cardPlaces = [CGRect(x: 340, y: 240, width: 120, height: 70), CGRect(x: 100, y: 400, width: 120, height: 70)]
/// Free at every scale.
private let emptyDesk = Scene.empty

/// Puts the start of the terminal at (200, 130) of the canvas, under the selection bar.
private func camera(_ scale: CGFloat) -> Camera {
    Camera(origin: CGPoint(x: 100 - 200 / scale, y: 200 - 130 / scale), scale: scale)
}

@MainActor
private func openCanvas(
    _ scale: CGFloat = 1, hasTerminal: Bool = true, cards places: [CGRect] = cardPlaces
) async throws -> (scene: Scene, terminal: TerminalFrameView?, cards: [CardView]) {
    let first = Scene(elementTypes: [CardView.type])
    await first.controller.start()
    if hasTerminal { try await first.open() }
    let ids = places.map { _ in UUID() }
    let terminals = first.canvas.frameViews.map { CanvasNode(terminal: $0.id.value, frame: terminalPlace) }
    let scene = try await first.reopen(with: CanvasDocument(
        id: Scene.project,
        nodes: terminals + zip(ids, places).map { CanvasNode(id: $0, kind: CardView.element.kind, frame: $1) },
        camera: SavedCamera(camera: camera(scale), viewport: Metrics.window)
    ))
    try #require(scene.canvas.camera == camera(scale))
    let cards = try ids.map { try #require(scene.canvas.elementView($0) as? CardView) }
    if let frameView = scene.canvas.frameViews.first {
        let size = TerminalFrameView.grid(for: terminalPlace.size)
        scene.service.shells[0].emit("ready")
        try #require(await waitUntil { frameView.text.contains("ready") && frameView.state.grid == size })
    }
    return (scene, scene.canvas.frameViews.first, cards)
}

@MainActor
private extension Scene {
    var cards: [CardView] { canvas.elementViews.compactMap { $0 as? CardView } }
    var selected: Set<UUID> { Set(canvas.elementViews.filter(\.isSelected).map(\.elementID)) }
    var count: String? { canvas.arrange.countTag.isHidden ? nil : canvas.arrange.countTag.text.text }
    var savedNodes: [CanvasNode] {
        if case .current(let document) = layoutFile.read() { document.nodes } else { [] }
    }

    /// The strip that moves it, away from the edges and from the button.
    func bar(_ card: CardView) -> CGPoint {
        canvas.convert(CGPoint(x: card.bounds.width / 3, y: CardView.bar / 2), from: card)
    }

    /// A card with this place in the document.
    func draw(_ area: CGRect) {
        let start = shown(area.minX, area.minY), end = shown(area.maxX, area.maxY)
        canvas.toggleTool(CardView.element)
        mouse(.leftMouseDown, start.x, start.y)
        mouse(.leftMouseDragged, end.x, end.y)
        mouse(.leftMouseUp, end.x, end.y)
    }

    func select(_ points: CGPoint...) {
        click(at: emptyDesk)
        for point in points {
            mouse(.leftMouseDown, point.x, point.y, .shift)
            mouse(.leftMouseUp, point.x, point.y, .shift)
        }
    }

    /// Between two points of the document. Returns what the lasso says before the release.
    func lasso(_ x: CGFloat, _ y: CGFloat, to endX: CGFloat, _ endY: CGFloat) -> String? {
        let start = shown(x, y), end = shown(endX, endY)
        mouse(.leftMouseDown, start.x, start.y)
        mouse(.leftMouseDragged, (start.x + end.x) / 2, (start.y + end.y) / 2)
        mouse(.leftMouseDragged, end.x, end.y)
        let said = count
        release(end)
        return said
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CanvasElementTests {
    // MARK: Draw

    @Test(arguments: scales)
    func `an area drawn for another type is born with the size of the stroke`(scale: CGFloat) async throws {
        let (scene, _, _) = try await openCanvas(scale, hasTerminal: false, cards: [])
        // Too small for a terminal.
        let area = CGRect(x: 300, y: 260, width: 100, height: 70)
        let start = scene.shown(area.minX, area.minY), end = scene.shown(area.maxX, area.maxY)
        scene.canvas.toggleTool(CardView.element)
        #expect(scene.canvas.isToolActive && scene.canvas.createButton.accessibilityValue() == nil)
        scene.press(start)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        let preview = try #require(scene.canvas.preview)
        // It starts in no folder, and there is none to tell.
        #expect(preview.frame == area && preview.folder.isHidden && preview.branch.isHidden && !preview.showsName)
        scene.release(end)

        let card = try #require(scene.cards.first)
        #expect(card.frame == area && card.isFocused && card.isOutlined)
        #expect(!scene.canvas.isToolActive && scene.canvas.preview == nil && scene.canvas.camera == camera(scale))
        #expect(scene.savedNodes.map(\.frame) == [area] && scene.savedNodes.map(\.kind) == [CardView.element.kind])
        #expect(scene.canvas.emptyCanvasView.isHidden && scene.service.shells.isEmpty)
    }

    @Test(arguments: scales)
    func `only the smallest size of its own type makes an area grow`(scale: CGFloat) async throws {
        let (scene, _, _) = try await openCanvas(scale, hasTerminal: false, cards: [])
        let start = scene.shown(300, 260), end = scene.shown(320, 275)
        scene.canvas.toggleTool(CardView.element)
        scene.press(start)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        scene.release(end)
        #expect(scene.cards.map(\.frame) == [CGRect(x: 300, y: 260, width: 60, height: 40)])
    }

    @Test func `drawn over the area of a worktree it is born in that area, and the file is written once`() async throws {
        let area = CanvasArea(
            folder: "/wt/exportar", branch: "feat/exportar", identity: "exportar@1",
            frame: CGRect(x: 300, y: 260, width: 560, height: 334)
        )
        let first = Scene(service: TestService(readWorktrees: { _ in .unreadable }), elementTypes: [CardView.type])
        await first.controller.start()
        let scene = try await first.reopen(with: CanvasDocument(
            id: Scene.project,
            nodes: [CanvasNode(id: UUID(), kind: CardView.element.kind, frame: CGRect(x: 40, y: 120, width: 120, height: 70))],
            camera: SavedCamera(camera: Camera(), viewport: Metrics.window), areas: [area]
        ))
        try #require(scene.controller.document.activeArea == nil && scene.controller.document.areas == [area])
        let before = try Data(contentsOf: scene.json), place = CGRect(x: 400, y: 300, width: 120, height: 70)
        scene.draw(place)

        let card = try #require(scene.cards.last)
        #expect(scene.cards.count == 2 && card.isFocused && card.node.frame == place && card.node.area == area.id)
        #expect(scene.controller.document.activeArea == area.id)
        #expect(scene.layoutFile.read() == .current(scene.controller.document) && scene.savedNodes.last == card.node)
        // The copy is of before the stroke.
        #expect(try Data(contentsOf: URL(filePath: scene.json.path + ".previous")) == before)
    }

    @Test func `one tool takes the place of the other, and Esc turns it off`() async throws {
        let (scene, _, _) = try await openCanvas()
        scene.canvas.toggleTool(CardView.element)
        scene.canvas.toggleTool(.terminal)
        #expect(scene.canvas.tool == .terminal && scene.canvas.createButton.accessibilityValue() as? String == "Terminal")
        scene.canvas.toggleTool(CardView.element)
        #expect(scene.canvas.tool == CardView.element && scene.canvas.createButton.accessibilityValue() == nil)
        scene.esc()
        #expect(!scene.canvas.isToolActive && scene.cards.count == 2 && scene.canvas.frameViews.count == 1)
    }

    // MARK: Draw before the canvas is ready

    /// The window of a saved layout, which already shows its camera while the service takes its time.
    private func openWaiting(_ service: RestartingService) async throws -> (scene: Scene, start: Task<Void, Never>, saved: Data) {
        let first = Scene(elementTypes: [CardView.type], connect: service.connect)
        await first.controller.start()
        first.controller.shutDown()
        try first.layoutFile.write(CanvasDocument(
            id: Scene.project,
            nodes: [CanvasNode(id: UUID(), kind: CardView.element.kind, frame: CGRect(x: 100, y: 240, width: 120, height: 70))],
            camera: SavedCamera(camera: camera(1), viewport: Metrics.window)
        ))
        let saved = try Data(contentsOf: first.json)
        service.isDown = true
        let scene = Scene(base: first.base, elementTypes: [CardView.type], connect: service.connect)
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.camera == camera(1) })
        return (scene, start, saved)
    }

    @Test func `what is drawn before the service answers waits, and enters in order with one write`() async throws {
        let service = RestartingService(), (scene, start, saved) = try await openWaiting(service)
        let places = [CGRect(x: 340, y: 240, width: 120, height: 70), CGRect(x: 400, y: 280, width: 130, height: 80)]
        places.forEach(scene.draw)
        #expect(scene.cards.isEmpty && !scene.canvas.isToolActive)
        #expect(try Data(contentsOf: scene.json) == saved)
        service.isDown = false
        await start.value
        #expect(scene.cards.dropFirst().map(\.frame) == places && scene.cards.count == 3)
        #expect(scene.cards.last?.isFocused == true && scene.canvas.camera == camera(1))
        #expect(scene.savedNodes.dropFirst().map(\.frame) == places)
        #expect(try Data(contentsOf: URL(filePath: scene.json.path + ".previous")) == saved)
        // Only once.
        let reopened = await scene.reopen()
        #expect(reopened.cards.count == 3)
    }

    @Test(arguments: [true, false])
    func `the keyboard goes to the last one drawn before the service answers`(isCardLast: Bool) async throws {
        let service = RestartingService(), (scene, start, _) = try await openWaiting(service)
        let card = CGRect(x: 340, y: 240, width: 120, height: 70)
        if !isCardLast { scene.draw(card) }
        scene.drawArea(CGRect(x: 500, y: 300, width: 400, height: 300))
        if isCardLast { scene.draw(card) }
        service.isDown = false
        await start.value
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        // The keyboard of the terminal comes in the same turn as its frame.
        #expect(scene.cards.count == 2 && scene.canvas.frameViews[0].isFocused == !isCardLast)
        #expect(scene.cards.last?.frame == card && scene.cards.last?.isFocused == isCardLast)
    }

    @Test func `a terminal drawn before it does not take the area back, even after a click on the empty canvas`() async throws {
        let area = CanvasArea(
            folder: "/wt/exportar", branch: "feat/exportar", identity: "exportar@1",
            frame: CGRect(x: 300, y: 260, width: 560, height: 334)
        )
        let link = RestartingService(), service = TestService(
            inspectFolder: { folder, _ in .ready(path: folder, git: .none) }, readWorktrees: { _ in .unreadable }
        )
        let first = Scene(service: service, elementTypes: [CardView.type])
        await first.controller.start()
        first.controller.shutDown()
        try first.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [], camera: SavedCamera(camera: camera(1), viewport: Metrics.window), areas: [area]
        ))
        link.isDown = true
        let scene = Scene(service: service, base: first.base, elementTypes: [CardView.type]) {
            while link.isDown { try await Task.sleep(for: .milliseconds(10)) }
            return try service.connect()
        }
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.camera == camera(1) })
        // In the area of the worktree, and then out of it.
        let inside = scene.shown(320, 280)
        scene.drawArea(CGRect(x: inside.x, y: inside.y, width: 300, height: 200))
        scene.draw(CGRect(x: 100, y: 240, width: 120, height: 70))
        scene.click(at: emptyDesk)
        link.isDown = false
        await start.value
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let document = scene.controller.document, terminal = scene.canvas.frameViews[0]
        #expect(document.nodes.first { $0.id == terminal.elementID }?.area == area.id && !terminal.isFocused)
        #expect(scene.cards.map(\.node.area) == [nil] && document.activeArea == nil)
    }

    @Test func `when the service fails, it goes on waiting for the next try`() async throws {
        let first = Scene(elementTypes: [CardView.type]), service = first.service, link = RestartingService()
        await first.controller.start()
        first.controller.shutDown()
        link.isDown = true
        let scene = Scene(service: service, base: first.base, elementTypes: [CardView.type]) {
            if link.isDown { throw NexoError.serviceUnavailable }
            return try service.connect()
        }
        await scene.controller.start()
        try #require(scene.canvas.notice?.notice == .noService)
        let place = CGRect(x: 340, y: 240, width: 120, height: 70)
        scene.draw(place)
        #expect(scene.cards.isEmpty && scene.canvas.notice?.notice == .noService)
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { scene.canvas.notice?.notice == .noService })
        #expect(scene.cards.isEmpty)
        link.isDown = false
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { !scene.cards.isEmpty })
        #expect(scene.cards.map(\.frame) == [place] && scene.cards[0].isFocused && scene.savedNodes.map(\.frame) == [place])
    }

    @Test func `drawn before the person goes to another project, it only shows in its own`() async throws {
        let place = CGRect(x: 340, y: 240, width: 120, height: 70)
        let other = Workspace(id: UUID(), folder: "/private/tmp/other"), slow = RestartingService(), home = Scene.home
        slow.isDown = true
        // The disk of the first project takes its time, and the service is already there.
        let service = TestService(inspectFolder: { folder, _ in
            while folder == home, slow.isDown { try? await Task.sleep(for: .milliseconds(10)) }
            return .ready(path: folder, git: .none)
        })
        let scene = Scene(
            service: service, projects: [Workspace(id: Scene.project, folder: home), other], elementTypes: [CardView.type]
        )
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.controller.connection.client != nil })
        scene.draw(place)
        #expect(scene.cards.isEmpty)
        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)
        #expect(scene.cards.isEmpty && scene.controller.document.nodes.isEmpty)
        slow.isDown = false
        await start.value
        #expect(scene.cards.isEmpty)
        await scene.controller.enter(Scene.project)
        #expect(scene.controller.document.id == Scene.project && scene.cards.map(\.frame) == [place])
        #expect(scene.savedNodes.map(\.frame) == [place])
        await scene.controller.enter(other.id)
        #expect(scene.cards.isEmpty && scene.controller.document.nodes.isEmpty)
    }

    // MARK: Select

    @Test(arguments: scales)
    func `the lasso takes it along with the terminals, and says what it takes`(scale: CGFloat) async throws {
        let (scene, terminal, cards) = try await openCanvas(scale), id = try #require(terminal).elementID
        #expect(scene.lasso(310, 350, to: 270, 300) == "1 terminal")
        #expect(scene.selected == [id])
        #expect(scene.lasso(310, 350, to: 350, 300) == "1 item")
        #expect(scene.selected == [cards[0].elementID] && cards[0].isOutlined && !cards[1].isOutlined)
        #expect(scene.lasso(270, 350, to: 350, 300) == "2 itens")
        #expect(scene.selected == [id, cards[0].elementID] && scene.canvas.arrange.overlay.groupBox != nil)
        #expect(scene.canvas.arrange.bar.count.text == "2 selecionados" && scene.window.firstResponder === scene.canvas)
        // The selected ones come to the front, in the order they had.
        #expect(scene.canvas.elementViews.map(\.elementID) == [cards[1].elementID, id, cards[0].elementID])
        #expect(scene.savedNodes.map(\.id) == [cards[1].elementID, id, cards[0].elementID])
        #expect(cards[0].isAccessibilitySelected() && !cards[1].isAccessibilitySelected())
    }

    @Test func `⇧ on its bar puts it in the selection and takes it out`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        scene.select(scene.header(frameView), scene.bar(cards[1]))
        #expect(scene.selected == [frameView.elementID, cards[1].elementID])
        let bar = scene.bar(cards[1])
        scene.mouse(.leftMouseDown, bar.x, bar.y, .shift)
        scene.mouse(.leftMouseUp, bar.x, bar.y, .shift)
        #expect(scene.selected == [frameView.elementID])
    }

    // MARK: Move and resize

    @Test(arguments: scales)
    func `its bar moves it, and undo brings it back`(scale: CGFloat) async throws {
        let (scene, terminal, cards) = try await openCanvas(scale), card = cards[0]
        scene.dragAndDrop(scene.bar(card), by: 40, 90, .command)
        let moved = cardPlaces[0].offsetBy(dx: 40, dy: 90)
        #expect(abs(card.frame.minX - moved.minX) < 0.001 && abs(card.frame.minY - moved.minY) < 0.001)
        #expect(card.frame.size == moved.size && card.isFocused && terminal?.frame == terminalPlace)
        #expect(scene.notice == "Item reposicionado pelo topo.")
        scene.shortcut("Desfazer")
        #expect(card.frame == cardPlaces[0] && scene.notice == "Movimento desfeito.")
        #expect(scene.savedNodes.first { $0.id == card.elementID }?.frame == cardPlaces[0])
    }

    @Test(arguments: scales)
    func `it gets as small as its own type allows, and a terminal as small as a terminal`(scale: CGFloat) async throws {
        let (scene, terminal, cards) = try await openCanvas(scale), frameView = try #require(terminal), card = cards[0]
        let minimums: [(ElementFrameView, CGSize)] = [
            (card, CGSize(width: 60, height: 40)), // One from before the smallest size grew stays as low as it is.
            (frameView, CGSize(width: 140, height: 120)),
        ]
        for (view, minimum) in minimums {
            let place = view.frame, area = scene.canvas.convert(view.bounds, from: view)
            let end = scene.drag(CGPoint(x: area.maxX, y: area.maxY), by: -400, -400, .command)
            #expect(view.frame == CGRect(origin: place.origin, size: minimum))
            #expect(scene.canvas.arrange.sizeTag.text.text == "Mínimo · \(Int(minimum.width)) × \(Int(minimum.height))")
            scene.release(end)
            #expect(view.frame.size == minimum)
        }
    }

    @Test func `what is done to a mixed group reaches all of it`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal), card = cards[0]
        let places = [terminalPlace, cardPlaces[0]]
        scene.select(scene.header(frameView), scene.bar(card))
        scene.dragAndDrop(scene.bar(card), by: 30, 50, .command)
        #expect([frameView.frame, card.frame] == places.map { $0.offsetBy(dx: 30, dy: 50) })
        #expect(cards[1].frame == cardPlaces[1] && scene.notice == "2 itens movidos juntos.")
        scene.shortcut("Desfazer")
        #expect([frameView.frame, card.frame] == places)

        scene.click(scene.canvas.arrange.bar.align)
        #expect(frameView.frame == terminalPlace && card.frame == CGRect(x: 340, y: 200, width: 120, height: 70))
        #expect(scene.notice == "Itens alinhados." && scene.selected == [frameView.elementID, card.elementID])
        scene.shortcut("Desfazer")
        #expect([frameView.frame, card.frame] == places)
    }

    @Test func `the three of them are distributed`() async throws {
        let places = [CGRect(x: 320, y: 240, width: 120, height: 70), CGRect(x: 600, y: 240, width: 120, height: 70)]
        let (scene, terminal, cards) = try await openCanvas(cards: places), frameView = try #require(terminal)
        scene.select(scene.header(frameView), scene.bar(cards[0]), scene.bar(cards[1]))
        scene.click(scene.canvas.arrange.bar.distribute)
        // From 280, where the terminal ends, to 600 there are 320, and the card in the middle takes 120.
        #expect(cards[0].frame.minX == 380 && cards[1].frame.minX == 600 && frameView.frame == terminalPlace)
        #expect(scene.notice == "Itens distribuídos.")
    }

    @Test func `a card alone in the selection does not change the grid of the terminal`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        try await scene.settle(scene.service.shells[0], frameView)
        let resizes = scene.service.shells[0].resizes, area = scene.canvas.convert(cards[0].bounds, from: cards[0])
        scene.dragAndDrop(CGPoint(x: area.maxX, y: area.maxY), by: 60, 40, .command)
        #expect(cards[0].frame.size == CGSize(width: 180, height: 110) && scene.notice == "Item redimensionado.")
        try await scene.settle(scene.service.shells[0], frameView)
        #expect(scene.service.shells[0].resizes == resizes)
    }

    // MARK: Keyboard

    @Test func `it has the keyboard after a click, and nothing goes to the terminal`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        scene.click(frameView.surface)
        #expect(frameView.isFocused)
        scene.click(cards[0].text)
        #expect(cards[0].isFocused && cards[0].isOutlined && !frameView.isFocused && scene.canvas.elementViews.last === cards[0])
        scene.key("a")
        #expect(cards[0].text.typed == "a" && scene.service.shells[0].typed.isEmpty)
        scene.click(at: emptyDesk)
        #expect(!cards[0].isFocused && scene.window.firstResponder === scene.canvas)
    }

    @Test func `the keys of the canvas go through it, and Return enlarges it`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal), card = cards[0]
        scene.select(scene.header(frameView))
        scene.key(Direction.right.key, [.function, .numericPad])
        #expect(scene.selected == [card.elementID] && scene.announcements.last == "Cartão")
        scene.key("\r", code: 36)
        #expect(scene.canvas.enlarged === card && card.isFocused && !card.isOutlined && frameView.isHidden)
        #expect(scene.canvas.convert(card.bounds, from: card).width == scene.canvas.desk.width - Metrics.Enlarged.margin * 2)
        // While it wants the key, only the button leaves.
        card.keepsEsc = true
        scene.esc()
        #expect(scene.canvas.enlarged === card && card.text.typed == "\u{1B}")
        card.keepsEsc = false
        scene.esc()
        #expect(scene.canvas.enlarged == nil && card.frame == cardPlaces[0] && card.isFocused && !frameView.isHidden)
        scene.doubleClick(scene.bar(card))
        #expect(scene.canvas.enlarged === card)
        scene.click(scene.canvas.exitButton)
        #expect(scene.canvas.enlarged == nil && card.frame == cardPlaces[0])
    }

    @Test(arguments: [true, false])
    func `what is only of terminals does nothing to it`(isEnlarged: Bool) async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        // The last terminal in use must not close in its place.
        scene.click(frameView.surface)
        #expect(scene.window.controller?.canCloseTerminal == true)
        if isEnlarged { scene.doubleClick(scene.bar(cards[0])) } else { scene.click(cards[0].text) }
        #expect((scene.canvas.enlarged === cards[0]) == isEnlarged)
        #expect(scene.window.controller?.canCloseTerminal == false)
        scene.window.closeTerminal(nil)
        try await scene.settle(scene.service.shells[0], frameView)
        #expect(scene.canvas.frameViews == [frameView] && scene.cards.count == 2 && scene.canvas.dialog == nil)
        #expect(!scene.service.shells[0].terminated)
    }

    @Test func `the menu does not call it a terminal`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        let item = NSMenuItem(title: "", action: #selector(CanvasWindow.toggleEnlargedTerminal), keyEquivalent: "")
        scene.click(cards[0].text)
        #expect(scene.window.validateMenuItem(item) && item.title == "Ampliar item")
        scene.click(frameView.surface)
        #expect(scene.window.validateMenuItem(item) && item.title == "Ampliar terminal")
    }

    // MARK: Cursor

    @Test(arguments: scales)
    func `what is inside says the cursor of each point, or sets its own`(scale: CGFloat) async throws {
        let (scene, _, cards) = try await openCanvas(scale), card = cards[0]
        var applied: [NSCursor] = []
        scene.canvas.applyCursor = {
            applied.append($0)
            $0.set()
        }
        func move(_ x: CGFloat, _ y: CGFloat) {
            applied = []
            scene.window.sendEvent(scene.pointer(.mouseMoved, scene.canvas.convert(CGPoint(x: x, y: y), from: card)))
        }
        // The right half of the text.
        card.link = CGRect(x: 60, y: CardView.bar, width: 60, height: 50)
        move(30, 45)
        #expect(applied == [.iBeam])
        // From here on the canvas says nothing, also when what is inside wants the same one.
        move(80, 45)
        #expect(applied.isEmpty && NSCursor.current == .iBeam)
        NSCursor.pointingHand.set()
        move(85, 45)
        #expect(applied.isEmpty && NSCursor.current == .pointingHand)
        move(30, 45)
        #expect(applied == [.iBeam])
        move(40, CardView.bar / 2)
        #expect(applied == [.arrow])
    }

    // MARK: Scroll

    @Test(arguments: scales)
    func `with the keyboard it scrolls, and without it the canvas moves`(scale: CGFloat) async throws {
        let (scene, _, cards) = try await openCanvas(scale), card = cards[0]
        scene.click(card.text)
        scene.scroll(6, 50, at: scene.center(card.text))
        #expect(card.gestures == 1 && card.scrolled == CGSize(width: 6 / scale, height: 50 / scale))
        #expect(scene.canvas.camera == camera(scale))
        scene.click(at: emptyDesk)
        scene.scroll(6, 50, at: scene.center(card.text))
        #expect(card.gestures == 1 && scene.canvas.camera == camera(scale).panned(by: CGSize(width: 6, height: 50)))
    }

    // MARK: Search, map and VoiceOver

    @Test func `search finds it and the map shows it`() async throws {
        let (scene, terminal, cards) = try await openCanvas(), frameView = try #require(terminal)
        scene.click(frameView.surface)
        try #require(scene.controller.openSearchPanel())
        let search = try #require(scene.canvas.searchPanel).model
        let targets = search.recentItems.map(\.target)
        #expect(Set(targets) == [.terminal(frameView.elementID), .element(cards[0].elementID), .element(cards[1].elementID)])
        #expect(targets.first == .terminal(frameView.elementID))
        search.query = "cartao"
        #expect(Set(search.results.map(\.target)) == [.element(cards[0].elementID), .element(cards[1].elementID)])
        search.onOpen(.element(cards[1].elementID))
        #expect(scene.canvas.searchPanel == nil && cards[1].isFocused && scene.announcements.last == "Cartão")

        try #require(scene.controller.openMapPanel())
        let shown = try #require(scene.canvas.mapPanel).model.terminals
        let frames = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, $0.frame) })
        #expect(frames == [
            frameView.elementID: terminalPlace, cards[0].elementID: cardPlaces[0], cards[1].elementID: cardPlaces[1],
        ])
    }

    @Test func `VoiceOver reads it as a group with a name`() async throws {
        let (_, _, cards) = try await openCanvas()
        #expect(cards[0].isAccessibilityElement() && cards[0].accessibilityRole() == .group)
        #expect(cards[0].accessibilityLabel() == "Cartão" && !cards[0].isAccessibilitySelected())
    }

    @Test func `it follows the theme`() async throws {
        let (scene, _, cards) = try await openCanvas()
        #expect(cards[0].shownTheme == .light)
        scene.window.appearance = NSAppearance(named: .darkAqua)
        #expect(await waitUntil { cards[0].shownTheme == .dark })
    }

    // MARK: File and service

    @Test func `it comes back where it was, and a build without its type keeps its place`() async throws {
        let (scene, _, cards) = try await openCanvas(), id = cards[0].elementID
        scene.dragAndDrop(scene.bar(cards[0]), by: 40, 90, .command)
        let place = cards[0].frame
        let reopened = await scene.reopen()
        #expect(reopened.canvas.elementView(id)?.frame == place && reopened.cards.count == 2)
        #expect(reopened.canvas.elementView(id)?.isFocused == true)
        reopened.controller.shutDown()

        let older = Scene(service: scene.service, base: scene.base, home: scene.home)
        await older.controller.start()
        let frameView = try #require(older.canvas.frameViews.first)
        #expect(older.canvas.elementViews == [frameView])
        older.dragAndDrop(older.header(frameView), by: 0, 30, .command)
        #expect(older.savedNodes.count == 3 && older.savedNodes.first { $0.id == id }?.frame == place)
        #expect(older.savedNodes.first { $0.id == id }?.kind == CardView.element.kind)
    }

    @Test func `its button takes it off the canvas and off the file`() async throws {
        let (scene, terminal, cards) = try await openCanvas()
        scene.click(cards[0].text)
        scene.click(cards[0].removeButton)
        #expect(scene.cards == [cards[1]] && scene.window.firstResponder === scene.canvas)
        #expect(!scene.savedNodes.contains { $0.id == cards[0].elementID } && scene.savedNodes.count == 2)
        #expect(scene.canvas.frameViews.first === terminal && !scene.service.shells[0].terminated)
    }

    @Test func `while the app is leaving, its button does nothing`() async throws {
        let service = RestartingService()
        let scene = Scene(elementTypes: [CardView.type], connect: service.connect)
        await scene.controller.start()
        scene.draw(cardPlaces[0])
        let card = try #require(scene.cards.first)
        service.stall = .quit
        let quitting = Task { await scene.controller.quit() }
        // The layout is saved, and only the answer of the service is missing.
        try #require(await waitUntil { service.requests.contains { if case .quit = $0 { true } else { false } } })
        try #require(!scene.canvas.isCovered)
        scene.click(card.removeButton)
        #expect(scene.cards == [card] && scene.savedNodes.map(\.id) == [card.elementID])
        service.stall = nil
        #expect(await quitting.value)
        #expect(scene.savedNodes.map(\.id) == [card.elementID])
    }

    @Test(arguments: [true, false])
    func `when the service stops, it goes on as it was`(isEnlarged: Bool) async throws {
        let (scene, terminal, cards) = try await openCanvas(), card = cards[0]
        if isEnlarged { scene.doubleClick(scene.bar(card)) } else { scene.click(card.text) }
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.frameViews.first.map { $0 !== terminal } ?? false })
        #expect(scene.cards.contains(card) && card.isFocused && (scene.canvas.enlarged === card) == isEnlarged)
        #expect(scene.canvas.frameViews[0].isHidden == isEnlarged)
        scene.key("a")
        #expect(card.text.typed == "a")
    }
}
