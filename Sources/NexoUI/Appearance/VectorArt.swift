import AppKit
import CoreGraphics
import Foundation

/// Parsed vector artwork from a flat SVG (`<svg>`, `<defs>`, `<linearGradient>`, `<radialGradient>`, `<stop>`, `<path>`).
///
/// Renders directly through Core Graphics so linear gradients, radial gradients, and `fill-opacity` match the design across
/// every zoom level and display scale without relying on undocumented AppKit SVG loading.
final class VectorDrawing: @unchecked Sendable {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let maxPixelDimension = 2048

    struct Color: Equatable, Sendable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        func cgColor(alphaMultiplier: CGFloat = 1) -> CGColor {
            let clamped = min(max(a * alphaMultiplier, 0), 1)
            let components: [CGFloat] = [r, g, b, clamped]
            return CGColor(colorSpace: VectorDrawing.srgb, components: components) ?? CGColor(gray: 0, alpha: 0)
        }
    }

    struct GradientStop: Equatable, Sendable {
        let offset: CGFloat
        let color: Color
    }

    enum GradientUnits: Equatable, Sendable {
        case userSpaceOnUse
        case objectBoundingBox
    }

    struct LinearGradient: @unchecked Sendable {
        let units: GradientUnits
        let start: CGPoint
        let end: CGPoint
        let stops: [GradientStop]
        let cgGradient: CGGradient?

        init(units: GradientUnits, start: CGPoint, end: CGPoint, stops: [GradientStop]) {
            self.units = units
            self.start = start
            self.end = end
            self.stops = stops
            self.cgGradient = VectorDrawing.makeCGGradient(from: stops)
        }
    }

    struct RadialGradient: @unchecked Sendable {
        let units: GradientUnits
        let center: CGPoint
        let focal: CGPoint
        let radius: CGFloat
        let stops: [GradientStop]
        let cgGradient: CGGradient?

        init(units: GradientUnits, center: CGPoint, focal: CGPoint, radius: CGFloat, stops: [GradientStop]) {
            self.units = units
            self.center = center
            self.focal = focal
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
        let fillRule: CGPathFillRule
    }

    let viewBox: CGRect
    let elements: [Element]

    init(viewBox: CGRect, elements: [Element]) {
        self.viewBox = viewBox
        self.elements = elements
    }

    static func parse(_ data: Data) -> VectorDrawing? {
        guard !data.isEmpty else { return nil }
        let delegate = SVGParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed else { return nil }
        return delegate.build()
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

    struct AlignedTarget: Equatable, Sendable {
        let userRect: CGRect
        let deviceRect: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static let snapEpsilon: CGFloat = 1e-6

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
            context.setFillColor(color.cgColor(alphaMultiplier: element.opacity))
            context.addPath(element.path)
            context.fillPath(using: element.fillRule)

        case .linear(let gradient):
            guard let cgGradient = gradient.cgGradient else { return }
            if element.opacity < 1 { context.setAlpha(element.opacity) }
            context.addPath(element.path)
            context.clip(using: element.fillRule)
            if gradient.units == .objectBoundingBox {
                let box = element.path.boundingBoxOfPath
                guard !box.isEmpty else { return }
                context.translateBy(x: box.minX, y: box.minY)
                context.scaleBy(x: box.width, y: box.height)
            }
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
            context.clip(using: element.fillRule)
            if gradient.units == .objectBoundingBox {
                let box = element.path.boundingBoxOfPath
                guard !box.isEmpty else { return }
                context.translateBy(x: box.minX, y: box.minY)
                context.scaleBy(x: box.width, y: box.height)
            }
            context.drawRadialGradient(
                cgGradient,
                startCenter: gradient.focal,
                startRadius: 0,
                endCenter: gradient.center,
                endRadius: max(0, gradient.radius),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
    }

    private static func makeCGGradient(from stops: [GradientStop]) -> CGGradient? {
        guard !stops.isEmpty else { return nil }
        let normalized: [GradientStop]
        if stops.count == 1 {
            normalized = [
                GradientStop(offset: 0, color: stops[0].color),
                GradientStop(offset: 1, color: stops[0].color),
            ]
        } else {
            normalized = stops
        }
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

    static let defaultBitmapLimit = 64
    static let shared = VectorArtStore()

    private enum CachedDrawing {
        case loaded(VectorDrawing)
        case missing

        var drawing: VectorDrawing? {
            if case .loaded(let drawing) = self { return drawing }
            return nil
        }
    }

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

// MARK: - SVG XML & Path Parsing

private final class SVGParserDelegate: NSObject, XMLParserDelegate {
    private enum PendingGradient {
        case linear(id: String, units: VectorDrawing.GradientUnits, start: CGPoint, end: CGPoint, stops: [VectorDrawing.GradientStop])
        case radial(id: String, units: VectorDrawing.GradientUnits, center: CGPoint, focal: CGPoint, radius: CGFloat, stops: [VectorDrawing.GradientStop])

        mutating func append(_ stop: VectorDrawing.GradientStop) {
            switch self {
            case .linear(let id, let units, let start, let end, var stops):
                stops.append(stop)
                self = .linear(id: id, units: units, start: start, end: end, stops: stops)
            case .radial(let id, let units, let center, let focal, let radius, var stops):
                stops.append(stop)
                self = .radial(id: id, units: units, center: center, focal: focal, radius: radius, stops: stops)
            }
        }
    }

    private struct RawPath {
        let path: CGPath
        let fill: String
        let opacity: CGFloat
        let fillRule: CGPathFillRule
    }

    var failed = false
    private var hasRootSVG = false
    private var viewBox: CGRect?
    private var gradients: [String: VectorDrawing.Fill] = [:]
    private var currentGradient: PendingGradient?
    private var rawPaths: [RawPath] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard !failed else { return }
        switch elementName {
        case "svg":
            hasRootSVG = true
            if let vb = attributeDict["viewBox"] {
                guard let parsed = Self.parseViewBox(vb) else { failed = true; return }
                viewBox = parsed
            } else if let w = Self.parseNumber(attributeDict["width"]), let h = Self.parseNumber(attributeDict["height"]),
                      w > 0, h > 0 {
                viewBox = CGRect(x: 0, y: 0, width: w, height: h)
            } else {
                failed = true
            }

        case "defs":
            break

        case "linearGradient":
            guard let id = attributeDict["id"], !id.isEmpty else { failed = true; return }
            let units = Self.parseUnits(attributeDict["gradientUnits"])
            let x1 = Self.parseCoordinate(attributeDict["x1"], default: 0)
            let y1 = Self.parseCoordinate(attributeDict["y1"], default: 0)
            let x2 = Self.parseCoordinate(attributeDict["x2"], default: 1)
            let y2 = Self.parseCoordinate(attributeDict["y2"], default: 0)
            guard let x1, let y1, let x2, let y2 else { failed = true; return }
            currentGradient = .linear(id: id, units: units, start: CGPoint(x: x1, y: y1), end: CGPoint(x: x2, y: y2), stops: [])

        case "radialGradient":
            guard let id = attributeDict["id"], !id.isEmpty else { failed = true; return }
            let units = Self.parseUnits(attributeDict["gradientUnits"])
            let cx = Self.parseCoordinate(attributeDict["cx"], default: 0.5)
            let cy = Self.parseCoordinate(attributeDict["cy"], default: 0.5)
            let r = Self.parseCoordinate(attributeDict["r"], default: 0.5)
            let fx = attributeDict["fx"].flatMap { Self.parseCoordinate($0, default: 0.5) } ?? cx
            let fy = attributeDict["fy"].flatMap { Self.parseCoordinate($0, default: 0.5) } ?? cy
            guard let cx, let cy, let r, let fx, let fy else { failed = true; return }
            currentGradient = .radial(
                id: id, units: units, center: CGPoint(x: cx, y: cy), focal: CGPoint(x: fx, y: fy), radius: r, stops: []
            )

        case "stop":
            guard currentGradient != nil,
                  let offset = Self.parseFraction(attributeDict["offset"]),
                  let colorText = attributeDict["stop-color"],
                  let baseColor = Self.parseHexColor(colorText)
            else { failed = true; return }
            let stopOpacity: CGFloat
            if let opacityText = attributeDict["stop-opacity"] {
                guard let parsed = Self.parseNumber(opacityText) else { failed = true; return }
                stopOpacity = min(max(parsed, 0), 1)
            } else {
                stopOpacity = 1
            }
            let color = VectorDrawing.Color(r: baseColor.r, g: baseColor.g, b: baseColor.b, a: baseColor.a * stopOpacity)
            currentGradient?.append(VectorDrawing.GradientStop(offset: offset, color: color))

        case "path":
            guard let d = attributeDict["d"], let path = SVGPathParser.parse(d) else { failed = true; return }
            let fill = attributeDict["fill"] ?? "#000000"
            if fill == "none" { return }
            let opacity: CGFloat
            if let opacityText = attributeDict["fill-opacity"] {
                guard let parsed = Self.parseNumber(opacityText) else { failed = true; return }
                opacity = min(max(parsed, 0), 1)
            } else {
                opacity = 1
            }
            let fillRule: CGPathFillRule = attributeDict["fill-rule"] == "evenodd" ? .evenOdd : .winding
            rawPaths.append(RawPath(path: path, fill: fill, opacity: opacity, fillRule: fillRule))

        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard !failed else { return }
        switch elementName {
        case "linearGradient":
            guard case .linear(let id, let units, let start, let end, let stops) = currentGradient, !stops.isEmpty else {
                failed = true
                return
            }
            gradients[id] = .linear(VectorDrawing.LinearGradient(units: units, start: start, end: end, stops: stops))
            currentGradient = nil

        case "radialGradient":
            guard case .radial(let id, let units, let center, let focal, let radius, let stops) = currentGradient, !stops.isEmpty else {
                failed = true
                return
            }
            gradients[id] = .radial(
                VectorDrawing.RadialGradient(units: units, center: center, focal: focal, radius: radius, stops: stops)
            )
            currentGradient = nil

        default:
            break
        }
    }

    func build() -> VectorDrawing? {
        guard hasRootSVG, let viewBox, viewBox.width > 0, viewBox.height > 0, !rawPaths.isEmpty else { return nil }
        var elements: [VectorDrawing.Element] = []
        elements.reserveCapacity(rawPaths.count)
        for raw in rawPaths {
            let resolved: VectorDrawing.Fill
            if raw.fill.hasPrefix("url(#"), raw.fill.hasSuffix(")") {
                let id = String(raw.fill.dropFirst(5).dropLast())
                guard let gradient = gradients[id] else { return nil }
                resolved = gradient
            } else if let color = Self.parseHexColor(raw.fill) {
                resolved = .solid(color)
            } else {
                return nil
            }
            elements.append(VectorDrawing.Element(path: raw.path, fill: resolved, opacity: raw.opacity, fillRule: raw.fillRule))
        }
        return VectorDrawing(viewBox: viewBox, elements: elements)
    }

    private static func parseUnits(_ value: String?) -> VectorDrawing.GradientUnits {
        value == "userSpaceOnUse" ? .userSpaceOnUse : .objectBoundingBox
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

    private static func parseCoordinate(_ text: String?, default fallback: CGFloat) -> CGFloat? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return fallback }
        if raw.hasSuffix("%") {
            guard let pct = Double(raw.dropLast()), pct.isFinite else { return nil }
            return CGFloat(pct / 100)
        }
        guard let value = Double(raw), value.isFinite else { return nil }
        return CGFloat(value)
    }

    private static func parseFraction(_ text: String?) -> CGFloat? {
        guard let value = parseCoordinate(text, default: 0) else { return nil }
        return min(max(value, 0), 1)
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
            return VectorDrawing.Color(r: r, g: g, b: b, a: 1)
        case 6:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = CGFloat((value >> 16) & 0xFF) / 255
            let g = CGFloat((value >> 8) & 0xFF) / 255
            let b = CGFloat(value & 0xFF) / 255
            return VectorDrawing.Color(r: r, g: g, b: b, a: 1)
        case 8:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = CGFloat((value >> 24) & 0xFF) / 255
            let g = CGFloat((value >> 16) & 0xFF) / 255
            let b = CGFloat((value >> 8) & 0xFF) / 255
            let a = CGFloat(value & 0xFF) / 255
            return VectorDrawing.Color(r: r, g: g, b: b, a: a)
        default:
            return nil
        }
    }
}

private enum SVGPathParser {
    static func parse(_ data: String) -> CGPath? {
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

        func isCommand(_ byte: UInt8) -> Bool {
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
            if index < count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                let expStart = index
                index += 1
                if index < count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
                var hasExpDigits = false
                while index < count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    hasExpDigits = true
                    index += 1
                }
                if !hasExpDigits { index = expStart }
            }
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
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicControl: CGPoint?
        var lastQuadControl: CGPoint?
        var command: UInt8 = 0

        skipSeparators()
        while index < count {
            if isCommand(bytes[index]) {
                command = bytes[index]
                index += 1
            } else if command == 0 {
                return nil
            }

            let isRelative = command >= 0x61
            let upper = isRelative ? command - 32 : command

            switch upper {
            case 0x4D: // M / m
                guard let x = nextNumber(), let y = nextNumber() else { return nil }
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.move(to: target)
                current = target
                subpathStart = target
                lastCubicControl = nil
                lastQuadControl = nil
                // Subsequent coordinate pairs after M/m are treated as implicit L/l.
                command = isRelative ? 0x6C : 0x4C

            case 0x4C: // L / l
                guard let x = nextNumber(), let y = nextNumber() else { return nil }
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: target)
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case 0x48: // H / h
                guard let x = nextNumber() else { return nil }
                let target = CGPoint(x: isRelative ? current.x + x : x, y: current.y)
                path.addLine(to: target)
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case 0x56: // V / v
                guard let y = nextNumber() else { return nil }
                let target = CGPoint(x: current.x, y: isRelative ? current.y + y : y)
                path.addLine(to: target)
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case 0x43: // C / c
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { return nil }
                let c1 = isRelative ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = isRelative ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: target, control1: c1, control2: c2)
                current = target
                lastCubicControl = c2
                lastQuadControl = nil

            case 0x53: // S / s
                guard let x2 = nextNumber(), let y2 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { return nil }
                let c1 = lastCubicControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let c2 = isRelative ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: target, control1: c1, control2: c2)
                current = target
                lastCubicControl = c2
                lastQuadControl = nil

            case 0x51: // Q / q
                guard let x1 = nextNumber(), let y1 = nextNumber(),
                      let x = nextNumber(), let y = nextNumber()
                else { return nil }
                let c1 = isRelative ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: target, control: c1)
                current = target
                lastQuadControl = c1
                lastCubicControl = nil

            case 0x54: // T / t
                guard let x = nextNumber(), let y = nextNumber() else { return nil }
                let c1 = lastQuadControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: target, control: c1)
                current = target
                lastQuadControl = c1
                lastCubicControl = nil

            case 0x5A: // Z / z
                path.closeSubpath()
                current = subpathStart
                lastCubicControl = nil
                lastQuadControl = nil
                command = 0

            default:
                return nil
            }

            if upper != 0x5A, !hasMoreNumbers() {
                command = 0
            }
            skipSeparators()
        }

        guard !path.isEmpty else { return nil }
        return path.copy() ?? path
    }
}
