import Foundation

/// The readers and the check of a damaged marker must agree about each file.
package enum StorageFileVersion {
    package static let workspaces = 1
    package static let layout = 5
    package static let terminals = 1
    package static let removal = 1
    package static let notes = 1
    package static let drafts = 1
    package static let chats = 1
    package static let chatSettings = 1
    package static let chatServers = 1
}

/// Where the service keeps the chats, below its own folder.
package enum ChatPlace {
    package static let chats = "chats"
    package static let turns = "turns"
    package static let settings = "chat-settings.json"
    package static let servers = "chat-servers.json"
    /// Where the CLIs keep the sign-ins of the isolated accounts. No restore point has it.
    package static let accounts = "accounts"
    /// A folder for each chat without a project, where its CLI works. What is in it is of the person, and goes away only with the
    /// chat.
    package static let folders = "chat-folders"
    /// Where the chats without a project are kept, next to the ones of each project. It is no id that `UUID()` makes.
    package static let noProject = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// Of a turn, which is the largest of these files, with room for the text as JSON has it.
    package static let readLimit = 32 << 20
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
        func check(_ folder: PrivateFolder, _ name: String, upTo version: Int, layout: Bool = false, limit: Int = 8 << 20) throws {
            switch folder.read(name, limit: limit) {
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
            try check(service, ChatPlace.settings + suffix, upTo: StorageFileVersion.chatSettings)
            try check(service, ChatPlace.servers + suffix, upTo: StorageFileVersion.chatServers)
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
        try checkChats(service.subfolder(ChatPlace.chats)) {
            try check($0, $1, upTo: StorageFileVersion.chats, limit: ChatPlace.readLimit)
        }
    }

    /// A folder for each project, in it one for each chat, and in that one the turns.
    private func checkChats(_ chats: PrivateFolder, _ check: (PrivateFolder, String) throws -> Void) throws {
        func subfolders(of folder: PrivateFolder) throws -> [PrivateFolder] {
            guard let names = folder.readNames() else { throw Problem.opening() }
            return names.filter { UUID(uuidString: $0) != nil }.map(folder.subfolder)
        }
        for chat in try subfolders(of: chats).flatMap(subfolders) {
            for folder in [chat, chat.subfolder(ChatPlace.turns)] {
                guard let names = folder.readNames() else { throw Problem.opening() }
                for name in names where name.hasSuffix(".json") || name.hasSuffix(".json.previous") { try check(folder, name) }
            }
        }
    }
}
