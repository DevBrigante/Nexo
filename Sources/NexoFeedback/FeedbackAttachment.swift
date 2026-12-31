import Foundation

/// The picture that goes with a feedback. What is not one of the three formats, or is too large, never becomes one.
public struct FeedbackAttachment: Equatable, Sendable {
    public enum Format: CaseIterable, Sendable {
        case png, jpeg, webp

        /// By the first bytes. The name of a file says nothing of what is in it. `wholeSize` is for when `data` is only its start.
        public init?(of data: Data, wholeSize: Int? = nil) {
            let start = [UInt8](data.prefix(12))
            if start.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
                self = .png
            } else if start.starts(with: [0xFF, 0xD8, 0xFF]) {
                self = .jpeg
            } else if start.count == 12, start.starts(with: Array("RIFF".utf8)), Array(start[8...]) == Array("WEBP".utf8),
                      // It says how much comes after these 8 bytes, and one that was cut has less.
                      start[4..<8].reversed().reduce(0, { $0 << 8 | Int($1) }) + 8 <= wholeSize ?? data.count {
                self = .webp
            } else {
                return nil
            }
        }

        public var contentType: String {
            switch self {
            case .png: "image/png"
            case .jpeg: "image/jpeg"
            case .webp: "image/webp"
            }
        }

        /// What a person calls it.
        public var name: String {
            switch self {
            case .png: "PNG"
            case .jpeg: "JPEG"
            case .webp: "WebP"
            }
        }

        /// The one a picture has outside this Mac. The name of the file may tell something about the person.
        public var neutralFileName: String {
            switch self {
            case .png: "print.png"
            case .jpeg: "print.jpg"
            case .webp: "print.webp"
            }
        }
    }

    public enum Problem: Error, Equatable, Sendable {
        case tooLarge(bytes: Int)
        case unknownFormat
    }

    /// 5 MB.
    public static let maxBytes = 5_242_880

    public let format: Format
    public let data: Data
    /// Shown in the form and never sent.
    public let localName: String

    public init(_ data: Data, localName: String? = nil) throws(Problem) {
        guard let format = Format(of: data) else { throw .unknownFormat }
        guard data.count <= Self.maxBytes else { throw .tooLarge(bytes: data.count) }
        self.format = format
        self.data = data
        self.localName = localName ?? format.neutralFileName
    }
}
