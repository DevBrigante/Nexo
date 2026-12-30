import NexoProtocol
import SwiftUI

/// Options side by side, with the chosen one raised. Return and Space choose, as in any button.
struct SegmentedChoice<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    let tokens: Tokens

    var body: some View {
        HStack(spacing: Metrics.Choice.segmentsGap) {
            ForEach(options, id: \.value) { option in
                Segment(title: option.title, isChosen: option.value == selection, tokens: tokens) { selection = option.value }
            }
        }
        .padding(Metrics.Choice.segmentsPadding)
        .frame(height: Metrics.Choice.segments)
        .surface(.well, theme: tokens.theme)
        .accessibilityElement(children: .contain)
    }

    private struct Segment: View {
        let title: String
        let isChosen: Bool
        let tokens: Tokens
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                Text(title)
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle((isChosen || isHovered ? tokens.text : tokens.secondary).swiftUI)
                    .lineLimit(1)
                    .padding(.horizontal, Metrics.Choice.segmentPadding)
                    .frame(maxHeight: .infinity)
                    .background { if isChosen { Color.clear.surface(.raised, theme: tokens.theme) } }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .onHover { isHovered = $0 }
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
    }
}

/// Turns something on and off. VoiceOver reads it as a switch, with this label.
struct SwitchControl: View {
    let label: String
    @Binding var isOn: Bool
    let tokens: Tokens
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private typealias C = Metrics.Choice

    var body: some View {
        Button { isOn.toggle() } label: {
            Circle()
                .fill(tokens.primaryButtonText.swiftUI)
                .frame(width: C.knob, height: C.knob)
                .padding(C.knobInset)
                .frame(width: C.toggle.width, height: C.toggle.height, alignment: isOn ? .trailing : .leading)
                .animation(reducesMotion ? nil : .easeOut(duration: Metrics.Motion.hover), value: isOn)
        }
        .buttonStyle(SurfaceButtonStyle(kind: isOn ? .switchOn : .switchOff, theme: tokens.theme))
        .accessibilityRepresentation { Toggle(label, isOn: $isOn).disabled(!isEnabled) }
    }
}

/// How something is going, with an icon and a word, so that the color is not the only sign.
struct StatusChip: View {
    let status: Surface.Status
    let icon: Icon
    let text: String
    let tokens: Tokens

    private typealias C = Metrics.Chip

    var body: some View {
        let color = Surface.textColor(on: .status(status), tokens.theme)
        HStack(spacing: C.iconGap) {
            SwiftUIIcon(icon: icon, size: C.icon, color: color)
            Text(text).font(Fonts.strongCaption.swiftUI).foregroundStyle(color.swiftUI).lineLimit(1)
        }
        .padding(.leading, C.leading)
        .padding(.trailing, C.trailing)
        .frame(height: C.height)
        .surface(.status(status), theme: tokens.theme)
        .accessibilityElement(children: .combine)
    }
}

/// A row of a list inside a card: an icon, one or two lines, and what goes at the end.
struct CardRow<Trailing: View>: View {
    let icon: Icon
    let title: String
    var detail: String? = nil
    let tokens: Tokens
    @ViewBuilder let trailing: Trailing

    private typealias R = Metrics.CardRow

    var body: some View {
        HStack(spacing: R.gap) {
            SwiftUIIcon(icon: icon, size: Metrics.Menu.icon, color: tokens.blue)
                .frame(width: R.disc, height: R.disc)
                .surface(.disc, theme: tokens.theme)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(Fonts.control.swiftUI).foregroundStyle(tokens.text.swiftUI).lineLimit(1)
                if let detail {
                    Text(detail).font(Fonts.caption.swiftUI).foregroundStyle(tokens.secondary.swiftUI).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, R.padding)
        .frame(height: R.height)
    }
}

/// An item of a menu. `keys` are the ones of its shortcut, one by one, and `spokenKeys` is what VoiceOver says for them.
struct MenuRow: View {
    let icon: Icon
    let title: String
    var keys: [String] = []
    var spokenKeys: String? = nil
    var isChecked = false
    /// By the arrows, when the keyboard goes through the menu.
    var isSelected = false
    let tokens: Tokens
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var isMarked: Bool { isEnabled && (isSelected || isHovered) }

    private typealias M = Metrics.Menu

    var body: some View {
        Button(action: action) {
            HStack(spacing: M.iconGap) {
                SwiftUIIcon(icon: icon, size: M.icon, color: isMarked ? tokens.blue : tokens.secondary)
                Text(title).font(Fonts.control.swiftUI).foregroundStyle(tokens.text.swiftUI).lineLimit(1)
                Spacer(minLength: 0)
                if isChecked { SwiftUIIcon(icon: .check, size: M.icon, color: tokens.secondary) }
                HStack(spacing: Metrics.KeyCap.gap) {
                    ForEach(Array(keys.enumerated()), id: \.offset) { KeyCap(text: $0.element, tokens: tokens) }
                }
                .accessibilityHidden(true)
            }
            .padding(.horizontal, M.rowPadding)
            .frame(height: M.row)
            .background { if isMarked { Color.clear.surface(.subtle, theme: tokens.theme) } }
            .opacity(isEnabled ? 1 : Surface.disabledOpacity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .onHover { isHovered = $0 }
        .accessibilityLabel([title, spokenKeys].compactMap(\.self).joined(separator: ", "))
        .accessibilityAddTraits(isChecked ? .isSelected : [])
    }
}

/// One key of a shortcut.
struct KeyCap: View {
    let text: String
    let tokens: Tokens

    private typealias K = Metrics.KeyCap

    var body: some View {
        Text(text)
            .font(Fonts.strongCaption.swiftUI)
            .foregroundStyle(tokens.text.swiftUI)
            .padding(.horizontal, text.count > 1 ? K.padding : 0)
            .frame(minWidth: K.side, minHeight: K.side, maxHeight: K.side)
            .surface(.key, radius: K.radius, theme: tokens.theme)
    }
}

/// What something under the pointer does, with its shortcut. The control says it to VoiceOver.
struct TipLabel: View {
    let text: String
    var shortcut: String? = nil
    let tokens: Tokens

    var body: some View {
        HStack(spacing: Metrics.KeyCap.gap) {
            Text(text).foregroundStyle(tokens.tipText.swiftUI)
            if let shortcut { Text(shortcut).foregroundStyle(tokens.secondary.swiftUI) }
        }
        .font(Fonts.strongCaption.swiftUI)
        .lineLimit(1)
        .padding(.horizontal, Metrics.Tip.padding)
        .frame(height: Metrics.Tip.height)
        .surface(.menu, theme: tokens.theme)
        .accessibilityHidden(true)
    }
}
