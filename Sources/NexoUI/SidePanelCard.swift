import AppKit
import NexoProtocol
import SwiftUI

/// The card of the panel of a wire, or of a group: its title, what it shows, which scrolls, and the buttons, which stay.
struct SidePanelCard<Target: Hashable, Fixed: View, Content: View, Buttons: View>: View {
    private typealias W = Metrics.WirePanel
    /// Another title is another page, which starts from its own top or end.
    let title: String
    /// The newest is at the end of a conversation.
    let startsAtEnd: Bool
    let isCloseFocused: Bool
    let scroll: ScrollRequest<Target>
    @Binding var showsBottomFade: Bool
    /// Of the window it is in: the width, the letters and the buttons follow it together.
    let look: Metrics.WirePanel
    let tokens: Tokens
    let onClose: () -> Void
    /// Called when the card gets shorter or taller than `shortHeight`.
    var onShortChange: (Bool) -> Void = { _ in }
    /// Always in view, and the content goes by below it.
    @ViewBuilder let fixed: () -> Fixed
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons
    @State private var follower = EndFollower()
    /// With a gesture of the person.
    @State private var isScrolling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: 0) { fixed() }
                .padding(.horizontal, look.modal.margin)
            list
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: Bool.self) { $0.size.height < W.shortHeight } action: { onShortChange($0) }
        .surface(.menu, radius: look.modal.radius, theme: tokens.theme)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(look.modal.titleFont.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: onClose) {
                SwiftUIIcon(icon: .close, size: Metrics.Modal.close, color: tokens.secondary)
                    .frame(width: W.closeHit, height: W.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(isCloseFocused, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel("Fechar")
        }
        .frame(height: look.modal.titleHeight)
        .padding(.leading, look.modal.margin)
        // The X itself is what keeps the distance from the edge.
        .padding(.trailing, Metrics.Modal.closeInset - (W.closeHit - Metrics.Modal.close) / 2)
        .padding(.top, look.modal.margin)
        .frame(height: look.modal.header, alignment: .top)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // At most 50 questions that are over, and the few that wait. A lazy stack only guesses where the end is.
                VStack(alignment: .leading, spacing: 0) {
                    content()
                    Spacer(minLength: 0).frame(height: look.contentTop).id(ContentEnd())
                }
                // Also when no text in it is that wide.
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, look.modal.margin)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(startsAtEnd ? .bottom : .top, for: .initialOffset)
            .onAppear {
                follower = EndFollower()
                if startsAtEnd { proxy.scrollTo(ContentEnd(), anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling && phase != .animating }
            // The end moves as the conversation grows, and as the panel changes its size.
            .onScrollGeometryChange(for: EndFollower.Place.self) { geometry in
                .init(offset: geometry.contentOffset.y, height: geometry.visibleRect.height, content: geometry.contentSize.height)
            } action: { old, new in
                if follower.moved(from: old, to: new, isScrolling: isScrolling), startsAtEnd {
                    proxy.scrollTo(ContentEnd(), anchor: .bottom)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.visibleRect.height < geometry.contentSize.height - Metrics.border
            } action: { _, hasMore in
                showsBottomFade = hasMore
            }
            .onChange(of: scroll) { _, request in
                if let target = request.target { proxy.scrollTo(target, anchor: .center) }
            }
        }
        .overlay(alignment: .bottom) {
            if showsBottomFade {
                LinearGradient(colors: [tokens.listEnd.swiftUI.opacity(0), tokens.listEnd.swiftUI], startPoint: .top, endPoint: .bottom)
                    .frame(height: look.fade)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .id(title)
    }

    private var footer: some View {
        HStack(spacing: W.buttonGap) {
            Spacer(minLength: 0)
            buttons()
        }
        .padding(.horizontal, look.modal.margin)
        .padding(.top, look.footerTop)
        .padding(.bottom, look.footerBottom)
    }
}

/// Where the content ends, with the room below it.
private struct ContentEnd: Hashable {}

/// These two lines stay above the messages. Their slots keep the divider in place regardless of how SwiftUI rounds the font height.
struct ConversationPause: View {
    let reason: String
    let look: Metrics.WirePanel
    let tokens: Tokens

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(reason)
                .text(look.agentFont, tokens.warning)
                .frame(height: look.titleAdvance, alignment: .topLeading)
            Text(WireText.howToGoOn)
                .text(look.noteFont, tokens.secondary)
                .frame(height: look.optionNoteAdvance, alignment: .topLeading)
            PanelDivider(color: tokens.dialogBorder)
        }
    }
}

extension View {
    /// From the top of this text to the top of what comes next. SwiftUI makes a text as tall as whole points, and with a fraction
    /// left in each one, what is below several of them would be a point too low.
    func advance(_ distance: CGFloat, _ font: NSFont) -> some View {
        padding(.bottom, max(0, distance - Fonts.naturalLineHeight(of: font).rounded(.up)))
    }

    func text(_ font: NSFont, _ color: ColorValue, pitch: CGFloat? = nil) -> some View {
        self.font(font.swiftUI).foregroundStyle(color.swiftUI)
            .lineSpacing(pitch.map { Fonts.lineSpacing(for: font, pitch: $0) } ?? 0)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension WireMessage.Tone {
    func color(_ tokens: Tokens) -> ColorValue {
        switch self {
        case .neutral: tokens.secondary
        case .warning: tokens.warning
        case .failure: tokens.error
        }
    }
}
