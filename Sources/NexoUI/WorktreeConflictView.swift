import AppKit
import NexoCanvas
import NexoProtocol
import Observation
import SwiftUI

/// What the person sees, and chose, of the conflicts of an integration.
struct WorktreeConflictState {
    struct File {
        let path: String
        /// `nil` when there is nothing to resolve in it.
        let conflict: ConflictFile?
        /// What the comparison has of it, for a file without a conflict.
        let diff: DiffFile?
    }

    let sourceBranch: String
    let targetBranch: String
    /// The ones in conflict come first.
    let files: [File]
    let conflictCount: Int
    /// Of the comparison, which may not have all of them.
    let totalFiles: Int
    let note: DestinationNote
    var selectedIndex = 0
    /// By `ConflictFile.pathBytes`. A file without one is still to be resolved.
    var choices: [Data: ConflictChoice.Side] = [:]
    /// Of the selected file, once it was read.
    var text: ConflictText?
    /// The service is integrating with the choices, and the modal waits for its answer.
    var isIntegrating = false
    /// The service still has an integration of this project.
    var isUnanswered = false

    init(_ request: WorktreeCompareRequest, conflicts: [ConflictFile], diff: WorktreeDiff) {
        sourceBranch = WorktreePresentation.cleanBranch(request.sourceBranch)
        targetBranch = WorktreePresentation.cleanBranch(request.targetBranch)
        // The text may be the same in two of them, and the bytes are not.
        let inConflict = Set(conflicts.map(\.pathBytes))
        let others = diff.files.filter { !inConflict.contains($0.rawPath ?? Data($0.path.utf8)) }
        files = conflicts.map { File(path: $0.path, conflict: $0, diff: nil) }
            + others.map { File(path: $0.path, conflict: nil, diff: $0) }
        conflictCount = conflicts.count
        totalFiles = max(diff.totalFiles, files.count)
        note = DestinationNote(status: diff.header.sourceStatus, target: targetBranch)
    }

    var selectedFile: File? { files.indices.contains(selectedIndex) ? files[selectedIndex] : nil }
    var selectedConflict: ConflictFile? { selectedFile?.conflict }
    var selectedChoice: ConflictChoice.Side? { selectedConflict.flatMap { choices[$0.pathBytes] } }

    var isResolved: Bool { choices.count == conflictCount }
    var canProceed: Bool { isResolved && !isIntegrating && !isUnanswered }
    /// Nobody chooses what is not on the screen.
    var canChoose: Bool { selectedConflict != nil && selectedChoice == nil && text != nil && !isIntegrating }
    var canReview: Bool { selectedChoice != nil && !isIntegrating }

    /// About a file that is resolved it says how many are, and about any other how many are left.
    var counter: (text: String, isResolved: Bool) {
        let isFileResolved = selectedConflict == nil ? isResolved : selectedChoice != nil
        return isFileResolved
            ? (WorktreePresentation.resolvedConflicts(choices.count, of: conflictCount), true)
            : (WorktreePresentation.pendingConflicts(conflictCount - choices.count), false)
    }

    func spokenFile(at index: Int) -> String {
        let file = files[index]
        if let diff = file.diff { return WorktreePresentation.spokenFile(diff) }
        return WorktreePresentation.spokenConflict(
            file.path, isResolved: file.conflict.map { choices[$0.pathBytes] != nil } ?? false
        )
    }
}

/// The card where the person chooses a version for each file in conflict, and sees what each choice gives.
final class WorktreeConflictView: CardModalView {
    enum Action: Equatable {
        case abort, proceed, review
        case select(Int)
        case choose(ConflictChoice.Side)
    }

    @Observable
    @MainActor
    final class Model {
        fileprivate(set) var state: WorktreeConflictState
        fileprivate(set) var theme: Theme
        fileprivate(set) var showsFocus = false
        fileprivate(set) var scrollCount = 0
        @ObservationIgnored fileprivate var onSelect: (Int) -> Void = { _ in }

        init(state: WorktreeConflictState, theme: Theme) {
            self.state = state
            self.theme = theme
        }
    }

