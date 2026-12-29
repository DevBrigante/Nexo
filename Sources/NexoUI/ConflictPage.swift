import NexoProtocol

/// The lines of a file in conflict: the two versions of each place, or the whole file that a choice gives.
struct ConflictPage {
    private(set) var rows: [CodeRow] = []
    /// Where the first place in conflict is.
    private(set) var firstConflict = 0
    /// Of the longest line, in letters of the same width.
    private(set) var columns = 0

    /// As the comparison cuts them. What is written never comes from here.
    static let maxLineLength = 4096
    /// As Git says it, and as the comparison shows it.
    static let noNewline = "\\ No newline at end of file"
    static let cutNote = "Alterações truncadas por limite de tamanho."

    /// Both versions, each one below the name of its branch, with an empty line between them.
    init(_ text: ConflictText, of kind: ConflictFile.Kind, target: String, source: String) {
        var places: [(target: [String], source: [String])] = []
        for case .conflict(let target, let source) in text.segments { places.append((target, source)) }
        // What is after the last place is the same in both, and is not here.
        let endsInConflict = if case .conflict? = text.segments.last { true } else { false }
        let showsEnd = endsInConflict || text.targetEndsWithoutNewline != text.sourceEndsWithoutNewline
        var isCut = false
        for (index, place) in places.enumerated() {
            if index > 0 { add("", .context) }
            let isLast = index == places.count - 1
            for (branch, lines, style, isDeleted, isOpen) in [
                (target, place.target, .removed, kind == .deletedInTarget, text.targetEndsWithoutNewline),
                (source, place.source, .added, kind == .deletedInSource, text.sourceEndsWithoutNewline),
            ] as [(String, [String], CodeRow.Style, Bool, Bool)] {
                if style == .added { add("", .context) }
                add(branch, .context)
                if isDeleted { add("Arquivo removido", .note) } else { isCut = add(lines, style) || isCut }
                if isLast, showsEnd, isOpen { add(Self.noNewline, .note) }
            }
        }
        if isCut { add(Self.cutNote, .note) }
    }

    /// What the file is with `side` in every place in conflict.
    init(_ text: ConflictText, of kind: ConflictFile.Kind, choosing side: ConflictChoice.Side) {
        guard kind != (side == .target ? .deletedInTarget : .deletedInSource) else {
            add("O arquivo será removido.", .keptNote)
            return
        }
        var isCut = false, hasConflict = false
        for segment in text.segments {
            switch segment {
            case .common(let lines): isCut = add(lines, .kept) || isCut
            case .conflict(let target, let source):
                if !hasConflict { firstConflict = rows.count }
                hasConflict = true
                isCut = add(side == .target ? target : source, .chosen) || isCut
            }
        }
        if side == .target ? text.targetEndsWithoutNewline : text.sourceEndsWithoutNewline { add(Self.noNewline, .keptNote) }
        if isCut { add(Self.cutNote, .keptNote) }
    }

    private mutating func add(_ text: String, _ style: CodeRow.Style) {
        rows.append(CodeRow(style: style, text: text))
        columns = max(columns, Self.columns(of: text))
    }

    /// Returns whether one of them was too long.
    private mutating func add(_ lines: [String], _ style: CodeRow.Style) -> Bool {
        var isCut = false
        for line in lines {
            // No line has more letters than bytes.
            let isLong = line.utf8.count > Self.maxLineLength && line.count > Self.maxLineLength
            add(isLong ? line.prefix(Self.maxLineLength) + "…" : line, style)
            isCut = isCut || isLong
        }
        return isCut
    }

    /// At the most: what comes after the first two thousand code points may be twice as wide.
    private static func columns(of text: String) -> Int {
        var count = 0
        for byte in text.utf8 where byte & 0xC0 != 0x80 { count += byte < 0xE0 ? 1 : 2 }
        return count
    }
}
