import AppKit
import NexoProtocol
import SwiftUI

// What the comparison of two branches and the resolution of its conflicts have in common.

/// SwiftUI supplies the available width. TextLabel places the baseline inside the design's line box.
struct DiffLabel: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: ColorValue
    let height: CGFloat
    var centered = false
    var truncation: NSLineBreakMode = .byTruncatingMiddle

    final class Box: NSView {
        let label: TextLabel

        init(_ label: TextLabel) {
            self.label = label
            super.init(frame: .zero)
            addSubview(label)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            label.place(x: 0, midY: bounds.midY, width: bounds.width, isExact: true)
        }
    }

    func makeNSView(context: Context) -> Box {
        Box(TextLabel(text, font: font, color: color.ns, centered: centered, truncation: truncation))
    }

    func updateNSView(_ box: Box, context: Context) {
        box.label.text = text
        box.label.color = color.ns
        box.needsLayout = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView box: Box, context: Context) -> CGSize? {
        let width = box.label.naturalWidth
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }
}

/// `DestinationNote` in the width there is, in one line or two. The one that says why nothing can be integrated is a warning.
final class DestinationNoteView: NSView {
    var note: DestinationNote? { didSet { if note != oldValue { showColors() } } }
    var theme: Theme { didSet { showColors() } }
    let lines: [TextLabel]

    init(theme: Theme) {
        self.theme = theme
        lines = (0..<2).map { _ in TextLabel(font: Fonts.worktreeLabel(.regular), color: Tokens.of(theme).secondary.ns) }
        super.init(frame: .zero)
        lines.forEach(addSubview)
        // The first one says it all.
        lines[1].setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var font: NSFont { lines[0].font }
    private var isWarning: Bool { note?.status == .dirty }
    private var color: ColorValue { isWarning ? Tokens.of(theme).warning : Tokens.of(theme).secondary }
    /// Before the text, for the icon of the warning.
    private var textX: CGFloat { isWarning ? Metrics.Diff.noteIcon + Metrics.Diff.noteIconGap : 0 }

    private func showColors() {
        lines.forEach { $0.color = color.ns }
        needsLayout = true
        needsDisplay = true
    }

    private func texts(width: CGFloat) -> [String] { note?.lines(width: max(0, width - textX), font: font) ?? [] }

    func height(forWidth width: CGFloat) -> CGFloat { CGFloat(texts(width: width).count) * Metrics.Diff.noteHeight }

    override func draw(_ dirtyRect: NSRect) {
        guard isWarning else { return }
        let side = Metrics.Diff.noteIcon
        WorktreeIcon.warning.draw(
            in: CGRect(x: 0, y: (Metrics.Diff.noteHeight - side) / 2, width: side, height: side), color: color.ns
        )
    }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = Metrics.Diff.noteHeight, texts = texts(width: bounds.width), x = textX
        lines[0].accessibleText = note?.whole
        for (index, label) in lines.enumerated() {
            label.isHidden = index >= texts.count
            label.text = index < texts.count ? texts[index] : ""
            label.place(x: x, midY: height / 2 + height * CGFloat(index), width: max(0, bounds.width - x), isExact: true)
        }
    }
}

/// A card about what is different between two branches. The title, the branches, what there is to see of them, and the buttons,
/// with a note beside them or, in a narrow window, above them.
class ComparisonCardView: WorktreeCardView {
    let note = DestinationNoteView(theme: .light)
    var shape: Metrics.Diff.Shape { measures == .compact ? .compact : .regular }

    func show(_ note: DestinationNote?) {
        if note != nil, self.note.superview == nil { card.addSubview(self.note) }
        self.note.note = note
        self.note.isHidden = note == nil
    }

    func showNoteColor() { note.theme = tokens.theme }

