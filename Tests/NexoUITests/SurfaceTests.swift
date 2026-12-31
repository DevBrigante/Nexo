import AppKit
import NexoProtocol
import SwiftUI
import Testing
@testable import NexoUI

@Suite("Surfaces")
struct SurfaceTests {
    /// What a piece may be on: both ends of each background.
    private static func backgrounds(_ theme: Theme) -> [ColorValue] {
        [Surface.Kind.window, .menu, .frame, .focusedFrame].flatMap { ends(of: $0, theme) }
    }

    private static func ends(of kind: Surface.Kind, _ theme: Theme) -> [ColorValue] {
        guard case .linear(let gradient) = Surface.of(kind, theme).fill, let first = gradient.stops.first, let last = gradient.stops.last
        else { return [Surface.solid(kind, theme)] }
        return [first.color.color, last.color.color]
    }

    /// The background where letters may be, in a piece of this size.
    private static func behindText(_ surface: Surface, _ size: CGSize, padding: CGFloat, over backgrounds: [ColorValue]) -> [ColorValue] {
        var fills: [AlphaColor] = []
        switch surface.fill {
        case .solid(let color): fills = [color]
        case .linear(let gradient):
            let rect = CGRect(origin: .zero, size: size)
            // The box of a line of 15, and the two ends of the text are the worst places of it.
            for x in stride(from: padding, through: size.width - padding, by: 6) + [size.width - padding] {
                for y in [size.height / 2 - 9, size.height / 2, size.height / 2 + 9] {
                    fills.append(gradient.color(at: CGPoint(x: x, y: y), in: rect))
                }
            }
        case .radial(_, let stops): fills = stops.map(\.color)
        }
        return fills.flatMap { fill in
            backgrounds.map { background in
                let painted = fill.over(background)
                return surface.overlay?.over(painted) ?? painted
            }
        }
    }

    @Test(arguments: Theme.allCases, [CGFloat(70), 100, 220, 420])
    func `letters read well in the worst place of each button, whatever the pointer does`(theme: Theme, width: CGFloat) {
        let backgrounds = Self.backgrounds(theme)
        for kind in [Surface.Kind.primary, .secondary, .subtle, .destructive, .raised, .activeItem, .key, .field] {
            let color = Surface.textColor(on: kind, theme)
            for state in Surface.State.allCases {
                for (height, padding) in [
                    (Metrics.Button.height, Metrics.Button.padding), (Metrics.Button.smallHeight, Metrics.Button.smallPadding),
                    (Metrics.Dialog.buttonHeight, Metrics.Dialog.buttonPadding),
                ] {
                    let behind = Self.behindText(
                        .of(kind, theme, state: state), CGSize(width: width, height: height), padding: padding, over: backgrounds
                    )
                    let worst = behind.map { Contrast.ratio(color, $0) }.min() ?? 0
                    #expect(worst >= 4.5, "\(kind) \(state) \(width) × \(height): \(worst)")
                }
            }
        }
    }

    @Test(arguments: Theme.allCases, Surface.Status.allCases)
    func `the word of each status reads well`(theme: Theme, status: Surface.Status) {
        let kind = Surface.Kind.status(status), size = CGSize(width: 120, height: Metrics.Chip.height)
        for color in Self.behindText(.of(kind, theme), size, padding: Metrics.Chip.leading, over: Self.backgrounds(theme)) {
            #expect(Contrast.ratio(Surface.textColor(on: kind, theme), color) >= 4.5)
        }
    }

