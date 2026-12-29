import Foundation

/// The programs that the settings of a repository have Git run when it reads diffs or writes the files of a branch, and how
/// to turn them off. The hooks that are files, external diff, pager, editor and GPG signers are off in every `GitCommand`.
struct GitPrograms {
    /// What to ask Git for. The files that the settings include come too.
    static let question = ["config", "--list", "--show-scope", "--includes", "-z"]
    static let limit = 4 << 20

    private struct Filter {
        var name: String
        var smudge = "", clean = "", process = ""
    }

    private struct Hook {
        var name: String
        var isOff = false
        var command = ""
    }

    private struct DiffDriver {
        var name: String
        var command = "", textconv = ""
    }

    private struct MergeDriver {
        var name: String
        var driver = ""
    }

    /// By the bytes of the name: Swift takes as equal two that Git tells apart, and one of them would stay on.
    private var filters: [[UInt8]: Filter] = [:]
    private var hooks: [[UInt8]: Hook] = [:]
    private var diffDrivers: [[UInt8]: DiffDriver] = [:]
    private var mergeDrivers: [[UInt8]: MergeDriver] = [:]
    private var diffExternal = ""
    /// The repository itself has settings that only count in some folders or branches. They may bring a program that is only
    /// there after the worktree is made. What the person has in their own settings is theirs.
    private(set) var isConditional = false
    /// Partial clone / promisor remote that would try to fetch missing objects over the network.
    private(set) var isPartialClone = false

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
            let text = String(decoding: value, as: UTF8.self)
            let variable = String(decoding: key[(last + 1)...], as: UTF8.self).lowercased()

            if section == "includeif" {
                if !["system", "global"].contains(String(decoding: scope, as: UTF8.self)) { isConditional = true }
                continue
            }
            if section == "extensions", first == last, variable == "partialclone", !text.isEmpty {
                isPartialClone = true
                continue
            }
            // There are many ways of writing a yes, and nothing after the name is one of them.
            if section == "remote", first < last, variable == "promisor",
               key.count == line.count || !["", "false", "no", "off", "0"].contains(text.lowercased()) {
                isPartialClone = true
                continue
            }
            if section == "diff", first == last, variable == "external" {
                diffExternal = text
                continue
            }
            guard ["filter", "hook", "diff", "merge"].contains(section), first < last else { continue }
            let bytes = Array(key[(first + 1)..<last])
            guard let name = String(validating: bytes, as: UTF8.self) else { return nil }

            switch section {
            case "hook":
                var hook = hooks[bytes] ?? Hook(name: name)
                if variable == "enabled" { hook.isOff = text == "false" }
                if variable == "command" { hook.command = text }
                hooks[bytes] = hook
            case "filter":
                var filter = filters[bytes] ?? Filter(name: name)
                switch variable {
                case "smudge": filter.smudge = text
                case "clean": filter.clean = text
                case "process": filter.process = text
                default: break
                }
                filters[bytes] = filter
            case "diff":
                guard variable == "command" || variable == "textconv" else { continue }
                var driver = diffDrivers[bytes] ?? DiffDriver(name: name)
                if variable == "command" { driver.command = text }
                if variable == "textconv" { driver.textconv = text }
                diffDrivers[bytes] = driver
            case "merge":
                guard variable == "driver" else { continue }
                var driver = mergeDrivers[bytes] ?? MergeDriver(name: name)
                driver.driver = text
                mergeDrivers[bytes] = driver
            default:
                break
            }
        }
    }

    /// Turns off every one of them.
    var off: [(name: String, value: String)] {
        var settings: [(name: String, value: String)] = []
        for filter in filters.values {
            for variable in ["smudge", "clean", "process"] { settings.append(("filter.\(filter.name).\(variable)", "")) }
            settings.append(("filter.\(filter.name).required", "false"))
        }
        for hook in hooks.values {
            settings.append(("hook.\(hook.name).enabled", "false"))
            if !hook.command.isEmpty { settings.append(("hook.\(hook.name).command", "")) }
        }
        if !diffExternal.isEmpty { settings.append(("diff.external", "")) }
        for driver in diffDrivers.values {
            if !driver.command.isEmpty { settings.append(("diff.\(driver.name).command", "")) }
            if !driver.textconv.isEmpty { settings.append(("diff.\(driver.name).textconv", "")) }
        }
        for driver in mergeDrivers.values where !driver.driver.isEmpty && driver.driver != "false" {
            settings.append(("merge.\(driver.name).driver", "false"))
        }
        return settings
    }

    var isOff: Bool {
        diffExternal.isEmpty
            && hooks.values.allSatisfy(\.isOff)
            && filters.values.allSatisfy { $0.smudge.isEmpty && $0.clean.isEmpty && $0.process.isEmpty }
            && diffDrivers.values.allSatisfy { $0.command.isEmpty && $0.textconv.isEmpty }
            && mergeDrivers.values.allSatisfy { $0.driver.isEmpty || $0.driver == "false" }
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
