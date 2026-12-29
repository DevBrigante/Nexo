import AppKit
import NexoProtocol

/// Centered guidance shown when a project canvas has no terminals and the terminal tool is off.
final class EmptyCanvasView: NSView {
    enum GitHint: Equatable {
        case none
        case noGit
        case noCommits

        var text: String {
            switch self {
            case .none: ""
            case .noGit: "Abra uma pasta com Git para usar worktrees."
            case .noCommits: "Faça o primeiro commit para criar uma worktree."
            }
        }
    }

    let title: TextLabel
    let path: TextLabel
    let hint: TextLabel
    let footnote: TextLabel
    /// Top of the visible canvas notice, when there is one.
    var noticeTop: CGFloat? {
        didSet {
            guard noticeTop != oldValue else { return }
            needsLayout = true
        }
    }
    private var gitHint = GitHint.none
    private var tokens: Tokens
    private var folderIconRect = CGRect.zero
    private var hintIconRect = CGRect.zero

    init(theme: Theme) {
        tokens = .of(theme)
        title = TextLabel(font: Fonts.emptyTitle, color: tokens.text.ns, centered: true)
        path = TextLabel(font: Fonts.emptyPath, color: tokens.secondary.ns, centered: true)
        hint = TextLabel(
            "Clique no ícone de terminal e desenhe a área no canvas.", font: Fonts.emptyHint, color: tokens.secondary.ns
        )
        footnote = TextLabel(font: Fonts.emptyFootnote, color: tokens.secondary.ns, centered: true)
        super.init(frame: .zero)
        for view in [title, path, hint, footnote] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(name: String, folder: String, home: String, gitHint: GitHint) {
        title.text = CleanName.clean(name)
        let abbreviated = CleanName.withoutControls(TerminalFrameView.abbreviate(folder, home: home))
        path.text = truncateMiddle(abbreviated, to: Metrics.EmptyCanvas.pathLetters)
        path.accessibleText = abbreviated
        self.gitHint = gitHint
        footnote.text = gitHint.text
        footnote.font = gitHint == .noCommits ? Fonts.emptyHint : Fonts.emptyFootnote
        footnote.isHidden = gitHint == .none
        needsLayout = true
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        title.color = tokens.text.ns
        path.color = tokens.secondary.ns
        hint.color = tokens.secondary.ns
        footnote.color = tokens.secondary.ns
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        typealias E = Metrics.EmptyCanvas
        let contentWidth = min(E.maxWidth, max(0, bounds.width - E.margin * 2))
        let contentX = ((bounds.width - contentWidth) / 2).rounded()

        // Always in the same place: what Git says comes later, and must not move the rest. Neither do the letters of a name,
        // which macOS may take from a taller font.
        let middle = bounds.midY.rounded()
        folderIconRect = CGRect(
            x: ((bounds.width - E.icon) / 2).rounded(), y: middle - E.aboveMiddle, width: E.icon, height: E.icon
        )
        title.place(x: contentX, midY: middle - E.titleAboveMiddle, width: contentWidth)
        path.place(x: contentX, midY: middle + E.pathBelowMiddle, width: contentWidth)

        let hintTextWidth = min(hint.naturalWidth, max(0, contentWidth - E.hintIcon - E.hintIconGap))
        let hintRowWidth = E.hintIcon + E.hintIconGap + hintTextWidth
        // In a narrow window it moves to the left to fit.
        let hintRowX = max(contentX, min((bounds.midX - E.hintLeading).rounded(), contentX + contentWidth - hintRowWidth))
        let hintMidY = middle + E.hintBelowMiddle
        hintIconRect = CGRect(x: hintRowX, y: (hintMidY - E.hintIcon / 2).rounded(), width: E.hintIcon, height: E.hintIcon)
        hint.place(x: hintRowX + E.hintIcon + E.hintIconGap, midY: hintMidY, width: hintTextWidth)

        if !footnote.isHidden {
            let gap = gitHint == .noCommits ? E.noCommitsGap : E.noGitGap
            let barTop = bounds.height - Metrics.WorktreeBar.margin - Metrics.WorktreeBar.size.height
            let bottom = min(barTop, noticeTop ?? bounds.height)
            let maxMidY = bottom - E.aboveBottomBar - footnote.lineHeight / 2
            let midY = if maxMidY >= hintMidY + E.minFootnoteGap {
                min(hintMidY + gap, maxMidY)
            } else {
                ((hint.frame.maxY + bottom) / 2).rounded()
            }
            footnote.place(x: contentX, midY: midY, width: contentWidth)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Icon.folder.draw(in: folderIconRect, color: tokens.blue.ns)
        Icon.terminal.draw(in: hintIconRect, color: tokens.secondary.ns)
    }
}
