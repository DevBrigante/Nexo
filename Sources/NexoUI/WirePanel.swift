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
    var theme: Theme
    var route: WireRoute
    var page: WirePage { didSet { if page != oldValue { syncFocus() } } }
    var showsFocusRing = false
    /// Of the window it is in: the width, the letters and the buttons follow it together.
    var look = Metrics.WirePanel.regular
    /// In a short panel, the wording and what stays pinned above the scroll take less height.
    var isShort = false
    /// The content goes on below what shows.
    var showsBottomFade = false
    private(set) var focus = WireAction.close
    private(set) var scroll = ScrollRequest<WireAction>()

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
        scroll.ask(for: focus)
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

    override func size(in area: CGRect) -> CGSize {
        CGSize(width: Metrics.WirePanel.of(windowHeight: area.height).width, height: Metrics.AgentPanel.maxHeight)
    }

    override func place(in area: CGRect, endingBefore end: CGFloat) {
        let look = Metrics.WirePanel.of(windowHeight: area.height)
        if model.look != look { model.look = look }
        super.place(in: area, endingBefore: end)
        let isShort = frame.height < Metrics.WirePanel.shortHeight
        if model.isShort != isShort { model.isShort = isShort }
    }
}

private struct WirePanelView: View {
    private typealias W = Metrics.WirePanel
    @Bindable var model: WirePanelModel
    private var isShort: Bool { model.isShort }
    private var look: W { model.look }
    private var tokens: Tokens { Tokens.of(model.theme) }
    private var divider: some View { PanelDivider(color: tokens.dialogBorder) }

    var body: some View {
        SidePanelCard(
            title: model.page.title, startsAtEnd: isConversation, isCloseFocused: model.isFocused(.close), scroll: model.scroll,
            showsBottomFade: $model.showsBottomFade, look: look, tokens: tokens, onClose: { act(.close) },
            onShortChange: { model.isShort = $0 }
        ) {
            if isPaused { fixedTop }
        } content: {
            if !isPaused || isShort {
                route
                divider
            }
            page
        } buttons: {
            ForEach(model.buttons, id: \.action) { button in
                SwiftUIButton(
                    title: button.title, style: style(of: button), tokens: tokens, width: width(of: button), modal: look.modal
                ) {
                    act(button.action)
                }
                .focusOutline(
                    model.isFocused(button.action) && button.action != .close, radius: look.modal.buttonHeight / 2,
                    gap: Metrics.Button.ringGap, tokens: tokens
                )
            }
        }
    }

    private var isConversation: Bool { if case .conversation = model.page { true } else { false } }

    private var isPaused: Bool {
        if case .conversation(let conversation) = model.page { conversation.access == .paused } else { false }
    }

