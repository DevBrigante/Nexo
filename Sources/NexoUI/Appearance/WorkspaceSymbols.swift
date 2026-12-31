import AppKit
import NexoCanvas
import NexoProtocol
import SwiftUI

// How the symbol and the color of a project look. The names of both come from the file, and only here they become drawings.

extension WorkspaceIcon {
    var drawing: DeskIcon {
        switch self {
        case .box: .box
        case .chart: .chart
        case .book: .book
        case .graduation: .graduation
        case .leaf: .leaf
        case .folder: .fullFolder
        case .terminal: .terminal
        case .star: .star
        case .globe: .globe
        case .gear: .gear
        case .bolt: .bolt
        case .heart: .heart
        }
    }
}

extension DeskIcon {
    /// Of the ones that a project may have, in two tones.
    private static let behind: CGFloat = 0.6, between: CGFloat = 0.72

    static var homeParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 3.5, y: 14))
                corners(drawing, [(3.5, 9.9, 3), (12, 2.8, 3), (20.5, 9.9, 3), (20.5, 20.5, 3.5), (3.5, 20.5, 3.5)])
            }, opacity: behind),
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 9.3, y: 20.5))
                drawing.addLine(to: CGPoint(x: 9.3, y: 16))
                drawing.addArc(center: CGPoint(x: 12, y: 16), radius: 2.7, startAngle: .pi, endAngle: 0, clockwise: false)
                drawing.addLine(to: CGPoint(x: 14.7, y: 20.5))
                drawing.closeSubpath()
            }),
        ]
    }

    static var boxParts: [Part] {
        let left = path { drawing in
            drawing.move(to: CGPoint(x: 3.5, y: 12))
            corners(drawing, [(3.5, 8.5, 0), (11.3, 13, 0), (11.3, 21.2, 0), (3.5, 16.9, 3)])
        }
        return [
            Part(path: rounded([(12, 2.8), (20, 7.2), (12, 11.8), (4, 7.2)], radius: 0), opacity: behind),
            Part(path: left, opacity: between),
            Part(path: mirrored(left)),
        ]
    }

    static var chartParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.addPath(card(3, 11.5, 5, 9, radius: 1.8))
                drawing.addPath(card(16, 8, 5, 12.5, radius: 1.8))
            }, opacity: behind),
            Part(path: card(9.5, 3.5, 5, 17, radius: 1.8)),
        ]
    }

    static var bookParts: [Part] {
        let page = path { drawing in
            drawing.move(to: CGPoint(x: 11.3, y: 6))
            drawing.addCurve(to: CGPoint(x: 3.5, y: 4), control1: CGPoint(x: 9.5, y: 4.7), control2: CGPoint(x: 7, y: 4))
            corners(drawing, [(2.5, 4, 1), (2.5, 18, 1)], closes: false)
            drawing.addLine(to: CGPoint(x: 3.5, y: 18))
            drawing.addCurve(to: CGPoint(x: 11.3, y: 20), control1: CGPoint(x: 7, y: 18), control2: CGPoint(x: 9.5, y: 18.6))
            drawing.closeSubpath()
        }
        return [Part(path: page, opacity: behind), Part(path: mirrored(page))]
    }

    static var graduationParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 6, y: 11.5))
                drawing.addLine(to: CGPoint(x: 6, y: 16))
                drawing.addCurve(to: CGPoint(x: 12, y: 18.5), control1: CGPoint(x: 7.7, y: 17.7), control2: CGPoint(x: 9.7, y: 18.5))
                drawing.addCurve(to: CGPoint(x: 18, y: 16), control1: CGPoint(x: 14.3, y: 18.5), control2: CGPoint(x: 16.3, y: 17.7))
                drawing.addLine(to: CGPoint(x: 18, y: 11.5))
                drawing.addLine(to: CGPoint(x: 12, y: 14.5))
                drawing.closeSubpath()
            }, opacity: behind),
            Part(path: rounded([(12, 4.3), (22, 9.2), (12, 14.1), (2, 9.2)], radius: 0)),
        ]
    }

    static var leafParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 6.5, y: 17))
                drawing.addCurve(to: CGPoint(x: 20, y: 4), control1: CGPoint(x: 5, y: 9.5), control2: CGPoint(x: 10, y: 4.5))
                drawing.addCurve(to: CGPoint(x: 6.5, y: 17), control1: CGPoint(x: 20.5, y: 13.5), control2: CGPoint(x: 15.5, y: 19))
                drawing.closeSubpath()
            }, opacity: behind),
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 4.5, y: 20))
                drawing.addCurve(to: CGPoint(x: 13, y: 10.5), control1: CGPoint(x: 6, y: 15.5), control2: CGPoint(x: 8.8, y: 12.5))
            }, thickness: 2),
        ]
    }

    static var fullFolderParts: [Part] {
        [
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 3, y: 12))
                corners(drawing, [(3, 5, 3), (10.8, 5, 2), (13, 7.3, 0), (21, 7.3, 3), (21, 12, 0)])
            }, opacity: behind),
            Part(path: path { drawing in
                drawing.move(to: CGPoint(x: 3, y: 10.5))
                corners(drawing, [(21, 10.5, 0), (21, 19, 3), (3, 19, 3)])
            }),
        ]
    }

    static var starParts: [Part] {
        let points = (0..<10).map { step in
            let reach: CGFloat = step.isMultiple(of: 2) ? 10.2 : 4.7, angle = CGFloat(step) * .pi / 5
            return (12 + reach * sin(angle), 12.8 - reach * cos(angle))
        }
        return twoSides(rounded(points, radius: 1))
    }

    static var globeParts: [Part] {
        [
            Part(path: circles(9, (12, 12)), opacity: behind),
            Part(path: path { drawing in
                drawing.addEllipse(in: CGRect(x: 8.1, y: 3.9, width: 7.8, height: 16.2))
                drawing.addPath(lines([(3.9, 12), (20.1, 12)]))
            }, thickness: 1.8),
        ]
    }

    static var gearParts: [Part] {
        let teeth = 8, half = CGFloat.pi / CGFloat(teeth)
        let points = (0..<teeth).flatMap { tooth in
            // Each one is narrower at its end.
            ([(7, -0.62), (9.7, -0.4), (9.7, 0.4), (7, 0.62)] as [(CGFloat, CGFloat)]).map { reach, side in
                let angle = (CGFloat(tooth) * 2 + side) * half
                return (12 + reach * sin(angle), 12 - reach * cos(angle))
            }
        }
        return [Part(path: rounded(points, radius: 0.8), opacity: behind), Part(path: circles(3.2, (12, 12)))]
    }

    static var boltParts: [Part] {
        [
            Part(path: rounded([(15, 0.9), (3.4, 14), (13.4, 14)], radius: 1), opacity: behind),
            Part(path: rounded([(9, 23.1), (20.6, 10), (10.6, 10)], radius: 1)),
        ]
    }

    static var heartParts: [Part] {
        let half = path { drawing in
            drawing.move(to: CGPoint(x: 12, y: 20.6))
            drawing.addCurve(to: CGPoint(x: 2.8, y: 9), control1: CGPoint(x: 6.6, y: 17), control2: CGPoint(x: 2.8, y: 13.4))
            drawing.addCurve(to: CGPoint(x: 7.6, y: 4), control1: CGPoint(x: 2.8, y: 6.1), control2: CGPoint(x: 4.9, y: 4))
            drawing.addCurve(to: CGPoint(x: 12, y: 6.7), control1: CGPoint(x: 9.5, y: 4), control2: CGPoint(x: 11.1, y: 5))
            drawing.closeSubpath()
        }
        return twoSides(path { drawing in
            drawing.addPath(half)
            drawing.addPath(mirrored(half))
        })
    }

    // MARK: Pieces

    /// The other side is over all of it, so that the background does not show between the two.
    private static func twoSides(_ shape: CGPath) -> [Part] {
        [
            Part(path: shape, opacity: behind),
            Part(path: shape.intersection(card(12, 0, 12, 24, radius: 0), using: .winding)),
        ]
    }

    /// From the side of the box to the other.
    private static func mirrored(_ shape: CGPath) -> CGPath {
        path { $0.addPath(shape, transform: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 24, ty: 0)) }
    }

    private static func rounded(_ points: [(CGFloat, CGFloat)], radius: CGFloat) -> CGPath {
        path { drawing in
            guard let first = points.first, let last = points.last else { return }
            // In the middle of a side, which no corner gets to.
            drawing.move(to: CGPoint(x: (first.0 + last.0) / 2, y: (first.1 + last.1) / 2))
            corners(drawing, points.map { ($0.0, $0.1, radius) })
        }
    }

    /// Goes by each corner and around it, and ends where the path started.
    private static func corners(_ drawing: CGMutablePath, _ corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)], closes: Bool = true) {
        let start = drawing.currentPoint
        for (index, corner) in corners.enumerated() {
            let place = CGPoint(x: corner.x, y: corner.y)
            guard corner.radius > 0 else {
                drawing.addLine(to: place)
                continue
            }
            let next = index + 1 < corners.count ? CGPoint(x: corners[index + 1].x, y: corners[index + 1].y)
                : closes ? start : CGPoint(x: 24, y: corner.y)
            drawing.addArc(tangent1End: place, tangent2End: next, radius: corner.radius)
        }
        if closes { drawing.closeSubpath() }
    }
}

