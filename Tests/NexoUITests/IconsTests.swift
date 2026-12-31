import AppKit
import CoreGraphics
import Foundation
import NexoCanvas
import NexoProtocol
import SwiftUI
import Testing
@testable import NexoUI

@Suite("Icons", .serialized, .timeLimit(.minutes(2)))
struct IconsTests {
    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func rgbaPixels(of image: CGImage) -> [UInt8] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: VectorDrawing.srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return [] }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    private func pixel(x: Int, y: Int, in bytes: [UInt8], width: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = (y * width + x) * 4
        return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
    }

    private func opaqueCount(in bytes: [UInt8]) -> Int {
        stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count
    }

    private func hasColorNear(_ target: ColorValue, in bytes: [UInt8], tolerance: Int = 28) -> Bool {
        for i in stride(from: 0, to: bytes.count, by: 4) where bytes[i + 3] > 180 {
            let dr = abs(Int(bytes[i]) - Int(target.r))
            let dg = abs(Int(bytes[i + 1]) - Int(target.g))
            let db = abs(Int(bytes[i + 2]) - Int(target.b))
            if dr <= tolerance && dg <= tolerance && db <= tolerance {
                return true
            }
        }
        return false
    }

    @MainActor
    private func renderHosting<V: View>(_ rootView: V, size: CGSize, pixelsPerPoint: Int = 1) throws -> NSBitmapImageRep {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = CGRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * pixelsPerPoint,
            pixelsHigh: Int(size.height) * pixelsPerPoint,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    private func captureRect(_ rect: CGRect, from shot: NSBitmapImageRep) -> Data {
        var data = Data()
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let c = shot.color(x, y)
                data.append(contentsOf: [c.r, c.g, c.b])
            }
        }
        return data
    }

    /// Renders `image` over a background with one sRGB color in each row, from the top, and returns RGB bytes (`3 * w * h`).
    private func compositeRGB(_ image: CGImage, over background: [ColorValue]) throws -> [UInt8] {
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let context = try #require(CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: VectorDrawing.srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for (row, color) in background.enumerated() {
            let components = [CGFloat(color.r) / 255, CGFloat(color.g) / 255, CGFloat(color.b) / 255, 1]
            context.setFillColor(CGColor(colorSpace: VectorDrawing.srgb, components: components)!)
            context.fill(CGRect(x: 0, y: h - 1 - row, width: w, height: 1))
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb: [UInt8] = []
        rgb.reserveCapacity(w * h * 3)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgb.append(rgba[i])
            rgb.append(rgba[i + 1])
            rgb.append(rgba[i + 2])
        }
        return rgb
    }

    /// Sum of squared RGB differences between horizontally and vertically adjacent pixels inside `rect`.
    private func edgeContrast(in rep: NSBitmapImageRep, rect: CGRect) -> Double {
        let minX = max(0, Int(rect.minX)), maxX = min(rep.pixelsWide, Int(rect.maxX))
        let minY = max(0, Int(rect.minY)), maxY = min(rep.pixelsHigh, Int(rect.maxY))
        guard maxX - minX >= 2, maxY - minY >= 2 else { return 0 }
        var sum = 0.0
        func sqDiff(_ a: ColorValue, _ b: ColorValue) -> Double {
            let dr = Double(Int(a.r) - Int(b.r))
            let dg = Double(Int(a.g) - Int(b.g))
            let db = Double(Int(a.b) - Int(b.b))
            return dr * dr + dg * dg + db * db
        }
        for y in minY..<maxY {
            for x in minX..<maxX {
                let c = rep.color(x, y)
                if x + 1 < maxX { sum += sqDiff(c, rep.color(x + 1, y)) }
                if y + 1 < maxY { sum += sqDiff(c, rep.color(x, y + 1)) }
            }
        }
        return sum
    }

    @MainActor
    private func renderDirectReference(
        drawing: VectorDrawing,
        side: Int,
        pad: Int,
        background: ColorValue
    ) throws -> NSBitmapImageRep {
        let total = side + pad * 2
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: total,
            pixelsHigh: total,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        rep.size = CGSize(width: total, height: total)
        let graphics = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        defer { NSGraphicsContext.restoreGraphicsState() }
        let context = graphics.cgContext
        context.setFillColor(background.ns.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: total, height: total))
        drawing.drawDirect(
            in: CGRect(x: pad, y: pad, width: side, height: side),
            context: context,
            isFlipped: graphics.isFlipped
        )
        return rep
    }

    // MARK: Agent artwork and themes

    @Test("each agent renders distinct artwork in both light and dark themes")
    func agentArtworkAcrossThemes() throws {
        let agents: [Agent] = [.claudeCode, .codex, .antigravity, .openCode]
        let expectedColors: [(Agent, Theme, ColorValue)] = [
            // Toucan beak orange (light and dark).
            (.claudeCode, .light, ColorValue(0xFA921C)),
            (.claudeCode, .dark, ColorValue(0xFFA838)),
            // Seahorse green (light and dark).
            (.codex, .light, ColorValue(0x106840)),
            (.codex, .dark, ColorValue(0x22A668)),
            // Hummingbird magenta (light and dark).
            (.antigravity, .light, ColorValue(0xD9267A)),
            (.antigravity, .dark, ColorValue(0xFF6AB2)),
        ]

        var byAgentAndTheme: [String: [UInt8]] = [:]
        for theme in Theme.allCases {
            var themeBitmaps: [[UInt8]] = []
            for agent in agents {
                let image = try #require(AgentArtwork.cgImage(for: agent, theme: theme, pixelSize: 40))
                #expect(image.width == 40 && image.height == 40)
                let pixels = rgbaPixels(of: image)
                #expect(opaqueCount(in: pixels) > 100)
                themeBitmaps.append(pixels)
                byAgentAndTheme["\(agent.rawValue)-\(theme)"] = pixels
            }
            let eggImage = try #require(AgentArtwork.cgImage(forSlug: AgentArtwork.unknownSlug, theme: theme, pixelSize: 40))
            let eggPixels = rgbaPixels(of: eggImage)
            #expect(opaqueCount(in: eggPixels) > 100)
            themeBitmaps.append(eggPixels)
            // All the agents and the egg differ pixel-for-pixel within each theme.
            #expect(Set(themeBitmaps).count == 5)
        }

        // Every agent has distinct light and dark artwork.
        for agent in agents {
            let light = try #require(byAgentAndTheme["\(agent.rawValue)-\(Theme.light)"])
            let dark = try #require(byAgentAndTheme["\(agent.rawValue)-\(Theme.dark)"])
            #expect(light != dark)
        }

        // Characteristic colors from each approved design appear in the rendered pixels.
        for (agent, theme, color) in expectedColors {
            let pixels = try #require(byAgentAndTheme["\(agent.rawValue)-\(theme)"])
            #expect(hasColorNear(color, in: pixels), "\(agent) in \(theme) missing color \(color)")
        }
    }

    @Test("an agent without dedicated artwork falls back to the egg in both themes")
    func unknownAgentUsesEgg() throws {
        let store = VectorArtStore()
        for theme in Theme.allCases {
            let unmapped = try #require(
                AgentArtwork.cgImage(for: .codex, theme: theme, pixelSize: 36, store: store, map: [:])
            )
            let egg = try #require(
                AgentArtwork.cgImage(forSlug: AgentArtwork.unknownSlug, theme: theme, pixelSize: 36, store: store)
            )
            #expect(rgbaPixels(of: unmapped) == rgbaPixels(of: egg))
        }
    }

    @Test("linear gradients, radial gradients, and fill-opacity render into pixels")
    func gradientsAndOpacity() throws {
        let linearSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <defs>
            <linearGradient id="g" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="20" y2="0">
              <stop offset="0" stop-color="#FF0000"/>
              <stop offset="1" stop-color="#0000FF"/>
            </linearGradient>
          </defs>
          <path d="M0 0L20 0L20 20L0 20Z" fill="url(#g)"/>
        </svg>
        """
        let linear = try #require(VectorDrawing.parse(Data(linearSVG.utf8))?.render(pixelWidth: 40, pixelHeight: 20))
        let linearBytes = rgbaPixels(of: linear)
        let left = pixel(x: 1, y: 10, in: linearBytes, width: 40)
        let mid = pixel(x: 20, y: 10, in: linearBytes, width: 40)
        let right = pixel(x: 38, y: 10, in: linearBytes, width: 40)
        #expect(left.r > 200 && left.b < 40)
        #expect(mid.r > 80 && mid.r < 190 && mid.b > 80 && mid.b < 190)
        #expect(right.b > 200 && right.r < 40)

        let radialSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <defs>
            <radialGradient id="rg" gradientUnits="userSpaceOnUse" cx="10" cy="10" r="10">
              <stop offset="0" stop-color="#FFFF00"/>
              <stop offset="1" stop-color="#000080"/>
            </radialGradient>
          </defs>
          <path d="M0 0L20 0L20 20L0 20Z" fill="url(#rg)"/>
        </svg>
        """
        let radial = try #require(VectorDrawing.parse(Data(radialSVG.utf8))?.render(pixelWidth: 40, pixelHeight: 40))
        let radialBytes = rgbaPixels(of: radial)
        let center = pixel(x: 20, y: 20, in: radialBytes, width: 40)
        let edge = pixel(x: 1, y: 1, in: radialBytes, width: 40)
        #expect(center.r > 220 && center.g > 220 && center.b < 40)
        #expect(edge.b > 90 && edge.r < 30 && edge.g < 30)

        let opacitySVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <path d="M0 0L20 0L20 20L0 20Z" fill="#00FF00" fill-opacity="0.5"/>
        </svg>
        """
        let semi = try #require(VectorDrawing.parse(Data(opacitySVG.utf8))?.render(pixelWidth: 20, pixelHeight: 20))
        let semiBytes = rgbaPixels(of: semi)
        let sample = pixel(x: 10, y: 10, in: semiBytes, width: 20)
        #expect(sample.a >= 115 && sample.a <= 140)
    }

    @Test("strict SVG parser rejects unsupported elements, attributes, gradient modes, and path commands with reasons")
    func strictSVGParserRejectsUnsupportedFeatures() {
        let cases: [(String, VectorDrawing.ParseError)] = [
            (
                "<svg viewBox='0 0 20 20'><circle cx='10' cy='10' r='5' fill='#000'/></svg>",
                .unsupportedElement("circle")
            ),
            (
                "<svg viewBox='0 0 20 20'><g transform='scale(2)'><path d='M0 0L10 10Z' fill='#000'/></g></svg>",
                .unsupportedElement("g")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0L10 10Z' fill='#000' stroke='#fff'/></svg>",
                .unsupportedAttribute(element: "path", attribute: "stroke")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0L10 10Z' fill='#000' opacity='0.5'/></svg>",
                .unsupportedAttribute(element: "path", attribute: "opacity")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0L10 10Z' fill='#000' fill-rule='evenodd'/></svg>",
                .unsupportedAttribute(element: "path", attribute: "fill-rule")
            ),
            (
                """
                <svg viewBox='0 0 20 20'><defs>
                  <linearGradient id='g' gradientUnits='userSpaceOnUse' x1='0' y1='0' x2='20' y2='0' gradientTransform='rotate(45)'>
                    <stop offset='0' stop-color='#000'/>
                  </linearGradient>
                </defs><path d='M0 0L10 10Z' fill='url(#g)'/></svg>
                """,
                .unsupportedAttribute(element: "linearGradient", attribute: "gradientTransform")
            ),
            (
                """
                <svg viewBox='0 0 20 20'><defs>
                  <linearGradient id='g' gradientUnits='objectBoundingBox' x1='0' y1='0' x2='1' y2='0'>
                    <stop offset='0' stop-color='#000'/>
                  </linearGradient>
                </defs><path d='M0 0L10 10Z' fill='url(#g)'/></svg>
                """,
                .unsupportedGradientUnits("objectBoundingBox")
            ),
            (
                """
                <svg viewBox='0 0 20 20'><defs>
                  <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='10' cy='10' r='5' fx='8'>
                    <stop offset='0' stop-color='#000'/>
                  </radialGradient>
                </defs><path d='M0 0L10 10Z' fill='url(#g)'/></svg>
                """,
                .unsupportedAttribute(element: "radialGradient", attribute: "fx")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='m0 0L10 10Z' fill='#000'/></svg>",
                .unsupportedPathCommand("m")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0H10Z' fill='#000'/></svg>",
                .unsupportedPathCommand("H")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0Q5 5 10 10Z' fill='#000'/></svg>",
                .unsupportedPathCommand("Q")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0A5 5 0 0 1 10 10Z' fill='#000'/></svg>",
                .unsupportedPathCommand("A")
            ),
            (
                "<svg viewBox='0 0 20 20'><path d='M0 0L10 10Z' fill='#11223344'/></svg>",
                .invalidAttribute(element: "path", attribute: "fill", detail: "must be #RGB, #RRGGBB, or url(#id)")
            ),
        ]
        for (svg, expected) in cases {
            switch VectorDrawing.parseResult(Data(svg.utf8)) {
            case .failure(let actual):
                #expect(actual == expected, "Expected \(expected) for \(svg), got \(actual)")
            case .success:
                Issue.record("Expected \(expected) for \(svg), but parsing succeeded")
            }
        }
    }

    @MainActor
    @Test("rendered artwork stays upright in both CGImage and flipped AppKit views")
    func uprightOrientation() throws {
        let twoToneSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">
          <path d="M0 0L20 0L20 10L0 10Z" fill="#FF0000"/>
          <path d="M0 10L20 10L20 20L0 20Z" fill="#0000FF"/>
        </svg>
        """
        let store = VectorArtStore(loadData: { _ in Data(twoToneSVG.utf8) })
        let cgImage = try #require(AgentArtwork.cgImage(for: .claudeCode, theme: .light, pixelSize: 20, store: store))
        let bytes = rgbaPixels(of: cgImage)
        #expect(pixel(x: 10, y: 3, in: bytes, width: 20).r > 220)
        #expect(pixel(x: 10, y: 17, in: bytes, width: 20).b > 220)

        final class FlippedHost: NSView {
            let store: VectorArtStore
            init(store: VectorArtStore) {
                self.store = store
                super.init(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
            }
            @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                AgentArtwork.draw(.claudeCode, theme: .light, in: bounds, fallbackColor: .gray, store: store)
            }
        }
        let view = FlippedHost(store: store)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.color(10, 3).r > 220 && rep.color(10, 3).b < 30)
        #expect(rep.color(10, 17).b > 220 && rep.color(10, 17).r < 30)
    }

    // MARK: Pixel snapping, sizes, and cache

    @Test("device pixel alignment absorbs floating-point noise and never shifts center more than half a pixel")
    func devicePixelAlignmentBoundsAndStability() throws {
        // Floating-point noise just above or below an integer never bumps 36 px to 37 px.
        #expect(VectorDrawing.snapDimension(36.0000001) == 36)
        #expect(VectorDrawing.snapDimension(35.9999999) == 36)
        #expect(VectorDrawing.snapDimension(18 * 0.42) == 8)
        #expect(VectorDrawing.snapDimension(18 * 0.42 * 2) == 15)
        #expect(VectorDrawing.snapDimension(18 * 1.56) == 28)
        #expect(VectorDrawing.snapDimension(18 * 1.56 * 2) == 56)
        // Noise around a half-pixel boundary stays stable instead of jittering.
        #expect(VectorDrawing.snapCoordinate(10.5 - 1e-7) == VectorDrawing.snapCoordinate(10.5 + 1e-7))

        for displayScale in [1.0, 2.0] as [CGFloat] {
            for zoom in [0.42, 0.55, 0.73, 1.0, 1.25, 1.56] as [CGFloat] {
                for offset in [0.0, 0.3, 0.7] as [CGFloat] {
                    let ctx = try #require(CGContext(
                        data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                        space: VectorDrawing.srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ))
                    ctx.scaleBy(x: displayScale * zoom, y: displayScale * zoom)
                    let rect = CGRect(x: 13 + offset, y: 8 + offset, width: 18, height: 18)
                    let rawDevice = ctx.convertToDeviceSpace(rect).standardized
                    let target = VectorDrawing.deviceAlignedTarget(for: rect, in: ctx)

                    #expect(target.deviceRect.minX == target.deviceRect.minX.rounded())
                    #expect(target.deviceRect.minY == target.deviceRect.minY.rounded())
                    #expect(target.deviceRect.width == CGFloat(target.pixelWidth))
                    #expect(target.deviceRect.height == CGFloat(target.pixelHeight))
                    #expect(abs(target.deviceRect.midX - rawDevice.midX) <= 0.5 + 1e-5)
                    #expect(abs(target.deviceRect.midY - rawDevice.midY) <= 0.5 + 1e-5)
                    #expect(abs(target.deviceRect.width - rawDevice.width) <= 0.5 + 1e-5)
                }
            }
        }
    }

    @Test("icons render sharply across zoom levels and 1x/2x pixel sizes")
    func pixelSizesAcrossZoomAndScale() throws {
        // 42%..156% of 18 pt at 1x and 2x, plus 21 pt search row and 65 pt brand mark.
        let sizes = [8, 15, 18, 21, 28, 36, 42, 56]
        for size in sizes {
            for agent in [Agent.claudeCode, .codex, .antigravity, .openCode] {
                let image = try #require(AgentArtwork.cgImage(for: agent, theme: .light, pixelSize: size))
                #expect(image.width == size && image.height == size)
                #expect(VectorDrawing.hasVisiblePixel(image))
            }
        }
        for size in [65, 130] {
            for channel in AppChannel.allCases {
                let image = try #require(BrandArtwork.cgImage(for: channel, pixelSize: size))
                #expect(image.width == size && image.height == size)
                #expect(VectorDrawing.hasVisiblePixel(image))
            }
        }
    }

    @Test("vector store reads disk once, returns identical CGImage instances on cache hit, and enforces LRU limit")
    func cacheReadsOnceAndEnforcesLimit() throws {
        let reads = ReadCounter()
        let sampleSVG = try Data(contentsOf: #require(Resources.iconURL("claude-code-light.svg")))
        let store = VectorArtStore(bitmapLimit: 3) { _ in
            reads.increment()
            return sampleSVG
        }

        // Repeated draws at the same size reuse the exact same CGImage instance without reading or re-rendering.
        let first = try #require(store.image(named: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18))
        for _ in 0..<10 {
            let cached = try #require(store.image(named: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18))
            #expect(cached === first)
        }
        #expect(reads.value == 1)
        #expect(store.cachedDrawingCount == 1)
        #expect(store.cachedBitmapCount == 1)

        // Requesting more distinct pixel sizes than the limit evicts the least recently used entries.
        let size21 = try #require(store.image(named: "claude-code-light.svg", pixelWidth: 21, pixelHeight: 21))
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 36, pixelHeight: 36) != nil)
        // Touch 18x18 so 21x21 becomes the oldest.
        let touched = try #require(store.image(named: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18))
        #expect(touched === first)
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 42, pixelHeight: 42) != nil)
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 56, pixelHeight: 56) != nil)

        #expect(reads.value == 1)
        #expect(store.cachedBitmapCount == 3)
        #expect(!store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 21, pixelHeight: 21))
        #expect(!store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 36, pixelHeight: 36))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 42, pixelHeight: 42))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 56, pixelHeight: 56))

        // Re-requesting an evicted size re-renders a new CGImage without re-reading disk.
        let recreated = try #require(store.image(named: "claude-code-light.svg", pixelWidth: 21, pixelHeight: 21))
        #expect(recreated !== size21)
        #expect(reads.value == 1)
    }

    // MARK: Live UI integration

    @MainActor
    @Test("terminal frame switches to the expected dark artwork on live theme change, keeps shell unchanged, and never tints by focus")
    func terminalFrameThemeFocusAndShell() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        typealias M = Metrics.TerminalFrame
        let iconRect = CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon)
        let iconSide = Int(M.icon)

        // Plain shell keeps the blue stroke terminal icon.
        let lightTokens = Tokens.of(.light)
        #expect(try scene.screenshot(frameView).has(lightTokens.blue, in: iconRect))

        // Switch to Claude Code: icon is not tinted by focus or selection.
        shell.inForeground = .program(name: "Claude Code", agent: .claudeCode)
        shell.emit(" ")
        try #require(await waitUntil { frameView.state.agent == .claudeCode })

        frameView.isFocused = false
        frameView.isSelected = false
        let unfocusedPixels = captureRect(iconRect, from: try scene.screenshot(frameView))
        frameView.isFocused = true
        let focusedPixels = captureRect(iconRect, from: try scene.screenshot(frameView))
        frameView.isSelected = true
        let selectedPixels = captureRect(iconRect, from: try scene.screenshot(frameView))
        #expect(unfocusedPixels == focusedPixels)
        #expect(unfocusedPixels == selectedPixels)

        // Live theme switch from light to dark must draw the dark SVG artwork, not merely change header background.
        scene.window.appearance = NSAppearance(named: .darkAqua)
        scene.canvas.viewDidChangeEffectiveAppearance()
        let darkShot = try scene.screenshot(frameView)
        let actualDark = Array(captureRect(iconRect, from: darkShot))

        // The header is a little lighter at the top. Beside the icon there is only its background.
        let darkHeader = (Int(iconRect.minY)..<Int(iconRect.maxY)).map { darkShot.color(Int(iconRect.minX) - 4, $0) }
        let expectedDarkImage = try #require(AgentArtwork.cgImage(for: .claudeCode, theme: .dark, pixelSize: iconSide))
        let wrongLightImage = try #require(AgentArtwork.cgImage(for: .claudeCode, theme: .light, pixelSize: iconSide))
        let expectedDark = try compositeRGB(expectedDarkImage, over: darkHeader)
        let wrongLightOnDark = try compositeRGB(wrongLightImage, over: darkHeader)

        #expect(actualDark.count == expectedDark.count)
        let maxDiffFromDark = zip(actualDark, expectedDark).map { abs(Int($0) - Int($1)) }.max() ?? 255
        let strongDiffsFromLight = zip(actualDark, wrongLightOnDark).filter { abs(Int($0) - Int($1)) > 20 }.count
        #expect(maxDiffFromDark <= 2, "expected frame icon to match dark artwork (max channel diff: \(maxDiffFromDark))")
        #expect(strongDiffsFromLight > 30, "frame icon in dark theme was too close to the light artwork")

        // An agent without dedicated artwork renders the egg instead of the dedicated animal.
        frameView.agentSlugMap = [:]
        let eggShot = try scene.screenshot(frameView)
        let actualEgg = Array(captureRect(iconRect, from: eggShot))
        let expectedEggImage = try #require(AgentArtwork.cgImage(forSlug: AgentArtwork.unknownSlug, theme: .dark, pixelSize: iconSide))
        let expectedEgg = try compositeRGB(expectedEggImage, over: darkHeader)
        let maxDiffFromEgg = zip(actualEgg, expectedEgg).map { abs(Int($0) - Int($1)) }.max() ?? 255
        #expect(maxDiffFromEgg <= 2, "expected unmapped agent to render dark egg (max channel diff: \(maxDiffFromEgg))")
        frameView.agentSlugMap = AgentArtwork.slugs
    }

    @MainActor
    @Test("canvas zoom at 42% and 156% in 1x and 2x preserves edge sharpness compared to direct vector drawing")
    func zoomedFrameIconSharpnessMatchesDirectDrawing() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 300, 200)
        frameView.isFocused = false
        let shell = try #require(scene.service.shells.first)
        shell.inForeground = .program(name: "Claude Code", agent: .claudeCode)
        shell.emit(" ")
        try #require(await waitUntil { frameView.state.agent == .claudeCode })

        typealias M = Metrics.TerminalFrame
        let iconRect = CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon)
        let drawing = try #require(VectorArtStore.shared.drawing(named: AgentArtwork.fileName(for: .claudeCode, theme: .light)))
        let headerBg = Tokens.of(.light).frameHeader

        for scale in [0.42, 1.56] as [CGFloat] {
            scene.canvas.show(Camera(origin: .zero, scale: scale))
            for pixelsPerPoint in [1, 2] {
                let canvasShot = try scene.screenshot(scene.canvas, pixelsPerPoint: pixelsPerPoint)
                let iconInCanvas = scene.canvas.convert(iconRect, from: frameView)
                let pixelScale = CGFloat(pixelsPerPoint)
                let expectedSide = VectorDrawing.snapDimension(M.icon * scale * pixelScale)
                let pad = pixelsPerPoint + 1
                let rawPixelRect = CGRect(
                    x: iconInCanvas.minX * pixelScale,
                    y: iconInCanvas.minY * pixelScale,
                    width: iconInCanvas.width * pixelScale,
                    height: iconInCanvas.height * pixelScale
                )
                let snappedMinX = VectorDrawing.snapCoordinate(rawPixelRect.midX - CGFloat(expectedSide) / 2)
                let snappedMinY = VectorDrawing.snapCoordinate(rawPixelRect.midY - CGFloat(expectedSide) / 2)
                let sampleRegion = CGRect(
                    x: snappedMinX - CGFloat(pad),
                    y: snappedMinY - CGFloat(pad),
                    width: CGFloat(expectedSide + pad * 2),
                    height: CGFloat(expectedSide + pad * 2)
                )

                let directRef = try renderDirectReference(
                    drawing: drawing, side: expectedSide, pad: pad, background: headerBg
                )
                let directContrast = edgeContrast(
                    in: directRef,
                    rect: CGRect(x: 0, y: 0, width: directRef.pixelsWide, height: directRef.pixelsHigh)
                )
                let canvasContrast = edgeContrast(in: canvasShot, rect: sampleRegion)
                #expect(directContrast > 0)
                let ratio = canvasContrast / directContrast
                #expect(
                    ratio >= 0.94 && ratio <= 1.06,
                    "sharpness mismatch at \(Int(scale * 100))% \(pixelsPerPoint)x: ratio \(ratio)"
                )
            }
        }
    }

    @MainActor
    @Test("missing or corrupted icon resources never crash and show a neutral fallback")
    func missingResourcesShowNeutralFallback() async throws {
        let brokenStore = VectorArtStore(loadData: { _ in Data("not-valid-svg".utf8) })
        let missingStore = VectorArtStore(loadData: { _ in nil })

        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)
        shell.inForeground = .program(name: "Codex", agent: .codex)
        shell.emit(" ")
        try #require(await waitUntil { frameView.state.agent == .codex })

        typealias M = Metrics.TerminalFrame
        let iconRect = CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon)
        let neutralColor = Tokens.of(.light).frameIcons

        for store in [brokenStore, missingStore] {
            frameView.iconStore = store
            let shot = try scene.screenshot(frameView)
            #expect(shot.has(neutralColor, in: iconRect))
        }

        // SwiftUI views also render their neutral fallback without crashing.
        for store in [brokenStore, missingStore] {
            let agentRep = try renderHosting(
                AgentIconView(agent: .antigravity, size: 21, theme: .light, fallbackColor: neutralColor, store: store),
                size: CGSize(width: 21, height: 21)
            )
            #expect(agentRep.has(neutralColor, in: CGRect(x: 0, y: 0, width: 21, height: 21)))

            let brandSize = Metrics.Welcome.brandSize
            let brandRep = try renderHosting(
                BrandMarkView(tokens: Tokens.of(.light), channel: .production, store: store),
                size: CGSize(width: brandSize, height: brandSize)
            )
            #expect(brandRep.has(neutralColor, in: CGRect(x: 0, y: 0, width: brandSize, height: brandSize)))
        }
    }

    @MainActor
    @Test("search rows keep agent colors unselected or selected and update on theme change")
    func searchPanelAgentIconNotTintedBySelection() throws {
        let size = CGSize(width: 21, height: 21)
        let tokens = Tokens.of(.light)
        let selectedAgent = try renderHosting(
            DisplayIconView(icon: .agent(.codex), size: 21, color: tokens.blue, theme: .light),
            size: size
        )
        let unselectedAgent = try renderHosting(
            DisplayIconView(icon: .agent(.codex), size: 21, color: tokens.secondary, theme: .light),
            size: size
        )
        let darkAgent = try renderHosting(
            DisplayIconView(icon: .agent(.codex), size: 21, color: tokens.blue, theme: .dark),
            size: size
        )
        let rect = CGRect(origin: .zero, size: size)
        #expect(captureRect(rect, from: selectedAgent) == captureRect(rect, from: unselectedAgent))
        #expect(captureRect(rect, from: selectedAgent) != captureRect(rect, from: darkAgent))

        // Plain shell icon in search rows still follows selection tint.
        let selectedShell = try renderHosting(
            DisplayIconView(icon: .symbol(.terminal), size: 21, color: tokens.blue, theme: .light),
            size: size
        )
        let unselectedShell = try renderHosting(
            DisplayIconView(icon: .symbol(.terminal), size: 21, color: tokens.secondary, theme: .light),
            size: size
        )
        #expect(selectedShell.has(tokens.blue, in: rect))
        #expect(!unselectedShell.has(tokens.blue, in: rect))
    }

    // MARK: BrandMarkView

    @MainActor
    @Test("BrandMarkView renders each channel's João-de-barro in 92x92 with 21 pt corner radius")
    func brandMarkPerChannel() throws {
        let side = Metrics.Welcome.brandSize
        #expect(side == 92 && Metrics.Welcome.brandRadius == 21)
        let size = CGSize(width: side, height: side)
        let tokens = Tokens.of(.light)

        var rendered: [AppChannel: Data] = [:]
        for channel in AppChannel.allCases {
            let rep = try renderHosting(BrandMarkView(tokens: tokens, channel: channel), size: size, pixelsPerPoint: 2)
            #expect(rep.pixelsWide == 184 && rep.pixelsHigh == 184)
            // Corner pixel at (0, 0) is clipped away by the 21 pt radius; sky pixel near top-center is painted.
            var corner = [Int](repeating: 0, count: 4)
            rep.getPixel(&corner, atX: 0, y: 0)
            #expect(corner[3] == 0)
            var sky = [Int](repeating: 0, count: 4)
            rep.getPixel(&sky, atX: 92, y: 11)
            #expect(sky[3] > 240)
            rendered[channel] = captureRect(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh), from: rep)
        }

        // Production (blue sky), staging (green sky), and debug (gray sky) are all distinct.
        #expect(Set(rendered.values).count == 3)
        let prodRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .production), size: size)
        let stagingRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .staging), size: size)
        let debugRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .debug), size: size)
        // Top sky strip distinguishes the three channels by hue.
        let prodSky = prodRep.color(45, 6)
        let stagingSky = stagingRep.color(45, 6)
        let debugSky = debugRep.color(45, 6)
        #expect(prodSky.b > prodSky.r + 60)
        #expect(stagingSky.g > stagingSky.r + 40 && stagingSky.g > stagingSky.b + 10)
        #expect(abs(Int(debugSky.r) - Int(debugSky.g)) < 20 && abs(Int(debugSky.g) - Int(debugSky.b)) < 20)
    }
}
