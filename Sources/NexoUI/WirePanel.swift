import AppKit
import NexoProtocol
import Observation
import SwiftUI

/// What the panel of a wire shows.
enum WirePage: Equatable {
    case form(WireForm)
    case status(WireStatus)
    /// The next question, while the other agent is busy.
    case queue(WireQuestion, answerer: String)
    case conversation([WireMessage])

    var title: String {
        switch self {
        case .form: "Conectar terminais"
        case .status(let status): status.title
        case .queue: "Pedido na fila"
        case .conversation: "Conversa"
        }
    }

    /// For VoiceOver, when it comes by itself.
    var spokenText: String {
        switch self {
        case .form, .conversation: title
        case .status(let status): ([title, status.heading] + status.lines).joined(separator: ". ")
        case .queue(_, let answerer): "\(title). \(answerer) está ocupado"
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

    /// At the bottom, from left to right.
    var buttons: [WireButton] {
        switch page {
        case .form(let form):
            [
                form.isOnCanvas
                    ? WireButton(title: "Desconectar", action: .disconnect) : WireButton(title: "Cancelar", action: .close),
                WireButton(title: "Conectar", action: .connect),
            ]
        case .status(let status): [WireButton(title: "Ver canvas", action: .showCanvas), status.primary]
        case .queue(let question, _):
            [
                WireButton(title: "Cancelar pedido", action: .cancel(question.id)),
                WireButton(title: "Ver conversa", action: .showConversation),
            ]
        case .conversation: [WireButton(title: "Desconectar", action: .disconnect)]
        }
    }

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
            func box(_ title: String, _ isOn: Bool, _ action: WireAction) -> Stop {
                Stop(action: action, spokenName: "\(title), \(isOn ? "marcado" : "desmarcado")")
            }
            guard form.problem == nil else { break }
            if form.isAgain { stops.append(box(Self.asking(route), form.mayAsk, .toggleAsking)) }
            if form.canGoBothWays { stops.append(box(Self.answeringBack(route), form.goesBothWays, .toggleAnsweringBack)) }
        case .conversation(let messages):
            for message in messages {
                stops += message.files.map { button(WireText.reference(to: $0), .open($0)) }
                if message.canCancel { stops.append(button("Cancelar pergunta", .cancel(message.id.question))) }
            }
        case .status, .queue: break
        }
        stops += buttons.filter { isAvailable($0) && $0.action != .close }.map { button($0.title, $0.action) }
        return stops + [button("Fechar", .close)]
    }

    static func asking(_ route: WireRoute) -> String { "\(route.source) pode perguntar" }
    static func answeringBack(_ route: WireRoute) -> String { "\(route.target) também pode perguntar" }

