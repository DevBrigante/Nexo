import AppKit
import NexoCanvas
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
    /// Only without a project.
    let openFolderButton: ActionButton
    /// Without a project it says what the canvas is for, and has no path.
    private(set) var hasProject = true
    /// Of the size of the window. Only the one without a project has a smaller one.
    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            showLetters()
            needsLayout = true
        }
    }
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
        hint = TextLabel(Self.hint, font: Fonts.emptyHint, color: tokens.text.ns, centered: true)
        footnote = TextLabel(font: Fonts.body, color: tokens.secondary.ns, centered: true)
        openFolderButton = ActionButton(WelcomeModel.openFolderTitle, style: .notice, theme: theme)
        openFolderButton.isHidden = true
        super.init(frame: .zero)
        for view in [title, path, hint, footnote, openFolderButton] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let hint = "Aperte + e desenhe onde o terminal vai ficar."
    private static let hintWithoutProject = "Aperte + e desenhe onde o terminal ou a nota vai ficar."
    private static let gitWithoutProject = "Quando quiser usar Git e worktrees, abra uma pasta."

    /// Of the canvas that is of no project.
    func showWithoutProject() {
        hasProject = false
        title.text = NoProject.name
        path.isHidden = true
        hint.text = Self.hintWithoutProject
        gitHint = .none
        footnote.text = Self.gitWithoutProject
        openFolderButton.isHidden = false
        showLetters()
        needsLayout = true
        needsDisplay = true
    }

    private var look: Metrics.EmptyWithoutProject { isCompact ? .compact : .regular }

    private func showLetters() {
        title.font = hasProject ? Fonts.emptyTitle : Fonts.inter(look.title, weight: 600)
        hint.font = hasProject ? Fonts.emptyHint : Fonts.inter(look.hint, weight: 400)
        // Without the line below it, this one is the least important.
        hint.color = (hasProject || look.hasFootnote ? tokens.text : tokens.secondary).ns
        footnote.isHidden = hasProject ? gitHint == .none : !look.hasFootnote
    }

    func show(name: String, folder: String, home: String, gitHint: GitHint) {
        hasProject = true
        path.isHidden = false
        hint.text = Self.hint
        openFolderButton.isHidden = true
        title.text = CleanName.clean(name)
        let abbreviated = CleanName.withoutControls(TerminalFrameView.abbreviate(folder, home: home))
        path.text = truncateMiddle(abbreviated, to: Metrics.EmptyCanvas.pathLetters)
        path.accessibleText = abbreviated
        self.gitHint = gitHint
        footnote.text = gitHint.text
        showLetters()
        needsLayout = true
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        title.color = tokens.text.ns
        path.color = tokens.secondary.ns
        footnote.color = tokens.secondary.ns
        openFolderButton.apply(theme)
        showLetters()
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    /// Only its button takes clicks. The rest is the canvas.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found?.isDescendant(of: openFolderButton) == true ? found : nil
    }

    override func layout() {
        super.layout()
        typealias E = Metrics.EmptyCanvas
        let contentWidth = min(E.maxWidth, max(0, bounds.width - E.margin * 2))
        let contentX = ((bounds.width - contentWidth) / 2).rounded()
        defer { needsDisplay = true }
        guard hasProject else { return placeWithoutProject(x: contentX, width: contentWidth) }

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
    }

    /// From the icon down. A notice moves nothing: there is room for it below.
    private func placeWithoutProject(x: CGFloat, width: CGFloat) {
        let look = look
        folderRect = CGRect(
            x: ((bounds.width - look.icon) / 2).rounded(), y: max(0, bounds.midY.rounded() - look.aboveMiddle),
            width: look.icon, height: look.icon
        )
        var y = folderRect.maxY
        func add(_ label: TextLabel, _ gap: CGFloat) {
            let height = label.lineHeight
            label.place(x: x, midY: (y + gap + height / 2).rounded(), width: width)
            y += gap + height
        }
        add(title, look.titleTop)
        add(hint, look.hintTop)
        if look.hasFootnote { add(footnote, look.footnoteTop) }
        let buttonWidth = (openFolderButton.label.naturalWidth + look.buttonPadding * 2).rounded(.up)
        openFolderButton.frame = CGRect(
            x: ((bounds.width - buttonWidth) / 2).rounded(), y: (y + look.buttonTop).rounded(), width: buttonWidth,
            height: look.buttonHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard hasProject else {
            return DeskIcon.desk.draw(in: folderRect, color: tokens.secondary.ns, context: context)
        }
        FolderPicture.draw(in: folderRect, theme: tokens.theme, context: context)
    }
}
