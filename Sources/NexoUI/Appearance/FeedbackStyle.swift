import AppKit
import NexoProtocol

extension Metrics {
    /// Of the form that sends a feedback. A window without room for the regular one has the compact one, where the fields
    /// scroll.
    struct Feedback: Equatable, Sendable {
        let width: CGFloat
        let marginX, marginY: CGFloat
        /// Below the title, below the name of a field, and between a field and the next one.
        let titleGap, labelGap, sectionGap: CGFloat
        let titleField, description: CGFloat
        let descriptionInset: CGSize
        let descriptionPitch: CGFloat
        /// Of the row without a picture.
        let emptyRow, emptyLeft, emptyRight, emptyGap, emptyIcon, buttonsGap: CGFloat
        /// Of the row with one, and of the one of a file that was refused.
        let thumb: CGSize
        let thumbRadius, rowInset, rowRight, rowGap: CGFloat
        /// Of what says what is sent.
        let infoGap, infoRadius, infoX, infoY, infoIcon, infoIconGap, infoText, infoPitch, infoSecondGap: CGFloat
        /// Of what says what went wrong.
        let bandGap, bandX, bandY, bandText, bandPitch: CGFloat
        /// At the least, above the buttons.
        let buttonsTop: CGFloat
        let button, buttonPadding: CGFloat
        let spinner: CGFloat

        static let regular = Feedback(
            width: 580, marginX: 28, marginY: 26, titleGap: 18, labelGap: 7, sectionGap: 15, titleField: 46, description: 112,
            descriptionInset: CGSize(width: 18, height: 12), descriptionPitch: 21.75, emptyRow: 56, emptyLeft: 16, emptyRight: 10,
            emptyGap: 10, emptyIcon: 19, buttonsGap: 8, thumb: CGSize(width: 92, height: 56), thumbRadius: 11, rowInset: 10,
            rowRight: 12, rowGap: 14, infoGap: 15, infoRadius: 18, infoX: 16, infoY: 12, infoIcon: 16, infoIconGap: 9, infoText: 13.5,
            infoPitch: 19.5, infoSecondGap: 3, bandGap: 12, bandX: 15, bandY: 11, bandText: 14, bandPitch: 19.5, buttonsTop: 20,
            button: Button.height, buttonPadding: Button.padding, spinner: 18
        )
        static let compact = Feedback(
            width: 560, marginX: 22, marginY: 16, titleGap: 12, labelGap: 4, sectionGap: 8, titleField: 38, description: 76,
            descriptionInset: CGSize(width: 14, height: 8), descriptionPitch: 21, emptyRow: 50, emptyLeft: 14, emptyRight: 8,
            emptyGap: 8, emptyIcon: 18, buttonsGap: 6, thumb: CGSize(width: 76, height: 46), thumbRadius: 9, rowInset: 8,
            rowRight: 10, rowGap: 12, infoGap: 8, infoRadius: 16, infoX: 12, infoY: 8, infoIcon: 15, infoIconGap: 8, infoText: 12.5,
            infoPitch: 17, infoSecondGap: 0, bandGap: 8, bandX: 13, bandY: 9, bandText: 13.5, bandPitch: 19, buttonsTop: 12,
            button: Button.smallHeight, buttonPadding: 17, spinner: 16
        )

        /// Of the regular one, without and with a picture, and what a warning adds.
        static let emptyHeight: CGFloat = 574
        static let attachedHeight: CGFloat = 632
        static let bandHeight: CGFloat = 64
        /// Of the compact one, matching the 640 x 480 sheet.
        static let compactHeight: CGFloat = 420

        static let fieldRadius: CGFloat = 20
        static let bandRadius: CGFloat = 16
        static let bandIcon: CGFloat = 18
        static let bandIconGap: CGFloat = 10
        static let spinnerGap: CGFloat = 9
        /// Of a button that is only an X, and of its X.
        static let round: CGFloat = 30
        static let roundIcon: CGFloat = 16
        static let roundGap: CGFloat = 6
        /// From the name of a picture to what is below it, and between two rows of the pictures.
        static let nameLine: CGFloat = 20
        static let detailLine: CGFloat = 18
        static let rowsGap: CGFloat = 8
        static let problemButtonsGap: CGFloat = 12
        /// Of a refused file.
        static let tile: CGFloat = 42
        static let tileRadius: CGFloat = 14
        static let tileIcon: CGFloat = 20
        static let tileGap: CGFloat = 12
        static let noteGap: CGFloat = 10
        static let noteLine: CGFloat = 18
        static let fade: CGFloat = 28
        /// How many letters are left when the count shows up.
        static let titleWarning = 20
        static let descriptionWarning = 200

