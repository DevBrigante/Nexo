import AppKit
import NexoProtocol
import SwiftUI

/// What only the screens about worktrees have, made with the pieces of the rest of the app.
extension Fonts {
    /// The name of a field, and what is said below it.
    static func worktreeLabel(_ measures: Metrics.Modal) -> NSFont {
        inter(measures.textSize - Metrics.WorktreeCard.labelCut, weight: 400)
    }
    /// Where the files come from and where they go.
    static func worktreeRoute(_ measures: Metrics.Modal) -> NSFont { mono(measures.commandSize, weight: 500) }
    /// Of the files that go to the Trash.
    static var worktreeFiles: NSFont { mono(13) }
    /// How many lines came in and how many went out.
    static var worktreeCounts: NSFont { mono(13) }
    /// Of the file that is on the screen, over what changed in it.
    static var comparedPath: NSFont { inter(14, weight: 400) }
    static var comparedLine: NSFont { mono(13.5) }
    /// Of what is in the place of the changes, alone or in a smaller space.
    static var comparisonState: NSFont { inter(21, weight: 600) }
    static var smallComparisonState: NSFont { inter(17, weight: 600) }
}

/// The ones that the rest of the app does not have, in the 24×24 box of the design with y pointing down.
enum WorktreeIcon: CaseIterable, Sendable {
    case branch, code, file, warning

    /// Something to fill or to trace, all of it in one color.
    struct Part {
        let path: CGPath
        /// `nil` to fill.
        var line: CGFloat?
        var opacity: CGFloat = 1
    }

    static let box: CGFloat = 24

    var parts: [Part] {
        func dot(_ x: CGFloat, _ y: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6), transform: nil) }
        func lines(_ groups: [[CGPoint]], closed: Bool = false) -> CGMutablePath {
            let path = CGMutablePath()
            for group in groups { path.addLines(between: group) }
            if closed { path.closeSubpath() }
            return path
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        switch self {
        case .branch:
            let stems = lines([[point(7, 8.5), point(7, 15.5)]])
            stems.move(to: point(17.5, 11))
            stems.addCurve(to: point(10, 16), control1: point(17.5, 14), control2: point(14, 14.5))
            return [
                Part(path: dot(7, 5.5)), Part(path: dot(7, 18.5)), Part(path: dot(17.5, 8), opacity: 0.6),
                Part(path: stems, line: 2, opacity: 0.7),
            ]
        case .code:
            return [Part(path: lines([
                [point(8.5, 8), point(4.5, 12), point(8.5, 16)], [point(15.5, 8), point(19.5, 12), point(15.5, 16)],
                [point(13.5, 5.5), point(10.5, 18.5)],
            ]), line: 1.6)]
        case .file:
            let page = lines([[point(6, 3.5), point(14, 3.5), point(18.5, 8), point(18.5, 20.5), point(6, 20.5)]], closed: true)
            page.addLines(between: [point(14, 3.5), point(14, 8), point(18.5, 8)])
            return [Part(path: page, line: 1.5)]
        case .warning:
            let sign = lines([[point(12, 4), point(21, 19.5), point(3, 19.5)]], closed: true)
            sign.addLines(between: [point(12, 10), point(12, 14.5)])
            sign.addLines(between: [point(12, 17), point(12, 17.1)])
            return [Part(path: sign, line: 1.8)]
        }
    }

    /// For a context with y pointing down (`isFlipped` views).
    @MainActor
    func draw(in rect: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / Self.box, y: rect.height / Self.box)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for part in parts {
            let color = color.withAlphaComponent(part.opacity).cgColor
            context.addPath(part.path)
            if let line = part.line {
                context.setStrokeColor(color)
                context.setLineWidth(line)
                context.strokePath()
            } else {
                context.setFillColor(color)
                context.fillPath()
            }
        }
    }
}

struct WorktreeIconView: View {
    let icon: WorktreeIcon
    let size: CGFloat
    let color: ColorValue