    let model: Model
    let path: TextLabel
    let lines: CodeLinesView
    /// Of a file that is not in conflict.
    let changes: CodeLinesView
    let instruction: TextLabel
    let targetButton: ActionButton
    let sourceButton: ActionButton
    let reviewButton: ActionButton
    private let bottomLine = LineView()
    private let hosting: NSHostingView<WorktreeConflictBodyView>
    private let onAction: (Action) -> Void
    /// To VoiceOver.
    var onAnnounce: (String) -> Void = { _ in }
    /// The button that opened a question, to come back to.
    private weak var keptButton: ActionButton?
    private var page: Page?

    private struct Page: Equatable {
        let path: Data
        let choice: ConflictChoice.Side?
    }

    private static var previewLook: CodeLinesView.Look {
        typealias C = Metrics.Conflict
        return CodeLinesView.Look(
            font: Fonts.conflictPreview, lineHeight: C.previewLineHeight, textInset: C.previewTextInset,
            textOffset: C.previewTextOffset
        )
    }

    var state: WorktreeConflictState { model.state }

    init(state: WorktreeConflictState, theme: Theme, onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        let tokens = Tokens.of(theme), model = Model(state: state, theme: theme)
        self.model = model
        changes = CodeLinesView(look: CodeLinesView.changesLook, theme: theme)
        hosting = NSHostingView(rootView: WorktreeConflictBodyView(model: model, changes: changes))
        path = TextLabel(font: Fonts.diffCode, color: tokens.text.ns, truncation: .byTruncatingMiddle)
        lines = CodeLinesView(look: CodeLinesView.changesLook, theme: theme)
        instruction = TextLabel(
            "Escolha uma versão para revisar o resultado.", font: Fonts.secondaryText, color: tokens.secondary.ns
        )
        targetButton = ActionButton("Usar \(state.targetBranch)", style: .normal, theme: theme)
        sourceButton = ActionButton("Usar \(state.sourceBranch)", style: .normal, theme: theme)
        reviewButton = ActionButton("Rever as versões", style: .normal, theme: theme)
        super.init(title: "Resolver conflito", back: "Abortar", confirm: "Continuar", theme: theme) { onAction(.abort) }
        for view in [hosting, bottomLine, path, lines, instruction, targetButton, sourceButton, reviewButton] {
            card.addSubview(view)
        }
        model.onSelect = { [weak self] index in
            self?.clearFocus()
            onAction(.select(index))
        }
        confirmButton.onClick = { onAction(.proceed) }
        targetButton.onClick = { onAction(.choose(.target)) }
        sourceButton.onClick = { onAction(.choose(.source)) }
        reviewButton.onClick = { onAction(.review) }
        showColors()
        show(state)
    }

    private var choiceButtons: [ActionButton] { [targetButton, sourceButton, reviewButton] }

    func show(_ state: WorktreeConflictState) {
        // A button that is hidden loses the keyboard at once.
        let pressed = choiceButtons.first { hasKeyboard($0) }, hadBack = hasKeyboard(backButton)
        model.state = state
        let hasConflict = state.selectedConflict != nil, isPreview = state.selectedChoice != nil
        path.isHidden = !hasConflict
        lines.isHidden = !hasConflict
        instruction.isHidden = !hasConflict || isPreview
        targetButton.isHidden = !hasConflict || isPreview
        sourceButton.isHidden = !hasConflict || isPreview
        reviewButton.isHidden = !isPreview
        targetButton.isEnabled = state.canChoose
        sourceButton.isEnabled = state.canChoose
        reviewButton.isEnabled = state.canReview
        backButton.isEnabled = !state.isIntegrating
        closeButton.isEnabled = !state.isIntegrating
        for button in choiceButtons + [backButton] {
            button.label.font = button.isEnabled ? Fonts.panelButton : Fonts.unavailableButton
        }
        setConfirm(isEnabled: state.canProceed)
        path.text = state.selectedConflict?.path ?? ""
        changes.show(changesOf: state.selectedFile?.diff)
        showPage()
        needsLayout = true

        if let pressed, !canPress(pressed) {
            // What took its place, or the files when nothing did.
            if let next = [targetButton, reviewButton].first(where: canPress) {
                window?.makeFirstResponder(next)
            } else {
                takeKeyboard()
            }
        } else if hadBack, !backButton.isEnabled {
            takeKeyboard()
        }
    }

