import AppKit
import NexoProtocol

extension NSAttributedString.Key {
    /// On the one character that is a mention, with a `ChatMentionChip`.
    static let chatMention = NSAttributedString.Key("NexoChatMention")
}

/// A mention inside a text. For AppKit it is an image, and so one character.
@MainActor
enum ChatChip {
    enum Place { case field, bubble }

    struct Style {
        let theme: Theme
        let font: NSFont
        /// Of the lines of the text it is in.
        let pitch: CGFloat
        var place = Place.field
    }

    /// The text with its mentions in their places.
    static func text(
        _ text: String, mentions: [ChatMentionChip], attributes: [NSAttributedString.Key: Any], style: Style
    ) -> NSMutableAttributedString {
        let sorted = mentions.sorted { $0.offset < $1.offset }
        let joined = ChatFieldText.joined(text, sorted)
        let result = NSMutableAttributedString(string: joined.field, attributes: attributes)
        for (mention, place) in zip(sorted, joined.places) {
            result.addAttributes(
                Self.attributes(mention, style: style, isSelected: false), range: NSRange(location: place, length: 1)
            )
        }
        return result
    }

    static func attributes(_ mention: ChatMentionChip, style: Style, isSelected: Bool) -> [NSAttributedString.Key: Any] {
        let attachment = NSTextAttachment(), image = image(mention, style: style, isSelected: isSelected)
        attachment.image = image
        // Its middle is the one of the letters beside it.
        let middle = ChatStyle.raise(style.font, pitch: style.pitch) + style.font.capHeight / 2
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: (middle - image.size.height / 2).rounded()), size: image.size)
        return [.attachment: attachment, .chatMention: mention, .toolTip: ChatPlainText.mentionName(mention.name), .baselineOffset: 0]
    }

    /// One drawing for each kind of screen: macOS would stretch a single one.
    private static func image(_ mention: ChatMentionChip, style: Style, isSelected: Bool) -> NSImage {
        typealias C = Metrics.Chat.Chip
        let name = NSAttributedString(string: ChatPlainText.mentionName(mention.name), attributes: [.font: style.font])
        let around = C.leading + C.icon + C.gap + C.trailing
        let size = CGSize(width: min(C.maxWidth, (around + name.size().width).rounded(.up)), height: C.height)
        let image = NSImage(size: size)
        for scale in [1, 2] {
            guard let pixels = pixels(mention, style: style, isSelected: isSelected, size: size, scale: scale) else { continue }
            let representation = NSBitmapImageRep(cgImage: pixels)
            representation.size = size
            image.addRepresentation(representation)
        }
        image.accessibilityDescription = mention.spoken
        return image
    }

    private static func pixels(
        _ mention: ChatMentionChip, style: Style, isSelected: Bool, size: CGSize, scale: Int
    ) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: Int(size.width) * scale, height: Int(size.height) * scale, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // From here on, y points down.
        context.translateBy(x: 0, y: size.height * CGFloat(scale))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(mention, style: style, isSelected: isSelected, in: CGRect(origin: .zero, size: size))
        return context.makeImage()
    }

    private static func draw(_ mention: ChatMentionChip, style: Style, isSelected: Bool, in rect: CGRect) {
        typealias C = Metrics.Chat.Chip
        let tokens = Tokens.of(style.theme), isInBubble = style.place == .bubble, isBroken = mention.problem != nil
        (isInBubble ? ChatLook.bubbleChip : ChatLook(style.theme).chip).ns.setFill()
        NSBezierPath(roundedRect: rect, xRadius: C.radius, yRadius: C.radius).fill()
        let color = isInBubble ? ChatLook.bubbleText.ns : isBroken ? tokens.warning.ns : tokens.blue.ns
        let icon = CGRect(x: C.leading, y: rect.midY - C.icon / 2, width: C.icon, height: C.icon)
        switch mention.target {
        case _ where isBroken: ChatIcon.warning.draw(in: icon, color: color)
        case .chat:
            if let agent = mention.agent {
                AgentArtwork.draw(agent, theme: isInBubble ? .dark : style.theme, in: icon, fallbackColor: color)
            } else {
                ChatIcon.chat.draw(in: icon, color: color)
            }
        case .file: ChatIcon.code.draw(in: icon, color: color)
        case .folder: ChatIcon.folder.draw(in: icon, color: color)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let start = icon.maxX + C.gap, height = Fonts.naturalLineHeight(of: style.font)
        NSAttributedString(
            string: ChatPlainText.mentionName(mention.name),
            attributes: [.font: style.font, .foregroundColor: color, .paragraphStyle: paragraph]
        ).draw(
            with: CGRect(x: start, y: rect.midY - height / 2, width: rect.maxX - C.trailing - start + Metrics.Text.slack, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil
        )
        guard isSelected else { return }
        tokens.accent.ns.setStroke()
        let ring = NSBezierPath(
            roundedRect: rect.insetBy(dx: Metrics.focus / 2, dy: Metrics.focus / 2), xRadius: C.radius, yRadius: C.radius
        )
        ring.lineWidth = Metrics.focus
        ring.stroke()
    }
}

/// What was copied from a chat. Outside, a mention is only `@name`. Inside it is still a mention, and only while the clipboard
/// has what was put there from here: no text that comes from another place can make one.
@MainActor
enum ChatCopy {
    struct Copied {
        let plain: String
        let text: String
        let mentions: [ChatMentionChip]
        let change: Int
    }

    private(set) static var last: Copied?

    static func copy(_ selection: NSAttributedString, to clipboard: any Clipboard) {
        var plain = "", text = "", mentions: [ChatMentionChip] = []
        let whole = selection.string as NSString
        selection.enumerateAttribute(.chatMention, in: NSRange(location: 0, length: selection.length)) { value, range, _ in
            guard var chip = value as? ChatMentionChip else {
                let part = whole.substring(with: range).replacingOccurrences(of: String(ChatFieldText.mark), with: "")
                plain += part
                text += part
                return
            }
            chip.offset = text.utf16.count
            // Two equal ones side by side come as one.
            for _ in 0..<range.length {
                plain += "@\(chip.name)"
                mentions.append(chip)
            }
        }
        clipboard.text = plain
        last = mentions.isEmpty ? nil : Copied(plain: plain, text: text, mentions: mentions, change: clipboard.changeCount)
    }

    /// Nothing when the clipboard has something else by now.
    static func mentions(in clipboard: any Clipboard) -> Copied? {
        guard let last, last.change == clipboard.changeCount, clipboard.text == last.plain else { return nil }
        return last
    }
}
