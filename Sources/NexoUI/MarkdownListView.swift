import AppKit
import NexoCanvas

/// The Markdown files of a folder, for the person to open one.
final class MarkdownListView: CardModalView {
    struct Row: Equatable {
        enum Target: Equatable {
            /// Already on the canvas.
            case note(UUID)
            /// With its whole path.
            case file(String)
        }

        let target: Target
        let name: String
        let detail: String
    }

    enum Answer: Equatable {
        case open(Row.Target)
        /// Somewhere else on the Mac.
        case choose
    }

    let folder: TextLabel
    let list: MarkdownRows
    let emptyIcon: IconImage
    /// In the place of the rows, when there are none.
    let empty: TextLabel
    let emptyDetail: TextLabel
    /// What went wrong with the one the person chose.
    let problem: TextLabel

    init(folder name: String, theme: Theme, onAnswer: @escaping (Answer?) -> Void) {
        let tokens = Tokens.of(theme)
        folder = TextLabel(name, font: Fonts.fileName, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        list = MarkdownRows(theme: theme)
        emptyIcon = IconImage(.note, theme: theme)
        empty = TextLabel(font: Fonts.noFiles, color: tokens.text.ns, centered: true)
        emptyDetail = TextLabel(font: Fonts.fileDetail, color: tokens.secondary.ns, centered: true)
        problem = TextLabel(font: Fonts.fieldLabel, color: tokens.error.ns)
        super.init(
            title: "Abrir Markdown", back: "Cancelar", confirm: "Outra pasta…", style: .normal, theme: theme
        ) { onAnswer(nil) }
        for view in [folder, list, emptyIcon, empty, emptyDetail, problem] { card.addSubview(view) }
        list.onPick = { onAnswer(.open($0)) }
        confirmButton.onClick = { onAnswer(.choose) }
        show([], empty: "Procurando notas…")
        emptyIcon.isHidden = true
    }

    /// `empty` is for when there are no rows, and `detail` says something more about what there is.
    func show(_ rows: [Row], empty text: String = "Nenhuma nota nesta pasta", detail: String = "") {
        list.show(rows)
        list.isHidden = rows.isEmpty
        emptyIcon.isHidden = !rows.isEmpty
        empty.text = rows.isEmpty ? text : ""
        emptyDetail.text = rows.isEmpty ? detail : ""
        problem.text = rows.isEmpty ? "" : detail
        problem.color = tokens.secondary.ns
        needsLayout = true
        // The person may have gone to one of the buttons meanwhile.
        if window?.firstResponder === self { takeKeyboard() }
    }

    func fail(_ text: String) {
        problem.text = text
        problem.color = tokens.error.ns
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        folder.color = tokens.secondary.ns
        list.apply(theme)
        emptyIcon.apply(theme)
        empty.color = tokens.text.ns
        emptyDetail.color = tokens.secondary.ns
        problem.color = tokens.secondary.ns
    }

    override func layout() {
        super.layout()
        typealias L = Metrics.MarkdownList
        placeCard(L.size, aboveMiddle: L.aboveMiddle, titleX: L.titleX)
        let width = L.size.width - L.folderX * 2
        folder.place(x: L.folderX, midY: L.folderMiddle, width: width)
        list.frame = CGRect(
            x: L.rowsX, y: L.rowsTop, width: L.size.width - L.rowsX * 2,
            height: L.size.height - L.rowsTop - L.rowsBottom - (problem.text.isEmpty ? 0 : problem.lineHeight)
        )
        let icon = L.emptyIcon
        emptyIcon.frame = CGRect(x: (L.size.width - icon) / 2, y: L.emptyIconTop, width: icon, height: icon)
        empty.place(x: L.folderX, midY: L.emptyMiddle, width: width)
        emptyDetail.place(x: L.folderX, midY: L.emptyDetailMiddle, width: width)
        problem.place(x: L.folderX, midY: L.size.height - L.problemBottom, width: width)
        let height = Metrics.Dialog.buttonHeight, top = L.size.height - L.buttonsBottom - height
        confirmButton.frame = CGRect(x: L.buttonsX, y: top, width: L.otherWidth, height: height)
        backButton.frame = CGRect(x: L.size.width - L.buttonsX - L.cancelWidth, y: top, width: L.cancelWidth, height: height)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }
    override var stops: [NSView] { (list.isHidden ? [] : [list]) + [confirmButton, backButton] }
    override func takeKeyboard() { window?.makeFirstResponder(list.isHidden ? self : list) }
}

/// The rows, and the one that Return opens.
final class MarkdownRows: DialogListView {
    var onPick: ((MarkdownListView.Row.Target) -> Void)?
    private(set) var rows: [MarkdownRowView] = []
    private(set) var selected = 0 { didSet { showSelection() } }
    private var theme: Theme

