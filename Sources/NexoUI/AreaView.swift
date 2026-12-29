import AppKit
import NexoCanvas
import NexoProtocol
import SwiftUI

/// What the canvas draws for one worktree area, in document coordinates.
struct AreaDisplay: Equatable {
    /// `nil` is the area of the project.
    let id: UUID?
    let title: String
    /// Without a branch: `title` is the start of the commit, and the label says so after it.
    let isDetached: Bool
    /// Abbreviated path, shown inside an empty area when the terminal tool is off.
    let folder: String
    /// Without the label strip above it.
    let areaFrame: CGRect
    let isEmpty: Bool
    /// Blue when it is the one in use, or the destination of a drawing in progress.
    let isHighlighted: Bool
    /// Whether this is the active area in the model, separate from the drawing highlight.
    var isActive = false
    /// Where the branch started, while the area is empty. `nil` when nobody knows.
    var origin: String?
    /// Lightweight diff summary (`+24  −8`) shown next to the branch label when available.
    var diffSummary: WorktreeDiffSummary? = nil
    /// The worktree is still being made, and no terminal opens in it.
    var isPreparing = false
}

/// Draws the label above a worktree area and, while it is empty, its dashed rectangle with folder icon and path.
///
/// Sits behind all terminal frames inside `areasLayer`, scales with the camera and never takes clicks.
final class AreaView: NSView {
    let areaID: UUID?
    let titleLabel: TextLabel
    let originLabel: TextLabel
    let diffLabel: TextLabel
    let pathLabel: TextLabel
    let statusLabel: TextLabel
    /// Only while the worktree is being made: it moves all the time.
    private var bar: NSHostingView<IndeterminateBar>?
    private(set) var areaFrame: CGRect
    private(set) var isEmpty: Bool
    private(set) var isHighlighted: Bool
    private(set) var isActive: Bool
    private(set) var isPreparing: Bool
    /// Folder icon and path hide while the terminal tool is active.
    var showsEmptyContent: Bool {
        didSet {
            guard showsEmptyContent != oldValue else { return }
            updateEmptyVisibility()
        }
    }

    private var fullTitle: String
    private var isDetached: Bool
    private var fullFolder: String
    private var diffSummary: WorktreeDiffSummary?
    private var tokens: Tokens

