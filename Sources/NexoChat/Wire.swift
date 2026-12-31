import Foundation

typealias WireObject = [String: Any]

enum WireID: Hashable, Sendable {
    case number(Int64)
    case string(String)

    init?(_ value: Any?) {
        if let text = value as? String, Wire.isID(text) {
            self = .string(text)
        } else if let number = value as? NSNumber,
                  !["c", "d", "f"].contains(String(cString: number.objCType)),
                  let integer = Int64(number.stringValue) {
            self = .number(integer)
        } else {
            return nil
        }
    }

    var value: Any {
        switch self {
        case .number(let number): number
        case .string(let text): text
        }
    }
}

enum Wire {
    static let textLimit = 128 << 10

    static func decode(_ bytes: Data) throws -> WireObject {
        guard bytes.count <= ChatAdapter.maximumLineBytes else { throw ChatError.limitExceeded }
        var line = bytes.last == 10 ? bytes.dropLast() : bytes
        if line.last == 13 { line = line.dropLast() }
        guard !line.contains(10), !line.contains(13), !line.contains(0), String(data: line, encoding: .utf8) != nil,
              line.first(where: { $0 != 32 && $0 != 9 }) == 123,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? WireObject else {
            throw ChatError.malformedLine
        }
        try checkObjectKeys(Array(line))
        return object
    }

    static func encode(_ object: WireObject) throws -> Data {
        guard let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            throw ChatError.invalidAction
        }
        guard line.count < ChatAdapter.maximumLineBytes else { throw ChatError.limitExceeded }
        return line + [10]
    }

    static func isID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 256 && text.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func id(_ value: Any?) throws -> String {
        let text = try field(value, limit: 256)
        guard isID(text) else { throw ChatError.malformedLine }
        return text
    }

    static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, String(cString: number.objCType) == "c" else { return nil }
        return number.boolValue
    }

    static func field(_ value: Any?, limit: Int) throws -> String {
        guard let text = value as? String else { throw ChatError.malformedLine }
        guard text.utf8.count <= limit else { throw ChatError.limitExceeded }
        return text
    }

    static func displayText(_ value: Any?) throws -> String {
        let text = try field(value, limit: textLimit)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 9, 10, 13: continue
            case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069:
                throw ChatError.malformedLine
            default: continue
            }
        }
        return text
    }
}

extension Wire {
    private enum Container {
        case array, object(Set<String>)
    }

    /// Foundation accepts duplicate keys. Reject them, including alternate spellings with JSON escapes.
    /// The preceding JSON parse has already verified the syntax.
    private static func checkObjectKeys(_ line: [UInt8]) throws {
        var stack: [Container] = []
        var index = 0
        var previous: UInt8?
        while index < line.count {
            let byte = line[index]
            index += 1
            if byte == 32 || byte == 9 { continue }
            let last = previous
            previous = byte
            switch byte {
            case 123: stack.append(.object([]))
            case 91: stack.append(.array)
            case 125, 93:
                // Some Foundation versions also accept trailing commas.
                guard last != 44 else { throw ChatError.malformedLine }
                switch (byte, stack.popLast()) {
                case (125, .object), (93, .array): break
                default: throw ChatError.malformedLine
                }
            case 34:
                let start = index
                var escaped = false
                while index < line.count, line[index] != 34 {
                    if line[index] == 92 {
                        escaped = true
                        index += 1
                    }
                    index += 1
                }
                guard index < line.count else { throw ChatError.malformedLine }
                let end = index
                index += 1
                while index < line.count, line[index] == 32 || line[index] == 9 { index += 1 }
                guard index < line.count, line[index] == 58 else { continue }
                guard end - start <= 1536 else { throw ChatError.limitExceeded }
                let key: String
                if escaped {
                    let decoded = try? JSONSerialization.jsonObject(
                        with: Data(line[(start - 1)...end]), options: [.fragmentsAllowed]
                    )
                    guard let value = decoded as? String else { throw ChatError.malformedLine }
                    key = value
                } else {
                    key = String(decoding: line[start..<end], as: UTF8.self)
                }
                guard key.utf8.count <= 256 else { throw ChatError.limitExceeded }
                guard case .object(var keys) = stack.popLast(), keys.insert(key).inserted else { throw ChatError.malformedLine }
                stack.append(.object(keys))
            default:
                continue
            }
        }
    }
}
