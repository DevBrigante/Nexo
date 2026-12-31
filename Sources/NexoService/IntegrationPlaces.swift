import Foundation

/// One line of `diff-tree --raw`.
struct TreeChange: Equatable {
    /// `100644`, or `000000` on the side where there is no file.
    var oldMode: String
    var newMode: String
    var path: Data
    /// What each side has there. Zeros where there is no file.
    var oldObject = ""
    var newObject = ""

    static let nothing = "000000"
    static let submodule = "160000"
    /// And neither a link nor a submodule.
    var isFile: Bool { oldMode.hasPrefix("100") }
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
            changes.append(TreeChange(
                oldMode: String(parts[0].dropFirst()), newMode: String(parts[1]), path: Data(fields[i + 1]),
                oldObject: String(parts[2]), newObject: String(parts[3])
            ))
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
    /// Of what is in the folders that have to give their place to a file.
    private static let entryLimit = 100_000

    private let folder: String
    private let deadline: GitCommand.Deadline
    private let stop: GitCommand.Stop
    private let changed: [Data]
    private let coming: [Data]
    /// What Git itself has there and takes away, by a name that is the same for every way of writing it.
    private let leaving: [String: [Data]]

    init(folder: String, _ changes: [TreeChange], until deadline: GitCommand.Deadline, _ stop: GitCommand.Stop) {
        self.folder = folder
        self.deadline = deadline
        self.stop = stop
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

    struct Obstructions {
        var paths: Set<Data> = []
        var unsafe = false
    }

    /// Whether something would be lost, or two of the new files would be the same one.
    func areTaken() throws(GitCommand.Failure) -> Bool {
        let found = try obstructions(firstOnly: true)
        return found.unsafe || !found.paths.isEmpty
    }

    /// The existing entries that would lose their place. Includes files below a directory that becomes a file.
    func obstructions(firstOnly: Bool = false, includingEmptyFolders: Bool = false) throws(GitCommand.Failure) -> Obstructions {
        var folders: Set<Data> = [], visited: Set<Data> = [], left = Self.entryLimit
        var found = Obstructions()
        if try haveRepository() || haveTwins() { return Obstructions(unsafe: true) }
        for path in coming {
            try goOn()
            let above = try way(to: path, &folders, &found)
            if !above {
                switch look(path) {
                case .nothing: break
                case .folder: try scan(path, &left, &visited, &found, firstOnly: firstOnly, includingEmptyFolders: includingEmptyFolders)
                case .other(let info): if !isLeaving(path, info) { found.paths.insert(path) }
                case .unknown: found.unsafe = true
                }
            }
            if found.unsafe || firstOnly && !found.paths.isEmpty { break }
        }
        return found
    }

    /// Whether Git may write in every folder that has something to change. It would only find out halfway.
    func areOpen() throws(GitCommand.Failure) -> Bool {
        var folders: Set<Data> = []
        for path in changed {
            try goOn()
            for above in Self.above(path) where folders.insert(above).inserted {
                if case .folder = look(above), access(full(above), W_OK | X_OK) != 0 { return false }
            }
        }
        return true
    }

    private func goOn() throws(GitCommand.Failure) {
        if stop.isAsked { throw .stopped }
        guard deadline.remaining() > 0 else { throw .late }
    }

    /// Whether some file to change is inside another repository, as the ones of a submodule are.
    private func haveRepository() throws(GitCommand.Failure) -> Bool {
        var folders: Set<Data> = []
        for path in changed {
            try goOn()
            for above in Self.above(path) where folders.insert(above).inserted {
                guard case .folder = look(above) else { continue }
                if case .nothing = look(above + Data("/.git".utf8)) { continue }
                return true
            }
        }
        return false
    }

    /// True when an ancestor is absent or already accounts for what is in the way.
    private func way(to path: Data, _ folders: inout Set<Data>, _ found: inout Obstructions) throws(GitCommand.Failure) -> Bool {
        for above in Self.above(path) where !folders.contains(above) {
            try goOn()
            switch look(above) {
            case .nothing: return true
            case .folder: folders.insert(above)
            case .other(let info):
                if !isLeaving(above, info) { found.paths.insert(above) }
                return true
            case .unknown:
                found.unsafe = true
                return true
            }
        }
        return false
    }

    private func scan(
        _ path: Data, _ left: inout Int, _ visited: inout Set<Data>, _ found: inout Obstructions,
        firstOnly: Bool, includingEmptyFolders: Bool
    ) throws(GitCommand.Failure) {
        var folders = [path]
        while let folder = folders.popLast() {
            guard visited.insert(folder).inserted else { continue }
            let descriptor = withPath(folder) { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
            guard descriptor >= 0 else { found.unsafe = true; return }
            guard let list = fdopendir(descriptor) else { close(descriptor); found.unsafe = true; return }
            defer { closedir(list) }
            var isEmpty = true
            while true {
                try goOn()
                errno = 0
                guard let entry = readdir(list) else {
                    if errno != 0 { found.unsafe = true }
                    break
                }
                let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
                let name = Data(bytes: start, count: strlen(start.assumingMemoryBound(to: CChar.self)))
                guard ![Data(".".utf8), Data("..".utf8)].contains(name) else { continue }
                isEmpty = false
                left -= 1
                guard left > 0 else { throw .tooMuch }
                let inside = folder + Data("/".utf8) + name
                switch look(inside) {
                case .nothing: continue
                case .folder: folders.append(inside)
                case .other(let info):
                    if !isLeaving(inside, info) {
                        found.paths.insert(inside)
                        if firstOnly { return }
                    }
                case .unknown: found.unsafe = true; return
                }
            }
            if includingEmptyFolders, isEmpty {
                found.paths.insert(folder + Data("/".utf8))
                if firstOnly { return }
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
        guard withPath(path, { lstat($0, &info) }) == 0
        else { return errno == ENOENT ? .nothing : .unknown }
        return info.st_mode & S_IFMT == S_IFDIR ? .folder : .other(info)
    }

    private func withPath<Value>(_ path: Data, _ use: (UnsafePointer<CChar>) -> Value) -> Value {
        let bytes = Array(folder.utf8) + [UInt8(ascii: "/")] + Array(path) + [0]
        return bytes.withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { use($0.baseAddress!) } }
    }

    /// The folders on the way, from the first one.
    private static func above(_ path: Data) -> [Data] {
        path.indices.filter { path[$0] == UInt8(ascii: "/") }.map { Data(path[path.startIndex..<$0]) }
    }

    private static func text(_ path: Data) -> String { String(decoding: path, as: UTF8.self) }

    /// Swift already takes the two ways of writing an accent for the same text.
    private static func key(_ path: Data) -> String { text(path).lowercased() }
}

/// Which file was at a path, and since when. Nobody can write a file and leave this as it was.
struct FileVersion: Equatable {
    private let numbers: [Int64]

    /// `nil` when there is none, or something that is not a plain file with a single name.
    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        numbers = [
            Int64(info.st_dev), Int64(bitPattern: UInt64(info.st_ino)), Int64(info.st_size),
            Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
            Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec),
        ]
    }
}
