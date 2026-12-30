import AppKit
import NexoProtocol
import SwiftUI

extension ColorValue {
    var swiftUI: Color { Color(nsColor: ns) }
}

extension AlphaColor {
    var swiftUI: Color { Color(nsColor: ns) }
}

extension NSFont {
    var swiftUI: Font { Font(self) }
}

/// Draws one of the app vector icons inside SwiftUI, using the exact path from `Icons.swift`.
struct SwiftUIIcon: View {
    let icon: Icon
    let size: CGFloat
    let color: ColorValue

    var body: some View {
        Path { path in
            path.addPath(Path(icon.path(in: CGRect(x: 0, y: 0, width: size, height: size))))
        }
        .stroke(color.swiftUI, style: StrokeStyle(lineWidth: icon.strokeWidth, lineCap: .round, lineJoin: .round))
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Draws one of the full-color agent icons inside SwiftUI, using the active theme without tinting.
struct AgentIconView: View {
    let agent: Agent
    let size: CGFloat
    let theme: Theme
    let fallbackColor: ColorValue
    var store: VectorArtStore = .shared
    var slugMap: [Agent: String] = AgentArtwork.slugs
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pixels = VectorDrawing.snapDimension(size * displayScale)
        Group {
            if let cgImage = AgentArtwork.cgImage(for: agent, theme: theme, pixelSize: pixels, store: store, map: slugMap) {
                Image(decorative: cgImage, scale: displayScale)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            } else {
                SwiftUIIcon(icon: .terminal, size: size, color: fallbackColor)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Draws either a tinted UI symbol or a full-color agent artwork inside SwiftUI.
struct DisplayIconView: View {
    let icon: DisplayIcon
    let size: CGFloat
    let color: ColorValue
    let theme: Theme
    var fallbackColor: ColorValue? = nil
    var store: VectorArtStore = .shared

    var body: some View {
        switch icon {
        case .symbol(let symbol):
            SwiftUIIcon(icon: symbol, size: size, color: color)
        case .agent(let agent):
            AgentIconView(
                agent: agent,
                size: size,
                theme: theme,
                fallbackColor: fallbackColor ?? Tokens.of(theme).frameIcons,
                store: store
            )
        }
    }
}

/// The Nexo brand mark (João-de-barro) for the active channel.
struct BrandMarkView: View {
    let tokens: Tokens
    var side = Metrics.Welcome.brandSize
    var channel: AppChannel = .current
    var store: VectorArtStore = .shared
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let size = side, radius = side * Metrics.Welcome.brandRadius / Metrics.Welcome.brandSize
        let pixels = VectorDrawing.snapDimension(size * displayScale)
        Group {
            if let cgImage = BrandArtwork.cgImage(for: channel, pixelSize: pixels, store: store) {
                Image(decorative: cgImage, scale: displayScale)
                    .resizable()
                    .interpolation(.high)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: radius)
                        .fill(tokens.frameHeader.swiftUI)
                    SwiftUIIcon(icon: .terminal, size: size / 2, color: tokens.frameIcons)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .accessibilityHidden(true)
    }
}

/// Marks where a SwiftUI button is. The canvas decides the cursor by the view under the pointer, and the buttons of SwiftUI
/// have none of their own.
final class ClickArea: NSView {
    /// The click is for the button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Whether one of them shows at `point`, in window points. What scrolled out of a list does not.
    static func isShown(at point: CGPoint, in view: NSView) -> Bool {
        // On its own the visible part goes past the bounds, because only the list clips.
        if view is ClickArea { return view.bounds.intersection(view.visibleRect).contains(view.convert(point, from: nil)) }
        return view.subviews.contains { isShown(at: point, in: $0) }
    }
}

private struct ClickAreaMark: NSViewRepresentable {
    func makeNSView(context: Context) -> ClickArea { ClickArea() }
    func updateNSView(_ view: ClickArea, context: Context) {}
}

/// Every button in SwiftUI has this style: the plain one, with the cursor of a click.
struct ClickableButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.plain)
            .background(ClickAreaMark().allowsHitTesting(false).accessibilityHidden(true))
    }
}

extension PrimitiveButtonStyle where Self == ClickableButtonStyle {
    static var clickable: ClickableButtonStyle { ClickableButtonStyle() }
}

/// A button with a surface behind it, which answers to the pointer.
struct SurfaceButtonStyle: ButtonStyle {
    /// With `nil` it is a capsule that only shows under the pointer.
    let kind: Surface.Kind?
    var radius: CGFloat? = nil
    let theme: Theme

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, kind: kind, radius: radius, theme: theme)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let kind: Surface.Kind?
        let radius: CGFloat?
        let theme: Theme
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        private var state: Surface.State {
            guard isEnabled else { return .normal }
            return configuration.isPressed ? .pressed : isHovered ? .hovered : .normal
        }

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : Surface.disabledOpacity)
                .background {
                    if let kind {
                        Color.clear.surface(kind, radius: radius, state: state, isEnabled: isEnabled, theme: theme)
                    } else if let highlight = Surface.pointer(state, theme) {
                        Capsule().fill(highlight.swiftUI).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .background { if isEnabled { ClickAreaMark().allowsHitTesting(false).accessibilityHidden(true) } }
                .onHover { isHovered = $0 }
        }
    }
}