    var focusOrder: [WireAction] {
        // Two answers may talk about the same file.
        var seen: Set<WireAction> = []
        return stops.map(\.action).filter { seen.insert($0).inserted }
    }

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
        if case .form = page, let stop = stops.first(where: { $0.action == focus }),
           [.toggleAsking, .toggleAnsweringBack].contains(focus) { onAnnounce(stop.spokenName) }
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

private struct WirePanelView: View {
    private typealias P = Metrics.AgentPanel
    private typealias W = Metrics.WirePanel
    @Bindable var model: WirePanelModel
    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PanelDivider(color: tokens.frameBorder)
            content
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                LazyVStack(alignment: .leading, spacing: 0) {
                    route
                    PanelDivider(color: tokens.frameBorder)
                    page
                }
                .padding(.leading, P.contentLeading)
                .padding(.trailing, P.contentTrailing)
                .padding(.bottom, W.contentTop)
            }
            .scrollIndicators(.never)
            // The newest is at the end of a conversation.
            .defaultScrollAnchor(isConversation ? .bottom : .top, for: .initialOffset)
            .defaultScrollAnchor(isConversation ? .bottom : .top, for: .sizeChanges)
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
                .frame(height: W.fade)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        // Another page starts from its own top or end.
        .id(model.page.title)
    }

    private var isConversation: Bool { if case .conversation = model.page { true } else { false } }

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
            Text(verbatim: model.route.place)
                .text(Fonts.wirePlace, tokens.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.route.place)
                .advance(W.placeAdvance, Fonts.wirePlace)
        }
        .padding(.top, W.routeTop)
    }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case .form(let form): formContent(form)
        case .status(let status): statusContent(status)
        case .queue(let question, let answerer): queueContent(question, answerer: answerer)
        case .conversation(let messages): conversation(messages)
        }
    }

    // MARK: Form

    @ViewBuilder
    private func formContent(_ form: WireForm) -> some View {
        let route = model.route
        // With a box for it, the box says it.
        if let problem = form.problem {
            Text(problem).text(Fonts.wireText, tokens.warning).advance(W.introAdvance, Fonts.wireText).padding(.top, W.contentTop)
        } else if !form.isAgain {
            Text("\(route.source) pode perguntar, e o \(route.target) responde.")
                .text(Fonts.wireText, tokens.text)
                .advance(W.introAdvance, Fonts.wireText)
                .padding(.top, W.contentTop)
        }
        Text("As mensagens vão para a empresa do outro agente, inclusive uma senha colada na conversa.")
            .text(Fonts.wireNote, tokens.secondary, pitch: W.companyPitch)
            .advance(W.companyAdvance, Fonts.wireNote)
            .padding(.top, form.isAgain && form.problem == nil ? W.contentTop : 0)
        if form.isAgain, form.problem == nil {
            option(
                WirePanelModel.asking(route), note: "O \(route.target) responde.", isOn: form.mayAsk, isEnabled: !form.isSending,
                action: .toggleAsking
            )
        }
        if form.canGoBothWays, form.problem == nil {
            option(
                WirePanelModel.answeringBack(route), note: "Os dois perguntam e respondem.", isOn: form.goesBothWays,
                isEnabled: !form.isSending, action: .toggleAnsweringBack
            )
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

    // MARK: One thing that happened

    private func heading(_ text: String, _ sign: WireStatus.Sign) -> some View {
        let (icon, color): (Icon, ColorValue) = switch sign {
        case .warning: (.alert, tokens.warning)
        case .clock: (.clock, tokens.blue)
        case .done: (.check, tokens.success)
        }
        return HStack(spacing: W.statusIconGap) {
            SwiftUIIcon(icon: icon, size: W.statusIcon, color: color).frame(height: 0)
            Text(text).text(Fonts.wireHeading, tokens.text).accessibilityAddTraits(.isHeader)
        }
        .advance(W.headingAdvance, Fonts.wireHeading)
        .padding(.top, W.statusTop + Metrics.border)
    }

    @ViewBuilder
    private func statusContent(_ status: WireStatus) -> some View {
        heading(status.heading, status.sign)
        VStack(alignment: .leading, spacing: Fonts.lineSpacing(for: Fonts.wireText, pitch: W.linePitch)) {
            ForEach(status.lines, id: \.self) { line in
                Text(verbatim: line).text(Fonts.wireText, tokens.secondary, pitch: W.linePitch).lineLimit(W.maxStatusLines)
            }
        }
        .frame(minHeight: status.question == nil ? nil : W.linesHeight, alignment: .top)
        if let question = status.question {
            PanelDivider(color: tokens.frameBorder)
            Text(verbatim: WireText.number(of: question))
                .text(Fonts.wireNumber, tokens.secondary)
                .advance(W.numberAdvance, Fonts.wireNumber)
                .padding(.top, W.numberTop)
            short(question)
        }
    }

    /// All of it is in the conversation.
    private func short(_ question: WireQuestion) -> some View {
        Text(verbatim: WireText.clean(question.text))
            .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
            .lineLimit(W.maxQuestionLines)
    }

    @ViewBuilder
    private func queueContent(_ question: WireQuestion, answerer: String) -> some View {
        heading("\(answerer) está ocupado", .clock)
        PanelDivider(color: tokens.frameBorder)
        Text("Próximo na fila")
            .text(Fonts.wireNote, tokens.blue)
            .advance(W.queueAdvance, Fonts.wireNote)
            .padding(.top, W.queueTop)
        short(question)
            .frame(minHeight: W.waitedAdvance, alignment: .top)
        TimelineView(.periodic(from: question.askedAt, by: 1)) { context in
            Text(WireText.waited(since: question.askedAt, now: context.date)).text(Fonts.wireNote, tokens.secondary)
        }
    }

    // MARK: Conversation

    @ViewBuilder
    private func conversation(_ messages: [WireMessage]) -> some View {
        if messages.isEmpty {
            Text("Nenhuma pergunta ainda. Peça a um dos agentes, no terminal dele, para falar com o outro.")
                .text(Fonts.wireText, tokens.secondary, pitch: W.textPitch)
                .padding(.top, W.contentTop)
        }
        ForEach(messages) { message in
            if message.id != messages.first?.id { PanelDivider(color: tokens.frameBorder) }
            row(message)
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
            let hasNote = message.note != nil, hasFiles = !message.files.isEmpty
            Text(verbatim: message.text)
                .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
                .textSelection(.enabled)
                .advance(hasFiles ? W.textToFile : hasNote ? W.textToNote : W.textToDivider, Fonts.wireText)
            ForEach(message.files, id: \.self) { file in
                Button { act(.open(file)) } label: {
                    Text(verbatim: WireText.reference(to: file))
                        .text(Fonts.wireFile, tokens.blue).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.clickable)
                .focusOutline(model.isFocused(.open(file)), radius: P.focusRadius, gap: Metrics.border, tokens: tokens)
                .help(WireText.name(of: file))
                .advance(file == message.files.last && !hasNote ? W.noteToDivider : W.fileAdvance, Fonts.wireFile)
                .id(WireAction.open(file))
            }
            if let note = message.note {
                HStack(alignment: .top, spacing: W.noteGap) {
                    Text(note).text(Fonts.wireNote, message.tone == .failure ? tokens.error : tokens.secondary)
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
        .padding(.top, W.contentTop)
    }

    // MARK: Buttons

    private var footer: some View {
        HStack(spacing: W.buttonGap) {
            let buttons = model.buttons
            if case .form = model.page { Spacer(minLength: 0) }
            if buttons.count == 1 { Spacer(minLength: 0) }
            ForEach(buttons, id: \.action) { button in
                SwiftUIButton(title: button.title, style: style(of: button), tokens: tokens, width: width(of: button)) {
                    act(button.action)
                }
                .focusOutline(
                    model.isFocused(button.action) && button.action != .close, radius: Metrics.Dialog.buttonRadius,
                    gap: button == model.primary ? Metrics.border : 0, tokens: tokens
                )
                // The other pages have one button at each side.
                if !isForm, buttons.count > 1, button == buttons.first { Spacer(minLength: 0) }
            }
        }
        .padding(.leading, P.contentLeading)
        .padding(.trailing, P.contentTrailing)
        .padding(.top, W.footerTop)
        .padding(.bottom, W.footerBottom)
    }

    private var isForm: Bool { if case .form = model.page { true } else { false } }

    private func style(of button: WireButton) -> SwiftUIButton.Style {
        guard model.isAvailable(button) else { return .unavailable }
        return button == model.primary ? .primary : .normal
    }

    private func width(of button: WireButton) -> CGFloat {
        switch model.page {
        case .form: button.action == .connect ? W.connectWidth : button.action == .close ? W.cancelWidth : W.disconnectWidth
        case .status: button == model.primary ? W.statusWidth : W.canvasWidth
        case .queue: button == model.primary ? W.conversationWidth : W.cancelQuestionWidth
        case .conversation: W.disconnectWidth
        }
    }

    private func act(_ action: WireAction) {
        model.hideFocusRing()
        model.onAction(action)
    }
}

private extension WirePanelModel {
    /// To disconnect is never the one that stands out.
    var primary: WireButton? { buttons.count > 1 ? buttons.last : nil }
}
