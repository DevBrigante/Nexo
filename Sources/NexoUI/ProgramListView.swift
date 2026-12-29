import AppKit

/// Scrollable list of running programs shown inside quit and version-mismatch dialogs.
/// Up to six rows, the list grows with the dialog; past six (or in a short window), it scrolls with a fade on any edge that
/// still has more rows.
final class ProgramListView: NSView {
    let scrollView = NSScrollView(frame: .zero)
    let rows: [ProgramRowView]
    private let documentView = FlippedContainerView(frame: .zero)
    private let topFade: FadeEdgeView
    private let bottomFade: FadeEdgeView

    init(items: [ProgramList.Item], heading: String, theme: Theme) {
        rows = items.map { ProgramRowView($0, theme: theme) }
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
        scrollView.setAccessibilityLabel(heading)
        rows.forEach { documentView.addSubview($0) }
        for view in [scrollView, topFade, bottomFade] { addSubview(view) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var items: [ProgramList.Item] { rows.map(\.item) }
    var documentHeight: CGFloat { CGFloat(rows.count) * Metrics.Dialog.programRowHeight }
    var visibleHeight: CGFloat { scrollView.contentView.bounds.height }
    var scrollOffset: CGFloat { scrollView.contentView.bounds.minY }
    var maxScrollOffset: CGFloat { max(0, documentHeight - visibleHeight) }
    var canScroll: Bool { documentHeight > visibleHeight + Metrics.Dialog.programScrollSlack }
    var showsTopFade: Bool { !topFade.isHidden }
    var showsBottomFade: Bool { !bottomFade.isHidden }

    var naturalHeight: CGFloat {
        typealias D = Metrics.Dialog
        return rows.count <= D.programMaxUnscrolledRows ? documentHeight : D.programListHeight
    }

    func apply(_ theme: Theme) {
        rows.forEach { $0.apply(theme) }
        topFade.apply(theme)
        bottomFade.apply(theme)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        typealias D = Metrics.Dialog
        scrollView.frame = bounds
        scrollView.tile()
        let contentWidth = max(0, scrollView.contentSize.width)
        documentView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: documentHeight)
        for (index, row) in rows.enumerated() {
            row.frame = CGRect(
                x: 0, y: CGFloat(index) * D.programRowHeight, width: contentWidth, height: D.programRowHeight
            )
            row.layoutSubtreeIfNeeded()
        }
        let clamped = min(max(0, scrollOffset), maxScrollOffset)
        if clamped != scrollOffset { scrollView.contentView.scroll(to: CGPoint(x: 0, y: clamped)) }
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let fadeHeight = min(D.programListFade, bounds.height / 2)
        topFade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: fadeHeight)
        bottomFade.frame = CGRect(x: 0, y: bounds.height - fadeHeight, width: bounds.width, height: fadeHeight)
        updateFades()
    }

    // MARK: Scrolling

    func scroll(by delta: CGFloat) { scroll(to: scrollOffset + delta) }

    func scrollPage(down: Bool) {
        let step = max(Metrics.Dialog.programRowHeight, visibleHeight - Metrics.Dialog.programRowHeight)
        scroll(by: down ? step : -step)
    }

    func scroll(to target: CGFloat) {
        let clamped = min(max(0, target), maxScrollOffset)
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateFades()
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
    let nameArea: NSView = FlippedContainerView(frame: .zero)
    let folderArea: NSView = FlippedContainerView(frame: .zero)

    init(_ item: ProgramList.Item, theme: Theme) {
        self.item = item
        let tokens = Tokens.of(theme)
        nameLabel = TextLabel(item.name, font: Fonts.secondaryText, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        folderLabel = TextLabel(
            item.folder, font: Fonts.secondaryText, color: tokens.secondary.ns, truncation: .byTruncatingMiddle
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
        let folderX = min(D.programFolderX, (bounds.width / 2).rounded())
        let nameWidth = max(0, folderX - D.programColumnGap)
        let folderWidth = max(0, bounds.width - folderX)
        nameArea.frame = CGRect(x: 0, y: 0, width: nameWidth, height: bounds.height)
        folderArea.frame = CGRect(x: folderX, y: 0, width: folderWidth, height: bounds.height)
        let textMidY = (Fonts.secondaryText.pointSize * Metrics.Text.lineHeight) / 2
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
        let opaque = tokens.dialogBackground.ns
        let clear = tokens.dialogBackground.ns(0)
        let start = edge == .top ? CGPoint(x: 0, y: 0) : CGPoint(x: 0, y: bounds.height)
        let end = edge == .top ? CGPoint(x: 0, y: bounds.height) : CGPoint(x: 0, y: 0)
        NSGradient(starting: opaque, ending: clear)?.draw(from: start, to: end, options: [])
    }
}