    /// Places the card, the buttons and the note. Returns where what is below the branches goes.
    func placeComparison(_ buttons: [ActionButton]) -> CGRect {
        typealias D = Metrics.Diff
        let measures = measures, margin = measures.margin, shape = shape
        let width = min(D.size.width, roomWidth)
        let size = CGSize(width: width, height: min(D.size.height, roomHeight(forWidth: width)))
        placeCard(size)
        let buttonsTop = size.height - margin - measures.buttonHeight
        placeButtons(buttons, y: buttonsTop)
        var end = buttonsTop - shape.columnsBottom
        if note.note != nil {
            let isBeside = size.width >= D.noteBesideWidth
            let edge = isBeside ? (buttons.first?.frame.minX ?? size.width) - D.noteGap : size.width - margin
            let width = max(0, edge - margin), height = note.height(forWidth: width)
            let y = isBeside ? buttonsTop + ((measures.buttonHeight - height) / 2).rounded(.down) : end - height
            note.frame = CGRect(x: margin, y: y, width: width, height: height)
            if !isBeside { end = y - D.noteAbove }
        }
        return CGRect(x: margin, y: shape.columnsTop, width: size.width - margin * 2, height: max(0, end - shape.columnsTop))
    }

    /// From the branches to the end of what is below them, for the part of the card that is of SwiftUI.
    func body(of columns: CGRect) -> CGRect {
        let top = shape.branchMiddle - Metrics.Diff.branchHeight / 2
        return CGRect(x: 0, y: top, width: card.bounds.width, height: columns.maxY - top)
    }
}

/// What is on the right of the branches.
struct ComparisonSummary {
    struct Piece {
        let text: String
        let font: NSFont
        let color: ColorValue
    }

    var icon: Icon?
    let pieces: [Piece]
    let spoken: String
}

