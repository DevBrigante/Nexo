import AppKit
import NexoCanvas
import NexoProtocol

/// One of the things to choose from in a `ChoiceGrid`.
class ChoiceCell: Clickable {
    fileprivate(set) var isChosen = false {
        didSet {
            guard isChosen != oldValue else { return }
            setAccessibilityValue(isChosen)
            showLook()
        }
    }
    /// The keyboard is in the grid, and here.
    fileprivate(set) var hasRing = false { didSet { if hasRing != oldValue { showLook() } } }
    private(set) var tokens: Tokens
    var size: CGSize { .zero }

    init(label: String, theme: Theme) {
        tokens = .of(theme)
        super.init(label: label)
        setAccessibilityRole(.radioButton)
        setAccessibilityValue(false)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        showLook()
    }

    func showLook() {}

    /// Only for who asked for more contrast. The chosen one has the edge of its surface, or a ring.
    fileprivate var strongEdge: ColorValue? { DisplayOptions.increasesContrast && !isChosen ? tokens.secondary : nil }

    /// All of it inside, where nothing cuts it.
    fileprivate func drawEdge(_ color: ColorValue, radius: CGFloat) {
        let half = Metrics.border / 2, corner = radius - half
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: half, dy: half), xRadius: corner, yRadius: corner)
        path.lineWidth = Metrics.border
        color.ns.setStroke()
        path.stroke()
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }
    override func isAccessibilityFocused() -> Bool { hasRing }
}

/// Things to choose one of. The keyboard takes them all as one: Tab gets to the grid, and the arrows go through what is in it.
final class ChoiceGrid: NSView {
    let cells: [ChoiceCell]
    /// `nil` for none.
    var chosen: Int? {
        didSet {
            guard chosen != oldValue else { return }
            for (index, cell) in cells.enumerated() { cell.isChosen = index == chosen }
            if let chosen { current = chosen }
        }
    }
    var onChoose: ((Int?) -> Void)?
    /// To VoiceOver, when the keyboard changes what is chosen.
    var announce: (String) -> Void = { _ in }
    private let columns: Int
    private let gap: CGFloat
    private let padding: CGFloat
    /// The one that is chosen may be chosen again, for none.
    private let allowsNone: Bool
    private let well: SurfaceView?
    /// Where the keyboard is.
    private var current = 0 { didSet { showRing() } }
    private var hasKeyboard = false { didSet { showRing() } }

    init(
        _ cells: [ChoiceCell], label: String, columns: Int, gap: CGFloat, padding: CGFloat = 0, allowsNone: Bool = true,
        hasWell: Bool = false, theme: Theme
    ) {
        self.cells = cells
        self.columns = columns
        self.gap = gap
        self.padding = padding
        self.allowsNone = allowsNone
        well = hasWell ? SurfaceView(.well, theme: theme) : nil
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        if let well { addSubview(well) }
        for (index, cell) in cells.enumerated() {
            cell.onClick = { [weak self] in self?.click(index) }
            addSubview(cell)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        well?.theme = theme
        cells.forEach { $0.apply(theme) }
    }

    private func click(_ index: Int) {
        current = index
        choose(index == chosen && allowsNone ? nil : index)
    }

    private func choose(_ index: Int?) {
        guard index != chosen else { return }
        chosen = index
        onChoose?(index)
    }

    // MARK: Layout

    private var rows: [[ChoiceCell]] {
        stride(from: 0, to: cells.count, by: columns).map { Array(cells[$0..<min($0 + columns, cells.count)]) }
    }

    var naturalSize: CGSize {
        let rows = rows
        let width = rows.map { $0.reduce(-gap) { $0 + $1.size.width + gap } }.max() ?? 0
        let height = rows.reduce(-gap) { $0 + ($1.map(\.size.height).max() ?? 0) + gap }
        return CGSize(width: width + padding * 2, height: height + padding * 2)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        well?.frame = bounds
        var y = padding
        for row in rows {
            var x = padding
            for cell in row {
                cell.frame = CGRect(origin: CGPoint(x: x, y: y), size: cell.size)
                x += cell.size.width + gap
            }
            y += (row.map(\.size.height).max() ?? 0) + gap
        }
    }

    // MARK: Keyboard

    private func showRing() {
        for (index, cell) in cells.enumerated() { cell.hasRing = hasKeyboard && index == current }
    }

    override var acceptsFirstResponder: Bool { !isHiddenOrHasHiddenAncestor && !cells.isEmpty }
    override func isAccessibilityFocused() -> Bool { hasKeyboard }

    override func becomeFirstResponder() -> Bool {
        hasKeyboard = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        hasKeyboard = false
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: event) }
        if event.charactersIgnoringModifiers == " " {
            if !event.isARepeat { click(current) }
            return
        }
        let step: Int
        switch Direction.allCases.first(where: { $0.key == event.charactersIgnoringModifiers }) {
        case .left: step = -1
        case .right: step = 1
        // With a single row they go along it.
        case .up: step = cells.count > columns ? -columns : -1
        case .down: step = cells.count > columns ? columns : 1
        case nil: return super.keyDown(with: event)
        }
        // The first arrow gets to the one with the ring, which nobody chose yet.
        let next = chosen == nil && !allowsNone ? current : current + step
        guard cells.indices.contains(next) else { return }
        current = next
        choose(next)
        if let name = cells[next].accessibilityLabel() { announce(name) }
    }
}

