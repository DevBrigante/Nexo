import AppKit
import SwiftUI

/// What the keys and the theme do in a panel at the side of the canvas, which keeps the keyboard to itself.
@MainActor
protocol SidePanelModel: AnyObject {
    var theme: Theme { get set }
    func hideFocusRing()
    func moveFocus(step: Int)
    func activateFocused()
}

/// The card at the right of the canvas. There is one at a time: about the agents of this Mac, or about a wire.
class SidePanelHostView: NSView {
    let keys: any SidePanelModel
    private let hosting: NSView

    init(keys: any SidePanelModel, hosting: NSView) {
        self.keys = keys
        self.hosting = hosting
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) { keys.theme = theme }

    /// What is typed goes to a field in it.
    var isEditingText: Bool { false }

    /// The most it takes in this area.
    func size(in area: CGRect) -> CGSize { CGSize(width: Metrics.AgentPanel.width, height: Metrics.AgentPanel.maxHeight) }

    /// `(670, 70, 430, 636)` at `1120 × 780` and `(190, 62, 430, 352)` at `640 × 480`.
    func frame(fitting area: CGRect, endingBefore end: CGFloat? = nil) -> CGRect {
        typealias P = Metrics.AgentPanel
        typealias Z = Metrics.ZoomControls
        let isCompact = area.height < P.narrowWindowHeight
        let top = isCompact ? P.narrowTop : P.regularTop
        let bottomGap = isCompact ? P.narrowBottomGap : P.regularBottomGap
        let defaultBottom = area.height - Z.margin - Z.size.height - bottomGap
        let bottom = min(defaultBottom, end ?? area.height)
        let size = size(in: area)
        let width = min(size.width, max(0, area.width - P.rightMargin * 2))
        let height = min(size.height, max(0, bottom - top))
        return CGRect(x: area.width - P.rightMargin - width, y: top, width: width, height: height)
    }

    func place(in area: CGRect, endingBefore end: CGFloat) {
        frame = frame(fitting: area, endingBefore: end)
        hosting.frame = bounds
    }

    /// Scrolls the panel's list vertically in response to Up/Down/PageUp/PageDown keys.
    func scrollList(by delta: CGFloat) {
        guard let scrollView = findScrollView(in: self) else { return }
        let contentView = scrollView.contentView
        var origin = contentView.bounds.origin
        origin.y += delta
        let constrained = contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(contentView)
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}
