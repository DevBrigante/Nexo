#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

@inline(__always)
func withScopedAutoreleasePool<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
    #if canImport(ObjectiveC)
    let result: Result<T, E> = autoreleasepool {
        capturePoolResult(body)
    }
    return try result.get()
    #else
    return try body()
    #endif
}

/// Captures a typed-throwing closure with `do throws(E)` so Darwin's `autoreleasepool`
/// compiles under both `rethrows` and `throws(E)` signatures in Swift 6.
@inline(__always)
func capturePoolResult<T, E: Error>(_ body: () throws(E) -> T) -> Result<T, E> {
    do throws(E) {
        return .success(try body())
    } catch {
        return .failure(error)
    }
}

enum BackwardLine {
    case line(data: Data, startOffset: Int64, endOffset: Int64, isFinalWithoutNewline: Bool)
    case oversized(startOffset: Int64, endOffset: Int64)
}

enum ScanControl {
    case continueScanning
    case stop
}

struct BackwardScanSummary: Equatable {
    let reachedStartOfFile: Bool
    let stoppedByByteBudget: Bool
}

/// Regular file of the expected owner, already open: whoever opens it answers for the way there.
/// Streams lines backward via `pread` without a total file size limit; oversized single lines are skipped cleanly.
final class OpenedRegularFile {
    private static let chunkSize = 65_536

    /// Closes the descriptor once nobody has it.
    private let handle: FileHandle
    private let descriptor: Int32
    /// Where the part that counts ends.
    let fileSize: Int64

    /// Past `until` comes what someone else added later, and a line that was only half there by then is of nobody.
    init(
        _ open: () throws -> FileHandle, until: Int64? = nil, expectedUID: uid_t = geteuid()
    ) throws(ConversationFailure) {
        let handle: FileHandle
        do { handle = try open() } catch { throw .missing }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == expectedUID,
              info.st_size >= 0
        else { throw .notRegularFile }
        self.handle = handle
        self.descriptor = handle.fileDescriptor
        let size = Int64(info.st_size)
        guard let until, until != size else {
            self.fileSize = size
            return
        }
        guard until >= 0, until < size else { throw .truncated }
        self.fileSize = try Self.endOfLines(upTo: until, in: handle.fileDescriptor)
    }

    /// The last line may have been whole without its newline, which then came with the next one.
    private static func endOfLines(upTo until: Int64, in descriptor: Int32) throws(ConversationFailure) -> Int64 {
        guard until > 0 else { return 0 }
        var buffer = [UInt8](repeating: 0, count: chunkSize), end = until + 1
        while end > 0 {
            let start = max(0, end - Int64(chunkSize)), count = Int(end - start)
            guard try preadExact(descriptor, into: &buffer, count: count, offset: start) == count else { throw .truncated }
            if let i = buffer[..<count].lastIndex(of: 0x0A) { return min(until, start + Int64(i) + 1) }
            end = start
        }
        throw .truncated
    }

