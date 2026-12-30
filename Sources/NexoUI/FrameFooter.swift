import AppKit
import NexoProtocol

/// Of the start and the end of a text, the least that still says something.
@MainActor
func shortestWidth(_ text: String, _ font: NSFont) -> CGFloat {
    width(of: truncateMiddle(text, to: Metrics.Footer.minLetters), font)
}

@MainActor
private func width(of text: String, _ font: NSFont) -> CGFloat {
    (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
}

/// How much of a line each one gets, with this gap between them. The branch keeps half of the room when both are long.
/// `nil` when not even the start and the end of the two fit, or not all of a branch that has to stay whole.
@MainActor
func shareDestination(
    folder: String, branch: String, keepsBranch: Bool = false, gap: CGFloat, in room: CGFloat, font: NSFont
) -> (folder: CGFloat, branch: CGFloat)? {
    let rest = room - gap, folderWidth = width(of: folder, font), branchWidth = width(of: branch, font)
    let leastFolder = shortestWidth(folder, font), leastBranch = keepsBranch ? branchWidth : shortestWidth(branch, font)
    guard !folder.isEmpty, leastFolder + leastBranch <= rest else { return nil }
    let share = max(leastBranch, min(branchWidth, max(rest / 2, rest - folderWidth), rest - leastFolder))
    return (min(folderWidth, rest - share), share)
}

/// The bottom strip of a terminal frame: folder icon, folder path and optional Git branch, at the other end.
final class FrameFooter: NSView {
    let folder: TextLabel
    let branch: TextLabel
    private let home: String
    private var tokens: Tokens
    /// Without control characters.
    private(set) var fullFolder = ""
    private var fullBranch: String?
    private var folderIcon: CGRect? { didSet { if folderIcon != oldValue { needsDisplay = true } } }
    private var branchIcon: CGRect? { didSet { if branchIcon != oldValue { needsDisplay = true } } }

    init(folder: String, branch: String?, home: String, theme: Theme) {
        self.home = home
        tokens = .of(theme)
        self.folder = TextLabel(font: Fonts.footer, color: tokens.frameFooterText.ns)
        self.branch = TextLabel(font: Fonts.footer, color: tokens.frameFooterText.ns)
        super.init(frame: .zero)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        addSubview(self.folder)
        addSubview(self.branch)
        update(folder: folder, branch: branch)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(folder rawFolder: String, branch rawBranch: String?) {
        // The system allows a line break in a folder name, and it would ruin the footer.
        fullFolder = CleanName.withoutControls(TerminalFrameView.abbreviate(rawFolder, home: home))
        fullBranch = rawBranch.map(CleanName.withoutControls).flatMap { $0.isEmpty ? nil : $0 }
        folder.accessibleText = fullFolder
        branch.accessibleText = fullBranch ?? ""
        branch.setAccessibilityElement(fullBranch != nil)
        toolTip = fullBranch.map { "\(fullFolder) · \($0)" } ?? fullFolder
        placeTexts()
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        folder.color = tokens.frameFooterText.ns
        branch.color = tokens.frameFooterText.ns
        needsDisplay = true
    }

    /// In a narrow frame the icon of the branch goes first, then the branch. `nil` when not even the start and the end of the
    /// folder fit.
    private func shares(of room: CGFloat) -> (folder: CGFloat, branch: CGFloat, hasBranchIcon: Bool)? {
        typealias F = Metrics.Footer
        guard !fullFolder.isEmpty, shortestWidth(fullFolder, folder.font) <= room else { return nil }
        if let fullBranch {
            for hasIcon in [true, false] {
                let gap = F.gap + (hasIcon ? F.icon + F.branchIconGap : 0)
                if let share = shareDestination(folder: fullFolder, branch: fullBranch, gap: gap, in: room, font: folder.font) {
                    return (share.folder, share.branch, hasIcon)
                }
            }
        }
        return (min(width(of: fullFolder, folder.font), room), 0, false)
    }

    private func placeTexts() {
        typealias F = Metrics.Footer
        let end = bounds.width - F.rightMargin
        func icon(_ x: CGFloat) -> CGRect { CGRect(x: x, y: F.midY - F.icon / 2, width: F.icon, height: F.icon) }
        let shares = shares(of: end - F.textX)
        folder.isHidden = shares == nil
        branch.isHidden = (shares?.branch ?? 0) == 0
        let folderText = shares.map { fitMiddle(fullFolder, width: $0.folder, font: folder.font) } ?? ""
        let branchText = branch.isHidden ? "" : fitMiddle(fullBranch ?? "", width: shares?.branch ?? 0, font: branch.font)
        if folder.text != folderText { folder.text = folderText }
        if branch.text != branchText { branch.text = branchText }
        folderIcon = shares == nil ? nil : icon(F.iconX)
        folder.place(x: F.textX, midY: F.midY, width: folder.isHidden ? 0 : folder.naturalWidth)
        let branchX = end - (branch.isHidden ? 0 : branch.naturalWidth)
        branch.place(x: branchX, midY: F.midY, width: end - branchX)
        branchIcon = shares?.hasBranchIcon == true ? icon(branchX - F.branchIconGap - F.icon) : nil
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        placeTexts()
    }

    override func draw(_ dirtyRect: NSRect) {
        if let folderIcon { DeskIcon.folder.draw(in: folderIcon, color: tokens.frameIcons.ns) }
        if let branchIcon { DeskIcon.branch.draw(in: branchIcon, color: tokens.frameIcons.ns) }
    }
}
