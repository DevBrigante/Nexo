import AppKit
import NexoCanvas
import NexoProtocol

/// What stands for a group on the canvas, in document points and over the frames: its name, and how many terminals it has.
final class GroupNodeView: Clickable {
    private(set) var group: GroupDisplay
    /// The keys of the canvas are for it.
    var hasRing = false { didSet { ring.isHidden = !hasRing } }
    private let name, suffix: TextLabel
    private let ring: FocusOutline
    private lazy var face = FaceView { [unowned self] in drawFace() }
    private var tokens: Tokens

    init(_ group: GroupDisplay, theme: Theme) {
        self.group = group
        tokens = .of(theme)
        name = TextLabel(font: Fonts.groupName, color: tokens.primaryButtonText.ns)
        suffix = TextLabel(font: Fonts.groupName, color: tokens.primaryButtonText.ns)
        ring = FocusOutline(color: tokens.blue.ns, radius: Metrics.Group.radius, gap: Metrics.border)
        super.init(label: group.spokenName)
        ring.isHidden = true
        for view in [ring, face, name, suffix] { addSubview(view) }
        // The node says it.
        for label in [name, suffix] { label.setAccessibilityElement(false) }
        frame = group.frame
        showText()
    }

    func update(_ replacement: GroupDisplay) {
        guard replacement != group else { return }
        group = replacement
        setAccessibilityLabel(group.spokenName)
        showText()
        face.needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        for label in [name, suffix] { label.color = tokens.primaryButtonText.ns }
        ring.color = tokens.blue.ns
        face.needsDisplay = true
    }

    /// With room for whatever it may have to say of this many terminals.
    static func size(name: String, count: Int) -> CGSize {
        typealias G = Metrics.Group
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: Fonts.groupName]).width.rounded(.up)
        }
        let suffix = GroupDisplay.suffixes(count: count).map(width).max() ?? 0
        return CGSize(width: min(width(CleanName.withoutControls(name)), G.nameWidth) + suffix + G.margin * 2, height: G.height)
    }

    private func showText() {
        name.text = group.name
        suffix.text = group.suffix
        needsLayout = true
    }

    override func layout() {
        super.layout()
        face.frame = bounds
        ring.surround(bounds)
        let end = suffix.naturalWidth, start = min(name.naturalWidth, bounds.width - Metrics.Group.margin * 2 - end)
        name.place(x: (bounds.width - start - end) / 2, midY: bounds.midY, width: start)
        suffix.place(x: name.frame.maxX, midY: bounds.midY, width: end)
    }

    private func drawFace() {
        let isBlue = group.look == .active, radius = Metrics.Group.radius - Metrics.border / 2
        drawCard(
            face.bounds, radius: radius, background: (isBlue ? tokens.primaryButtonBackground : tokens.wireSignIdle).ns,
            border: tokens.wireSignBorder.ns
        )
    }
}

/// From a terminal to the node of its group. Everybody inside talks to everybody, and so only the line of one that is connected
/// from outside has a direction, and something to open.
final class GroupWireView: WireLineView {
    let group, terminal: UUID

    /// `line` is `nil` for one that the person pulled and has not confirmed.
    init(_ line: GroupDisplay.Line?, from terminal: UUID, to group: GroupDisplay, theme: Theme) {
        self.group = group.id
        self.terminal = terminal
        super.init(label: "", style: GroupWireView.style(of: line, in: group), theme: theme)
        update(line, in: group)
    }

    func update(_ line: GroupDisplay.Line?, in group: GroupDisplay) {
        style = GroupWireView.style(of: line, in: group)
        takesPresses = line?.isOutside == true
        setAccessibilityElement(takesPresses)
        setAccessibilityLabel(line.map { group.spokenName(of: $0) } ?? "")
    }

    private static func style(of line: GroupDisplay.Line?, in group: GroupDisplay) -> Style {
        guard let line else { return Style(isBlue: true, isDashed: true) }
        return Style(isBlue: group.isBlue(line), isDashed: group.isDashed(line), sign: line.isOutside ? .arrow : nil)
    }
}
