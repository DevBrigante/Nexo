import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// What the list of the files without a commit shows.
struct LocalFilesState: Equatable {
    enum Content: Equatable {
        /// It has just been asked for, and may come before there is anything to say.
        case waiting
        case loading
        case failed(String, canRetry: Bool)
        case files(LocalFilesPreview)
    }

    enum Footer: Equatable {
        case count(String)
        /// What the person has to put right.
        case warning(String)

        var text: String {
            switch self {
            case .count(let text), .warning(let text): text
            }
        }
    }

    /// Both are branches.
    var source = ""
    var target = ""
    var content = Content.waiting
    var picked: Set<UUID> = []
    /// Why the person has to choose again. It stays until something is chosen.
    var notice: String?

    var files: [LocalFile] {
        if case .files(let preview) = content { preview.files } else { [] }
    }

    static let noChanges = "Não há alterações disponíveis para copiar."

    /// What is in the place of the files.
    var message: String? {
        switch content {
        case .waiting: nil
        case .loading: "Lendo alterações locais…"
        case .failed(let text, _): text
        case .files(let preview): preview.files.isEmpty ? Self.noChanges : nil
        }
    }

    var canRetry: Bool {
        if case .failed(_, let canRetry) = content { canRetry } else { false }
    }

    /// Never which ones, nor how many.
    var excluded: [String] {
        guard case .files(let preview) = content else { return [] }
        return (preview.hasProtected ? ["Credenciais, variáveis de ambiente e caches"] : [])
            + (preview.hasIgnored ? ["Outros arquivos ignorados pelo Git"] : [])
    }

    private var isOverLimit: Bool {
        picked.count > LocalFilesPreview.selectionLimit
            || files.reduce(0) { picked.contains($1.id) ? $0 + $1.size : $0 } > LocalFilesPreview.totalLimit
    }

    var footer: Footer? {
        if case .failed = content { return nil }
        if isOverLimit { return .warning(LocalFilesProblem.selectionTooLarge.text) }
        if let notice { return .warning(notice) }
        let total = files.count { $0.isAvailable }
        guard total > 0 else { return nil }
        return .count("\(picked.count) de \(total) " + (total == 1 ? "arquivo selecionado" : "arquivos selecionados"))
    }

    /// Also with none chosen, which gives them up.
    var isReady: Bool {
        guard case .files = content else { return false }
        return !isOverLimit
    }

    /// Only what the service lets go with the worktree.
    mutating func toggle(_ id: UUID) {
        guard files.contains(where: { $0.id == id && $0.isAvailable }) else { return }
        if picked.remove(id) == nil { picked.insert(id) }
        notice = nil
    }

    // MARK: Each file

    static let tooLarge = "Maior que \(LocalFilesPreview.fileLimit >> 20) MB"

    static func name(of file: LocalFile) -> String { CleanName.withoutControls(file.path) }

    static func spokenName(of file: LocalFile) -> String {
        file.isAvailable ? name(of: file) : "\(name(of: file)), \(tooLarge)"
    }

    /// What VoiceOver says when the keyboard gets to a file, or changes it.
    func spoken(_ file: LocalFile) -> String {
        guard file.isAvailable else { return Self.spokenName(of: file) }
        return "\(Self.spokenName(of: file)), \(picked.contains(file.id) ? "marcado" : "desmarcado")"
    }
}

/// Shows the files without a commit that may go with a new worktree. It only shows and reports, as the form.
final class LocalFilesView: CardModalView {
    enum Action: Equatable {
        case back, confirm, retry
        case toggle(UUID)
    }

