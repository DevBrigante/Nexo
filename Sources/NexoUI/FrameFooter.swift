import AppKit
import NexoProtocol

/// Fits folder and optional branch into a fixed number of monospace columns.
///
/// Each text needs 5 characters (or its full length if shorter), with 1 column between them.
/// When both do not fit, the branch drops. When even the folder does not fit, returns `nil`.
func fitDestination(folder: String, branch: String?, columns: Int) -> (folder: String, branch: String?)? {
    let minLength = 5
    let gap = 1
    let minFolder = min(minLength, folder.count)
    guard !folder.isEmpty, columns >= minFolder else { return nil }

    if let branch, !branch.isEmpty {
        let minBranch = min(minLength, branch.count)
        if columns >= minFolder + gap + minBranch {
            let rest = columns - gap
            let branchLimit = min(branch.count, max(rest / 2, rest - folder.count))
            let folderLimit = rest - branchLimit
            return (truncateMiddle(folder, to: folderLimit), truncateMiddle(branch, to: branchLimit))
        }
    }
    return (truncateMiddle(folder, to: columns), nil)
}

/// Places on one line what `fitDestination` returned. The branch starts `branchInset` from the right edge, or earlier to end
/// before the margin, or later to stay clear of the folder.
///
/// The labels measure themselves in whole points, and together may ask for up to 2 more than there is. That comes out of
/// the space between them, never out of the branch.
@MainActor
func placeDestination(
    folder: TextLabel, branch: TextLabel, charWidth: CGFloat, midY: CGFloat, from start: CGFloat, to end: CGFloat,
    branchX preferredX: CGFloat
) {
    guard !branch.isHidden else { return folder.place(x: start, midY: midY, width: max(0, end - start)) }
    let branchWidth = min(branch.naturalWidth, max(0, end - start))
    let branchX = min(max(start + folder.naturalWidth + charWidth, preferredX), end - branchWidth)
    // Only a folder with letters wider than the others reaches this limit.
    let folderWidth = min(folder.naturalWidth, max(0, branchX - charWidth / 2 - start))
    folder.place(x: start, midY: midY, width: folderWidth)
    branch.place(x: branchX, midY: midY, width: branchWidth)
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
        addSubview(self.folder)
        addSubview(self.branch)
        update(folder: folder, branch: branch)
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

    private func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: folder.font]).width.rounded(.up) }

    /// How much each one gets. The branch keeps half of the room when both are long. In a narrow frame its icon goes first,
    /// then the branch. `nil` when not even the start and the end of the folder fit.
    private func shares(of room: CGFloat) -> (folder: CGFloat, branch: CGFloat, hasBranchIcon: Bool)? {
        typealias F = Metrics.Footer
        let folderWidth = width(fullFolder), leastFolder = width(truncateMiddle(fullFolder, to: F.minLetters))
        guard !fullFolder.isEmpty, leastFolder <= room else { return nil }
        guard let fullBranch else { return (min(folderWidth, room), 0, false) }
        let branchWidth = width(fullBranch), leastBranch = width(truncateMiddle(fullBranch, to: F.minLetters))
        for hasIcon in [true, false] {
            let rest = room - F.gap - (hasIcon ? F.icon + F.branchIconGap : 0)
            guard leastFolder + leastBranch <= rest else { continue }
            let share = min(branchWidth, max(rest / 2, rest - folderWidth), rest - leastFolder)
            return (min(folderWidth, rest - max(share, leastBranch)), max(share, leastBranch), hasIcon)
        }
        return (min(folderWidth, room), 0, false)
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