        /// Of the card that says it arrived.
        struct Sent: Equatable, Sendable {
            let size: CGSize
            let marginX, marginY, icon, title: CGFloat
            let buttonsTop: CGFloat
            static let regular = Sent(
                size: CGSize(width: 460, height: 248), marginX: 28, marginY: 26, icon: 38, title: 22, buttonsTop: 22
            )
            static let compact = Sent(
                size: CGSize(width: 420, height: 224), marginX: 24, marginY: 20, icon: 34, title: 19, buttonsTop: 18
            )
            static let titleGap: CGFloat = 12
            static let textGap: CGFloat = 6
            static let textPitch: CGFloat = 21.75
        }

        /// What takes the place of the form while a picture is over it.
        enum Drop {
            static let size = CGSize(width: 580, height: 200)
            static let inset: CGFloat = 16
            static let radius: CGFloat = 22
            static let line: CGFloat = 2
            static let dash: [CGFloat] = [6, 4]
            static let icon: CGFloat = 32
            static let titleGap: CGFloat = 10
            static let textGap: CGFloat = 4
        }

        enum Preview {
            static let size = CGSize(width: 580, height: 400)
            static let marginX: CGFloat = 24
            static let marginY: CGFloat = 20
            static let imageTop: CGFloat = 14
            static let image: CGFloat = 242
            static let imageInset: CGFloat = 8
            static let textGap: CGFloat = 10
            static let sizeGap: CGFloat = 10
        }

        /// Of what is done to a picture before it goes.
        enum Picture {
            /// Pixels. More than this is no picture of a window, and would take all of the memory.
            static let maxPixels = 120_000_000
            static let jpegQuality = 0.9
            static let reducedQuality = 0.82
            /// Of the sides, at each try, down to the smallest one.
            static let reduction: CGFloat = 0.8
            static let smallest: CGFloat = 0.1
            /// What the form shows is this wide, at the most.
            static let shownWidth = 1160
        }
    }
}

extension Fonts {
    static var feedbackLabel: NSFont { inter(13, weight: 500) }
    static var feedbackOptional: NSFont { inter(13, weight: 400) }
    static var feedbackText: NSFont { inter(15, weight: 400) }
    static var feedbackName: NSFont { inter(15, weight: 500) }
    static var feedbackDetail: NSFont { inter(13, weight: 400) }
    static var feedbackSmallButton: NSFont { inter(14, weight: 500) }
    static var feedbackDropTitle: NSFont { inter(18, weight: 600) }
    static var feedbackPreviewName: NSFont { inter(19, weight: 600) }
    static func feedbackSentTitle(_ sent: Metrics.Feedback.Sent) -> NSFont { inter(sent.title, weight: 600) }
    static func feedbackInfo(_ measures: Metrics.Feedback, isStrong: Bool = false) -> NSFont {
        inter(measures.infoText, weight: isStrong ? 600 : 400)
    }
    static func feedbackBand(_ measures: Metrics.Feedback, isStrong: Bool = false) -> NSFont {
        inter(measures.bandText, weight: isStrong ? 600 : 400)
    }
}

extension Tokens {
    /// Behind what went wrong, and behind what the person has to do again.
    var errorBand: AlphaColor { theme == .light ? AlphaColor(0xB3292E, 0.08) : AlphaColor(0xFF6E6E, 0.13) }
    var warningBand: AlphaColor { theme == .light ? AlphaColor(0x835200, 0.08) : AlphaColor(0xFFC56B, 0.13) }
}

