import AppKit

/// Scrollable list of running programs shown inside quit and version-mismatch dialogs.
/// Up to six rows, the list grows with the dialog; past six (or in a short window), it scrolls with a fade on any edge that
/// still has more rows.
final class ProgramListView: DialogListView {
    let rows: [ProgramRowView]
    var items: [ProgramList.Item] { rows.map(\.item) }
    override var documentHeight: CGFloat { CGFloat(rows.count) * measures.row }
    override var naturalHeight: CGFloat {
        rows.count <= Metrics.Dialog.programMaxUnscrolledRows ? documentHeight : (measures.row * Metrics.Modal.shownRows).rounded()
    }
    override var step: CGFloat { measures.row }

    init(items: [ProgramList.Item], theme: Theme) {
        rows = items.map { ProgramRowView($0, theme: theme) }
        super.init(theme: theme)
        rows.forEach { documentView.addSubview($0) }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        rows.forEach { $0.apply(theme) }
    }

    override func measuresChanged() { rows.forEach { $0.measures = measures } }

    override func layoutRows(width: CGFloat) {
        for (index, row) in rows.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(index) * measures.row, width: width, height: measures.row)
            row.layoutSubtreeIfNeeded()
        }
    }
}

/// Shared scroll area inside a dialog. The scrollbar stays above both fades.
class DialogListView: NSView {
    let scrollView = NSScrollView(frame: .zero)
    let documentView: NSView = FlippedContainerView(frame: .zero)
    private let topFade: FadeEdgeView
    private let bottomFade: FadeEdgeView
    private let focus: FocusOutline
    var documentHeight: CGFloat { 0 }
    var fadeHeight: CGFloat { Metrics.Dialog.programListFade }
    /// With nothing left to scroll, or up to where the design has it scroll. Call `measure` first.
    var naturalHeight: CGFloat { documentHeight }
    var step: CGFloat { measures.textLine }
    /// Of the card it is in.
    var measures = Metrics.Modal.regular {
        didSet {
            guard measures != oldValue else { return }
            measuresChanged()
            needsLayout = true
        }
    }
    func measuresChanged() {}
    func measure(width: CGFloat) {}
    func layoutRows(width: CGFloat) {}

    init(theme: Theme) {
        focus = FocusOutline(color: Tokens.of(theme).accent.ns, radius: Metrics.Radius.checkBox, gap: Metrics.border)
        topFade = FadeEdgeView(edge: .top, theme: theme)
        bottomFade = FadeEdgeView(edge: .bottom, theme: theme)
        super.init(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.documentView = documentView
        addSubview(scrollView)
        focus.isHidden = true
        addSubview(focus)
        // Above the scrolled rows and below the overlay scrollbar so the fade never dims the scroller.
        scrollView.addSubview(topFade, positioned: .above, relativeTo: scrollView.contentView)
        scrollView.addSubview(bottomFade, positioned: .above, relativeTo: scrollView.contentView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { canScroll }
    override func becomeFirstResponder() -> Bool {
        focus.isHidden = false
        return true
    }
    override func resignFirstResponder() -> Bool {
        focus.isHidden = true
        return true
    }

    var fadeViews: [NSView] { [topFade, bottomFade] }
    var visibleHeight: CGFloat { scrollView.contentView.bounds.height }
    var scrollOffset: CGFloat { scrollView.contentView.bounds.minY }
    var maxScrollOffset: CGFloat { max(0, documentHeight - visibleHeight) }
    var canScroll: Bool { documentHeight > visibleHeight + Metrics.Dialog.programScrollSlack }
    var showsTopFade: Bool { !topFade.isHidden }
    var showsBottomFade: Bool { !bottomFade.isHidden }

    func apply(_ theme: Theme) {
        focus.color = Tokens.of(theme).accent.ns
        topFade.apply(theme)
        bottomFade.apply(theme)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        scrollView.tile()
        let contentWidth = max(0, scrollView.contentSize.width)
        documentView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: documentHeight)
        focus.surround(bounds)
        layoutRows(width: contentWidth)
        let clamped = min(max(0, scrollOffset), maxScrollOffset)
        if clamped != scrollOffset {
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: clamped))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.reflectScrolledClipView(scrollView.contentView)
            updateFades()
        }
        let content = scrollView.contentView.frame
        let fadeHeight = min(self.fadeHeight, content.height / 2)
        let topY = scrollView.isFlipped ? content.minY : content.maxY - fadeHeight
        let bottomY = scrollView.isFlipped ? content.maxY - fadeHeight : content.minY
        topFade.frame = CGRect(x: content.minX, y: topY, width: content.width, height: fadeHeight)
        bottomFade.frame = CGRect(x: content.minX, y: bottomY, width: content.width, height: fadeHeight)
        if let scroller = scrollView.verticalScroller, scroller.superview === scrollView {
            scrollView.addSubview(topFade, positioned: .below, relativeTo: scroller)
            scrollView.addSubview(bottomFade, positioned: .below, relativeTo: scroller)
        }
    }

