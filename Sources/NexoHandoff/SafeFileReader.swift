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
        do {
            return .success(try body())
        } catch {
            return .failure(error)
        }
    }
    return try result.get()
    #else
    return try body()
    #endif
}

struct BackwardLine {
    let data: Data
    let lineStartOffset: Int64
    let lineEndOffset: Int64
    let isFinalLineWithoutNewline: Bool
}

enum ScanControl {
    case continueScanning
    case stop
}

struct BackwardScanSummary: Equatable {
    let reachedStartOfFile: Bool
    let nextOffset: Int64
    let bytesScanned: Int
    let stoppedByByteBudget: Bool
}

/// An opened regular file verified with `O_NOFOLLOW`, `O_NONBLOCK`, `S_IFREG`, and owner UID.
/// Supports streaming backward line-by-line via `pread` without imposing a total file size limit.
final class OpenedRegularFile {
    static let defaultChunkSize = 65_536
    static let defaultMaxLineBytes = 16 * 1024 * 1024
    static let defaultMaxScanBytesPerPage = 32 * 1024 * 1024

    private let descriptor: Int32
    let fileSize: Int64

    init(_ url: URL, expectedUID: uid_t = geteuid()) throws(ConversationFailure) {
        guard url.isFileURL else {
            throw .notRegularFile
        }

        let fd: Int32 = url.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else {
                errno = EINVAL
                return -1
            }
            return open(pointer, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }

        guard fd >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR:
                throw .missing
            default:
                throw .notRegularFile
            }
        }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == expectedUID,
              info.st_size >= 0
        else {
            close(fd)
            throw .notRegularFile
        }

        self.descriptor = fd
        self.fileSize = Int64(info.st_size)
    }

    deinit {
        close(descriptor)
    }

    /// Scans non-empty lines backward from `endOffset` toward offset 0 using bounded memory.
    func scanBackward(
        from endOffset: Int64,
        maxBytesToScan: Int = OpenedRegularFile.defaultMaxScanBytesPerPage,
        maxLineBytes: Int = OpenedRegularFile.defaultMaxLineBytes,
        chunkSize: Int = OpenedRegularFile.defaultChunkSize,
        visit: (BackwardLine) throws(ConversationFailure) -> ScanControl
    ) throws(ConversationFailure) -> BackwardScanSummary {
        guard endOffset >= 0, endOffset <= fileSize else {
            throw .truncated
        }
        if endOffset == 0 {
            return BackwardScanSummary(
                reachedStartOfFile: true,
                nextOffset: 0,
                bytesScanned: 0,
                stoppedByByteBudget: false
            )
        }

        let effectiveChunkSize = max(1, chunkSize)
        var buffer = [UInt8](repeating: 0, count: effectiveChunkSize)

        // Tail pieces belonging to the line currently being assembled, in reverse order (later chunks first).
        var reversedPieces: [Data] = []
        var pendingByteCount = 0
        var pendingLineEndOffset = endOffset
        var hasSeenAnyNewline = false
        var bytesScanned = 0
        var readCursor = endOffset

        func emitPendingLine(startOffset: Int64, isFinalWithoutNewline: Bool) throws(ConversationFailure) -> ScanControl {
            guard pendingByteCount > 0 else {
                return .continueScanning
            }

            var assembled = Data()
            assembled.reserveCapacity(pendingByteCount)
            for piece in reversedPieces.reversed() {
                assembled.append(piece)
            }
            reversedPieces.removeAll(keepingCapacity: true)
            pendingByteCount = 0

            let trimmed = trimTrailingCR(assembled)
            if isBlank(trimmed) {
                return .continueScanning
            }

            let line = BackwardLine(
                data: trimmed,
                lineStartOffset: startOffset,
                lineEndOffset: pendingLineEndOffset,
                isFinalLineWithoutNewline: isFinalWithoutNewline
            )
            return try visit(line)
        }

        while readCursor > 0 {
            let toRead = Int(min(Int64(effectiveChunkSize), readCursor))
            let chunkStart = readCursor - Int64(toRead)
            let bytesRead = try preadExact(into: &buffer, count: toRead, offset: chunkStart)
            guard bytesRead == toRead else {
                throw .truncated
            }
            readCursor = chunkStart

            var segmentEnd = toRead
            var i = toRead - 1
            while i >= 0 {
                if buffer[i] == 0x0A {
                    let pieceLength = segmentEnd - (i + 1)
                    if pieceLength > 0 {
                        if pendingByteCount + pieceLength > maxLineBytes {
                            throw .tooLarge
                        }
                        reversedPieces.append(Data(buffer[(i + 1)..<segmentEnd]))
                        pendingByteCount += pieceLength
                    }

                    let lineStart = chunkStart + Int64(i + 1)
                    let isFinalNoNewline = !hasSeenAnyNewline && endOffset == fileSize && pendingLineEndOffset == fileSize
                    hasSeenAnyNewline = true

                    let control = try emitPendingLine(startOffset: lineStart, isFinalWithoutNewline: isFinalNoNewline)
                    bytesScanned = Int(min(Int64(Int.max), endOffset - lineStart))

                    pendingLineEndOffset = chunkStart + Int64(i + 1)
                    segmentEnd = i

                    if control == .stop {
                        return BackwardScanSummary(
                            reachedStartOfFile: lineStart == 0,
                            nextOffset: lineStart,
                            bytesScanned: bytesScanned,
                            stoppedByByteBudget: false
                        )
                    }
                    if bytesScanned >= maxBytesToScan && lineStart > 0 {
                        return BackwardScanSummary(
                            reachedStartOfFile: false,
                            nextOffset: lineStart,
                            bytesScanned: bytesScanned,
                            stoppedByByteBudget: true
                        )
                    }
                }
                i -= 1
            }

            if segmentEnd > 0 {
                if pendingByteCount + segmentEnd > maxLineBytes {
                    throw .tooLarge
                }
                reversedPieces.append(Data(buffer[0..<segmentEnd]))
                pendingByteCount += segmentEnd
            }
        }

        // Emit the first line of the file (at offset 0).
        let isFinalNoNewline = !hasSeenAnyNewline && endOffset == fileSize && pendingLineEndOffset == fileSize
        _ = try emitPendingLine(startOffset: 0, isFinalWithoutNewline: isFinalNoNewline)
        bytesScanned = Int(min(Int64(Int.max), endOffset))

        return BackwardScanSummary(
            reachedStartOfFile: true,
            nextOffset: 0,
            bytesScanned: bytesScanned,
            stoppedByByteBudget: false
        )
    }

    private func preadExact(into buffer: inout [UInt8], count: Int, offset: Int64) throws(ConversationFailure) -> Int {
        var total = 0
        while total < count {
            let n = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return pread(descriptor, base.advanced(by: total), count - total, off_t(offset + Int64(total)))
            }
            if n > 0 {
                total += n
            } else if n == 0 {
                return total
            } else if errno == EINTR {
                continue
            } else {
                throw .notRegularFile
            }
        }
        return total
    }

    private func isBlank(_ data: Data) -> Bool {
        for byte in data {
            if byte != 0x20 && byte != 0x09 && byte != 0x0D && byte != 0x0A {
                return false
            }
        }
        return true
    }

    private func trimTrailingCR(_ data: Data) -> Data {
        var end = data.endIndex
        while end > data.startIndex {
            let prev = data.index(before: end)
            if data[prev] == 0x0D {
                end = prev
            } else {
                break
            }
        }
        return end == data.endIndex ? data : Data(data[data.startIndex..<end])
    }
}

