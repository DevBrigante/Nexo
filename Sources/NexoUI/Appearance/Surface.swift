import Foundation
import NexoProtocol

/// From one color to another, along a line.
struct SurfaceGradient: Sendable, Equatable {
    struct Stop: Sendable, Equatable {
        let color: AlphaColor
        /// 0 is where the line starts and 1 where it ends. It may be before or after.
        let at: CGFloat
    }

    /// As in the design: 90 goes to the right and 180 goes down.
    let angle: CGFloat
    let stops: [Stop]
    /// In points. The first two stops come closer together to end before this, however long the line is.
    var leadLimit: CGFloat?

    init(_ angle: CGFloat, _ stops: [(AlphaColor, CGFloat)], leadLimit: CGFloat? = nil) {
        self.angle = angle
        self.stops = stops.map { Stop(color: $0.0, at: $0.1) }
        self.leadLimit = leadLimit
    }

    /// From one opaque color to the other.
    init(_ angle: CGFloat, _ first: ColorValue, _ last: ColorValue) {
        self.init(angle, [(AlphaColor(color: first, alpha: 1), 0), (AlphaColor(color: last, alpha: 1), 1)])
    }

    /// How far a side of 1 to the right and a side of 1 down go along the line.
    private var direction: CGVector { CGVector(dx: sin(angle * .pi / 180), dy: -cos(angle * .pi / 180)) }

    private func length(_ size: CGSize) -> CGFloat { abs(size.width * direction.dx) + abs(size.height * direction.dy) }

    /// The stops in a piece of this size, from 0 to 1, and the line they are on. Its y points down.
    func resolved(in rect: CGRect) -> (stops: [Stop], start: CGPoint, end: CGPoint) {
        let length = self.length(rect.size)
        var stops = stops
        if let leadLimit, stops.count > 1, stops[1].at * length > leadLimit {
            let share = leadLimit / (stops[1].at * length)
            for index in 0...1 { stops[index] = Stop(color: stops[index].color, at: stops[index].at * share) }
        }
        let first = min(0, stops.first?.at ?? 0), last = max(1, stops.last?.at ?? 1)
        func point(_ at: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + direction.dx * length * (at - 0.5), y: rect.midY + direction.dy * length * (at - 0.5))
        }
        return (stops.map { Stop(color: $0.color, at: ($0.at - first) / (last - first)) }, point(first), point(last))
    }

    /// The color at a point of a piece.
    func color(at point: CGPoint, in rect: CGRect) -> AlphaColor {
        let (stops, start, end) = resolved(in: rect)
        let line = CGVector(dx: end.x - start.x, dy: end.y - start.y), length = line.dx * line.dx + line.dy * line.dy
        guard let first = stops.first, length > 0 else { return AlphaColor(0, 0) }
        let along: CGFloat = (point.x - start.x) * line.dx, down: CGFloat = (point.y - start.y) * line.dy
        let at = (along + down) / length
        guard at > first.at else { return first.color }
        for (a, b) in zip(stops, stops.dropFirst()) where at < b.at {
            return a.color.mixed(with: b.color, (at - a.at) / (b.at - a.at))
        }
        return stops[stops.count - 1].color
    }
}

extension AlphaColor {
    func mixed(with other: AlphaColor, _ share: CGFloat) -> AlphaColor {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((CGFloat(a) + (CGFloat(b) - CGFloat(a)) * share).rounded()) }
        return AlphaColor(
            color: ColorValue(r: mix(color.r, other.color.r), g: mix(color.g, other.color.g), b: mix(color.b, other.color.b)),
            alpha: alpha + (other.alpha - alpha) * share
        )
    }
}

/// How a piece of the window is painted: its background, its edge, the light and the shade inside it, and what it casts
/// around. The colors are the ones of the design, and the drawing is in `SurfacePainting`.
struct Surface: Sendable, Equatable {
    enum Status: Sendable, CaseIterable { case done, working, failed, stopped, warning }

