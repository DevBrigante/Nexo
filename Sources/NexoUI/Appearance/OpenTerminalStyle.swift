import AppKit
import NexoCanvas
import NexoProtocol

extension Metrics {
    /// The card that asks what a new terminal opens with. The compact one is for a low window, and also for one where the other
    /// would start beside the buttons of the window.
    struct OpenTerminal: Equatable, Sendable {
        let width: CGFloat
        /// Of the card with each of its two sides.
        let detailsHeight, lookHeight: CGFloat
        /// From the edges of the card to what is in it.
        let margin: CGSize
        /// Whether the name of the two sides is beside the title, and not below it.
        let isTitleBeside: Bool
        /// From the title to the two sides, and from there to what they have.
        let tabsGap, contentGap: CGFloat
        /// Of each of the options with an icon.
        let optionGap, optionTop, optionBottom, optionRadius, optionIcon, optionIconGap: CGFloat
        /// From the options to the names of the fields, from a name to its field, and between the two fields.
        let fieldsGap, labelGap, fieldGap: CGFloat
        /// Between the two halves of the look.
        let columnGap: CGFloat
        let swatch: CGFloat
        /// From the colors to the name of the font, and from there to the one of the size.
        let fontGap, sizeGap: CGFloat

        static let regular = OpenTerminal(
            width: 700, detailsHeight: 470, lookHeight: 520, margin: CGSize(width: 28, height: 28), isTitleBeside: false,
            tabsGap: 20, contentGap: 20, optionGap: 10, optionTop: 16, optionBottom: 13, optionRadius: 22, optionIcon: 34,
            optionIconGap: 9, fieldsGap: 24, labelGap: Field.labelGap, fieldGap: 14, columnGap: 26, swatch: 38, fontGap: 24, sizeGap: 20
        )
        static let compact = OpenTerminal(
            width: 580, detailsHeight: 312, lookHeight: 364, margin: CGSize(width: 22, height: 16), isTitleBeside: true,
            tabsGap: 0, contentGap: 14, optionGap: 9, optionTop: 14, optionBottom: 11, optionRadius: 20, optionIcon: 28,
            optionIconGap: 8, fieldsGap: 14, labelGap: 5, fieldGap: 12, columnGap: 26, swatch: 30, fontGap: 16, sizeGap: 16
        )

        static func isCompact(in window: CGSize) -> Bool {
            window.height < Modal.lowWindow || Modal.cardTop(width: regular.width, inWindow: window.width) > 0
        }

        /// Of the band that says what an agent would reach, below the options and above the fields.
        static let warningHeight: CGFloat = 38
        static let warningTop: CGFloat = 12
        static let warningEnd: CGFloat = 14
        static let warningRadius: CGFloat = 14
        static let warningPadding: CGFloat = 13
        static let warningIcon: CGFloat = 18
        static let warningIconGap: CGFloat = 9
        /// How much taller the card gets with it.
        var warningRoom: CGFloat { Self.warningTop + Self.warningHeight + Self.warningEnd - fieldsGap }

        /// Beside the title, for the home folder.
        static let placeIcon: CGFloat = 16
        static let placeIconGap: CGFloat = 6

        static let swatchGap: CGFloat = 13
        /// From a color to the ring of the chosen one.
        static let swatchRingGap: CGFloat = 3
        /// From the ring of what is chosen to the one of the keyboard.
        static let focusGap: CGFloat = 2
        static let switchGap: CGFloat = 10

        /// Of the small terminal that shows how the new one will look.
        static let sampleRadius: CGFloat = 24
        static let sampleMargin = CGSize(width: 20, height: 14)
        static let sampleIcon: CGFloat = 24
        static let sampleIconGap: CGFloat = 10

        var optionHeight: CGFloat {
            optionTop + optionIcon + optionIconGap + (Fonts.optionSize(isCompact: isTitleBeside) * Text.lineHeight).rounded(.up) + optionBottom
        }
    }
}

extension Fonts {
    nonisolated static func optionSize(isCompact: Bool) -> CGFloat { isCompact ? 13 : 14 }
    /// Below the icon of what may open in a new terminal.
    static func option(isCompact: Bool) -> NSFont { inter(optionSize(isCompact: isCompact), weight: 500) }
    static var commandField: NSFont { mono(14) }
    static var homeWarning: NSFont { inter(13.5, weight: 400) }
    static var homeWarningPath: NSFont { mono(13.5) }
    static var openingPlace: NSFont { mono(13) }
    static var sampleTitle: NSFont { inter(15, weight: 700) }
}

extension Tokens {
    /// Behind what an agent would reach in the home folder.
    var homeWarningFill: AlphaColor { AlphaColor(color: warning, alpha: theme == .light ? 0.08 : 0.13) }
}

extension Surface {
    /// A color to choose. With a line around it when it could be taken for the card.
    static func swatch(_ color: ColorValue, line: ColorValue?) -> Surface {
        let edge = line.map { AlphaColor(color: $0, alpha: 1) }.map { SurfaceGradient(180, [($0, 0), ($0, 1)]) }
        return Surface(
            fill: .solid(AlphaColor(color: color, alpha: 1)), edge: edge.map { Edge(gradient: $0, width: Metrics.border) },
            inner: [Shade(color: AlphaColor(0xFFFFFF, 0.35), y: 1)]
        )
    }

    /// The one that follows the theme: the light terminal above and to the left, and the dark one below, in either theme.
    @MainActor static func themeSwatch(line: ColorValue) -> Surface {
        let light = AlphaColor(color: TerminalPalette.of(.light).background, alpha: 1)
        let dark = AlphaColor(color: TerminalPalette.of(.dark).background, alpha: 1)
        var surface = swatch(light.color, line: line)
        // They meet over about half a point, so that the diagonal has no steps.
        surface.fill = .linear(SurfaceGradient(135, [(light, 0), (light, 0.495), (dark, 0.505), (dark, 1)]))
        return surface
    }

    /// Of a small terminal in a card, which is sunk in it as a field.
    @MainActor static func sample(_ color: ColorValue, _ theme: Theme) -> Surface {
        var surface = Surface.of(.field, theme, options: .current)
        surface.fill = .solid(AlphaColor(color: color, alpha: 1))
        return surface
    }
}
