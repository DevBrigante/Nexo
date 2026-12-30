import AppKit
import CoreGraphics
import Foundation

/// Parsed vector artwork from the strict SVG subset used by Nexo's icons:
/// `<svg viewBox>`, `<defs>`, `<linearGradient gradientUnits="userSpaceOnUse">`, `<radialGradient gradientUnits="userSpaceOnUse">`,
/// `<stop offset stop-color>`, and `<path d fill [fill-opacity]>` with absolute `M L C Z` path commands.
///
/// Any unsupported element, attribute, gradient unit, color format, or path command is rejected with an explicit reason so
/// swapping an artwork file never silently renders an incomplete icon.
final class VectorDrawing: @unchecked Sendable {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let maxPixelDimension = 2048

    enum ParseError: Error, Equatable, CustomStringConvertible, Sendable {
        case emptyData
        case invalidXML(String)
        case unsupportedElement(String)
        case invalidNesting(String)
        case unsupportedAttribute(element: String, attribute: String)
        case invalidAttribute(element: String, attribute: String, detail: String)
        case unsupportedGradientUnits(String)
        case duplicateGradient(String)
        case unsupportedPathCommand(String)
        case invalidPathData(String)
        case unknownGradient(String)
        case unexpectedText
        case missingPaths

        var description: String {
            switch self {
            case .emptyData: "empty SVG data"
            case .invalidXML(let detail): "invalid XML (\(detail))"
            case .unsupportedElement(let name): "unsupported element <\(name)>"
            case .invalidNesting(let detail): "invalid SVG structure (\(detail))"
            case .unsupportedAttribute(let element, let attribute):
                "unsupported attribute '\(attribute)' on <\(element)>"
            case .invalidAttribute(let element, let attribute, let detail):
                "invalid attribute '\(attribute)' on <\(element)> (\(detail))"
            case .unsupportedGradientUnits(let value): "unsupported gradientUnits '\(value)'"
            case .duplicateGradient(let id): "duplicate gradient id '\(id)'"
            case .unsupportedPathCommand(let command): "unsupported path command '\(command)'"
            case .invalidPathData(let detail): "invalid path data (\(detail))"
            case .unknownGradient(let id): "unknown gradient '#\(id)'"
            case .unexpectedText: "unexpected text content"
            case .missingPaths: "SVG contains no paths"
            }
        }
    }

