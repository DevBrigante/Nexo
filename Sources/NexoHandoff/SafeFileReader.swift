#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

enum SafeFileReader {
    private static let chunkSize = 65_536

    /// Opens `url` without following symlinks, checks that it is a regular file owned by the current user,
    /// and reads it in chunks up to `maxBytes`.
    static func readRegularFile(_ url: URL, maxBytes: Int) throws(ConversationFailure) -> Data {
        guard url.isFileURL else {
            throw .notRegularFile
        }
        guard maxBytes >= 0 else {
            throw .tooLarge
        }

        let descriptor: Int32 = url.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else {
                errno = EINVAL
                return -1
            }
            return open(pointer, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }

        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR:
                throw .missing
            case ELOOP, EISDIR, ENXIO, EACCES, EPERM, EINVAL:
                throw .notRegularFile
            default:
                throw .notRegularFile
            }
        }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw .notRegularFile
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw .notRegularFile
        }
        guard info.st_uid == geteuid() else {
            throw .notRegularFile
        }
        guard info.st_size >= 0, Int64(info.st_size) <= Int64(maxBytes) else {
            throw .tooLarge
        }

        var result = Data()
        let initialCapacity = min(Int(info.st_size), maxBytes)
        if initialCapacity > 0 {
            result.reserveCapacity(initialCapacity)
        }

        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
                read(descriptor, rawBuffer.baseAddress, rawBuffer.count)
            }
            if bytesRead > 0 {
                if result.count + bytesRead > maxBytes {
                    throw .tooLarge
                }
                result.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw .notRegularFile
            }
        }

        return result
    }
}

enum JSONLines {
    /// Parses newline-delimited JSON objects.
    /// A half-written final line (without a trailing newline, while the CLI is still writing) is ignored.
    /// Any invalid JSON line earlier in the file throws `.unknownFormat`.
    static func parse(_ data: Data) throws(ConversationFailure) -> [[String: Any]] {
        if data.isEmpty {
            return []
        }

        let newline: UInt8 = 0x0A
        let endsWithNewline = data.last == newline

        var rawLines: [(slice: Data, hasNewline: Bool)] = []
        var start = data.startIndex
        var index = start
        while index < data.endIndex {
            if data[index] == newline {
                let slice = data[start..<index]
                if !isBlank(slice) {
                    rawLines.append((slice: slice, hasNewline: true))
                }
                start = data.index(after: index)
            }
            index = data.index(after: index)
        }
        if start < data.endIndex {
            let slice = data[start..<data.endIndex]
            if !isBlank(slice) {
                rawLines.append((slice: slice, hasNewline: endsWithNewline))
            }
        }

        var objects: [[String: Any]] = []
        objects.reserveCapacity(rawLines.count)

        for (lineIndex, item) in rawLines.enumerated() {
            let isLast = lineIndex == rawLines.count - 1
            let trimmed = trimTrailingCR(item.slice)
            do {
                let parsed = try JSONSerialization.jsonObject(with: Data(trimmed), options: [])
                guard let dictionary = parsed as? [String: Any] else {
                    throw ConversationFailure.unknownFormat
                }
                objects.append(dictionary)
            } catch let failure as ConversationFailure {
                throw failure
            } catch {
                // Only ignore a partial final line without a newline that started as a JSON object.
                if isLast, !item.hasNewline, startsWithObjectBrace(trimmed) {
                    continue
                }
                throw .unknownFormat
            }
        }

        return objects
    }

    private static func isBlank(_ slice: Data) -> Bool {
        for byte in slice {
            if byte != 0x20 && byte != 0x09 && byte != 0x0D && byte != 0x0A {
                return false
            }
        }
        return true
    }

    private static func trimTrailingCR(_ slice: Data) -> Data {
        var end = slice.endIndex
        while end > slice.startIndex {
            let previous = slice.index(before: end)
            if slice[previous] == 0x0D {
                end = previous
            } else {
                break
            }
        }
        return slice[slice.startIndex..<end]
    }