    /// Why nothing goes by is always in view, and the messages go by below its line. With room, so are the names.
    private var fixedTop: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isShort {
                route
                divider
            }
            Text(WireText.paused)
                .text(look.agentFont, tokens.warning)
                .advance(look.titleAdvance, look.agentFont)
                .padding(.top, isShort ? look.pausedTop : look.contentTop)
            Text(WireText.howToGoOn)
                .text(look.noteFont, tokens.secondary)
                .advance(look.optionNoteAdvance, look.noteFont)
            divider
        }
    }

    private var route: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: W.arrowGap) {
                Text(model.route.source).lineLimit(1)
                SwiftUIIcon(icon: model.route.goesBothWays ? .bothWays : .arrow, size: W.arrow, color: tokens.blue)
                    .frame(height: 0)
                Text(model.route.target).lineLimit(1)
            }
            .text(look.agentFont, tokens.text)
            .advance(look.nameAdvance, look.agentFont)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.route.spokenName)
            Text(verbatim: model.route.fittedPlace(within: look.room, look.placeFont))
                .text(look.placeFont, tokens.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.route.place)
                .accessibilityLabel(model.route.place)
                .advance(look.placeAdvance, look.placeFont)
        }
        .padding(.top, look.routeTop)
    }

    /// From the divider below the route.
    private var pageTop: CGFloat { look.pageTop }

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
                Text(obstacle.title).text(look.agentFont, tokens.text).advance(look.titleAdvance, look.agentFont)
                if let note = obstacle.note { Text(note).text(look.textFont, tokens.secondary, pitch: look.textPitch) }
            }
            .padding(.top, pageTop)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if let reason = form.reason {
                    Text(reason).text(look.agentFont, tokens.text).advance(look.reasonAdvance, look.agentFont)
                }
                Text(model.wording.sourceAsks)
                    .text(look.textFont, tokens.text, pitch: look.textPitch)
                    .advance(look.introAdvance, look.textFont)
                Text(WireText.company)
                    .text(look.noteFont, tokens.secondary, pitch: look.companyPitch)
                    .advance(look.companyAdvance, look.noteFont)
                if form.canGoBothWays {
                    option(
                        model.wording.targetAsks, note: "Os dois perguntam e respondem.", isOn: form.goesBothWays,
                        isEnabled: !form.isSending, action: .toggleAnsweringBack
                    )
                }
                if let error = form.error { Text(error).text(look.textFont, tokens.error, pitch: look.textPitch) }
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
                    Text(title).text(look.textFont, tokens.text).advance(look.optionAdvance, look.textFont)
                    Text(note).text(look.noteFont, tokens.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .disabled(!isEnabled)
        .accessibilityRepresentation {
            Toggle("\(title). \(note)", isOn: Binding(get: { isOn }, set: { _ in act(action) })).disabled(!isEnabled)
        }
        .advance(look.optionNoteAdvance, look.noteFont)
        .id(action)
    }

    // MARK: Conversation

    @ViewBuilder
    private func conversationContent(_ conversation: WireConversation) -> some View {
        if conversation.messages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Nenhuma pergunta ainda.").text(look.agentFont, tokens.text).advance(look.emptyAdvance, look.agentFont)
                Text(model.route.firstQuestion).text(look.textFont, tokens.secondary, pitch: look.textPitch)
            }
            .padding(.top, conversation.access == .paused ? look.contentTop : pageTop)
        }
        ForEach(conversation.messages) { message in
            let isFirst = message.id == conversation.messages.first?.id
            if !isFirst { divider }
            row(message).padding(.top, isFirst && conversation.access != .paused ? pageTop : look.contentTop)
        }
    }

    private func row(_ message: WireMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(message.sender).text(look.agentFont, tokens.text)
                Spacer()
                Text(message.time).text(look.timeFont, tokens.secondary)
            }
            .advance(look.senderAdvance, look.agentFont)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.spokenName)
            .accessibilityAddTraits(.isHeader)
            Text(verbatim: message.text)
                .text(look.textFont, tokens.text, pitch: look.textPitch)
                .textSelection(.enabled)
                .advance(message.note == nil ? look.textToDivider : look.textToNote, look.textFont)
            if let note = message.note {
                HStack(alignment: .top, spacing: W.noteGap) {
                    Text(note).text(look.noteFont, message.tone.color(tokens), pitch: look.companyPitch)
                    Spacer(minLength: 0)
                    if message.canCancel {
                        let action = WireAction.cancel(message.id.question)
                        Button { act(action) } label: { Text("Cancelar").text(look.linkFont, tokens.blue) }
                            .buttonStyle(.clickable)
                            .focusOutline(model.isFocused(action), radius: W.linkRadius, gap: Metrics.border, tokens: tokens)
                            .accessibilityLabel("Cancelar pergunta")
                            .id(action)
                    }
                }
                .advance(look.noteToDivider, look.noteFont)
            }
        }
    }

    // MARK: Buttons

    private func style(of button: WireButton) -> SwiftUIButton.Style {
        guard model.isAvailable(button) else { return .unavailable }
        return button == model.primary ? .primary : .normal
    }

    private func width(of button: WireButton) -> CGFloat {
        if button == model.primary { return look.primaryWidth }
        if button.action == .close { return look.cancelWidth }
        return model.buttons.count > 1 ? look.besideWidth : look.disconnectWidth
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
