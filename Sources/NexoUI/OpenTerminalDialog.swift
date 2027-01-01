import AppKit
import NexoCanvas
import NexoProtocol

/// What an agent opened in the home folder would reach.
final class HomeWarningView: NSView {
    static let text = "O agente terá acesso à sua pasta pessoal (~)."
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(Self.text)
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
        typealias O = Metrics.OpenTerminal
        tokens.homeWarningFill.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: O.warningRadius, yRadius: O.warningRadius).fill()
        let icon = CGRect(x: O.warningPadding, y: bounds.midY - O.warningIcon / 2, width: O.warningIcon, height: O.warningIcon)
        Icon.alert.draw(in: icon, color: tokens.warning.ns)
        let line = NSMutableAttributedString(
            string: Self.text, attributes: [.font: Fonts.homeWarning, .foregroundColor: tokens.text.ns]
        )
        line.addAttribute(.font, value: Fonts.homeWarningPath, range: (Self.text as NSString).range(of: "~"))
        line.draw(at: CGPoint(x: icon.maxX + O.warningIconGap, y: bounds.midY - line.size().height / 2))
    }
}

/// Asks what a new terminal opens with, what it is called and how it looks. It only shows and reports: `OpenTerminalFlow` keeps
/// what the person wants from then on.
final class OpenTerminalDialog: WorktreeCardView {
    /// What the next terminals open with, after this one.
    enum Later: Equatable {
        /// With a command of the person there is nothing to repeat.
        case asBefore
        case ask
        case always(TerminalPreset)
    }

    struct Answer: Equatable {
        var opening: TerminalOpening
        var later: Later
    }

    enum Side: Int, CaseIterable {
        case details, look

        var title: String {
            switch self {
            case .details: "Detalhes"
            case .look: "Aparência"
            }
        }
    }

