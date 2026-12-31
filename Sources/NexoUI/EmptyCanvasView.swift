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
    private var folderRect = CGRect.zero

    init(theme: Theme) {
        tokens = .of(theme)
        title = TextLabel(font: Fonts.emptyTitle, color: tokens.text.ns, centered: true)
        // The end of a path is the name of the folder.
        path = TextLabel(
            font: Fonts.projectPath, color: tokens.secondary.ns, centered: true, truncation: .byTruncatingMiddle
        )
        hint = TextLabel(
            "Aperte + e desenhe onde o terminal vai ficar.", font: Fonts.emptyHint, color: tokens.text.ns, centered: true
        )
        footnote = TextLabel(font: Fonts.body, color: tokens.secondary.ns, centered: true)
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
        footnote.isHidden = gitHint == .none
        needsLayout = true
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        title.color = tokens.text.ns
        path.color = tokens.secondary.ns
        hint.color = tokens.text.ns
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
        let middle = min(bounds.midY, bounds.height - E.belowMiddle).rounded()
        let picture = FolderPicture.size
        folderRect = CGRect(
            x: ((bounds.width - picture.width) / 2).rounded(), y: middle - E.aboveMiddle, width: picture.width, height: picture.height
        )
        title.place(x: contentX, midY: middle + E.title, width: contentWidth)
        path.place(x: contentX, midY: middle + E.path, width: contentWidth)
        let hintMidY = middle + E.hint
        hint.place(x: contentX, midY: hintMidY, width: contentWidth)

        if !footnote.isHidden {
            let bottom = min(bounds.height, noticeTop ?? bounds.height)
            let maxMidY = bottom - E.aboveBottomBar - footnote.lineHeight / 2
            let midY = if maxMidY >= hintMidY + E.minFootnoteGap {
                min(hintMidY + E.footnoteGap, maxMidY)
            } else {
                ((hint.frame.maxY + bottom) / 2).rounded()
            }
            footnote.place(x: contentX, midY: midY, width: contentWidth)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        FolderPicture.draw(in: folderRect, theme: tokens.theme, context: context)
    }
}
