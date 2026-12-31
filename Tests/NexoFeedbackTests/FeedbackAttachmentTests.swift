import Foundation
import NexoFeedback
import Testing

/// The first bytes of each format, and then nothing that matters.
enum Pictures {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 5, 6, 7])
    static let webp = Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WEBPVP8 ".utf8)

    static func of(_ format: FeedbackAttachment.Format) -> Data {
        switch format {
        case .png: png
        case .jpeg: jpeg
        case .webp: webp
        }
    }
}

struct FeedbackAttachmentTests {
    @Test(arguments: FeedbackAttachment.Format.allCases)
    func `the first bytes say the format, and the name outside the Mac is neutral`(format: FeedbackAttachment.Format) throws {
        let attachment = try FeedbackAttachment(Pictures.of(format), localName: "minha-pasta.gif")
        #expect(attachment.format == format && attachment.localName == "minha-pasta.gif")
        #expect(["print.png", "print.jpg", "print.webp"].contains(format.neutralFileName))
        #expect(try FeedbackAttachment(Pictures.of(format)).localName == format.neutralFileName)
    }

    @Test(arguments: [
        Data(), Data([0x89]), Data("GIF89a".utf8), Data("<svg></svg>".utf8), Data("%PDF-1.7".utf8), Data("RIFF1234WAVE".utf8),
        Data("RIFF1234WEB".utf8), Data([0xFF, 0xD8]), Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A]),
    ])
    func `anything else is no picture, whatever its name`(data: Data) {
        #expect(throws: FeedbackAttachment.Problem.unknownFormat) { try FeedbackAttachment(data, localName: "print.png") }
    }

    @Test func `a WebP that was cut is no picture`() {
        let webp = Pictures.webp
        #expect(FeedbackAttachment.Format(of: webp + Data([0])) == .webp && FeedbackAttachment.Format(of: webp.dropLast()) == .webp)
        for size in [[9, 0, 0, 0], [0, 1, 0, 0], [0xFF, 0xFF, 0xFF, 0xFF]] as [[UInt8]] {
            let cut = webp.prefix(4) + Data(size) + webp.dropFirst(8)
            #expect(FeedbackAttachment.Format(of: cut) == nil)
            #expect(throws: FeedbackAttachment.Problem.unknownFormat) { try FeedbackAttachment(cut) }
        }
        // Only its start was read.
        #expect(FeedbackAttachment.Format(of: webp.prefix(12)) == .webp)
        let long = webp.prefix(4) + Data([0, 1, 0, 0]) + webp.dropFirst(8)
        #expect(FeedbackAttachment.Format(of: long, wholeSize: 264) == .webp && FeedbackAttachment.Format(of: long, wholeSize: 263) == nil)
    }

    /// `Data` keeps the positions of what it was cut from.
    @Test func `a piece of something larger is read from its own start`() {
        let cut = (Data(count: 40) + Pictures.webp).dropFirst(40)
        #expect(FeedbackAttachment.Format(of: cut) == .webp)
    }

    @Test func `5 MB fit, and one more byte does not`() throws {
        let limit = 5_242_880
        #expect(FeedbackAttachment.maxBytes == limit)
        let full = Pictures.png + Data(count: limit - Pictures.png.count)
        #expect(try FeedbackAttachment(full).data.count == limit)
        #expect(throws: FeedbackAttachment.Problem.tooLarge(bytes: limit + 1)) { try FeedbackAttachment(full + Data([0])) }
    }
}