    let tabs: OptionsView
    let presets: OptionsView
    let name: FormField
    let command: FormField
    let backgrounds: OptionsView
    let font: ChoiceField
    let sizes: OptionsView
    let sample: TerminalSampleView
    let always: SwitchButton
    /// What is wrong with the command, or why the switch is off.
    let message: TextLabel
    /// What an agent would reach here. Hidden while none is chosen, or away from the home folder.
    let homeWarning: HomeWarningView
    /// The home folder, beside the title: only there does the card say where it is.
    let place: TextLabel
    private let placeIcon: DeskIconView
    /// To VoiceOver.
    var announce: (String) -> Void = { _ in }
    var announceWarning: (String) -> Void = { _ in }
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var openMenu: (NSMenu, NSView) -> Void = { menu, field in
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: field.bounds.maxY), in: field)
    }
    private(set) var side = Side.details
    private let nameLabel, commandLabel, backgroundLabel, fontLabel, sizeLabel: TextLabel
    private let shellName: String
    private let clipboard: any Clipboard
    private let onAnswer: (Answer?) -> Void
    private let isHome: Bool
    /// An agent opens without a question in the other folders, and here it does not even come chosen. Unless the person turns the
    /// switch on, that stays as it is.
    private let keepsSaved: Bool
    /// What the person wants of the switch, also while a command of their own turns it off.
    private var wantsAlways: Bool
    /// What is in the name while the person does not write one.
    private var suggestion = ""
    /// What they wrote is theirs, also when Nexo would suggest the same. Without a letter in it, Nexo suggests again.
    private var isNameOwn = false
    private var letters = TerminalFontChoice.geistMono
    private var hasProblem = false
    private(set) var warnsAboutHome = false

    private static let backgroundChoices: [TerminalBackgroundChoice?] = [nil] + TerminalBackgroundChoice.allCases

    /// `saved` is what opens without this question. `folder` has `~` in place of the home folder. In that one, which `isHome`
    /// tells, the shell alone comes first.
    init(
        saved: TerminalPreset?, folder: String, isHome: Bool = false, shellName: String, clipboard: any Clipboard, theme: Theme,
        onAnswer: @escaping (Answer?) -> Void
    ) {
        typealias O = Metrics.OpenTerminal
        let tokens = Tokens.of(theme), preset = isHome ? .shell : saved ?? .claudeCode
        self.shellName = CleanName.clean(shellName)
        self.clipboard = clipboard
        self.onAnswer = onAnswer
        self.isHome = isHome
        keepsSaved = isHome && saved != nil && saved != .shell
        wantsAlways = saved == preset
        homeWarning = HomeWarningView(theme: theme)
        homeWarning.isHidden = true
        place = TextLabel("~", font: Fonts.openingPlace, color: tokens.secondary.ns)
        place.setAccessibilityLabel("Pasta pessoal")
        placeIcon = DeskIconView(.folder, color: tokens.secondary.ns)
        place.isHidden = !isHome
        placeIcon.isHidden = !isHome
        tabs = .segments(Side.allCases.map(\.title), label: "Seções", theme: theme)
        presets = OptionsView(
            TerminalPreset.allCases.map { PresetOption($0, theme: theme) }, chosen: TerminalPreset.allCases.firstIndex(of: preset) ?? 0,
            label: "O que abrir", widths: .equal, gap: O.regular.optionGap
        )
        name = FormField(label: "Nome", placeholder: "Segue o que estiver aberto", theme: theme)
        command = FormField(label: "Comando", placeholder: "Nenhum", theme: theme)
        command.field.font = Fonts.commandField
        backgrounds = OptionsView(
            Self.backgroundChoices.map { SwatchOption($0, theme: theme) }, label: "Fundo", widths: .square, gap: O.swatchGap
        )
        font = ChoiceField(label: "Letra", theme: theme)
        font.text = letters.title
        sizes = .segments(
            TerminalAppearance.fontSizes.map { String(Int($0)) },
            chosen: TerminalAppearance.fontSizes.firstIndex(of: TerminalAppearance.defaultFontSize) ?? 0, label: "Tamanho", theme: theme
        )
        sample = TerminalSampleView(.init(name: "", folder: folder, command: preset.command), theme: theme)
        always = SwitchButton("Abrir sempre assim", theme: theme)
        message = TextLabel(font: Fonts.caption, color: tokens.secondary.ns)
        func label(_ text: String) -> TextLabel {
            let label = TextLabel(text, font: Fonts.strongCaption, color: tokens.secondary.ns)
            // The field already has this name.
            label.setAccessibilityElement(false)
            return label
        }
        nameLabel = label("Nome")
        commandLabel = label("Comando")
        backgroundLabel = label("Fundo")
        fontLabel = label("Letra")
        sizeLabel = label("Tamanho")
        super.init(title: "O que abrir aqui?", back: "Cancelar", confirm: "Abrir", theme: theme) { onAnswer(nil) }
        // This card has only its two buttons.
        closeButton.isHidden = true
        let shared: [NSView] = [placeIcon, place, tabs, always, message, homeWarning]
        for view in shared + details + look { card.addSubview(view) }
        command.text = preset.command
        listen()
        follow()
        show(.details)
    }

    private var details: [NSView] { [presets, nameLabel, commandLabel, name, command] }
    private var look: [NSView] { [backgroundLabel, backgrounds, fontLabel, font, sizeLabel, sizes, sample] }

    private func listen() {
        for field in [name, command] {
            field.onConfirm = { [weak self] in self?.confirm() }
            field.onCancel = { [weak self] in self?.onAnswer(nil) }
            field.onTab = { [weak self] in self?.moveFocus(by: $0) }
        }
        name.onChange = { [weak self] in
            self?.isNameOwn = TerminalTitle.clean($0) != nil
            self?.showSample()
        }
        command.onChange = { [weak self] _ in self?.follow() }
        tabs.onChoose = { [weak self] in self?.show(Side.allCases[$0]) }
        presets.onChoose = { [weak self] in
            self?.command.text = TerminalPreset.allCases[$0].command
            self?.follow()
        }
        backgrounds.onChoose = { [weak self] _ in self?.showSample() }
        sizes.onChoose = { [weak self] _ in self?.showSample() }
        font.onClick = { [weak self] in self?.showFonts() }
        always.onClick = { [weak self] in
            guard let self else { return }
            wantsAlways.toggle()
            follow()
        }
        confirmButton.onClick = { [weak self] in self?.confirm() }
    }

    // MARK: What was chosen

    var preset: TerminalPreset { TerminalPreset.allCases[presets.chosen] }
    private var isOwnCommand: Bool { command.text.trimmingCharacters(in: .whitespaces) != preset.command }

    private var style: TerminalAppearance? {
        let style = TerminalAppearance(
            background: Self.backgroundChoices[backgrounds.chosen], fontName: letters, fontSize: TerminalAppearance.fontSizes[sizes.chosen]
        )
        return style.isDefault ? nil : style
    }

    /// `nil` when the header says what is open, as in any other terminal.
    private var chosenTitle: String? { isNameOwn ? TerminalTitle.clean(name.text) : nil }

    private var input: Result<Data?, TerminalCommand.Problem> {
        do throws(TerminalCommand.Problem) {
            return .success(try TerminalCommand.input(command.text))
        } catch {
            return .failure(error)
        }
    }

    /// The command is another one, or the person used the switch: the rest of the card goes along.
    private func follow() {
        let opened = TerminalPreset.opened(by: command.text), next = opened == .shell ? shellName : opened.title
        if !isNameOwn { name.text = next }
        suggestion = next
        always.isOn = wantsAlways && !isOwnCommand
        always.isEnabled = !isOwnCommand
        always.toolTip = isOwnCommand ? Self.ownCommand : nil
        warnAboutHome()
        tell()
        showSample()
    }

    /// Also when the person only wrote the name of an agent, a path to it, or a wrapper like `env`/`npx`.
    private var opensAgent: Bool { preset != .shell || TerminalPreset.invokesAgent(command.text) }

    private func warnAboutHome() {
        let warns = isHome && opensAgent
        if warns != warnsAboutHome {
            warnsAboutHome = warns
            if warns { announceWarning(HomeWarningView.text) }
        }
        showHomeWarning()
    }

    /// Only on the side that has the options, which is where it goes.
    private func showHomeWarning() {
        homeWarning.isHidden = !warnsAboutHome || side != .details
        needsLayout = true
    }

    private static let ownCommand = "“Abrir sempre assim” não vale para um comando seu."

    private func tell() {
        let problem: String? = switch input {
        case .success: nil
        case .failure(.hiddenCharacter): "O comando tem uma quebra de linha ou outro caractere que não aparece."
        case .failure(.tooLong): "O comando é longo demais para uma linha."
        }
        let isNew = problem != nil && problem != message.text
        hasProblem = problem != nil
        command.isWrong = hasProblem
        message.text = problem ?? (isOwnCommand ? Self.ownCommand : "")
        message.color = (hasProblem ? tokens.error : tokens.secondary).ns
        setConfirm(isEnabled: !hasProblem)
        if isNew, let problem { announce(problem) }
    }

    private func showSample() {
        sample.sample = TerminalSampleView.Sample(
            name: TerminalTitle.clean(name.text) ?? suggestion, folder: sample.sample.folder,
            command: CleanName.withoutControls(command.text), style: style
        )
    }

    private func confirm() {
        guard confirmButton.isEnabled, case .success(let input) = input else { return }
        onAnswer(Answer(
            opening: TerminalOpening(title: chosenTitle, style: style, input: input),
            later: isOwnCommand || (keepsSaved && !wantsAlways) ? .asBefore : wantsAlways ? .always(preset) : .ask
        ))
    }

    // MARK: Sides

    private func show(_ side: Side) {
        self.side = side
        let gone: [NSView] = side == .details ? [backgrounds, font, sizes] : [presets, name.field, command.field]
        if gone.contains(where: hasKeyboard) { window?.makeFirstResponder(tabs) }
        for view in details { view.isHidden = side != .details }
        for view in look { view.isHidden = side != .look }
        showHomeWarning()
    }

    private func showFonts() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, choice) in TerminalFontChoice.allCases.enumerated() {
            let item = NSMenuItem(title: choice.title, action: #selector(pickFont(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = choice == letters ? .on : .off
            menu.addItem(item)
        }
        openMenu(menu, font)
    }

    @objc private func pickFont(_ item: NSMenuItem) {
        letters = TerminalFontChoice.allCases[item.tag]
        font.text = letters.title
        showSample()
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        for options in [tabs, presets, backgrounds, sizes] { options.apply(theme) }
        for field in [name, command] { field.apply(theme) }
        font.apply(theme)
        sample.apply(theme)
        always.apply(theme)
        homeWarning.apply(theme)
        place.color = tokens.secondary.ns
        placeIcon.color = tokens.secondary.ns
        for label in [nameLabel, commandLabel, backgroundLabel, fontLabel, sizeLabel] { label.color = tokens.secondary.ns }
        message.color = (hasProblem ? tokens.error : tokens.secondary).ns
    }

    // MARK: Layout

    private var shape: Metrics.OpenTerminal { Metrics.OpenTerminal.isCompact(in: bounds.size) ? .compact : .regular }
    /// Also in a window that is tall enough, and too narrow for the other card.
    override var measures: Metrics.Modal { shape.isTitleBeside ? .compact : .regular }

    override func showLetters() {
        let shape = shape
        always.label.font = shape.isTitleBeside ? Fonts.strongCaption : Fonts.control
        presets.gap = shape.optionGap
        for case let option as PresetOption in presets.options { option.shape = shape }
    }

    override func layout() {
        super.layout()
        measureWindow()
        let shape = shape, measures = measures, x = shape.margin.width
        let room = homeWarning.isHidden ? 0 : shape.warningRoom
        placeCard(CGSize(width: shape.width, height: side == .details ? shape.detailsHeight + room : shape.lookHeight))
        let width = card.bounds.width - x * 2, tabsHeight = Metrics.Choice.segments, tabsWidth = tabs.naturalWidth
        let content: CGFloat
        if shape.isTitleBeside {
            tabs.frame = CGRect(x: x + width - tabsWidth, y: shape.margin.height, width: tabsWidth, height: tabsHeight)
            let titleWidth = max(0, width - tabsWidth - shape.fieldGap)
            title.place(x: x, midY: tabs.frame.midY, width: isHome ? min(title.naturalWidth, titleWidth) : titleWidth)
            placeHome(at: title.frame.maxX + shape.fieldGap)
            content = tabs.frame.maxY + shape.contentGap
        } else {
            title.place(x: x, midY: shape.margin.height + measures.titleHeight / 2, width: width - (isHome ? homeWidth : 0))
            placeHome(at: x + width - homeWidth)
            tabs.frame = CGRect(
                x: x, y: shape.margin.height + measures.titleHeight + shape.tabsGap, width: tabsWidth, height: tabsHeight
            )
            content = tabs.frame.maxY + shape.contentGap
        }
        let end = side == .details ? placeDetails(shape, x: x, y: content, width: width) : placeLook(shape, x: x, y: content, width: width)
        let buttonsTop = card.bounds.height - shape.margin.height - measures.buttonHeight
        message.place(x: x, midY: (end + buttonsTop) / 2, width: width)
        placeButtons([backButton, confirmButton], y: buttonsTop, right: x)
        always.frame = CGRect(
            x: x, y: buttonsTop, width: min(always.naturalWidth, max(0, backButton.frame.minX - shape.fieldGap - x)),
            height: measures.buttonHeight
        )
    }

    private var homeWidth: CGFloat { Metrics.OpenTerminal.placeIcon + Metrics.OpenTerminal.placeIconGap + place.naturalWidth }

    private func placeHome(at x: CGFloat) {
        typealias O = Metrics.OpenTerminal
        let middle = title.frame.midY
        placeIcon.frame = CGRect(x: x, y: middle - O.placeIcon / 2, width: O.placeIcon, height: O.placeIcon)
        place.place(x: placeIcon.frame.maxX + O.placeIconGap, midY: middle, width: place.naturalWidth)
    }

    /// Below its name. Returns where it ends.
    private func place(_ view: NSView, below label: TextLabel, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGFloat {
        label.place(x: x, midY: y + label.lineHeight / 2, width: width)
        view.frame = CGRect(x: x, y: y + label.lineHeight + shape.labelGap, width: width, height: height)
        return view.frame.maxY
    }

    private func placeDetails(_ shape: Metrics.OpenTerminal, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        presets.frame = CGRect(x: x, y: y, width: width, height: shape.optionHeight)
        var top = presets.frame.maxY + shape.fieldsGap
        if !homeWarning.isHidden {
            typealias O = Metrics.OpenTerminal
            homeWarning.frame = CGRect(x: x, y: presets.frame.maxY + O.warningTop, width: width, height: O.warningHeight)
            top = homeWarning.frame.maxY + O.warningEnd
        }
        let half = ((width - shape.fieldGap) / 2).rounded(.down), height = Metrics.Field.height
        _ = place(name, below: nameLabel, x: x, y: top, width: half, height: height)
        return place(command, below: commandLabel, x: x + width - half, y: top, width: half, height: height)
    }

    private func placeLook(_ shape: Metrics.OpenTerminal, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
        let half = ((width - shape.columnGap) / 2).rounded(.down)
        var end = place(backgrounds, below: backgroundLabel, x: x, y: y, width: half, height: shape.swatch)
        end = place(font, below: fontLabel, x: x, y: end + shape.fontGap, width: half, height: Metrics.Field.height)
        end = place(sizes, below: sizeLabel, x: x, y: end + shape.sizeGap, width: sizes.naturalWidth, height: Metrics.Choice.segments)
        sample.frame = CGRect(x: x + width - half, y: y, width: half, height: end - y)
        return end
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { side == .details ? [name.field, command.field] : [] }

    override var stops: [NSView] {
        let own: [NSView] = side == .details ? [presets, name.field, command.field] : [backgrounds, font, sizes]
        return [tabs] + own + [always, backButton, confirmButton]
    }

    /// All of the name is chosen, so that what is written takes its place.
    override func takeKeyboard() { window?.makeFirstResponder(name.field) }

    /// Return opens the terminal, wherever the keyboard is. Only on the button that gives up it does what that one says.
    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        if event.isARepeat { return }
        if hasKeyboard(backButton) { onAnswer(nil) } else { confirm() }
    }

    /// A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        for field in [name, command] where field.edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