    init(_ display: AreaDisplay, theme: Theme, showsEmptyContent: Bool) {
        areaID = display.id
        areaFrame = display.areaFrame
        isEmpty = display.isEmpty
        isHighlighted = display.isHighlighted
        isActive = display.isActive
        isPreparing = display.isPreparing
        self.showsEmptyContent = showsEmptyContent
        fullTitle = display.title
        isDetached = display.isDetached
        fullFolder = display.folder
        diffSummary = display.diffSummary
        tokens = .of(theme)
        titleLabel = TextLabel(font: Fonts.areaLabel, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        pathLabel = TextLabel(
            font: Fonts.emptyPath, color: tokens.secondary.ns, centered: true, truncation: .byTruncatingMiddle
        )
        originLabel = TextLabel(font: Fonts.areaOrigin, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        diffLabel = TextLabel(font: Fonts.areaDiff, color: tokens.secondary.ns)
        statusLabel = TextLabel(font: Fonts.areaStatus, color: tokens.blue.ns, centered: true, truncation: .byTruncatingMiddle)
        super.init(frame: Self.viewFrame(for: display.areaFrame, isEmpty: display.isEmpty))
        for label in [titleLabel, originLabel, diffLabel, pathLabel, statusLabel] { addSubview(label) }
        titleLabel.color = titleColor
        showOrigin(display.origin)
        showDiff(display.diffSummary)
        titleLabel.setAccessibilityElement(false)
        diffLabel.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        updateAccessibility()
        updateEmptyVisibility()
        placeLabels()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let detachedEnding = "   ·   HEAD destacado"

    private var iconColor: NSColor { (isHighlighted ? tokens.blue : tokens.secondary).ns }
    /// Without a branch it is a warning, also when the area is the active one, and then the icon says that.
    private var titleColor: NSColor { isDetached ? tokens.warning.ns : iconColor }

    func update(_ display: AreaDisplay) {
        areaFrame = display.areaFrame
        isEmpty = display.isEmpty
        isHighlighted = display.isHighlighted
        isActive = display.isActive
        fullTitle = display.title
        isDetached = display.isDetached
        fullFolder = display.folder
        diffSummary = display.diffSummary
        isPreparing = display.isPreparing
        titleLabel.color = titleColor
        showOrigin(display.origin)
        showDiff(display.diffSummary)
        let targetFrame = Self.viewFrame(for: display.areaFrame, isEmpty: display.isEmpty)
        if frame != targetFrame { frame = targetFrame }
        updateAccessibility()
        updateEmptyVisibility()
        placeLabels()
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        titleLabel.color = titleColor
        originLabel.color = tokens.secondary.ns
        diffLabel.color = tokens.secondary.ns
        pathLabel.color = tokens.secondary.ns
        statusLabel.color = tokens.blue.ns
        bar?.rootView = IndeterminateBar(tokens: tokens)
        needsDisplay = true
    }

    private func showOrigin(_ origin: String?) {
        originLabel.text = isEmpty ? origin.map { "a partir de " + $0 } ?? "" : ""
        originLabel.isHidden = originLabel.text.isEmpty
    }

    private func showDiff(_ summary: WorktreeDiffSummary?) {
        let text = (!isEmpty && !isPreparing && !isDetached) ? summary.flatMap(WorktreePresentation.areaSummary) : nil
        diffLabel.text = text ?? ""
        diffLabel.isHidden = diffLabel.text.isEmpty
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        placeLabels()
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias A = Metrics.Area
        Icon.branch.draw(
            in: CGRect(x: 0, y: A.labelTop, width: A.labelIcon, height: A.labelIcon), color: iconColor
        )
        guard isEmpty else { return }
        let inset = Metrics.border / 2
        let box = CGRect(x: 0, y: CanvasMetrics.areaLabel, width: areaFrame.width, height: areaFrame.height)
        let outline = NSBezierPath(roundedRect: box.insetBy(dx: inset, dy: inset), xRadius: A.radius, yRadius: A.radius)
        tokens.emptyAreaFill.ns.setFill()
        outline.fill()
        outline.lineWidth = Metrics.border
        outline.setLineDash(A.dash, count: A.dash.count, phase: 0)
        tokens.emptyAreaBorder.ns.setStroke()
        outline.stroke()
        if !pathLabel.isHidden {
            Icon.folder.draw(
                in: CGRect(
                    x: ((box.width - A.emptyIcon) / 2).rounded(), y: box.minY + A.emptyIconTop,
                    width: A.emptyIcon, height: A.emptyIcon
                ),
                color: tokens.secondary.ns
            )
        }
    }

    private func updateAccessibility() {
        var parts = [isPreparing ? "Preparando \(fullTitle)…" : (isDetached ? "\(fullTitle), HEAD destacado" : fullTitle)]
        if !diffLabel.isHidden, let diffSummary {
            parts.append(WorktreePresentation.spokenLineCounts(added: diffSummary.addedLines, removed: diffSummary.removedLines))
        }
        if isActive { parts.append("área ativa") }
        if isEmpty && !isPreparing { parts.append("vazia") }
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    private func updateEmptyVisibility() {
        // With the tool on there is still no place for a terminal here.
        let isPreparing = isPreparing && isEmpty
        pathLabel.isHidden = !isEmpty || !(showsEmptyContent || isPreparing)
        statusLabel.isHidden = !isPreparing
        if !isPreparing {
            bar?.removeFromSuperview()
            bar = nil
        } else if bar == nil {
            let bar = NSHostingView(rootView: IndeterminateBar(tokens: tokens))
            // It moves with the canvas, also below the title bar.
            bar.safeAreaRegions = []
            addSubview(bar)
            self.bar = bar
        }
        placeLabels()
        needsDisplay = true
    }

    private func placeLabels() {
        typealias A = Metrics.Area
        let titleX = A.labelIcon + A.labelGap
        let titleWidth = max(0, bounds.width - titleX)
        // The name gives way, and the rest stays whole.
        let ending = isDetached ? Self.detachedEnding : ""
        let endingWidth = (ending as NSString).size(withAttributes: [.font: titleLabel.font]).width.rounded(.up)
        titleLabel.text = fitMiddle(fullTitle, width: max(0, titleWidth - endingWidth), font: titleLabel.font) + ending
        titleLabel.accessibleText = fullTitle + ending
        titleLabel.place(x: titleX, midY: A.labelTop + A.labelIcon / 2, width: titleWidth)
        if !originLabel.isHidden {
            let originX = titleX + titleLabel.naturalWidth + A.originGap
            originLabel.place(x: originX, midY: A.originMiddle, width: max(0, bounds.width - originX))
        }
        if !diffLabel.isHidden {
            let diffX = titleX + titleLabel.naturalWidth + A.diffGap
            diffLabel.place(x: diffX, midY: A.diffMiddle, width: max(0, bounds.width - diffX))
        }

        if !pathLabel.isHidden {
            let pathWidth = max(0, areaFrame.width - A.pathPadding * 2)
            pathLabel.text = fitMiddle(fullFolder, width: pathWidth, font: pathLabel.font)
            pathLabel.accessibleText = fullFolder
            let pathTop = CanvasMetrics.areaLabel + A.emptyIconTop + A.emptyIcon + A.pathGap
            pathLabel.place(x: A.pathPadding, midY: pathTop + A.pathHeight / 2, width: pathWidth)
        }

        if !statusLabel.isHidden {
            let width = max(0, areaFrame.width - A.statusPadding * 2)
            statusLabel.text = "Preparando \(fullTitle)…"
            statusLabel.place(x: A.statusPadding, midY: CanvasMetrics.areaLabel + A.statusMiddle, width: width)
            let barWidth = min(A.barWidth, width)
            bar?.frame = CGRect(
                x: ((areaFrame.width - barWidth) / 2).rounded(), y: CanvasMetrics.areaLabel + A.barTop, width: barWidth,
                height: Metrics.Opening.barHeight
            )
        }
    }

    private static func viewFrame(for areaFrame: CGRect, isEmpty: Bool) -> CGRect {
        let height = isEmpty ? areaFrame.height + CanvasMetrics.areaLabel : CanvasMetrics.areaLabel
        return CGRect(x: areaFrame.minX, y: areaFrame.minY - CanvasMetrics.areaLabel, width: areaFrame.width, height: height)
    }
}
