import AppKit

/// Plain labels only. Neither layout nor accessibility uses a rich text or URL parser.
final class ReleaseNotesView: DialogListView {
    private let paragraphs: [TextLabel]
    private var measuredWidth: CGFloat?
    private var height: CGFloat = 0
    private var shownHeight: CGFloat = 0
    override var naturalHeight: CGFloat { shownHeight }
    override var documentHeight: CGFloat { height }
    override var fadeHeight: CGFloat { Metrics.Update.notesFade }

    init(notes: String, theme: Theme) {
        paragraphs = notes.split(separator: "\n").map {
            TextLabel(String($0), font: Metrics.Modal.regular.textFont, color: Tokens.of(theme).text.ns, lines: .max)
        }
        super.init(theme: theme)
        scrollView.setAccessibilityLabel("Novidades")
        for paragraph in paragraphs {
            paragraph.linePitch = step
            documentView.addSubview(paragraph)
        }
    }

    override func measuresChanged() {
        measuredWidth = nil
        for paragraph in paragraphs {
            paragraph.font = measures.textFont
            paragraph.linePitch = step
        }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        paragraphs.forEach { $0.color = Tokens.of(theme).text.ns }
    }

    /// Put the fade at the sixth line, whether a paragraph wraps or fits on a single line.
    override func measure(width: CGFloat) {
        guard measuredWidth != width else { return }
        measuredWidth = width
        typealias U = Metrics.Update
        var y: CGFloat = 0, lines = 0
        var sixth: CGFloat?
        for paragraph in paragraphs {
            let count = paragraph.lineCount(forWidth: width)
            if sixth == nil, lines + count > U.visibleLines {
                sixth = y + CGFloat(U.visibleLines - lines) * step
            }
            let length = CGFloat(count) * step
            paragraph.frame = CGRect(x: 0, y: y, width: width, height: length)
            lines += count
            y += length + measures.noteGap
        }
        let end = max(0, y - measures.noteGap)
        shownHeight = sixth.map { $0.rounded(.down) + fadeHeight - Metrics.border } ?? end
        height = end + (sixth == nil ? 0 : fadeHeight)
    }
}
