import Foundation

/// The programs that the settings of a repository have Git run when it writes the files of a branch, and how to turn them
/// off. The hooks that are files are off in every command of `GitCommand`.
struct GitPrograms {
    /// What to ask Git for. The files that the settings include come too.
    static let question = ["config", "--list", "--show-scope", "--includes", "-z"]
    static let limit = 4 << 20

    private struct Filter {
        var name: String
        var smudge = "", clean = "", process = ""
    }

    /// By the bytes of the name: Swift takes as equal two that Git tells apart, and one of them would stay on.
    private var filters: [[UInt8]: Filter] = [:]
    private var hooks: [[UInt8]: (name: String, isOff: Bool)] = [:]
    /// The repository itself has settings that only count in some folders or branches. They may bring a program that is only
    /// there after the worktree is made. What the person has in their own settings is theirs.
    private(set) var isConditional = false

    /// Of the answer to `question`: for each one its scope and the setting, and the last one of a name is the one that
    /// counts. `nil` when there is no way to tell, and then nothing can be turned off.
    init?(_ answer: Data) {
        guard answer.isEmpty || answer.last == 0 else { return nil }
        let fields = answer.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard fields.count.isMultiple(of: 2) else { return nil }
        let dot = UInt8(ascii: ".")
        for i in stride(from: 0, to: fields.count, by: 2) {
            let scope = fields[i], line = fields[i + 1]
            let key = line.prefix { $0 != UInt8(ascii: "\n") }
            // Without anything after the name, not even the line break, it is a yes.
            let value = line.dropFirst(key.count + 1)
            guard let first = key.firstIndex(of: dot), let last = key.lastIndex(of: dot) else { return nil }
            let section = String(decoding: key[..<first], as: UTF8.self).lowercased()
            if section == "includeif" {
                if !["system", "global"].contains(String(decoding: scope, as: UTF8.self)) { isConditional = true }
                continue
            }
            guard ["filter", "hook"].contains(section), first < last else { continue }
            let bytes = Array(key[(first + 1)..<last])
            guard let name = String(validating: bytes, as: UTF8.self) else { return nil }
            let text = String(decoding: value, as: UTF8.self)
            let variable = String(decoding: key[(last + 1)...], as: UTF8.self).lowercased()
            if section == "hook" {
                var hook = hooks[bytes] ?? (name, false)
                if variable == "enabled" { hook.isOff = text == "false" }
                hooks[bytes] = hook
                continue
            }
            var filter = filters[bytes] ?? Filter(name: name)
            switch variable {
            case "smudge": filter.smudge = text
            case "clean": filter.clean = text
            case "process": filter.process = text
            default: break
            }
            filters[bytes] = filter
        }
    }

    /// Turns off every one of them.
    var off: [(name: String, value: String)] {
        var settings: [(name: String, value: String)] = []
        for filter in filters.values {
            for variable in ["smudge", "clean", "process"] { settings.append(("filter.\(filter.name).\(variable)", "")) }
            settings.append(("filter.\(filter.name).required", "false"))
        }
        for hook in hooks.values { settings.append(("hook.\(hook.name).enabled", "false")) }
        return settings
    }

    var isOff: Bool {
        hooks.values.allSatisfy(\.isOff)
            && filters.values.allSatisfy { $0.smudge.isEmpty && $0.clean.isEmpty && $0.process.isEmpty }
    }

    /// Which files would be different without the filters, for `ls-files`. Empty when none would. A `smudge` of `cat` leaves
    /// a file as it is, and is how the ones that only matter in a commit are usually written.
    var changedFiles: [String] {
        let names = filters.values.filter { !$0.process.isEmpty || !["", "cat"].contains($0.smudge) }.map(\.name)
        guard !names.isEmpty else { return [] }
        let isPlain = names.allSatisfy { name in
            !name.isEmpty && name.utf8.allSatisfy {
                switch $0 {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                     UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "-"), UInt8(ascii: "_"): true
                default: false
                }
            }
        }
        // Git cannot be asked about other names. Then a file with any filter counts.
        return isPlain ? names.map { ":(attr:filter=\($0))" } : [".", ":(exclude,attr:!filter)", ":(exclude,attr:-filter)"]
    }
}