    @Observable
    @MainActor
    final class Model {
        fileprivate(set) var state = LocalFilesState()
        fileprivate(set) var theme: Theme
        /// The one the arrows got to.
        fileprivate(set) var focused: UUID?
        /// The list, and not a button.
        fileprivate(set) var hasKeyboard = false
        /// Blue ring shows only after Tab or Shift+Tab, and hides on click.
        fileprivate(set) var showsFocusRing = false
        /// The arrows chose the row. Without the ring, it is marked as the selected row of a panel.
        fileprivate(set) var isChosen = false
        @ObservationIgnored fileprivate(set) var onToggle: (UUID) -> Void = { _ in }
        @ObservationIgnored fileprivate(set) var onRetry: () -> Void = {}

        fileprivate init(theme: Theme) {
            self.theme = theme
        }

        var showsRing: Bool { hasKeyboard && showsFocusRing }

        func isMarked(_ id: UUID) -> Bool { hasKeyboard && isChosen && !showsFocusRing && focused == id }
    }

    let model: Model
    let route: TextLabel
    let excludedTitle: TextLabel
    let excluded: [TextLabel]
    let footer: TextLabel
    let hosting: NSView
    let line = LineView()
    private let onAction: (Action) -> Void
    /// To VoiceOver.
    var onAnnounce: (String) -> Void = { _ in }

    var state: LocalFilesState { model.state }

    init(theme: Theme, onAction: @escaping (Action) -> Void) {
        let tokens = Tokens.of(theme)
        self.onAction = onAction
        model = Model(theme: theme)
        hosting = NSHostingView(rootView: LocalFileRows(model: model))
        route = TextLabel(font: Fonts.filesRoute, color: tokens.secondary.ns)
        excludedTitle = TextLabel("Excluídos da cópia", font: Fonts.formSection, color: tokens.text.ns)
        excluded = (0..<2).map { _ in TextLabel(font: Fonts.secondaryText, color: tokens.secondary.ns) }
        footer = TextLabel(font: Fonts.fieldLabel, color: tokens.blue.ns)
        super.init(title: "Alterações locais", back: "Cancelar", confirm: "Usar seleção", theme: theme) { onAction(.back) }
        for view in [route, hosting, line, excludedTitle, footer] { card.addSubview(view) }
        for label in excluded { card.addSubview(label) }
        confirmButton.onClick = { onAction(.confirm) }
        model.onToggle = { [weak self] in
            self?.hideMarks()
            self?.toggle($0)
        }
        model.onRetry = { [weak self] in
            self?.hideMarks()
            onAction(.retry)
        }
        show(state)
    }

    func show(_ state: LocalFilesState) {
        model.state = state
        if !state.files.contains(where: { $0.id == model.focused }) { model.focused = state.files.first?.id }
        route.accessibleText = "De \(state.source) para \(state.target)"
        for (index, label) in excluded.enumerated() {
            label.text = state.excluded.indices.contains(index) ? state.excluded[index] : ""
            label.isHidden = label.text.isEmpty
        }
        for view in [excludedTitle, line] { view.isHidden = state.excluded.isEmpty }
        footer.text = state.footer?.text ?? ""
        footer.isHidden = state.footer == nil
        showColors()
        setConfirm(isEnabled: state.isReady)
        needsLayout = true
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        model.theme = theme
        showColors()
    }