extension WorkspaceAccent {
    /// The one to choose, the same in both themes.
    var swatch: ColorValue {
        switch self {
        case .sky: ColorValue(0x3781FC)
        case .lagoon: ColorValue(0x22B8A6)
        case .grass: ColorValue(0x5BC46A)
        case .sun: ColorValue(0xF2B233)
        case .clay: ColorValue(0xF07A4B)
        case .rose: ColorValue(0xE5569B)
        case .violet: ColorValue(0x9166F2)
        }
    }

    /// Of an icon, and of the edge of the one to choose. It is as close to the other as the 3:1 of a mark lets, over everything
    /// an icon may be on, also in the parts that let the background through.
    func mark(_ theme: Theme) -> ColorValue {
        switch (self, theme) {
        case (.sky, .light): ColorValue(0x2A62C0)
        case (.sky, .dark): ColorValue(0x79ABFD)
        case (.lagoon, .light): ColorValue(0x157267)
        case (.lagoon, .dark): ColorValue(0x35BEAE)
        case (.grass, .light): ColorValue(0x34713D)
        case (.sun, .light): ColorValue(0x805E1B)
        case (.clay, .light): ColorValue(0x9E5131)
        case (.clay, .dark): ColorValue(0xF3926B)
        case (.rose, .light): ColorValue(0xAC4074)
        case (.rose, .dark): ColorValue(0xED8DBC)
        case (.violet, .light): ColorValue(0x7150BD)
        case (.violet, .dark): ColorValue(0xB79BF6)
        case (.grass, .dark), (.sun, .dark): swatch
        }
    }