    enum Kind: Sendable, Hashable {
        /// The whole window, and what is sunk in it: the canvas, the rail and the bar of the projects.
        case window, well
        /// Of an element on the canvas, and of the one with the keyboard. The gradient ends with the header, in the color of
        /// the terminal, which goes on to the bottom. A list in a dialog has the first one.
        case frame, focusedFrame
        /// Of a menu, a dialog, a notice and a tip.
        case menu
        /// What is chosen among others, and the project on the screen.
        case raised, activeItem
        case field, key
        /// Behind an icon, and the button of the rail.
        case disc, railButton
        case primary, secondary, subtle, destructive, disabledTextButton
        /// The round one that opens the menu of what can be created.
        case create
        case switchOn, switchOff
        case status(Status)
        /// The paper of a note, which is the same in both themes.
        case note
    }

    /// What the pointer does to a piece.
    enum State: Sendable, CaseIterable { case normal, hovered, pressed }

    enum Fill: Sendable, Equatable {
        case solid(AlphaColor)
        case linear(SurfaceGradient)
        /// From a point, in parts of the size, to the corner that is further away.
        case radial(center: CGPoint, stops: [SurfaceGradient.Stop])
    }

    struct Edge: Sendable, Equatable {
        let gradient: SurfaceGradient
        let width: CGFloat
    }

    /// What falls from an edge, inside or outside. `blur` is the one of the design, from no shade to all of it.
    struct Shade: Sendable, Equatable {
        let color: AlphaColor
        var y: CGFloat = 0
        var blur: CGFloat = 0
    }

    /// A light at one end, over the background.
    struct Spot: Sendable, Equatable {
        let color: AlphaColor
        let x: CGFloat
        let radius: CGSize
    }

    static let disabledOpacity: CGFloat = 0.42

    var fill: Fill
    var spot: Spot?
    var edge: Edge?
    var inner: [Shade] = []
    /// Cast by the layer, always along a known path.
    var shadow: Shade?
    /// Drawn once for all the pieces with the same corners.
    var glow: Shade?
    /// The same, added to the other one under the pointer.
    var hoverGlow: Shade?
    /// Over all of it, under the pointer.
    var overlay: AlphaColor?

    static func of(
        _ kind: Kind, _ theme: Theme, state: State = .normal, options: DisplayOptions = DisplayOptions()
    ) -> Surface {
        var surface = base(kind, theme, options: options)
        if kind == .disabledTextButton { return surface }
        surface.overlay = overlay(kind, theme, state)
        if options.reducesTransparency {
            surface.fill = .solid(AlphaColor(color: solid(kind, theme), alpha: 1))
            surface.spot = nil
            surface.glow = nil
        }
        // It stays with less transparency, or nothing would answer to the pointer.
        if state == .hovered, isBlue(kind) { surface.hoverGlow = Shade(color: AlphaColor(0x376EFC, 0.62), blur: 30) }
        if options.increasesContrast, kind != .window {
            let tokens = Tokens.of(theme, strong: true), isInFocus = kind == .focusedFrame
            // The paper of a note is light in both themes.
            let line = AlphaColor(color: kind == .note ? tokens.noteAccent : isInFocus ? tokens.accent : tokens.secondary, alpha: 1)
            surface.edge = Edge(
                gradient: SurfaceGradient(180, [(line, 0), (line, 1)]), width: isInFocus ? Metrics.focus : max(1, surface.edge?.width ?? 1)
            )
        }
        return surface
    }

    private static func overlay(_ kind: Kind, _ theme: Theme, _ state: State) -> AlphaColor? {
        // As dark as anything else, it would leave the red letters of the light theme hard to read.
        if kind == .destructive, theme == .light, state == .pressed { return AlphaColor(0x000000, 0.05) }
        // Lighter under the pointer, the blue ones would leave their white letters hard to read. The glow answers instead.
        return isBlue(kind) ? (state == .pressed ? AlphaColor(0x000000, 0.16) : nil) : pointer(state, theme)
    }

    /// The buttons with a glow, the same in both themes.
    private static func isBlue(_ kind: Kind) -> Bool { kind == .primary || kind == .create }

    /// What the pointer puts over anything but the blue buttons, also where there is no surface.
    static func pointer(_ state: State, _ theme: Theme) -> AlphaColor? {
        switch (state, theme) {
        case (.normal, _): nil
        case (.hovered, .light): AlphaColor(0x19285A, 0.05)
        case (.hovered, .dark): AlphaColor(0xFFFFFF, 0.07)
        case (.pressed, .light): AlphaColor(0x19285A, 0.10)
        case (.pressed, .dark): AlphaColor(0x000000, 0.20)
        }
    }