    func scanBackward(
        from endOffset: Int64,
        maxBytesToScan: Int,
        maxLineBytes: Int,
        visit: (BackwardLine) throws(ConversationFailure) -> ScanControl
    ) throws(ConversationFailure) -> BackwardScanSummary {
        guard endOffset >= 0, endOffset <= fileSize else { throw .truncated }
        if endOffset == 0 {
            return BackwardScanSummary(reachedStartOfFile: true, stoppedByByteBudget: false)
        }

        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var reversedPieces: [Data] = []
        var pendingBytes = 0
        var skippingOversized = false
        var pendingEndOffset = endOffset
        var sawNewline = false
        var readCursor = endOffset

        func emit(startOffset: Int64, isFinalNoNewline: Bool) throws(ConversationFailure) -> ScanControl {
            defer {
                reversedPieces.removeAll(keepingCapacity: true)
                pendingBytes = 0
                skippingOversized = false
            }
            if skippingOversized {
                return try visit(.oversized(startOffset: startOffset, endOffset: pendingEndOffset))
            }
            guard pendingBytes > 0 else { return .continueScanning }
            var assembled = Data()
            assembled.reserveCapacity(pendingBytes)
            for piece in reversedPieces.reversed() { assembled.append(piece) }
            let trimmed = trimTrailingCR(assembled)
            if isBlank(trimmed) { return .continueScanning }
            return try visit(.line(
                data: trimmed,
                startOffset: startOffset,
                endOffset: pendingEndOffset,
                isFinalWithoutNewline: isFinalNoNewline
            ))
        }

        func accumulate(_ slice: ArraySlice<UInt8>) {
            guard !skippingOversized, !slice.isEmpty else { return }
            if pendingBytes + slice.count > maxLineBytes {
                skippingOversized = true
                reversedPieces.removeAll(keepingCapacity: false)
                pendingBytes = 0
            } else {
                reversedPieces.append(Data(slice))
                pendingBytes += slice.count
            }
        }

        while readCursor > 0 {
            let toRead = Int(min(Int64(Self.chunkSize), readCursor))
            let chunkStart = readCursor - Int64(toRead)
            guard try preadExact(into: &buffer, count: toRead, offset: chunkStart) == toRead else {
                throw .truncated
            }
            readCursor = chunkStart

            var segEnd = toRead
            var i = toRead - 1
            while i >= 0 {
                if buffer[i] == 0x0A {
                    accumulate(buffer[(i + 1)..<segEnd])
                    let lineStart = chunkStart + Int64(i + 1)
                    let isFinalNoNL = !sawNewline && endOffset == fileSize && pendingEndOffset == fileSize
                    sawNewline = true

                    let control = try emit(startOffset: lineStart, isFinalNoNewline: isFinalNoNL)
                    pendingEndOffset = lineStart
                    segEnd = i

                    if control == .stop {
                        return BackwardScanSummary(reachedStartOfFile: lineStart == 0, stoppedByByteBudget: false)
                    }
                    if endOffset - lineStart >= Int64(maxBytesToScan) && lineStart > 0 {
                        return BackwardScanSummary(reachedStartOfFile: false, stoppedByByteBudget: true)
                    }
                }
                i -= 1
            }
            accumulate(buffer[0..<segEnd])
        }

        let isFinalNoNL = !sawNewline && endOffset == fileSize && pendingEndOffset == fileSize
        _ = try emit(startOffset: 0, isFinalNoNewline: isFinalNoNL)
        return BackwardScanSummary(reachedStartOfFile: true, stoppedByByteBudget: false)
    }

    /// Link of an oversized line read without materializing the line. `nil`: not a main-thread record.
    func oversizedLink(
        start: Int64,
        end: Int64,
        expected: String?
    ) throws(ConversationFailure) -> (isExpected: Bool, parent: String?)? {
        guard end > start else { return nil }
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        let headCount = Int(min(512, end - start))
        guard try preadExact(into: &buffer, count: headCount, offset: start) == headCount else { throw .truncated }
        let head = String(decoding: buffer[0..<headCount], as: UTF8.self)
        guard !head.contains("\"isSidechain\":true"),
              let match = head.firstMatch(of: /"parentUuid":(?:null|"([^"\\]+)")/) else { return nil }
        let parent = match.1.map(String.init)
        guard let expected else { return (true, parent) }

        // Inside a JSON string quotes would be escaped; raw `"uuid":"..."` only appears as a JSON key-value.
        let needle = Data("\"uuid\":\"\(expected)\"".utf8)
        var carry = Data()
        var offset = start
        while offset < end {
            let count = Int(min(Int64(Self.chunkSize), end - offset))
            guard try preadExact(into: &buffer, count: count, offset: offset) == count else { throw .truncated }
            carry.append(contentsOf: buffer[0..<count])
            if carry.range(of: needle) != nil { return (true, parent) }
            carry = Data(carry.suffix(needle.count - 1))
            offset += Int64(count)
        }
        return (false, parent)
    }

    private func preadExact(into buffer: inout [UInt8], count: Int, offset: Int64) throws(ConversationFailure) -> Int {
        try Self.preadExact(descriptor, into: &buffer, count: count, offset: offset)
    }

