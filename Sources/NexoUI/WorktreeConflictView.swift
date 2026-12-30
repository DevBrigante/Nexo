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
final class WorktreeConflictView: ComparisonCardView {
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
        fileprivate(set) var shape = Metrics.Diff.Shape.regular
        fileprivate(set) var margin = Metrics.Modal.regular.margin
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

    var state: WorktreeConflictState { model.state }

    init(state: WorktreeConflictState, theme: Theme, onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        let tokens = Tokens.of(theme), model = Model(state: state, theme: theme)
        self.model = model
        changes = CodeLinesView(look: CodeLinesView.changesLook, theme: theme)
        hosting = NSHostingView(rootView: WorktreeConflictBodyView(model: model, changes: changes))
        path = TextLabel(font: Fonts.comparedPath, color: tokens.secondary.ns, truncation: .byTruncatingMiddle)
        lines = CodeLinesView(look: CodeLinesView.changesLook, theme: theme)
        instruction = TextLabel(
            "Escolha uma versão para revisar o resultado.", font: Fonts.body, color: tokens.secondary.ns
        )
        targetButton = ActionButton("Usar \(state.targetBranch)", style: .normal, theme: theme)
        sourceButton = ActionButton("Usar \(state.sourceBranch)", style: .normal, theme: theme)
        reviewButton = ActionButton("Rever as versões", style: .normal, theme: theme)
        super.init(title: "Resolver conflito", back: "Abortar", confirm: "Continuar", theme: theme) { onAction(.abort) }
        for view in [hosting, path, lines, instruction, targetButton, sourceButton, reviewButton] {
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
        show(state.selectedFile?.diff == nil ? nil : state.note)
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
            lines.show(result.rows, look: CodeLinesView.changesLook, firstRow: result.firstConflict)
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
        for label in [path, instruction] { label.color = tokens.secondary.ns }
        showNoteColor()
    }

    override func showLetters() {
        instruction.font = measures.textFont
        for button in choiceButtons { showLetters(of: button) }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        typealias D = Metrics.Diff
        typealias C = Metrics.Conflict
        measureWindow()
        if model.shape != shape { model.shape = shape }
        if model.margin != measures.margin { model.margin = measures.margin }
        let columns = placeComparison([backButton, confirmButton])
        hosting.frame = body(of: columns)

        // The selected file, where the comparison has its changes.
        let x = columns.minX + D.sidebarWidth(in: columns.width) + shape.columnGap
        let pane = CGRect(x: x, y: columns.minY, width: max(0, columns.maxX - x), height: columns.height)
        let textX = pane.minX + D.codeTextInset, textWidth = max(0, pane.width - D.codeTextInset * 2)
        path.place(x: textX, midY: pane.minY + shape.pathMiddle, width: textWidth, isExact: true)

        // What the person does comes right after the lines, and always has its room.
        let isPreview = state.selectedChoice != nil, isCompact = measures == .compact
        let toInstruction = isCompact ? C.compactInstructionTop : C.instructionTop
        let toButtons = isPreview
            ? (isCompact ? C.compactReviewTop : C.reviewTop)
            : toInstruction + (isCompact ? C.compactInstructionToChoice : C.instructionToChoice)
        let count = state.text == nil ? C.expectedLines : lines.rows.count
        let room = pane.height - shape.codeTop - toButtons - measures.buttonHeight - shape.codeBottom
        lines.frame = CGRect(
            x: pane.minX, y: pane.minY + shape.codeTop, width: pane.width,
            height: max(0, min(CGFloat(count) * D.codeLineHeight + sideScroller, room))
        )
        lines.fit()
        instruction.place(x: textX, midY: lines.frame.maxY + toInstruction, width: textWidth, isExact: true)

        let buttonsTop = lines.frame.maxY + toButtons, padding = measures.buttonPadding * 2, font = targetButton.label.font
        func wanted(_ branch: String) -> CGFloat {
            ("Usar \(branch)" as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + padding
        }
        let gap = Metrics.Modal.buttonGap
        let widths = share(textWidth - gap, wanted(state.targetBranch), wanted(state.sourceBranch))
        var start = textX
        for (button, branch, width) in [
            (targetButton, state.targetBranch, widths.first), (sourceButton, state.sourceBranch, widths.second),
        ] {
            let text = WorktreePresentation.fittingBranch(
                branch, between: "Usar ", and: "", width: width - padding, font: font
            )
            if button.label.text != text { button.label.text = text }
            button.frame = CGRect(x: start, y: buttonsTop, width: width, height: measures.buttonHeight)
            start += width + gap
        }
        reviewButton.frame = CGRect(x: textX, y: buttonsTop, width: self.width(of: reviewButton), height: measures.buttonHeight)
    }

    /// Below the last line, for the bar of macOS that always shows and would cover it.
    private var sideScroller: CGFloat {
        guard NSScroller.preferredScrollerStyle == .legacy else { return 0 }
        return NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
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
            icon: counter.isResolved ? .done : .failed,
            pieces: [.init(text: counter.text, font: Fonts.control, color: counter.isResolved ? tokens.success : tokens.error)],
            spoken: counter.text
        )
    }

    var body: some View {
        ComparisonBody(
            source: state.sourceBranch, target: state.targetBranch, summary: summary, shape: model.shape, margin: model.margin,
            tokens: tokens
        ) {
            ComparisonColumns(shape: model.shape, tokens: tokens) {
                FileColumn(
                    rows: state.files.indices.map { FileColumn.Row(path: state.files[$0].path, spoken: state.spokenFile(at: $0)) },
                    total: state.totalFiles, selectedIndex: state.selectedIndex, showsFocus: model.showsFocus,
                    scrollCount: model.scrollCount, shape: model.shape, tokens: tokens
                ) { model.onSelect($0) }
            } detail: {
                if let diff = state.selectedFile?.diff {
                    DiffPane(file: diff, code: changes, reveal: nil, shape: model.shape, tokens: tokens)
                } else {
                    Spacer()
                }
            }
        }
    }
}