enum JSONLineParser {
    /// Parses a single JSON object line.
    /// Repairs unpaired UTF-16 surrogates (e.g. `\ud83d`) before giving up, so a truncated emoji in a tool output
    /// never aborts the entire conversation.
    /// Returns `nil` only when `allowTruncated` is true and the line is a half-written JSON object.
    static func parseObject(
        _ data: Data,
        allowTruncated: Bool
    ) throws(ConversationFailure) -> [String: Any]? {
        if let object = try? decodeJSONObject(data) {
            return object
        }

        // Fallback: repair unpaired UTF-16 surrogates inside JSON string literals.
        if let repaired = repairLoneJSONSurrogates(in: data) {
            if let object = try? decodeJSONObject(repaired) {
                return object
            }
        }

        if allowTruncated && startsWithObjectBrace(data) {
            return nil
        }

        throw .unknownFormat
    }

    /// Parses a full JSON payload (such as Codex `thread/turns/list`), repairing lone surrogates if needed.
    static func parsePayloadObject(_ data: Data) throws(ConversationFailure) -> [String: Any] {
        if let object = try? decodeJSONObject(data) {
            return object
        }
        if let repaired = repairLoneJSONSurrogates(in: data),
           let object = try? decodeJSONObject(repaired)
        {
            return object
        }
        throw .unknownFormat
    }

