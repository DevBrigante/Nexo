import AppKit
import CoreGraphics
import NexoCanvas
import NexoProtocol

/// Single mapping from recognized agents to their SVG artwork files in `Resources/Icons`.
enum AgentArtwork {
    /// Fallback artwork for any recognized agent that does not have a dedicated drawing yet (the egg).
    static let unknownSlug = "unknown"
    /// Nexo opens OpenCode, and does not recognize it once it is running.
    static let openCodeSlug = "opencode"

    /// Agents that currently have dedicated artwork files (`<slug>-light.svg` and `<slug>-dark.svg`).
    static let slugs: [Agent: String] = [
        .claudeCode: "claude-code",
        .codex: "codex",
        .antigravity: "antigravity",
    ]

    static func slug(for agent: Agent, map: [Agent: String] = slugs) -> String {
        map[agent] ?? unknownSlug
    }

    static func fileName(slug: String, theme: Theme) -> String {
        let suffix = theme == .light ? "light" : "dark"
        return "\(slug)-\(suffix).svg"
    }

    static func fileName(for agent: Agent, theme: Theme, map: [Agent: String] = slugs) -> String {
        fileName(slug: slug(for: agent, map: map), theme: theme)
    }

    static var requiredFiles: [String] {
        let allSlugs = slugs.values.sorted() + [openCodeSlug, unknownSlug]
        return allSlugs.flatMap { slug in
            Theme.allCases.map { fileName(slug: slug, theme: $0) }
        }
    }

    static func cgImage(
        for agent: Agent,
        theme: Theme,
        pixelSize: Int,
        store: VectorArtStore = .shared,
        map: [Agent: String] = slugs
    ) -> CGImage? {
        let file = fileName(for: agent, theme: theme, map: map)
        return store.image(named: file, pixelWidth: pixelSize, pixelHeight: pixelSize)
    }

    static func cgImage(
        forSlug slug: String,
        theme: Theme,
        pixelSize: Int,
        store: VectorArtStore = .shared
    ) -> CGImage? {
        let file = fileName(slug: slug, theme: theme)
        return store.image(named: file, pixelWidth: pixelSize, pixelHeight: pixelSize)
    }

    /// Draws the agent's artwork in the current AppKit context, falling back to a neutral symbol if the resource is missing.
    @MainActor
    static func draw(
        _ agent: Agent,
        theme: Theme,
        in rect: CGRect,
        fallbackColor: NSColor,
        store: VectorArtStore = .shared,
        map: [Agent: String] = slugs
    ) {
        draw(slug: slug(for: agent, map: map), theme: theme, in: rect, fallbackColor: fallbackColor, store: store)
    }

    @MainActor
    static func draw(slug: String, theme: Theme, in rect: CGRect, fallbackColor: NSColor, store: VectorArtStore = .shared) {
        guard let graphics = NSGraphicsContext.current else { return }
        let context = graphics.cgContext
        let target = VectorDrawing.deviceAlignedTarget(for: rect, in: context)
        let file = fileName(slug: slug, theme: theme)
        if let image = store.image(named: file, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight),
           target.userRect.width > 0, target.userRect.height > 0,
           target.userRect.origin.x.isFinite, target.userRect.origin.y.isFinite {
            VectorDrawing.draw(image, in: target.userRect, context: context, isFlipped: graphics.isFlipped)
        } else {
            Icon.terminal.draw(in: rect, color: fallbackColor)
        }
    }
}

extension TerminalPreset {
    /// Of what it opens. `nil` for the shell, whose icon has only one color.
    var artwork: String? {
        switch self {
        case .claudeCode: AgentArtwork.slug(for: .claudeCode)
        case .codex: AgentArtwork.slug(for: .codex)
        case .antigravity: AgentArtwork.slug(for: .antigravity)
        case .openCode: AgentArtwork.openCodeSlug
        case .shell: nil
        }
    }

    /// As the header of a terminal shows it.
    @MainActor
    func drawIcon(in rect: CGRect, theme: Theme) {
        let tokens = Tokens.of(theme)
        if let artwork {
            AgentArtwork.draw(slug: artwork, theme: theme, in: rect, fallbackColor: tokens.frameIcons.ns)
        } else if let context = NSGraphicsContext.current?.cgContext {
            DeskIcon.terminal.draw(in: rect, color: tokens.blue.ns, context: context)
        }
    }
}

/// Single mapping from app channel to the brand mark SVG and compiled app icon name.
enum BrandArtwork {
    static func iconName(for channel: AppChannel) -> String {
        switch channel {
        case .production: "Nexo"
        case .staging: "NexoStaging"
        case .debug: "NexoDebug"
        }
    }

    static func fileName(for channel: AppChannel) -> String {
        "\(iconName(for: channel)).svg"
    }

    static var requiredFiles: [String] {
        AppChannel.allCases.map(fileName(for:))
    }

    static func cgImage(
        for channel: AppChannel,
        pixelSize: Int,
        store: VectorArtStore = .shared
    ) -> CGImage? {
        store.image(named: fileName(for: channel), pixelWidth: pixelSize, pixelHeight: pixelSize)
    }
}

/// Either a monochrome UI stroke icon or a full-color agent artwork.
enum DisplayIcon: Equatable, Hashable, Sendable {
    case symbol(Icon)
    case agent(Agent)

    static func of(_ agent: Agent?) -> DisplayIcon {
        agent.map(Self.agent) ?? .symbol(.terminal)
    }
}
