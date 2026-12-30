import AppKit
import NexoProtocol
import SwiftUI

extension Metrics {
    /// A folder in a list, with its name and one more line.
    struct ListRow: Equatable, Sendable {
        let height, radius: CGFloat
        /// To each side of what is in it.
        let padding: CGFloat
        let icon, iconGap: CGFloat
        /// Of the letters.
        let title, detail: CGFloat

        static let recent = ListRow(height: 64, radius: 24, padding: 18, icon: 22, iconGap: 15, title: 15, detail: 13)
        static let project = ListRow(height: 60, radius: 24, padding: 18, icon: 21, iconGap: 14, title: 15, detail: 13)
        static let compact = ListRow(height: 48, radius: 20, padding: 16, icon: 20, iconGap: 13, title: 14.5, detail: 12.5)

        static let lineGap: CGFloat = 2
        static let dotGap: CGFloat = 10
        /// Of the end of a list that goes on.
        static let fade: CGFloat = 28

        /// Of a list with more rows than fit in `room`: the last one shows only half, to tell that there is more.
        func shown(in room: CGFloat) -> CGFloat {
            let whole = (room / height - 0.5).rounded(.down)
            return whole < 1 ? max(0, room) : (whole + 0.5) * height
        }
    }

    /// How much is done, or that something goes on.
    enum Progress {
        static let height: CGFloat = 8
    }
}

/// A folder in two tones.
struct FolderIcon: View {
    let size: CGFloat
    let color: ColorValue

    private static let box: CGFloat = 24
    private static let backOpacity = 0.6

    var body: some View {
        ZStack {
            Path(Self.back).applying(scale).fill(color.swiftUI.opacity(Self.backOpacity))
            Path(Self.front).applying(scale).fill(color.swiftUI)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var scale: CGAffineTransform { CGAffineTransform(scaleX: size / Self.box, y: size / Self.box) }

    private static var back: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 3, y: 12))
        path.addArc(tangent1End: CGPoint(x: 3, y: 5), tangent2End: CGPoint(x: 9.5, y: 5), radius: 3)
        path.addLine(to: CGPoint(x: 9.5, y: 5))
        path.addQuadCurve(to: CGPoint(x: 11.6, y: 5.9), control: CGPoint(x: 10.75, y: 5))
        path.addLine(to: CGPoint(x: 13, y: 7.3))
        path.addArc(tangent1End: CGPoint(x: 21, y: 7.3), tangent2End: CGPoint(x: 21, y: 12), radius: 3)
        path.addLine(to: CGPoint(x: 21, y: 12))
        path.closeSubpath()
        return path
    }

    private static var front: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 3, y: 10.5))
        path.addLine(to: CGPoint(x: 21, y: 10.5))
        path.addArc(tangent1End: CGPoint(x: 21, y: 19), tangent2End: CGPoint(x: 3, y: 19), radius: 3)
        path.addArc(tangent1End: CGPoint(x: 3, y: 19), tangent2End: CGPoint(x: 3, y: 10.5), radius: 3)
        path.closeSubpath()
        return path
    }
}

/// The large folder of a project with nothing in it yet, with papers inside.
enum FolderPicture {
    private static let box = CGSize(width: 120, height: 98)
    static let size = CGSize(width: 96, height: 79)

    /// In a view whose y points down.
    static func draw(in rect: CGRect, theme: Theme, context: CGContext) {
        let isLight = theme == .light
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / box.width, y: rect.height / box.height)

