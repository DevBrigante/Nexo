import Foundation

enum TextSanitizer {
    static let systemTags: Set<String> = [
        "system-reminder", "system-note", "bash-input", "bash-stdout", "bash-stderr", "bash-exit-code",
        "local-command-caveat", "local-command-stdout", "local-command-stderr",
        "command-name", "command-message", "command-args", "task-notification",
        "relay", "wake", "cross-session-message", "agent-message", "teammate-message",
        "environment_context", "turn_aborted", "skills_instructions", "user_instructions",
        "permissions", "collaboration_mode", "apps_instructions", "instructions",
        "fast_mode_info", "user-prompt-submit-hook", "ide_opened_file", "ide_selection",
        "user_shell_command", "skill", "user_request", "t3_code_instructions",
        "runtime_info", "additional_metadata", "user_settings_change", "pasted_content",
    ]

    static let claudeLocalOutputTags: Set<String> = [
        "bash-input", "bash-stdout", "bash-stderr", "bash-exit-code",
        "local-command-caveat", "local-command-stdout", "local-command-stderr",
        "task-notification", "system-reminder", "system-note",
        "relay", "wake", "cross-session-message", "agent-message", "teammate-message",
        "user-prompt-submit-hook",
    ]

    /// System wrappers measured as complete standalone user text items in Codex samples.
    static let codexWholeBlockTags: Set<String> = [
        "environment_context", "turn_aborted",
    ]

    private static let middleCutMarker = "\n[... trecho do meio cortado por limite de tamanho ...]\n"