    private static func decodeJSONObject(_ data: Data) throws -> [String: Any] {
        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dictionary = parsed as? [String: Any] else {
            throw ConversationFailure.unknownFormat
        }
        return dictionary
    }

    private static func startsWithObjectBrace(_ data: Data) -> Bool {
        for byte in data {
            if byte == 0x20 || byte == 0x09 || byte == 0x0D {
                continue
            }
            return byte == 0x7B // '{'
        }
        return false
    }

    /// Replaces unpaired `\uD800`–`\uDFFF` escapes inside JSON strings with `\uFFFD`.
    /// Returns `nil` when no lone surrogates were found.
    static func repairLoneJSONSurrogates(in data: Data) -> Data? {
        let bytes = Array(data)
        let count = bytes.count
        var output: [UInt8]?
        var inString = false
        var escaped = false
        var i = 0

        func ensureOutput(copyingUpTo index: Int) {
            if output == nil {
                var buf: [UInt8] = []
                buf.reserveCapacity(count)
                buf.append(contentsOf: bytes[0..<index])
                output = buf
            }
        }

        let replacement: [UInt8] = [0x5C, 0x75, 0x46, 0x46, 0x46, 0x44] // \uFFFD

        while i < count {
            let b = bytes[i]
            if !inString {
                if b == 0x22 { // '"'
                    inString = true
                }
                output?.append(b)
                i += 1
                continue
            }

            if escaped {
                escaped = false
                output?.append(b)
                i += 1
                continue
            }

            if b == 0x22 { // closing '"'
                inString = false
                output?.append(b)
                i += 1
                continue
            }

            if b == 0x5C { // '\'
                if i + 5 < count, bytes[i + 1] == 0x75, // 'u'
                   let unit = parseHex4(bytes, at: i + 2)
                {
                    if (0xD800...0xDBFF).contains(unit) {
                        // High surrogate: keep only if immediately followed by a valid low surrogate.
                        if i + 11 < count,
                           bytes[i + 6] == 0x5C,
                           bytes[i + 7] == 0x75,
                           let low = parseHex4(bytes, at: i + 8),
                           (0xDC00...0xDFFF).contains(low)
                        {
                            output?.append(contentsOf: bytes[i..<(i + 12)])
                            i += 12
                            continue
                        }
                        ensureOutput(copyingUpTo: i)
                        output?.append(contentsOf: replacement)
                        i += 6
                        continue
                    } else if (0xDC00...0xDFFF).contains(unit) {
                        // Lone low surrogate.
                        ensureOutput(copyingUpTo: i)
                        output?.append(contentsOf: replacement)
                        i += 6
                        continue
                    }
                    output?.append(contentsOf: bytes[i..<(i + 6)])
                    i += 6
                    continue
                }
                escaped = true
                output?.append(b)
                i += 1
                continue
            }

            output?.append(b)
            i += 1
        }

        return output.map { Data($0) }
    }

    private static func parseHex4(_ bytes: [UInt8], at index: Int) -> UInt16? {
        guard let d0 = hexValue(bytes[index]),
              let d1 = hexValue(bytes[index + 1]),
              let d2 = hexValue(bytes[index + 2]),
              let d3 = hexValue(bytes[index + 3])
        else {
            return nil
        }
        return (UInt16(d0) << 12) | (UInt16(d1) << 8) | (UInt16(d2) << 4) | UInt16(d3)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
