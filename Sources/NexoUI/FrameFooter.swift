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

/// The bottom strip of a terminal frame: folder icon, folder path and optional Git branch.
final class FrameFooter: NSView {
    let folder: TextLabel
    let branch: TextLabel
    private let home: String
    private var tokens: Tokens
    /// Without control characters.
    private(set) var fullFolder = ""
    private var fullBranch: String?
    private var showsIcon = false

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

    private func placeTexts() {
        typealias F = Metrics.Footer
        let charWidth = ("0" as NSString).size(withAttributes: [.font: folder.font]).width
        let available = bounds.width - F.textX - F.rightMargin
        let columns = charWidth > 0 ? Int(available / charWidth) : 0
        guard let fitted = fitDestination(folder: fullFolder, branch: fullBranch, columns: columns) else {
            folder.text = ""
            branch.text = ""
            folder.isHidden = true
            branch.isHidden = true
            if showsIcon {
                showsIcon = false
                needsDisplay = true
            }
            return
        }
        if !showsIcon {
            showsIcon = true
            needsDisplay = true
        }
        folder.isHidden = false
        folder.text = fitted.folder
        branch.isHidden = fitted.branch == nil
        branch.text = fitted.branch ?? ""
        placeDestination(
            folder: folder, branch: branch, charWidth: charWidth, midY: F.midY,
            from: F.textX, to: bounds.width - F.rightMargin, branchX: bounds.width - F.branchInset
        )
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        placeTexts()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showsIcon else { return }
        typealias F = Metrics.Footer
        Icon.folder.draw(
            in: CGRect(x: F.iconX, y: (F.midY - F.icon / 2).rounded(.down), width: F.icon, height: F.icon),
            color: tokens.frameIcons.ns
        )
    }
}