    /// The color that stands for the whole background, without gradient or transparency.
    static func solid(_ kind: Kind, _ theme: Theme) -> ColorValue {
        func color(_ light: UInt32, _ dark: UInt32) -> ColorValue { ColorValue(theme == .light ? light : dark) }
        switch kind {
        case .window, .disabledTextButton: return color(0xF4F6FA, 0x1F2024)
        case .well: return color(0xE3E6EE, 0x101013)
        case .frame, .focusedFrame: return color(0xFBFCFE, 0x1B1C21)
        case .menu: return color(0xFAFBFE, 0x25262B)
        case .raised, .activeItem: return color(0xFAFBFE, 0x32343B)
        case .field: return color(0xEDF0F6, 0x0F1013)
        case .key: return color(0xEAEEF7, 0x2A2C33)
        case .disc, .railButton: return color(0xFAFBFE, 0x25262B)
        case .primary, .create, .switchOn: return ColorValue(0x2A62FB)
        case .secondary: return color(0xFFFFFF, 0x101116)
        case .subtle: return color(0xEDF0F8, 0x33343A)
        case .destructive: return color(0xFCD5D2, 0x5A2424)
        case .switchOff: return color(0xC9CFDD, 0x3A3C45)
        case .status(let status): return ColorValue(colors(of: status, theme).background.1)
        case .note: return ColorValue(0xFFDC79)
        }
    }

    /// The color that stands for the edge of a frame while the canvas shows it at less than half of its size.
    static func solidEdge(ofFrameInFocus isInFocus: Bool, _ theme: Theme) -> ColorValue {
        switch theme {
        case .light: ColorValue(isInFocus ? 0x2261F0 : 0xD3D8E4)
        case .dark: ColorValue(isInFocus ? 0x5C86C9 : 0x33353C)
        }
    }

    /// Of the text and of the icon that go on it.
    static func textColor(on kind: Kind, _ theme: Theme) -> ColorValue {
        let tokens = Tokens.of(theme)
        return switch kind {
        case .primary, .create, .switchOn: tokens.primaryButtonText
        case .destructive: tokens.destructiveButtonText
        case .status(let status): ColorValue(colors(of: status, theme).text)
        case .railButton, .disabledTextButton: tokens.secondary
        case .note: tokens.noteText
        default: tokens.text
        }
    }

    private typealias Colors = (text: UInt32, background: (UInt32, UInt32), border: (UInt32, UInt32))

    private static func colors(of status: Status, _ theme: Theme) -> Colors {
        switch (status, theme) {
        case (.done, .dark): (0x8DF5B4, (0x0C1710, 0x1F6B3E), (0x1F6B3E, 0x8DF5B4))
        case (.working, .dark): (0x7FE9F5, (0x0B1518, 0x20626E), (0x20626E, 0x7FE9F5))
        case (.failed, .dark): (0xFFB3AE, (0x180D0D, 0x8A3835), (0x8A3835, 0xFFB3AE))
        case (.stopped, .dark): (0xC6C8D0, (0x121215, 0x4C4E57), (0x4C4E57, 0xC6C8D0))
        case (.warning, .dark): (0xFFD38F, (0x17120A, 0x6E4F1C), (0x6E4F1C, 0xFFD38F))
        case (.done, .light): (0x0E6B40, (0xF2FBF5, 0xBFEBD0), (0xBFEBD0, 0x0E6B40))
        case (.working, .light): (0x0A6577, (0xEFFAFC, 0xB5E6EE), (0xB5E6EE, 0x0A6577))
        case (.failed, .light): (0xA8272B, (0xFFF4F3, 0xFBCBC8), (0xFBCBC8, 0xA8272B))
        case (.stopped, .light): (0x4B5060, (0xFAFBFD, 0xD9DDE7), (0xD9DDE7, 0x4B5060))
        case (.warning, .light): (0x7F4F00, (0xFFF9EC, 0xFBE0AC), (0xFBE0AC, 0x7F4F00))
        }
    }

