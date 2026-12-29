import Foundation

/// What the settings of a repository say about a merge, besides the programs of `GitPrograms`. From the same answer.
struct IntegrationSettings: Equatable {
    /// Some name has a merge driver that is a program. Which files use it, only Git tells.
    var hasMergeDriver = false
    /// Every file without a driver of its own would go to a program.
    var hasDefaultDriver = false
    /// Commits have to be signed.
    var signsCommits = false
    /// Only a branch with a signature may be merged.
    var verifiesSignatures = false
    /// The worktree does not have to have every file.
    var isSparse = false

    private static let builtInDrivers = ["text", "binary", "union"]

    /// `GitPrograms` has already refused an answer that is not whole. `target` may have options of its own for every merge.
    init(_ answer: Data, target: String) {
        var options = ""
        let fields = answer.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        for i in stride(from: 0, to: fields.count - 1, by: 2) {
            // What `GitCommand` itself says is not of the person nor of the repository.
            guard !fields[i].elementsEqual("command".utf8) else { continue }
            let parts = fields[i + 1].split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
            // Git writes the section and the variable in small letters. What is between them may be anything.
            let key = String(decoding: parts[0], as: UTF8.self).lowercased()
            let value = parts.count > 1 ? String(decoding: parts[1], as: UTF8.self) : nil
            switch key {
            // The last one counts: the settings of a repository may turn off what the person has for all of them.
            case "commit.gpgsign": signsCommits = Self.isYes(value)
            case "merge.verifysignatures": verifiesSignatures = Self.isYes(value)
            case "core.sparsecheckout": isSparse = Self.isYes(value)
            case "branch.\(target).mergeoptions".lowercased(): options = value ?? ""
            case "merge.default": hasDefaultDriver = !Self.builtInDrivers.contains(value ?? "")
            default: if key.hasPrefix("merge."), key.hasSuffix(".driver") { hasMergeDriver = true }
            }
        }
        // The merge goes without any of them, but a signature is a demand.
        let words = options.split(separator: " ")
        if words.contains("--verify-signatures") { verifiesSignatures = true }
        if words.contains(where: { $0.hasPrefix("-S") || $0.hasPrefix("--gpg-sign") }) { signsCommits = true }
    }

    /// Without a value it is a yes, and so is what is not clearly a no.
    private static func isYes(_ value: String?) -> Bool {
        guard let value = value?.lowercased() else { return true }
        return !["", "false", "no", "off", "0"].contains(value)
    }

    /// The files whose driver is not one of Git, for `ls-files`.
    static let customMerges = [".", ":(exclude,attr:!merge)", ":(exclude,attr:-merge)"] + plain
        + ["binary", "union"].map { ":(exclude,attr:merge=\($0))" }
    /// The files that Git does not merge line by line as any other.
    static let specialMerges = [".", ":(exclude,attr:!merge)"] + plain

    private static let plain = [":(exclude,attr:merge)", ":(exclude,attr:merge=text)"]
}
