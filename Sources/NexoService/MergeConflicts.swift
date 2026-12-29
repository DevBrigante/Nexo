import Foundation
import NexoProtocol

/// What `merge-tree -z` says of a merge that is not clean, when each place in conflict only has to be chosen from one side.
///
/// By a list of what is known, and never of what is not: whatever else Git tells, now or in another version, is `nil`.
struct MergeConflicts {
    /// A file as a tree has it.
    struct Entry: Equatable {
        var mode: String
        var blob: String

        /// Not a link, nor a submodule.
        var isFile: Bool { ["100644", "100755"].contains(mode) }
    }

    struct File {
        var path: Data
        var kind: ConflictFile.Kind
        /// Of the base, of the target and of the source, in this order. The path is the one of the merge, and one of them may
        /// have had another.
        var stages: [Entry?]

        /// One side took it away. Git leaves the other version in the tree, whatever it is told to choose.
        var isDeletion: Bool { kind.isDeletion }
    }

    /// With the marks of Git in the files.
    let tree: String
    /// In the order of Git, that is the one of the bytes.
    let files: [File]

    init?(_ answer: Data) {
        guard answer.last == 0 else { return nil }
        let fields = answer.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard let first = fields.first else { return nil }
        tree = String(decoding: first, as: UTF8.self)
        guard GitCommand.isCommit(tree) else { return nil }
        // An empty one comes after the files, and before the messages.
        let rest = fields.dropFirst()
        guard let end = rest.firstIndex(where: \.isEmpty) else {
            guard rest.isEmpty else { return nil }
            files = []
            return
        }
        guard let stages = Self.stages(rest[..<end]), let kinds = Self.kinds(rest[(end + 1)...]),
              Set(stages.map(\.path)) == Set(kinds.keys) else { return nil }
        var files: [File] = []
        for (path, stages) in stages {
            guard let kind = Self.kind(kinds[path], stages) else { return nil }
            files.append(File(path: path, kind: kind, stages: stages))
        }
        self.files = files
    }

    /// Whether these are the ones that are left when Git chooses a side for everything that it can.
    func areDeletions(of other: MergeConflicts) -> Bool {
        let wanted = other.files.filter(\.isDeletion)
        return files.count == wanted.count && zip(files, wanted).allSatisfy {
            $0.path == $1.path && $0.kind == $1.kind && $0.stages == $1.stages
        }
    }

    /// `<mode> <object> <stage>\t<path>`, with the ones of a file together.
    private static func stages(_ fields: ArraySlice<Data>) -> [(path: Data, stages: [Entry?])]? {
        var found: [(path: Data, stages: [Entry?])] = [], paths: Set<Data> = []
        for field in fields {
            guard let tab = field.firstIndex(of: UInt8(ascii: "\t")) else { return nil }
            let parts = String(decoding: field[..<tab], as: UTF8.self).split(separator: " ").map(String.init)
            let path = Data(field[(tab + 1)...])
            guard parts.count == 3, let stage = Int(parts[2]), 1...3 ~= stage, GitCommand.isCommit(parts[1]), !path.isEmpty
            else { return nil }
            if found.last?.path != path {
                guard paths.insert(path).inserted else { return nil }
                found.append((path, [nil, nil, nil]))
            }
            let last = found.count - 1
            guard found[last].stages[stage - 1] == nil else { return nil }
            found[last].stages[stage - 1] = Entry(mode: parts[0], blob: parts[1])
        }
        return found
    }

    private enum Reason { case contents, deletion }

    /// `<number of paths>`, the paths, the kind in words that do not change between versions, and the message for a person.
    private static func kinds(_ fields: ArraySlice<Data>) -> [Data: Reason]? {
        var found: [Data: Reason] = [:], fields = fields
        while let first = fields.popFirst() {
            guard let count = Int(String(decoding: first, as: UTF8.self)), count > 0, fields.count >= count + 2 else { return nil }
            let paths = fields.prefix(count), kind = String(decoding: fields.dropFirst(count).first ?? Data(), as: UTF8.self)
            fields = fields.dropFirst(count + 2)
            let reason: Reason
            switch kind {
            case "Auto-merging": continue
            case "CONFLICT (contents)": reason = .contents
            case "CONFLICT (modify/delete)": reason = .deletion
            default: return nil
            }
            // Two reasons for the same file are not a choice between two texts.
            guard count == 1, let path = paths.first, found.updateValue(reason, forKey: Data(path)) == nil else { return nil }
        }
        return found
    }

    /// Only when the versions that there are say the same as the message.
    private static func kind(_ reason: Reason?, _ stages: [Entry?]) -> ConflictFile.Kind? {
        guard stages.allSatisfy({ $0?.isFile != false }) else { return nil }
        let base = stages[0]
        switch (reason, stages[1], stages[2]) {
        case (.contents, let target?, let source?):
            // Whether it can be run is in conflict too when both sides changed it, or when nobody says how it was.
            guard target.mode == source.mode || base.map({ [target.mode, source.mode].contains($0.mode) }) == true else { return nil }
            return base == nil ? .addedInBoth : .contents
        case (.deletion, _?, nil): return base == nil ? nil : .deletedInSource
        case (.deletion, nil, _?): return base == nil ? nil : .deletedInTarget
        default: return nil
        }
    }
}
