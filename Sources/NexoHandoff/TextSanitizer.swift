import Foundation

enum TextSanitizer {
    /// Known CLI / harness wrapper tags that must never arrive live to the next agent.
    static let systemTags: Set<String> = [
        "system-reminder",
        "system-note",
        "bash-input",
        "bash-stdout",
        "bash-stderr",
        "bash-exit-code",
        "local-command-caveat",
        "local-command-stdout",
        "local-command-stderr",
        "command-name",
        "command-message",
        "command-args",
        "task-notification",
        "relay",
        "wake",
        "cross-session-message",
        "agent-message",
        "teammate-message",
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
        "user_shell_command",
        "skill",
        "user_request",
        "t3_code_instructions",
        "runtime_info",
        "additional_metadata",
        "user_settings_change",
        "pasted_content",
    ]

    /// Tags that indicate a Claude CLI-generated command/output/system wrapper when present at the root of a record.
    static let claudeLocalOutputTags: Set<String> = [
        "bash-input",
        "bash-stdout",
        "bash-stderr",
        "bash-exit-code",
        "local-command-caveat",
        "local-command-stdout",
        "local-command-stderr",
        "task-notification",
        "system-reminder",
        "system-note",
        "relay",
        "wake",
        "cross-session-message",
        "agent-message",
        "teammate-message",
        "user-prompt-submit-hook",
    ]

    static let codexSystemWrapperTags: Set<String> = [
        "environment_context",
        "skills_instructions",
        "user_instructions",
        "permissions",
        "collaboration_mode",
        "apps_instructions",
        "instructions",
        "system-reminder",
        "user_shell_command",
        "skill",
    ]

    static let antigravityWrapperTags: Set<String> = [
        "t3_code_instructions",
        "runtime_info",
        "additional_metadata",
        "user_settings_change",
        "system-reminder",
    ]

