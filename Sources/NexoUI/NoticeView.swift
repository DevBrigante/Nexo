import AppKit

/// What the canvas has to say outside the terminals.
enum CanvasNotice: Equatable, Sendable {
    case shellFailedToOpen
    case noService
    case serviceStopped
    case otherVersion
    case layoutNotSaved
    case newerLayout

    var text: String {
        switch self {
        case .shellFailedToOpen: "O Mac não conseguiu abrir o shell configurado."
        case .noService: "Não foi possível iniciar o serviço do Nexo."
        case .serviceStopped: "O serviço parou e os terminais foram encerrados."
        case .otherVersion: "Os terminais abertos são de outra versão do Nexo."
        case .layoutNotSaved: "Não foi possível salvar o layout neste Mac."
        case .newerLayout: "Este layout é de uma versão mais nova do Nexo."
        }
    }

    /// `nil` when there is nothing to do here: another version can only be solved outside this window.
    var action: String? {
        switch self {
        case .noService, .layoutNotSaved: "Tentar de novo"
        case .shellFailedToOpen, .serviceStopped, .newerLayout: "Voltar"
        case .otherVersion: nil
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

    private var buttonWidth: CGFloat { button.map { $0.label.naturalWidth + Metrics.Notice.margin * 2 } ?? 0 }

    func place(in area: CGRect) {
        typealias A = Metrics.Notice
        let natural = A.margin + text.naturalWidth + (button == nil ? A.margin : A.actionSpacing - A.margin + buttonWidth)
        let width = min(max(natural, A.minWidth), A.maxWidth, area.width - A.margin * 2)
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
