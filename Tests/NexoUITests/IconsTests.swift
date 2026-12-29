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

    // MARK: Agent artwork and themes

    @Test("each agent renders distinct artwork in both light and dark themes")
    func agentArtworkAcrossThemes() throws {
        let agents: [Agent] = [.claudeCode, .codex, .antigravity]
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
            // All three agents and the egg differ pixel-for-pixel within each theme.
            #expect(Set(themeBitmaps).count == 4)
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

    // MARK: Sizes and cache

    @Test("icons render sharply across zoom levels and 1x/2x pixel sizes")
    func pixelSizesAcrossZoomAndScale() throws {
        // 42%..156% of 18 pt at 1x and 2x, plus 21 pt search row and 65 pt brand mark.
        let sizes = [8, 16, 18, 21, 29, 36, 42, 57]
        for size in sizes {
            for agent in [Agent.claudeCode, .codex, .antigravity] {
                let image = try #require(AgentArtwork.cgImage(for: agent, theme: .light, pixelSize: size))
                #expect(image.width == size && image.height == size)
                #expect(opaqueCount(in: rgbaPixels(of: image)) > 0)
            }
        }
        for size in [65, 130] {
            for channel in AppChannel.allCases {
                let image = try #require(BrandArtwork.cgImage(for: channel, pixelSize: size))
                #expect(image.width == size && image.height == size)
                #expect(opaqueCount(in: rgbaPixels(of: image)) > 0)
            }
        }
    }

    @Test("vector store reads disk once per file and enforces the bitmap cache limit")
    func cacheReadsOnceAndEnforcesLimit() throws {
        let reads = ReadCounter()
        let sampleSVG = try Data(contentsOf: #require(Resources.iconURL("claude-code-light.svg")))
        let store = VectorArtStore(bitmapLimit: 3) { _ in
            reads.increment()
            return sampleSVG
        }

        // Repeated draws at the same size reuse the cached bitmap without reading or reparsing.
        for _ in 0..<10 {
            #expect(store.image(named: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18) != nil)
        }
        #expect(reads.value == 1)
        #expect(store.cachedDrawingCount == 1)
        #expect(store.cachedBitmapCount == 1)

        // Requesting more distinct pixel sizes than the limit evicts the least recently used entries.
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 21, pixelHeight: 21) != nil)
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 36, pixelHeight: 36) != nil)
        // Touch 18x18 so 21x21 becomes the oldest.
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18) != nil)
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 42, pixelHeight: 42) != nil)
        #expect(store.image(named: "claude-code-light.svg", pixelWidth: 57, pixelHeight: 57) != nil)

        #expect(reads.value == 1)
        #expect(store.cachedBitmapCount == 3)
        #expect(!store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 21, pixelHeight: 21))
        #expect(!store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 36, pixelHeight: 36))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 18, pixelHeight: 18))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 42, pixelHeight: 42))
        #expect(store.containsBitmap(file: "claude-code-light.svg", pixelWidth: 57, pixelHeight: 57))
    }

    // MARK: Live UI integration

    @MainActor
    @Test("terminal frame updates agent icon on live theme switch, keeps shell unchanged, and never tints by focus")
    func terminalFrameThemeFocusAndShell() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        typealias M = Metrics.TerminalFrame
        let iconRect = CGRect(x: M.iconX, y: (M.header - M.icon) / 2, width: M.icon, height: M.icon)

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

        // Live theme switch from light to dark redraws the dark variant of the agent icon.
        scene.window.appearance = NSAppearance(named: .darkAqua)
        scene.canvas.viewDidChangeEffectiveAppearance()
        let darkPixels = captureRect(iconRect, from: try scene.screenshot(frameView))
        #expect(darkPixels != unfocusedPixels)

        // An agent without dedicated artwork renders the egg instead of the dedicated animal.
        frameView.agentSlugMap = [:]
        let eggPixels = captureRect(iconRect, from: try scene.screenshot(frameView))
        #expect(eggPixels != darkPixels)
        frameView.agentSlugMap = AgentArtwork.slugs

        // Renders cleanly across 42%, 100%, 156% zoom and 1x / 2x screenshots.
        for scale in [0.42, 1.0, 1.56] as [CGFloat] {
            scene.canvas.show(Camera(origin: .zero, scale: scale))
            let shot1x = try scene.screenshot(frameView, pixelsPerPoint: 1)
            let shot2x = try scene.screenshot(frameView, pixelsPerPoint: 2)
            #expect(shot1x.pixelsWide > 0 && shot2x.pixelsWide == shot1x.pixelsWide * 2)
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
    @Test("BrandMarkView renders each channel's João-de-barro in 65x65 with 15 pt corner radius")
    func brandMarkPerChannel() throws {
        let side = Metrics.Welcome.brandSize
        #expect(side == 65 && Metrics.Welcome.brandRadius == 15)
        let size = CGSize(width: side, height: side)
        let tokens = Tokens.of(.light)

        var rendered: [AppChannel: Data] = [:]
        for channel in AppChannel.allCases {
            let rep = try renderHosting(BrandMarkView(tokens: tokens, channel: channel), size: size, pixelsPerPoint: 2)
            #expect(rep.pixelsWide == 130 && rep.pixelsHigh == 130)
            // Corner pixel at (0, 0) is clipped away by the 15 pt radius; sky pixel near top-center is painted.
            var corner = [Int](repeating: 0, count: 4)
            rep.getPixel(&corner, atX: 0, y: 0)
            #expect(corner[3] == 0)
            var sky = [Int](repeating: 0, count: 4)
            rep.getPixel(&sky, atX: 65, y: 8)
            #expect(sky[3] > 240)
            rendered[channel] = captureRect(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh), from: rep)
        }

        // Production (blue sky), staging (green sky), and debug (gray sky) are all distinct.
        #expect(Set(rendered.values).count == 3)
        let prodRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .production), size: size)
        let stagingRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .staging), size: size)
        let debugRep = try renderHosting(BrandMarkView(tokens: tokens, channel: .debug), size: size)
        // Top sky strip distinguishes the three channels by hue.
        let prodSky = prodRep.color(32, 4)
        let stagingSky = stagingRep.color(32, 4)
        let debugSky = debugRep.color(32, 4)
        #expect(prodSky.b > prodSky.r + 60)
        #expect(stagingSky.g > stagingSky.r + 40 && stagingSky.g > stagingSky.b + 10)
        #expect(abs(Int(debugSky.r) - Int(debugSky.g)) < 20 && abs(Int(debugSky.g) - Int(debugSky.b)) < 20)
    }
}