    private static func startsWithObjectBrace(_ slice: Data) -> Bool {
        for byte in slice {
            if byte == 0x20 || byte == 0x09 || byte == 0x0D {
                continue
            }
            return byte == 0x7B // '{'
        }
        return false
    }
}

enum TextFilters {
    /// System block tags injected by CLIs inside user messages that must never appear in handoff text.
    private static let systemTags: [String] = [
        "system-reminder",
        "local-command-caveat",
        "local-command-stdout",
        "local-command-stderr",
        "command-name",
        "command-message",
        "command-args",
        "task-notification",
        "environment_context",
        "skills_instructions",
        "user_instructions",
        "permissions",
        "collaboration_mode",
        "apps_instructions",
        "instructions",
        "fast_mode_info",
        "user-prompt-submit-hook",
        "ide_opened_file",
        "ide_selection",
        "t3_code_instructions",
        "runtime_info",
        "additional_metadata",
        "user_settings_change",
    ]

    /// Removes known CLI system wrapper blocks from user-supplied text.
    static func stripSystemBlocks(from text: String) -> String {
        var current = text
        var changed = true
        while changed {
            changed = false
            for tag in systemTags {
                if let stripped = removeTagBlocks(named: tag, from: current) {
                    current = stripped
                    changed = true
                }
            }
        }
        return current.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes `<tag ...>...</tag>` (case-insensitive) and unclosed leading `<tag ...>...` blocks.
    private static func removeTagBlocks(named tag: String, from input: String) -> String? {
        let openNeedle = "<\(tag)"
        guard input.range(of: openNeedle, options: [.caseInsensitive]) != nil else { return nil }

        let closeNeedle = "</\(tag)>"
        var output = ""
        var cursor = input.startIndex
        var modified = false

        while cursor < input.endIndex {
            guard let openRange = input.range(of: openNeedle, options: [.caseInsensitive], range: cursor..<input.endIndex) else {
                output.append(contentsOf: input[cursor..<input.endIndex])
                break
            }

            // Ensure the tag name ends with whitespace, '>', or '/'.
            let afterName = openRange.upperBound
            guard afterName < input.endIndex else {
                output.append(contentsOf: input[cursor..<input.endIndex])
                break
            }
            let nextChar = input[afterName]
            guard nextChar == ">" || nextChar == " " || nextChar == "\t" || nextChar == "\n" || nextChar == "/" else {
                let advance = input.index(after: openRange.lowerBound)
                output.append(contentsOf: input[cursor..<advance])
                cursor = advance
                continue
            }

            // Find the closing '>' of the opening tag.
            guard let openClose = input.range(of: ">", range: afterName..<input.endIndex) else {
                let prefix = input[cursor..<openRange.lowerBound]
                if prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    modified = true
                    break
                }
                output.append(contentsOf: input[cursor..<input.endIndex])
                break
            }

            let isSelfClosing = input[input.index(before: openClose.lowerBound)] == "/"
            if isSelfClosing {
                output.append(contentsOf: input[cursor..<openRange.lowerBound])
                cursor = openClose.upperBound
                modified = true
                continue
            }

            if let closeRange = input.range(of: closeNeedle, options: [.caseInsensitive], range: openClose.upperBound..<input.endIndex) {
                output.append(contentsOf: input[cursor..<openRange.lowerBound])
                cursor = closeRange.upperBound
                modified = true
            } else {
                // Unclosed system tag: strip through the end so system text cannot leak.
                output.append(contentsOf: input[cursor..<openRange.lowerBound])
                modified = true
                break
            }
        }

        return modified ? output : nil
    }

    static func parseISO8601(_ value: String) -> Date? {
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? withFraction.parse(value) {
            return date
        }
        let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        return try? standard.parse(value)
    }
}
