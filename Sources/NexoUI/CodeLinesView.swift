import AppKit
import NexoCanvas
import NexoProtocol

/// Lines of code that scroll both ways. Only the ones in view are made, so that a file with tens of thousands of them opens as
/// fast as a small one.
final class CodeLinesView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    struct Look {
        let font: NSFont
        let lineHeight: CGFloat
        let textInset: CGFloat
        /// Of the place of the sign, before the text.
        let sign: CGFloat
    }

    /// Of what changed in a file, whichever card shows it.
    static var changesLook: Look {
        typealias D = Metrics.Diff
        return Look(font: Fonts.comparedLine, lineHeight: D.codeLineHeight, textInset: D.codeTextInset, sign: D.codeSign)
    }

    let table = CodeTable(frame: .zero)
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("line"))
    private(set) var rows: [CodeRow] = []
    private var look: Look
    private var textWidth: CGFloat = 0
    /// Of the comparison, when that is what this shows.
    private var file: DiffFile?
    /// Goes to the middle as soon as there is a size.
    private var firstRow: Int?
    private var tokens: Tokens

    init(look: Look, theme: Theme) {
        self.look = look
        tokens = .of(theme)
        super.init(frame: .zero)
        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        table.style = .plain
        table.headerView = nil
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAutomaticRowHeights = false
        table.refusesFirstResponder = true
        column.minWidth = 0
        column.maxWidth = .greatestFiniteMagnitude
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        documentView = table
        showColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `fit` comes after it. Starts at the top, or with `firstRow` in the middle when it would not be in view.
    func show(_ rows: [CodeRow], look: Look, firstRow: Int = 0) {
        file = nil
        self.rows = rows
        self.look = look
        self.firstRow = firstRow
        // As wide as the label says it needs, also when its measure goes a little over a whole point.
        textWidth = (Self.width(of: rows.map(\.text), look.font) + Metrics.Text.slack).rounded(.up) + look.textInset * 2 + look.sign
        table.rowHeight = look.lineHeight
        table.reloadData()
        superview?.needsLayout = true
    }

    /// What changed in a file of the comparison. The same one again stays where the person left it.
    func show(changesOf file: DiffFile?) {
        guard file != self.file else { return }
        table.setAccessibilityLabel(file?.path)
        show(file.map(CodeRow.rows) ?? [], look: Self.changesLook)
        self.file = file
    }

    /// Of the longest one. Measuring tens of thousands of lines would take seconds: only the ones that may be the longest are,
    /// and of the rest it is enough that they are not wider than this.
    static func width(of lines: [String], _ font: NSFont) -> CGFloat {
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let letter = width("0"), limits = lines.map { CGFloat(columns(of: $0)) * letter }
        var longest: CGFloat = 0
        for (place, index) in limits.indices.sorted(by: { limits[$0] > limits[$1] }).enumerated() {
            guard limits[index] > longest else { break }
            if place == measuredLines { return limits[index] }
            longest = max(longest, width(lines[index]))
        }
        return longest
    }

    static let measuredLines = 32

    /// At the most, in letters of the same width: a letter of the east takes up to two of them, and an emoji more than that.
    private static func columns(of text: String) -> Int {
        var count = 0
        for byte in text.utf8 where byte & 0xC0 != 0x80 { count += byte < 0xE0 ? 1 : byte < 0xF0 ? 2 : 3 }
        return count
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        showColors()
        table.reloadData()
    }

    private func showColors() {
        table.backgroundColor = tokens.diffContextBackground.ns
    }

    /// With the final size. Every line is at least as wide as what is in view.
    func fit() {
        guard contentSize.height > 0 else { return }
        table.tile()
        tile()
        let width = max(contentSize.width, textWidth)
        if column.width != width {
            column.width = width
            // Before any scroll. Otherwise the place of the last file, when it was to the side, can leave this one out of view.
            table.tile()
        }
        guard let row = firstRow else { return }
        firstRow = nil
        let height = look.lineHeight, end = CGFloat(rows.count) * height - contentSize.height
        let isInView = CGFloat(row + 1) * height <= contentSize.height
        let middle = CGFloat(row) * height + height / 2 - contentSize.height / 2
        contentView.scroll(to: CGPoint(x: 0, y: isInView ? 0 : max(0, min(middle, end))))
        reflectScrolledClipView(contentView)
    }

    /// With a key of whoever has the keyboard. At once, also without Reduce Motion. Up and down are for the files.
    func scroll(with key: String?) {
        // A line of one page is still in view in the next.
        let page = max(look.lineHeight, contentSize.height - look.lineHeight), step = Metrics.Diff.codeStep
        var place = contentView.bounds.origin
        switch key {
        case String(UnicodeScalar(NSPageDownFunctionKey)!): place.y += page
        case String(UnicodeScalar(NSPageUpFunctionKey)!): place.y -= page
        case String(UnicodeScalar(NSHomeFunctionKey)!): place.y = 0
        case String(UnicodeScalar(NSEndFunctionKey)!): place.y = .greatestFiniteMagnitude
        case Direction.right.key: place.x += step
        case Direction.left.key: place.x -= step
        default: return
        }
        contentView.scroll(to: CGPoint(
            x: max(0, min(place.x, table.frame.width - contentSize.width)),
            y: max(0, min(place.y, table.frame.height - contentSize.height))
        ))
        reflectScrolledClipView(contentView)
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let line = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? CodeLine ?? CodeLine()
        line.identifier = column.identifier
        line.show(rows[row], look: look, tokens: tokens)
        return line
    }
}

/// Only shows. The keyboard and the clicks are for whoever has it.
final class CodeTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func mouseDown(with event: NSEvent) { nextResponder?.mouseDown(with: event) }
}

final class CodeLine: NSView {
    let label = TextLabel(font: Fonts.comparedLine, color: Tokens.of(.light).text.ns)
    let sign = TextLabel(font: Fonts.comparedLine, color: Tokens.of(.light).text.ns)
    private var background: NSColor?
    private var look: CodeLinesView.Look?
    private var isAfterSign = false

    init() {
        super.init(frame: .zero)
        // The name of the branch above it, or the list of the files, already says what it is.
        sign.setAccessibilityElement(false)
        for label in [sign, label] { addSubview(label) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: CodeRow, look: CodeLinesView.Look, tokens: Tokens) {
        self.look = look
        label.text = row.text
        label.font = row.isHeading ? Fonts.strongControl : look.font
        label.color = row.foreground(tokens).ns
        label.leadIn = row.ownSign.map { (prefix: $0, font: look.font, color: row.signColor(tokens).ns) }
        sign.isHidden = row.sign == nil
        sign.text = row.sign ?? ""
        sign.font = look.font
        sign.color = row.signColor(tokens).ns
        isAfterSign = row.isAfterSign
        background = row.background(tokens).ns
        needsLayout = true
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    /// The table makes a line before it has the width of the longest one.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let look else { return }
        let start = look.textInset + (isAfterSign ? look.sign : 0)
        label.place(x: start, midY: bounds.midY, width: max(0, bounds.width - start - look.textInset), isExact: true)
        sign.place(x: look.textInset, midY: bounds.midY, width: look.sign, isExact: true)
    }

    override func draw(_ dirtyRect: NSRect) {
        background?.setFill()
        bounds.fill()
    }
}
