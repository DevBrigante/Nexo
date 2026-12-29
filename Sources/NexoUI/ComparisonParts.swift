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

/// `DestinationNote` in the width there is, in one line or two.
private struct DestinationNoteLabel: NSViewRepresentable {
    let note: DestinationNote
    let color: ColorValue

    final class Box: NSView {
        var note: DestinationNote { didSet { needsLayout = true } }
        let lines: [TextLabel]

        init(_ note: DestinationNote, color: NSColor) {
            self.note = note
            lines = (0..<2).map { _ in TextLabel(font: Fonts.secondaryText, color: color) }
            super.init(frame: .zero)
            lines.forEach(addSubview)
            // The first one says it all.
            lines[1].setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            let height = Metrics.Diff.noteHeight, texts = note.lines(width: bounds.width, font: Fonts.secondaryText)
            lines[0].accessibleText = note.whole
            for (index, label) in lines.enumerated() {
                label.isHidden = index >= texts.count
                label.text = index < texts.count ? texts[index] : ""
                label.place(x: 0, midY: height / 2 + height * CGFloat(index), width: bounds.width, isExact: true)
            }
        }
    }

    func makeNSView(context: Context) -> Box { Box(note, color: color.ns) }

    func updateNSView(_ box: Box, context: Context) {
        box.note = note
        box.lines.forEach { $0.color = color.ns }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView box: Box, context: Context) -> CGSize? {
        // Without a width to fit in, all of it in one line.
        let whole = TextLabel(note.whole, font: Fonts.secondaryText, color: color.ns).naturalWidth
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? whole
        return CGSize(width: width, height: Metrics.Diff.noteHeight * CGFloat(box.lines.count))
    }
}

/// What is on the right of the branches.
struct ComparisonSummary {
    let text: String
    let spoken: String
    let color: ColorValue
}

/// The two branches, and what there is to show of them.
struct ComparisonBody<Content: View>: View {
    private typealias D = Metrics.Diff
    let source: String
    let target: String
    let summary: ComparisonSummary?
    let tokens: Tokens
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            branchHeader
            PanelDivider(color: tokens.frameBorder)
                .padding(.leading, D.sectionLineX)
                .padding(.trailing, D.sectionLineRight)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tokens.dialogBackground.swiftUI)
    }

    private var branchHeader: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                DiffLabel(text: source, font: Fonts.diffBranches, color: tokens.text, height: D.branchArrow)
                SwiftUIIcon(icon: .arrow, size: D.branchArrow, color: tokens.secondary)
                    .padding(.leading, D.branchArrowGap)
                    .padding(.trailing, D.targetGap)
                DiffLabel(text: target, font: Fonts.diffBranches, color: tokens.text, height: D.branchArrow)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(source) para \(target)")

            Spacer(minLength: D.summaryGap)

            if let summary {
                DiffLabel(text: summary.text, font: Fonts.diffSummary, color: summary.color, height: D.branchArrow)
                    .frame(minWidth: D.summaryWidth, alignment: .leading)
                    .fixedSize()
                    .accessibilityLabel(summary.spoken)
            }
        }
        .padding(.leading, D.branchX)
        .padding(.trailing, D.summaryRight)
        .padding(.top, D.branchMidY - Metrics.Dialog.header - Metrics.border - D.branchArrow / 2)
        .frame(height: D.branchBarHeight, alignment: .top)
    }
}