/// A key at the foot of a card that also takes a click, as "Esc  Fechar". Still, it is only its text. Under the pointer the text
/// is stronger and sits on a pill. With the keyboard it is stronger too, and whoever has it draws the ring.
struct KeyButtonStyle: ButtonStyle {
    let isFocused: Bool
    let theme: Theme

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isFocused: isFocused, theme: theme)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let isFocused: Bool
        let theme: Theme
        @State private var isHovered = false

        var body: some View {
            let tokens = Tokens.of(theme), isUnderPointer = isHovered || configuration.isPressed
            configuration.label
                .foregroundStyle(KeyButtonStyle.text(isUnderPointer: isUnderPointer, isFocused: isFocused, tokens).swiftUI)
                .background {
                    if isUnderPointer {
                        Color.clear.surface(.subtle, state: configuration.isPressed ? .pressed : .normal, theme: theme)
                    }
                }
                .contentShape(Rectangle())
                .background { ClickAreaMark().allowsHitTesting(false).accessibilityHidden(true) }
                .onHover { isHovered = $0 }
        }
    }

    /// Of the letters.
    nonisolated static func text(isUnderPointer: Bool, isFocused: Bool, _ tokens: Tokens) -> ColorValue {
        isUnderPointer || isFocused ? tokens.text : tokens.secondary
    }
}

/// A button styled with the app tokens, as `ActionButton` on the canvas.
struct SwiftUIButton: View {
    enum Style { case normal, primary, secondary, destructive, unavailable }

    let title: String
    let style: Style
    let tokens: Tokens
    var width: CGFloat? = nil
    var modal: Metrics.Modal? = nil
    let action: () -> Void

    /// What VoiceOver is told when Tab gets to a button of a panel that keeps the keyboard, as it says one by itself.
    static func spokenName(_ title: String) -> String { "\(title), botão" }

    private var surface: Surface.Kind {
        switch style {
        case .normal, .unavailable: .subtle
        case .primary: .primary
        case .secondary: .secondary
        case .destructive: .destructive
        }
    }

    private var foregroundColor: ColorValue {
        switch style {
        case .normal, .secondary, .unavailable: tokens.buttonText
        case .primary: tokens.primaryButtonText
        case .destructive: tokens.destructiveButtonText
        }
    }

    private var actionStyle: ActionButton.Style {
        switch style {
        case .normal, .unavailable: .normal
        case .primary: .primary
        case .secondary: .secondary
        case .destructive: .destructive
        }
    }

    private var font: NSFont {
        if let modal { return modal.buttonFont(actionStyle) }
        return style == .unavailable ? Fonts.unavailableButton : Fonts.panelButton
    }

    private var height: CGFloat { modal?.buttonHeight ?? Metrics.Dialog.buttonHeight }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(font.swiftUI)
                .foregroundStyle(foregroundColor.swiftUI)
                .lineLimit(1)
                .frame(
                    maxWidth: width == nil ? .infinity : width,
                    minHeight: height, maxHeight: height
                )
        }
        .buttonStyle(SurfaceButtonStyle(kind: surface, theme: tokens.theme))
        .disabled(style == .unavailable)
        .frame(width: width)
    }
}

/// The box of a row that may be checked, as `CheckBox` in a form. The row is the control.
struct SwiftUICheckBox: View {
    let isOn: Bool
    var isEnabled = true
    /// Out of a list, where its border is darker.
    var isAlone = false
    let tokens: Tokens

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.CheckBox.radius)
        shape
            .fill(isOn ? tokens.accent.swiftUI : .clear)
            .overlay {
                if isOn {
                    SwiftUIIcon(icon: .check, size: Metrics.CheckBox.rowSide, color: tokens.primaryButtonText)
                } else {
                    let border = isAlone ? tokens.checkBoxBorder : tokens.secondary
                    shape.strokeBorder(border.swiftUI, lineWidth: Metrics.Choice.checkBoxBorder)
                }
            }
            .frame(width: Metrics.CheckBox.rowSide, height: Metrics.CheckBox.rowSide)
            .opacity(isEnabled ? 1 : Surface.disabledOpacity)
    }
}

