import AppKit
import ImageIO
import NexoFeedback
import NexoProtocol
import UniformTypeIdentifiers

/// An image that nothing changes any more, and that may go from one thread to another.
struct Picture: @unchecked Sendable {
    let image: CGImage
}

/// A picture that came to the form, and nobody looked at yet.
enum IncomingPrint: Sendable {
    /// Of the window of Nexo, just now.
    case window(Picture)
    case file(URL)
    case data(Data)

    static let dragTypes: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes
    /// The best one first. macOS also has a TIFF of whatever it has as a PNG.
    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .init(UTType.jpeg.identifier), .init(UTType.webP.identifier), .tiff,
    ]

    /// `nil` when there is no picture in it. While the person types, what also has a text is for the text.
    @MainActor
    init?(_ pasteboard: NSPasteboard, isTyping: Bool) {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let file = pasteboard.readObjects(forClasses: [NSURL.self], options: options)?.first as? URL {
            let isPicture = UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true
            guard isPicture || !isTyping else { return nil }
            self = .file(file)
            return
        }
        guard !isTyping || pasteboard.string(forType: .string)?.isEmpty != false,
              let type = pasteboard.availableType(from: Self.imageTypes), let data = pasteboard.data(forType: type) else { return nil }
        self = .data(data)
    }
}

/// A picture that may go, with what the form shows of it.
struct PreparedPrint: Sendable {
    let attachment: FeedbackAttachment
    let picture: Picture
}

/// Why a picture is not in the form.
enum PrintProblem: Error, Equatable {
    case notCaptured
    case tooLarge(name: String, bytes: Int)
    case unknownFormat(name: String)
}

/// Draws every picture again before it goes, so that nothing but its pixels leaves the Mac: not where it was taken, not with
/// what, and not by whom.
enum PrintPreparation {
    private typealias P = Metrics.Feedback.Picture
    static let windowName = "captura-janela"
    static let pastedName = "imagem-colada"

    static func prepare(_ incoming: IncomingPrint) -> Result<PreparedPrint, PrintProblem> {
        switch incoming {
        case .window(let picture):
            return prepared(picture.image, as: .png, name: windowName).map(Result.success) ?? .failure(.notCaptured)
        case .file(let url):
            let name = CleanName.withoutControls(url.lastPathComponent)
            return read(url, name: name).flatMap { data, format in
                guard let image = decode(data), let print = prepared(image, as: format, name: name) else {
                    return .failure(.unknownFormat(name: name))
                }
                return .success(print)
            }
        case .data(let data):
            // Another app put it there, maybe as a TIFF, and the person did not choose its size nor its format.
            let format = FeedbackAttachment.Format(of: data)
            if format != nil, data.count > FeedbackAttachment.maxBytes {
                return .failure(.tooLarge(name: pastedName, bytes: data.count))
            }
            guard let image = decode(data), let print = prepared(image, as: format ?? .png, name: pastedName) else {
                return .failure(.unknownFormat(name: pastedName))
            }
            return .success(print)
        }
    }

    /// Only a file, and never more of it than what may go.
    private static func read(_ url: URL, name: String) -> Result<(Data, FeedbackAttachment.Format), PrintProblem> {
        let url = url.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true,
              let file = try? FileHandle(forReadingFrom: url) else { return .failure(.unknownFormat(name: name)) }
        defer { try? file.close() }
        let limit = FeedbackAttachment.maxBytes
        guard let data = try? file.read(upToCount: limit + 1) else { return .failure(.unknownFormat(name: name)) }
        let size = data.count <= limit ? data.count : max(data.count, Int((try? file.seekToEnd()) ?? 0))
        guard let format = FeedbackAttachment.Format(of: data, wholeSize: size) else { return .failure(.unknownFormat(name: name)) }
        guard size <= limit else { return .failure(.tooLarge(name: name, bytes: size)) }
        return .success((data, format))
    }

    /// The first picture in it, turned as its camera says it should be.
    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int, let height = about[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= P.maxPixels / height else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height), kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// `name` comes without the ending for what has no file. macOS does not write WebP, and it goes as a PNG. What does not fit
    /// gets smaller until it does.
    private static func prepared(_ image: CGImage, as format: FeedbackAttachment.Format, name: String) -> PreparedPrint? {
        let shown = scaled(image, by: min(1, CGFloat(P.shownWidth) / CGFloat(image.width)), isOpaque: false)
        guard let shown else { return nil }
        func print(_ data: Data?) -> PreparedPrint? {
            guard let data, let format = FeedbackAttachment.Format(of: data) else { return nil }
            let whole = name.contains(".") ? name : "\(name).\(format == .jpeg ? "jpg" : "png")"
            return (try? FeedbackAttachment(data, localName: whole)).map { PreparedPrint(attachment: $0, picture: Picture(image: shown)) }
        }
        let isJPEG = format == .jpeg
        if let whole = scaled(image, by: 1, isOpaque: isJPEG),
           let result = print(encoded(whole, as: isJPEG ? .jpeg : .png, quality: P.jpegQuality)) { return result }
        var scale = CGFloat(1)
        while scale > P.smallest {
            if let smaller = scaled(image, by: scale, isOpaque: true),
               let result = print(encoded(smaller, as: .jpeg, quality: P.reducedQuality)) { return result }
            scale *= P.reduction
        }
        return nil
    }

    /// A new picture with the same pixels, in the colors of every screen. What is transparent in an opaque one becomes white.
    private static func scaled(_ image: CGImage, by scale: CGFloat, isOpaque: Bool) -> CGImage? {
        let width = max(1, Int((CGFloat(image.width) * scale).rounded())), height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
        guard let colors = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colors, bitmapInfo: alpha.rawValue
        ) else { return nil }
        let place = CGRect(x: 0, y: 0, width: width, height: height)
        if isOpaque {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(place)
        }
        context.interpolationQuality = .high
        context.draw(image, in: place)
        return context.makeImage()
    }

    private static func encoded(_ image: CGImage, as type: UTType, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
