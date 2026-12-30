import AppKit
import NexoProtocol
import Observation
import SwiftUI

/// What the panel of a wire shows.
enum WirePage: Equatable {
    case form(WireForm)
    case conversation(WireConversation)

    var title: String {
        switch self {
        case .form: "Conectar terminais"
        case .conversation: "Conversa"
        }
    }

    /// For VoiceOver, when it comes.
    var spokenText: String {
        switch self {
        case .form(let form):
            [title, form.reason, form.obstacle?.title, form.obstacle?.note].compactMap(\.self).joined(separator: ". ")
        case .conversation(let conversation): conversation.access == .paused ? "\(title). \(WireText.paused)" : title
        }
    }
}

@Observable
@MainActor
final class WirePanelModel: SidePanelModel {
    struct ScrollRequest: Equatable {
        fileprivate(set) var count = 0
        fileprivate(set) var target: WireAction?
    }

    var theme: Theme
    var route: WireRoute
    var page: WirePage { didSet { if page != oldValue { syncFocus() } } }
    var showsFocusRing = false
    /// In a short window, what is around the content takes less room.
    var isShort = false
    /// The content goes on below what shows.
    var showsBottomFade = false
    private(set) var focus = WireAction.close
    private(set) var scroll = ScrollRequest()

    @ObservationIgnored var onAnnounce: (String) -> Void = { _ in }
    @ObservationIgnored let onAction: (WireAction) -> Void

    init(theme: Theme, route: WireRoute, page: WirePage, onAction: @escaping (WireAction) -> Void) {
        self.theme = theme
        self.route = route
        self.page = page
        self.onAction = onAction
        focus = focusOrder.first ?? .close
    }

    /// At the bottom, from left to right. With two, the last one is what the person most likely came for.
    var buttons: [WireButton] {
        let remove = WireButton(title: "Remover cabo", action: .disconnect)
        return switch page {
        case .form(let form):
            [
                form.isOnCanvas ? remove : WireButton(title: "Cancelar", action: .close),
                WireButton(title: "Conectar", action: .connect),
            ]
        case .conversation(let conversation):
            switch conversation.access {
            case .open: [WireButton(title: "Desconectar", action: .disconnect)]
            case .paused:
                [WireButton(title: "Desconectar", action: .disconnect), WireButton(title: "Continuar", action: .goOn)]
            case .over(true): [remove, WireButton(title: "Conectar de novo", action: .connectAgain)]
            case .over(false): [remove]
            }
        }
    }

    /// What the form says of them. The whole of it has to fit in a short panel, and there the arrow already says which one asks.
    var wording: WireRoute { isShort ? route.withoutPlaces : route }

    func isAvailable(_ button: WireButton) -> Bool {
        guard case .form(let form) = page else { return true }
        return button.action == .connect ? form.canConnect : button.action == .close || !form.isSending
    }

    private struct Stop {
        let action: WireAction
        let spokenName: String
    }

    private var stops: [Stop] {
        var stops: [Stop] = []
        func button(_ title: String, _ action: WireAction) -> Stop {
            Stop(action: action, spokenName: SwiftUIButton.spokenName(title))
        }
        switch page {
        case .form(let form):
            if form.obstacle == nil, form.canGoBothWays {
                stops.append(Stop(
                    action: .toggleAnsweringBack,
                    spokenName: "\(wording.targetAsks), \(form.goesBothWays ? "marcado" : "desmarcado")"
                ))
            }
        case .conversation(let conversation):
            stops += conversation.messages.filter(\.canCancel).map { button("Cancelar pergunta", .cancel($0.id.question)) }
        }
        stops += buttons.filter { isAvailable($0) && $0.action != .close }.map { button($0.title, $0.action) }
        return stops + [button("Fechar", .close)]
    }

    var focusOrder: [WireAction] { stops.map(\.action) }

    func hideFocusRing() { showsFocusRing = false }

    func moveFocus(step: Int) {
        let order = focusOrder
        if showsFocusRing, let current = order.firstIndex(of: focus) {
            focus = order[(current + step + order.count) % order.count]
        } else {
            focus = step >= 0 ? order[0] : order[order.count - 1]
        }
        showsFocusRing = true
        scroll.count += 1
        scroll.target = focus
        if let stop = stops.first(where: { $0.action == focus }) { onAnnounce(stop.spokenName) }
    }

