import AppKit
import NexoProtocol
import SwiftUI

/// The card of the panel of a wire, or of a group: its title, what it shows, which scrolls, and the buttons, which stay.
struct SidePanelCard<Target: Hashable, Content: View, Buttons: View>: View {
    private typealias P = Metrics.AgentPanel
    private typealias W = Metrics.WirePanel
    /// Another title is another page, which starts from its own top or end.
    let title: String
    /// The newest is at the end of a conversation.
    let startsAtEnd: Bool
    let isCloseFocused: Bool
    let scroll: ScrollRequest<Target>
    @Binding var showsBottomFade: Bool
    /// In a short window, what is around the content takes less room.
    @Binding var isShort: Bool
    let tokens: Tokens
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            list
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: Bool.self) { $0.size.height < W.shortHeight } action: { isShort = $0 }
        .cardChrome(
            radius: P.radius, background: tokens.dialogBackground, border: tokens.dialogBorder, shadow: P.shadow, tokens: tokens
        )
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(Fonts.agentPanelTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onClose) {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.frameIcons)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(isCloseFocused, radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel("Fechar")
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) { content() }
                    .padding(.leading, P.contentLeading)
                    .padding(.trailing, P.contentTrailing)
                    .padding(.bottom, W.contentTop)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(startsAtEnd ? .bottom : .top, for: .initialOffset)
            .defaultScrollAnchor(startsAtEnd ? .bottom : .top, for: .sizeChanges)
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
                LinearGradient(
                    colors: [tokens.dialogBackground.swiftUI.opacity(0), tokens.dialogBackground.swiftUI],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: isShort ? W.shortFade : W.fade)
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
        .padding(.leading, P.contentLeading)
        .padding(.trailing, P.contentTrailing)
        .padding(.top, W.footerTop)
        .padding(.bottom, isShort ? W.shortFooterBottom : W.footerBottom)
    }
}

extension View {
    /// From the top of this text to the top of what comes next.
    func advance(_ distance: CGFloat, _ font: NSFont) -> some View {
        padding(.bottom, max(0, distance - Fonts.naturalLineHeight(of: font)))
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
