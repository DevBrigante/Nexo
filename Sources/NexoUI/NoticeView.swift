import AppKit
import NexoCanvas
import NexoProtocol

/// What the canvas has to say outside the terminals.
enum CanvasNotice: Equatable, Sendable {
    case shellFailedToOpen
    case noService
    case serviceStopped
    case otherVersion
    case layoutNotSaved
    /// Of a project that is not the one on the screen.
    case otherLayoutNotSaved(Workspace)
    case newerLayout
    case listNotSaved
    case newerList

    var text: String {
        switch self {
        case .shellFailedToOpen: "O Mac não conseguiu abrir o shell configurado."
        case .noService: "Não foi possível iniciar o serviço do Nexo."
        case .serviceStopped: "O serviço parou e os terminais foram encerrados."
        case .otherVersion: "Os terminais abertos são de outra versão do Nexo."
        case .layoutNotSaved: "Não foi possível salvar o layout neste Mac."
        case .otherLayoutNotSaved(let project):
            "Não foi possível salvar o layout de \(CleanName.clean(project.name)) neste Mac."
        case .newerLayout: "Este layout é de uma versão mais nova do Nexo."
        case .listNotSaved: "Não foi possível salvar a lista de projetos neste Mac."
        case .newerList: "Esta lista de projetos é de uma versão mais nova do Nexo."
        }
    }

    /// `nil` when there is nothing to do here: another version can only be solved outside this window.
    var action: String? {
        switch self {
        case .noService, .layoutNotSaved, .otherLayoutNotSaved, .listNotSaved: "Tentar de novo"
        case .shellFailedToOpen, .serviceStopped, .newerLayout, .newerList: "Voltar"
        case .otherVersion: nil
        }
    }
}

/// The notices of all the projects, one at a time on the canvas.
@MainActor
final class NoticeBoard {
    /// The person clicked the action of this one.
    var onAction: ((CanvasNotice) -> Void)?
    private let canvasView: CanvasView
    private var notices: [CanvasNotice] = []

    init(canvasView: CanvasView) {
        self.canvasView = canvasView
    }

    /// The most recent notice shows. The others come back when it leaves.
    func notify(_ notice: CanvasNotice) {
        notices.removeAll { $0 == notice }
        notices.append(notice)
        show()
    }

    func dismiss(_ notice: CanvasNotice) {
        notices.removeAll { $0 == notice }
        show()
    }

    private func show() {
        let current = notices.last
        canvasView.show(notice: current) { [weak self] in
            if let current { self?.onAction?(current) }
        }
    }
}

final class NoticeView: NSView {
    let notice: CanvasNotice
    let text: TextLabel
    let button: ActionButton?
    private var tokens: Tokens

    init(_ notice: CanvasNotice, theme: Theme, onAction: @escaping () -> Void) {
        self.notice = notice
        tokens = .of(theme)
        text = TextLabel(notice.text, font: Fonts.notice, color: tokens.error.ns)
        button = notice.action.map { ActionButton($0, style: .link, theme: theme) }
        super.init(frame: .zero)
        applyShadow(tokens, Metrics.Notice.shadow)
        addSubview(text)
        if let button {
            button.onClick = onAction
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        text.color = tokens.error.ns
        button?.apply(theme)
        applyShadow(tokens, Metrics.Notice.shadow)
        needsDisplay = true
    }

    /// The estimated width of the action, as in the design.
    private var actionWidth: CGFloat { CGFloat(button?.label.text.count ?? 0) * Metrics.Notice.actionLetter }

    /// The label is centered in the button, so this width is what makes it start where the design puts it.
    private var buttonWidth: CGFloat {
        button.map { (actionWidth + Metrics.Notice.actionInset) * 2 - $0.label.naturalWidth } ?? 0
    }

    func place(in area: CGRect) {
        typealias A = Metrics.Notice
        // Without an action there is nothing to keep apart from the text.
        let wanted = button == nil
            ? text.naturalWidth + A.margin * 2 : CGFloat(text.text.count) * A.textLetter + actionWidth + A.slack
        let width = min(max(wanted, A.minWidth), A.maxWidth, area.width - A.margin * 2)
        frame = CGRect(
            x: (area.midX - width / 2).rounded(), y: area.maxY - A.bottomInset - A.height,
            width: width, height: A.height
        )
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let margin = Metrics.Notice.margin
        // The button takes the full height, to be easy to hit.
        button?.frame = CGRect(x: bounds.width - buttonWidth, y: 0, width: buttonWidth, height: bounds.height)
        let end = button?.frame.minX ?? bounds.width - margin
        text.place(x: margin, midY: bounds.midY, width: end - margin)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCard(bounds, radius: Metrics.Notice.radius, background: tokens.toolbarBackground.ns, border: tokens.toolbarBorder.ns)
    }
}