/// The two branches, and what there is to show of them.
struct ComparisonBody<Content: View>: View {
    private typealias D = Metrics.Diff
    let source: String
    let target: String
    let summary: ComparisonSummary?
    let shape: Metrics.Diff.Shape
    /// To each side.
    let margin: CGFloat
    let tokens: Tokens
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: shape.columnsTop - shape.branchMiddle - D.branchHeight / 2) {
            branchHeader
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var branchHeader: some View {
        HStack(spacing: 0) {
            HStack(spacing: D.branchGap) {
                DiffLabel(text: source, font: Fonts.strongControl, color: tokens.text, height: D.branchHeight)
                SwiftUIIcon(icon: .arrow, size: D.branchArrow, color: tokens.blue)
                DiffLabel(text: target, font: Fonts.strongControl, color: tokens.text, height: D.branchHeight)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(source) para \(target)")

            Spacer(minLength: D.summaryGap)

            if let summary {
                HStack(spacing: D.countGap) {
                    if let icon = summary.icon, let color = summary.pieces.first?.color {
                        SwiftUIIcon(icon: icon, size: D.summaryIcon, color: color)
                            .padding(.trailing, D.summaryIconGap - D.countGap)
                    }
                    ForEach(summary.pieces.indices, id: \.self) { index in
                        let piece = summary.pieces[index]
                        DiffLabel(text: piece.text, font: piece.font, color: piece.color, height: D.branchHeight)
                    }
                }
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(summary.spoken)
            }
        }
        .frame(height: D.branchHeight)
    }
}

/// An icon and two lines, in the middle of where the changes would be.
struct CenteredState<Extra: View>: View {
    enum Mark {
        case icon(Icon)
        case file
        /// The person has to put something right.
        case warning
    }

    /// The place it has.
    enum Room {
        case card(Metrics.Diff.Shape)
        /// In what is beside the files, or in a low window.
        case pane
        /// A card of its own, where the second text may take more lines.
        case smallCard
    }

    private typealias D = Metrics.Diff
    let mark: Mark
    let title: String
    let subtitle: String
    let room: Room
    let tokens: Tokens
    @ViewBuilder let extra: () -> Extra

    private var isSmall: Bool { if case .card = room { false } else { true } }
    /// What there is above it, unless there is less room.
    private var top: CGFloat {
        switch room {
        case .card(let shape): shape.stateTop
        case .pane: .infinity
        case .smallCard: D.problemTop
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0).frame(maxHeight: top)
            icon
            DiffLabel(
                text: title, font: isSmall ? Fonts.smallComparisonState : Fonts.comparisonState, color: tokens.text,
                height: isSmall ? D.smallStateTitleHeight : D.stateTitleHeight, centered: true
            )
            .padding(.top, isSmall ? D.smallStateIconToTitle : D.stateIconToTitle)
            second.padding(.top, isSmall ? D.smallStateTitleToSubtitle : D.stateTitleToSubtitle)
            extra()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var icon: some View {
        let side = isSmall ? D.smallStateIcon : D.stateIcon
        switch mark {
        case .icon(let icon): SwiftUIIcon(icon: icon, size: side, color: tokens.secondary)
        case .file: WorktreeIconView(icon: .file, size: side, color: tokens.secondary)
        case .warning: WorktreeIconView(icon: .warning, size: side, color: tokens.warning)
        }
    }

    @ViewBuilder
    private var second: some View {
        if case .smallCard = room {
            CenteredText(text: subtitle, color: tokens.secondary)
        } else {
            DiffLabel(
                text: subtitle, font: Fonts.body, color: tokens.secondary, height: D.stateSubtitleHeight, centered: true
            )
        }
    }
}

/// A text in the middle, in as many lines as it takes.
struct CenteredText: NSViewRepresentable {
    let text: String
    let color: ColorValue

    static func label(_ text: String, color: NSColor) -> TextLabel {
        let label = TextLabel(text, font: Fonts.body, color: color, lines: Metrics.Diff.problemLines, centered: true)
        label.linePitch = Metrics.Diff.stateLinePitch
        return label
    }

    static func height(of label: TextLabel, width: CGFloat) -> CGFloat {
        CGFloat(label.lineCount(forWidth: width)) * Metrics.Diff.stateLinePitch
    }

    func makeNSView(context: Context) -> TextLabel { Self.label(text, color: color.ns) }

    func updateNSView(_ label: TextLabel, context: Context) {
        if label.text != text { label.text = text }
        label.color = color.ns
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView label: TextLabel, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? label.naturalWidth
        return CGSize(width: width, height: Self.height(of: label, width: width))
    }
}

/// The files on the left, and the one that is selected on the right.
struct ComparisonColumns<Files: View, Detail: View>: View {
    private typealias D = Metrics.Diff
    let shape: Metrics.Diff.Shape
    let tokens: Tokens
    @ViewBuilder let files: () -> Files
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: shape.columnGap) {
                files()
                    .frame(width: D.sidebarWidth(in: proxy.size.width))
                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .surface(.field, radius: D.codeRadius, theme: tokens.theme)
            }
        }
    }
}

struct FileColumn: View {
    struct Row {
        let path: String
        let spoken: String
    }

    /// The selection, and how many times it had to come into view.
    private struct Place: Equatable {
        let count, index: Int
    }

