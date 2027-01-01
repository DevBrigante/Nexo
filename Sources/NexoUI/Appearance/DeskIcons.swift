import AppKit

/// The drawings of the window and of the frames, in a box of 24 with y pointing down. The ones in two tones have parts that
/// let the background through. All of it scales with the icon, the thickness too.
enum DeskIcon: String, CaseIterable, Sendable {
    /// In two tones.
    case terminal, note, wire, worktree, find, map, home
    /// The canvas without a project.
    case desk
    /// The ones a project may have, in two tones too.
    case box, chart, book, graduation, leaf, fullFolder, star, globe, gear, bolt, heart
    /// Of a single line.
    case plus, minus, down, back, folder, branch, fit
    /// Of the notes: the bell of an option is in two tones, and the others are of a single line.
    case tasks, bell, ringing, dots, clock, check, close, pencil, save, trash
    /// In the middle of a wire. The first two point to the right, and the wire turns them.
    case arrow, bothWays, pause
    /// Sends a feedback, in two tones, and then what its form shows, of a single line.
    case feedback, picture, camera, shield, warning, offline, page, sent, failed

    struct Part {
        let path: CGPath
        /// `nil` when the inside is painted.
        var thickness: CGFloat?
        var opacity: CGFloat = 1

        /// `faintness` is how much of the difference between the two tones stays.
        func opacity(_ faintness: CGFloat) -> CGFloat { 1 - (1 - opacity) * faintness }
    }

    static let side: CGFloat = 24

