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

    override func size(in area: CGRect) -> CGSize {
        CGSize(width: Metrics.WirePanel.of(windowHeight: area.height).width, height: Metrics.AgentPanel.maxHeight)
    }

    override func place(in area: CGRect, endingBefore end: CGFloat) {
        let look = Metrics.WirePanel.of(windowHeight: area.height)
        if model.look != look { model.look = look }
        super.place(in: area, endingBefore: end)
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
    private var look: W { model.look }
    private var group: G { .of(look) }
    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        SidePanelCard(
            title: model.page.title, startsAtEnd: isConversation, isCloseFocused: model.isFocused(.close), scroll: model.scroll,
            showsBottomFade: $model.showsBottomFade, look: look, tokens: tokens, onClose: { act(.close) }
        ) {
            if isPaused { fixedTop }
        } content: {
            page
        } buttons: {
            ForEach(model.buttons, id: \.action) { button in
                SwiftUIButton(
                    title: button.title, style: style(of: button), tokens: tokens, width: width(of: button.size), modal: look.modal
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

    private func style(of button: GroupButton) -> SwiftUIButton.Style {
        guard model.isAvailable(button.action) else { return .unavailable }
        return button.isPrimary ? .primary : .normal
    }

    private func width(of size: GroupButton.Size) -> CGFloat {
        switch size {
        case .cancel: look.cancelWidth
        case .primary: look.primaryWidth
        case .alone: look.disconnectWidth
        case .join: group.joinWidth
        case .narrow: group.narrowWidth
        case .paused: group.pausedWidth
        case .beside: group.besideWidth
        }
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
            Text(GroupText.paused).text(look.agentFont, tokens.warning).advance(look.titleAdvance, look.agentFont)
            Text(WireText.howToGoOn).text(look.noteFont, tokens.secondary).advance(look.optionNoteAdvance, look.noteFont)
        }
        .padding(.top, group.top)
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

    private var divider: some View { PanelDivider(color: tokens.dialogBorder) }

    private func strong(_ text: String, _ advance: CGFloat? = nil) -> some View {
        Text(text).text(look.agentFont, tokens.text, pitch: group.linePitch).advance(advance ?? group.statusAdvance, look.agentFont)
    }

    private func explanation(_ text: String, below gap: CGFloat) -> some View {
        Text(text).text(look.noteFont, tokens.secondary, pitch: look.companyPitch).advance(look.companyPitch + gap, look.noteFont)
    }

    /// Above the rows, where it shows even with many of them.
    @ViewBuilder
    private func failure(_ error: String?) -> some View {
        if let error {
            Text(error).text(look.textFont, tokens.error, pitch: look.textPitch).advance(look.textPitch + group.companyGap, look.textFont)
        }
    }

    // MARK: New group

    private func draftContent(_ draft: GroupDraft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Nome").text(look.noteFont, tokens.secondary).advance(group.labelAdvance, look.noteFont).accessibilityHidden(true)
            NameField(model: model, theme: model.theme, name: draft.name, isEnabled: !draft.isSending, onReady: onFieldReady)
                .frame(height: group.fieldHeight)
                .padding(.bottom, group.fieldBottom)
                .id(GroupAction.name)
            if let obstacle = draft.obstacle {
                strong(obstacle, group.linePitch + group.newCompanyGap)
            } else {
                Text(draft.introduction)
                    .text(look.textFont, tokens.text, pitch: look.textPitch)
                    .advance(look.textPitch + group.introductionGap, look.textFont)
                explanation(GroupText.company, below: group.newCompanyGap)
            }
            failure(draft.error)
            rows(inside: draft.inside, outside: draft.outside, canRemove: false)
        }
        .padding(.top, group.top - group.labelRise)
    }

    // MARK: A wire to the node

    private func joinContent(_ join: GroupJoin) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            line(of: join.row, canRemove: false).advance(group.joinRowAdvance, look.agentFont)
            explanation(GroupText.company, below: group.companyGap)
            divider
            VStack(alignment: .leading, spacing: 0) {
                failure(join.error)
                if let obstacle = join.obstacle { strong(obstacle, group.linePitch + group.companyGap) }
                if join.way == .onlyAsks {
                    strong("Ele pergunta ao grupo. Ninguém pergunta a ele.")
                    Text(GroupText.onlyReceivesWhileWorking(join.row.name)).text(look.textFont, tokens.secondary, pitch: look.textPitch)
                } else {
                    if join.obstacle == nil { way("Entrar no grupo", "Ele fala com todos, e todos falam com ele.") }
                    way("Só ligar", "Ele pergunta ao grupo, e ninguém pergunta a ele.")
                }
            }
            .padding(.top, look.contentTop)
        }
        .padding(.top, group.top)
    }

    private func way(_ title: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            strong(title, group.wayAdvance)
            Text(note)
                .text(look.textFont, tokens.secondary, pitch: look.textPitch)
                .advance(group.wayNoteAdvance, look.textFont)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Terminals

    private func membersContent(_ members: GroupMembers) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if members.isInactive, let status = members.status { strong(status) }
            if members.access == .inactive(canConfirm: false) { explanation(GroupText.howToConfirm, below: group.companyGap) }
            if members.showsCompany { explanation(GroupText.company, below: group.companyGap) }
            failure(members.error)
            if members.access == .paused, let status = members.status {
                Text(status).text(look.noteFont, tokens.warning).advance(group.countAdvance, look.noteFont)
            } else {
                Text(members.count).text(look.noteFont, tokens.secondary).advance(group.countAdvance, look.noteFont)
            }
            rows(inside: members.inside, outside: members.outside, canRemove: true)
            if !members.isInactive {
                divider
                Text(GroupText.howToAdd).text(look.noteFont, tokens.secondary).padding(.top, group.hintTop)
            }
        }
        .padding(.top, group.top)
    }

    @ViewBuilder
    private func rows(inside: [GroupRow], outside: [GroupRow], canRemove: Bool) -> some View {
        ForEach(inside) { row in
            // Only after the last one.
            let end: CGFloat? = row.id != inside.last?.id ? nil : outside.isEmpty ? 0 : -G.listCut
            VStack(alignment: .leading, spacing: 0) {
                let rest = row.note == nil ? group.rowAdvance + (end.map { $0 + G.listBottom } ?? 0) : group.noteAdvance
                line(of: row, canRemove: canRemove).advance(rest, look.agentFont)
                note(of: row, below: group.noteGap + (end ?? 0))
            }
        }
        if !outside.isEmpty {
            divider.padding(.bottom, look.contentTop)
            ForEach(outside) { row in
                line(of: row, canRemove: false).advance(row.note == nil ? group.rowAdvance : group.outsideAdvance, look.agentFont)
                note(of: row, below: group.outsideNoteGap)
            }
        }
    }

    private func line(of row: GroupRow, canRemove: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(row.name).text(look.agentFont, tokens.text).lineLimit(1)
                    .padding(.leading, group.nameX)
                    .frame(width: group.placeX, alignment: .leading)
                    .overlay(alignment: .leading) {
                        DisplayIconView(icon: .of(row.agent), size: G.icon, color: tokens.blue, theme: model.theme)
                    }
                Text(verbatim: row.place)
                    .text(look.placeFont, tokens.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.place)
                Spacer(minLength: G.actionGap)
                if let side = row.side { Text(side).text(look.noteFont, tokens.secondary).layoutPriority(1) }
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
                Text(note).text(look.noteFont, tokens.secondary, pitch: look.companyPitch)
                Spacer(minLength: 0)
                if row.needsConfirmation {
                    link("Confirmar", GroupPanelModel.confirm(row), .confirm(row.id), height: G.confirmHeight)
                }
            }
            .padding(.leading, group.nameX)
            .advance(look.companyPitch + gap, look.noteFont)
        }
    }

    /// `height` is of what a press takes, which is more than the text.
    private func link(_ title: String, _ spokenName: String, _ action: GroupAction, height: CGFloat) -> some View {
        let above = (height - Fonts.naturalLineHeight(of: look.linkFont)) / 2
        return Button { act(action) } label: {
            Text(title).text(look.linkFont, model.isAvailable(action) ? tokens.blue : tokens.secondary)
                .padding(.vertical, above)
                .padding(.horizontal, G.actionMargin)
                .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .disabled(!model.isAvailable(action))
        .padding(.vertical, -above)
        .padding(.horizontal, -G.actionMargin)
        .focusOutline(model.isFocused(action), radius: W.linkRadius, gap: Metrics.border, tokens: tokens)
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
            .text(look.agentFont, tokens.text)
            .advance(group.routeAdvance, look.agentFont)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name) para o grupo \(conversation.group)")
            .padding(.top, group.top)
            divider
        }
        if let introduction = conversation.introduction {
            explanation(introduction, below: group.companyGap).padding(.top, group.top)
            divider
        }
        if let interruption = conversation.interruption {
            strong(interruption).padding(.top, look.contentTop)
        } else if conversation.messages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Nenhuma pergunta ainda.").text(look.agentFont, tokens.text).advance(look.emptyAdvance, look.agentFont)
                Text(conversation.hint).text(look.textFont, tokens.secondary, pitch: look.textPitch)
            }
            .padding(.top, hasHeader ? look.contentTop : group.top)
        }
        ForEach(conversation.messages) { message in
            let isFirst = message.id == conversation.messages.first?.id
            if !isFirst { divider }
            said(message).padding(.top, isFirst && !hasHeader ? group.top : look.contentTop)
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
                Text(message.sender).text(look.agentFont, tokens.text).lineLimit(1)
                Spacer(minLength: G.actionGap)
                Text(message.time).text(look.timeFont, tokens.secondary)
            }
            .advance(look.senderAdvance, look.agentFont)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.spokenName)
            .accessibilityAddTraits(.isHeader)
            Text(verbatim: message.text)
                .text(look.textFont, tokens.text, pitch: look.textPitch)
                .textSelection(.enabled)
                .advance(message.notes.isEmpty ? look.textToDivider : look.textToNote, look.textFont)
            ForEach(Array(message.notes.enumerated()), id: \.offset) { place, note in
                let isLast = place == message.notes.count - 1
                HStack(alignment: .top, spacing: W.noteGap) {
                    Text(note.text).text(look.noteFont, note.tone.color(tokens), pitch: look.companyPitch)
                    Spacer(minLength: 0)
                    if note.canCancel {
                        link("Cancelar", "Cancelar pergunta", .cancel(message.id.question), height: G.confirmHeight)
                    }
                }
                .advance(isLast ? look.noteToDivider : group.receiptAdvance, look.noteFont)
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
