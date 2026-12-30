import AppKit
import NexoCanvas

/// Asks when the person wants to hear of a note. It only shows and reports: `NoteFlow` keeps the reminder.
final class ReminderDialog: WorktreeCardView {
    struct Answer: Equatable {
        var time: WallTime
        var repetition: NoteReminder.Repetition
        var alsoOnMac: Bool
    }

    let day: FormField
    let time: FormField
    let repetition: ChoiceField
    let problem: TextLabel
    let box: CheckBox
    let boxButton: ActionButton
    /// Why the box is off again, or what it waits for.
    let refusal: TextLabel
    let help: TextLabel
    /// Asks macOS whether Nexo may tell the person there too.
    var askMac: @MainActor () async -> Bool = { false }
    /// To VoiceOver.
    var announce: (String) -> Void = { _ in }
    /// A menu keeps the main thread until it closes, and no test can wait for that.
    var openMenu: (NSMenu, NSView) -> Void = { menu, field in
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: field.bounds.maxY), in: field)
    }
    private let labels: [TextLabel]
    private var chosen: NoteReminder.Repetition
    /// What macOS has not answered yet.
    private var question: Task<Void, Never>?
    private let now: () -> WallTime
    private let clipboard: any Clipboard
    private let onAnswer: (Answer?) -> Void

    /// `about` is the title of the note.
    init(
        about title: String, _ reminder: NoteReminder?, now: @escaping () -> WallTime, clipboard: any Clipboard, theme: Theme,
        onAnswer: @escaping (Answer?) -> Void
    ) {
        typealias F = Metrics.WorktreeForm
        let tokens = Tokens.of(theme), secondary = tokens.secondary.ns
        self.now = now
        self.clipboard = clipboard
        self.onAnswer = onAnswer
        chosen = reminder?.repetition ?? .never
        let letters = Fonts.worktreeLabel(.regular)
        labels = ["Quando", "Horário", "Repetir"].map { TextLabel($0, font: letters, color: secondary) }
        day = FormField(
            label: "Quando", placeholder: "Ex. amanhã", button: IconButton(.down, size: F.icon, label: "Escolher o dia", theme: theme),
            theme: theme
        )
        time = FormField(
            label: "Horário", placeholder: "Ex. 16:00", button: IconButton(.down, size: F.icon, label: "Escolher o horário", theme: theme),
            theme: theme
        )
        repetition = ChoiceField(label: "Repetir", theme: theme)
        problem = TextLabel(font: letters, color: tokens.error.ns)
        box = CheckBox(label: "Avisar também no Mac", theme: theme)
        boxButton = ActionButton("Avisar também no Mac", style: .selection, theme: theme)
        boxButton.label.font = Metrics.Modal.regular.textFont
        refusal = TextLabel(font: letters, color: tokens.warning.ns)
        help = TextLabel("Se o Nexo estiver fechado, mostrar ao voltar.", font: letters, color: secondary)
        super.init(
            title: ReminderText.question(about: title), back: "Cancelar", confirm: "Salvar lembrete", theme: theme
        ) { onAnswer(nil) }
        for label in labels {
            card.addSubview(label)
            // The field already has this name.
            label.setAccessibilityElement(false)
        }
        // The box already has it.
        boxButton.setAccessibilityElement(false)
        boxButton.label.setAccessibilityElement(false)
        for view in [day, time, repetition, problem, box, boxButton, refusal, help] { card.addSubview(view) }
        fill(with: reminder)
        listen()
    }

    private func fill(with reminder: NoteReminder?) {
        let now = now(), morning = now.at(ReminderText.morning)
        let time = reminder?.next ?? (now < morning ? morning : morning.adding(days: 1))
        day.text = ReminderText.day(time, now: now)
        self.time.text = ReminderText.time(time)
        repetition.text = ReminderText.name(chosen)
        box.isOn = reminder?.alsoOnMac == true
    }

    private func listen() {
        for field in [day, time] {
            field.onChange = { [weak self] _ in self?.tell(nil) }
            field.onConfirm = { [weak self] in self?.save() }
            field.onCancel = { [weak self] in self?.onAnswer(nil) }
            field.onTab = { [weak self] in self?.moveFocus(by: $0) }
        }
        day.button?.onClick = { [weak self] in self?.showDays() }
        time.button?.onClick = { [weak self] in self?.showTimes() }
        repetition.onClick = { [weak self] in self?.showRepetitions() }
        box.onClick = { [weak self] in self?.toggleMac() }
        boxButton.onClick = box.onClick
        confirmButton.onClick = { [weak self] in self?.save() }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        day.apply(theme)
        time.apply(theme)
        repetition.apply(theme)
        box.apply(theme)
        boxButton.apply(theme)
        for label in labels + [help] { label.color = tokens.secondary.ns }
        problem.color = tokens.error.ns
        refusal.color = tokens.warning.ns
    }

    // MARK: Answer

    private enum Problem {
        case day, time, past

        var text: String {
            switch self {
            case .day: "Escreva um dia, como amanhã ou 4/1."
            case .time: "Escreva um horário, como 16:00."
            case .past: "Escolha um horário que ainda não passou."
            }
        }
    }

    private func tell(_ found: Problem?) {
        problem.text = found?.text ?? ""
        day.isWrong = found == .day
        time.isWrong = found == .time || found == .past
        guard let found else { return }
        window?.makeFirstResponder(found == .day ? day.field : time.field)
        announce(found.text)
    }

    private func save() {
        guard question == nil else { return }
        let now = now()
        guard let day = ReminderText.readDay(day.text, today: now) else { return tell(.day) }
        guard let (hour, minute) = ReminderText.readTime(time.text) else { return tell(.time) }
        let time = day.at(hour, minute)
        guard time > now else { return tell(.past) }
        onAnswer(Answer(time: time, repetition: chosen, alsoOnMac: box.isOn))
    }

    /// Only now, when the person wants it, is macOS asked.
    private func toggleMac() {
        question?.cancel()
        question = nil
        refusal.text = ""
        box.isOn.toggle()
        if box.isOn {
            refusal.text = "Responda ao pedido do macOS."
            question = Task { [weak self, askMac] in
                let isAllowed = await askMac()
                if !Task.isCancelled { self?.macAnswered(isAllowed) }
            }
        }
        setConfirm(isEnabled: question == nil)
    }

    private func macAnswered(_ isAllowed: Bool) {
        question = nil
        box.isOn = isAllowed
        refusal.text = isAllowed ? "" : "O macOS não deixou. Ative em Ajustes do Sistema > Notificações."
        if !isAllowed { announce(refusal.text) }
        setConfirm(isEnabled: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { question?.cancel() }
    }

    // MARK: Menus

    private func show(_ titles: [String], chosen: String, from field: NSView, _ action: Selector) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (i, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = title == chosen ? .on : .off
            menu.addItem(item)
        }
        openMenu(menu, field)
    }

    private func showDays() {
        let now = now()
        let days = (0..<Metrics.ReminderForm.days).map { ReminderText.day(now.adding(days: $0), now: now) }
        show(days, chosen: day.text, from: day, #selector(pickDay(_:)))
    }

    private func showTimes() {
        let now = now()
        show(
            Metrics.ReminderForm.hours.map { ReminderText.time(now.at($0)) }, chosen: time.text, from: time, #selector(pickTime(_:))
        )
    }

    private func showRepetitions() {
        let all = NoteReminder.Repetition.allCases.map(ReminderText.name)
        show(all, chosen: repetition.text, from: repetition, #selector(pickRepetition(_:)))
    }

    @objc private func pickDay(_ item: NSMenuItem) { pick(item.title, in: day) }
    @objc private func pickTime(_ item: NSMenuItem) { pick(item.title, in: time) }

    private func pick(_ text: String, in field: FormField) {
        tell(nil)
        field.text = text
    }

    @objc private func pickRepetition(_ item: NSMenuItem) {
        chosen = NoteReminder.Repetition.allCases[item.tag]
        repetition.text = item.title
    }

    // MARK: Layout

    override func showLetters() {
        let letters = Fonts.worktreeLabel(measures)
        for label in labels + [problem, refusal, help] { label.font = letters }
        boxButton.label.font = measures.textFont
    }

    override func layout() {
        super.layout()
        typealias R = Metrics.ReminderForm
        typealias N = Metrics.NoteForm
        measureWindow()
        let measures = measures, x = measures.margin
        let width = min(R.width, room.width) - x * 2, half = ((width - R.columnGap) / 2).rounded(.down)
        func place(_ index: Int, _ field: NSView, x: CGFloat, width: CGFloat, top: CGFloat) {
            labels[index].place(x: x, midY: top + labels[index].lineHeight / 2, width: width)
            field.frame = CGRect(x: x, y: top + N.labelToField, width: width, height: N.field)
        }
        place(0, day, x: x, width: width, top: measures.header)
        let second = day.frame.maxY + N.gap
        place(1, time, x: x, width: half, top: second)
        place(2, repetition, x: x + width - half, width: half, top: second)
        problem.place(x: x, midY: time.frame.maxY + N.gap / 2, width: width)
        let reach = R.boxReach, boxTop = time.frame.maxY + N.gap
        // The box itself is in line with the fields, and what takes the click goes a little past it.
        box.frame = CGRect(x: x - (reach - Metrics.CheckBox.side) / 2, y: boxTop, width: reach, height: reach)
        let textX = x + Metrics.CheckBox.side + R.boxGap
        boxButton.frame = CGRect(
            x: textX, y: boxTop, width: min(boxButton.label.naturalWidth, max(0, x + width - textX)), height: reach
        )
        var end = boxTop + reach + measures.textGap
        for label in [refusal, help] {
            label.place(x: x, midY: end + label.lineHeight / 2, width: width)
            end += label.lineHeight + measures.textGap
        }
        let buttonsTop = end - measures.textGap + measures.bodyGap
        placeCard(CGSize(width: width + x * 2, height: buttonsTop + measures.buttonHeight + measures.margin))
        placeButtons([backButton, confirmButton], y: buttonsTop)
    }

    // MARK: Keyboard

    override var textFields: [NSTextField] { [day.field, time.field] }
    override var stops: [NSView] { [day.field, time.field, repetition, box, backButton, confirmButton] }
    override func takeKeyboard() { window?.makeFirstResponder(day.field) }

    override func moveFocus(by step: Int) {
        box.showsFocusRing = true
        super.moveFocus(by: step)
    }

    /// Return is for whatever has the keyboard. In a text field it comes to `onConfirm`, and not here.
    override func keyDown(with event: NSEvent) {
        guard ["\r", "\u{03}"].contains(event.charactersIgnoringModifiers) else { return super.keyDown(with: event) }
        if event.isARepeat { return }
        if let control = stops.first(where: hasKeyboard) as? Clickable, control.isEnabled { control.onClick?() }
    }

    /// A window asks its views before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        for field in [day, time] where field.edit(event, clipboard: clipboard) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
