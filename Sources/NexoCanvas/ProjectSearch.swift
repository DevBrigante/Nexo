import Foundation

/// One item that project search can match and open.
public struct SearchCandidate: Equatable, Hashable, Sendable {
    public enum Kind: Int, Equatable, Hashable, Sendable, Comparable {
        case worktree = 0
        case terminal = 1
        /// Anything else on the canvas.
        case element = 2
        case project = 3
        case file = 4

        public static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public enum Target: Equatable, Hashable, Sendable {
        /// A Git worktree, identified by its Git identity when known, falling back to its path.
        case worktree(String)
        /// A canvas area (including a preserved area whose folder was reused), identified by its UUID.
        case area(UUID)
        case terminal(UUID)
        case element(UUID)
        case project(UUID)
        /// Absolute path bytes distinguish disk names even when their Unicode spellings compare equal.
        case file(Data)
    }

    public var target: Target
    public var kind: Kind
    /// Primary name shown in the row, already cleaned for display.
    public var name: String
    /// Secondary searchable context, such as the worktree branch of a terminal or the folder of a project.
    public var context: String?
    /// Tie-breaking position from the source list.
    public var order: Int

    public init(target: Target, kind: Kind, name: String, context: String? = nil, order: Int = 0) {
        self.target = target
        self.kind = kind
        self.name = name
        self.context = context
        self.order = order
    }
}

/// Pure matching and ranking for the project search panel.
public enum ProjectSearch {
    /// Normalizes case, accents and canonical Unicode forms (NFC/NFD) so they never interfere with matching.
    public static func normalize(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        return text.decomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Trimmed query text, or empty when nothing meaningful was typed.
    public static func trimmed(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Filters and ranks `candidates` against `query`. Returns empty for a blank query (the caller shows recent items).
    public static func results(for query: String, in candidates: [SearchCandidate]) -> [SearchCandidate] {
        let query = Query(query)
        guard !query.isEmpty else { return [] }

        var matched: [(candidate: SearchCandidate, rank: Rank)] = []
        for candidate in candidates {
            if let rank = query.rank(name: candidate.name, context: candidate.context) {
                matched.append((candidate, rank))
            }
        }
        return matched.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.candidate.kind != rhs.candidate.kind { return lhs.candidate.kind < rhs.candidate.kind }
            return lhs.candidate.order < rhs.candidate.order
        }.map(\.candidate)
    }

    /// One preparation per query, including when the candidates arrive one at a time.
    package struct Query {
        private let terms: [String]

        package init(_ query: String) {
            terms = trimmed(query).split(whereSeparator: \.isWhitespace)
                .map { normalize(String($0)) }.filter { !$0.isEmpty }
        }

        package var isEmpty: Bool { terms.isEmpty }

        package func rank(name: String, context: String?) -> Rank? {
            match(terms: terms, name: normalize(name), context: context.map(normalize) ?? "")
        }
    }

    package struct Rank: Comparable {
        /// Worst (largest) tier across all query terms; lower is better.
        var worstTier: Int
        /// Sum of tiers across terms so multi-term name matches beat mixed name+context matches.
        var totalTier: Int
        /// Earlier match position in the primary name wins within the same tier.
        var earliestOffset: Int

        package static func < (lhs: Rank, rhs: Rank) -> Bool {
            (lhs.worstTier, lhs.totalTier, lhs.earliestOffset) < (rhs.worstTier, rhs.totalTier, rhs.earliestOffset)
        }
    }

    private static func match(terms: [String], name: String, context: String) -> Rank? {
        var worst = 0
        var total = 0
        var earliest = Int.max

        for term in terms {
            let nameMatch = termTier(term, in: name, baseTier: 0)
            let contextMatch = nameMatch != nil || context.isEmpty ? nil : termTier(term, in: context, baseTier: 4)
            guard let best = nameMatch ?? contextMatch else { return nil }
            worst = max(worst, best.tier)
            total += best.tier
            if nameMatch != nil {
                earliest = min(earliest, best.offset)
            }
        }
        return Rank(worstTier: worst, totalTier: total, earliestOffset: earliest)
    }

    /// 0: exact, 1: prefix, 2: word/segment start (after `/`, `-`, `_`, `.` or space), 3: substring.
    private static func termTier(_ term: String, in text: String, baseTier: Int) -> (tier: Int, offset: Int)? {
        guard let firstRange = text.range(of: term) else { return nil }
        if text == term { return (baseTier, 0) }
        if firstRange.lowerBound == text.startIndex { return (baseTier + 1, 0) }
        // Check if any occurrence starts right after a separator.
        var searchStart = firstRange.lowerBound
        while searchStart < text.endIndex, let range = text.range(of: term, range: searchStart..<text.endIndex) {
            let before = text.index(before: range.lowerBound)
            if isBoundary(text[before]) {
                let offset = text.distance(from: text.startIndex, to: range.lowerBound)
                return (baseTier + 2, offset)
            }
            searchStart = text.index(after: range.lowerBound)
        }
        let offset = text.distance(from: text.startIndex, to: firstRange.lowerBound)
        return (baseTier + 3, offset)
    }

    private static func isBoundary(_ character: Character) -> Bool {
        character == "/" || character == "-" || character == "_" || character == "." || character.isWhitespace
    }
}
