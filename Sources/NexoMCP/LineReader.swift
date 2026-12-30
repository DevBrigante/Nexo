import Foundation

/// Cuts what comes in into lines. One that is too long is thrown away as it arrives, and what comes after it still counts.
struct LineReader {
    enum Line: Equatable {
        case text(Data)
        case tooLong
    }

    static let limit = 256 << 10

    private var pending = Data()
    private var isSkipping = false

    /// The lines that `bytes` complete.
    mutating func read(_ bytes: Data) -> [Line] {
        var lines: [Line] = [], rest = bytes[...]
        while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
            add(rest[..<end])
            lines.append(isSkipping ? .tooLong : .text(pending))
            pending = Data()
            isSkipping = false
            rest = rest[rest.index(after: end)...]
        }
        add(rest)
        return lines
    }

    private mutating func add(_ part: Data) {
        guard !isSkipping else { return }
        if pending.count + part.count > Self.limit {
            pending = Data()
            isSkipping = true
        } else {
            pending.append(part)
        }
    }
}