        fill(back, isLight ? (0x5E86F2, 0x3E66DC) : (0x2A3C78, 0x1E2C5C), context)
        let paper: (UInt32, UInt32) = isLight ? (0xFFFFFF, 0xDCE6FC) : (0xF2F6FF, 0xB8CBF5)
        for (sheet, angle, opacity) in [
            (CGRect(x: 20, y: 11, width: 46, height: 50), -4, 1), (CGRect(x: 54, y: 15, width: 44, height: 46), 6, 0.92),
        ] as [(CGRect, CGFloat, CGFloat)] {
            context.saveGState()
            context.translateBy(x: sheet.midX, y: sheet.midY)
            context.rotate(by: angle * .pi / 180)
            context.translateBy(x: -sheet.midX, y: -sheet.midY)
            context.setAlpha(opacity)
            fill(CGPath(roundedRect: sheet, cornerWidth: 5, cornerHeight: 5, transform: nil), paper, context)
            context.restoreGState()
        }
        fill(front, isLight ? (0x7DA6FF, 0x2F62EE) : (0x3F6FF5, 0x1B3CB8), context)
        context.addPath(front)
        context.setStrokeColor(AlphaColor(0xAACDFF, 0.55).ns.cgColor)
        context.setLineWidth(1.3)
        context.strokePath()
    }

    private static func fill(_ path: CGPath, _ colors: (UInt32, UInt32), _ context: CGContext) {
        let ends = [ColorValue(colors.0).ns.cgColor, ColorValue(colors.1).ns.cgColor] as CFArray
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let gradient = CGGradient(colorsSpace: space, colors: ends, locations: nil)
        else { return }
        let area = path.boundingBoxOfPath
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(
            gradient, start: area.origin, end: CGPoint(x: area.minX + area.width / 4, y: area.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        context.restoreGState()
    }

    private static var back: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 9, y: 74))
        path.addArc(tangent1End: CGPoint(x: 9, y: 12), tangent2End: CGPoint(x: 111, y: 12), radius: 12)
        path.addArc(tangent1End: CGPoint(x: 111, y: 12), tangent2End: CGPoint(x: 111, y: 74), radius: 12)
        path.addLine(to: CGPoint(x: 111, y: 74))
        path.closeSubpath()
        return path
    }

    private static var front: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 5, y: 60))
        path.addArc(tangent1End: CGPoint(x: 5, y: 26), tangent2End: CGPoint(x: 45, y: 26), radius: 12)
        path.addLine(to: CGPoint(x: 45, y: 26))
        path.addCurve(to: CGPoint(x: 57, y: 30.5), control1: CGPoint(x: 50, y: 26), control2: CGPoint(x: 53.5, y: 27.5))
        path.addLine(to: CGPoint(x: 60.5, y: 33.5))
        path.addCurve(to: CGPoint(x: 70, y: 37), control1: CGPoint(x: 63.3, y: 35.8), control2: CGPoint(x: 66.5, y: 37))
        path.addArc(tangent1End: CGPoint(x: 115, y: 37), tangent2End: CGPoint(x: 115, y: 92), radius: 12)
        path.addArc(tangent1End: CGPoint(x: 115, y: 92), tangent2End: CGPoint(x: 5, y: 92), radius: 12)
        path.addArc(tangent1End: CGPoint(x: 5, y: 92), tangent2End: CGPoint(x: 5, y: 60), radius: 12)
        path.closeSubpath()
        return path
    }
}

/// A button as wide as its text, or wider.
struct CapsuleButton: View {
    let title: String
    var kind = Surface.Kind.subtle
    var height = Metrics.Button.height
    /// At the least.
    var width: CGFloat = 0
    let tokens: Tokens
    let action: () -> Void

    private var isSmall: Bool { height <= Metrics.Button.smallHeight }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Fonts.inter(isSmall ? 14 : 15, weight: kind == .subtle ? 500 : 600).swiftUI)
                .foregroundStyle(Surface.textColor(on: kind, tokens.theme).swiftUI)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, isSmall ? Metrics.Button.smallPadding : Metrics.Button.padding)
                .frame(minWidth: width, minHeight: height, maxHeight: height)
        }
        .buttonStyle(SurfaceButtonStyle(kind: kind, theme: tokens.theme))
    }
}

/// A folder in a list. The caller says what VoiceOver reads.
struct FolderRow<Detail: View, Ending: View>: View {
    let title: String
    let isSelected: Bool
    let look: Metrics.ListRow
    let tokens: Tokens
    let action: () -> Void
    @ViewBuilder let detail: Detail
    @ViewBuilder let ending: Ending
    @State private var isHovered = false

    private var background: Color {
        if isSelected { return tokens.selectedRowBackground.swiftUI }
        return isHovered ? Surface.pointer(.hovered, tokens.theme)?.swiftUI ?? .clear : .clear
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                FolderIcon(size: look.icon, color: isSelected ? tokens.blue : tokens.secondary)
                    .padding(.trailing, look.iconGap)
                VStack(alignment: .leading, spacing: Metrics.ListRow.lineGap) {
                    Text(title)
                        .font(Fonts.inter(look.title, weight: 500).swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .truncationMode(.tail)
                    detail
                        .font(Fonts.inter(look.detail, weight: 400).swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                ending
            }
            .padding(.horizontal, look.padding)
            .frame(maxWidth: .infinity, minHeight: look.height, maxHeight: look.height, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: look.radius).fill(background))
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .onHover { isHovered = $0 }
    }
}

extension View {
    /// The end of a list fades into `color` while there is more below.
    func fadesWhereItGoesOn(into color: ColorValue) -> some View { modifier(ListEndFade(color: color)) }
}

private struct ListEndFade: ViewModifier {
    let color: ColorValue
    @State private var hasMore = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { list in
                list.visibleRect.maxY < list.contentSize.height - 1
            } action: { _, hasMore in
                self.hasMore = hasMore
            }
            .overlay(alignment: .bottom) {
                if hasMore {
                    LinearGradient(colors: [color.swiftUI.opacity(0), color.swiftUI], startPoint: .top, endPoint: .bottom)
                        .frame(height: Metrics.ListRow.fade)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