    override init(theme: Theme) {
        self.theme = theme
        super.init(theme: theme)
        scrollView.setAccessibilityLabel("Notas da pasta")
    }

    func show(_ new: [MarkdownListView.Row]) {
        rows.forEach { $0.removeFromSuperview() }
        rows = new.enumerated().map { i, row in
            let view = MarkdownRowView(row, theme: theme)
            view.onClick = { [weak self] in self?.onPick?(row.target) }
            view.onHover = { [weak self] in self?.selected = i }
            documentView.addSubview(view)
            return view
        }
        selected = 0
        needsLayout = true
    }

    private func showSelection() { for (i, row) in rows.enumerated() { row.isSelected = i == selected } }

    override var documentHeight: CGFloat {
        typealias L = Metrics.MarkdownList
        return rows.isEmpty ? 0 : CGFloat(rows.count - 1) * L.rowStep + L.rowHeight
    }
    override var step: CGFloat { Metrics.MarkdownList.rowStep }

    override func layoutRows(width: CGFloat) {
        typealias L = Metrics.MarkdownList
        for (i, row) in rows.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(i) * L.rowStep, width: width, height: L.rowHeight)
        }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        self.theme = theme
        rows.forEach { $0.apply(theme) }
    }

    override var acceptsFirstResponder: Bool { !rows.isEmpty }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case Direction.down.key: select(selected + 1)
        case Direction.up.key: select(selected - 1)
        // Held down, it may be the one that opened this.
        case "\r", "\u{03}", " ":
            if !event.isARepeat, rows.indices.contains(selected) { rows[selected].onClick?() }
        default: nextResponder?.keyDown(with: event)
        }
    }

    private func select(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        selected = row
        let frame = rows[row].frame
        if frame.minY < scrollOffset { scroll(to: frame.minY) }
        if frame.maxY > scrollOffset + visibleHeight { scroll(to: frame.maxY - visibleHeight) }
    }
}

final class MarkdownRowView: Clickable {
    let row: MarkdownListView.Row
    var onHover: (() -> Void)?
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            setAccessibilitySelected(isSelected)
            showColors()
        }
    }
    private let name: TextLabel
    private let detail: TextLabel
    private var tokens: Tokens

    init(_ row: MarkdownListView.Row, theme: Theme) {
        self.row = row
        tokens = .of(theme)
        name = TextLabel(row.name, font: Fonts.fileName, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        detail = TextLabel(row.detail, font: Fonts.fileDetail, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        super.init(label: "\(row.name), \(row.detail)")
        for label in [name, detail] {
            label.setAccessibilityElement(false)
            addSubview(label)
        }
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        detail.color = tokens.secondary.ns
        showColors()
    }

    private func showColors() {
        name.color = (isSelected ? tokens.blue : tokens.text).ns
        needsDisplay = true
    }

    override func hoverChanged() { if isHovered { onHover?() } }

    override func layout() {
        super.layout()
        typealias L = Metrics.MarkdownList
        let width = max(0, bounds.width - L.nameX - L.arrowInset)
        name.place(x: L.nameX, midY: L.nameMiddle, width: width)
        detail.place(x: L.nameX, midY: L.detailMiddle, width: width)
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias L = Metrics.MarkdownList
        if isSelected {
            tokens.selectedRowBackground.ns.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: L.rowRadius, yRadius: L.rowRadius).fill()
        }
        Icon.note.draw(
            in: CGRect(x: L.iconX, y: (bounds.height - L.icon) / 2, width: L.icon, height: L.icon),
            color: (isSelected ? tokens.blue : tokens.secondary).ns
        )
        Icon.arrow.draw(
            in: CGRect(x: bounds.width - L.arrowInset, y: (bounds.height - L.arrow) / 2, width: L.arrow, height: L.arrow),
            color: tokens.secondary.ns
        )
    }
}

/// An icon that does nothing.
final class IconImage: NSView {
    private let icon: Icon
    private var tokens: Tokens

    init(_ icon: Icon, theme: Theme) {
        self.icon = icon
        tokens = .of(theme)
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds, color: tokens.secondary.ns) }
}
