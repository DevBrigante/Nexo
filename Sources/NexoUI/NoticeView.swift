import AppKit
import NexoCanvas
import NexoProtocol

/// What happened to the places of the terminals. Shows for a moment, and only when there is nothing wrong to tell.
enum LayoutMessage: Equatable, Sendable {
    /// `count` is of the terminals that changed.
    case done(LayoutChange.Kind, count: Int = 1)
    case undone(LayoutChange.Kind)
    case redone(LayoutChange.Kind)
    /// By Esc, before the release.
    case resizeCancelled

    var text: String {
        switch self {
        case .done(.move, count: 1): "Terminal reposicionado pelo topo."
        case .done(.move, let count): "\(count) terminais movidos juntos."
        case .done(.resize, count: 1): "Terminal redimensionado."
        case .done(.resize, let count): "\(count) terminais redimensionados."
        case .done(.align, _): "Terminais alinhados."
        case .done(.distribute, _): "Terminais distribuídos."
        case .undone(.move): "Movimento desfeito."
        case .undone(.resize): "Tamanho desfeito."
        case .undone(.align): "Alinhamento desfeito."
        case .undone(.distribute): "Distribuição desfeita."
        case .redone(.move): "Movimento refeito."
        case .redone(.resize): "Tamanho refeito."
        case .redone(.align): "Alinhamento refeito."
        case .redone(.distribute): "Distribuição refeita."
        case .resizeCancelled: "Tamanho anterior restaurado."
        }
    }

    var action: String? {
        switch self {
        case .done, .redone: "Desfazer"
        case .undone: "Refazer"
        case .resizeCancelled: nil
        }
    }
}

/// What the canvas has to say outside the terminals.
enum CanvasNotice: Equatable, Sendable {
    case shellFailedToOpen
    case destinationChanged
    case noService
    case serviceStopped
    case otherVersion
    case layoutNotSaved
    case newerLayout
    case layout(LayoutMessage)

    var text: String {
        switch self {
        case .shellFailedToOpen: "O Mac não conseguiu abrir o shell configurado."
        case .destinationChanged: "A pasta de destino mudou. Desenhe a área novamente."
        case .noService: "Não foi possível iniciar o serviço do Nexo."
        case .serviceStopped: "O serviço parou e os terminais foram encerrados."
        case .otherVersion: "Os terminais abertos são de outra versão do Nexo."
        case .layoutNotSaved: "Não foi possível salvar o layout neste Mac."
        case .newerLayout: "Este layout é de uma versão mais nova do Nexo."
        case .layout(let message): message.text
        }
    }

    var action: String? {
        switch self {
        case .noService, .layoutNotSaved, .otherVersion: "Tentar de novo"
        case .shellFailedToOpen, .destinationChanged, .serviceStopped, .newerLayout: "Voltar"
        case .layout(let message): message.action
        }
    }

    func textColor(_ tokens: Tokens) -> ColorValue {
        switch self {
        case .destinationChanged: tokens.warning
        case .shellFailedToOpen, .noService, .serviceStopped, .otherVersion, .layoutNotSaved, .newerLayout: tokens.error
        case .layout: tokens.text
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
        text = TextLabel(notice.text, font: Fonts.notice, color: notice.textColor(tokens).ns)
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
        text.color = notice.textColor(tokens).ns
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