extension DeskIcon {
    static var feedbackParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 3, y: 8))
                drawing.addArc(tangent1End: CGPoint(x: 3, y: 4), tangent2End: CGPoint(x: 7, y: 4), radius: 4)
                drawing.addArc(tangent1End: CGPoint(x: 21, y: 4), tangent2End: CGPoint(x: 21, y: 8), radius: 4)
                drawing.addArc(tangent1End: CGPoint(x: 21, y: 17.5), tangent2End: CGPoint(x: 17, y: 17.5), radius: 4)
                for (x, y) in [(12.5, 17.5), (7.5, 21.5), (7.5, 17.5)] as [(CGFloat, CGFloat)] { drawing.addLine(to: CGPoint(x: x, y: y)) }
                drawing.addArc(tangent1End: CGPoint(x: 3, y: 17.5), tangent2End: CGPoint(x: 3, y: 13.5), radius: 4)
                drawing.closeSubpath()
            }, opacity: 0.6),
            Part(path: lines([(12, 7), (12, 10.8)]), thickness: 2.2),
            Part(path: circles(1.2, (12, 14.2))),
        ]
    }

    static var pictureParts: [Part] {
        [Part(path: path { drawing in
            drawing.addPath(card(3.5, 4.5, 17, 15, radius: 3))
            drawing.addPath(circles(1.5, (8.8, 9.5)))
            drawing.addPath(lines([(4, 17), (9, 12.5), (12.5, 15.5), (15.5, 13), (20.5, 17)]))
        }, thickness: 1.6)]
    }

    static var cameraParts: [Part] {
        [Part(path: path { drawing in
            drawing.move(to: CGPoint(x: 4, y: 8.5))
            drawing.addArc(tangent1End: CGPoint(x: 4, y: 6), tangent2End: CGPoint(x: 6.5, y: 6), radius: 2.5)
            for (x, y) in [(8.5, 6), (9.7, 4.2), (14.3, 4.2), (15.5, 6)] as [(CGFloat, CGFloat)] { drawing.addLine(to: CGPoint(x: x, y: y)) }
            drawing.addArc(tangent1End: CGPoint(x: 20, y: 6), tangent2End: CGPoint(x: 20, y: 8.5), radius: 2.5)
            drawing.addArc(tangent1End: CGPoint(x: 20, y: 19), tangent2End: CGPoint(x: 17.5, y: 19), radius: 2.5)
            drawing.addArc(tangent1End: CGPoint(x: 4, y: 19), tangent2End: CGPoint(x: 4, y: 16.5), radius: 2.5)
            drawing.closeSubpath()
            drawing.addPath(circles(3, (12, 12.2)))
        }, thickness: 2)]
    }

    static var shieldParts: [Part] {
        [Part(path: path { drawing in
            drawing.move(to: CGPoint(x: 12, y: 3.5))
            drawing.addLine(to: CGPoint(x: 19, y: 6))
            drawing.addLine(to: CGPoint(x: 19, y: 11.5))
            drawing.addCurve(to: CGPoint(x: 12, y: 20.5), control1: CGPoint(x: 19, y: 15.8), control2: CGPoint(x: 16.2, y: 19))
            drawing.addCurve(to: CGPoint(x: 5, y: 11.5), control1: CGPoint(x: 7.8, y: 19), control2: CGPoint(x: 5, y: 15.8))
            drawing.addLine(to: CGPoint(x: 5, y: 6))
            drawing.closeSubpath()
        }, thickness: 1.8)]
    }

    static var warningParts: [Part] {
        [Part(path: path { drawing in
            drawing.addPath(lines([(12, 4), (21, 19.5), (3, 19.5), (12, 4)]))
            drawing.addPath(lines([(12, 10), (12, 14.5)], [(12, 17), (12, 17.1)]))
        }, thickness: 1.9)]
    }

    static var offlineParts: [Part] {
        [Part(path: path { drawing in
            for (half, y, radius) in [(8, 12, 11), (5, 15, 7)] as [(CGFloat, CGFloat, CGFloat)] {
                let down = (radius * radius - half * half).squareRoot(), side = atan2(down, half)
                drawing.move(to: CGPoint(x: 12 - half, y: y))
                drawing.addArc(
                    center: CGPoint(x: 12, y: y + down), radius: radius, startAngle: .pi + side, endAngle: -side, clockwise: false
                )
            }
            drawing.addPath(lines([(12, 18.5), (12, 18.6)], [(4, 4), (20, 20)]))
        }, thickness: 1.9)]
    }

    static var pageParts: [Part] {
        [Part(path: path { drawing in
            drawing.addPath(lines([(6, 3.5), (14, 3.5), (18.5, 8), (18.5, 20.5), (6, 20.5), (6, 3.5)]))
            drawing.addPath(lines([(14, 3.5), (14, 8), (18.5, 8)]))
        }, thickness: 1.6)]
    }

    static var sentParts: [Part] {
        [Part(path: path { drawing in
            drawing.addPath(circles(8.5, (12, 12)))
            drawing.addPath(lines([(8.5, 12.3), (11, 14.8), (15.7, 9.8)]))
        }, thickness: 1.8)]
    }

    static var failedParts: [Part] {
        [Part(path: path { drawing in
            drawing.addPath(circles(8.5, (12, 12)))
            drawing.addPath(lines([(9.3, 9.3), (14.7, 14.7)], [(14.7, 9.3), (9.3, 14.7)]))
        }, thickness: 1.9)]
    }
}

/// A dashed ring that turns while something is on its way. With less motion it stays still.
final class SpinnerView: NSView {
    private static let ring: CGFloat = 8.5, line: CGFloat = 2, dash: [CGFloat] = [3.7, 3], turn = 1.1
    private let shape = CAShapeLayer()
    var color: ColorValue { didSet { shape.strokeColor = color.ns.cgColor } }