    @Test(arguments: Theme.allCases)
    func `every text reads well at both ends of every background`(theme: Theme) {
        let t = Tokens.of(theme)
        for kind in [Surface.Kind.window, .well, .frame, .focusedFrame, .menu, .disc, .field] {
            for background in Self.ends(of: kind, theme) {
                for (name, color) in [
                    ("text", t.text), ("secondary", t.secondary), ("blue", t.blue), ("error", t.error), ("warning", t.warning),
                    ("success", t.success), ("progress", t.progress),
                ] { #expect(Contrast.ratio(color, background) >= 4.5, "\(name) on \(kind)") }
            }
        }
    }

    @Test(arguments: Theme.allCases)
    func `asking macOS for more contrast and less transparency gives lines and plain colors`(theme: Theme) throws {
        let usual = Tokens.of(theme, strong: false, opaque: false), strong = Tokens.of(theme, strong: true, opaque: true)
        for (before, after) in [(usual.secondary, strong.secondary), (usual.frameBorder, strong.frameBorder)] {
            #expect(Contrast.ratio(after, usual.dialogBackground) > Contrast.ratio(before, usual.dialogBackground))
        }
        #expect(Contrast.ratio(strong.frameBorder, strong.dialogBackground) >= 4.5)
        #expect(strong.dialogOverlay.alpha == 0.92 && usual.dialogOverlay.alpha < 0.7)
        for kind in [Surface.Kind.primary, .menu, .focusedFrame, .activeItem, .create, .destructive] {
            let plain = Surface.of(kind, theme, options: DisplayOptions(reducesTransparency: true))
            #expect(plain.fill == .solid(AlphaColor(color: Surface.solid(kind, theme), alpha: 1)))
            #expect(plain.glow == nil && plain.spot == nil)
            for state in Surface.State.allCases {
                let solid = Surface.solid(kind, theme), overlay = Surface.of(kind, theme, state: state).overlay
                #expect(Contrast.ratio(Surface.textColor(on: kind, theme), overlay?.over(solid) ?? solid) >= 4.5, "\(kind) \(state)")
            }
        }
        for kind in [Surface.Kind.field, .subtle, .primary, .menu, .frame] {
            let edge = try #require(Surface.of(kind, theme, options: DisplayOptions(increasesContrast: true)).edge)
            #expect(edge.width >= 1 && edge.gradient.stops.allSatisfy { $0.color.alpha == 1 && $0.color.color == strong.secondary })
        }
        // The one with the keyboard still stands out among the others.
        let focused = try #require(Surface.of(.focusedFrame, theme, options: DisplayOptions(increasesContrast: true)).edge)
        #expect(focused.width == 2 && focused.gradient.stops.allSatisfy { $0.color == AlphaColor(color: strong.accent, alpha: 1) })
    }

    @Test(arguments: Theme.allCases)
    func `under the pointer the blue buttons keep their color and only glow more`(theme: Theme) throws {
        for kind in [Surface.Kind.primary, .create] {
            let normal = Surface.of(kind, theme), hovered = Surface.of(kind, theme, state: .hovered)
            #expect(hovered.fill == normal.fill && hovered.overlay == nil && hovered.glow == normal.glow)
            #expect(hovered.hoverGlow != nil && normal.hoverGlow == nil && Surface.of(kind, theme, state: .pressed).hoverGlow == nil)
            #expect(Surface.of(kind, theme, state: .hovered, options: DisplayOptions(reducesTransparency: true)).hoverGlow != nil)
        }
        #expect(Surface.of(.subtle, theme, state: .hovered).hoverGlow == nil)
        // The top of the plus is where the button is lightest behind it.
        guard case .radial(let center, let stops) = Surface.of(.create, theme).fill else { Issue.record("no gradient"); return }
        let side = Metrics.Button.create, middle = CGPoint(x: side * center.x, y: side * center.y)
        let at = (side / 2 - Metrics.Button.roundIcon / 2 - middle.y) / hypot(side / 2, side - middle.y)
        let behind = stops[0].color.mixed(with: stops[1].color, at / stops[1].at).color
        #expect(Contrast.ratio(ColorValue(0xFFFFFF), behind) >= 3)
    }

    @Test(arguments: Theme.allCases)
    func `a map tells its terminals apart, also with more contrast`(theme: Theme) {
        for strong in [false, true] {
            let t = Tokens.of(theme, strong: strong, opaque: false)
            #expect(t.mapTerminal != t.mapInactiveTerminal && Contrast.ratio(t.mapInactiveTerminal, t.mapSurface) >= 3)
        }
    }

    @Test(arguments: Theme.allCases)
    func `a switch that is off shows its track on a dialog and on the window`(theme: Theme) throws {
        let off = Surface.of(.switchOff, theme), line = try #require(off.edge?.gradient.stops.first).color.color
        #expect(off.edge?.width == 1 && off.fill == .solid(AlphaColor(color: Tokens.of(theme).progressTrack, alpha: 1)))
        for background in Self.ends(of: .menu, theme) + Self.ends(of: .window, theme) {
            #expect(Contrast.ratio(line, background) >= 3, "\(background)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `an icon of the rail and the name of a project read well, whatever the pointer does`(theme: Theme) {
        let t = Tokens.of(theme), well = Self.ends(of: .well, theme)
        for state in Surface.State.allCases {
            let raised = Self.ends(of: .raised, theme).map { Surface.of(.raised, theme, state: state).overlay?.over($0) ?? $0 }
            #expect(raised.allSatisfy { Contrast.ratio(t.text, $0) >= 4.5 && Contrast.ratio(t.blue, $0) >= 3 }, "\(state)")
        }
        for color in Surface.activeItemText(theme).stops.map(\.color.color) {
            #expect(Self.ends(of: .raised, theme).allSatisfy { Contrast.ratio(color, $0) >= 4.5 })
        }
        #expect(well.allSatisfy { Contrast.ratio(t.secondary, Surface.pointer(.hovered, theme)?.over($0) ?? $0) >= 4.5 })
    }

    @Test(arguments: Theme.allCases)
    func `a frame ends its gradient with the header, in the color of the terminal`(theme: Theme) {
        for (kind, height) in [(Surface.Kind.frame, 130.0), (.frame, 900), (.focusedFrame, 400)] {
            guard case .linear(let gradient) = Surface.of(kind, theme).fill else { Issue.record("no gradient"); return }
            let rect = CGRect(x: 0, y: 0, width: 300, height: height), terminal = TerminalPalette.of(theme).background
            for y in stride(from: Surface.frameHeader, through: height, by: 10) {
                #expect(gradient.color(at: CGPoint(x: 20, y: y), in: rect).color == terminal, "\(kind) \(height) \(y)")
            }
            #expect(gradient.color(at: CGPoint(x: 20, y: 0), in: rect).color != terminal)
        }
        #expect(Tokens.of(theme).frameFooter == TerminalPalette.of(theme).background)
    }

    @Test func `a gradient goes the way of its angle, and starts and ends where it says`() {
        let black = ColorValue(0x000000), white = ColorValue(0xFFFFFF), rect = CGRect(x: 10, y: 20, width: 100, height: 40)
        let down = SurfaceGradient(180, black, white), right = SurfaceGradient(90, black, white)
        for x in [10.0, 110] {
            #expect(down.color(at: CGPoint(x: x, y: 20), in: rect).color == black)
            #expect(down.color(at: CGPoint(x: x, y: 60), in: rect).color == white)
        }
        #expect(right.color(at: CGPoint(x: 10, y: 60), in: rect).color == black)
        #expect(right.color(at: CGPoint(x: 110, y: 20), in: rect).color == white)
        #expect(right.color(at: CGPoint(x: 60, y: 40), in: rect).color.isNear(ColorValue(0x808080), 1))

        // The lead does not grow with the piece, and a short one keeps its place.
        let lead = SurfaceGradient(90, [(AlphaColor(0), 0), (AlphaColor(0xFFFFFF), 0.5), (AlphaColor(0xFFFFFF), 1)], leadLimit: 16)
        for (width, end) in [(20.0, 10.0), (100, 16), (1000, 16)] {
            let rect = CGRect(x: 0, y: 0, width: width, height: 10)
            #expect(lead.color(at: CGPoint(x: end, y: 5), in: rect).color == white, "\(width)")
            #expect(lead.color(at: CGPoint(x: end / 2, y: 5), in: rect).color.isNear(ColorValue(0x808080), 1), "\(width)")
        }
        #expect(down.color(at: .zero, in: .zero) == AlphaColor(0, 0))
    }

    @Test func `the glow fades away from the piece, is the same on each side, and leaves a hole for the piece`() {
        let glow = Surface.Shade(color: AlphaColor(0x376EFC, 0.42), blur: 22), bitmap = GlowBitmap(glow, radius: 21, scale: 2)
        #expect(bitmap.side == 174 && bitmap.pixels.count == 174 * 174 * 4)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bitmap.pixels[(y * bitmap.side + x) * 4 + 3] }
        let middle = bitmap.side / 2, row = (0..<middle).map { alpha($0, middle) }
        // The margin has 22 points.
        #expect(zip(row[..<44], row[1..<44]).allSatisfy { $0 <= $1 } && row[0] <= 3 && row[43] >= 50)
        #expect(row[44...].allSatisfy { $0 == 0 })
        for i in stride(from: 0, to: bitmap.side, by: 7) {
            #expect(alpha(i, 10) == alpha(bitmap.side - 1 - i, 10) && alpha(i, 10) == alpha(10, i))
        }
        // No color is stronger than its alpha.
        for index in stride(from: 0, to: bitmap.pixels.count, by: 4) where bitmap.pixels[index + 3] > 0 {
            #expect((0..<3).allSatisfy { bitmap.pixels[index + $0] <= bitmap.pixels[index + 3] })
        }
        #expect(shadeShare(at: 0, blur: 22) == 0.5 && shadeShare(at: -30, blur: 22) > 0.99 && shadeShare(at: 30, blur: 22) < 0.01)
        #expect(shadeShare(at: -1, blur: 0) == 1 && shadeShare(at: 1, blur: 0) == 0)
    }
}

/// Knows how many times it was asked to draw again.
private final class CountedSurface: SurfaceView {
    private(set) var requests = 0
    override var needsDisplay: Bool { willSet { if newValue { requests += 1 } } }
}

@MainActor
@Suite("Painting of surfaces")
struct SurfacePaintingTests {
    private func covers(_ path: CGPath?, _ rect: CGRect) -> Bool {
        guard let box = path?.boundingBox else { return false }
        return [box.minX - rect.minX, box.minY - rect.minY, box.maxX - rect.maxX, box.maxY - rect.maxY].allSatisfy { abs($0) < 0.01 }
    }

    private func view(_ kind: Surface.Kind, _ size: CGSize, radius: CGFloat? = nil, theme: Theme = .dark) -> SurfaceView {
        DisplayOptions.override = DisplayOptions()
        let view = SurfaceView(kind, radius: radius, theme: theme)
        view.setFrameSize(size)
        return view
    }

    @Test func `a shadow always comes with its path, and follows the size`() throws {
        let menu = view(.menu, CGSize(width: 200, height: 120), radius: 26), layer = try #require(menu.layer)
        #expect(layer.shadowOpacity > 0 && layer.shadowOffset.height > 0 && covers(layer.shadowPath, menu.bounds))
        menu.setFrameSize(CGSize(width: 300, height: 90))
        #expect(covers(layer.shadowPath, CGRect(x: 0, y: 0, width: 300, height: 90)))
        // Only the frame in use casts one.
        let frame = view(.frame, CGSize(width: 200, height: 120), radius: 26, theme: .light)
        #expect(frame.layer?.shadowOpacity == 0)
        frame.kind = .focusedFrame
        #expect(covers(frame.layer?.shadowPath, frame.bounds))
        #expect(frame.layer?.shadowOpacity == 0.17 && (frame.layer?.shadowOffset.height ?? 0) > 0)
        frame.kind = .frame
        #expect(frame.layer?.shadowOpacity == 0)
        let card = DialogCard(theme: .light)
        card.frame = CGRect(x: 0, y: 0, width: 460, height: 222)
        #expect(covers(card.layer?.shadowPath, card.bounds))
        #expect(card.layer?.shadowOpacity == 0.24 && (card.layer?.shadowOffset.height ?? 0) > 0)
    }

    /// The offset is compared with where the layer has the bottom of the view. A screenshot can not tell: `cacheDisplay` paints
    /// the shadow with Core Graphics, where a positive offset always goes up, while the window goes by the y of the layer.
    @Test func `a shadow falls towards the bottom of its view, whichever way its y points`() async throws {
        func fall(_ view: NSView) throws -> CGFloat {
            let box = view.bounds, (top, bottom) = view.isFlipped ? (box.minY, box.maxY) : (box.maxY, box.minY)
            let down = view.convertToLayer(CGPoint(x: 0, y: bottom)).y - view.convertToLayer(CGPoint(x: 0, y: top)).y
            return try #require(view.layer).shadowOffset.height * (down > 0 ? 1 : -1)
        }
        let scene = Scene(), area = CGRect(x: 150, y: 200, width: 200, height: 60)
        let shade = try #require(Surface.of(.menu, .light).shadow)
        // Sized before entering the window, as most are.
        let flipped = view(.menu, area.size, radius: 16, theme: .light), upright = NSView(frame: area)
        flipped.frame.origin = area.origin
        upright.castShadow(shade, radius: 16)
        #expect(flipped.isFlipped && !upright.isFlipped)
        for piece in [flipped, upright] {
            scene.canvas.addSubview(piece)
            defer { piece.removeFromSuperview() }
            scene.window.layoutIfNeeded()
            #expect(try fall(piece) == shade.y, "flipped: \(piece.isFlipped)")
        }
        // A frame of the canvas has a shadow of its own, in the scale of its layer.
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.window.layoutIfNeeded()
        #expect(frameView.isLit && frameView.layer?.shadowOpacity == 0.17)
        #expect(try fall(frameView) > 0)
    }

    @Test func `pieces with the same corners share one picture of the glow`() throws {
        let glow = try #require(Surface.of(.primary, .dark).glow)
        let first = try #require(Glow.image(glow, radius: 16)), second = try #require(Glow.image(glow, radius: 16))
        #expect(first === second && Glow.image(glow, radius: 21) !== first)
        let narrow = view(.primary, CGSize(width: 100, height: 32)), wide = view(.primary, CGSize(width: 260, height: 32))
        let pictures = try [narrow, wide].map { try ObjectIdentifier(#require($0.layer?.sublayers?.first?.contents) as AnyObject) }
        #expect(pictures[0] == pictures[1])
        // The pointer adds one more picture, still and shared, and takes it away.
        for piece in [narrow, wide] { piece.state = .hovered }
        let added = try [narrow, wide].map { try ObjectIdentifier(#require($0.layer?.sublayers?.last?.contents) as AnyObject) }
        #expect(narrow.layer?.sublayers?.count == 2 && added[0] == added[1] && added[0] != pictures[0])
        #expect(narrow.layer?.sublayers?.allSatisfy { $0.animationKeys()?.isEmpty != false } == true)
        for piece in [narrow, wide] { piece.state = .normal }
        #expect(narrow.layer?.sublayers?.count == 1)
        narrow.isEnabled = false
        #expect(narrow.layer?.sublayers?.isEmpty != false && narrow.alphaValue == Surface.disabledOpacity)
        narrow.isEnabled = true
        #expect(narrow.layer?.sublayers?.count == 1 && narrow.alphaValue == 1)
    }

    @Test func `it draws again only when something in it changes`() {
        let piece = CountedSurface(.subtle, theme: .dark)
        piece.setFrameSize(CGSize(width: 100, height: 32))
        func asks(_ change: () -> Void) -> Bool {
            let before = piece.requests
            change()
            return piece.requests > before
        }
        #expect(asks { piece.state = .hovered })
        #expect(asks { piece.theme = .light })
        #expect(asks { piece.kind = .destructive })
        #expect(asks { piece.setFrameSize(CGSize(width: 120, height: 32)) })
        #expect(!asks { piece.state = .hovered })
        #expect(!asks { piece.theme = .light })
        #expect(!asks { piece.kind = .destructive })
        #expect(!asks { piece.setFrameSize(CGSize(width: 120, height: 32)) })
        #expect(!asks { piece.setFrameOrigin(CGPoint(x: 50, y: 50)) })
    }

    @Test func `it takes no clicks, and corners larger than it do no harm`() {
        let piece = view(.menu, CGSize(width: 20, height: 10), radius: 26)
        #expect(piece.hitTest(CGPoint(x: 5, y: 5)) == nil && !piece.isAccessibilityElement())
        for size in [CGSize.zero, CGSize(width: 1, height: 1), CGSize(width: 0, height: 40)] {
            #expect(Surface.path(CGRect(origin: .zero, size: size), radius: 26).boundingBox.width <= size.width)
        }
    }

    @Test(arguments: Theme.allCases)
    func `what is drawn has the colors of the design`(theme: Theme) throws {
        let scene = Scene()
        for (index, kind) in [Surface.Kind.primary, .destructive, .menu, .raised, .field].enumerated() {
            let piece = view(kind, CGSize(width: 200, height: 42), theme: theme)
            piece.frame.origin = CGPoint(x: 300, y: 200 + CGFloat(index) * 60)
            scene.canvas.addSubview(piece)
            defer { piece.removeFromSuperview() }
            let image = try scene.screenshot(piece), rect = CGRect(x: 0, y: 0, width: 200, height: 42)
            for x in [30, 100, 170] {
                let expected: ColorValue = switch piece.surface.fill {
                case .linear(let gradient): gradient.color(at: CGPoint(x: Double(x) + 0.5, y: 21.5), in: rect).color
                default: Surface.solid(kind, theme)
                }
                #expect(image.color(x, 21).isNear(expected), "\(kind) \(x): \(image.color(x, 21)) of \(expected)")
            }
        }
    }

    @Test(arguments: Theme.allCases)
    func `disabled text buttons use an opaque neutral face with readable text`(theme: Theme) throws {
        let kind = Surface.Kind.disabledTextButton
        let surface = Surface.of(kind, theme, state: .hovered)
        let tokens = Tokens.of(theme, strong: false)
        guard case .solid(let fill) = surface.fill else {
            Issue.record("Expected a solid disabled button fill")
            return
        }
        #expect(fill == AlphaColor(color: Surface.solid(.window, theme), alpha: 1))
        let separator = ColorValue(theme == .light ? 0xDEE1EA : 0x313236)
        #expect(surface.edge?.width == 1 && surface.edge?.gradient.stops.allSatisfy {
            $0.color == AlphaColor(color: separator, alpha: 1)
        } == true)
        let strong = Surface.of(kind, theme, options: DisplayOptions(increasesContrast: true))
        #expect(strong.edge?.width == 1 && strong.edge?.gradient.stops.allSatisfy {
            $0.color == AlphaColor(color: Tokens.of(theme, strong: true).secondary, alpha: 1)
        } == true)
        #expect(surface.spot == nil && surface.inner.isEmpty && surface.shadow == nil)
        #expect(surface.glow == nil && surface.hoverGlow == nil && surface.overlay == nil)
        #expect(Contrast.ratio(tokens.secondary, fill.color) >= 4.5)
        #expect(Contrast.ratio(Surface.textColor(on: kind, theme), fill.color) >= 4.5)

        for style: ActionButton.Style in [.normal, .primary, .secondary, .destructive, .canvas] {
            let button = ActionButton("Criar", icon: .find, style: style, theme: theme)
            let width = button.smallWidth
            let face = try #require(button.subviews.compactMap { $0 as? SurfaceView }.first)
            button.isEnabled = false
            #expect(!face.isHidden && face.kind == kind && face.alphaValue == 1)
            #expect(button.label.color == Tokens.of(theme).secondary.ns && button.label.alphaValue == 1)
            #expect(button.label.drawingFont == Fonts.inter(button.label.font.pointSize, weight: 500))
            #expect(button.smallWidth == width)
            button.isEnabled = true
            #expect(button.label.drawingFont == button.label.font && button.smallWidth == width)
            #expect(face.isHidden == style.isInLine)
        }
        let link = ActionButton("Alterar…", style: .link, theme: theme)
        let linkWidth = link.smallWidth
        let face = try #require(link.subviews.compactMap { $0 as? SurfaceView }.first)
        link.isEnabled = false
        #expect(face.isHidden && link.label.alphaValue == 1 && link.smallWidth == linkWidth)
        #expect(link.label.color == Tokens.of(theme).secondary.ns && link.label.drawingFont == Fonts.noticeAction)
    }

    @Test(arguments: Theme.allCases)
    func `disabling a SwiftUI text button paints the neutral border and text at the same size`(theme: Theme) throws {
        let scene = Scene(), tokens = Tokens.of(theme)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let button = CapsuleButton(title: "MMMM", kind: .primary, tokens: tokens) {}
        let enabled = NSHostingView(rootView: button.disabled(false))
        let disabled = NSHostingView(rootView: button.disabled(true))
        #expect(enabled.fittingSize == disabled.fittingSize)
        disabled.frame = CGRect(origin: CGPoint(x: 300, y: 300), size: disabled.fittingSize)
        scene.canvas.addSubview(disabled)
        let shot = try scene.screenshot(disabled, pixelsPerPoint: 2)
        let x = shot.pixelsWide / 2, y = shot.pixelsHigh / 2
        let kind = Surface.Kind.disabledTextButton
        let edge = try #require(Surface.of(kind, theme, options: .current).edge?.gradient.stops.first?.color.color)
        #expect(shot.color(x, 1).isClose(edge))
        #expect(shot.color(8, y).isClose(Surface.solid(.window, theme)))
        #expect(shot.has(tokens.secondary, in: CGRect(x: 12, y: 8, width: CGFloat(shot.pixelsWide - 24), height: CGFloat(shot.pixelsHigh - 16))))
    }

    @Test func `a button that is pressed looks so, and goes back`() throws {
        let scene = Scene(), button = ActionButton("Criar", style: .normal, theme: .light)
        button.frame = CGRect(x: 300, y: 300, width: 100, height: 32)
        scene.canvas.addSubview(button)
        func middle() throws -> ColorValue { try scene.screenshot(button).color(12, 16) }
        #expect(button.look == .normal)
        let normal = try middle()
        let event = scene.pointer(.mouseMoved, CGPoint(x: 350, y: 316))
        button.mouseDown(with: event)
        #expect(button.look == .pressed)
        #expect(try middle() != normal)
        button.mouseUp(with: event)
        #expect(button.look != .pressed)
        button.isEnabled = false
        #expect(button.look == .normal && button.label.alphaValue == 1)
        button.mouseDown(with: event)
        #expect(button.look == .normal)
    }

    @Test func `the keyboard presses a round button, and an open one of the rail is raised`() throws {
        let scene = Scene(), button = RoundButton(.find, style: .rail, label: "Buscar", theme: .dark)
        button.frame = CGRect(origin: CGPoint(x: 300, y: 300), size: CGSize(width: 52, height: 52))
        var clicks = 0
        button.onClick = { clicks += 1 }
        scene.canvas.addSubview(button)
        #expect(RoundButton.side(.rail) == 52 && RoundButton.side(.create) == 56 && RoundButton.side(.send) == 36)
        #expect(!button.acceptsFirstResponder)
        button.takesKeyboard = true
        try #require(scene.window.makeFirstResponder(button))
        scene.key(" ", code: 49)
        #expect(clicks == 1 && button.isAccessibilityFocused())
        let closed = try scene.screenshot(button).color(8, 26)
        // Pressed it rises, darker than the one that is open.
        let press = scene.pointer(.mouseMoved, CGPoint(x: 326, y: 326))
        button.mouseDown(with: press)
        let pressed = try scene.screenshot(button).color(8, 26)
        button.mouseUp(with: press)
        button.isOpen = true
        let open = try scene.screenshot(button).color(8, 26)
        #expect(open != closed && pressed != closed && pressed != open)
        let before = clicks
        button.isEnabled = false
        #expect(!button.accessibilityPerformPress() && clicks == before)
    }

    @Test func `the longest notices fit in the smallest window`() {
        let refusal = HandoffRefusal(terminal: TerminalID(), from: [.antigravity], to: .codex, reason: .toResume)
        for notice in [CanvasNotice.damagedLayout, .handoffRefused(refusal), .noService, .commandCopied] {
            let view = NoticeView(notice, theme: .light) {}, window = CGRect(origin: .zero, size: Metrics.minWindow)
            view.place(in: window)
            view.layout()
            #expect(view.text.naturalWidth <= view.text.frame.width, "\(notice)")
            #expect(window.insetBy(dx: Metrics.Notice.margin, dy: 0).contains(view.frame), "\(notice)")
            guard let button = view.button else { continue }
            button.layout()
            #expect(view.text.frame.maxX <= button.frame.minX && button.label.naturalWidth <= button.label.frame.width)
        }
    }

    @Test func `the pieces of the panels have the sizes of the design`() {
        let tokens = Tokens.of(.dark)
        func size(_ view: some View) -> CGSize { NSHostingView(rootView: view).fittingSize }
        #expect(size(SwitchControl(label: "Som", isOn: .constant(true), tokens: tokens)) == CGSize(width: 46, height: 28))
        #expect(size(StatusChip(status: .done, icon: .check, text: "Pronto", tokens: tokens)).height == 32)
        #expect(size(MenuRow(icon: .plus, title: "Nova worktree", keys: ["⌘", "N"], tokens: tokens) {}).height == 44)
        #expect(size(CardRow(icon: .folder, title: "a", detail: "~/a", tokens: tokens) { EmptyView() }).height == 62)
        #expect(size(KeyCap(text: "N", tokens: tokens)) == CGSize(width: 26, height: 26))
        #expect(size(TipLabel(text: "Buscar", shortcut: "⌘F", tokens: tokens)).height == Metrics.Tip.height)
        let choice = SegmentedChoice(options: [(0, "Junto"), (1, "Lado a lado")], selection: .constant(0), tokens: tokens)
        #expect(size(choice).height == 42)
    }
}
