import AppKit

/// A file that goes with a message. In the field it can be taken out.
final class ChatAttachmentView: Clickable {
    var onRemove: (() -> Void)?
    let attachment: ChatAttachedFile
    let removeButton: ChatIconButton?
    private let face: SurfaceView
    private let tile: SurfaceView
    private let icon: ChatIconView
    private let name: TextLabel
    private let detail: TextLabel
    private let focusOutline: FocusOutline

    init(_ attachment: ChatAttachedFile, canRemove: Bool, theme: Theme) {
        typealias A = Metrics.Chat.Attachment
        let tokens = Tokens.of(theme), title = ChatPlainText.line(attachment.name)
        self.attachment = attachment
        removeButton = canRemove ? ChatIconButton(.close, size: A.closeIcon, label: "Tirar \(title)", theme: theme) : nil
        face = SurfaceView(.key, radius: A.radius, theme: theme)
        tile = SurfaceView(.subtle, radius: A.tileRadius, theme: theme)
        let drawing: ChatIcon = switch attachment.kind {
        case .image: .image
        case .pdf, .other: .file
        case .code: .code
        case .video: .play
        case .audio: .sound
        case .model: .box
        }
        icon = ChatIconView(drawing, color: ChatLook(theme).fileColor(attachment.kind).ns)
        name = TextLabel(title, font: Fonts.control, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        detail = TextLabel(ChatTexts.attachment(attachment), font: Fonts.caption, color: tokens.secondary.ns)
        focusOutline = FocusOutline(color: tokens.accent.ns, radius: A.radius)
        super.init(label: "\(title), \(ChatTexts.attachment(attachment))")
        toolTip = title
        focusOutline.isHidden = true
        for view in [focusOutline, face, tile, icon, name, detail] { addSubview(view) }
        for label in [name, detail] { label.setAccessibilityElement(false) }
        guard let removeButton else { return }
        addSubview(removeButton)
        removeButton.onClick = { [weak self] in self?.onRemove?() }
        // The card itself does nothing in the field.
        setAccessibilityRole(.group)
    }

    func apply(_ theme: Theme) {
        let tokens = Tokens.of(theme)
        face.theme = theme
        tile.theme = theme
        icon.color = ChatLook(theme).fileColor(attachment.kind).ns
        name.color = tokens.text.ns
        detail.color = tokens.secondary.ns
        focusOutline.color = tokens.accent.ns
        removeButton?.apply(theme)
    }

    func width(upTo most: CGFloat) -> CGFloat {
        typealias A = Metrics.Chat.Attachment
        let text = min(A.maxText, max(name.naturalWidth, detail.naturalWidth))
        let end = removeButton == nil ? A.trailing : A.close + A.padding
        return min(most, A.padding + A.tile + A.gap + text + end)
    }

    override func hoverChanged() { face.state = removeButton == nil ? look : .normal }
    override func pressChanged() { hoverChanged() }

    override func layout() {
        super.layout()
        typealias A = Metrics.Chat.Attachment
        focusOutline.surround(bounds)
        face.frame = bounds
        tile.frame = CGRect(x: A.padding, y: (bounds.height - A.tile) / 2, width: A.tile, height: A.tile)
        icon.frame = CGRect(x: tile.frame.midX - A.icon / 2, y: tile.frame.midY - A.icon / 2, width: A.icon, height: A.icon)
        let start = tile.frame.maxX + A.gap, end = removeButton == nil ? A.trailing : A.close + A.padding
        let width = max(0, bounds.width - start - end)
        name.place(x: start, midY: A.nameY, width: width)
        detail.place(x: start, midY: A.detailY, width: width)
        removeButton?.frame = CGRect(x: bounds.width - A.padding - A.close, y: (bounds.height - A.close) / 2, width: A.close, height: A.close)
    }

    override var acceptsFirstResponder: Bool { removeButton == nil && onClick != nil }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    override func becomeFirstResponder() -> Bool {
        focusOutline.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusOutline.isHidden = true
        return super.resignFirstResponder()
    }
}

/// Puts cards one after the other, in as many rows as they need.
enum ChatAttachmentFlow {
    /// From the left, starting at zero, and the height of all of them.
    static func place(_ widths: [CGFloat], height: CGFloat, in width: CGFloat, gap: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0
        for item in widths {
            if x > 0, x + item > width {
                x = 0
                y += height + gap
            }
            frames.append(CGRect(x: x, y: y, width: item, height: height))
            x += item + gap
        }
        return (frames, frames.isEmpty ? 0 : y + height)
    }

    /// The same, with each row against the right edge.
    static func placeAtEnd(
        _ widths: [CGFloat], height: CGFloat, in width: CGFloat, gap: CGFloat
    ) -> (frames: [CGRect], height: CGFloat) {
        let place = place(widths, height: height, in: width, gap: gap)
        let ends = Dictionary(place.frames.map { ($0.minY, $0.maxX) }, uniquingKeysWith: max)
        return (place.frames.map { $0.offsetBy(dx: width - (ends[$0.minY] ?? width), dy: 0) }, place.height)
    }
}