    /// Strips terminal escapes, control chars, bidi overrides, and invisible spoilers while preserving
    /// accents (NFC/NFD) and emojis (ZWJ, skin tones, flags). Unterminated escapes strip only the control char.
    static func sanitize(_ input: String, allowNewlines: Bool) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)

        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            let v = scalar.value

            if v == 0x1B {
                i = matchEscapeSequence(scalars, from: i) ?? (i + 1); continue
            }
            if v == 0x9B {
                i = matchCSIBody(scalars, from: i + 1) ?? (i + 1); continue
            }
            if v == 0x9D || v == 0x90 || v == 0x98 || v == 0x9E || v == 0x9F {
                i = matchStringTerminated(scalars, from: i + 1, allowBEL: v == 0x9D) ?? (i + 1); continue
            }
            if v == 0x0D {
                i += (i + 1 < scalars.count && scalars[i + 1].value == 0x0A) ? 2 : 1
                output.append(allowNewlines ? "\n" : " "); continue
            }
            if v == 0x0A || v == 0x85 || v == 0x2028 || v == 0x2029 {
                output.append(allowNewlines ? "\n" : " "); i += 1; continue
            }
            if v == 0x09 {
                output.append(" "); i += 1; continue
            }
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) || isDisallowedInvisible(v) {
                i += 1; continue
            }
            if !allowNewlines && isExoticWhitespace(v) {
                output.append(" "); i += 1; continue
            }

            output.append(scalar)
            i += 1
        }
        return String(output)
    }

    static func sanitizeMultiline(_ input: String) -> String { sanitize(input, allowNewlines: true) }
    static func sanitizeSingleLine(_ input: String) -> String {
        sanitize(input, allowNewlines: false).trimmingCharacters(in: .whitespaces)
    }

    static func cleanAndNeutralizeSpeech(_ input: String) -> String {
        neutralizeSystemTags(sanitizeMultiline(input))
    }

    /// Single-pass O(N) replacement of `<` with `‹` (U+2039) on opening/closing known system tags.
    static func neutralizeSystemTags(_ input: String) -> String {
        guard input.contains("<") else { return input }
        let bytes = Array(input.utf8)
        let count = bytes.count
        var output: [UInt8]?
        let replacement: [UInt8] = [0xE2, 0x80, 0xB9] // ‹
        var i = 0

        while i < count {
            if bytes[i] == 0x3C {
                var nameStart = i + 1
                if nameStart < count && bytes[nameStart] == 0x2F { nameStart += 1 }
                var nameEnd = nameStart
                while nameEnd < count && isTagNameByte(bytes[nameEnd]) { nameEnd += 1 }
                if nameEnd > nameStart, nameEnd < count, isTagDelimiter(bytes[nameEnd]),
                   systemTags.contains(lowercaseASCII(bytes, nameStart, nameEnd)) {
                    if output == nil {
                        output = Array(bytes[0..<i])
                        output?.reserveCapacity(count + 16)
                    }
                    output?.append(contentsOf: replacement)
                    i += 1
                    continue
                }
            }
            output?.append(bytes[i])
            i += 1
        }
        return output.map { String(decoding: $0, as: UTF8.self) } ?? input
    }

    /// Unwraps `<pasted_content id="…">...</pasted_content id="…">` with explicit start and end markers in O(N) time.
    static func unwrapPastedContent(_ input: String, isPerson: Bool) -> String {
        let bytes = Array(input.utf8)
        let openNeedle = Array("<pasted_content".utf8)
        let closeNeedle = Array("</pasted_content".utf8)
        guard findASCIICaseInsensitive(openNeedle, in: bytes, from: 0) != nil else { return input }

        // Single linear pass to index all closing tags by optional `id="..."` and bare closes.
        var closesByID: [String: [(start: Int, end: Int)]] = [:]
        var bareCloses: [(start: Int, end: Int)] = []
        var scan = 0
        while let cStart = findASCIICaseInsensitive(closeNeedle, in: bytes, from: scan),
              let cEnd = bytes[cStart...].firstIndex(of: 0x3E) {
            let entry = (cStart, cEnd + 1)
            if let id = extractQuotedID(in: bytes, from: cStart + closeNeedle.count, to: cEnd) {
                closesByID[id, default: []].append(entry)
            } else {
                bareCloses.append(entry)
            }
            scan = cEnd + 1
        }
        guard !closesByID.isEmpty || !bareCloses.isEmpty else { return input }

        func nextTag(in list: [(start: Int, end: Int)], cursor: inout Int, after offset: Int) -> (start: Int, end: Int)? {
            while cursor < list.count && list[cursor].start < offset { cursor += 1 }
            return cursor < list.count ? list[cursor] : nil
        }

        let startLabel = isPerson ? "[Texto colado pela pessoa]" : "[Texto colado]"
        var idCursors: [String: Int] = [:]
        var bareCursor = 0
        var output = ""
        var pos = 0
        var found = false

        while pos < bytes.count {
            guard let oStart = findASCIICaseInsensitive(openNeedle, in: bytes, from: pos),
                  let oEnd = bytes[oStart...].firstIndex(of: 0x3E)
            else {
                output.append(String(decoding: bytes[pos..<bytes.count], as: UTF8.self))
                break
            }
            let bodyStart = oEnd + 1
            let openID = extractQuotedID(in: bytes, from: oStart + openNeedle.count, to: oEnd)
            let closeMatch: (start: Int, end: Int)?
            if let id = openID, let list = closesByID[id] {
                var c = idCursors[id, default: 0]
                let matched = nextTag(in: list, cursor: &c, after: bodyStart)
                idCursors[id] = c
                closeMatch = matched ?? nextTag(in: bareCloses, cursor: &bareCursor, after: bodyStart)
            } else {
                closeMatch = nextTag(in: bareCloses, cursor: &bareCursor, after: bodyStart)
            }
            guard let close = closeMatch else {
                output.append(String(decoding: bytes[pos..<bytes.count], as: UTF8.self))
                break
            }

            found = true
            let before = String(decoding: bytes[pos..<oStart], as: UTF8.self)
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output.append(before)
                if !output.hasSuffix("\n") { output.append("\n") }
            }
            let inner = String(decoding: bytes[bodyStart..<close.start], as: UTF8.self).trimmingCharacters(in: .newlines)
            if !output.isEmpty && !output.hasSuffix("\n") { output.append("\n") }
            output.append("\(startLabel)\n\(inner)\n[Fim do texto colado]")
            pos = close.end
        }
        return found ? output.trimmingCharacters(in: .whitespacesAndNewlines) : input
    }

    private static func findASCIICaseInsensitive(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        let n = needle.count
        guard n > 0, start + n <= haystack.count else { return nil }
        let limit = haystack.count - n
        let first = needle[0]
        var i = start
        while i <= limit {
            let b = haystack[i]
            if b == first || (b >= 0x41 && b <= 0x5A && b + 32 == first) {
                var j = 1
                while j < n {
                    let hb = haystack[i + j]
                    let lb = (hb >= 0x41 && hb <= 0x5A) ? hb + 32 : hb
                    if lb != needle[j] { break }
                    j += 1
                }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    private static func extractQuotedID(in bytes: [UInt8], from start: Int, to end: Int) -> String? {
        let needle: [UInt8] = [0x69, 0x64, 0x3D, 0x22] // id="
        guard start + 5 <= end else { return nil }
        let slice = Array(bytes[start..<end])
        guard let rel = findASCIICaseInsensitive(needle, in: slice, from: 0) else { return nil }
        let valStart = rel + needle.count
        guard let qEnd = slice[valStart...].firstIndex(of: 0x22) else { return nil }
        return String(decoding: slice[valStart..<qEnd], as: UTF8.self).lowercased()
    }

    /// Returns `true` iff the ENTIRE trimmed text is one balanced `<tag ...>...</tag>` for a tag in `tags`.
    /// Never matches when text exists outside or after the block (Bloqueador 6).
    static func isWholeSystemBlock(_ sanitized: String, tags: Set<String>) -> Bool {
        let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tag = leadingTagName(of: trimmed), tags.contains(tag) else { return false }
        let closeNeedle = "</\(tag)>"
        guard trimmed.lowercased().hasSuffix(closeNeedle) else { return false }

        // Ensure nesting of `tag` never drops to 0 before the very end of `trimmed`.
        let bytes = Array(trimmed.utf8)
        let count = bytes.count
        var depth = 0
        var i = 0
        while i < count {
            if bytes[i] == 0x3C {
                let closing = (i + 1 < count && bytes[i + 1] == 0x2F)
                let start = closing ? i + 2 : i + 1
                var end = start
                while end < count && isTagNameByte(bytes[end]) { end += 1 }
                if end > start, end < count, isTagDelimiter(bytes[end]),
                   lowercaseASCII(bytes, start, end) == tag {
                    var gt = end
                    while gt < count && bytes[gt] != 0x3E && bytes[gt] != 0x3C { gt += 1 }
                    if gt < count && bytes[gt] == 0x3E {
                        let selfClosing = !closing && bytes[gt - 1] == 0x2F
                        if !selfClosing {
                            depth += closing ? -1 : 1
                            if depth == 0 {
                                return gt + 1 == count
                            }
                            if depth < 0 { return false }
                        }
                        i = gt + 1
                        continue
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// Extracts text between the first `<tag>` and the LAST `</tag>` (case-insensitive) (Bloqueador 5).
    static func extractOuterTag(_ tag: String, from input: String) -> String? {
        guard let open = input.range(of: "<\(tag)>", options: [.caseInsensitive]),
              let close = input.range(of: "</\(tag)>", options: [.caseInsensitive, .backwards], range: open.upperBound..<input.endIndex)
        else { return nil }
        return String(input[open.upperBound..<close.lowerBound])
    }

    static func leadingTagName(of input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        guard bytes.count >= 3, bytes[0] == 0x3C else { return nil }
        var end = 1
        while end < bytes.count && isTagNameByte(bytes[end]) { end += 1 }
        guard end > 1, end < bytes.count, isTagDelimiter(bytes[end]) else { return nil }
        return lowercaseASCII(bytes, 1, end)
    }

    /// Caps one speech at `maxBytes` UTF-8 bytes by keeping the beginning and the end with an explicit middle-cut marker.
    static func clipSingleSpeech(_ text: String, maxBytes: Int) -> (text: String, wasCut: Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        let markerBytes = middleCutMarker.utf8.count
        guard maxBytes > markerBytes + 8 else {
            return (truncateUTF8(text, maxBytes: maxBytes), true)
        }
        let available = maxBytes - markerBytes
        let headBudget = available / 2
        let tailBudget = available - headBudget
        let head = truncateUTF8(text, maxBytes: headBudget)
        let tail = truncateUTF8Suffix(text, maxBytes: tailBudget)
        return (head + middleCutMarker + tail, true)
    }

    static func formatQuotedMetadata(_ input: String, maxBytes: Int) -> (quoted: String, wasTruncated: Bool) {
        let cleaned = sanitizeSingleLine(input)
        let body: String
        let wasTruncated: Bool
        if cleaned.utf8.count > maxBytes {
            body = truncateUTF8(cleaned, maxBytes: max(0, maxBytes - 3)) + "…"
            wasTruncated = true
        } else {
            body = cleaned
            wasTruncated = false
        }
        var out = "\""
        out.reserveCapacity(body.count + 2)
        for ch in body {
            if ch == "\\" { out.append("\\\\") }
            else if ch == "\"" { out.append("\\\"") }
            else { out.append(ch) }
        }
        out.append("\"")
        return (out, wasTruncated)
    }

    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var out = ""; var used = 0
        for ch in text {
            let n = ch.utf8.count
            if used + n > maxBytes { break }
            out.append(ch); used += n
        }
        return out
    }

    static func truncateUTF8Suffix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var used = 0
        var start = text.endIndex
        while start > text.startIndex {
            let prev = text.index(before: start)
            let n = text[prev].utf8.count
            if used + n > maxBytes { break }
            used += n
            start = prev
        }
        return String(text[start..<text.endIndex])
    }

    // MARK: - Private helpers

    private static func matchEscapeSequence(_ s: [UnicodeScalar], from idx: Int) -> Int? {
        let next = idx + 1
        guard next < s.count else { return nil }
        switch s[next].value {
        case 0x5B: return matchCSIBody(s, from: next + 1)
        case 0x5D: return matchStringTerminated(s, from: next + 1, allowBEL: true)
        case 0x50, 0x58, 0x5E, 0x5F: return matchStringTerminated(s, from: next + 1, allowBEL: false)
        case 0x20...0x2F:
            var j = next + 1
            while j < s.count && (0x20...0x2F).contains(s[j].value) { j += 1 }
            return (j < s.count && (0x30...0x7E).contains(s[j].value)) ? j + 1 : nil
        case 0x30...0x7E: return next + 1
        default: return nil
        }
    }

    private static func matchCSIBody(_ s: [UnicodeScalar], from start: Int) -> Int? {
        var j = start
        while j < s.count {
            let v = s[j].value
            if (0x40...0x7E).contains(v) { return j + 1 }
            if (0x20...0x3F).contains(v) { j += 1; continue }
            return nil
        }
        return nil
    }

    private static func matchStringTerminated(_ s: [UnicodeScalar], from start: Int, allowBEL: Bool) -> Int? {
        var j = start
        while j < s.count {
            let v = s[j].value
            if (allowBEL && v == 0x07) || v == 0x9C { return j + 1 }
            if v == 0x1B && j + 1 < s.count && s[j + 1].value == 0x5C { return j + 2 }
            if v == 0x0A || v == 0x0D || v == 0x1B || (v >= 0x80 && v <= 0x9F) { return nil }
            j += 1
        }
        return nil
    }

    private static func isDisallowedInvisible(_ v: UInt32) -> Bool {
        switch v {
        case 0x00AD, 0x061C, 0x115F, 0x1160, 0x200B, 0x200E, 0x200F,
             0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069,
             0x3164, 0xFEFF, 0xFFA0, 0xE0000...0xE007F, 0xE0100...0xE01EF:
            return true
        default: return false
        }
    }

    private static func isExoticWhitespace(_ v: UInt32) -> Bool {
        switch v {
        case 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    private static func isTagNameByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x5F
    }

    private static func isTagDelimiter(_ b: UInt8) -> Bool {
        b == 0x3E || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x2F
    }

    private static func lowercaseASCII(_ bytes: [UInt8], _ start: Int, _ end: Int) -> String {
        var out: [UInt8] = []; out.reserveCapacity(end - start)
        for i in start..<end {
            let b = bytes[i]
            out.append((b >= 0x41 && b <= 0x5A) ? b + 32 : b)
        }
        return String(decoding: out, as: UTF8.self)
    }
}