    /// Sanitizes control characters, terminal escape sequences, bidi overrides, and invisible spoilers
    /// while preserving accents (NFC and NFD) and emojis (including ZWJ sequences, skin tones, flags).
    /// When an escape sequence lacks a valid terminator, only the control character itself is stripped.
    static func sanitize(_ input: String, allowNewlines: Bool) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)

        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            let value = scalar.value

            // ESC-based escape sequences.
            if value == 0x1B {
                if let end = matchEscapeSequence(scalars, from: i) {
                    i = end
                } else {
                    // Unterminated escape: remove only the ESC control character.
                    i += 1
                }
                continue
            }

            // 8-bit C1 CSI (0x9B).
            if value == 0x9B {
                if let end = matchCSIBody(scalars, from: i + 1) {
                    i = end
                } else {
                    // Unterminated C1 CSI: remove only the control scalar.
                    i += 1
                }
                continue
            }

            // 8-bit C1 string-terminated sequences (OSC 0x9D, DCS 0x90, SOS 0x98, PM 0x9E, APC 0x9F).
            if value == 0x9D || value == 0x90 || value == 0x98 || value == 0x9E || value == 0x9F {
                if let end = matchStringTerminatedBody(scalars, from: i + 1, allowBEL: value == 0x9D) {
                    i = end
                } else {
                    // Unterminated C1 control (e.g. mojibake 0x9D): remove ONLY the control character.
                    i += 1
                }
                continue
            }

            // Normalize line breaks.
            if value == 0x0D {
                if i + 1 < scalars.count && scalars[i + 1].value == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                output.append(allowNewlines ? "\n" : " ")
                continue
            }
            if value == 0x0A || value == 0x85 || value == 0x2028 || value == 0x2029 {
                output.append(allowNewlines ? "\n" : " ")
                i += 1
                continue
            }

            // Convert horizontal tab to ASCII space.
            if value == 0x09 {
                output.append(" ")
                i += 1
                continue
            }

            // Drop remaining C0, DEL, and C1 control scalars.
            if value < 0x20 || value == 0x7F || (value >= 0x80 && value <= 0x9F) {
                i += 1
                continue
            }

            // Drop bidi controls, invisible fillers, Unicode tags, and supplementary variation selectors.
            if isDisallowedInvisibleScalar(value) {
                i += 1
                continue
            }

            // In single-line metadata (branch, file path, agent name), normalize exotic Unicode spaces to ASCII space.
            if !allowNewlines && isExoticWhitespace(value) {
                output.append(" ")
                i += 1
                continue
            }

            output.append(scalar)
            i += 1
        }

        return String(output)
    }

    static func sanitizeMultiline(_ input: String) -> String {
        sanitize(input, allowNewlines: true)
    }

    static func sanitizeSingleLine(_ input: String) -> String {
        sanitize(input, allowNewlines: false).trimmingCharacters(in: .whitespaces)
    }

    /// Cleans control/invisible characters FIRST, then neutralizes opening and closing tags for known system markers
    /// by replacing `<` with `‹` (U+2039) in a single O(N) pass.
    static func cleanAndNeutralizeSpeech(_ input: String) -> String {
        let cleaned = sanitizeMultiline(input)
        return neutralizeSystemTags(cleaned)
    }

    /// Replaces `<` with `‹` on any opening or closing tag whose name is in `systemTags` (case-insensitive).
    /// Runs in O(N) time with a single pass over the string.
    static func neutralizeSystemTags(_ input: String) -> String {
        guard input.contains("<") else { return input }

        let bytes = Array(input.utf8)
        let count = bytes.count
        var output: [UInt8]?
        let replacement: [UInt8] = [0xE2, 0x80, 0xB9] // U+2039 '‹'
        var i = 0

        while i < count {
            if bytes[i] == 0x3C { // '<'
                var nameStart = i + 1
                if nameStart < count && bytes[nameStart] == 0x2F { // '/'
                    nameStart += 1
                }
                var nameEnd = nameStart
                while nameEnd < count && isTagNameByte(bytes[nameEnd]) {
                    nameEnd += 1
                }
                if nameEnd > nameStart, nameEnd < count {
                    let delimiter = bytes[nameEnd]
                    if delimiter == 0x3E || delimiter == 0x20 || delimiter == 0x09 || delimiter == 0x0A || delimiter == 0x2F {
                        let name = lowercaseASCII(bytes, from: nameStart, to: nameEnd)
                        if systemTags.contains(name) {
                            if output == nil {
                                output = []
                                output?.reserveCapacity(count + 16)
                                output?.append(contentsOf: bytes[0..<i])
                            }
                            output?.append(contentsOf: replacement)
                            i += 1
                            continue
                        }
                    }
                }
            }
            output?.append(bytes[i])
            i += 1
        }

        if let output {
            return String(decoding: output, as: UTF8.self)
        }
        return input
    }

    /// Strips ONLY properly closed (and nested) blocks matching `tags` in a single O(N) pass using a stack.
    /// Unclosed opening tags are left untouched so user text mentioning `<permissions>` is never truncated.
    /// Expects `input` to have been cleaned with `sanitizeMultiline` first.
    static func stripBalancedTagBlocks(_ input: String, tags: Set<String>) -> String {
        guard input.contains("<") else { return input }

        let bytes = Array(input.utf8)
        let count = bytes.count

        struct Token {
            let start: Int
            let end: Int
            let name: String
            let isClosing: Bool
            let isSelfClosing: Bool
        }

        // Single O(N) tokenization of matching tags.
        var tokens: [Token] = []
        var i = 0
        while i < count {
            if bytes[i] == 0x3C { // '<'
                let isClosing = (i + 1 < count && bytes[i + 1] == 0x2F)
                let nameStart = isClosing ? i + 2 : i + 1
                var nameEnd = nameStart
                while nameEnd < count && isTagNameByte(bytes[nameEnd]) {
                    nameEnd += 1
                }
                if nameEnd > nameStart, nameEnd < count {
                    let afterName = bytes[nameEnd]
                    if afterName == 0x3E || afterName == 0x20 || afterName == 0x09 || afterName == 0x0A || afterName == 0x2F {
                        let name = lowercaseASCII(bytes, from: nameStart, to: nameEnd)
                        if tags.contains(name) {
                            // Find closing '>' of this tag (bounded to reasonable tag header length).
                            var closeAngle = nameEnd
                            while closeAngle < count && bytes[closeAngle] != 0x3E && bytes[closeAngle] != 0x3C {
                                closeAngle += 1
                            }
                            if closeAngle < count && bytes[closeAngle] == 0x3E {
                                let isSelfClosing = !isClosing && closeAngle > nameStart && bytes[closeAngle - 1] == 0x2F
                                if !isClosing || closeAngle == nameEnd {
                                    tokens.append(Token(
                                        start: i,
                                        end: closeAngle + 1,
                                        name: name,
                                        isClosing: isClosing,
                                        isSelfClosing: isSelfClosing
                                    ))
                                    i = closeAngle + 1
                                    continue
                                }
                            }
                        }
                    }
                }
            }
            i += 1
        }

        guard !tokens.isEmpty else { return input }

        // Match opening and closing tags in O(T) using per-tag stacks, collecting ranges to delete.
        var openStacks: [String: [Int]] = [:]
        var removeRanges: [(Int, Int)] = []

        for token in tokens {
            if token.isSelfClosing {
                removeRanges.append((token.start, token.end))
            } else if !token.isClosing {
                openStacks[token.name, default: []].append(token.start)
            } else {
                if var stack = openStacks[token.name], let openStart = stack.popLast() {
                    openStacks[token.name] = stack
                    removeRanges.append((openStart, token.end))
                }
            }
        }

        guard !removeRanges.isEmpty else { return input }

        // Merge overlapping/nested removal ranges in O(R log R).
        removeRanges.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 > rhs.1
        }
        var merged: [(Int, Int)] = []
        for range in removeRanges {
            if let last = merged.last, range.0 <= last.1 {
                if range.1 > last.1 {
                    merged[merged.count - 1].1 = range.1
                }
            } else {
                merged.append(range)
            }
        }

        var output: [UInt8] = []
        output.reserveCapacity(count)
        var cursor = 0
        for (start, end) in merged {
            if start > cursor {
                output.append(contentsOf: bytes[cursor..<start])
            }
            cursor = max(cursor, end)
        }
        if cursor < count {
            output.append(contentsOf: bytes[cursor..<count])
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// Unwraps `<pasted_content id="…">...</pasted_content id="…">` (or `</pasted_content>`) blocks
    /// into plain text labeled as pasted by the person, without discarding the pasted content.
    /// Runs in a single linear pass. Expects `input` to have been cleaned with `sanitizeMultiline` first.
    static func unwrapPastedContent(_ input: String) -> String {
        guard input.range(of: "<pasted_content", options: [.caseInsensitive]) != nil else {
            return input
        }

        let openPrefix = "<pasted_content"
        let closePrefix = "</pasted_content"
        var output = ""
        var cursor = input.startIndex
        var foundAny = false

        while cursor < input.endIndex {
            guard let openStart = input.range(of: openPrefix, options: [.caseInsensitive], range: cursor..<input.endIndex),
                  let openEnd = input.range(of: ">", range: openStart.upperBound..<input.endIndex)
            else {
                output.append(contentsOf: input[cursor..<input.endIndex])
                break
            }

            let openHeader = String(input[openStart.lowerBound..<openEnd.upperBound])
            let idAttr = extractIDAttribute(from: openHeader)

            // Look for matching closing tag: `</pasted_content id="ID">` if id exists, else `</pasted_content>`.
            let closeStart: Range<String.Index>?
            if let idAttr {
                let exactClose = "</pasted_content id=\"\(idAttr)\">"
                closeStart = input.range(of: exactClose, options: [.caseInsensitive], range: openEnd.upperBound..<input.endIndex)
                    ?? input.range(of: closePrefix, options: [.caseInsensitive], range: openEnd.upperBound..<input.endIndex)
            } else {
                closeStart = input.range(of: closePrefix, options: [.caseInsensitive], range: openEnd.upperBound..<input.endIndex)
            }

            guard let closeRangeStart = closeStart,
                  let closeEnd = input.range(of: ">", range: closeRangeStart.lowerBound..<input.endIndex)
            else {
                output.append(contentsOf: input[cursor..<input.endIndex])
                break
            }

            foundAny = true
            let before = input[cursor..<openStart.lowerBound]
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output.append(contentsOf: before)
                if !output.hasSuffix("\n") {
                    output.append("\n")
                }
            }

            let inner = String(input[openEnd.upperBound..<closeRangeStart.lowerBound])
                .trimmingCharacters(in: .newlines)
            if !output.isEmpty && !output.hasSuffix("\n") {
                output.append("\n")
            }
            output.append("[Texto colado pela pessoa]\n")
            output.append(inner)
            cursor = closeEnd.upperBound
        }

        return foundAny ? output.trimmingCharacters(in: .whitespacesAndNewlines) : input
    }

    private static func extractIDAttribute(from header: String) -> String? {
        guard let idRange = header.range(of: "id=\"", options: [.caseInsensitive]),
              let endQuote = header.range(of: "\"", range: idRange.upperBound..<header.endIndex)
        else {
            return nil
        }
        return String(header[idRange.upperBound..<endQuote.lowerBound])
    }

    /// Extracts the inner text of `<tag>...</tag>` (matching the outermost pair) when present.
    /// Expects `input` to have been cleaned with `sanitizeMultiline` first.
    static func extractTagContent(_ tag: String, from input: String) -> String? {
        let lowerTag = tag.lowercased()
        let openNeedle = "<\(lowerTag)>"
        let closeNeedle = "</\(lowerTag)>"
        guard let openRange = input.range(of: openNeedle, options: [.caseInsensitive]),
              let closeRange = input.range(of: closeNeedle, options: [.caseInsensitive, .backwards], range: openRange.upperBound..<input.endIndex)
        else {
            return nil
        }
        return String(input[openRange.upperBound..<closeRange.lowerBound])
    }

    /// Returns the lowercased leading tag name if `input` (after trimming whitespace) begins with `<tag...>`
    /// where `tag` is an ASCII tag name.
    static func leadingTagName(of input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        guard bytes.count >= 3, bytes[0] == 0x3C else { return nil }
        var end = 1
        while end < bytes.count && isTagNameByte(bytes[end]) {
            end += 1
        }
        guard end > 1, end < bytes.count else { return nil }
        let delimiter = bytes[end]
        guard delimiter == 0x3E || delimiter == 0x20 || delimiter == 0x09 || delimiter == 0x0A || delimiter == 0x2F else {
            return nil
        }
        return lowercaseASCII(bytes, from: 1, to: end)
    }

    /// Formats single-line metadata (branch or file path) inside double quotes with escaped quotes/backslashes
    /// and a bounded UTF-8 length.
    static func formatQuotedMetadata(_ input: String, maxBytes: Int) -> (quoted: String, wasTruncated: Bool) {
        let cleaned = sanitizeSingleLine(input)
        let truncated: String
        let wasTruncated: Bool
        if cleaned.utf8.count > maxBytes {
            let ellipsis = "…"
            let budget = max(0, maxBytes - ellipsis.utf8.count)
            truncated = truncateUTF8(cleaned, maxBytes: budget) + ellipsis
            wasTruncated = true
        } else {
            truncated = cleaned
            wasTruncated = false
        }

        var escaped = "\""
        escaped.reserveCapacity(truncated.count + 2)
        for ch in truncated {
            if ch == "\\" {
                escaped.append("\\\\")
            } else if ch == "\"" {
                escaped.append("\\\"")
            } else {
                escaped.append(ch)
            }
        }
        escaped.append("\"")
        return (escaped, wasTruncated)
    }

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting any extended grapheme cluster.
    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes {
            return text
        }
        var result = ""
        var used = 0
        for character in text {
            let count = character.utf8.count
            if used + count > maxBytes {
                break
            }
            result.append(character)
            used += count
        }
        return result
    }

    static func parseISO8601(_ value: String) -> Date? {
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? withFraction.parse(value) {
            return date
        }
        let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        return try? standard.parse(value)
    }

    // MARK: - Escape Matching (returns nil when unterminated)

    private static func matchEscapeSequence(_ scalars: [UnicodeScalar], from escIndex: Int) -> Int? {
        let next = escIndex + 1
        guard next < scalars.count else {
            return nil
        }
        let code = scalars[next].value
        switch code {
        case 0x5B: // CSI: ESC [
            return matchCSIBody(scalars, from: next + 1)
        case 0x5D: // OSC: ESC ]
            return matchStringTerminatedBody(scalars, from: next + 1, allowBEL: true)
        case 0x50, 0x58, 0x5E, 0x5F: // DCS (P), SOS (X), PM (^), APC (_)
            return matchStringTerminatedBody(scalars, from: next + 1, allowBEL: false)
        case 0x20...0x2F: // nF escape sequence
            var j = next + 1
            while j < scalars.count && (0x20...0x2F).contains(scalars[j].value) {
                j += 1
            }
            if j < scalars.count && (0x30...0x7E).contains(scalars[j].value) {
                return j + 1
            }
            return nil
        case 0x30...0x7E: // Standard 2-byte ESC sequence
            return next + 1
        default:
            return nil
        }
    }

    private static func matchCSIBody(_ scalars: [UnicodeScalar], from start: Int) -> Int? {
        var j = start
        while j < scalars.count {
            let v = scalars[j].value
            if (0x40...0x7E).contains(v) {
                return j + 1
            }
            if (0x20...0x3F).contains(v) {
                j += 1
                continue
            }
            // Non-CSI byte before final byte: not a valid CSI sequence.
            return nil
        }
        return nil
    }

    private static func matchStringTerminatedBody(_ scalars: [UnicodeScalar], from start: Int, allowBEL: Bool) -> Int? {
        var j = start
        while j < scalars.count {
            let v = scalars[j].value
            if allowBEL && v == 0x07 {
                return j + 1
            }
            if v == 0x9C { // 8-bit ST
                return j + 1
            }
            if v == 0x1B && j + 1 < scalars.count && scalars[j + 1].value == 0x5C { // ESC \
                return j + 2
            }
            j += 1
        }
        // Unterminated: caller must strip only the control character itself.
        return nil
    }

    private static func isDisallowedInvisibleScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x00AD: // Soft hyphen
            return true
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: // Bidi controls
            return true
        case 0x115F, 0x1160, 0x3164, 0xFFA0: // Hangul invisible fillers
            return true
        case 0x200B, 0x2060...0x2064: // ZWSP, Word Joiner, invisible operators
            return true
        case 0xFEFF: // BOM / ZWNBSP
            return true
        case 0xE0000...0xE007F: // Unicode tag characters
            return true
        case 0xE0100...0xE01EF: // Variation Selectors Supplement
            return true
        default:
            return false
        }
    }

    private static func isExoticWhitespace(_ value: UInt32) -> Bool {
        switch value {
        case 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    private static func isTagNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // '-'
            || byte == 0x5F // '_'
    }

    private static func lowercaseASCII(_ bytes: [UInt8], from start: Int, to end: Int) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        for idx in start..<end {
            let b = bytes[idx]
            if b >= 0x41 && b <= 0x5A {
                out.append(b + 32)
            } else {
                out.append(b)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