    struct Color: Equatable, Sendable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        func cgColor(alpha: CGFloat = 1) -> CGColor {
            let clamped = min(max(alpha, 0), 1)
            let components: [CGFloat] = [r, g, b, clamped]
            return CGColor(colorSpace: VectorDrawing.srgb, components: components) ?? CGColor(gray: 0, alpha: 0)
        }
    }

    struct GradientStop: Equatable, Sendable {
        let offset: CGFloat
        let color: Color
    }

    struct LinearGradient: @unchecked Sendable {
        let start: CGPoint
        let end: CGPoint
        let stops: [GradientStop]
        let cgGradient: CGGradient?

        init(start: CGPoint, end: CGPoint, stops: [GradientStop]) {
            self.start = start
            self.end = end
            self.stops = stops
            self.cgGradient = VectorDrawing.makeCGGradient(from: stops)
        }
    }

    struct RadialGradient: @unchecked Sendable {
        let center: CGPoint
        let radius: CGFloat
        let stops: [GradientStop]
        let cgGradient: CGGradient?

        init(center: CGPoint, radius: CGFloat, stops: [GradientStop]) {
            self.center = center
            self.radius = radius
            self.stops = stops
            self.cgGradient = VectorDrawing.makeCGGradient(from: stops)
        }
    }

    enum Fill: Sendable {
        case solid(Color)
        case linear(LinearGradient)
        case radial(RadialGradient)
    }

    struct Element: @unchecked Sendable {
        let path: CGPath
        let fill: Fill
        let opacity: CGFloat
    }

    struct AlignedTarget: Equatable, Sendable {
        let userRect: CGRect
        let deviceRect: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static let snapEpsilon: CGFloat = 1e-6

    let viewBox: CGRect
    let elements: [Element]

    init(viewBox: CGRect, elements: [Element]) {
        self.viewBox = viewBox
        self.elements = elements
    }

    static func parseResult(_ data: Data) -> Result<VectorDrawing, ParseError> {
        guard !data.isEmpty else { return .failure(.emptyData) }
        let delegate = SVGParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let ok = parser.parse()
        if let error = delegate.error {
            return .failure(error)
        }
        guard ok else {
            let reason = parser.parserError?.localizedDescription ?? "parse failed"
            return .failure(.invalidXML(reason))
        }
        return delegate.build()
    }

    static func parse(_ data: Data) -> VectorDrawing? {
        if case .success(let drawing) = parseResult(data) { return drawing }
        return nil
    }

    /// Renders the artwork upright into an sRGB RGBA bitmap of the requested pixel dimensions.
    func render(pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        let width = min(Self.maxPixelDimension, max(1, pixelWidth))
        let height = min(Self.maxPixelDimension, max(1, pixelHeight))
        guard viewBox.width > 0, viewBox.height > 0 else { return nil }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.interpolationQuality = .high
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))

        // Map SVG coordinates (y pointing down) onto the bitmap context (y pointing up) so the CGImage is upright.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(
            x: CGFloat(width) / viewBox.width,
            y: -CGFloat(height) / viewBox.height
        )
        context.translateBy(x: -viewBox.minX, y: -viewBox.minY)

        for element in elements {
            draw(element, in: context)
        }
        return context.makeImage()
    }

    /// Draws the vector paths directly into `context` inside `rect` (useful as a direct reference without intermediate bitmap).
    func drawDirect(in rect: CGRect, context: CGContext, isFlipped: Bool) {
        guard rect.width > 0, rect.height > 0, viewBox.width > 0, viewBox.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        if isFlipped {
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / viewBox.width, y: rect.height / viewBox.height)
        } else {
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: rect.width / viewBox.width, y: -rect.height / viewBox.height)
        }
        context.translateBy(x: -viewBox.minX, y: -viewBox.minY)
        for element in elements {
            draw(element, in: context)
        }
    }

    /// Returns whether the rendered bitmap contains at least one visible (non-transparent) pixel.
    static func hasVisiblePixel(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 3, to: bytes.count, by: 4).contains(where: { bytes[$0] > 0 })
    }

    /// Draws an upright `CGImage` into `rect`, compensating when the current AppKit context is flipped.
    static func draw(_ image: CGImage, in rect: CGRect, context: CGContext, isFlipped: Bool) {
        guard rect.width > 0, rect.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.interpolationQuality = .high
        if isFlipped {
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        } else {
            context.draw(image, in: rect)
        }
    }

    /// Rounds a positive pixel dimension to the nearest integer, absorbing small floating-point error.
    static func snapDimension(_ value: CGFloat) -> Int {
        guard value.isFinite, value > 0 else { return 1 }
        return min(maxPixelDimension, max(1, Int((value - snapEpsilon).rounded())))
    }

    /// Rounds a device-space pixel boundary to an integer, absorbing small floating-point error.
    static func snapCoordinate(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return (value - snapEpsilon).rounded()
    }

    /// Snaps `rect` to integer device pixels centered on `rect` so cached bitmaps blit 1:1 without fractional
    /// resampling or shifting the icon center by more than half a pixel.
    static func deviceAlignedTarget(for rect: CGRect, in context: CGContext) -> AlignedTarget {
        let device = context.convertToDeviceSpace(rect).standardized
        let pixelWidth = snapDimension(device.width)
        let pixelHeight = snapDimension(device.height)
        let minX = snapCoordinate(device.midX - CGFloat(pixelWidth) / 2)
        let minY = snapCoordinate(device.midY - CGFloat(pixelHeight) / 2)
        let snappedDevice = CGRect(
            x: minX,
            y: minY,
            width: CGFloat(pixelWidth),
            height: CGFloat(pixelHeight)
        )
        let snappedUser = context.convertToUserSpace(snappedDevice).standardized
        return AlignedTarget(
            userRect: snappedUser,
            deviceRect: snappedDevice,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
    }

    private func draw(_ element: Element, in context: CGContext) {
        guard element.opacity > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }

        switch element.fill {
        case .solid(let color):
            context.setFillColor(color.cgColor(alpha: element.opacity))
            context.addPath(element.path)
            context.fillPath()

        case .linear(let gradient):
            guard let cgGradient = gradient.cgGradient else { return }
            if element.opacity < 1 { context.setAlpha(element.opacity) }
            context.addPath(element.path)
            context.clip()
            context.drawLinearGradient(
                cgGradient,
                start: gradient.start,
                end: gradient.end,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )

        case .radial(let gradient):
            guard let cgGradient = gradient.cgGradient else { return }
            if element.opacity < 1 { context.setAlpha(element.opacity) }
            context.addPath(element.path)
            context.clip()
            context.drawRadialGradient(
                cgGradient,
                startCenter: gradient.center,
                startRadius: 0,
                endCenter: gradient.center,
                endRadius: max(0, gradient.radius),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
    }

    private static func makeCGGradient(from stops: [GradientStop]) -> CGGradient? {
        guard !stops.isEmpty else { return nil }
        let normalized = stops.count == 1
            ? [GradientStop(offset: 0, color: stops[0].color), GradientStop(offset: 1, color: stops[0].color)]
            : stops
        let colors = normalized.map { $0.color.cgColor() }
        let locations = normalized.map(\.offset)
        return CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locations)
    }
}

