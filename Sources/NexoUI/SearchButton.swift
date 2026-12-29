import AppKit

/// The magnifying glass button at the top right of the canvas.
final class SearchButton: Clickable {
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(label: "Buscar no projeto")
        setAccessibilityHelp("Buscar terminais, worktrees e projetos")
        applyShadow(tokens, Metrics.Toolbar.shadow)
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        applyShadow(tokens, Metrics.Toolbar.shadow)
        needsDisplay = true
    }

    func place(in area: CGRect) {
        typealias S = Metrics.SearchButton
        frame = CGRect(
            x: area.maxX - S.margin - S.size.width, y: S.y,
            width: S.size.width, height: S.size.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias S = Metrics.SearchButton
        drawCard(
            bounds, radius: Metrics.Toolbar.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns
        )
        Icon.find.draw(
            in: CGRect(x: bounds.midX - S.icon / 2, y: bounds.midY - S.icon / 2, width: S.icon, height: S.icon),
            color: tokens.secondary.ns
        )
    }
}
