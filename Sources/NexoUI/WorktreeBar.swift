import AppKit
import NexoProtocol

/// The worktree button at the bottom left of the canvas. Shows the active branch, or "Sem Git" outside a repository.
final class WorktreeBar: Clickable {
    let name: TextLabel
    private var tokens: Tokens
    private var fullLabel = ""

    var label: String {
        get { fullLabel }
        set {
            let clean = WorktreePresentation.cleanBranch(newValue)
            guard clean != fullLabel else { return }
            fullLabel = clean
            updateAccessibility()
            placeName()
            needsLayout = true
        }
    }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
        }
    }

    init(theme: Theme) {
        tokens = .of(theme)
        name = TextLabel(font: Fonts.worktreeBar, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        super.init(label: "Worktrees")
        name.setAccessibilityElement(false)
        setAccessibilityHelp("Trocar de worktree")
        setAccessibilityExpanded(false)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        addSubview(name)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        name.color = tokens.text.ns
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    func place(in area: CGRect, zoomMinX: CGFloat) {
        typealias B = Metrics.WorktreeBar
        let available = max(0, zoomMinX - B.margin - B.gapBeforeZoom)
        frame = CGRect(
            x: B.margin, y: area.maxY - B.margin - B.size.height,
            width: min(B.size.width, available), height: B.size.height
        )
    }

    private func updateAccessibility() {
        setAccessibilityLabel(fullLabel.isEmpty ? "Worktrees" : fullLabel)
    }

    private func placeName() {
        typealias B = Metrics.WorktreeBar
        let arrowX = bounds.width - B.arrowInset
        let available = max(0, arrowX - B.nameTrailingGap - B.nameX)
        name.text = available > 0 ? fitMiddle(fullLabel, width: available, font: name.font) : fullLabel
        name.accessibleText = fullLabel
        name.place(x: B.nameX, midY: bounds.midY, width: available)
    }

    override func layout() {
        super.layout()
        placeName()
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias B = Metrics.WorktreeBar
        drawCard(
            bounds, radius: Metrics.Toolbar.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns
        )
        Icon.branch.draw(
            in: CGRect(x: B.iconX, y: (bounds.height - B.icon) / 2, width: B.icon, height: B.icon),
            color: tokens.blue.ns
        )
        Icon.down.draw(
            in: CGRect(x: bounds.width - B.arrowInset, y: (bounds.height - B.arrow) / 2, width: B.arrow, height: B.arrow),
            color: tokens.secondary.ns
        )
    }
}