/// Parses SVG files and caches rendered bitmaps by resource name and pixel dimensions, up to a fixed capacity.
final class VectorArtStore: @unchecked Sendable {
    struct BitmapKey: Hashable, Sendable {
        let file: String
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private enum CachedDrawing {
        case loaded(VectorDrawing)
        case missing

        var drawing: VectorDrawing? {
            if case .loaded(let drawing) = self { return drawing }
            return nil
        }
    }

    static let defaultBitmapLimit = 64
    static let shared = VectorArtStore()

    private let lock = NSLock()
    private let bitmapLimit: Int
    private let loadData: @Sendable (String) -> Data?
    private var drawings: [String: CachedDrawing] = [:]
    private var bitmaps: [BitmapKey: CGImage] = [:]
    private var order: [BitmapKey] = []

    init(
        bitmapLimit: Int = VectorArtStore.defaultBitmapLimit,
        loadData: @escaping @Sendable (String) -> Data? = { file in
            guard let url = Resources.iconURL(file) else { return nil }
            return try? Data(contentsOf: url)
        }
    ) {
        self.bitmapLimit = max(0, bitmapLimit)
        self.loadData = loadData
    }

    func drawing(named file: String) -> VectorDrawing? {
        if let cached = lock.withLock({ drawings[file] }) {
            return cached.drawing
        }
        let parsed = loadData(file).flatMap(VectorDrawing.parse)
        let entry: CachedDrawing = parsed.map(CachedDrawing.loaded) ?? .missing
        return lock.withLock {
            if let existing = drawings[file] {
                return existing.drawing
            }
            drawings[file] = entry
            return parsed
        }
    }

    func image(named file: String, pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        let width = min(VectorDrawing.maxPixelDimension, max(1, pixelWidth))
        let height = min(VectorDrawing.maxPixelDimension, max(1, pixelHeight))
        let key = BitmapKey(file: file, pixelWidth: width, pixelHeight: height)

        if let hit = lock.withLock({ () -> CGImage? in
            guard let existing = bitmaps[key] else { return nil }
            touch(key)
            return existing
        }) {
            return hit
        }

        guard let drawing = drawing(named: file),
              let rendered = drawing.render(pixelWidth: width, pixelHeight: height)
        else { return nil }

        guard bitmapLimit > 0 else { return rendered }
        lock.withLock {
            if bitmaps[key] == nil {
                bitmaps[key] = rendered
                order.append(key)
                while order.count > bitmapLimit {
                    let oldest = order.removeFirst()
                    bitmaps.removeValue(forKey: oldest)
                }
            } else {
                touch(key)
            }
        }
        return rendered
    }

