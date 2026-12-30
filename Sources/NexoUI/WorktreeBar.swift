import AppKit
import NexoCanvas
import NexoProtocol

/// The worktree button at the top right of the window. Shows the active branch, or "Sem Git" outside a repository.
final class WorktreeBar: Clickable {
    let name: TextLabel
    /// Another name takes another width.
    var onChange: (() -> Void)?
    private var theme: Theme
    private var fullLabel = ""

    var label: String {
        get { fullLabel }
        set {
            let clean = WorktreePresentation.cleanBranch(newValue)
            guard clean != fullLabel else { return }
            fullLabel = clean
            name.accessibleText = clean
            setAccessibilityLabel(clean.isEmpty ? "Worktrees" : clean)
            onChange?()
        }
    }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            setAccessibilityExpanded(isOpen)
            showLook()
        }
    }

    init(theme: Theme) {
        self.theme = theme
        name = TextLabel(font: Fonts.worktreeBar, color: Tokens.of(theme).secondary.ns, truncation: .byTruncatingMiddle)
        super.init(label: "Worktrees")
        name.setAccessibilityElement(false)
        setAccessibilityHelp("Trocar de worktree")
        setAccessibilityExpanded(false)
        addSubview(name)
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        showLook()
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }

    private var color: NSColor {
        let tokens = Tokens.of(theme)
        return (isOpen || look != .normal ? tokens.text : tokens.secondary).ns
    }

    private func showLook() {
        name.color = color
        needsDisplay = true
    }

    func place(in area: CGRect) {
        typealias B = Metrics.WorktreeBar
        let isNarrow = CanvasMetrics.isNarrow(area.width), margin = isNarrow ? B.narrowMargin : B.margin
        let shown = fitMiddle(fullLabel, width: min(B.nameWidth, (area.width * B.nameShare).rounded()), font: name.font)
        if name.text != shown { name.text = shown }
        let nameX = B.padding + B.icon + B.gap, nameWidth = name.naturalWidth
        let width = nameX + nameWidth + B.gap + B.arrow + B.padding
        let place = CGRect(
            x: area.maxX - margin + B.padding - width, y: isNarrow ? B.narrowY : B.y, width: width, height: B.height
        )
        if frame != place {
            frame = place
            needsDisplay = true
        }
        name.place(x: nameX, midY: bounds.midY, width: nameWidth)
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias B = Metrics.WorktreeBar
        DeskIcon.branch.draw(in: CGRect(x: B.padding, y: bounds.midY - B.icon / 2, width: B.icon, height: B.icon), color: color)
        DeskIcon.down.draw(
            in: CGRect(x: bounds.maxX - B.padding - B.arrow, y: bounds.midY - B.arrow / 2, width: B.arrow, height: B.arrow),
            color: color
        )
    }
}