/// One of a few words side by side, over a well.
final class SegmentCell: ChoiceCell {
    let name: TextLabel
    private let outline: FocusOutline
    private let face: SurfaceView
    private lazy var edge = FaceView { [unowned self] in
        if let strongEdge { drawEdge(strongEdge, radius: bounds.height / 2) }
    }

    init(_ title: String, theme: Theme) {
        let tokens = Tokens.of(theme)
        name = TextLabel(title, font: Fonts.control, color: tokens.secondary.ns, centered: true)
        outline = FocusOutline(color: tokens.accent.ns)
        face = SurfaceView(.raised, theme: theme)
        super.init(label: title, theme: theme)
        name.setAccessibilityElement(false)
        for view in [outline, face, edge, name] { addSubview(view) }
        showLook()
    }

    override var size: CGSize {
        typealias C = Metrics.Choice
        return CGSize(width: name.naturalWidth + C.segmentPadding * 2, height: C.segments - C.segmentsPadding * 2)
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        face.theme = theme
        outline.color = tokens.accent.ns
    }

    override func showLook() {
        // The ring needs something that covers its middle.
        face.isHidden = !isChosen && !hasRing
        outline.isHidden = !hasRing
        edge.isHidden = !face.isHidden
        edge.needsDisplay = true
        name.color = (isChosen || look != .normal ? tokens.text : tokens.secondary).ns
    }

    override func layout() {
        super.layout()
        outline.surround(bounds)
        face.frame = bounds
        edge.frame = bounds
        name.place(x: 0, midY: bounds.midY, width: bounds.width)
    }
}

/// A symbol that a project may have.
final class SymbolCell: ChoiceCell {
    let symbol: WorkspaceSymbol
    /// The one chosen for the project, which an icon shows in once it is chosen.
    var accent: WorkspaceAccent? { didSet { if accent != oldValue { drawing.needsDisplay = true } } }
    private let ring: FocusOutline
    /// The same ring again, above the shadow of the face, which would darken it.
    private let ringOverShadow: FocusOutline
    private let keyboardRing: FocusOutline
    private let face: SurfaceView
    private lazy var drawing = FaceView { [unowned self] in drawSymbol() }

    init(_ symbol: WorkspaceSymbol, theme: Theme) {
        typealias F = Metrics.WorkspaceForm
        let accent = Tokens.of(theme).accent.ns
        self.symbol = symbol
        ring = FocusOutline(color: accent, radius: F.cellRadius)
        ringOverShadow = FocusOutline(color: accent, radius: F.cellRadius, isHollow: true)
        keyboardRing = FocusOutline(color: accent, radius: F.cellRadius, gap: F.keyboardGap)
        face = SurfaceView(.raised, radius: F.cellRadius, theme: theme)
        super.init(label: symbol.spokenName, theme: theme)
        for view in [ring, face, ringOverShadow, drawing, keyboardRing] { addSubview(view) }
        showLook()
    }