    var cachedBitmapCount: Int {
        lock.withLock { bitmaps.count }
    }

    var cachedDrawingCount: Int {
        lock.withLock { drawings.count }
    }

    func containsBitmap(file: String, pixelWidth: Int, pixelHeight: Int) -> Bool {
        let key = BitmapKey(
            file: file,
            pixelWidth: min(VectorDrawing.maxPixelDimension, max(1, pixelWidth)),
            pixelHeight: min(VectorDrawing.maxPixelDimension, max(1, pixelHeight))
        )
        return lock.withLock { bitmaps[key] != nil }
    }

    func clearCache() {
        lock.withLock {
            drawings.removeAll()
            bitmaps.removeAll()
            order.removeAll()
        }
    }

    private func touch(_ key: BitmapKey) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
    }
}

// MARK: - Strict SVG XML & Path Parsing

private final class SVGParserDelegate: NSObject, XMLParserDelegate {
    private enum PendingGradient {
        case linear(id: String, start: CGPoint, end: CGPoint, stops: [VectorDrawing.GradientStop])
        case radial(id: String, center: CGPoint, radius: CGFloat, stops: [VectorDrawing.GradientStop])

        mutating func append(_ stop: VectorDrawing.GradientStop) {
            switch self {
            case .linear(let id, let start, let end, var stops):
                stops.append(stop)
                self = .linear(id: id, start: start, end: end, stops: stops)
            case .radial(let id, let center, let radius, var stops):
                stops.append(stop)
                self = .radial(id: id, center: center, radius: radius, stops: stops)
            }
        }
    }

    private struct RawPath {
        let path: CGPath
        let fill: String
        let opacity: CGFloat
    }

    private static let svgAttributes: Set<String> = ["xmlns", "width", "height", "viewBox"]
    private static let linearGradientAttributes: Set<String> = ["id", "gradientUnits", "x1", "y1", "x2", "y2"]
    private static let radialGradientAttributes: Set<String> = ["id", "gradientUnits", "cx", "cy", "r"]
    private static let stopAttributes: Set<String> = ["offset", "stop-color"]
    private static let pathAttributes: Set<String> = ["d", "fill", "fill-opacity"]

    var error: VectorDrawing.ParseError?
    private var stack: [String] = []
    private var hasRootSVG = false
    private var viewBox: CGRect?
    private var gradients: [String: VectorDrawing.Fill] = [:]
    private var currentGradient: PendingGradient?
    private var rawPaths: [RawPath] = []

    private func fail(_ reason: VectorDrawing.ParseError, parser: XMLParser) {
        if error == nil { error = reason }
        parser.abortParsing()
    }