/// An icon and two lines, in the middle of where the changes would be.
struct CenteredState<Extra: View>: View {
    private typealias D = Metrics.Diff
    let icon: Icon
    let title: String
    let subtitle: String
    let tokens: Tokens
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        GeometryReader { proxy in
            let fullHeight = D.size.height - D.bottomDividerFromBottom - D.topDividerY - Metrics.border
            let top = max(0, D.stateTop - (fullHeight - proxy.size.height) / 2)
            VStack(spacing: 0) {
                SwiftUIIcon(icon: icon, size: D.stateIcon, color: tokens.secondary)
                    .offset(x: D.stateIconOffset)
                DiffLabel(
                    text: title, font: Fonts.diffStateTitle, color: tokens.text,
                    height: D.stateTitleHeight, centered: true
                )
                .padding(.top, D.stateIconToTitle)
                DiffLabel(
                    text: subtitle, font: Fonts.secondaryText, color: tokens.secondary,
                    height: D.stateSubtitleHeight, centered: true
                )
                .padding(.top, D.stateTitleToSubtitle)
                extra()
            }
            .frame(maxWidth: .infinity)
            .padding(.leading, D.sectionLineX)
            .padding(.trailing, D.sectionLineRight)
            .padding(.top, top)
        }
    }
}

/// The files on the left, and the one that is selected on the right.
struct ComparisonColumns<Files: View, Detail: View>: View {
    private typealias D = Metrics.Diff
    let tokens: Tokens
    @ViewBuilder let files: () -> Files
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                files()
                    .frame(width: D.sidebarWidth(in: proxy.size.width))
                PanelDivider(color: tokens.frameBorder, vertical: true)
                    .padding(.bottom, D.sidebarLineBottom)
                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct FileColumn: View {
    struct Row {
        let path: String
        let spoken: String
    }

    private typealias D = Metrics.Diff
    let rows: [Row]
    /// Of the comparison, which may have more than it shows.
    let total: Int
    let selectedIndex: Int
    let showsFocus: Bool
    /// Changes when the selection has to come into view.
    let scrollCount: Int
    let tokens: Tokens
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Arquivos")
                .font(Fonts.sectionHeader.swiftUI)
                .foregroundStyle(tokens.secondary.swiftUI)
                .padding(.leading, D.filesTitleLeading)
                .padding(.top, D.filesTitleTop)
                .padding(.bottom, D.filesTitleBottom)
                .accessibilityAddTraits(.isHeader)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: D.fileRowSpacing) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            let isSelected = index == selectedIndex
                            Button {
                                onSelect(index)
                            } label: {
                                Text(row.path)
                                    .font(Fonts.diffFile.swiftUI)
                                    .foregroundStyle((isSelected ? tokens.blue : tokens.text).swiftUI)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, D.fileRowTextInset)
                                    .frame(maxWidth: .infinity, minHeight: D.fileRowHeight, maxHeight: D.fileRowHeight, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: D.fileRowRadius)
                                            .fill((isSelected ? tokens.diffActiveRow : tokens.dialogBackground).swiftUI)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.clickable)
                            .focusOutline(isSelected && showsFocus, radius: D.fileRowRadius, tokens: tokens)
                            .accessibilityLabel(row.spoken)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(index)
                        }
                        if rows.count < total {
                            Text("Mostrando \(rows.count) de \(total) arquivos.")
                                .font(Fonts.rowSubtitle.swiftUI)
                                .foregroundStyle(tokens.secondary.swiftUI)
                                .padding(.horizontal, D.fileRowTextInset)
                                .padding(.top, D.truncationTop)
                        }
                    }
                    .padding(.leading, D.fileRowLeading)
                    .padding(.trailing, D.fileRowTrailing)
                    .padding(.bottom, D.filesBottomPadding)
                }
                .scrollIndicators(.automatic)
                .onChange(of: scrollCount) { _, _ in
                    proxy.scrollTo(selectedIndex)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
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
    let note: DestinationNote
    /// `nil` for no button.
    let reveal: Reveal?
    let tokens: Tokens

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let file {
                if file.kind == .binary || file.kind == .tooLarge {
                    let subtitle = file.kind == .binary
                        ? "A comparação em texto não está disponível."
                        : "Arquivo grande demais para exibir na tela."
                    CenteredState(
                        icon: .folder,
                        title: WorktreePresentation.binaryTitle(
                            path: file.path, oldBytes: file.oldBytes, newBytes: file.newBytes
                        ),
                        subtitle: subtitle, tokens: tokens
                    ) {
                        if file.change != .deleted, let reveal {
                            SwiftUIButton(
                                title: "Ver arquivo",
                                style: reveal.isAvailable ? .normal : .unavailable,
                                tokens: tokens,
                                width: D.actionWidth, action: reveal.action
                            )
                            .focusOutline(
                                reveal.isAvailable && reveal.showsFocus,
                                radius: Metrics.Dialog.buttonRadius, tokens: tokens
                            )
                            .padding(.top, D.stateSubtitleToAction)
                        }
                    }
                } else {
                    Text(file.path)
                        .font(Fonts.diffCode.swiftUI)
                        .foregroundStyle(tokens.text.swiftUI)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(height: D.contentHeaderHeight)
                        .padding(.leading, D.contentLeading + D.contentHeaderLeading)
                        .padding(.trailing, D.contentTrailing)
                        .padding(.top, D.contentHeaderTop)
                        .padding(.bottom, D.contentHeaderBottom)
                        .accessibilityLabel(file.path)

                    GeometryReader { proxy in
                        diffLinesView(for: file, width: max(0, proxy.size.width - D.contentLeading - D.contentTrailing))
                    }
                }
            }
            noteLine
        }
    }

    /// Every line is at least as wide as what is in view, which is `width`.
    private func diffLinesView(for file: DiffFile, width: CGFloat) -> some View {
        let rows = Self.rows(for: file)
        return ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if rows.isEmpty {
                    let emptyText: String = if file.isTruncated {
                        "Conteúdo truncado por limite de tamanho."
                    } else if file.change == .added {
                        "Arquivo vazio adicionado."
                    } else if file.change == .deleted {
                        "Arquivo vazio removido."
                    } else {
                        "Alteração apenas de permissão ou metadados."
                    }
                    Text(emptyText)
                        .font(Fonts.secondaryText.swiftUI)
                        .foregroundStyle(tokens.secondary.swiftUI)
                        .padding(.horizontal, D.codeTextInset)
                        .padding(.top, D.truncationTop)
                } else {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        Text(row.text)
                            .font(Fonts.diffCode.swiftUI)
                            .foregroundStyle(row.foreground(tokens).swiftUI)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .offset(y: D.codeTextOffset)
                            .padding(.horizontal, D.codeTextInset)
                            .frame(
                                minWidth: width, maxWidth: .infinity,
                                minHeight: D.codeLineHeight, maxHeight: D.codeLineHeight, alignment: .leading
                            )
                            .background(row.background(tokens).swiftUI)
                    }
                    if file.isTruncated {
                        Text("Alterações truncadas por limite de tamanho.")
                            .font(Fonts.rowSubtitle.swiftUI)
                            .foregroundStyle(tokens.secondary.swiftUI)
                            .padding(.horizontal, D.codeTextInset)
                            .padding(.vertical, D.truncationTop)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        // With two directions to scroll, a short file would be in the middle.
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .padding(.leading, D.contentLeading)
        .padding(.trailing, D.contentTrailing)
    }

    private var noteLine: some View {
        // The second line has its place below the first, which never moves.
        DestinationNoteLabel(note: note, color: tokens.secondary)
            .padding(.leading, D.contentLeading + D.contentHeaderLeading)
            .padding(.trailing, D.contentTrailing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, D.noteToDivider - D.noteHeight / 2 - D.noteHeight)
            .accessibilityLabel(note.whole)
    }

    private static func rows(for file: DiffFile) -> [CodeRow] {
        var result: [CodeRow] = []
        for hunk in file.hunks {
            result.append(CodeRow(style: .hunk, text: hunk.header))
            for line in hunk.lines {
                let style: CodeRow.Style = switch line.kind {
                case .context: .context
                case .added: .added
                case .removed: .removed
                case .note: .note
                }
                result.append(CodeRow(style: style, text: line.text))
            }
        }
        return result
    }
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

    func foreground(_ tokens: Tokens) -> ColorValue {
        switch style {
        case .hunk, .context, .chosen, .kept: tokens.text
        case .added: tokens.success
        case .removed: tokens.error
        case .note, .keptNote: tokens.secondary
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
