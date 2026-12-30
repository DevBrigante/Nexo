import Foundation

/// The readers and the check of a damaged marker must agree about each file.
package enum StorageFileVersion {
    package static let workspaces = 1
    package static let layout = 5
    package static let terminals = 1
    package static let removal = 1
    package static let notes = 1
    package static let drafts = 1
}

extension DataStore {
    struct Version: Codable, Equatable {
        let version: Int
        let minimumReader: String
        let writtenBy: String

        static let initial = Version(version: 1, minimumReader: initialAppVersion, writtenBy: initialAppVersion)
    }

    enum Marker {
        case missing
        case damaged(Data)
        case saved(Version)

        var record: Version {
            if case .saved(let version) = self { return version }
            // Revisit the v1 backup name for a damaged marker before introducing format 2.
            return .initial
        }

        var exists: Bool {
            if case .missing = self { return false }
            return true
        }
    }

    static func components(_ string: String) -> [Int]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part -> Int? in
            guard let n = Int(part), n >= 0, String(n) == part else { return nil }
            return n
        }
        guard numbers.count == parts.count else { return nil }
        switch numbers.count {
        case 2: return numbers + [0]
        case 3: return numbers
        default: return nil
        }
    }

    private struct Header: Decodable { let version: Int }

    func readVersion() throws -> Marker {
        var info = stat()
        if lstat(base.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Problem.accessDenied }
        } else if errno != ENOENT { throw Problem.opening() }
        let folder = PrivateFolder(base)
        switch folder.read(Self.marker, limit: 8 << 20) {
        case .missing:
            try checkFiles(folder)
            return .missing
        case .invalid: throw Problem.unreadable
        case .unreadable: throw Problem.opening()
        case .data(let bytes):
            let decoder = JSONDecoder()
            if let header = try? decoder.decode(Header.self, from: bytes), header.version > target.version {
                throw Problem.newer
            }
            if let saved = try? decoder.decode(Version.self, from: bytes), saved.version > 0,
               let required = Self.components(saved.minimumReader), let writer = Self.components(saved.writtenBy) {
                if let current = Self.components(appVersion), current.lexicographicallyPrecedes(required) {
                    throw Problem.newer
                }
                if !writer.lexicographicallyPrecedes(required) {
                    return .saved(Version(version: saved.version, minimumReader: saved.minimumReader,
                                          writtenBy: writer.map(String.init).joined(separator: ".")))
                }
            }
            try checkFiles(folder)
            return .damaged(bytes)
        }
    }

    /// No recovery or cleanup here. Only the individual readers decide what to do with a damaged body.
    private func checkFiles(_ root: PrivateFolder) throws {
        func check(_ folder: PrivateFolder, _ name: String, upTo version: Int, layout: Bool = false) throws {
            switch folder.read(name, limit: 8 << 20) {
            case .missing, .invalid: return
            case .unreadable: throw Problem.opening()
            case .data(let bytes):
                let decoder = JSONDecoder()
                if layout, String(validating: bytes, as: UTF8.self) != nil { decoder.allowsJSON5 = true }
                if let header = try? decoder.decode(Header.self, from: bytes), header.version > version {
                    throw Problem.newer
                }
            }
        }
        let service = root.subfolder("service")
        for suffix in ["", ".previous"] {
            try check(root, "workspaces.json" + suffix, upTo: StorageFileVersion.workspaces)
            try check(service, "terminals.json" + suffix, upTo: StorageFileVersion.terminals)
        }
        let projects = root.subfolder("projects"), removals = service.subfolder("removals")
        guard let layouts = projects.readNames(), let journal = removals.readNames() else { throw Problem.opening() }
        for name in layouts where name.hasSuffix(".json") || name.hasSuffix(".json.previous") {
            try check(projects, name, upTo: StorageFileVersion.layout, layout: true)
        }
        for name in journal where name.hasSuffix(".json") || name.hasSuffix(".json.previous") {
            try check(removals, name, upTo: StorageFileVersion.removal)
        }
        for (folder, version) in [("notes", StorageFileVersion.notes), ("drafts", StorageFileVersion.drafts)] {
            let all = root.subfolder(folder)
            guard let projects = all.readNames() else { throw Problem.opening() }
            // Each project has a folder of its own, and anything else there is not ours.
            for project in projects where UUID(uuidString: project) != nil {
                let written = all.subfolder(project)
                guard let names = written.readNames() else { throw Problem.opening() }
                for name in names where name.hasSuffix(".json") || name.hasSuffix(".json.previous") {
                    try check(written, name, upTo: version)
                }
            }
        }
    }
}
