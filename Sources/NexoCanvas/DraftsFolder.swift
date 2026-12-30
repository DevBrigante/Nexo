import CryptoKit
import Foundation
import NexoStorage

/// What is on the screen of a Markdown file and is not in the file. It is private to Nexo, and goes away when the file has it.
public struct Draft: Equatable, Sendable {
    public let id: UUID
    public var file: FileReference
    /// What the file would have, byte by byte.
    public var data: Data
    /// Of what the file had. `nil` when the person changed nothing, and this is only the last that was read.
    public var base: Digest?
    /// The person left with it here, and expects to find it.
    public var isExpected: Bool

    /// Enough to tell whether a file is still the same, without keeping it.
    public struct Digest: Equatable, Sendable, Codable {
        private let value: Data
        public init(_ data: Data) { value = Data(SHA256.hash(data: data)) }

        public init(from decoder: any Decoder) throws { value = try decoder.singleValueContainer().decode(Data.self) }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(value)
        }
    }

    public init(id: UUID, file: FileReference, data: Data, base: Digest?, isExpected: Bool = false) {
        self.id = id
        self.file = file
        self.data = data
        self.base = base
        self.isExpected = isExpected
    }
}

/// The drafts of a project, one file for each, out of the folder of the project.
public struct DraftsFolder: Sendable {
    /// No path inside: it may end up in a log or on the screen.
    public struct NotSaved: Error {}

    /// What the disk had, for who opens the project.
    public struct Reading: Equatable, Sendable {
        public var drafts: [UUID: Draft] = [:]
        /// Their files say nothing to this Nexo, and stay where they are or next to it.
        public var damaged: Set<UUID> = []
        public var unreadable: Set<UUID> = []
        public var newer: Set<UUID> = []

        public init() {}
        /// Of these nobody knows what the person had written.
        public var unknown: Set<UUID> { unreadable.union(newer) }
    }

    /// With room for the text as JSON has it.
    private static let readLimit = 8 * 1024 * 1024
    private static let ending = ".json"
    private let folder: PrivateFolder

    public init(base: URL, project: UUID) {
        self.init(PrivateFolder(base).subfolder("drafts").subfolder(project.uuidString.lowercased()))
    }

    init(_ folder: PrivateFolder) { self.folder = folder }

    private func name(_ id: UUID) -> String { id.uuidString.lowercased() + Self.ending }

    private struct Body: Codable {
        var version: Int
        var id: UUID
        var file: FileReference
        var data: Data
        var base: Draft.Digest?
        var isExpected: Bool?
    }

    private enum Contents {
        case missing, unreadable, newer
        case damaged
        case valid(Draft)
    }

    /// Before this window writes any. `nil` when the system does not tell which ones there are.
    public func read() -> Reading? {
        folder.removeLeftovers()
        guard let names = folder.readNames() else { return nil }
        var reading = Reading()
        for name in names where name.hasSuffix(Self.ending) {
            guard let id = UUID(uuidString: String(name.dropLast(Self.ending.count))) else { continue }
            switch examine(id) {
            case .missing: break
            case .valid(let draft): reading.drafts[id] = draft
            case .unreadable: reading.unreadable.insert(id)
            case .newer: reading.newer.insert(id)
            case .damaged: reading.damaged.insert(id)
            }
        }
        return reading
    }

    private func examine(_ id: UUID) -> Contents {
        let data: Data
        switch folder.read(name(id), limit: Self.readLimit) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .damaged
        case .data(let contents): data = contents
        }
        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= 1 else { return .damaged }
        if header.version > StorageFileVersion.drafts { return .newer }
        guard let body = try? decoder.decode(Body.self, from: data), body.id == id, MarkdownText(body.data) != nil
        else { return .damaged }
        return .valid(Draft(id: id, file: body.file, data: body.data, base: body.base, isExpected: body.isExpected ?? false))
    }

    public func write(_ draft: Draft) throws(NotSaved) {
        let body = Body(
            version: StorageFileVersion.drafts, id: draft.id, file: draft.file, data: draft.data, base: draft.base,
            isExpected: draft.isExpected ? true : nil
        )
        guard let encoded = try? JSONEncoder().encode(body), encoded.count <= Self.readLimit, makeRoom(draft.id),
              (try? folder.write(name(draft.id), encoded)) != nil
        else { throw NotSaved() }
    }

    /// The file has it, or the person does not want it. False when it may still come back.
    @discardableResult
    public func remove(_ id: UUID) -> Bool { makeRoom(id) && folder.remove(name(id)) }

    /// What Nexo cannot read stays, with another name.
    private func makeRoom(_ id: UUID) -> Bool {
        switch examine(id) {
        case .missing, .valid: return true
        case .unreadable, .newer: return false
        case .damaged:
            let name = name(id)
            guard let taken = folder.readNames().map(Set.init) else { return false }
            var free = name + ".corrupted", count = 1
            while taken.contains(free) {
                count += 1
                free = "\(name).corrupted-\(count)"
            }
            return folder.setAside(name, as: free)
        }
    }
}
