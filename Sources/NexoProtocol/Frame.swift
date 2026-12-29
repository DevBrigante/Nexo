import Foundation

/// Protocol unit: body size in 4 big-endian bytes, kind in 1 byte, and body.
public struct Frame: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        /// JSON `{"n", "body"}`
        case control = 1
        case input = 2
        case output = 3
        case snapshot = 4
    }

    public static let headerSize = 5
    public static let idSize = 16

    /// Body limits, checked before allocating memory.
    public static let windowToServiceLimit = 1 << 20
    public static let serviceToWindowLimit = 8 << 20

    public var kind: Kind
    public var body: Data

    public init(kind: Kind, body: Data) {
        self.kind = kind
        self.body = body
    }

    /// Input, output and snapshot carry the terminal id and raw bytes.
    public init(kind: Kind, terminal: TerminalID, bytes: Data) {
        self.init(kind: kind, body: withUnsafeBytes(of: terminal.value.uuid) { Data($0) } + bytes)
    }

    public var terminal: (id: TerminalID, bytes: Data)? {
        guard kind != .control, body.count >= Self.idSize else { return nil }
        var uuid: uuid_t = UUID().uuid
        withUnsafeMutableBytes(of: &uuid) { _ = body.prefix(Self.idSize).copyBytes(to: $0) }
        return (TerminalID(UUID(uuid: uuid)), Data(body.dropFirst(Self.idSize)))
    }

    public var encoded: Data {
        var bytes = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        bytes.append(kind.rawValue)
        bytes.append(body)
        return bytes
    }
}

/// Joins bytes that arrive split in any way and returns whole frames.
struct FrameReader {
    private let limit: Int
    private var bytes = Data()

    init(limit: Int) {
        self.limit = limit
    }

    var pendingBytes: Int { bytes.count }

    mutating func append(_ newBytes: UnsafeRawBufferPointer) {
        bytes.append(contentsOf: newBytes)
    }

    /// Rejects a bad frame by its header, without waiting for the body.
    mutating func next() throws -> Frame? {
        guard bytes.count >= Frame.headerSize else { return nil }
        let start = bytes.startIndex
        let size = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard size <= limit, let kind = Frame.Kind(rawValue: bytes[start + 4]),
              kind == .control || size >= Frame.idSize
        else { throw NexoError.invalidFrame }

        let end = Frame.headerSize + size
        guard bytes.count >= end else { return nil }
        let frame = Frame(kind: kind, body: Data(bytes[(start + Frame.headerSize)..<(start + end)]))
        bytes = bytes.dropFirst(end)
        // The slice still keeps the bytes already read in memory: copy when they are the larger part.
        if bytes.startIndex > max(bytes.count, 64 << 10) || bytes.isEmpty { bytes = Data(bytes) }
        return frame
    }
}

/// The body of a control frame.
public enum Message {
    public struct Call: Sendable {
        public var n: Int
        /// `nil` when the JSON is valid but the request does not exist in this version.
        public var request: Request?
    }

    public static func encode(_ request: Request, n: Int) throws -> Frame {
        try frame(Outgoing(n: n, body: request))
    }

    public static func encode(_ result: Result<some Encodable, NexoError>, n: Int) throws -> Frame {
        switch result {
        case .success(let value): try frame(Outgoing(n: n, body: ["ok": value]))
        case .failure(let failure): try frame(Outgoing(n: n, body: ["error": failure]))
        }
    }

    /// Events do not answer any request, so they carry n = 0.
    public static func encode(_ event: Event) throws -> Frame {
        try frame(Outgoing(n: 0, body: ["event": event]))
    }

    public static func readCall(_ body: Data) throws -> Call {
        guard let n = try? JSONDecoder().decode(Number.self, from: body).n else { throw NexoError.invalidFrame }
        let request = try? JSONDecoder().decode(Received<Request>.self, from: body).body
        if body.count > 64 << 10 {
            switch request {
            case .countLocalFiles, .inspectLocalFiles, .createWorktreeWithFiles: return Call(n: n, request: nil)
            default: break
            }
        }
        return Call(n: n, request: request)
    }

    static func readNumber(_ body: Data) throws -> Int {
        try JSONDecoder().decode(Number.self, from: body).n
    }

    static func readEvent(_ body: Data) throws -> Event? {
        try JSONDecoder().decode(Received<[String: Event]>.self, from: body).body["event"]
    }

    static func readResponse<R: Decodable>(_ body: Data, as type: R.Type) throws -> R {
        let response = try JSONDecoder().decode(Received<Response<R>>.self, from: body).body
        if let ok = response.ok { return ok }
        throw response.error ?? .invalidResponse
    }

    private struct Number: Decodable {
        var n: Int
    }

    private struct Outgoing<Body: Encodable>: Encodable {
        var n: Int
        var body: Body
    }

    private struct Received<Body: Decodable>: Decodable {
        var body: Body
    }

    private struct Response<R: Decodable>: Decodable {
        var ok: R?
        var error: NexoError?
    }

    private static func frame(_ outgoing: some Encodable) throws -> Frame {
        let encoder = JSONEncoder()
        // Without a fixed order, the frozen bytes would change on every run.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Frame(kind: .control, body: try encoder.encode(outgoing))
    }
}

/// Response to a request that only needs to say it worked.
public struct Done: Codable, Equatable, Sendable {
    public init() {}
}