    init(color: ColorValue) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        shape.fillColor = nil
        shape.strokeColor = color.ns.cgColor
        shape.lineCap = .round
        layer?.addSublayer(shape)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let scale = bounds.width / DeskIcon.side, radius = Self.ring * scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.bounds = CGRect(origin: .zero, size: bounds.size)
        shape.position = CGPoint(x: bounds.midX, y: bounds.midY)
        shape.path = CGPath(
            ellipseIn: CGRect(x: bounds.width / 2 - radius, y: bounds.height / 2 - radius, width: radius * 2, height: radius * 2),
            transform: nil
        )
        shape.lineWidth = Self.line * scale
        shape.lineDashPattern = Self.dash.map { NSNumber(value: Double($0 * scale)) }
        CATransaction.commit()
        turnAround()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        turnAround()
    }

    private func turnAround() {
        guard window != nil, !DisplayOptions.current.reducesMotion else { return shape.removeAllAnimations() }
        guard shape.animation(forKey: "turn") == nil else { return }
        let animation = CABasicAnimation(keyPath: "transform.rotation.z")
        animation.fromValue = 0
        animation.toValue = -2 * Double.pi
        animation.duration = Self.turn
        animation.repeatCount = .infinity
        shape.add(animation, forKey: "turn")
    }
}

/// Where a picture that is over the form will go.
final class DropZoneView: NSView {
    var tokens: Tokens { didSet { needsDisplay = true } }

    init(tokens: Tokens) {
        self.tokens = tokens
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        typealias D = Metrics.Feedback.Drop
        let box = bounds.insetBy(dx: D.line / 2, dy: D.line / 2), radius = D.radius - D.line / 2
        let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
        tokens.previewFill.ns.setFill()
        path.fill()
        path.lineWidth = D.line
        path.setLineDash(D.dash, count: D.dash.count, phase: 0)
        tokens.accent.ns.setStroke()
        path.stroke()
    }
}

/// More than one font or color in the same paragraph, with the lines as far apart as in the design.
final class RunsLabel: NSView {
    struct Run {
        let text: String
        let font: NSFont
        let color: ColorValue
    }

    var runs: [Run] = [] {
        didSet {
            setAccessibilityValue(text)
            needsDisplay = true
        }
    }
    var pitch: CGFloat = 0 { didSet { needsDisplay = true } }
    var isCentered = false { didSet { needsDisplay = true } }
    var text: String { runs.map(\.text).joined() }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var letters: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = pitch
        paragraph.maximumLineHeight = pitch
        paragraph.alignment = isCentered ? .center : .natural
        let result = NSMutableAttributedString()
        for run in runs {
            // The room above and below the letters is the same, as in the design. AppKit puts all of it above.
            let lift = max(0, pitch - Fonts.naturalLineHeight(of: run.font)) / 2
            result.append(NSAttributedString(string: run.text, attributes: [
                .font: run.font, .foregroundColor: run.color.ns, .paragraphStyle: paragraph, .baselineOffset: lift,
            ]))
        }
        return result
    }

    var naturalWidth: CGFloat { letters.size().width.rounded(.up) }

    func height(forWidth width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let limit = CGSize(width: width, height: .greatestFiniteMagnitude)
        return letters.boundingRect(with: limit, options: .usesLineFragmentOrigin, context: nil).height.rounded(.up)
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) { letters.draw(with: bounds, options: .usesLineFragmentOrigin, context: nil) }
}

/// A picture, whole and in the middle of its place, with round corners and a thin line around it.
final class PictureView: NSView {
    var picture: CGImage? { didSet { needsDisplay = true } }
    var radius: CGFloat = 0 { didSet { needsDisplay = true } }
    var line: ColorValue? { didSet { needsDisplay = true } }
    /// A small one is cut to take all of its place.
    let fills: Bool

    init(fills: Bool) {
        self.fills = fills
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let picture, picture.width > 0, picture.height > 0, !bounds.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let across = bounds.width / CGFloat(picture.width), down = bounds.height / CGFloat(picture.height)
        // One that is smaller than its place stays as it is.
        let scale = fills ? max(across, down) : min(across, down, 1)
        let size = CGSize(width: CGFloat(picture.width) * scale, height: CGFloat(picture.height) * scale)
        let place = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        let shape = Surface.path(fills ? bounds : place, radius: radius)
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.interpolationQuality = .high
        context.draw(picture, in: place)
        context.restoreGState()
        guard let line else { return }
        context.addPath(shape)
        context.setStrokeColor(line.ns.cgColor)
        // Half of it is cut away at the edge.
        context.setLineWidth(Metrics.border * 2)
        context.strokePath()
    }
}