    private func validateAttributes(
        _ attributes: [String: String],
        allowed: Set<String>,
        element: String,
        parser: XMLParser
    ) -> Bool {
        for key in attributes.keys.sorted() where !allowed.contains(key) {
            fail(.unsupportedAttribute(element: element, attribute: key), parser: parser)
            return false
        }
        return true
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard error == nil else { return }
        let parent = stack.last

        switch elementName {
        case "svg":
            guard parent == nil, !hasRootSVG else {
                fail(.invalidNesting("<svg> must be the single root element"), parser: parser)
                return
            }
            guard validateAttributes(attributeDict, allowed: Self.svgAttributes, element: "svg", parser: parser) else {
                return
            }
            guard let vb = attributeDict["viewBox"], let parsed = Self.parseViewBox(vb) else {
                fail(.invalidAttribute(element: "svg", attribute: "viewBox", detail: "required 4-number positive viewBox"), parser: parser)
                return
            }
            for dim in ["width", "height"] {
                if let text = attributeDict[dim] {
                    guard let value = Self.parseNumber(text), value > 0 else {
                        fail(.invalidAttribute(element: "svg", attribute: dim, detail: "must be a positive number"), parser: parser)
                        return
                    }
                }
            }
            hasRootSVG = true
            viewBox = parsed

        case "defs":
            guard parent == "svg" else {
                fail(.invalidNesting("<defs> must be inside <svg>"), parser: parser)
                return
            }
            guard validateAttributes(attributeDict, allowed: [], element: "defs", parser: parser) else { return }

        case "linearGradient":
            guard parent == "defs" else {
                fail(.invalidNesting("<linearGradient> must be inside <defs>"), parser: parser)
                return
            }
            guard validateAttributes(
                attributeDict, allowed: Self.linearGradientAttributes, element: "linearGradient", parser: parser
            ) else { return }
            guard let id = attributeDict["id"], !id.isEmpty else {
                fail(.invalidAttribute(element: "linearGradient", attribute: "id", detail: "required"), parser: parser)
                return
            }
            guard gradients[id] == nil else {
                fail(.duplicateGradient(id), parser: parser)
                return
            }
            guard let units = attributeDict["gradientUnits"] else {
                fail(.invalidAttribute(element: "linearGradient", attribute: "gradientUnits", detail: "required userSpaceOnUse"), parser: parser)
                return
            }
            guard units == "userSpaceOnUse" else {
                fail(.unsupportedGradientUnits(units), parser: parser)
                return
            }
            guard let x1 = Self.parseNumber(attributeDict["x1"]),
                  let y1 = Self.parseNumber(attributeDict["y1"]),
                  let x2 = Self.parseNumber(attributeDict["x2"]),
                  let y2 = Self.parseNumber(attributeDict["y2"])
            else {
                fail(.invalidAttribute(element: "linearGradient", attribute: "x1/y1/x2/y2", detail: "required numbers"), parser: parser)
                return
            }
            currentGradient = .linear(id: id, start: CGPoint(x: x1, y: y1), end: CGPoint(x: x2, y: y2), stops: [])

        case "radialGradient":
            guard parent == "defs" else {
                fail(.invalidNesting("<radialGradient> must be inside <defs>"), parser: parser)
                return
            }
            guard validateAttributes(
                attributeDict, allowed: Self.radialGradientAttributes, element: "radialGradient", parser: parser
            ) else { return }
            guard let id = attributeDict["id"], !id.isEmpty else {
                fail(.invalidAttribute(element: "radialGradient", attribute: "id", detail: "required"), parser: parser)
                return
            }
            guard gradients[id] == nil else {
                fail(.duplicateGradient(id), parser: parser)
                return
            }
            guard let units = attributeDict["gradientUnits"] else {
                fail(.invalidAttribute(element: "radialGradient", attribute: "gradientUnits", detail: "required userSpaceOnUse"), parser: parser)
                return
            }
            guard units == "userSpaceOnUse" else {
                fail(.unsupportedGradientUnits(units), parser: parser)
                return
            }
            guard let cx = Self.parseNumber(attributeDict["cx"]),
                  let cy = Self.parseNumber(attributeDict["cy"]),
                  let r = Self.parseNumber(attributeDict["r"]),
                  r >= 0
            else {
                fail(.invalidAttribute(element: "radialGradient", attribute: "cx/cy/r", detail: "required numbers with r >= 0"), parser: parser)
                return
            }
            currentGradient = .radial(id: id, center: CGPoint(x: cx, y: cy), radius: r, stops: [])

        case "stop":
            guard parent == "linearGradient" || parent == "radialGradient", currentGradient != nil else {
                fail(.invalidNesting("<stop> must be inside a gradient"), parser: parser)
                return
            }
            guard validateAttributes(attributeDict, allowed: Self.stopAttributes, element: "stop", parser: parser) else {
                return
            }
            guard let offset = Self.parseUnitNumber(attributeDict["offset"]) else {
                fail(.invalidAttribute(element: "stop", attribute: "offset", detail: "must be a number in 0...1"), parser: parser)
                return
            }
            guard let colorText = attributeDict["stop-color"], let color = Self.parseHexColor(colorText) else {
                fail(.invalidAttribute(element: "stop", attribute: "stop-color", detail: "must be #RGB or #RRGGBB"), parser: parser)
                return
            }
            currentGradient?.append(VectorDrawing.GradientStop(offset: offset, color: color))

        case "path":
            guard parent == "svg" else {
                fail(.invalidNesting("<path> must be a direct child of <svg>"), parser: parser)
                return
            }
            guard validateAttributes(attributeDict, allowed: Self.pathAttributes, element: "path", parser: parser) else {
                return
            }
            guard let d = attributeDict["d"] else {
                fail(.invalidAttribute(element: "path", attribute: "d", detail: "required"), parser: parser)
                return
            }
            let path: CGPath
            switch SVGPathParser.parse(d) {
            case .success(let parsed): path = parsed
            case .failure(let pathError):
                fail(pathError, parser: parser)
                return
            }
            guard let fill = attributeDict["fill"], !fill.isEmpty else {
                fail(.invalidAttribute(element: "path", attribute: "fill", detail: "required"), parser: parser)
                return
            }
            let opacity: CGFloat
            if let opacityText = attributeDict["fill-opacity"] {
                guard let parsed = Self.parseUnitNumber(opacityText) else {
                    fail(.invalidAttribute(element: "path", attribute: "fill-opacity", detail: "must be a number in 0...1"), parser: parser)
                    return
                }
                opacity = parsed
            } else {
                opacity = 1
            }
            rawPaths.append(RawPath(path: path, fill: fill, opacity: opacity))

        default:
            fail(.unsupportedElement(elementName), parser: parser)
            return
        }

        stack.append(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard error == nil else { return }
        if string.contains(where: { !$0.isWhitespace }) {
            fail(.unexpectedText, parser: parser)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard error == nil else { return }
        _ = stack.popLast()
        switch elementName {
        case "linearGradient":
            guard case .linear(let id, let start, let end, let stops) = currentGradient, !stops.isEmpty else {
                fail(.invalidNesting("<linearGradient> must contain at least one <stop>"), parser: parser)
                return
            }
            gradients[id] = .linear(VectorDrawing.LinearGradient(start: start, end: end, stops: stops))
            currentGradient = nil

        case "radialGradient":
            guard case .radial(let id, let center, let radius, let stops) = currentGradient, !stops.isEmpty else {
                fail(.invalidNesting("<radialGradient> must contain at least one <stop>"), parser: parser)
                return
            }
            gradients[id] = .radial(VectorDrawing.RadialGradient(center: center, radius: radius, stops: stops))
            currentGradient = nil

        default:
            break
        }
    }

    func build() -> Result<VectorDrawing, VectorDrawing.ParseError> {
        if let error { return .failure(error) }
        guard hasRootSVG, let viewBox, viewBox.width > 0, viewBox.height > 0 else {
            return .failure(.invalidNesting("missing root <svg>"))
        }
        guard !rawPaths.isEmpty else { return .failure(.missingPaths) }

        var elements: [VectorDrawing.Element] = []
        elements.reserveCapacity(rawPaths.count)
        for raw in rawPaths {
            let resolved: VectorDrawing.Fill
            if raw.fill.hasPrefix("url(#"), raw.fill.hasSuffix(")") {
                let id = String(raw.fill.dropFirst(5).dropLast())
                guard let gradient = gradients[id] else {
                    return .failure(.unknownGradient(id))
                }
                resolved = gradient
            } else if let color = Self.parseHexColor(raw.fill) {
                resolved = .solid(color)
            } else {
                return .failure(.invalidAttribute(element: "path", attribute: "fill", detail: "must be #RGB, #RRGGBB, or url(#id)"))
            }
            elements.append(VectorDrawing.Element(path: raw.path, fill: resolved, opacity: raw.opacity))
        }
        return .success(VectorDrawing(viewBox: viewBox, elements: elements))
    }

    private static func parseViewBox(_ text: String) -> CGRect? {
        let numbers = text
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { Double($0) }
        guard numbers.count == 4, numbers[2] > 0, numbers[3] > 0 else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }

    private static func parseNumber(_ text: String?) -> CGFloat? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let value = Double(raw), value.isFinite
        else { return nil }
        return CGFloat(value)
    }

    private static func parseUnitNumber(_ text: String?) -> CGFloat? {
        guard let value = parseNumber(text), value >= 0, value <= 1 else { return nil }
        return value
    }

    private static func parseHexColor(_ text: String) -> VectorDrawing.Color? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        switch hex.count {
        case 3:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = CGFloat(((value >> 8) & 0xF) * 17) / 255
            let g = CGFloat(((value >> 4) & 0xF) * 17) / 255
            let b = CGFloat((value & 0xF) * 17) / 255
            return VectorDrawing.Color(r: r, g: g, b: b)
        case 6:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = CGFloat((value >> 16) & 0xFF) / 255
            let g = CGFloat((value >> 8) & 0xFF) / 255
            let b = CGFloat(value & 0xFF) / 255
            return VectorDrawing.Color(r: r, g: g, b: b)
        default:
            return nil
        }
    }
}