    /// Only what the ring shows: a Return that was for something else does not let anything through.
    func activateFocused() {
        guard showsFocusRing, focusOrder.contains(focus) else { return }
        onAction(focus)
        if focus == .toggleAnsweringBack, let stop = stops.first(where: { $0.action == focus }) { onAnnounce(stop.spokenName) }
    }

    func isFocused(_ action: WireAction) -> Bool { showsFocusRing && focus == action }

    private func syncFocus() {
        let order = focusOrder
        guard !order.contains(focus) else { return }
        showsFocusRing = false
        focus = order.first ?? .close
    }
}

final class WirePanelHostView: SidePanelHostView {
    let model: WirePanelModel

    init(model: WirePanelModel) {
        self.model = model
        super.init(keys: model, hosting: NSHostingView(rootView: WirePanelView(model: model)))
    }
}

private extension View {
    /// From the top of this text to the top of what comes next. SwiftUI makes a text as tall as whole points, and with a fraction left in
    /// each one, what is below several of them would be a point too low.
    func advance(_ distance: CGFloat, _ font: NSFont) -> some View {
        padding(.bottom, max(0, distance - Fonts.naturalLineHeight(of: font).rounded(.up)))
    }

    func text(_ font: NSFont, _ color: ColorValue, pitch: CGFloat? = nil) -> some View {
        self.font(font.swiftUI).foregroundStyle(color.swiftUI)
            .lineSpacing(pitch.map { Fonts.lineSpacing(for: font, pitch: $0) } ?? 0)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct WirePanelView: View {
    private typealias P = Metrics.AgentPanel
    private typealias W = Metrics.WirePanel
    @Bindable var model: WirePanelModel
    @State private var follower = EndFollower()
    /// With a gesture of the person.
    @State private var isScrolling = false
    private var isShort: Bool { model.isShort }
    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            if isPaused { fixedTop }
            content
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: Bool.self) { $0.size.height < W.shortHeight } action: { model.isShort = $0 }
        .cardChrome(
            radius: P.radius, background: tokens.dialogBackground, border: tokens.dialogBorder, shadow: P.shadow, tokens: tokens
        )
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(model.page.title)
                .font(Fonts.agentPanelTitle.swiftUI)
                .foregroundStyle(tokens.text.swiftUI)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { act(.close) } label: {
                SwiftUIIcon(icon: .close, size: P.closeSize, color: tokens.frameIcons)
                    .frame(width: P.closeHit, height: P.closeHit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.clickable)
            .focusOutline(model.isFocused(.close), radius: Metrics.TerminalFrame.highlightRadius, tokens: tokens)
            .accessibilityLabel("Fechar")
        }
        .padding(.leading, P.headerLeading)
        .padding(.trailing, P.closeTrailing)
        .padding(.top, P.headerDrop * 2)
        .frame(height: P.header)
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // The service keeps 50 questions at most. A lazy stack only guesses where the end is.
                VStack(alignment: .leading, spacing: 0) {
                    if !isPaused || isShort {
                        route
                        PanelDivider(color: tokens.frameBorder)
                    }
                    page
                    Spacer(minLength: 0).frame(height: W.contentTop).id(End())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, P.contentLeading)
                .padding(.trailing, P.contentTrailing)
            }
            .scrollIndicators(.never)
            // The newest is at the end of a conversation.
            .defaultScrollAnchor(isConversation ? .bottom : .top, for: .initialOffset)
            .onAppear {
                follower = EndFollower()
                if isConversation { proxy.scrollTo(End(), anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling && phase != .animating }
            // The end moves as the conversation grows, and as the panel changes its size.
            .onScrollGeometryChange(for: EndFollower.Place.self) { geometry in
                .init(offset: geometry.contentOffset.y, height: geometry.visibleRect.height, content: geometry.contentSize.height)
            } action: { old, new in
                if follower.moved(from: old, to: new, isScrolling: isScrolling), isConversation { proxy.scrollTo(End(), anchor: .bottom) }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.visibleRect.height < geometry.contentSize.height - Metrics.border
            } action: { _, hasMore in
                model.showsBottomFade = hasMore
            }
            .onChange(of: model.scroll) { _, request in
                if let target = request.target { proxy.scrollTo(target, anchor: .center) }
            }
        }
        .overlay(alignment: .bottom) {
            if model.showsBottomFade {
                LinearGradient(
                    colors: [tokens.dialogBackground.swiftUI.opacity(0), tokens.dialogBackground.swiftUI],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: isShort ? W.shortFade : W.fade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        // Another page starts from its own top or end.
        .id(model.page.title)
    }

    /// Where the content ends, with the room below it.
    private struct End: Hashable {}

    private var isConversation: Bool { if case .conversation = model.page { true } else { false } }

    private var isPaused: Bool {
        if case .conversation(let conversation) = model.page { conversation.access == .paused } else { false }
    }

    /// Why nothing goes by is always in view, and the messages go by below its line. With room, so are the names.
    private var fixedTop: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isShort {
                route
                PanelDivider(color: tokens.frameBorder)
            }
            Text(WireText.paused)
                .text(Fonts.wireAgent, tokens.warning)
                .advance(W.titleAdvance, Fonts.wireAgent)
                .padding(.top, isShort ? W.routeTop : W.contentTop)
            Text(WireText.howToGoOn)
                .text(Fonts.wireNote, tokens.secondary)
                .advance(W.optionNoteAdvance, Fonts.wireNote)
            PanelDivider(color: tokens.frameBorder)
        }
        .padding(.leading, P.contentLeading)
        .padding(.trailing, P.contentTrailing)
    }

    private var route: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: W.arrowGap) {
                Text(model.route.source).lineLimit(1)
                SwiftUIIcon(icon: model.route.goesBothWays ? .bothWays : .arrow, size: W.arrow, color: tokens.blue)
                    .frame(height: 0)
                Text(model.route.target).lineLimit(1)
            }
            .text(Fonts.wireAgent, tokens.text)
            .advance(W.nameAdvance, Fonts.wireAgent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.route.spokenName)
            Text(verbatim: model.route.fittedPlace(within: P.width - P.contentLeading - P.contentTrailing, Fonts.wirePlace))
                .text(Fonts.wirePlace, tokens.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.route.place)
                .accessibilityLabel(model.route.place)
                .advance(W.placeAdvance - (isShort ? W.shortCut : 0), Fonts.wirePlace)
        }
        .padding(.top, W.routeTop - (isShort ? W.shortTopCut : 0))
    }

    /// From the divider below the route.
    private var pageTop: CGFloat { W.contentTop - (isShort ? W.shortCut : 0) }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case .form(let form): formContent(form)
        case .conversation(let conversation): conversationContent(conversation)
        }
    }

    // MARK: Form

    @ViewBuilder
    private func formContent(_ form: WireForm) -> some View {
        if let obstacle = form.obstacle {
            VStack(alignment: .leading, spacing: 0) {
                Text(obstacle.title).text(Fonts.wireAgent, tokens.text).advance(W.titleAdvance, Fonts.wireAgent)
                if let note = obstacle.note { Text(note).text(Fonts.wireText, tokens.secondary, pitch: W.textPitch) }
            }
            .padding(.top, pageTop)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if let reason = form.reason {
                    Text(reason).text(Fonts.wireAgent, tokens.text).advance(W.reasonAdvance, Fonts.wireAgent)
                }
                Text(model.wording.sourceAsks)
                    .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
                    .advance(W.introAdvance, Fonts.wireText)
                Text(WireText.company)
                    .text(Fonts.wireNote, tokens.secondary, pitch: W.companyPitch)
                    .advance(W.companyAdvance, Fonts.wireNote)
                if form.canGoBothWays {
                    option(
                        model.wording.targetAsks, note: "Os dois perguntam e respondem.", isOn: form.goesBothWays,
                        isEnabled: !form.isSending, action: .toggleAnsweringBack
                    )
                }
                if let error = form.error { Text(error).text(Fonts.wireText, tokens.error, pitch: W.textPitch) }
            }
            .padding(.top, pageTop)
        }
    }

    private func option(_ title: String, note: String, isOn: Bool, isEnabled: Bool, action: WireAction) -> some View {
        Button { act(action) } label: {
            HStack(alignment: .top, spacing: W.boxGap) {
                SwiftUICheckBox(isOn: isOn, isEnabled: isEnabled, isAlone: true, tokens: tokens)
                    .focusOutline(model.isFocused(action), radius: Metrics.CheckBox.radius, gap: Metrics.border, tokens: tokens)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).text(Fonts.wireText, tokens.text).advance(W.optionAdvance, Fonts.wireText)
                    Text(note).text(Fonts.wireNote, tokens.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .disabled(!isEnabled)
        .accessibilityRepresentation {
            Toggle("\(title). \(note)", isOn: Binding(get: { isOn }, set: { _ in act(action) })).disabled(!isEnabled)
        }
        .advance(W.optionNoteAdvance, Fonts.wireNote)
        .id(action)
    }

    // MARK: Conversation

    @ViewBuilder
    private func conversationContent(_ conversation: WireConversation) -> some View {
        if conversation.messages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Nenhuma pergunta ainda.").text(Fonts.wireAgent, tokens.text).advance(W.emptyAdvance, Fonts.wireAgent)
                Text(model.route.firstQuestion).text(Fonts.wireText, tokens.secondary, pitch: W.textPitch)
            }
            .padding(.top, conversation.access == .paused ? W.contentTop : pageTop)
        }
        ForEach(conversation.messages) { message in
            let isFirst = message.id == conversation.messages.first?.id
            if !isFirst { PanelDivider(color: tokens.frameBorder) }
            row(message).padding(.top, isFirst && conversation.access != .paused ? pageTop : W.contentTop)
        }
    }

    private func row(_ message: WireMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(message.sender).text(Fonts.wireAgent, tokens.text)
                Spacer()
                Text(message.time).text(Fonts.wireTime, tokens.secondary)
            }
            .advance(W.senderAdvance, Fonts.wireAgent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.spokenName)
            .accessibilityAddTraits(.isHeader)
            Text(verbatim: message.text)
                .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
                .textSelection(.enabled)
                .advance(message.note == nil ? W.textToDivider : W.textToNote, Fonts.wireText)
            if let note = message.note {
                HStack(alignment: .top, spacing: W.noteGap) {
                    Text(note).text(Fonts.wireNote, color(of: message.tone), pitch: W.companyPitch)
                    Spacer(minLength: 0)
                    if message.canCancel {
                        let action = WireAction.cancel(message.id.question)
                        Button { act(action) } label: { Text("Cancelar").text(Fonts.wireCancel, tokens.blue) }
                            .buttonStyle(.clickable)
                            .focusOutline(model.isFocused(action), radius: P.focusRadius, gap: Metrics.border, tokens: tokens)
                            .accessibilityLabel("Cancelar pergunta")
                            .id(action)
                    }
                }
                .advance(W.noteToDivider, Fonts.wireNote)
            }
        }
    }

    private func color(of tone: WireMessage.Tone) -> ColorValue {
        switch tone {
        case .neutral: tokens.secondary
        case .warning: tokens.warning
        case .failure: tokens.error
        }
    }

    // MARK: Buttons

    private var footer: some View {
        HStack(spacing: W.buttonGap) {
            Spacer(minLength: 0)
            ForEach(model.buttons, id: \.action) { button in
                SwiftUIButton(title: button.title, style: style(of: button), tokens: tokens, width: width(of: button)) {
                    act(button.action)
                }
                .focusOutline(
                    model.isFocused(button.action) && button.action != .close, radius: Metrics.Dialog.buttonRadius,
                    gap: button == model.primary ? Metrics.border : 0, tokens: tokens
                )
            }
        }
        .padding(.leading, P.contentLeading)
        .padding(.trailing, P.contentTrailing)
        .padding(.top, W.footerTop)
        .padding(.bottom, isShort ? W.shortFooterBottom : W.footerBottom)
    }

    private func style(of button: WireButton) -> SwiftUIButton.Style {
        guard model.isAvailable(button) else { return .unavailable }
        return button == model.primary ? .primary : .normal
    }

    private func width(of button: WireButton) -> CGFloat {
        if button == model.primary { return W.primaryWidth }
        if button.action == .close { return W.cancelWidth }
        return model.buttons.count > 1 ? W.besideWidth : W.disconnectWidth
    }

    private func act(_ action: WireAction) {
        model.hideFocusRing()
        model.onAction(action)
    }
}

extension WireRoute {
    /// `place` in this width. Each branch is cut in its own middle, with the same room for both, and the arrow between them stays.
    @MainActor
    func fittedPlace(within width: CGFloat, _ font: NSFont) -> String {
        func measure(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
        guard let sourcePlace, let targetPlace, sourcePlace != targetPlace, measure(place) > width else { return place }
        let project = fitMiddle(self.project, width: Metrics.WirePanel.projectWidth, font: font)
        let room = width - (measure("\(project) / a → a") - measure("aa"))
        // What a short one does not need is for the other.
        let first = min(measure(sourcePlace), max((room / 2).rounded(.down), room - measure(targetPlace)))
        return "\(project) / \(fitMiddle(sourcePlace, width: first, font: font)) → \(fitMiddle(targetPlace, width: room - first, font: font))"
    }
}

private extension WirePanelModel {
    /// To disconnect is never the one that stands out.
    var primary: WireButton? { buttons.count > 1 ? buttons.last : nil }
}
