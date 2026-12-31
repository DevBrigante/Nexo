import AppKit
import NexoCanvas

/// What can be put on the canvas, one below the other. It opens from the round button, which `CanvasView` keeps above it.
/// `CanvasView` hands it the clicks and the keys.
final class CreateMenuView: NSView {
    enum Choice: Equatable {
        /// Turns on the tool that draws it.
        case element(CanvasElement)
        case wire, worktree
        /// What the rail has, in a window without it.
        case search, map, feedback

        static var terminal: Choice { .element(.terminal) }
    }

    struct Entry {
        let choice: Choice
        let tool: ElementTool

        static var terminal: Entry {
            Entry(choice: .terminal, tool: ElementTool(
                icon: .terminal, label: "Terminal", help: "Clique e arraste no canvas para desenhar a área de um terminal"
            ))
        }
        static var wire: Entry {
            Entry(choice: .wire, tool: ElementTool(icon: .wire, label: "Cabo", help: "Conectar o terminal em uso a outro"))
        }
        static var worktree: Entry {
            Entry(choice: .worktree, tool: ElementTool(icon: .worktree, label: "Worktree", help: "Criar uma worktree"))
        }
        static var search: Entry {
            Entry(choice: .search, tool: ElementTool(
                icon: .find, label: "Buscar", help: "Buscar terminais, worktrees e projetos"
            ))
        }
        static var map: Entry {
            Entry(choice: .map, tool: ElementTool(icon: .map, label: "Mapa", help: "Mostrar o mapa do projeto"))
        }
        static var feedback: Entry {
            Entry(choice: .feedback, tool: ElementTool(
                icon: .feedback, label: "Enviar feedback", help: "Contar um problema ou uma sugestão"
            ))
        }
    }

    let items: [CreateMenuItem]
    private var theme: Theme

    /// `isEnabled` is asked once: with the menu open, no terminal has the keyboard.
    init(
        _ entries: [Entry], theme: Theme, isEnabled: (Choice) -> Bool, onChoose: @escaping (Choice) -> Void
    ) {
        self.theme = theme
        items = entries.map { entry in
            let item = CreateMenuItem(entry, theme: theme)
            item.isEnabled = isEnabled(entry.choice)
            item.onClick = { onChoose(entry.choice) }
            return item
        }
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel("Criar")
        items.forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func item(_ choice: Choice) -> CreateMenuItem? { items.first { $0.choice == choice } }

    func apply(_ theme: Theme) {
        self.theme = theme
        items.forEach { $0.apply(theme) }
        castAround()
        needsDisplay = true
    }

    /// Around the button that opened it.
    func place(around button: CGRect) {
        typealias M = Metrics.CreateMenu
        frame = CGRect(
            x: button.midX - M.around, y: button.midY - M.around, width: M.cardX + M.width,
            height: M.firstRow + M.step * CGFloat(items.count)
        )
        for (index, item) in items.enumerated() {
            item.frame = CGRect(
                x: M.cardX + M.margin, y: M.firstRow + M.step * CGFloat(index), width: M.width - M.margin * 2, height: M.row
            )
        }
        castAround()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { castAround() }
    }

    private func castAround() {
        castShadow(CreateMenuPainting.shadow(theme), radius: 0)
        layer?.shadowPath = CreateMenuPainting.path(in: bounds.size)
    }

    /// Grows out of the button. With less motion it only fades.
    func appear() {
        let isReduced = DisplayOptions.current.reducesMotion, fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        let animation = CAAnimationGroup()
        animation.animations = [fade]
        animation.duration = isReduced ? Metrics.Motion.reduced : Metrics.Motion.menu
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        if !isReduced {
            let around = Metrics.CreateMenu.around, growth = CABasicAnimation(keyPath: "transform")
            var start = CATransform3DMakeTranslation(around, around, 0)
            start = CATransform3DScale(start, Metrics.CreateMenu.startScale, Metrics.CreateMenu.startScale, 1)
            growth.fromValue = CATransform3DTranslate(start, -around, -around, 0)
            animation.animations?.append(growth)
        }
        layer?.add(animation, forKey: "appear")
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Beside the neck there is only what is behind it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let place = superview.map { convert(point, from: $0) } ?? point
        return CreateMenuPainting.path(in: bounds.size).contains(place) ? super.hitTest(point) : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        CreateMenuPainting.draw(in: bounds, theme, context)
    }

    // MARK: Keyboard

    /// None until the first arrow.
    private(set) var selected: CreateMenuItem? {
        didSet {
            guard selected !== oldValue else { return }
            oldValue?.isSelected = false
            selected?.isSelected = true
            if let selected { NSAccessibility.post(element: selected, notification: .focusedUIElementChanged) }
        }
    }

    func moveSelection(by step: Int) {
        let choices = items.filter(\.isEnabled)
        guard !choices.isEmpty else { return }
        let start = step > 0 ? -1 : 0
        let next = (choices.firstIndex { $0 === selected } ?? start) + step
        selected = choices[(next + choices.count) % choices.count]
    }

    func chooseSelected() {
        if let selected, selected.isEnabled { selected.onClick?() }
    }
}

final class CreateMenuItem: Clickable {
    let choice: CreateMenuView.Choice
    let text: TextLabel
    /// With the arrows.
    fileprivate(set) var isSelected = false { didSet { showLook() } }
    private let icon: DeskIcon
    private var theme: Theme

    init(_ entry: CreateMenuView.Entry, theme: Theme) {
        choice = entry.choice
        icon = entry.tool.icon
        self.theme = theme
        text = TextLabel(entry.tool.label, font: Fonts.menuCreate, color: Tokens.of(theme).text.ns)
        super.init(label: entry.tool.label)
        setAccessibilityRole(.menuItem)
        setAccessibilityHelp(entry.tool.help)
        // The button already says it.
        text.setAccessibilityElement(false)
        addSubview(text)
    }

    func apply(_ theme: Theme) {
        self.theme = theme
        text.color = Tokens.of(theme).text.ns
        needsDisplay = true
    }

    override func hoverChanged() { showLook() }
    override func pressChanged() { showLook() }
    override func enabledChanged() { showLook() }
    override func isAccessibilityFocused() -> Bool { isSelected }

    private func showLook() {
        alphaValue = isEnabled ? 1 : Surface.disabledOpacity
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        typealias M = Metrics.CreateMenu
        let x = M.padding + M.icon + M.iconGap
        text.place(x: x, midY: bounds.midY, width: max(0, bounds.width - x - M.padding))
    }

    override func draw(_ dirtyRect: NSRect) {
        typealias M = Metrics.CreateMenu
        let tokens = Tokens.of(theme), isLit = isSelected || look != .normal
        if isLit, let context = NSGraphicsContext.current?.cgContext {
            let state: Surface.State = look == .pressed ? .pressed : .normal
            Surface.of(.subtle, theme, state: state, options: .current).draw(in: bounds, radius: bounds.height / 2, context: context)
        }
        icon.draw(
            in: CGRect(x: M.padding, y: bounds.midY - M.icon / 2, width: M.icon, height: M.icon),
            color: (isLit ? tokens.blue : tokens.secondary).ns
        )
    }
}
