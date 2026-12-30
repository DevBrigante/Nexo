import AppKit
import SwiftUI

final class GroupPanelHostView: SidePanelHostView {
    let model: GroupPanelModel
    /// Of the name, while there is one to give.
    private(set) weak var nameField: FormField?
    var clipboard: any Clipboard = SystemClipboard()

    init(model: GroupPanelModel) {
        self.model = model
        let content = NSHostingView(rootView: GroupPanelView(model: model) { _ in })
        super.init(keys: model, hosting: content)
        content.rootView = GroupPanelView(model: model) { [weak self] in self?.nameField = $0 }
        model.onEditName = { [weak self] in self?.editName($0) }
    }

    override var isEditingText: Bool { nameField?.field.hasKeyboard == true }

    private func editName(_ isEditing: Bool) {
        if isEditing {
            layoutSubtreeIfNeeded()
            if let nameField { window?.makeFirstResponder(nameField.field) }
        } else if isEditingText {
            window?.makeFirstResponder(self)
        }
    }

    override var acceptsFirstResponder: Bool { true }

    /// The menu does not have the shortcuts of a text, and its ⌘Z is of the layout. A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        nameField?.edit(event, clipboard: clipboard) == true || super.performKeyEquivalent(with: event)
    }
}

private struct GroupPanelView: View {
    private typealias W = Metrics.WirePanel
    private typealias G = Metrics.GroupPanel
    @Bindable var model: GroupPanelModel
    let onFieldReady: (FormField) -> Void
    @State private var isShort = false
    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        SidePanelCard(
            title: model.page.title, startsAtEnd: isConversation, isCloseFocused: model.isFocused(.close), scroll: model.scroll,
            showsBottomFade: $model.showsBottomFade, isShort: $isShort, tokens: tokens, onClose: { act(.close) }
        ) {
            if isPaused { fixedTop }
        } content: {
            page
        } buttons: {
            ForEach(model.buttons, id: \.action) { button in
                SwiftUIButton(title: button.title, style: style(of: button), tokens: tokens, width: button.width) {
                    act(button.action)
                }
                .focusOutline(
                    model.isFocused(button.action) && button.action != .close, radius: Metrics.Dialog.buttonRadius,
                    gap: button.isPrimary ? Metrics.border : 0, tokens: tokens
                )
            }
        }
    }

    private func style(of button: GroupButton) -> SwiftUIButton.Style {
        guard model.isAvailable(button.action) else { return .unavailable }
        return button.isPrimary ? .primary : .normal
    }

    private func act(_ action: GroupAction) {
        guard model.isAvailable(action) else { return }
        model.hideFocusRing()
        model.onAction(action)
    }

    private var isConversation: Bool { if case .conversation = model.page { true } else { false } }
    private var isPaused: Bool { if case .conversation(let conversation) = model.page { conversation.isPaused } else { false } }

    /// Why nothing goes by is always in view, as in the conversation of a wire.
    @ViewBuilder
    private var fixedTop: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(GroupText.paused).text(Fonts.wireAgent, tokens.warning).advance(W.titleAdvance, Fonts.wireAgent)
            Text(WireText.howToGoOn).text(Fonts.wireNote, tokens.secondary).advance(W.optionNoteAdvance, Fonts.wireNote)
        }
        .padding(.top, G.contentTop)
        divider
    }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case .new(let draft): draftContent(draft)
        case .join(let join): joinContent(join)
        case .members(let members): membersContent(members)
        case .conversation(let conversation): conversationContent(conversation)
        }
    }

    // MARK: Texts

    private var divider: some View { PanelDivider(color: tokens.frameBorder) }

    private func strong(_ text: String, _ advance: CGFloat = G.statusAdvance) -> some View {
        Text(text).text(Fonts.wireAgent, tokens.text, pitch: G.linePitch).advance(advance, Fonts.wireAgent)
    }

    private func explanation(_ text: String, below gap: CGFloat) -> some View {
        Text(text).text(Fonts.wireNote, tokens.secondary, pitch: W.companyPitch).advance(W.companyPitch + gap, Fonts.wireNote)
    }

    /// Above the rows, where it shows even with many of them.
    @ViewBuilder
    private func failure(_ error: String?) -> some View {
        if let error {
            Text(error).text(Fonts.wireText, tokens.error, pitch: W.textPitch).advance(W.textPitch + G.companyGap, Fonts.wireText)
        }
    }

    // MARK: New group

    private func draftContent(_ draft: GroupDraft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Nome").text(Fonts.fieldLabel, tokens.secondary).advance(G.labelAdvance, Fonts.fieldLabel).accessibilityHidden(true)
            NameField(model: model, theme: model.theme, name: draft.name, isEnabled: !draft.isSending, onReady: onFieldReady)
                .frame(height: G.fieldHeight)
                .padding(.horizontal, -G.fieldOutset)
                .padding(.bottom, G.fieldBottom)
                .id(GroupAction.name)
            if let obstacle = draft.obstacle {
                strong(obstacle, G.linePitch + G.newCompanyGap)
            } else {
                Text(draft.introduction)
                    .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
                    .advance(W.textPitch + G.introductionGap, Fonts.wireText)
                explanation(GroupText.company, below: G.newCompanyGap)
            }
            failure(draft.error)
            rows(inside: draft.inside, outside: draft.outside, canRemove: false)
        }
        .padding(.top, G.contentTop - G.labelRise)
    }

    // MARK: A wire to the node

    private func joinContent(_ join: GroupJoin) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            line(of: join.row, canRemove: false).advance(G.joinRowAdvance, Fonts.wireAgent)
            explanation(GroupText.company, below: G.companyGap)
            divider
            VStack(alignment: .leading, spacing: 0) {
                failure(join.error)
                if let obstacle = join.obstacle { strong(obstacle, G.linePitch + G.companyGap) }
                if join.way == .onlyAsks {
                    strong("Ele pergunta ao grupo. Ninguém pergunta a ele.")
                    Text(GroupText.onlyReceivesWhileWorking(join.row.name)).text(Fonts.wireText, tokens.secondary, pitch: W.textPitch)
                } else {
                    if join.obstacle == nil { way("Entrar no grupo", "Ele fala com todos, e todos falam com ele.") }
                    way("Só ligar", "Ele pergunta ao grupo, e ninguém pergunta a ele.")
                }
            }
            .padding(.top, W.contentTop)
        }
        .padding(.top, G.contentTop)
    }

    private func way(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            strong(title, G.wayAdvance)
            Text(note)
                .text(Fonts.wireText, tokens.secondary, pitch: W.textPitch)
                .advance(isShort ? G.shortWayNoteAdvance : G.wayNoteAdvance, Fonts.wireText)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Terminals

    private func membersContent(_ members: GroupMembers) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if members.isInactive, let status = members.status { strong(status) }
            if members.access == .inactive(canConfirm: false) { explanation(GroupText.howToConfirm, below: G.companyGap) }
            if members.showsCompany { explanation(GroupText.company, below: G.companyGap) }
            failure(members.error)
            if members.access == .paused, let status = members.status {
                Text(status).text(Fonts.wireNote, tokens.warning).advance(G.countAdvance, Fonts.wireNote)
            } else {
                Text(members.count).text(Fonts.wireNote, tokens.secondary).advance(G.countAdvance, Fonts.wireNote)
            }
            rows(inside: members.inside, outside: members.outside, canRemove: true)
            if !members.isInactive {
                divider
                Text(GroupText.howToAdd).text(Fonts.wireNote, tokens.secondary).padding(.top, W.contentTop)
            }
        }
        .padding(.top, G.contentTop)
    }

    @ViewBuilder
    private func rows(inside: [GroupRow], outside: [GroupRow], canRemove: Bool) -> some View {
        ForEach(inside) { row in
            // Only after the last one.
            let end: CGFloat? = row.id != inside.last?.id ? nil : outside.isEmpty ? 0 : -G.listCut
            VStack(alignment: .leading, spacing: 0) {
                let rest = row.note == nil ? G.rowAdvance + (end.map { $0 + G.listBottom } ?? 0) : G.noteAdvance
                line(of: row, canRemove: canRemove).advance(rest, Fonts.wireAgent)
                note(of: row, below: G.noteGap + (end ?? 0))
            }
        }
        if !outside.isEmpty {
            divider.padding(.bottom, W.contentTop)
            ForEach(outside) { row in
                line(of: row, canRemove: false).advance(row.note == nil ? G.rowAdvance : G.outsideAdvance, Fonts.wireAgent)
                note(of: row, below: G.outsideNoteGap)
            }
        }
    }

    private func line(of row: GroupRow, canRemove: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(row.name).text(Fonts.wireAgent, tokens.text).lineLimit(1)
                    .padding(.leading, G.nameX)
                    .frame(width: G.placeX, alignment: .leading)
                    .overlay(alignment: .leading) {
                        DisplayIconView(icon: .of(row.agent), size: G.icon, color: tokens.blue, theme: model.theme)
                    }
                Text(verbatim: row.place)
                    .text(Fonts.wirePlace, tokens.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.place)
                Spacer(minLength: G.actionGap)
                if let side = row.side { Text(side).text(Fonts.wireNote, tokens.secondary).layoutPriority(1) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([row.spokenName, row.side].compactMap(\.self).joined(separator: ", "))
            if canRemove, !row.isOutside {
                link("Tirar", GroupPanelModel.remove(row), .remove(row.id), height: G.removeHeight)
            }
        }
    }

    @ViewBuilder
    private func note(of row: GroupRow, below gap: CGFloat) -> some View {
        if let note = row.note {
            HStack(alignment: .top, spacing: G.actionGap) {
                Text(note).text(Fonts.wireNote, tokens.secondary, pitch: W.companyPitch)
                Spacer(minLength: 0)
                if row.needsConfirmation {
                    link("Confirmar", GroupPanelModel.confirm(row), .confirm(row.id), height: G.confirmHeight)
                }
            }
            .padding(.leading, G.nameX)
            .advance(W.companyPitch + gap, Fonts.wireNote)
        }
    }

    /// `height` is of what a press takes, which is more than the text.
    private func link(_ title: String, _ spokenName: String, _ action: GroupAction, height: CGFloat) -> some View {
        let above = (height - Fonts.naturalLineHeight(of: Fonts.wireCancel)) / 2
        return Button { act(action) } label: {
            Text(title).text(Fonts.wireCancel, model.isAvailable(action) ? tokens.blue : tokens.secondary)
                .padding(.vertical, above)
                .padding(.horizontal, G.actionMargin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .disabled(!model.isAvailable(action))
        .padding(.vertical, -above)
        .padding(.horizontal, -G.actionMargin)
        .focusOutline(model.isFocused(action), radius: Metrics.AgentPanel.focusRadius, gap: Metrics.border, tokens: tokens)
        .accessibilityLabel(spokenName)
        .id(action)
    }

    // MARK: Conversation

    @ViewBuilder
    private func conversationContent(_ conversation: GroupConversation) -> some View {
        let hasHeader = conversationHasHeader(conversation)
        if let name = conversation.outsider {
            HStack(spacing: W.arrowGap) {
                Text(name).lineLimit(1)
                SwiftUIIcon(icon: .arrow, size: W.arrow, color: tokens.blue).frame(height: 0)
                Text(conversation.group).lineLimit(1)
            }
            .text(Fonts.wireAgent, tokens.text)
            .advance(G.routeAdvance, Fonts.wireAgent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name) para o grupo \(conversation.group)")
            .padding(.top, G.contentTop)
            divider
        }
        if let introduction = conversation.introduction {
            explanation(introduction, below: G.companyGap).padding(.top, G.contentTop)
            divider
        }
        if let interruption = conversation.interruption {
            strong(interruption).padding(.top, W.contentTop)
        } else if conversation.messages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Nenhuma pergunta ainda.").text(Fonts.wireAgent, tokens.text).advance(W.emptyAdvance, Fonts.wireAgent)
                Text(conversation.hint).text(Fonts.wireText, tokens.secondary, pitch: W.textPitch)
            }
            .padding(.top, hasHeader ? W.contentTop : G.contentTop)
        }
        ForEach(conversation.messages) { message in
            let isFirst = message.id == conversation.messages.first?.id
            if !isFirst { divider }
            said(message).padding(.top, isFirst && !hasHeader ? G.contentTop : W.contentTop)
        }
    }

    /// Something above the messages, fixed or not, with a divider below it.
    private func conversationHasHeader(_ conversation: GroupConversation) -> Bool {
        switch conversation.kind {
        case .active(let isPaused): isPaused
        case .outside, .cutOff, .ended: true
        }
    }

    private func said(_ message: GroupMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(message.sender).text(Fonts.wireAgent, tokens.text).lineLimit(1)
                Spacer(minLength: G.actionGap)
                Text(message.time).text(Fonts.wireTime, tokens.secondary)
            }
            .advance(W.senderAdvance, Fonts.wireAgent)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.spokenName)
            .accessibilityAddTraits(.isHeader)
            Text(verbatim: message.text)
                .text(Fonts.wireText, tokens.text, pitch: W.textPitch)
                .textSelection(.enabled)
                .advance(message.notes.isEmpty ? W.textToDivider : W.textToNote, Fonts.wireText)
            ForEach(Array(message.notes.enumerated()), id: \.offset) { place, note in
                let isLast = place == message.notes.count - 1
                HStack(alignment: .top, spacing: W.noteGap) {
                    Text(note.text).text(Fonts.wireNote, note.tone.color(tokens), pitch: W.companyPitch)
                    Spacer(minLength: 0)
                    if note.canCancel {
                        link("Cancelar", "Cancelar pergunta", .cancel(message.id.question), height: G.confirmHeight)
                    }
                }
                .advance(isLast ? W.noteToDivider : G.receiptAdvance, Fonts.wireNote)
            }
        }
    }
}

/// The name of a group that is about to be made.
private struct NameField: NSViewRepresentable {
    let model: GroupPanelModel
    let theme: Theme
    let name: String
    let isEnabled: Bool
    let onReady: (FormField) -> Void

    func makeNSView(context: Context) -> FormField {
        let view = FormField(label: "Nome", theme: theme)
        view.onChange = { [model] in model.rename(to: $0) }
        view.onConfirm = { [model] in model.confirmName() }
        view.onTab = { [model] in model.moveFocus(step: $0) }
        view.onCancel = { [model] in model.onAction(.close) }
        view.field.onFocus = Self.telling(model, after: view.field.onFocus)
        view.text = name
        onReady(view)
        return view
    }

    func updateNSView(_ view: FormField, context: Context) {
        view.text = name
        view.apply(theme)
        view.field.isEditable = isEnabled
        onReady(view)
    }

    /// The box goes on showing where the keyboard is.
    private static func telling(_ model: GroupPanelModel, after shown: ((Bool) -> Void)?) -> (Bool) -> Void {
        { [weak model] isEditing in
            shown?(isEditing)
            model?.editName(isEditing)
        }
    }
}