    private func showColors() {
        for label in excluded + [route] { label.color = tokens.secondary.ns }
        excludedTitle.color = tokens.text.ns
        line.color = tokens.frameBorder.ns
        if case .warning? = state.footer { footer.color = tokens.warning.ns } else { footer.color = tokens.blue.ns }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias L = Metrics.LocalFiles
        typealias D = Metrics.Dialog
        let size = CGSize(width: L.size.width, height: min(L.size.height, max(0, bounds.height - L.margin * 2)))
        placeCard(size, aboveMiddle: L.aboveMiddle, titleX: L.titleX)
        // In a short window the empty spaces give way first, and then the list, which scrolls.
        var missing = L.size.height - size.height
        func give(_ most: CGFloat) -> CGFloat {
            let given = min(most, missing)
            missing -= given
            return given
        }
        let aboveFooter = L.textToFooter - give(L.footerSlack)
        let buttonsTop = size.height - (L.buttonsBottom - give(L.bottomSlack)) - D.buttonHeight
        let footerMiddle = buttonsTop - (L.footerToButtons - give(L.buttonsSlack))
        let belowLine = L.lineToTitle - give(L.titleSlack)

        // The place of the second text is there even when only the first one shows.
        let firstText = footerMiddle - aboveFooter - L.textPitch, titleMiddle = firstText - L.titleToText
        let listEnd = state.excluded.isEmpty ? footerMiddle - L.listToFooter : titleMiddle - belowLine
        hosting.frame = CGRect(x: 0, y: L.listTop, width: size.width, height: max(0, listEnd - L.listTop))
        line.frame = CGRect(x: L.x, y: titleMiddle - belowLine, width: L.width, height: Metrics.border)
        route.text = fittedRoute
        route.place(x: L.x, midY: L.routeMiddle, width: L.width)
        excludedTitle.place(x: L.x, midY: titleMiddle, width: L.width)
        for (index, label) in excluded.enumerated() {
            label.place(x: L.x, midY: firstText + CGFloat(index) * L.textPitch, width: L.width)
        }
        footer.place(x: L.x, midY: footerMiddle, width: L.width)

        confirmButton.frame = CGRect(
            x: size.width - L.buttonsRight - L.confirmWidth, y: buttonsTop, width: L.confirmWidth, height: D.buttonHeight
        )
        backButton.frame = CGRect(
            x: confirmButton.frame.minX - L.buttonSpacing - L.backWidth, y: buttonsTop, width: L.backWidth,
            height: D.buttonHeight
        )
    }

    /// However long the names are, there is something of both.
    private var fittedRoute: String {
        let arrow = "   →   ", font = Fonts.filesRoute
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) }
        let room = Metrics.LocalFiles.width - width(arrow)
        let first = min(width(state.source), max(room / 2, room - width(state.target)))
        return fitMiddle(state.source, width: first, font: font) + arrow
            + fitMiddle(state.target, width: room - first, font: font)
    }

    // MARK: Keyboard

    /// The list has a ring only with something to choose or to press. Without it, Tab would seem to do nothing.
    override var stops: [NSView] {
        let hasRing = !state.files.isEmpty || state.canRetry
        return hasRing ? [self] + super.stops : super.stops
    }
    override var acceptsFirstResponder: Bool { true }
    override func takeKeyboard() { window?.makeFirstResponder(self) }
    /// To the files: on the other button, the same key again would give up.
    override func leaveConfirm() { takeKeyboard() }

    override func becomeFirstResponder() -> Bool {
        model.hasKeyboard = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        model.hasKeyboard = false
        return super.resignFirstResponder()
    }

    override func moveFocus(by step: Int) {
        model.showsFocusRing = true
        super.moveFocus(by: step)
    }

    /// The person went on with the mouse.
    private func hideMarks() {
        model.showsFocusRing = false
        model.isChosen = false
    }

    override func keyDown(with event: NSEvent) {
        let isInList = hasKeyboard(self)
        switch event.charactersIgnoringModifiers {
        case Direction.down.key where isInList: move(by: 1)
        case Direction.up.key where isInList: move(by: -1)
        case " " where isInList:
            // Held down, it would go on and off. The one that opened this may still be down, too.
            if event.isARepeat { break }
            if state.canRetry { onAction(.retry) } else if let focused = model.focused { toggle(focused) }
        case "\r", "\u{03}":
            if event.isARepeat { break }
            if isInList, state.canRetry { return onAction(.retry) }
            if let button = stops.first(where: hasKeyboard) as? ActionButton, button.isEnabled { button.onClick?() }
        default: super.keyDown(with: event)
        }
    }

    private func move(by step: Int) {
        let files = state.files
        guard !files.isEmpty else { return }
        model.isChosen = true
        let index = files.firstIndex { $0.id == model.focused } ?? 0, next = min(max(index + step, 0), files.count - 1)
        guard next != index else { return }
        model.focused = files[next].id
        onAnnounce(state.spoken(files[next]))
    }

    private func toggle(_ id: UUID) {
        guard let file = state.files.first(where: { $0.id == id }) else { return }
        model.focused = id
        takeKeyboard()
        guard file.isAvailable else { return }
        onAction(.toggle(id))
        onAnnounce([state.spoken(file), state.footer?.text].compactMap(\.self).joined(separator: ". "))
    }
}