    /// The same, over the blue light of the project on the screen, which takes the contrast of the other.
    func markOnLight(_ theme: Theme) -> ColorValue {
        switch (self, theme) {
        case (.sky, .light): ColorValue(0x285DB5)
        case (.sky, .dark): ColorValue(0x9FC3FE)
        case (.lagoon, .light): ColorValue(0x146B60)
        case (.lagoon, .dark): ColorValue(0x6FD1C5)
        case (.grass, .light): ColorValue(0x316A39)
        case (.grass, .dark): ColorValue(0x84D38F)
        case (.sun, .light): ColorValue(0x7B5B1A)
        case (.sun, .dark): ColorValue(0xF3B73F)
        case (.clay, .light): ColorValue(0x974D2F)
        case (.clay, .dark): ColorValue(0xF6B297)
        case (.rose, .light): ColorValue(0xA33D6E)
        case (.rose, .dark): ColorValue(0xF3AECF)
        case (.violet, .light): ColorValue(0x6B4BB3)
        case (.violet, .dark): ColorValue(0xCAB6F9)
        }
    }

    /// Behind an emoji, which has colors of its own.
    func disc(_ theme: Theme) -> AlphaColor { AlphaColor(color: swatch, alpha: theme == .light ? 0.24 : 0.32) }
}

