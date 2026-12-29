import CryptoKit
import Foundation
import NexoProtocol

struct LocalBase: Equatable, Sendable {
    let oid: String
    let executable: Bool
}

/// The index and tree establish safety and collisions. Only Git status decides what changed on disk.
struct LocalInventory {
    let digest: Data
    let hasIgnored: Bool
    private(set) var tree: [Data: LocalBase] = [:]
    private(set) var index = Set<Data>()
    private var changed = Set<Data>()
    private var excluded = Set<Data>()
    private var names: [String: Data] = [:]
    private var collisions = Set<String>()
    private var files = Set<String>()
    private var directories = Set<String>()

    init(_ queries: LocalQueries, _ commit: String, _ budget: LocalBudget) throws {
        let entries = try queries.index()
        digest = Data(SHA256.hash(data: entries))
        hasIgnored = try !queries.list(["ls-files", "--others", "--ignored", "--directory", "--exclude-standard", "-z", "--"]).isEmpty
        for entry in entries.split(separator: 0) {
            try budget.check()
            let (fields, path) = try Self.parse(entry)
            guard fields.count == 4, GitCommand.isCommit(fields[2]) else { throw LocalFilesProblem.unsafeIndex }
            guard fields[3] == "0" else { throw LocalFilesProblem.operationUnderway }
            guard fields[0] == "H", index.insert(path).inserted else { throw LocalFilesProblem.unsafeIndex }
            if !["100644", "100755"].contains(fields[1]) { excluded.insert(path) }
            try register(path)
        }
        let base = try queries.list(["ls-tree", "-r", "-z", "--full-tree", commit, "--"])
        for entry in base.split(separator: 0) {
            try budget.check()
            let (fields, path) = try Self.parse(entry)
            guard fields.count == 3, GitCommand.isCommit(fields[2]) else { throw LocalFilesProblem.unsafeIndex }
            if ["100644", "100755"].contains(fields[0]), fields[1] == "blob" {
                tree[path] = LocalBase(oid: fields[2], executable: fields[0] == "100755")
            } else {
                excluded.insert(path)
            }
            try register(path)
        }
        for entry in try queries.status().split(separator: 0) {
            try budget.check()
            let path = Data(entry.dropFirst(3))
            switch String(decoding: entry.prefix(3), as: UTF8.self) {
            case "?? ":
                // Skip nested repositories and removed index entries recreated on disk.
                if path.last == 47 || tree[path] != nil { continue }
                try register(path)
            case " D ", "D  ", "MD ", "AD ", "TD ": continue
            case " M ", "M  ", "MM ", "A  ", "AM ", " A ", " T ", "T  ", "TM ", "MT ", "AT ", "TT ":
                guard index.contains(path) else { throw LocalFilesProblem.reviewRequired }
            default: throw LocalFilesProblem.unsafeIndex
            }
            changed.insert(path)
        }
    }

    private static func parse(_ entry: Data) throws -> ([String], Data) {
        guard let tab = entry.firstIndex(of: 9) else { throw LocalFilesProblem.unsafeIndex }
        let fields = entry[..<tab].split(separator: 32).map { String(decoding: $0, as: UTF8.self) }
        return (fields, Data(entry[(tab + 1)...]))
    }

    /// A different spelling of any ancestor excludes both subtrees, as does a file in place of a directory.
    private mutating func register(_ path: Data) throws {
        guard path.count <= GitCommand.pathLimit, let text = String(validating: path, as: UTF8.self)
        else { throw LocalFilesProblem.unsafeIndex }
        let parts = GitCommand.parts(text)
        guard parts.count <= 64, parts.joined(separator: "/").utf8.elementsEqual(path),
              !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { throw LocalFilesProblem.unsafeIndex }
        var key = ""
        for (i, part) in parts.enumerated() {
            key += "/" + LocalFilePolicy.key(part)
            let raw = Data(part.utf8)
            if let previous = names[key], previous != raw { collisions.insert(key) }
            names[key] = raw
            if i == parts.count - 1 {
                files.insert(key)
                if directories.contains(key) { collisions.insert(key) }
            } else {
                directories.insert(key)
                if files.contains(key) { collisions.insert(key) }
            }
            guard names.count <= 50_000 else { throw LocalFilesProblem.tooManyFiles }
        }
    }

    func candidates() throws -> [String] {
        let paths = changed.subtracting(excluded)
        guard paths.count <= 50_000 else { throw LocalFilesProblem.tooManyFiles }
        return paths.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { raw in
            let path = String(decoding: raw, as: UTF8.self)
            var key = ""
            for part in GitCommand.parts(path) {
                key += "/" + LocalFilePolicy.key(part)
                if collisions.contains(key) { return nil }
            }
            return path
        }
    }
}