/// An indeterminate progress bar without a percentage, used while reading a slow project.
struct IndeterminateBar: View {
    let tokens: Tokens
    var maxWidth: CGFloat = Metrics.Opening.barWidth
    var segmentRatio: CGFloat = Metrics.Opening.barSegmentRatio
    /// The thin one is of a single color.
    var height: CGFloat = Metrics.Opening.barHeight
    /// Override for tests; `nil` follows the system Reduce Motion setting.
    var reduceMotion: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var phase: CGFloat = 0

    private var isMotionReduced: Bool { reduceMotion ?? systemReduceMotion }

    private var fill: AnyShapeStyle {
        guard height >= Metrics.Progress.height else { return AnyShapeStyle(tokens.accent.swiftUI) }
        return AnyShapeStyle(LinearGradient(
            colors: Surface.progressFill.stops.map(\.color.swiftUI), startPoint: .leading, endPoint: .trailing
        ))
    }

    static func segmentOffset(width: CGFloat, segment: CGFloat, phase: CGFloat, reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 0 : phase * (width - segment)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let segment = width * segmentRatio
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(tokens.progressTrack.swiftUI)
                Capsule()
                    .fill(fill)
                    .frame(width: segment)
                    .offset(x: Self.segmentOffset(width: width, segment: segment, phase: phase, reduceMotion: isMotionReduced))
            }
        }
        .frame(maxWidth: maxWidth, minHeight: height, maxHeight: height)
        .onAppear {
            updateAnimation()
        }
        .onChange(of: isMotionReduced) { _, _ in
            updateAnimation()
        }
        .accessibilityLabel("Carregando")
    }

    private func updateAnimation() {
        if isMotionReduced {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { phase = 0 }
        } else {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                phase = 1
            }
        }
    }
}

/// Tells that a project has programs running.
struct RunningDot: View {
    let tokens: Tokens
    var accessibilityLabelText: String? = nil

    var body: some View {
        Circle()
            .fill(tokens.progress.swiftUI)
            .frame(width: Metrics.WorkspacePanel.dot, height: Metrics.WorkspacePanel.dot)
            .accessibilityLabel(accessibilityLabelText ?? "")
            .accessibilityHidden(accessibilityLabelText == nil)
    }
}

/// A thin 1 pt separator using `dialogBorder` or `frameBorder`.
struct PanelDivider: View {
    let color: ColorValue
    var vertical: Bool = false

    var body: some View {
        Rectangle()
            .fill(color.swiftUI)
            .frame(width: vertical ? Metrics.border : nil, height: vertical ? nil : Metrics.border)
    }
}

/// Standard rounded card styling for SwiftUI panels and welcome sheets.
struct CardChrome: ViewModifier {
    let radius: CGFloat
    let background: ColorValue
    let border: ColorValue
    let shadow: CGFloat
    let tokens: Tokens

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: radius))
            // Of the card alone, so that nothing that changes in it draws the shadow again.
            .background(
                RoundedRectangle(cornerRadius: radius)
                    .fill(background.swiftUI)
                    .shadow(
                        color: tokens.shadow.swiftUI, radius: shadow * Metrics.Shadow.blur, x: 0, y: shadow * Metrics.Shadow.drop
                    )
            )
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border.swiftUI, lineWidth: Metrics.border))
    }
}

extension View {
    func cardChrome(radius: CGFloat, background: ColorValue, border: ColorValue, shadow: CGFloat, tokens: Tokens) -> some View {
        modifier(CardChrome(radius: radius, background: background, border: border, shadow: shadow, tokens: tokens))
    }

    /// Same ring as AppKit's `FocusOutline`: `Metrics.focus` wide, outside the control. The gap keeps it apart from one that is
    /// as blue as it is.
    func focusOutline(_ active: Bool, radius: CGFloat, gap: CGFloat = 0, tokens: Tokens) -> some View {
        overlay {
            if active {
                RoundedRectangle(cornerRadius: radius + gap + Metrics.focus / 2)
                    .stroke(tokens.accent.swiftUI, lineWidth: Metrics.focus)
                    .padding(-gap - Metrics.focus / 2)
            }
        }
    }
}

/// Only what is behind it shows.
extension Color { static var noFill: Color { clear } }
extension NSColor { static var noFill: NSColor { clear } }