    private static func base(_ kind: Kind, _ theme: Theme, options: DisplayOptions) -> Surface {
        let isLight = theme == .light
        func down(_ light: (UInt32, UInt32), _ dark: (UInt32, UInt32)) -> Fill {
            let (first, last) = isLight ? light : dark
            return .linear(SurfaceGradient(180, ColorValue(first), ColorValue(last)))
        }
        func header(_ dark: UInt32) -> Fill {
            let first = AlphaColor(isLight ? 0xFFFFFF : dark), last = AlphaColor(color: solid(.frame, theme), alpha: 1)
            return .linear(SurfaceGradient(180, [(first, 0), (last, 1)], leadLimit: frameHeader))
        }
        func across(_ angle: CGFloat, _ colors: (UInt32, UInt32)) -> SurfaceGradient {
            SurfaceGradient(angle, ColorValue(colors.0), ColorValue(colors.1))
        }
        func line(_ light: CGFloat, _ dark: CGFloat) -> Edge {
            let color = isLight ? AlphaColor(0x19285A, light) : AlphaColor(0xFFFFFF, dark)
            return Edge(gradient: SurfaceGradient(180, [(color, 0), (color, 1)]), width: 1)
        }
        func topLight(_ dark: CGFloat) -> Shade { Shade(color: AlphaColor(0xFFFFFF, isLight ? 1 : dark), y: 1) }
        let plain = AlphaColor(color: solid(kind, theme), alpha: 1)

        switch kind {
        case .window:
            return Surface(fill: down((0xFBFCFE, 0xECEEF4), (0x26272C, 0x1B1C20)), edge: line(0.09, 0.05), inner: [topLight(0.16)])
        case .disabledTextButton:
            let separator = isLight ? AlphaColor(0x19285A, 0.10) : AlphaColor(0xFFFFFF, 0.08)
            let border = options.increasesContrast ? Tokens.of(theme, strong: true).secondary : separator.over(plain.color)
            return Surface(fill: .solid(plain), edge: Edge(gradient: SurfaceGradient(180, border, border), width: 1))
        case .well:
            return Surface(
                fill: down((0xDFE3EC, 0xE6E9F1), (0x0E0E11, 0x121216)),
                inner: isLight
                    ? [Shade(color: AlphaColor(0x19285A, 0.10), y: 2, blur: 7), Shade(color: AlphaColor(0x19285A, 0.10), y: 1)]
                    : [Shade(color: AlphaColor(0x000000, 0.5), y: 2, blur: 6), Shade(color: AlphaColor(0x000000), y: 1)],
                shadow: Shade(color: AlphaColor(0xFFFFFF, isLight ? 1 : 0.08), y: 1)
            )
        case .frame:
            let edge = isLight
                ? SurfaceGradient(160, [(AlphaColor(0xFFFFFF), 0), (AlphaColor(0x19285A, 0.12), 0.4), (AlphaColor(0x19285A, 0.10), 1)])
                : SurfaceGradient(160, [(AlphaColor(0xFFFFFF, 0.26), 0), (AlphaColor(0xFFFFFF, 0.05), 0.34), (AlphaColor(0xFFFFFF, 0.04), 1)])
            return Surface(fill: header(0x22232A), edge: Edge(gradient: edge, width: 1))
        case .focusedFrame:
            let edge = isLight
                ? SurfaceGradient(150, [
                    (AlphaColor(0x2261F0), 0), (AlphaColor(0x2261F0, 0.42), 0.34), (AlphaColor(0x5A5AF5, 0.36), 0.7),
                    (AlphaColor(0x6E5AFF), 1),
                ])
                : SurfaceGradient(150, [
                    (AlphaColor(0x82B4FF, 0.8), 0), (AlphaColor(0xFFFFFF, 0.08), 0.3), (AlphaColor(0xFFFFFF, 0.05), 0.74),
                    (AlphaColor(0x5A6EFF, 0.5), 1),
                ])
            return Surface(
                fill: header(0x262932), edge: Edge(gradient: edge, width: 1),
                shadow: isLight ? Shade(color: AlphaColor(0x283C78, 0.17), y: 22, blur: 50) : Shade(color: AlphaColor(0, 0.5), y: 24, blur: 60)
            )
        case .menu:
            return Surface(
                fill: down((0xFFFFFF, 0xF6F8FC), (0x2B2D34, 0x202126)), edge: line(0.09, 0.07), inner: isLight ? [] : [topLight(0.14)],
                shadow: isLight ? Shade(color: AlphaColor(0x283C78, 0.24), y: 24, blur: 56) : Shade(color: AlphaColor(0, 0.6), y: 24, blur: 60)
            )
        case .raised, .activeItem:
            return Surface(
                fill: down((0xFFFFFF, 0xF5F7FC), (0x3A3C44, 0x2A2B31)),
                spot: kind == .activeItem ? Spot(color: AlphaColor(0x3781FC, 0.36), x: 16, radius: CGSize(width: 90, height: 50)) : nil,
                edge: isLight ? line(0.07, 0) : nil, inner: [topLight(0.14)],
                shadow: isLight ? Shade(color: AlphaColor(0x283C78, 0.16), y: 3, blur: 9) : Shade(color: AlphaColor(0, 0.4), y: 3, blur: 8)
            )
        case .field:
            return Surface(
                fill: .solid(plain),
                inner: [isLight ? Shade(color: AlphaColor(0x19285A, 0.13), y: 1, blur: 4) : Shade(color: AlphaColor(0, 0.5), y: 2, blur: 6)],
                shadow: Shade(color: AlphaColor(0xFFFFFF, isLight ? 1 : 0.07), y: 1)
            )
        case .key: return Surface(fill: .solid(plain))
        case .switchOff:
            let line = AlphaColor(color: Tokens.of(theme, strong: false).trackBorder, alpha: 1)
            return Surface(fill: .solid(plain), edge: Edge(gradient: SurfaceGradient(180, [(line, 0), (line, 1)]), width: 1))
        case .disc:
            return Surface(
                fill: down((0xFFFFFF, 0xEFF2F8), (0x2B2D34, 0x1D1E22)), edge: isLight ? line(0.09, 0) : nil, inner: [topLight(0.14)],
                shadow: isLight ? Shade(color: AlphaColor(0x283C78, 0.10), y: 2, blur: 6) : nil
            )
        case .railButton: return Surface(fill: .solid(AlphaColor(0xFFFFFF, isLight ? 0.55 : 0.035)))
        case .primary:
            return Surface(
                fill: .linear(SurfaceGradient(115, [
                    (AlphaColor(0x3B88F6), 0), (AlphaColor(0x225CEE), 0.14), (AlphaColor(0x2456FA), 0.48), (AlphaColor(0x7E52F6), 1),
                ], leadLimit: primaryLead)),
                inner: [Shade(color: AlphaColor(0xFFFFFF, 0.6), y: 1, blur: 1)],
                glow: Shade(color: AlphaColor(0x376EFC, 0.42), blur: 22)
            )
        case .secondary:
            let edge = isLight
                ? SurfaceGradient(110, [(AlphaColor(0xE7A469), 0), (AlphaColor(0x7D93C6), 0.35), (AlphaColor(0xA56BEF), 1)])
                : SurfaceGradient(110, [(AlphaColor(0xF6D3B5), 0), (AlphaColor(0x6E86B8), 0.35), (AlphaColor(0xC99CFF), 1)])
            return Surface(fill: .solid(plain), edge: Edge(gradient: edge, width: 1.5))
        case .subtle: return Surface(fill: .solid(isLight ? AlphaColor(0x2346A0, 0.065) : AlphaColor(0xFFFFFF, 0.06)))
        case .destructive:
            return Surface(
                fill: .linear(across(100, isLight ? (0xFFF8F7, 0xFCD5D2) : (0x160D0E, 0x5A2424))),
                edge: Edge(gradient: across(100, isLight ? (0xF6B9B5, 0xC93A3E) : (0x4A2022, 0xFF9A92)), width: 1.5)
            )
        case .create:
            return Surface(
                fill: .radial(center: CGPoint(x: 0.5, y: 0.18), stops: [
                    SurfaceGradient.Stop(color: AlphaColor(0x569CFF), at: 0), SurfaceGradient.Stop(color: AlphaColor(0x3B7DFF), at: 0.46),
                    SurfaceGradient.Stop(color: AlphaColor(0x1C46EE), at: 1),
                ]),
                inner: [Shade(color: AlphaColor(0x8CC8FF, 0.5), y: -5, blur: 9), Shade(color: AlphaColor(0xFFFFFF, 0.9), y: 1, blur: 2)],
                glow: Shade(color: AlphaColor(0x2E63FF, 0.6), blur: 34)
            )
        case .switchOn: return Surface(fill: .linear(across(115, (0x4AA5FF, 0x2456FA))))
        case .status(let status):
            let colors = Self.colors(of: status, theme)
            return Surface(
                fill: .linear(across(100, colors.background)), edge: Edge(gradient: across(100, colors.border), width: 1.5)
            )
        case .note:
            let tokens = Tokens.of(theme, strong: false)
            return Surface(
                fill: .linear(SurfaceGradient(180, tokens.notePaperTop, tokens.notePaper)),
                inner: [Shade(color: AlphaColor(0xFFFFFF, 0.55), y: 1)]
            )
        }
    }

