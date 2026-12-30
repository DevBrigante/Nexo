import AppKit
import NexoCanvas
import NexoProtocol
import SwiftUI

/// Covers the canvas while the saved terminals of a project are still coming back.
final class LoadingView: NSView {
    let title: TextLabel
    let progressBar: ProgressBarView
    let subtitle: TextLabel
    private var activity: NSHostingView<IndeterminateBar>?
    private var theme: Theme

    static func savingUpdate(theme: Theme) -> LoadingView {
        let view = LoadingView(project: "", progress: 0, theme: theme)
        view.title.text = "Preparando a atualização"
        view.subtitle.text = "Salvando os terminais…"
        view.progressBar.removeFromSuperview()
        let activity = NSHostingView(rootView: bar(.of(theme)))
        view.activity = activity
        view.addSubview(activity)
        return view
    }

    private static func bar(_ tokens: Tokens) -> IndeterminateBar {
        IndeterminateBar(tokens: tokens, maxWidth: Metrics.Loading.barWidth, height: Metrics.Progress.height)
    }

    var progress: Double {
        get { progressBar.progress }
        set { progressBar.progress = newValue }
    }

    init(project: String, progress: Double, theme: Theme) {
        let tokens = Tokens.of(theme), text = "Reabrindo \(CleanName.clean(project))"
        self.theme = theme
        title = TextLabel(text, font: Fonts.heading, color: tokens.text.ns, centered: true)
        progressBar = ProgressBarView(label: text, progress: progress, theme: theme)
        subtitle = TextLabel("Carregando posições…", font: Fonts.body, color: tokens.secondary.ns, centered: true)
        super.init(frame: .zero)
        for view in [title, progressBar, subtitle] { addSubview(view) }
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        self.theme = theme
        let tokens = Tokens.of(theme)
        title.color = tokens.text.ns
        progressBar.apply(theme)
        activity?.rootView = Self.bar(tokens)
        subtitle.color = tokens.secondary.ns
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {}

    override func layout() {
        super.layout()
        typealias L = Metrics.Loading
        let available = max(0, bounds.width - L.margin * 2)
        let textWidth = min(L.textWidth, available)
        let barWidth = min(L.barWidth, available)
        let textX = ((bounds.width - textWidth) / 2).rounded()
        title.place(x: textX, midY: bounds.midY + L.titleOffsetY, width: textWidth)
        progressBar.frame = CGRect(
            x: ((bounds.width - barWidth) / 2).rounded(), y: (bounds.midY - Metrics.Progress.height / 2).rounded(),
            width: barWidth, height: Metrics.Progress.height
        )
        activity?.frame = progressBar.frame
        subtitle.place(x: textX, midY: bounds.midY + L.subtitleOffsetY, width: textWidth)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The desk again, over what is on it.
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let radius = Metrics.Desk.radius(in: superview?.bounds.width ?? bounds.width)
        Surface.of(.well, theme, options: .current).draw(in: bounds, radius: radius, context: context)
    }
}

final class ProgressBarView: NSView {
    var progress: Double {
        didSet {
            let clamped = min(max(progress, 0), 1)
            if clamped != progress {
                progress = clamped
                return
            }
            setAccessibilityValue(progress)
            needsDisplay = true
        }
    }
    private var tokens: Tokens

    init(label: String, progress: Double, theme: Theme) {
        self.progress = min(max(progress, 0), 1)
        tokens = .of(theme)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(label)
        setAccessibilityMinValue(0)
        setAccessibilityMaxValue(1)
        setAccessibilityValue(self.progress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        tokens.progressTrack.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let filled = (bounds.width * CGFloat(progress)).rounded()
        guard filled > 0 else { return }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let done = CGRect(x: 0, y: 0, width: filled, height: bounds.height)
        Surface(fill: .linear(Surface.progressFill)).draw(in: done, radius: radius, context: context)
    }
}
