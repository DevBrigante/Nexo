import Foundation
import NexoProtocol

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
    /// The repository only has part of its files here, and Git fetches the others over the network when it needs them.
    private(set) var isPartialClone = false
    /// Git was told to leave files out of the folder. It may have left none.
    private(set) var isSparse = false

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
            // There are many ways of writing a yes, and nothing after the name is one of them.
            let isYes = key.count == line.count || !["", "false", "no", "off", "0"].contains(text.lowercased())
            if section == "extensions" && variable == "partialclone"
                || section == "remote" && first < last && variable == "promisor" && isYes {
                isPartialClone = true
                continue
            }
            if section == "core", variable == "sparsecheckout" {
                isSparse = isYes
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
    var changedFiles: [String] { files { !$0.process.isEmpty || !["", "cat"].contains($0.smudge) } }

    /// The ones that any filter has to do with, also only in a commit.
    var filteredFiles: [String] { files { !($0.process + $0.smudge + $0.clean).isEmpty } }

    private func files(of isWanted: (Filter) -> Bool) -> [String] {
        let names = filters.values.filter(isWanted).map(\.name)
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

/// Asks Git on behalf of who makes or removes a worktree.
protocol GitWorker {
    var git: GitCommand { get }
    var stop: GitCommand.Stop { get }
}

extension GitWorker {
    /// The programs of a folder, already sure that they can be turned off. `place` is for a worktree that is told to Git, and
    /// not found by it.
    func programs(
        in folder: String, of place: [String] = [], until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> GitPrograms {
        let settings = try demand(place + GitPrograms.question, in: folder, until: deadline, limit: GitPrograms.limit)
        guard let programs = GitPrograms(settings.data) else { throw .other }
        guard !programs.isConditional else { throw .conditionalSettings }
        try confirmOff(programs, in: folder, of: place, until: deadline)
        return programs
    }

    /// Nothing that may start a program runs before this. Git reads its settings again with all of them turned off, so that
    /// one that stays on, for any reason, is found here and not when it runs.
    func confirmOff(
        _ programs: GitPrograms, in folder: String, of place: [String] = [], until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) {
        let settings = try demand(
            place + GitPrograms.question, in: folder, until: deadline, limit: GitPrograms.limit, settings: programs.off
        )
        guard let left = GitPrograms(settings.data) else { throw .other }
        guard left.isOff else { throw .needsPrograms }
        guard !left.isConditional else { throw .conditionalSettings }
    }

    func ask(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = [], index: String? = nil, isWriting: Bool = false
    ) throws(WorktreeProblem) -> GitCommand.Answer {
        do throws(GitCommand.Failure) {
            return try git.run(
                arguments, in: folder, until: deadline, limit: limit,
                GitCommand.Options(settings: settings, index: index, stop: stop, isWriting: isWriting)
            )
        } catch {
            throw WorktreeProblem(error)
        }
    }

    /// Of a command that has to go well.
    @discardableResult
    func demand(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = [], index: String? = nil, isWriting: Bool = false
    ) throws(WorktreeProblem) -> GitCommand.Answer {
        let answer = try ask(
            arguments, in: folder, until: deadline, limit: limit, settings: settings, index: index, isWriting: isWriting
        )
        guard answer.code == 0 else {
            switch answer.complaint {
            case .noSpace: throw .noSpace
            case .busy: throw .gitBusy
            case .denied: throw .denied
            case nil: throw .other
            }
        }
        return answer
    }
}

extension WorktreeProblem {
    init(_ failure: GitCommand.Failure) {
        self = switch failure {
        case .late: .tooSlow
        case .stopped: .interrupted
        case .notStarted, .tooMuch, .killed: .other
        }
    }
}