    override var size: CGSize { CGSize(width: Metrics.WorkspaceForm.cell, height: Metrics.WorkspaceForm.cell) }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        face.theme = theme
        for ring in [ring, ringOverShadow, keyboardRing] { ring.color = tokens.accent.ns }
    }

    override func showLook() {
        ring.isHidden = !isChosen
        ringOverShadow.isHidden = !isChosen
        face.isHidden = !isChosen
        keyboardRing.isHidden = !hasRing
        drawing.needsDisplay = true
    }

    override func layout() {
        super.layout()
        for ring in [ring, ringOverShadow, keyboardRing] { ring.surround(bounds) }
        face.frame = bounds
        drawing.frame = bounds
    }

    private func drawSymbol() {
        typealias F = Metrics.WorkspaceForm
        if !isChosen, let highlight = Surface.pointer(look, tokens.theme) {
            highlight.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: F.cellRadius, yRadius: F.cellRadius).fill()
        }
        if let strongEdge { drawEdge(strongEdge, radius: F.cellRadius) }
        let place = CGRect(x: bounds.midX - F.symbol / 2, y: bounds.midY - F.symbol / 2, width: F.symbol, height: F.symbol)
        // An emoji is already a drawing in color, and its disc would hide what chosen looks like.
        let isIcon = if case .icon = symbol { true } else { false }
        WorkspaceMark(symbol: symbol, accent: isChosen && isIcon ? accent : nil)
            .draw(in: place, color: isChosen ? tokens.blue : tokens.secondary, theme: tokens.theme)
    }
}

/// A color that a project may have.
final class SwatchCell: ChoiceCell {
    let accent: WorkspaceAccent
    private let ring: FocusOutline
    private let keyboardRing: FocusOutline
    private lazy var drawing = FaceView { [unowned self] in drawColor() }

    init(_ accent: WorkspaceAccent, theme: Theme) {
        typealias F = Metrics.WorkspaceForm
        let color = Tokens.of(theme).accent.ns
        self.accent = accent
        ring = FocusOutline(color: color, gap: F.swatchRing)
        keyboardRing = FocusOutline(color: color, gap: F.swatchKeyboardGap)
        super.init(label: accent.spokenName, theme: theme)
        for view in [drawing, ring, keyboardRing] { addSubview(view) }
        showLook()
    }

    override var size: CGSize { CGSize(width: Metrics.WorkspaceForm.swatch, height: Metrics.WorkspaceForm.swatch) }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        for ring in [ring, keyboardRing] { ring.color = tokens.accent.ns }
    }

    override func showLook() {
        ring.isHidden = !isChosen
        keyboardRing.isHidden = !hasRing
        drawing.needsDisplay = true
    }

    override func layout() {
        super.layout()
        for ring in [ring, keyboardRing] { ring.surround(bounds) }
        drawing.frame = bounds
    }

    private func drawColor() {
        let circle = NSBezierPath(ovalIn: bounds)
        accent.swatch.ns.setFill()
        circle.fill()
        if let highlight = Surface.pointer(look, tokens.theme) {
            highlight.ns.setFill()
            circle.fill()
        }
        // The color itself may be too close to the one of the card.
        drawEdge(strongEdge ?? accent.mark(tokens.theme), radius: bounds.width / 2)
    }
}

extension WorkspaceSymbol {
    /// To VoiceOver.
    var spokenName: String {
        switch self {
        case .icon(let icon): icon.spokenName
        case .emoji("🍕"): "Pizza"
        case .emoji("🛒"): "Carrinho de compras"
        case .emoji("🚀"): "Foguete"
        case .emoji("🎨"): "Paleta de tintas"
        case .emoji("🧪"): "Tubo de ensaio"
        case .emoji("📊"): "Gráfico"
        case .emoji("📚"): "Livros"
        case .emoji("🎓"): "Capelo"
        case .emoji("🌿"): "Erva"
        case .emoji("🏠"): "Casa"
        case .emoji("🎧"): "Fones de ouvido"
        case .emoji("🔧"): "Chave inglesa"
        // VoiceOver has a name for each one.
        case .emoji(let text): text
        }
    }
}

extension WorkspaceIcon {
    var spokenName: String {
        switch self {
        case .box: "Caixa"
        case .chart: "Gráfico"
        case .book: "Livro"
        case .graduation: "Capelo"
        case .leaf: "Folha"
        case .folder: "Pasta"
        case .terminal: "Terminal"
        case .star: "Estrela"
        case .globe: "Globo"
        case .gear: "Engrenagem"
        case .bolt: "Raio"
        case .heart: "Coração"
        }
    }
}

extension WorkspaceAccent {
    var spokenName: String {
        switch self {
        case .sky: "Azul"
        case .lagoon: "Turquesa"
        case .grass: "Verde"
        case .sun: "Amarelo"
        case .clay: "Laranja"
        case .rose: "Rosa"
        case .violet: "Roxo"
        }
    }
}