    private static func preadExact(
        _ descriptor: Int32, into buffer: inout [UInt8], count: Int, offset: Int64
    ) throws(ConversationFailure) -> Int {
        var total = 0
        while total < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(descriptor, base.advanced(by: total), count - total, off_t(offset + Int64(total)))
            }
            if n > 0 { total += n }
            else if n == 0 { return total }
            else if errno == EINTR { continue }
            else { throw .notRegularFile }
        }
        return total
    }

    private func isBlank(_ data: Data) -> Bool {
        data.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
    }

    private func trimTrailingCR(_ data: Data) -> Data {
        var end = data.endIndex
        while end > data.startIndex && data[data.index(before: end)] == 0x0D {
            end = data.index(before: end)
        }
        return end == data.endIndex ? data : Data(data[data.startIndex..<end])
    }
}

enum JSONLineParser {
    static func parseObject(_ data: Data, allowTruncated: Bool) throws(ConversationFailure) -> [String: Any]? {
        if let obj = try? decodeObject(data) { return obj }
        if let repaired = repairLoneJSONSurrogates(in: data), let obj = try? decodeObject(repaired) { return obj }
        if allowTruncated && startsWithObjectBrace(data) { return nil }
        throw .unknownFormat
    }

    static func parsePayloadObject(_ data: Data) throws(ConversationFailure) -> [String: Any] {
        if let obj = try? decodeObject(data) { return obj }
        if let repaired = repairLoneJSONSurrogates(in: data), let obj = try? decodeObject(repaired) { return obj }
        throw .unknownFormat
    }

    private static func decodeObject(_ data: Data) throws -> [String: Any] {
        guard let dict = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw ConversationFailure.unknownFormat
        }
        return dict
    }

    private static func startsWithObjectBrace(_ data: Data) -> Bool {
        for byte in data where byte != 0x20 && byte != 0x09 && byte != 0x0D {
            return byte == 0x7B
        }
        return false
    }

    /// Replaces unpaired `\uD800`–`\uDFFF` escapes inside JSON strings with `\uFFFD`.
    static func repairLoneJSONSurrogates(in data: Data) -> Data? {
        let bytes = Array(data)
        let count = bytes.count
        var output: [UInt8]?
        var inString = false
        var escaped = false
        var i = 0
        let replacement: [UInt8] = [0x5C, 0x75, 0x46, 0x46, 0x46, 0x44] // \uFFFD

        func ensureOutput(_ index: Int) {
            if output == nil {
                output = Array(bytes[0..<index])
                output?.reserveCapacity(count)
            }
        }

        while i < count {
            let b = bytes[i]
            if !inString {
                if b == 0x22 { inString = true }
                output?.append(b); i += 1; continue
            }
            if escaped { escaped = false; output?.append(b); i += 1; continue }
            if b == 0x22 { inString = false; output?.append(b); i += 1; continue }
            if b == 0x5C {
                if i + 5 < count, bytes[i + 1] == 0x75, let unit = parseHex4(bytes, at: i + 2) {
                    if (0xD800...0xDBFF).contains(unit) {
                        if i + 11 < count, bytes[i + 6] == 0x5C, bytes[i + 7] == 0x75,
                           let low = parseHex4(bytes, at: i + 8), (0xDC00...0xDFFF).contains(low) {
                            output?.append(contentsOf: bytes[i..<(i + 12)]); i += 12; continue
                        }
                        ensureOutput(i); output?.append(contentsOf: replacement); i += 6; continue
                    } else if (0xDC00...0xDFFF).contains(unit) {
                        ensureOutput(i); output?.append(contentsOf: replacement); i += 6; continue
                    }
                    output?.append(contentsOf: bytes[i..<(i + 6)]); i += 6; continue
                }
                escaped = true
            }
            output?.append(b); i += 1
        }
        return output.map { Data($0) }
    }

    private static func parseHex4(_ bytes: [UInt8], at i: Int) -> UInt16? {
        guard let d0 = hex(bytes[i]), let d1 = hex(bytes[i + 1]),
              let d2 = hex(bytes[i + 2]), let d3 = hex(bytes[i + 3]) else { return nil }
        return (UInt16(d0) << 12) | (UInt16(d1) << 8) | (UInt16(d2) << 4) | UInt16(d3)
    }

    private static func hex(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
}