    private func canPress(_ button: ActionButton) -> Bool { !button.isHidden && button.acceptsFirstResponder }

    private func showPage() {
        guard let file = state.selectedConflict, let text = state.text else {
            page = nil
            return lines.show([], look: CodeLinesView.changesLook)
        }
        let next = Page(path: file.pathBytes, choice: state.selectedChoice)
        guard next != page else { return }
        page = next
        lines.table.setAccessibilityLabel(file.path)
        if let choice = next.choice {
            let result = ConflictPage(text, of: file.kind, choosing: choice)
            lines.show(result.rows, look: Self.previewLook, firstRow: result.firstConflict)
        } else {
            let versions = ConflictPage(text, of: file.kind, target: state.targetBranch, source: state.sourceBranch)
            lines.show(versions.rows, look: CodeLinesView.changesLook)
        }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        model.theme = theme
        choiceButtons.forEach { $0.apply(theme) }
        lines.apply(theme)
        changes.apply(theme)
        showColors()
    }

    private func showColors() {
        bottomLine.color = tokens.frameBorder.ns
        path.color = tokens.text.ns
        instruction.color = tokens.secondary.ns
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias D = Metrics.Diff
        typealias M = Metrics.Dialog
        typealias C = Metrics.Conflict
        let width = min(D.size.width, max(0, bounds.width - D.margin * 2))
        let height = min(D.size.height, max(0, bounds.height - D.margin * 2))
        placeCard(CGSize(width: width, height: height), aboveMiddle: D.aboveMiddle, titleX: D.titleX)

        let bodyTop = M.header + Metrics.border, lineY = max(bodyTop, height - D.bottomDividerFromBottom)
        hosting.frame = CGRect(x: 0, y: bodyTop, width: width, height: max(0, lineY - bodyTop))
        bottomLine.frame = CGRect(
            x: D.sectionLineX, y: lineY, width: max(0, width - D.sectionLineX - D.sectionLineRight), height: Metrics.border
        )
        let buttonY = height - D.buttonsBottom - M.buttonHeight, rightX = width - D.buttonsRight - D.actionWidth
        confirmButton.frame = CGRect(x: rightX, y: buttonY, width: D.actionWidth, height: M.buttonHeight)
        backButton.frame = CGRect(
            x: rightX - D.buttonSpacing - D.closeWidth, y: buttonY, width: D.closeWidth, height: M.buttonHeight
        )

        // The selected file, where the comparison has its changes.
        let codeX = D.sidebarWidth(in: width) + Metrics.border + D.contentLeading
        let textX = codeX + D.contentHeaderLeading, right = width - D.contentTrailing
        let pathY = D.topDividerY + Metrics.border + D.contentHeaderTop
        path.place(
            x: textX, midY: pathY + path.font.pointSize * Metrics.Text.lineHeight / 2, width: max(0, right - textX), isExact: true
        )
        let isPreview = state.selectedChoice != nil
        let inset = isPreview ? C.previewInset : 0, drop = isPreview ? C.previewDrop : 0
        let codeY = pathY + D.contentHeaderHeight + D.contentHeaderBottom + drop
        let instructionY = lineY - C.instructionToDivider
        let instructionHeight = instruction.font.pointSize * Metrics.Text.lineHeight
        let codeEnd = isPreview ? lineY - C.reviewToDivider : instructionY - instructionHeight / 2
        lines.frame = CGRect(
            x: codeX + inset, y: codeY, width: max(0, right - codeX - inset * 2), height: max(0, codeEnd - C.codeGap - codeY)
        )
        lines.fit()
        instruction.place(x: textX, midY: instructionY, width: max(0, right - textX), isExact: true)

        // With the wider of the two fonts, so that the names stay the same when the buttons become available.
        let font = Fonts.unavailableButton, padding = M.buttonPadding * 2
        func wanted(_ branch: String, atLeast least: CGFloat) -> CGFloat {
            let text = ("Usar \(branch)" as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
            return max(least, text + padding)
        }
        let widths = share(
            right - textX - C.choiceSpacing, wanted(state.targetBranch, atLeast: C.targetWidth),
            wanted(state.sourceBranch, atLeast: C.sourceWidth)
        )
        var x = textX
        for (button, branch, width) in [
            (targetButton, state.targetBranch, widths.first), (sourceButton, state.sourceBranch, widths.second),
        ] {
            button.label.text = WorktreePresentation.fittingBranch(
                branch, between: "Usar ", and: "", width: width - padding, font: font
            )
            button.frame = CGRect(x: x, y: lineY - C.choiceToDivider, width: width, height: M.buttonHeight)
            x += width + C.choiceSpacing
        }
        reviewButton.frame = CGRect(
            x: textX - C.reviewOutset, y: lineY - C.reviewToDivider, width: C.reviewWidth, height: M.buttonHeight
        )
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    /// The files come first, and this has the keyboard for them.
    override var stops: [NSView] { [self] + (choiceButtons + [backButton, confirmButton]).filter { canPress($0) } }

    override func takeKeyboard() {
        model.showsFocus = false
        window?.makeFirstResponder(self)
    }

    override func leaveConfirm() { takeKeyboard() }

    override func moveFocus(by step: Int) {
        super.moveFocus(by: step)
        model.showsFocus = hasKeyboard(self)
    }

    /// A question is going to take the place of this.
    func keepKeyboard() { keptButton = [backButton, confirmButton].first { hasKeyboard($0) } }

    /// Back from it. While the service integrates the button cannot be pressed, and gets the keyboard if this stays.
    func returnKeyboard() {
        if let keptButton, canPress(keptButton) { window?.makeFirstResponder(keptButton) }
        if !state.isIntegrating { keptButton = nil }
    }

    private func clearFocus() {
        model.showsFocus = false
        if (choiceButtons + [backButton, confirmButton]).contains(where: { hasKeyboard($0) }) { window?.makeFirstResponder(self) }
    }

    override func mouseDown(with event: NSEvent) {
        clearFocus()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let chars = event.charactersIgnoringModifiers else { return }
        if event.isARepeat, ["\u{1B}", "\r", "\u{03}", " "].contains(chars) { return }
        switch chars {
        case Direction.down.key: moveSelection(by: 1)
        case Direction.up.key: moveSelection(by: -1)
        case "\r", "\u{03}", " ":
            (choiceButtons + [backButton, confirmButton]).first { hasKeyboard($0) && canPress($0) }?.onClick?()
        case "\t": moveFocus(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        case "\u{19}": moveFocus(by: -1)
        case "\u{1B}": onAction(.abort)
        default: if hasKeyboard(self) { (state.selectedConflict == nil ? changes : lines).scroll(with: chars) }
        }
    }

    /// The arrows are for the files, whatever had the keyboard. The outline goes there with it.
    private func moveSelection(by step: Int) {
        if !hasKeyboard(self) {
            window?.makeFirstResponder(self)
            model.showsFocus = true
        }
        let next = min(max(state.selectedIndex + step, 0), state.files.count - 1)
        guard next != state.selectedIndex else { return }
        model.scrollCount += 1
        onAction(.select(next))
        onAnnounce(state.spokenFile(at: next))
    }
}

/// The branches, the files, and what changed in one that is not in conflict. The rest of the card is over this.
private struct WorktreeConflictBodyView: View {
    let model: WorktreeConflictView.Model
    let changes: CodeLinesView

    private var tokens: Tokens { Tokens.of(model.theme) }
    private var state: WorktreeConflictState { model.state }

    private var summary: ComparisonSummary {
        let counter = state.counter
        return ComparisonSummary(
            text: counter.text, spoken: counter.text, color: counter.isResolved ? tokens.success : tokens.error
        )
    }

    var body: some View {
        ComparisonBody(source: state.sourceBranch, target: state.targetBranch, summary: summary, tokens: tokens) {
            ComparisonColumns(tokens: tokens) {
                FileColumn(
                    rows: state.files.indices.map { FileColumn.Row(path: state.files[$0].path, spoken: state.spokenFile(at: $0)) },
                    total: state.totalFiles, selectedIndex: state.selectedIndex, showsFocus: model.showsFocus,
                    scrollCount: model.scrollCount, tokens: tokens
                ) { model.onSelect($0) }
            } detail: {
                if let diff = state.selectedFile?.diff {
                    DiffPane(file: diff, code: changes, note: state.note, reveal: nil, tokens: tokens)
                } else {
                    Spacer()
                }
            }
        }
    }
}