    var parts: [Part] {
        switch self {
        case .terminal:
            [
                Part(path: Self.card(2.5, 4, 19, 16, radius: 4), opacity: 0.6),
                Part(path: Self.lines([(7, 9), (10, 12), (7, 15)], [(12.5, 15), (16, 15)]), thickness: 2),
            ]
        case .note:
            [
                Part(path: Self.path(Self.drawSheet), opacity: 0.6),
                Part(path: Self.path { drawing in
                    drawing.move(to: CGPoint(x: 13.5, y: 21))
                    drawing.addLine(to: CGPoint(x: 13.5, y: 16.5))
                    drawing.addArc(tangent1End: CGPoint(x: 13.5, y: 13.5), tangent2End: CGPoint(x: 20, y: 13.5), radius: 3)
                    drawing.addLine(to: CGPoint(x: 20, y: 13.5))
                    drawing.closeSubpath()
                }),
            ]
        case .wire:
            [
                Part(path: Self.path { drawing in
                    drawing.move(to: CGPoint(x: 8.5, y: 17))
                    drawing.addCurve(to: CGPoint(x: 15.5, y: 7), control1: CGPoint(x: 14.5, y: 17), control2: CGPoint(x: 9.5, y: 7))
                }, thickness: 2, opacity: 0.45),
                Part(path: Self.circles(3.4, (6, 17), (18, 7))),
            ]
        case .worktree:
            [
                Part(path: Self.path { drawing in
                    drawing.addPath(Self.lines([(7, 8.5), (7, 15.5)]))
                    drawing.move(to: CGPoint(x: 17.5, y: 11))
                    drawing.addCurve(to: CGPoint(x: 10, y: 16), control1: CGPoint(x: 17.5, y: 14), control2: CGPoint(x: 14, y: 14.5))
                }, thickness: 2, opacity: 0.7),
                Part(path: Self.circles(3, (7, 5.5), (7, 18.5))),
                Part(path: Self.circles(3, (17.5, 8)), opacity: 0.6),
            ]
        case .find:
            [
                Part(path: Self.circles(7, (10.8, 10.8)), opacity: 0.6),
                Part(path: Self.lines([(16, 16), (20.5, 20.5)]), thickness: 2.2),
            ]
        case .map:
            [
                Part(path: Self.card(3, 4, 18, 16, radius: 4), opacity: 0.6),
                Part(path: Self.card(6, 7.5, 7, 5.5, radius: 1.6)),
                Part(path: Self.card(14.5, 14, 3.8, 3, radius: 1), opacity: 0.75),
            ]
        case .home: Self.homeParts
        case .desk:
            [
                Part(path: Self.card(3.5, 4, 10, 8.5, radius: 2.5), opacity: 0.6),
                Part(path: Self.card(15.2, 4, 5.3, 8.5, radius: 2.2), opacity: 0.75),
                Part(path: Self.card(3.5, 14.5, 17, 5.5, radius: 2.2)),
            ]
        case .box: Self.boxParts
        case .chart: Self.chartParts
        case .book: Self.bookParts
        case .graduation: Self.graduationParts
        case .leaf: Self.leafParts
        case .fullFolder: Self.fullFolderParts
        case .star: Self.starParts
        case .globe: Self.globeParts
        case .gear: Self.gearParts
        case .bolt: Self.boltParts
        case .heart: Self.heartParts
        case .plus: [Part(path: Self.lines([(12, 5), (12, 19)], [(5, 12), (19, 12)]), thickness: 2)]
        case .minus: [Part(path: Self.lines([(6, 12), (18, 12)]), thickness: 1.6)]
        case .down: [Part(path: Self.lines([(7, 10), (12, 15), (17, 10)]), thickness: 1.6)]
        case .back: [Part(path: Self.lines([(14, 7), (9, 12), (14, 17)]), thickness: 2)]
        case .folder: [Part(path: Self.path(Self.drawFolder), thickness: 1.6)]
        case .branch:
            [Part(path: Self.path { drawing in
                drawing.addPath(Self.circles(2, (7, 5.5), (7, 18.5), (17, 8)))
                drawing.addPath(Self.lines([(7, 7.5), (7, 16.5)]))
                drawing.move(to: CGPoint(x: 17, y: 10))
                drawing.addCurve(to: CGPoint(x: 7, y: 16.5), control1: CGPoint(x: 17, y: 14), control2: CGPoint(x: 7, y: 12.5))
            }, thickness: 1.6)]
        case .fit:
            [Part(path: Self.lines(
                [(14, 5), (19, 5), (19, 10)], [(10, 19), (5, 19), (5, 14)], [(19, 5), (13, 11)], [(5, 19), (11, 13)]
            ), thickness: 1.6)]
        case .tasks:
            [Part(path: Self.lines(
                [(4, 6.5), (5.5, 8), (8.5, 5)], [(4, 16), (5.5, 17.5), (8.5, 14.5)], [(12, 7), (20, 7)], [(12, 16.5), (20, 16.5)]
            ), thickness: 1.6)]
        case .bell:
            [Part(path: Self.path { drawing in
                Self.drawBell(drawing, left: 6, drop: 1.5)
                drawing.addPath(Self.lines([(10, 20.5), (14, 20.5)]))
            }, thickness: 1.6)]
        case .ringing:
            [
                Part(path: Self.path { Self.drawBell($0, left: 5.5, drop: 2) }, opacity: 0.6),
                Part(path: Self.lines([(10, 21), (14, 21)]), thickness: 2),
            ]
        case .dots: [Part(path: Self.circles(1.3, (6, 12), (12, 12), (18, 12)))]
        case .clock:
            [Part(path: Self.path { drawing in
                drawing.addPath(Self.circles(8.2, (12, 12)))
                drawing.addPath(Self.lines([(12, 7.5), (12, 12), (15, 14)]))
            }, thickness: 1.6)]
        case .check: [Part(path: Self.lines([(5.5, 12.5), (9.5, 16.5), (18.5, 7.5)]), thickness: 2.6)]
        case .close: [Part(path: Self.lines([(6.5, 6.5), (17.5, 17.5)], [(17.5, 6.5), (6.5, 17.5)]), thickness: 1.6)]
        case .pencil:
            [Part(path: Self.path { drawing in
                drawing.addLines(between: [(5, 19), (5.8, 15.2), (15.5, 5.5), (18.5, 8.5), (8.8, 18.2)].map { CGPoint(x: $0.0, y: $0.1) })
                drawing.closeSubpath()
            }, thickness: 1.6)]
        case .save:
            [Part(path: Self.lines([(12, 4.5), (12, 15.5)], [(7.5, 11), (12, 15.5), (16.5, 11)], [(5, 19.5), (19, 19.5)]), thickness: 1.6)]
        case .trash:
            [Part(path: Self.lines(
                [(5, 7), (19, 7)], [(9.5, 7), (9.5, 4.5), (14.5, 4.5), (14.5, 7)], [(7, 7), (7.8, 19.5), (16.2, 19.5), (17, 7)]
            ), thickness: 1.6)]
        case .arrow: [Part(path: Self.lines([(5, 12), (19, 12)], [(13, 6), (19, 12), (13, 18)]), thickness: 2.4)]
        case .bothWays:
            [Part(path: Self.lines([(4, 12), (20, 12)], [(8, 8), (4, 12), (8, 16)], [(16, 8), (20, 12), (16, 16)]), thickness: 2.4)]
        case .feedback: Self.feedbackParts
        case .picture: Self.pictureParts
        case .camera: Self.cameraParts
        case .shield: Self.shieldParts
        case .warning: Self.warningParts
        case .offline: Self.offlineParts
        case .page: Self.pageParts
        case .sent: Self.sentParts
        case .failed: Self.failedParts
        case .pause: [Part(path: Self.lines([(8.5, 6), (8.5, 18)], [(15.5, 6), (15.5, 18)]), thickness: 2.6)]
        }
    }