    var body: some View {
        let scale = size / WorktreeIcon.box, parts = icon.parts
        ZStack {
            ForEach(parts.indices, id: \.self) { index in
                let part = parts[index], path = Path(part.path).applying(CGAffineTransform(scaleX: scale, y: scale))
                if let line = part.line {
                    path.stroke(
                        color.swiftUI, style: StrokeStyle(lineWidth: line * scale, lineCap: .round, lineJoin: .round)
                    )
                    .opacity(part.opacity)
                } else {
                    path.fill(color.swiftUI).opacity(part.opacity)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Beside what says that something is being read. It does not move.
struct WorkingMark: View {
    let size: CGFloat
    let tokens: Tokens

    /// In the box of `WorktreeIcon`.
    private static let radius: CGFloat = 8.5, line: CGFloat = 2, dash: [CGFloat] = [3.7, 3]

    var body: some View {
        let scale = size / WorktreeIcon.box
        Circle()
            .inset(by: (WorktreeIcon.box / 2 - Self.radius) * scale)
            .stroke(
                tokens.progress.swiftUI,
                style: StrokeStyle(lineWidth: Self.line * scale, lineCap: .round, dash: Self.dash.map { $0 * scale })
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A small button of a list, as wide as its text.
struct SmallWorktreeButton: View {
    let title: String
    let tokens: Tokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TextButtonLabel(title: title, font: Fonts.smallControl, color: tokens.buttonText, theme: tokens.theme)
                .fixedSize()
                .padding(.horizontal, Metrics.Button.smallPadding)
                .frame(height: Metrics.Button.smallHeight)
        }
        .buttonStyle(SurfaceButtonStyle(kind: .subtle, theme: tokens.theme, isTextButton: true))
    }
}

/// As `ClickableButtonStyle`, for a button that the pointer finds only while it shows. The keyboard and VoiceOver always do.
struct PassingButtonStyle: PrimitiveButtonStyle {
    let isShown: Bool

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.plain)
            .background { if isShown { PointerMark().allowsHitTesting(false).accessibilityHidden(true) } }
            .allowsHitTesting(isShown)
    }

    private struct PointerMark: NSViewRepresentable {
        func makeNSView(context: Context) -> ClickArea { ClickArea() }
        func updateNSView(_ view: ClickArea, context: Context) {}
    }
}

/// The background of a card with a list, which fades into it. So it is of one color.
final class PlainCardFace: SurfaceView {
    init(radius: CGFloat, theme: Theme) { super.init(.menu, radius: radius, theme: theme) }

    override var surface: Surface {
        var options = DisplayOptions.current
        options.reducesTransparency = true
        return .of(kind, theme, state: state, options: options)
    }
}

private struct PlainCardBackground: NSViewRepresentable {
    let radius: CGFloat
    let theme: Theme

    func makeNSView(context: Context) -> PlainCardFace { PlainCardFace(radius: radius, theme: theme) }

    func updateNSView(_ view: PlainCardFace, context: Context) {
        view.radius = radius
        view.theme = theme
    }
}

/// Over the end of a list, only while there is more of it below.
private struct FadedEnd: ViewModifier {
    let color: ColorValue
    let height: CGFloat
    @State private var goesOn = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { list in
                list.contentOffset.y + list.containerSize.height < list.contentSize.height + list.contentInsets.bottom - 1
            } action: { _, now in
                goesOn = now
            }
            .overlay(alignment: .bottom) {
                if goesOn {
                    LinearGradient(colors: [color.swiftUI.opacity(0), color.swiftUI], startPoint: .top, endPoint: .bottom)
                        .frame(height: height)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    func plainCard(radius: CGFloat, theme: Theme) -> some View {
        clipShape(RoundedRectangle(cornerRadius: radius))
            .background(PlainCardBackground(radius: radius, theme: theme).allowsHitTesting(false).accessibilityHidden(true))
    }

    /// For a `ScrollView` over `color`.
    func fadedEnd(_ color: ColorValue, height: CGFloat) -> some View { modifier(FadedEnd(color: color, height: height)) }

    /// A row that `scrollTo` brings to the end of a list with `room` below it, out of the fade.
    func scrollTarget(_ path: String, room: CGFloat = 0) -> some View {
        padding(.bottom, room).id(ListMove.Place(path: path)).padding(.bottom, -room)
    }
}

/// How much of a list shows, and where it goes when the arrows choose a row.
enum ListMove {
    /// Of one that does not fit in `room`: it ends in the middle of a row, so that there seems to be more.
    static func height(in room: CGFloat, rows: Int, of rowHeight: CGFloat) -> CGFloat {
        let whole = min((room / rowHeight - 0.5).rounded(.down), CGFloat(rows - 1))
        return whole < 1 ? room : (whole + 0.5) * rowHeight
    }

    /// Apart from the row itself, which is smaller.
    struct Place: Hashable {
        let path: String
    }

    /// Going down (or entering from no selection), the row after the chosen one, which leaves the chosen one out of the fade at the end of the list.
    static func target<ID: Equatable>(from before: ID?, to chosen: ID, in rows: [ID]) -> ID {
        guard let end = rows.firstIndex(of: chosen), rows.indices.contains(end + 1) else { return chosen }
        if let before, let start = rows.firstIndex(of: before), end <= start { return chosen }
        return rows[end + 1]
    }
}

extension WorktreePresentation {
    /// `text`, with the counts of its end in the colors of what came in and of what went out. Their signs say the same.
    @MainActor
    static func colored(_ text: String, added: Int, removed: Int, tokens: Tokens) -> AttributedString {
        let counts = diffCounts(added: added, removed: removed)
        guard text.hasSuffix(counts) else { return AttributedString(text) }
        let parts = counts.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return AttributedString(text) }
        func piece(_ text: String, _ color: ColorValue) -> AttributedString {
            var attributes = AttributeContainer()
            attributes.swiftUI.font = Fonts.worktreeCounts.swiftUI
            attributes.swiftUI.foregroundColor = color.swiftUI
            return AttributedString(text, attributes: attributes)
        }
        return AttributedString(String(text.dropLast(counts.count))) + piece(parts[0], tokens.success)
            + AttributedString(" ") + piece(parts[1].trimmingCharacters(in: .whitespaces), tokens.error)
    }
}

/// `FadedEnd` for a list of AppKit, to put over it.
final class FadeView: NSView {
    var color: NSColor { didSet { if color != oldValue { needsDisplay = true } } }
    private let list: NSScrollView
    private var radius: CGFloat = 0

    init(over list: NSScrollView, color: NSColor) {
        self.list = list
        self.color = color
        super.init(frame: .zero)
        list.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: list.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// After the list and what is in it have their sizes. `radius` is the one of the corners of the list.
    func place(height: CGFloat, radius: CGFloat) {
        self.radius = radius
        frame = CGRect(x: list.frame.minX, y: list.frame.maxY - height, width: list.frame.width, height: height)
        needsDisplay = true
        moved()
    }

    @objc private func moved() {
        let end = list.documentView?.frame.height ?? 0
        isHidden = list.contentView.bounds.maxY >= end - 1
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // The corners of the whole list, which ends where this does.
        let shape = CGRect(x: 0, y: bounds.maxY - list.frame.height, width: bounds.width, height: list.frame.height)
        NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius).addClip()
        NSGradient(starting: color.withAlphaComponent(0), ending: color)?.draw(in: bounds, angle: 90)
    }
}