    /// Along the gradient of the main button: its lightest part ends here, and white letters start after it.
    static let primaryLead: CGFloat = 16
    /// The letters of the name of the project on the screen.
    static func activeItemText(_ theme: Theme) -> SurfaceGradient {
        let (first, last, end): (UInt32, UInt32, CGFloat) = theme == .light ? (0x1A49BC, 0x14161D, 0.7) : (0x8CC4FF, 0xFFFFFF, 0.6)
        return SurfaceGradient(90, [(AlphaColor(first), 0), (AlphaColor(last), end)])
    }
    /// The icon of that project without a color of its own, over the light at the start.
    static func activeItemIcon(_ theme: Theme) -> ColorValue { ColorValue(theme == .light ? 0x1C53C9 : 0x99C3FF) }
    /// What shows how much is done, over its track.
    static let progressFill = SurfaceGradient(90, ColorValue(0x4AA5FF), ColorValue(0x2456FA))
    /// How far the gradient of a frame goes down.
    static let frameHeader: CGFloat = 56
    /// Around the note in use, in both themes.
    static let noteShadow = Shade(color: AlphaColor(0x000000, 0.28), y: 18, blur: 40)
}

/// How much of a shade there is at a distance from the edge that casts it, positive on the side where it fades.
func shadeShare(at distance: CGFloat, blur: CGFloat) -> CGFloat {
    guard blur > 0 else { return distance < 0 ? 1 : 0 }
    // The blur of the design is two standard deviations.
    return CGFloat(erfc(Double(distance / (blur / 2)) / 2.0.squareRoot())) / 2
}