/// What shows in the place of the icon of a project.
struct WorkspaceMark: Equatable, Sendable {
    let symbol: WorkspaceSymbol
    let accent: WorkspaceAccent?

    /// A project with only a color has it on a folder.
    init(symbol: WorkspaceSymbol?, accent: WorkspaceAccent?) {
        self.symbol = symbol ?? .icon(.folder)
        self.accent = accent
    }

    /// `nil` for a project with neither.
    init?(of look: WorkspaceLook) {
        guard look.symbol != nil || look.accentColor != nil else { return nil }
        self.init(symbol: look.symbol, accent: look.accentColor)
    }

    /// The parts behind are half as faint as in the other icons: the color of a project may be close to the background.
    static let faintness: CGFloat = 0.5
    /// Over the light of the project on the screen.
    static let faintnessOnLight: CGFloat = 0.3
    /// The letters of an emoji are smaller than its drawing.
    private static let emojiShare: CGFloat = 0.86
    /// How much of the side the disc goes past it.
    private static let discReach: CGFloat = 0.22

    @MainActor
    static func emojiFont(in side: CGFloat) -> NSFont { Fonts.inter(side * emojiShare, weight: 400) }

    static func disc(around rect: CGRect) -> CGRect { rect.insetBy(dx: -rect.width * discReach, dy: -rect.height * discReach) }

    /// In a view whose y points down. `color` is the one of an icon without its own, and `onLight` is for the project on the
    /// screen, at the top of the window.
    @MainActor
    func draw(in rect: CGRect, color: ColorValue, onLight: Bool = false, theme: Theme) {
        switch symbol {
        case .icon(let icon):
            let own = onLight ? accent?.markOnLight(theme) : accent?.mark(theme)
            icon.drawing.draw(in: rect, color: (own ?? color).ns, faintness: onLight ? Self.faintnessOnLight : Self.faintness)
        case .emoji(let text):
            if let accent {
                accent.disc(theme).ns.setFill()
                NSBezierPath(ovalIn: Self.disc(around: rect)).fill()
            }
            let letters = NSAttributedString(string: text, attributes: [.font: Self.emojiFont(in: rect.width)]), size = letters.size()
            letters.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
    }
}

struct WorkspaceMarkView: View {
    let mark: WorkspaceMark
    let size: CGFloat
    let color: ColorValue
    let theme: Theme

    var body: some View {
        Group {
            switch mark.symbol {
            case .icon(let icon):
                DeskIconFace(
                    icon: icon.drawing, size: size, color: mark.accent?.mark(theme) ?? color, faintness: WorkspaceMark.faintness
                )
            case .emoji(let text): Text(text).font(WorkspaceMark.emojiFont(in: size).swiftUI).fixedSize()
            }
        }
        .frame(width: size, height: size)
        .background {
            if case .emoji = mark.symbol, let accent = mark.accent {
                let side = WorkspaceMark.disc(around: CGRect(x: 0, y: 0, width: size, height: size)).width
                Circle().fill(accent.disc(theme).swiftUI).frame(width: side, height: side)
            }
        }
        .accessibilityHidden(true)
    }
}

/// `DeskIcon` inside SwiftUI.
struct DeskIconFace: View {
    let icon: DeskIcon
    let size: CGFloat
    let color: ColorValue
    var faintness: CGFloat = 1

    var body: some View {
        let scale = size / DeskIcon.side, parts = icon.parts
        ZStack {
            ForEach(parts.indices, id: \.self) { index in
                let part = parts[index], path = Path(part.path).applying(CGAffineTransform(scaleX: scale, y: scale))
                if let thickness = part.thickness {
                    path
                        .stroke(color.swiftUI, style: StrokeStyle(lineWidth: thickness * scale, lineCap: .round, lineJoin: .round))
                        .opacity(part.opacity(faintness))
                } else {
                    path.fill(color.swiftUI).opacity(part.opacity(faintness))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