private struct LocalFileRows: View {
    private typealias L = Metrics.LocalFiles
    let model: LocalFilesView.Model

    private var tokens: Tokens { Tokens.of(model.theme) }

    var body: some View {
        if let text = model.state.message {
            message(text)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // There may be a thousand.
                    LazyVStack(spacing: 0) {
                        ForEach(model.state.files, id: \.id) { row($0).id($0.id) }
                    }
                    .padding(.bottom, L.listBottom)
                }
                .scrollIndicators(.never)
                .onChange(of: model.focused) { _, focused in
                    if let focused { proxy.scrollTo(focused) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func row(_ file: LocalFile) -> some View {
        if file.isAvailable {
            Button { model.onToggle(file.id) } label: { content(of: file) }
                .buttonStyle(.clickable)
                .accessibilityRepresentation { representation(of: file) }
        } else {
            content(of: file)
                .accessibilityRepresentation { representation(of: file).disabled(true) }
        }
    }

    /// To VoiceOver each row is a box to check.
    private func representation(of file: LocalFile) -> some View {
        Toggle(LocalFilesState.spokenName(of: file), isOn: Binding(
            get: { model.state.picked.contains(file.id) }, set: { _ in model.onToggle(file.id) }
        ))
    }

    private func content(of file: LocalFile) -> some View {
        HStack(spacing: 0) {
            SwiftUICheckBox(isOn: model.state.picked.contains(file.id), isEnabled: file.isAvailable, tokens: tokens)
                .focusOutline(
                    model.showsRing && model.focused == file.id, radius: Metrics.CheckBox.radius, gap: Metrics.border, tokens: tokens
                )
                .padding(.trailing, L.boxGap)
            Text(LocalFilesState.name(of: file))
                .font(Fonts.rowTitle.swiftUI)
                .foregroundStyle((file.isAvailable ? tokens.text : tokens.secondary).swiftUI)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if !file.isAvailable {
                Text(LocalFilesState.tooLarge)
                    .font(Fonts.fieldLabel.swiftUI)
                    .foregroundStyle(tokens.secondary.swiftUI)
                    .fixedSize()
                    .padding(.leading, L.reasonGap)
            }
        }
        .padding(.leading, L.boxX)
        .padding(.trailing, L.rowTrailing)
        .frame(maxWidth: .infinity, minHeight: L.row, maxHeight: L.row)
        .background {
            if model.isMarked(file.id) {
                RoundedRectangle(cornerRadius: L.markRadius)
                    .fill(tokens.selectedRowBackground.swiftUI)
                    .padding(.horizontal, L.markInset)
            }
        }
        .contentShape(Rectangle())
        // A long path is cut in the middle.
        .help(LocalFilesState.name(of: file))
    }

    private func message(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: L.messageGap) {
            Text(text)
                .font((model.state.content == .loading ? Fonts.secondaryText : Fonts.emptyPanel).swiftUI)
                .foregroundStyle((model.state.content == .loading ? tokens.secondary : tokens.text).swiftUI)
            if model.state.canRetry {
                SwiftUIButton(title: "Tentar de novo", style: .normal, tokens: tokens, width: L.retryWidth) { model.onRetry() }
                    .focusOutline(model.showsRing, radius: Metrics.Dialog.buttonRadius, tokens: tokens)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, L.x)
        .padding(.top, L.messageTop)
    }
}