/// The glow around a rounded piece, with a hole where the piece is. It is a square with corners of `radius` in the middle
/// of a margin of `blur`, and its center stretches to any size.
struct GlowBitmap {
    let side: Int
    /// Red, green, blue and alpha, already multiplied by the alpha.
    let pixels: [UInt8]

    init(_ glow: Surface.Shade, radius: CGFloat, scale: CGFloat) {
        let length = Self.length(glow, radius: radius)
        side = Int((length * scale).rounded())
        let middle = length / 2, half = middle - glow.blur
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for row in 0..<side {
            for column in 0..<side {
                let x = abs((CGFloat(column) + 0.5) / scale - middle) - (half - radius)
                let y = abs((CGFloat(row) + 0.5) / scale - middle) - (half - radius)
                let outside = hypot(max(x, 0), max(y, 0)) + min(max(x, y), 0) - radius
                // The edge of the piece takes part of its pixel.
                let hole = min(max(outside * scale + 0.5, 0), 1)
                let alpha = glow.color.alpha * shadeShare(at: outside, blur: glow.blur) * hole
                let index = (row * side + column) * 4
                for (offset, part) in [glow.color.color.r, glow.color.color.g, glow.color.color.b].enumerated() {
                    pixels[index + offset] = UInt8((CGFloat(part) * alpha).rounded())
                }
                pixels[index + 3] = UInt8((alpha * 255).rounded())
            }
        }
        self.pixels = pixels
    }

    /// Of each side, in points.
    static func length(_ glow: Surface.Shade, radius: CGFloat) -> CGFloat { (radius + glow.blur) * 2 + 1 }
}
