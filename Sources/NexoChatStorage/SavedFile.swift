import Foundation
import NexoStorage

/// What the disk had for one of the files of the chats.
public enum ChatFileResult<Value: Sendable>: Sendable {
    case missing
    case current(Value)
    /// Without what was damaged in it.
    case partial(Value)
    /// The file is damaged or gone, and this is what it had before the last write, without what the person had allowed in it.
    case recovered(Value)
    /// Nothing in it can be used.
    case damaged
    /// The system refused to read what may be a good file.
    case unreadable
    case newerVersion

    public var value: Value? {
        switch self {
        case .current(let value), .partial(let value), .recovered(let value): value
        case .missing, .damaged, .unreadable, .newerVersion: nil
        }
    }
}

extension ChatFileResult: Equatable where Value: Equatable {}

/// No path inside: the error may end up in a log or on the screen.
public enum ChatStorageError: Error, Equatable, Sendable {
    /// It has something that `read` would not take back.
    case invalid
    /// The chat is not on the disk any more.
    case missing
    /// Somebody else saved this chat after it was read here.
    case outdated
    case alreadySent
    case newerVersion
    case limitExceeded
    case noPermissionOrSpace
}

/// One thing at a time, like `TerminalStore`. Nothing inside may ask for the same turn again.
struct Turnstile: Sendable {
    private let queue: DispatchQueue

    init(_ label: String) { queue = DispatchQueue(label: label) }

    func run<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        try queue.sync { Result(catching: body) }.get()
    }
}

/// One JSON file with its version and, unless it says otherwise, the copy of before the last write.
struct SavedFile<Body: Codable> {
    enum Check { case good, partial, bad }

    enum Contents {
        case missing
        case unreadable
        /// No data when it is a link, not a file, or too large.
        case damaged(Data?)
        case newer
        case valid(Body, Data, isPartial: Bool)

        /// Nexo knows all that is in it, and may put something else in its place.
        var isUsable: Bool {
            switch self {
            case .missing, .valid(_, _, isPartial: false): true
            case .unreadable, .damaged, .newer, .valid: false
            }
        }
    }

    private struct Header: Decodable { let version: Int }
    private struct Envelope: Codable {
        let version: Int
        let content: Body
    }

    let folder: PrivateFolder
    let name: String
    let version: Int
    var limit = 8 << 20
    var keepsPrevious = true
    var check: (Body) -> Check = { _ in .good }

    private var previous: String { name + ".previous" }

    func examine() -> Contents { examine(name) }
    func examinePrevious() -> Contents { keepsPrevious ? examine(previous) : .missing }

    private func examine(_ name: String) -> Contents {
        let data: Data
        switch folder.read(name, limit: limit) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .damaged(nil)
        case .data(let contents): data = contents
        }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= 1 else { return .damaged(data) }
        if header.version > version { return .newer }
        guard let body = try? decoder.decode(Envelope.self, from: data).content else { return .damaged(data) }
        switch check(body) {
        case .good: return .valid(body, data, isPartial: false)
        case .partial: return .valid(body, data, isPartial: true)
        case .bad: return .damaged(data)
        }
    }

    /// Changes nothing on the disk.
    func read() -> ChatFileResult<Body> where Body: Sendable {
        let isMissing: Bool
        switch examine() {
        case .newer: return .newerVersion
        // It does not prove damage.
        case .unreadable: return .unreadable
        case .valid(let body, _, let isPartial): return isPartial ? .partial(body) : .current(body)
        case .missing: isMissing = true
        case .damaged: isMissing = false
        }
        switch examinePrevious() {
        case .newer: return .newerVersion
        case .unreadable: return .unreadable
        case .valid(let body, _, _): return .recovered(body)
        case .missing where isMissing: return .missing
        case .missing, .damaged: return .damaged
        }
    }

    /// A file that Nexo cannot use whole does not get lost when another takes its place: it stays next to it, as `.corrupted`.
    func write(_ body: Body) throws(ChatStorageError) {
        guard check(body) == .good else { throw .invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(Envelope(version: version, content: body)) else { throw .invalid }
        guard encoded.count <= limit else { throw .limitExceeded }
        let existing = examine(), older = examinePrevious()
        for contents in [existing, older] {
            switch contents {
            case .newer: throw .newerVersion
            case .unreadable: throw .noPermissionOrSpace
            case .missing, .damaged, .valid: break
            }
        }
        do {
            switch existing {
            case .missing, .unreadable, .newer: break
            case .valid(_, let bytes, isPartial: false):
                guard keepsPrevious else { break }
                if !older.isUsable { try setAside(previous) }
                try folder.write(previous, bytes)
            // A copy: without space on the disk, nothing leaves its place.
            case .valid(_, let bytes, _), .damaged(let bytes?): try copyAside(name, bytes)
            case .damaged(nil): try setAside(name)
            }
            try folder.write(name, encoded)
        } catch {
            throw .noPermissionOrSpace
        }
    }

    /// False when it may still come back. What Nexo cannot read is not what the person saw, and stays with another name.
    func remove() -> Bool {
        // Without the older one first, it would come back in the place of the other.
        (keepsPrevious ? [previous, name] : [name]).allSatisfy { name in
            switch examine(name) {
            case .missing, .valid: folder.remove(name)
            case .unreadable, .newer: false
            case .damaged: (try? setAside(name)) != nil
            }
        }
    }

    // MARK: Aside

    private static var aside: String { ChatFiles.aside }

    /// Nothing that was already there loses its place.
    private func freeName(for name: String) throws(ChatStorageError) -> String {
        guard let taken = folder.readNames().map(Set.init) else { throw .noPermissionOrSpace }
        var free = name + Self.aside, count = 1
        while taken.contains(free) {
            count += 1
            free = "\(name)\(Self.aside)-\(count)"
        }
        return free
    }

    private func setAside(_ name: String) throws(ChatStorageError) {
        guard folder.setAside(name, as: try freeName(for: name)) else { throw .noPermissionOrSpace }
    }

    /// Only once, also when what comes after it fails and is tried again.
    private func copyAside(_ name: String, _ bytes: Data) throws {
        let copies = (folder.readNames() ?? []).filter { $0.hasPrefix(name + Self.aside) }
        guard !copies.contains(where: { folder.read($0, limit: limit) == .data(bytes) }) else { return }
        try folder.write(try freeName(for: name), bytes)
    }
}

/// Takes only itself away when it says nothing.
struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) { value = try? Value(from: decoder) }
}