    // MARK: Scrolling

    func scroll(by delta: CGFloat) { scroll(to: scrollOffset + delta) }

    func scrollPage(down: Bool) {
        let page = max(step, visibleHeight - step)
        scroll(by: down ? page : -page)
    }

    func scroll(to target: CGFloat) {
        let clamped = min(max(0, target), maxScrollOffset)
        guard clamped != scrollOffset else { return }
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @objc private func clipBoundsChanged(_ notification: Notification) { updateFades() }

    private func updateFades() {
        let slack = Metrics.Dialog.programScrollSlack
        let top = scrollOffset
        topFade.isHidden = !canScroll || top <= slack
        bottomFade.isHidden = !canScroll || top + visibleHeight >= documentHeight - slack
    }
}

/// One row of `ProgramListView`: program name on the left, folder name on the right, both middle-truncated with full tooltips.
final class ProgramRowView: NSView {
    let item: ProgramList.Item
    let nameLabel: TextLabel
    let folderLabel: TextLabel
    /// `TextLabel` returns `nil` in `hitTest`, so these containers carry the hover tooltips for each column.
    let nameArea: NSView = FlippedContainerView(frame: .zero)
    let folderArea: NSView = FlippedContainerView(frame: .zero)
    var measures = Metrics.Modal.regular {
        didSet {
            guard measures != oldValue else { return }
            for label in [nameLabel, folderLabel] { label.font = measures.textFont }
            needsLayout = true
        }
    }

    init(_ item: ProgramList.Item, theme: Theme) {
        self.item = item
        let tokens = Tokens.of(theme)
        let font = Metrics.Modal.regular.textFont
        nameLabel = TextLabel(item.name, font: font, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        folderLabel = TextLabel(
            item.folder, font: font, color: tokens.secondary.ns, truncation: .byTruncatingMiddle
        )
        super.init(frame: .zero)
        nameLabel.setAccessibilityElement(false)
        folderLabel.setAccessibilityElement(false)
        nameArea.setAccessibilityElement(false)
        folderArea.setAccessibilityElement(false)
        nameArea.toolTip = item.name
        folderArea.toolTip = item.fullFolder
        nameArea.addSubview(nameLabel)
        folderArea.addSubview(folderLabel)
        addSubview(nameArea)
        addSubview(folderArea)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue("\(item.name), \(item.folder)")
        if item.fullFolder != item.folder { setAccessibilityHelp(item.fullFolder) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        let tokens = Tokens.of(theme)
        nameLabel.color = tokens.text.ns
        folderLabel.color = tokens.secondary.ns
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        let folderX = min(measures.scaled(Metrics.Modal.folderX), (bounds.width / 2).rounded())
        let nameWidth = max(0, folderX - D.programColumnGap)
        let folderWidth = max(0, bounds.width - folderX)
        nameArea.frame = CGRect(x: 0, y: 0, width: nameWidth, height: bounds.height)
        folderArea.frame = CGRect(x: folderX, y: 0, width: folderWidth, height: bounds.height)
        nameLabel.text = fitMiddle(item.name, width: nameWidth, font: nameLabel.font)
        folderLabel.text = fitMiddle(item.folder, width: folderWidth, font: folderLabel.font)
        let textMidY = measures.textLine / 2
        nameLabel.place(x: 0, midY: textMidY, width: nameWidth)
        folderLabel.place(x: 0, midY: textMidY, width: folderWidth)
    }
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

private final class FadeEdgeView: NSView {
    enum Edge { case top, bottom }

    private let edge: Edge
    private var tokens: Tokens

    init(edge: Edge, theme: Theme) {
        self.edge = edge
        tokens = .of(theme)
        super.init(frame: .zero)
        setAccessibilityElement(false)
        isHidden = true
        // A gradient between two points paints all of the strip across them, also out of the view.
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let opaque = tokens.listEnd.ns
        let clear = tokens.listEnd.ns(0)
        let start = edge == .top ? CGPoint(x: 0, y: 0) : CGPoint(x: 0, y: bounds.height)
        let end = edge == .top ? CGPoint(x: 0, y: bounds.height) : CGPoint(x: 0, y: 0)
        NSGradient(starting: opaque, ending: clear)?.draw(from: start, to: end, options: [])
    }
}
