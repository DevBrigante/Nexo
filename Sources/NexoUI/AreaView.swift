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
    /// Whether this empty area is selected on the canvas (for example, to remove with Delete).
    var isSelected = false
    /// Where the branch started, while the area is empty. `nil` when nobody knows.
    var origin: String?
    /// Lightweight diff summary (`+24  −8`) shown next to the branch label when available.
    var diffSummary: WorktreeDiffSummary? = nil
    /// The worktree is still being made, and no terminal opens in it.
    var isPreparing = false
}

/// Draws the label above a worktree area. While it is empty, draws its place, with the label and the path inside.
///
/// Sits behind all terminal frames inside `areasLayer`, scales with the camera and never takes clicks.
final class AreaView: NSView {
    let areaID: UUID?
    let titleLabel: TextLabel
    let originLabel: TextLabel
    let diffLabel: TextLabel
    let pathLabel: TextLabel
    let statusLabel: TextLabel
    /// Only while the worktree is being made.
    private var mark: NSHostingView<WorkingMark>?
    private let outline: FocusOutline
    private(set) var areaFrame: CGRect
    private(set) var isEmpty: Bool
    private(set) var isHighlighted: Bool
    private(set) var isActive: Bool
    private(set) var isSelected: Bool
    private(set) var isPreparing: Bool
    var hasRing: Bool { !outline.isHidden }
    /// The path hides while the terminal tool is active.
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
        isSelected = display.isSelected
        isPreparing = display.isPreparing
        self.showsEmptyContent = showsEmptyContent
        fullTitle = display.title
        isDetached = display.isDetached
        fullFolder = display.folder
        diffSummary = display.diffSummary
        tokens = .of(theme)
        outline = FocusOutline(color: tokens.accent.ns, radius: Metrics.Area.radius, gap: 2, isHollow: true)
        titleLabel = TextLabel(font: Fonts.areaLabel, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        pathLabel = TextLabel(
            font: Fonts.emptyPath, color: tokens.secondary.ns, centered: true, truncation: .byTruncatingMiddle
        )
        originLabel = TextLabel(font: Fonts.areaOrigin, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        diffLabel = TextLabel(font: Fonts.areaDiff, color: tokens.secondary.ns)
        statusLabel = TextLabel(font: Fonts.areaStatus, color: tokens.text.ns, centered: true, truncation: .byTruncatingMiddle)
        super.init(frame: Self.viewFrame(for: display.areaFrame, isEmpty: display.isEmpty))
        outline.isHidden = !showsOutline
        addSubview(outline)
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

    private var showsOutline: Bool { isEmpty && isSelected && !isPreparing }
    private var iconColor: NSColor { (isHighlighted || showsOutline ? tokens.blue : tokens.secondary).ns }
    /// Without a branch it is a warning, also when the area is the active one, and then the icon says that.
    private var titleColor: NSColor { isDetached ? tokens.warning.ns : iconColor }

    func update(_ display: AreaDisplay) {
        areaFrame = display.areaFrame
        isEmpty = display.isEmpty
        isHighlighted = display.isHighlighted
        isActive = display.isActive
        isSelected = display.isSelected
        fullTitle = display.title
        isDetached = display.isDetached
        fullFolder = display.folder
        diffSummary = display.diffSummary
        isPreparing = display.isPreparing
        outline.isHidden = !showsOutline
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
        outline.color = tokens.accent.ns
        titleLabel.color = titleColor
        originLabel.color = tokens.secondary.ns
        showDiff(diffSummary)
        pathLabel.color = tokens.secondary.ns
        statusLabel.color = tokens.text.ns
        mark?.rootView = WorkingMark(size: Metrics.Area.mark, tokens: tokens)
        needsDisplay = true
    }

    private func showOrigin(_ origin: String?) {
        originLabel.text = isEmpty ? origin.map { "a partir de " + $0 } ?? "" : ""
        originLabel.isHidden = originLabel.text.isEmpty
    }

    private func showDiff(_ summary: WorktreeDiffSummary?) {
        let text = (!isEmpty && !isPreparing && !isDetached) ? summary.flatMap(WorktreePresentation.areaSummary) : nil
        diffLabel.color = tokens.error.ns
        diffLabel.leadIn = ("+\(summary?.addedLines ?? 0)", diffLabel.font, tokens.success.ns)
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
        if isEmpty { DeskMarks.drawArea(box, isInUse: isHighlighted || showsOutline, tokens) }
        DeskIcon.branch.draw(
            in: CGRect(x: labelX, y: labelMiddle - A.labelIcon / 2, width: A.labelIcon, height: A.labelIcon), color: iconColor
        )
    }

    /// The area without terminals, below the strip where the label of the others is.
    private var box: CGRect { CGRect(x: 0, y: CanvasMetrics.areaLabel, width: areaFrame.width, height: areaFrame.height) }
    /// Where the name ends.
    var nameEnd: CGFloat { titleLabel.frame.minX + titleLabel.naturalWidth }
    private var labelX: CGFloat { isEmpty ? Metrics.Area.innerLabelX : Metrics.Area.labelX }
    private var labelMiddle: CGFloat { isEmpty ? box.minY + Metrics.Area.innerLabelMiddle : Metrics.Area.labelMiddle }

    private func updateAccessibility() {
        var parts = [isPreparing ? "Preparando \(fullTitle)…" : (isDetached ? "\(fullTitle), HEAD destacado" : fullTitle)]
        if !diffLabel.isHidden, let diffSummary {
            parts.append(WorktreePresentation.spokenLineCounts(added: diffSummary.addedLines, removed: diffSummary.removedLines))
        }
        if isActive { parts.append("área ativa") }
        if isEmpty && !isPreparing { parts.append("vazia") }
        setAccessibilityLabel(parts.joined(separator: ", "))
        setAccessibilitySelected(showsOutline)
    }

    private func updateEmptyVisibility() {
        // With the tool on there is still no place for a terminal here.
        let isPreparing = isPreparing && isEmpty
        pathLabel.isHidden = !isEmpty || !(showsEmptyContent || isPreparing)
        statusLabel.isHidden = !isPreparing
        if !isPreparing {
            mark?.removeFromSuperview()
            mark = nil
        } else if mark == nil {
            let mark = NSHostingView(rootView: WorkingMark(size: Metrics.Area.mark, tokens: tokens))
            // It goes with the canvas, also below the title bar.
            mark.safeAreaRegions = []
            addSubview(mark)
            self.mark = mark
        }
        placeLabels()
        needsDisplay = true
    }

    private func placeLabels() {
        typealias A = Metrics.Area
        outline.surround(box)
        let titleX = labelX + A.labelIcon + A.labelGap, midY = labelMiddle
        let end = bounds.width - (isEmpty ? A.innerLabelX : 0)
        let titleWidth = max(0, end - titleX)
        // The name gives way, and the rest stays whole.
        let ending = isDetached ? Self.detachedEnding : ""
        let endingWidth = (ending as NSString).size(withAttributes: [.font: titleLabel.font]).width.rounded(.up)
        titleLabel.text = fitMiddle(fullTitle, width: max(0, titleWidth - endingWidth), font: titleLabel.font) + ending
        titleLabel.accessibleText = fullTitle + ending
        titleLabel.place(x: titleX, midY: midY, width: titleWidth)
        if !originLabel.isHidden {
            let originX = titleX + titleLabel.naturalWidth + A.originGap
            originLabel.place(x: originX, midY: midY, width: max(0, end - originX))
        }
        if !diffLabel.isHidden {
            let diffX = titleX + titleLabel.naturalWidth + A.diffGap
            diffLabel.place(x: diffX, midY: midY, width: max(0, end - diffX))
        }

        let textWidth = max(0, box.width - A.pathPadding * 2)
        if !pathLabel.isHidden {
            pathLabel.text = fitMiddle(fullFolder, width: textWidth, font: pathLabel.font)
            pathLabel.accessibleText = fullFolder
            let middle = isPreparing ? A.preparingPathMiddle : A.pathMiddle
            pathLabel.place(x: A.pathPadding, midY: box.midY + middle, width: textWidth)
        }

        if !statusLabel.isHidden {
            statusLabel.text = "Preparando \(fullTitle)…"
            statusLabel.place(x: A.pathPadding, midY: box.midY + A.statusMiddle, width: textWidth)
            mark?.frame = CGRect(
                x: box.midX - A.mark / 2, y: box.midY + A.markMiddle - A.mark / 2, width: A.mark, height: A.mark
            )
        }
    }

    private static func viewFrame(for areaFrame: CGRect, isEmpty: Bool) -> CGRect {
        let height = isEmpty ? areaFrame.height + CanvasMetrics.areaLabel : CanvasMetrics.areaLabel
        return CGRect(x: areaFrame.minX, y: areaFrame.minY - CanvasMetrics.areaLabel, width: areaFrame.width, height: height)
    }
}