    private typealias D = Metrics.Diff
    let rows: [Row]
    /// Of the comparison, which may have more than it shows.
    let total: Int
    let selectedIndex: Int
    let showsFocus: Bool
    /// Changes when the selection has to come into view.
    let scrollCount: Int
    let shape: Metrics.Diff.Shape
    let tokens: Tokens
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DiffLabel(text: "Arquivos", font: Fonts.strongCaption, color: tokens.secondary, height: shape.pathMiddle * 2)
                .padding(.leading, D.filesTitleInset)
                .frame(height: shape.codeTop - D.fileRing, alignment: .top)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Arquivos")
                .accessibilityAddTraits(.isHeader)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            FileRow(
                                path: row.path, isSelected: index == selectedIndex, showsFocus: showsFocus, tokens: tokens
                            ) { onSelect(index) }
                            .accessibilityLabel(row.spoken)
                            .id(index)
                        }
                        if rows.count < total {
                            Text("Mostrando \(rows.count) de \(total) arquivos.")
                                .font(Fonts.caption.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .padding(.horizontal, D.fileRowTextInset)
                                .padding(.vertical, D.truncationTop)
                        }
                    }
                    .padding(D.fileRing)
                }
                .scrollIndicators(.automatic)
                .fadedEnd(tokens.dialogBackground, height: Metrics.WorktreeCard.fade)
                .onChange(of: Place(count: scrollCount, index: selectedIndex)) { before, now in
                    guard now.count != before.count else { return }
                    proxy.scrollTo(ListMove.target(from: before.index, to: now.index, in: Array(rows.indices)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, -D.fileRing)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct FileRow: View {
    private typealias D = Metrics.Diff
    let path: String
    let isSelected: Bool
    let showsFocus: Bool
    let tokens: Tokens
    let action: () -> Void
    @State private var isHovered = false

    private var background: Color {
        if isSelected { return tokens.diffActiveRow.swiftUI }
        guard isHovered, let highlight = Surface.pointer(.hovered, tokens.theme) else { return .noFill }
        return highlight.swiftUI
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: D.fileIconGap) {
                WorktreeIconView(icon: .code, size: D.fileIcon, color: isSelected ? tokens.blue : tokens.secondary)
                Text(path)
                    .font(Fonts.control.swiftUI)
                    .foregroundStyle((isSelected ? tokens.text : tokens.secondary).swiftUI)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, D.fileRowTextInset)
            .frame(maxWidth: .infinity, minHeight: D.fileRowHeight, maxHeight: D.fileRowHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: D.fileRowRadius).fill(background))
            .contentShape(Rectangle())
        }
        .buttonStyle(.clickable)
        .onHover { isHovered = $0 }
        .focusOutline(isSelected && showsFocus, radius: D.fileRowRadius, tokens: tokens)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// What changed in one file.
struct DiffPane: View {
    /// "Ver arquivo", for a file that has no text to show.
    struct Reveal {
        let isAvailable: Bool
        let showsFocus: Bool
        let action: () -> Void
    }

    private typealias D = Metrics.Diff
    let file: DiffFile?
    /// Has the changes of `file`.
    let code: CodeLinesView
    /// `nil` for no button.
    let reveal: Reveal?
    let shape: Metrics.Diff.Shape
    let tokens: Tokens

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let file {
                if file.kind == .binary || file.kind == .tooLarge {
                    let subtitle = file.kind == .binary
                        ? "A comparação em texto não está disponível."
                        : "Arquivo grande demais para exibir na tela."
                    CenteredState(
                        mark: .file,
                        title: WorktreePresentation.binaryTitle(
                            path: file.path, oldBytes: file.oldBytes, newBytes: file.newBytes
                        ),
                        subtitle: subtitle, room: .pane, tokens: tokens
                    ) {
                        if file.change != .deleted, let reveal {
                            SmallWorktreeButton(title: "Ver arquivo", tokens: tokens, action: reveal.action)
                                .disabled(!reveal.isAvailable)
                                .focusOutline(
                                    reveal.isAvailable && reveal.showsFocus, radius: Metrics.Button.smallHeight / 2,
                                    gap: Metrics.Button.ringGap, tokens: tokens
                                )
                                .padding(.top, D.stateSubtitleToAction)
                        }
                    }
                    .padding(.horizontal, D.codeTextInset)
                } else {
                    DiffLabel(text: file.path, font: Fonts.comparedPath, color: tokens.secondary, height: shape.pathMiddle * 2)
                        .padding(.horizontal, D.codeTextInset)
                        .frame(height: shape.codeTop, alignment: .top)
                        .accessibilityLabel(file.path)

                    Group {
                        if file.hunks.isEmpty { emptyFile(file) } else { CodeSpace(lines: code) }
                    }
                    .padding(.bottom, shape.codeBottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func emptyFile(_ file: DiffFile) -> some View {
        let text = if file.isTruncated {
            "Conteúdo truncado por limite de tamanho."
        } else if file.change == .added {
            "Arquivo vazio adicionado."
        } else if file.change == .deleted {
            "Arquivo vazio removido."
        } else {
            "Alteração apenas de permissão ou metadados."
        }
        return Text(text)
            .font(Fonts.body.swiftUI)
            .foregroundStyle(tokens.secondary.swiftUI)
            .padding(.horizontal, D.codeTextInset)
            .padding(.top, D.truncationTop)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Where the lines of the card are. They belong to the card, and this only gives them their place.
private struct CodeSpace: NSViewRepresentable {
    let lines: CodeLinesView

    final class Box: NSView {
        func take(_ lines: CodeLinesView) {
            if lines.superview !== self { addSubview(lines) }
            needsLayout = true
        }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            for case let lines as CodeLinesView in subviews {
                lines.frame = bounds
                lines.fit()
            }
        }
    }

    func makeNSView(context: Context) -> Box {
        let box = Box(frame: .zero)
        box.take(lines)
        return box
    }

    func updateNSView(_ box: Box, context: Context) { box.take(lines) }
}

/// A line of code, and what it is to the person.
struct CodeRow {
    enum Style {
        case hunk, context, added, removed
        /// Not in the file.
        case note
        /// Of what a choice gives: what came with it, what is there either way, and a `note`.
        case chosen, kept, keptNote
    }

    let style: Style
    let text: String
    /// Says what the lines below it are.
    var isHeading = false
    /// `text` starts with the sign that Git gave it, and with a space when it has none.
    var isOfGit = false

    /// What changed in a file, as Git says it.
    static func rows(of file: DiffFile) -> [CodeRow] {
        var rows: [CodeRow] = []
        for hunk in file.hunks {
            rows.append(CodeRow(style: .hunk, text: hunk.header))
            for line in hunk.lines {
                let style: Style = switch line.kind {
                case .context: .context
                case .added: .added
                case .removed: .removed
                case .note: .note
                }
                rows.append(CodeRow(style: style, text: line.text, isOfGit: true))
            }
        }
        if file.isTruncated, !rows.isEmpty { rows.append(CodeRow(style: .note, text: ConflictPage.cutNote)) }
        return rows
    }

    /// In the color of what came in or went out, so that the background is not the only sign. This is the one that `text` has.
    var ownSign: String? {
        guard isOfGit, [.added, .removed].contains(style), let first = text.first, text.hasPrefix("+") || text.hasPrefix("-") else {
            return nil
        }
        return String(first)
    }

    /// The same, before a `text` without it.
    var sign: String? {
        guard !isOfGit else { return nil }
        return switch style {
        case .added, .chosen: "+"
        case .removed: WorktreePresentation.minusSign
        case .hunk, .context, .note, .kept, .keptNote: nil
        }
    }

    /// It starts after the place of the sign.
    var isAfterSign: Bool {
        guard !isOfGit else { return false }
        return switch style {
        case .context: !isHeading
        case .added, .removed, .chosen, .kept: true
        case .hunk, .note, .keptNote: false
        }
    }

    func signColor(_ tokens: Tokens) -> ColorValue { style == .removed ? tokens.error : tokens.success }

    func foreground(_ tokens: Tokens) -> ColorValue {
        switch style {
        case .context, .added, .removed, .chosen, .kept: tokens.text
        case .hunk, .note, .keptNote: tokens.secondary
        }
    }

    func background(_ tokens: Tokens) -> ColorValue {
        switch style {
        case .hunk, .context, .note: tokens.diffContextBackground
        case .added: tokens.diffAddedBackground
        case .removed: tokens.diffRemovedBackground
        case .chosen: tokens.previewChosenBackground
        case .kept, .keptNote: tokens.previewKeptBackground
        }
    }
}