/// Parses SVG path data using only the absolute `M`, `L`, `C`, and `Z` commands present in Nexo's artwork.
private enum SVGPathParser {
    static func parse(_ data: String) -> Result<CGPath, VectorDrawing.ParseError> {
        let bytes = Array(data.utf8)
        var index = 0
        let count = bytes.count

        func skipSeparators() {
            while index < count {
                let c = bytes[index]
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x2C {
                    index += 1
                } else {
                    break
                }
            }
        }

        func isLetter(_ byte: UInt8) -> Bool {
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
        }

        func nextNumber() -> CGFloat? {
            skipSeparators()
            guard index < count else { return nil }
            let start = index
            if bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            var hasDigits = false
            while index < count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                hasDigits = true
                index += 1
            }
            if index < count, bytes[index] == 0x2E {
                index += 1
                while index < count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    hasDigits = true
                    index += 1
                }
            }
            guard hasDigits else { return nil }
            guard let text = String(bytes: bytes[start..<index], encoding: .utf8),
                  let value = Double(text), value.isFinite
            else { return nil }
            return CGFloat(value)
        }

        func hasMoreNumbers() -> Bool {
            skipSeparators()
            guard index < count else { return false }
            let c = bytes[index]
            return (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2B || c == 0x2E
        }

        let path = CGMutablePath()
        var command: UInt8 = 0

        skipSeparators()
        while index < count {
            if isLetter(bytes[index]) {
                command = bytes[index]
                index += 1
            } else if command == 0 {
                return .failure(.invalidPathData("expected command before coordinates"))
            }

            switch command {
            case 0x4D: // M
                guard let x = nextNumber(), let y = nextNumber() else {
                    return .failure(.invalidPathData("M requires 2 coordinates"))
                }
                path.move(to: CGPoint(x: x, y: y))
                // Subsequent coordinate pairs after M are implicit L.
                command = 0x4C

            case 0x4C: // L
                guard let x = nextNumber(), let y = nextNumber() else {
                    return .failure(.invalidPathData("L requires 2 coordinates"))
                }
                path.addLine(to: CGPoint(x: x, y: y))

            case 0x43: // C
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else {
                    return .failure(.invalidPathData("C requires 6 coordinates"))
                }
                path.addCurve(
                    to: CGPoint(x: x, y: y),
                    control1: CGPoint(x: x1, y: y1),
                    control2: CGPoint(x: x2, y: y2)
                )

            case 0x5A: // Z
                path.closeSubpath()
                command = 0

            default:
                let name = String(UnicodeScalar(command))
                return .failure(.unsupportedPathCommand(name))
            }

            if command != 0, !hasMoreNumbers() {
                command = 0
            }
            skipSeparators()
        }

        guard !path.isEmpty else { return .failure(.invalidPathData("empty path")) }
        return .success(path.copy() ?? path)
    }
}
