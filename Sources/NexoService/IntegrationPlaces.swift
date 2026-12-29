import Foundation

/// One line of `diff-tree --raw`.
struct TreeChange: Equatable {
    /// `100644`, or `000000` on the side where there is no file.
    var oldMode: String
    var newMode: String
    var path: Data

    private static let nothing = "000000"
    var isSubmodule: Bool { [oldMode, newMode].contains("160000") }
    /// A file, a link or a submodule. Whether it can be run makes no other kind.
    private var isOtherKind: Bool { oldMode.prefix(3) != newMode.prefix(3) }
    /// Something new gets this name.
    var comes: Bool { newMode != Self.nothing && isOtherKind }
    /// What had this name goes away.
    var leaves: Bool { oldMode != Self.nothing && isOtherKind }

    /// `nil` when it is not what Git writes with `-z`.
    static func parse(_ data: Data) -> [TreeChange]? {
        guard data.isEmpty || data.last == 0 else { return nil }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard fields.count.isMultiple(of: 2) else { return nil }
        var changes: [TreeChange] = []
        for i in stride(from: 0, to: fields.count, by: 2) {
            let parts = String(decoding: fields[i], as: UTF8.self).split(separator: " ")
            guard parts.count == 5, parts[0].count == 7, parts[0].first == ":", parts[1].count == 6, !fields[i + 1].isEmpty
            else { return nil }
            changes.append(TreeChange(oldMode: String(parts[0].dropFirst()), newMode: String(parts[1]), path: Data(fields[i + 1])))
        }
        return changes
    }
}

/// Where the new files of a tree go in a folder that has another one. Git writes over what it ignores without a word, and
/// `status` does not tell of it, so this looks at the disk.
///
/// Follows no link. By what each thing is on the disk, and not only by how it is written: a Mac takes `README` and `readme`
/// for the same file, and the two ways of writing an accent too.
struct IntegrationPlaces {
    private let folder: String
    private let changed: [Data]
    private let coming: [Data]
    /// What Git itself has there and takes away, by a name that is the same for every way of writing it.
    private let leaving: [String: [Data]]

    init(folder: String, _ changes: [TreeChange]) {
        self.folder = folder
        changed = changes.map(\.path)
        coming = changes.filter(\.comes).map(\.path)
        leaving = Dictionary(grouping: changes.filter(\.leaves).map(\.path), by: Self.key)
    }

    private enum Found {
        case nothing, folder
        case other(stat)
        /// The disk does not tell, and that is as good as something.
        case unknown
    }

    /// Whether something would be lost, or two of the new files would be the same one.
    func areTaken() -> Bool {
        // Of the folders that are there, and lead nowhere else.
        var folders: Set<Data> = []
        for path in coming {
            guard let isBehind = isWayFree(to: path, &folders) else { return true }
            if isBehind { continue }
            switch look(path) {
            case .nothing: continue
            case .folder: if !isEmptied(path) { return true }
            case .other(let info): if !isLeaving(path, info) { return true }
            case .unknown: return true
            }
        }
        return haveTwins()
    }

    /// Whether Git may write in every folder that has something to change. It would only find out halfway.
    func areOpen() -> Bool {
        var folders: Set<Data> = []
        return changed.allSatisfy { path in
            Self.above(path).allSatisfy { above in
                guard folders.insert(above).inserted, case .folder = look(above) else { return true }
                return access(full(above), W_OK | X_OK) == 0
            }
        }
    }

    /// `true` when nothing of the person can be at the end of the way: part of it is still to be made, or Git takes it away.
    /// `nil` when something else is in the way.
    private func isWayFree(to path: Data, _ folders: inout Set<Data>) -> Bool? {
        for above in Self.above(path) where !folders.contains(above) {
            switch look(above) {
            case .nothing: return true
            case .folder: folders.insert(above)
            case .other(let info): return isLeaving(above, info) ? true : nil
            case .unknown: return nil
            }
        }
        return false
    }

    /// Whether Git takes away everything in a folder that has to give its place to a file. An empty one has nothing to lose.
    private func isEmptied(_ path: Data) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: full(path)) else { return false }
        return names.allSatisfy { name in
            let inside = path + [UInt8(ascii: "/")] + Data(name.utf8)
            return switch look(inside) {
            case .nothing: true
            case .folder: isEmptied(inside)
            case .other(let info): isLeaving(inside, info)
            case .unknown: false
            }
        }
    }

    /// Whether what is there is a file of Git that goes away.
    private func isLeaving(_ path: Data, _ info: stat) -> Bool {
        (leaving[Self.key(path)] ?? []).contains { known in
            if known == path { return true }
            guard case .other(let other) = look(known) else { return false }
            // With more than one name, the other one may be of the person.
            return info.st_nlink == 1 && info.st_dev == other.st_dev && info.st_ino == other.st_ino
        }
    }

    /// Whether two new files, or one and the folder of another, get the same name on this disk.
    private func haveTwins() -> Bool {
        var names: [String: Data] = [:], twins: [(Data, Data)] = []
        for path in coming {
            if let other = names.updateValue(path, forKey: Self.key(path)) { twins.append((path, other)) }
        }
        var folders: Set<Data> = []
        for path in coming {
            for above in Self.above(path) where folders.insert(above).inserted {
                if let other = names[Self.key(above)] { twins.append((above, other)) }
            }
        }
        guard !twins.isEmpty else { return false }
        // Every disk of a Mac takes the two ways of writing an accent for the same one. Only some tell capital letters.
        return !tellsCapitals || twins.contains { Self.text($0) == Self.text($1) }
    }

    private var tellsCapitals: Bool {
        var info = stat(), other = stat()
        guard lstat(folder + "/.git", &info) == 0, lstat(folder + "/.GIT", &other) == 0 else { return true }
        return info.st_ino != other.st_ino
    }

    // MARK: Paths

    private func full(_ path: Data) -> String { folder + "/" + String(decoding: path, as: UTF8.self) }

    private func look(_ path: Data) -> Found {
        var info = stat()
        let bytes = Array(folder.utf8) + [UInt8(ascii: "/")] + Array(path) + [0]
        guard bytes.withUnsafeBufferPointer({ $0.withMemoryRebound(to: CChar.self) { lstat($0.baseAddress!, &info) } }) == 0
        else { return errno == ENOENT ? .nothing : .unknown }
        return info.st_mode & S_IFMT == S_IFDIR ? .folder : .other(info)
    }

    /// The folders on the way, from the first one.
    private static func above(_ path: Data) -> [Data] {
        path.indices.filter { path[$0] == UInt8(ascii: "/") }.map { Data(path[path.startIndex..<$0]) }
    }

    private static func text(_ path: Data) -> String { String(decoding: path, as: UTF8.self) }

    /// Swift already takes the two ways of writing an accent for the same text.
    private static func key(_ path: Data) -> String { text(path).lowercased() }
}
