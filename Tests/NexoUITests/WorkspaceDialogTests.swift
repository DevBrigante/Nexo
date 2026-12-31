import AppKit
import NexoCanvas
import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

/// The form that makes a project, or changes how one looks.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceDialogTests {
    private let scene = Scene()

    @MainActor private final class Answers {
        var all: [WorkspaceDialog.Draft?] = []
    }

    private func show(
        _ kind: WorkspaceDialog.Kind = .new, _ draft: WorkspaceDialog.Draft = .init(), theme: Theme = .light,
        answers: Answers = Answers()
    ) -> WorkspaceDialog {
        let dialog = WorkspaceDialog(kind, draft: draft, clipboard: scene.clipboard, theme: theme) { answers.all.append($0) }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()
        return dialog
    }

    private func arrow(_ key: Int) { scene.key(String(UnicodeScalar(key)!), [.function, .numericPad]) }

    // MARK: Its look

    @Test(arguments: Theme.allCases)
    func `the card has the measures of the design`(theme: Theme) {
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let dialog = show(theme: theme)
        #expect(dialog.card.frame.size == CGSize(width: 800, height: 400))
        #expect(dialog.title.text == "Novo projeto" && dialog.closeButton.isHidden)
        #expect(dialog.backButton.label.text == "Cancelar" && dialog.confirmButton.label.text == "Criar projeto")
        #expect(dialog.pages.cells.compactMap { $0.accessibilityLabel() } == ["Emoji", "Ícones"])
        #expect(dialog.folder.value.text == "Sem pasta" && dialog.folder.action.text == "Escolher")
        for grid in [dialog.emojis, dialog.icons] {
            #expect(grid.cells.count == 12 && grid.frame.size == CGSize(width: 294, height: 94))
            #expect(grid.cells.allSatisfy { $0.frame.size == CGSize(width: 44, height: 44) })
            #expect(grid.cells[1].frame.minX == 50 && grid.cells[6].frame.origin == CGPoint(x: 0, y: 50))
        }
        #expect(dialog.swatches.cells.count == 7 && dialog.swatches.cells.allSatisfy { $0.frame.width == 32 })
        #expect(dialog.swatches.cells[1].frame.minX == 43)
        #expect(dialog.emojis.cells.compactMap { ($0 as? SymbolCell)?.symbol } == WorkspaceSymbol.emojis.map(WorkspaceSymbol.emoji))
    }

    @Test(arguments: Theme.allCases, [Metrics.window, Metrics.minWindow])
    func `all of it fits in the window, and nothing covers anything`(theme: Theme, size: CGSize) {
        scene.window.setContentSize(size)
        let dialog = show(theme: theme)
        dialog.tell("Esta pasta já é do projeto “um nome comprido que ocupa mais de uma linha do cartão”.")
        scene.window.layoutIfNeeded()
        let card = dialog.card
        #expect(dialog.bounds.contains(card.frame))
        if card.frame.minX < 78 { #expect(card.frame.minY >= 48 && card.frame.height <= 420) }
        let parts: [NSView] = [
            dialog.title, dialog.pages, dialog.emojis, dialog.swatches, dialog.name, dialog.folder, dialog.folderProblem,
            dialog.backButton, dialog.confirmButton,
        ]
        for (index, part) in parts.enumerated() {
            #expect(card.bounds.contains(part.frame) && !part.frame.isEmpty, "\(index)")
            for other in parts[(index + 1)...] { #expect(!part.frame.intersects(other.frame), "\(index)") }
        }
    }

    @Test(arguments: Theme.allCases)
    func `the colors are the ones of the design, and an icon in any of them can be seen`(theme: Theme) {
        #expect(WorkspaceAccent.allCases.map(\.swatch) == [
            0x3781FC, 0x22B8A6, 0x5BC46A, 0xF2B233, 0xF07A4B, 0xE5569B, 0x9166F2,
        ].map { ColorValue($0) })
        // As they are painted: the parts behind let the background through.
        let parts = WorkspaceIcon.allCases.flatMap(\.drawing.parts)
        func isSeen(_ color: ColorValue, on grounds: [ColorValue], faintness: CGFloat = WorkspaceMark.faintness) -> Bool {
            let opacities = Set(parts.map { $0.opacity(faintness) })
            // There are still two tones.
            guard opacities.count > 1, opacities.contains(1), !grounds.isEmpty else { return false }
            return opacities.allSatisfy { opacity in
                grounds.allSatisfy { Contrast.ratio(AlphaColor(color: color, alpha: opacity).over($0), $0) >= 3 }
            }
        }
        let tokens = Tokens.of(theme), all = grounds([.menu, .raised, .activeItem, .well], theme) + [tokens.selectedRowBackground]
        for accent in WorkspaceAccent.allCases { #expect(isSeen(accent.mark(theme), on: all), "\(accent)") }
        #expect(isSeen(tokens.blue, on: all) && isSeen(tokens.secondary, on: grounds([.menu, .well], theme)))

        // The project on the screen has a blue light right behind its icon, also under the pointer.
        let lit = litGrounds(theme), faintness = WorkspaceMark.faintnessOnLight
        for accent in WorkspaceAccent.allCases {
            #expect(isSeen(accent.markOnLight(theme), on: lit, faintness: faintness), "\(accent)")
        }
        #expect(isSeen(Surface.activeItemIcon(theme), on: lit, faintness: faintness))
    }

    /// What is behind each point of the icon of the open project, at the top of the window.
    private func litGrounds(_ theme: Theme) -> [ColorValue] {
        typealias M = Metrics.StripSymbol
        let face = CGRect(x: 0, y: 0, width: 120, height: Metrics.WorkspaceStrip.item)
        var found: [ColorValue] = []
        for state in [Surface.State.normal, .hovered] {
            for options in [DisplayOptions(), DisplayOptions(reducesTransparency: true)] {
                let surface = Surface.of(.activeItem, theme, state: state, options: options)
                for x in stride(from: M.leading, through: M.leading + M.size, by: 1) {
                    for y in stride(from: face.midY - M.size / 2, through: face.midY + M.size / 2, by: 1) {
                        if let color = surface.color(at: CGPoint(x: x, y: y), in: face) { found.append(color) }
                    }
                }
            }
        }
        return found
    }

    /// All the colors of these, also under the pointer.
    private func grounds(_ kinds: [Surface.Kind], _ theme: Theme) -> [ColorValue] {
        kinds.flatMap { kind in
            [Surface.State.normal, .hovered].flatMap { state in
                [DisplayOptions(), DisplayOptions(reducesTransparency: true)].flatMap { options in
                    Surface.of(kind, theme, state: state, options: options).colors(over: Tokens.of(theme).canvas)
                }
            }
        }
    }

    /// What is painted just inside the left edge of a cell, or this far from there. The pictures have 2 pixels per point.
    private func edge(of cell: NSView, _ image: NSBitmapImageRep, movedBy distance: CGFloat = 0) -> ColorValue {
        let frame = scene.canvas.convert(cell.bounds, from: cell)
        return image.color(Int((frame.minX + distance) * 2) + 1, Int(frame.midY * 2))
    }

    @Test(arguments: Theme.allCases)
    func `focus and selection rings keep their accent next to the face`(theme: Theme) throws {
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let accent = Tokens.of(theme).accent
        func expectRing(_ view: NSView) throws {
            let image = try scene.screenshot(pixelsPerPoint: 2)
            let frame = scene.canvas.convert(view.bounds, from: view)
            #expect(edge(of: view, image, movedBy: -1).isNear(accent))
            // The shadow of a field is a line of one point, next to its bottom in the window and to its top in a screenshot.
            for y in [Int(frame.minY * 2) - 1, Int(frame.maxY * 2)] {
                #expect(image.color(Int(frame.midX * 2), y).isNear(accent), "\(y)")
            }
        }

        let preset = PresetOption(.shell, theme: theme)
        let options = OptionsView([preset], label: "Terminal", widths: .equal, gap: 0)
        options.frame = CGRect(x: 250, y: 250, width: 120, height: 80)
        scene.canvas.addSubview(options)
        defer { options.removeFromSuperview() }
        try expectRing(preset)

        let choice = ChoiceField(label: "Base", theme: theme)
        choice.frame = CGRect(x: 250, y: 370, width: 160, height: 40)
        scene.canvas.addSubview(choice)
        try #require(scene.window.makeFirstResponder(choice))
        try expectRing(choice)
        choice.removeFromSuperview()

        let dialog = show(theme: theme)
        try #require(scene.window.makeFirstResponder(dialog.folder))
        try expectRing(dialog.folder)
        try #require(scene.window.makeFirstResponder(dialog.name.field))
        try expectRing(dialog.name)
        try #require(scene.window.makeFirstResponder(dialog.pages))
        try expectRing(dialog.pages.cells[0])
    }

    @Test(arguments: Theme.allCases)
    func `a color to choose has an edge that shows on the card`(theme: Theme) throws {
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let dialog = show(theme: theme), image = try scene.screenshot(pixelsPerPoint: 2), card = grounds([.menu], theme)
        for case let cell as SwatchCell in dialog.swatches.cells {
            let line = edge(of: cell, image)
            #expect(line.isNear(cell.accent.mark(theme)), "\(cell.accent)")
            #expect(card.allSatisfy { Contrast.ratio(line, $0) >= 3 }, "\(cell.accent)")
            // Inside it is still the one of the design.
            #expect(edge(of: cell, image, movedBy: 8).isNear(cell.accent.swatch), "\(cell.accent)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `an icon is painted with the parts behind as strong as they have to be`(theme: Theme) throws {
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        // A single color behind them.
        DisplayOptions.override = DisplayOptions(reducesTransparency: true)
        defer { DisplayOptions.override = DisplayOptions() }
        let dialog = show(.edit, .init(folder: "/tmp/loja", look: .init(symbol: .icon(.box), accentColor: .sun)), theme: theme)
        let cell = dialog.icons.cells[0], image = try scene.screenshot(pixelsPerPoint: 2)
        let area = scene.canvas.convert(cell.bounds, from: cell).applying(CGAffineTransform(scaleX: 2, y: 2))
        let ground = Surface.solid(.raised, theme), color = WorkspaceAccent.sun.mark(theme)
        for part in WorkspaceIcon.box.drawing.parts {
            let painted = AlphaColor(color: color, alpha: part.opacity(WorkspaceMark.faintness)).over(ground)
            let isThere = (Int(area.minY)..<Int(area.maxY)).contains { y in
                (Int(area.minX)..<Int(area.maxX)).contains { image.color($0, y).isNear(painted, 2) }
            }
            #expect(isThere, "\(part.opacity)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `with more contrast each thing to choose has an edge, and the chosen one keeps its ring`(theme: Theme) throws {
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        defer { DisplayOptions.override = DisplayOptions() }
        let dialog = show(theme: theme)
        dialog.emojis.cells[2].onClick?()
        dialog.swatches.cells[1].onClick?()
        let usual = try scene.screenshot(pixelsPerPoint: 2), line = Tokens.of(theme, strong: true).secondary
        for cell in dialog.emojis.cells + dialog.pages.cells { #expect(!edge(of: cell, usual).isNear(line)) }

        // As when the person turns it on with the form open.
        DisplayOptions.override = DisplayOptions(increasesContrast: true)
        scene.canvas.apply(theme)
        let tokens = Tokens.of(theme)
        #expect(tokens.secondary == line && grounds([.menu, .well], theme).allSatisfy { Contrast.ratio(line, $0) >= 4.5 })
        var image = try scene.screenshot(pixelsPerPoint: 2)
        for cell in dialog.pages.cells + dialog.emojis.cells + dialog.swatches.cells where !cell.isChosen {
            #expect(edge(of: cell, image).isNear(line), "\(cell.accessibilityLabel() ?? "")")
        }
        // The shadow of what is chosen falls under its ring. This is the pixel of the ring that touches the cell.
        let painted = edge(of: dialog.emojis.cells[2], image, movedBy: -1)
        #expect(painted.isNear(tokens.accent), "\(painted), not \(tokens.accent)")
        let ring = -Metrics.WorkspaceForm.swatchRing - 1.5
        #expect(edge(of: dialog.swatches.cells[1], image, movedBy: ring).isNear(tokens.accent))

        dialog.pages.cells[1].onClick?()
        image = try scene.screenshot(pixelsPerPoint: 2)
        for cell in dialog.icons.cells + [dialog.pages.cells[0]] {
            #expect(edge(of: cell, image).isNear(line), "\(cell.accessibilityLabel() ?? "")")
        }
    }

    // MARK: What is chosen

    @Test func `a symbol and a color are chosen with a click, and left with another`() throws {
        let dialog = show()
        #expect(dialog.draft.look == WorkspaceLook() && dialog.emojis.chosen == nil && dialog.icons.isHidden)
        scene.click(dialog.emojis.cells[2])
        #expect(dialog.draft.look.symbol == .emoji("🚀") && dialog.emojis.cells[2].isChosen)
        scene.click(dialog.pages.cells[1])
        #expect(dialog.emojis.isHidden && !dialog.icons.isHidden)
        // It is still the one of the other page until there is another.
        #expect(dialog.draft.look.symbol == .emoji("🚀"))
        scene.click(dialog.icons.cells[0])
        #expect(dialog.draft.look.symbol == .icon(.box) && dialog.emojis.chosen == nil)
        scene.click(dialog.swatches.cells[4])
        #expect(dialog.draft.look.accentColor == .clay)
        #expect(dialog.icons.cells.allSatisfy { ($0 as? SymbolCell)?.accent == .clay })
        // The page that is on the screen stays.
        scene.click(dialog.pages.cells[1])
        #expect(!dialog.icons.isHidden && dialog.pages.chosen == 1)
        scene.click(dialog.icons.cells[0])
        scene.click(dialog.swatches.cells[4])
        #expect(dialog.draft.look == WorkspaceLook())
    }

    @Test func `the arrows go through a grid, and Tab goes from one to the next`() throws {
        let dialog = show()
        var spoken: [String] = []
        dialog.announce = { spoken.append($0) }
        #expect(dialog.hasKeyboard(dialog.name.field))
        // The folder, "Cancelar" and the pages. Without a folder "Criar projeto" is off.
        for _ in 0..<4 { scene.key("\t", code: 48) }
        try #require(dialog.hasKeyboard(dialog.emojis))
        #expect(dialog.emojis.cells[0].hasRing && dialog.emojis.chosen == nil)
        arrow(NSRightArrowFunctionKey)
        arrow(NSDownArrowFunctionKey)
        #expect(dialog.emojis.chosen == 7 && dialog.draft.look.symbol == .emoji("🎓") && spoken == ["Carrinho de compras", "Capelo"])
        // There is nothing below.
        arrow(NSDownArrowFunctionKey)
        #expect(dialog.emojis.chosen == 7)
        scene.key(" ", code: 49)
        #expect(dialog.emojis.chosen == nil && dialog.draft.look.symbol == nil)
        scene.key("\t", code: 48)
        #expect(dialog.hasKeyboard(dialog.swatches) && !dialog.emojis.cells[7].hasRing)
        arrow(NSRightArrowFunctionKey)
        #expect(dialog.draft.look.accentColor == .lagoon)
    }

    @Test func `the symbols say to VoiceOver what they are and which one is chosen`() {
        let look = WorkspaceLook(displayName: "Loja", symbol: .icon(.leaf), accentColor: .sun)
        let dialog = show(.edit, .init(folder: "/tmp/loja", look: look))
        #expect(dialog.icons.accessibilityRole() == .radioGroup && dialog.swatches.accessibilityLabel() == "Cor")
        let chosen = (dialog.icons.cells + dialog.swatches.cells).filter { $0.accessibilityValue() as? Bool == true }
        #expect(chosen.compactMap { $0.accessibilityLabel() } == ["Folha", "Amarelo"])
        for grid in [dialog.pages, dialog.emojis, dialog.icons, dialog.swatches] {
            let names = grid.cells.compactMap { $0.accessibilityLabel() }
            #expect(Set(names).count == grid.cells.count && names.allSatisfy { !$0.isEmpty })
            #expect(grid.cells.allSatisfy { $0.accessibilityRole() == .radioButton })
        }
    }

    // MARK: The folder and the name

    @Test func `without a folder that may be used nothing is made`() async throws {
        let answers = Answers(), dialog = show(answers: answers)
        var folders: [String?] = [nil, "/tmp/loja", "/tmp/outra"]
        dialog.chooseFolder = { folders.removeFirst() }
        dialog.checkFolder = { $0 == "/tmp/loja" ? "Esta pasta já é do projeto “loja”." : nil }
        #expect(!dialog.confirmButton.isEnabled)
        dialog.confirmButton.onClick?()
        scene.key("\r", code: 36)
        #expect(answers.all.isEmpty)

        // The person gave up on choosing.
        scene.click(dialog.folder)
        try #require(await waitUntil { folders.count == 2 })
        #expect(dialog.draft.folder == nil && dialog.folder.value.text == "Sem pasta")
        // One that is already a project.
        try #require(await waitUntil {
            if folders.count == 2 { dialog.folder.onClick?() }
            return folders.count < 2
        })
        try #require(await waitUntil { !dialog.folderProblem.text.isEmpty })
        #expect(dialog.folder.isWrong && !dialog.confirmButton.isEnabled && dialog.name.text == "loja")
        try #require(await waitUntil {
            if !folders.isEmpty { dialog.folder.onClick?() }
            return folders.isEmpty
        })
        try #require(await waitUntil { dialog.confirmButton.isEnabled })
        #expect(!dialog.folder.isWrong && dialog.folderProblem.text.isEmpty && dialog.name.text == "outra")
        scene.click(dialog.confirmButton)
        dialog.confirmButton.onClick?()
        #expect(answers.all == [WorkspaceDialog.Draft(folder: "/tmp/outra", look: WorkspaceLook(displayName: "outra"))])
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `the field says that there is no folder, and a long path ends before its button`(size: CGSize) async throws {
        scene.window.setContentSize(size)
        let dialog = show(), folder = dialog.folder, long = "/tmp/" + String(repeating: "nome-comprido/", count: 12) + "loja"
        func isWhole(_ label: TextLabel) -> Bool {
            folder.bounds.contains(label.frame) && label.frame.width >= label.naturalWidth
        }
        #expect(folder.value.text == "Sem pasta" && folder.action.text == "Escolher")
        #expect(isWhole(folder.value) && isWhole(folder.action) && folder.value.frame.maxX < folder.action.frame.minX)
        #expect(folder.accessibilityValue() as? String == "Sem pasta")

        dialog.chooseFolder = { long }
        scene.click(folder)
        try #require(await waitUntil { dialog.confirmButton.isEnabled })
        scene.window.layoutIfNeeded()
        #expect(folder.value.text == long && folder.action.text == "Trocar" && isWhole(folder.action))
        #expect(folder.value.frame.width > 0 && folder.value.frame.width < folder.value.naturalWidth)
        #expect(folder.value.frame.maxX < folder.action.frame.minX)
    }

    @Test(arguments: [("/tmp/loja/", "/tmp/loja"), ("/tmp/loja", "/tmp/loja"), ("/", "/")])
    func `a path has no slash at the end, in a new one and in one that is there`(path: String, shown: String) async throws {
        let dialog = show()
        dialog.chooseFolder = { path }
        scene.click(dialog.folder)
        try #require(await waitUntil { dialog.confirmButton.isEnabled })
        #expect(dialog.folder.value.text == shown)
        #expect(show(.edit, .init(folder: path)).folder.value.text == shown)
    }

    @Test func `a name the person wrote stays when the folder changes`() async throws {
        let dialog = show()
        dialog.chooseFolder = { "/tmp/loja" }
        dialog.name.text = "Minha loja"
        scene.click(dialog.folder)
        try #require(await waitUntil { dialog.confirmButton.isEnabled })
        #expect(dialog.name.text == "Minha loja" && dialog.folder.value.text == "/tmp/loja")
    }

    @Test func `editing keeps the folder, and an empty name is the one of the folder`() throws {
        let answers = Answers(), look = WorkspaceLook(displayName: "Loja", symbol: .emoji("🦊"), accentColor: .rose)
        let dialog = show(.edit, .init(folder: "/tmp/loja", look: look), answers: answers)
        #expect(dialog.title.text == "Editar projeto" && dialog.confirmButton.label.text == "Salvar" && dialog.confirmButton.isEnabled)
        #expect(dialog.folder.action.isHidden && !dialog.folder.isEnabled && dialog.name.text == "Loja")
        // One that is not among the ones to choose from is still there to be seen.
        #expect(dialog.emojis.chosen == 11 && dialog.emojis.cells.count == 12)
        dialog.name.text = "  "
        scene.click(dialog.confirmButton)
        #expect(answers.all == [WorkspaceDialog.Draft(folder: "/tmp/loja", look: WorkspaceLook(symbol: .emoji("🦊"), accentColor: .rose))])
    }

    @Test func `Esc and Cancelar change nothing`() {
        for byEsc in [true, false] {
            let answers = Answers(), dialog = show(.edit, .init(folder: "/tmp/loja"), answers: answers)
            scene.click(dialog.swatches.cells[0])
            if byEsc { scene.esc() } else { scene.click(dialog.backButton) }
            #expect(answers.all == [nil])
        }
    }
}