    /// In a context with y pointing down, as the ones of the flipped views.
    @MainActor
    func draw(
        in rect: CGRect, color: NSColor, faintness: CGFloat = 1, context: CGContext? = NSGraphicsContext.current?.cgContext
    ) {
        guard let context else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / Self.side, y: rect.height / Self.side)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for part in parts {
            let paint = color.withAlphaComponent(color.alphaComponent * part.opacity(faintness)).cgColor
            context.addPath(part.path)
            if let thickness = part.thickness {
                context.setLineWidth(thickness)
                context.setStrokeColor(paint)
                context.strokePath()
            } else {
                context.setFillColor(paint)
                context.fillPath()
            }
        }
    }

    // MARK: Pieces

    static func path(_ draw: (CGMutablePath) -> Void) -> CGPath {
        let path = CGMutablePath()
        draw(path)
        return path
    }

    static func card(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat) -> CGPath {
        CGPath(
            roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerWidth: radius, cornerHeight: radius, transform: nil
        )
    }

    static func circles(_ radius: CGFloat, _ centers: (CGFloat, CGFloat)...) -> CGPath {
        path { drawing in
            for (x, y) in centers {
                drawing.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
        }
    }

    static func lines(_ lines: [(CGFloat, CGFloat)]...) -> CGPath {
        path { drawing in
            for line in lines { drawing.addLines(between: line.map { CGPoint(x: $0.0, y: $0.1) }) }
        }
    }

    /// With one corner less, where it folds.
    private static func drawSheet(_ drawing: CGMutablePath) {
        drawing.move(to: CGPoint(x: 4, y: 12))
        drawing.addArc(tangent1End: CGPoint(x: 4, y: 3), tangent2End: CGPoint(x: 12, y: 3), radius: 4)
        drawing.addArc(tangent1End: CGPoint(x: 20, y: 3), tangent2End: CGPoint(x: 20, y: 13.5), radius: 4)
        drawing.addLine(to: CGPoint(x: 20, y: 13.5))
        drawing.addArc(tangent1End: CGPoint(x: 13.5, y: 13.5), tangent2End: CGPoint(x: 13.5, y: 21), radius: 3)
        drawing.addLine(to: CGPoint(x: 13.5, y: 21))
        drawing.addArc(tangent1End: CGPoint(x: 4, y: 21), tangent2End: CGPoint(x: 4, y: 12), radius: 4)
        drawing.closeSubpath()
    }

    /// From `left` to the same distance from the other side, over a base that is wider and `drop` lower.
    private static func drawBell(_ drawing: CGMutablePath, left: CGFloat, drop: CGFloat) {
        let side: CGFloat = 1.5
        drawing.move(to: CGPoint(x: left, y: 16.5))
        drawing.addLine(to: CGPoint(x: left, y: 11))
        drawing.addArc(center: CGPoint(x: 12, y: 11), radius: 12 - left, startAngle: .pi, endAngle: 0, clockwise: false)
        drawing.addLine(to: CGPoint(x: 24 - left, y: 16.5))
        drawing.addLine(to: CGPoint(x: 24 - left + side, y: 16.5 + drop))
        drawing.addLine(to: CGPoint(x: left - side, y: 16.5 + drop))
        drawing.closeSubpath()
    }

    private static func drawFolder(_ drawing: CGMutablePath) {
        func corner(_ x: CGFloat, _ y: CGFloat, to endX: CGFloat, _ endY: CGFloat) {
            drawing.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: endX, y: endY), radius: 2.5)
        }
        drawing.move(to: CGPoint(x: 3.5, y: 8))
        corner(3.5, 5.5, to: 9.2, 5.5)
        drawing.addLine(to: CGPoint(x: 9.2, y: 5.5))
        drawing.addCurve(to: CGPoint(x: 11.2, y: 6.4), control1: CGPoint(x: 10, y: 5.5), control2: CGPoint(x: 10.7, y: 5.8))
        drawing.addLine(to: CGPoint(x: 12.2, y: 7.5))
        corner(20.5, 7.5, to: 20.5, 19)
        corner(20.5, 19, to: 3.5, 19)
        corner(3.5, 19, to: 3.5, 8)
        drawing.closeSubpath()
    }
}
