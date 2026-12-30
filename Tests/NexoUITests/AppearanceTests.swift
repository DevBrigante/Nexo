import AppKit
import CoreText
import NexoCanvas
import NexoProtocol
import Testing
@testable import NexoUI

enum Contrast {
    static func ratio(_ a: ColorValue, _ b: ColorValue) -> Double {
        func channel(_ value: UInt8) -> Double {
            let c = Double(value) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ color: ColorValue) -> Double {
            0.2126 * channel(color.r) + 0.7152 * channel(color.g) + 0.0722 * channel(color.b)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

@Suite("Contrast")
struct ContrastTests {
    @Test("readable terminal", arguments: Theme.allCases)
    func terminal(theme: Theme) {
        let palette = TerminalPalette.of(theme)
        #expect(palette.isValid)
        #expect(Contrast.ratio(palette.text, palette.background) >= 4.5)
        #expect(Contrast.ratio(palette.cursor, palette.background) >= 4.5)
        // C16 a: restored text uses ANSI 8.
        #expect(Contrast.ratio(palette.ansi[8], palette.background) >= 4.5, "restored text")
        for (index, color) in palette.ansi.enumerated() where !(theme == .dark && index == 0) {
            #expect(Contrast.ratio(color, palette.background) >= 4.5, "ANSI \(index)")
        }
        #expect(Contrast.ratio(palette.text, Tokens.of(theme).terminalSelection) >= 4.5)
    }

    @Test("interface texts", arguments: Theme.allCases)
    func texts(theme: Theme) {
        let t = Tokens.of(theme)
        func composite(_ top: AlphaColor, over bottom: ColorValue) -> ColorValue {
            func mix(_ a: UInt8, _ b: UInt8) -> UInt8 {
                UInt8((Double(a) * Double(top.alpha) + Double(b) * (1 - Double(top.alpha))).rounded())
            }
            return ColorValue(r: mix(top.color.r, bottom.r), g: mix(top.color.g, bottom.g), b: mix(top.color.b, bottom.b))
        }
        let emptyAreaBackground = composite(t.emptyAreaFill, over: t.canvas)
        let areaInUse = composite(AlphaColor(0x3781FC, 0.08), over: t.canvas), preview = composite(t.previewFill, over: t.canvas)
        let pairs: [(String, ColorValue, ColorValue)] = [
            ("frame title", t.frameTitle, t.frameHeader),
            ("footer", t.frameFooterText, t.frameFooter),
            ("notice", t.text, t.toolbarBackground),
            ("error notice", t.error, t.toolbarBackground),
            ("success notice", t.success, t.toolbarBackground),
            ("warning notice", t.warning, t.toolbarBackground),
            ("notice action", t.blue, t.toolbarBackground),
            ("dialog", t.text, t.dialogBackground),
            ("secondary dialog text", t.secondary, t.dialogBackground),
            ("dialog warning", t.warning, t.dialogBackground),
            ("selected row title", t.text, t.selectedRowBackground),
            ("selected row subtitle", t.secondary, t.selectedRowBackground),
            ("disabled worktree row", t.secondary, t.dialogBackground),
            ("filter field text", t.text, t.fieldBackground),
            ("filter field placeholder", t.secondary, t.fieldBackground),
            ("search placeholder", t.secondary, t.fieldBackground),
            ("map active branch", t.blue, t.dialogBackground),
            ("map empty label", t.secondary, t.mapSurface),
            ("map active terminal", t.mapTerminal, t.mapSurface),
            ("active worktree and selected search row title", t.blue, t.selectedRowBackground),
            ("active diff file", t.blue, t.diffActiveRow),
            ("worktree being made", t.text, areaInUse),
            ("empty area in use", t.blue, areaInUse),
            ("path of the empty area in use", t.secondary, areaInUse),
            ("folder and branch of a stroke", t.secondary, preview),
            ("added lines of an area", t.success, t.canvas),
            ("removed lines of an area", t.error, t.canvas),
            ("progress", t.progress, t.dialogBackground),
            ("empty canvas title", t.text, t.canvas),
            ("empty canvas hint", t.secondary, t.canvas),
            ("active area label", t.blue, t.canvas),
            ("inactive area label", t.secondary, t.canvas),
            ("detached area label", t.warning, t.canvas),
            ("empty area path", t.secondary, emptyAreaBackground),
            ("worktree bar", t.secondary, Surface.solid(.window, theme)),
            ("name of a project", t.secondary, Surface.solid(.well, theme)),
            ("button", t.buttonText, t.buttonBackground),
            ("primary button", t.primaryButtonText, t.primaryButtonBackground),
            ("destructive button", t.destructiveButtonText, t.destructiveButtonBackground),
            ("loading title", t.text, t.canvas),
            ("loading subtitle", t.secondary, t.canvas),
            ("tip", t.tipText, t.tipBackground),
            ("zoom percentage", t.text, t.toolbarBackground),
            ("show items", t.primaryButtonText, t.primaryButtonBackground),
            ("unavailable button", t.secondary, t.frameHeader),
            ("diff summary", t.success, t.dialogBackground),
            ("diff context line", t.text, t.diffContextBackground),
            ("diff removed line", t.text, t.diffRemovedBackground),
            ("sign of a removed line", t.error, t.diffRemovedBackground),
            ("diff added line", t.text, t.diffAddedBackground),
            ("sign of an added line", t.success, t.diffAddedBackground),
            ("diff note", t.secondary, t.diffContextBackground),
            ("chosen line", t.text, t.previewChosenBackground),
            ("sign of a chosen line", t.success, t.previewChosenBackground),
            ("active diff file name", t.text, t.diffActiveRow),
            ("lines that came in, in the selected row", t.success, t.selectedRowBackground),
            ("lines that went out, in the selected row", t.error, t.selectedRowBackground),
            ("lines that went out", t.error, t.dialogBackground),
            ("line of a file with a choice", t.text, t.previewKeptBackground),
            ("note of a file with a choice", t.secondary, t.previewKeptBackground),
            ("cancel in a conversation", t.blue, t.dialogBackground),
            ("problem of a wire", t.warning, t.dialogBackground),
            ("question that was not delivered", t.error, t.dialogBackground),
            ("on a wire", t.wireText, t.wire),
            ("on a paused wire", t.wireText, t.wirePaused),
            ("on a wire that may type", t.wireTypingText, t.wireTyping),
            ("note", t.noteText, t.notePaper),
            ("note, where its paper starts", t.noteText, t.notePaperTop),
            ("selected text of a note", t.noteText, t.noteSelection),
            ("kind of a note", t.noteAccent, t.notePaper),
            ("kind of a note, where its paper starts", t.noteAccent, t.notePaperTop),
            ("done task", t.noteFaint, t.notePaper),
            ("done task, where the paper starts", t.noteFaint, t.notePaperTop),
            ("link in a note", t.noteLink, t.notePaper),
            ("link in a note, where its paper starts", t.noteLink, t.notePaperTop),
            ("delete a note", t.error, t.dialogBackground),
            ("place of a reminder that is due", t.secondary, t.dialogBackground),
        ]
        for (name, foreground, background) in pairs {
            #expect(Contrast.ratio(foreground, background) >= 4.5, "\(name)")
        }
    }

    @Test("icons", arguments: Theme.allCases)
    func icons(theme: Theme) {
        let t = Tokens.of(theme)
        let pairs: [(String, ColorValue, ColorValue)] = [
            ("frame header", t.frameIcons, t.frameHeader),
            ("shell", t.blue, t.frameHeader),
            ("frame footer", t.frameIcons, t.frameFooter),
            ("toolbar", t.text, t.toolbarBackground),
            ("worktree bar", t.secondary, Surface.solid(.window, theme)),
            ("list of the projects", t.secondary, Surface.solid(.well, theme)),
            ("active area icon", t.blue, t.canvas),
            ("inactive area icon", t.secondary, t.canvas),
            ("dialog close", t.frameIcons, t.dialogBackground),
            ("in use", t.blue, t.activeIconBackground),
            ("selected row", t.blue, t.selectedRowBackground),
            ("loading progress", t.blue, t.canvas),
            ("zoom controls", t.secondary, t.toolbarBackground),
            ("check mark", t.primaryButtonText, t.primaryButtonBackground),
            ("checked box", t.accent, t.dialogBackground),
            ("mark of a checked box", t.primaryButtonText, t.accent),
            ("box to check", t.checkBoxBorder, t.dialogBackground),
            ("ring of the keyboard", t.accent, t.dialogBackground),
            ("ring of the keyboard on the canvas", t.accent, t.canvas),
            ("switch that is off", t.trackBorder, t.dialogBackground),
            ("map inactive terminal", t.mapInactiveTerminal, t.mapSurface),
            ("wire", t.wire, t.canvas),
            ("paused wire", t.wirePaused, t.canvas),
            ("wire that may type", t.wireTyping, t.canvas),
            ("mark of a note", t.noteAccent, t.notePaper),
            ("mark of a done task", t.noteCheck, t.noteAccent),
            ("box of a task", t.noteBox, t.notePaper),
            ("box of a task, where the paper starts", t.noteBox, t.notePaperTop),
            ("options of a note", t.secondary, t.dialogBackground),
            ("reminder that is due", t.blue, t.dialogBackground),
        ]
        for (name, foreground, background) in pairs {
            #expect(Contrast.ratio(foreground, background) >= 3, "\(name)")
        }
    }

    @Test("each agent and the shell have distinct icons")
    func agentIcons() throws {
        let icons: [DisplayIcon] = [nil, .claudeCode, .codex, .antigravity].map(DisplayIcon.of)
        #expect(Set(icons).count == 4)
        for theme in Theme.allCases {
            var images: [Data] = []
            for agent in [Agent.claudeCode, .codex, .antigravity] {
                let image = try #require(AgentArtwork.cgImage(for: agent, theme: theme, pixelSize: 36))
                images.append(try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])))
            }
            let egg = try #require(AgentArtwork.cgImage(forSlug: AgentArtwork.unknownSlug, theme: theme, pixelSize: 36))
            images.append(try #require(NSBitmapImageRep(cgImage: egg).representation(using: .png, properties: [:])))
            #expect(Set(images).count == 4)
        }
    }

    @MainActor
    @Test("the terminal minimum size matches the real frame metrics")
    func minimumTerminalSizeMatchesMetrics() {
        typealias M = Metrics.TerminalFrame
        let minSize = CanvasElement.terminal.minimumSize
        // Height: header, footer, the space above the text, and two rows.
        #expect(minSize.height == M.header + M.footer + Metrics.Terminal.topMargin + TerminalScreenView.cell.height * 2)
        #expect(minSize == Metrics.Frame.minimum && CanvasMetrics.footer == Metrics.Frame.footer)
        // Width: icon, name and close button without overlap, and enough room for 12 columns.
        let closeLeft = minSize.width - M.closeInset - Metrics.Button.frame / 2
        #expect(closeLeft - (M.iconX + M.icon + M.iconGap) == M.minName)
        #expect(TerminalFrameView.grid(for: minSize) == Grid(columns: 12, rows: 2))
    }
}

@MainActor
@Suite("Fonts")
struct FontTests {
    private func glyphs(_ text: String, _ font: NSFont) -> (glyphs: [CGGlyph], width: Double) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        var all: [CGGlyph] = []
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            var part = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
            CTRunGetGlyphs(run, CFRange(), &part)
            all += part
        }
        return (all, CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private func isolated(_ text: String, _ font: NSFont) -> [CGGlyph] {
        text.flatMap { glyphs(String($0), font).glyphs }
    }

    /// SwiftTerm gets the bold this way.
    private func bold(_ font: NSFont) -> NSFont { NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
    private var terminalBold: NSFont { bold(Fonts.terminal) }

    @Test("come from the files")
    func origin() {
        #expect(Fonts.register().isEmpty)
        for font in [Fonts.secondaryText, Fonts.alertText, Fonts.heading] {
            #expect(font.familyName?.hasPrefix("Instrument Sans") == true)
        }
        #expect(Fonts.terminal.familyName == "Geist Mono" && Fonts.terminalReserve.familyName == "JetBrains Mono")
        for (font, name) in [
            (Fonts.terminal, Fonts.monoFile), (terminalBold, Fonts.monoFile),
            (Fonts.terminalReserve, Fonts.reserveFile), (bold(Fonts.terminalReserve), Fonts.reserveFile),
        ] {
            let file = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL
            // Apart from the macro, which would write the folder of the project in the log.
            let isFromTheApp = file != nil
                && file?.resolvingSymlinksInPath().path == Resources.url(name)?.resolvingSymlinksInPath().path
            #expect(isFromTheApp)
        }
    }

    @Test("weights change the width or the stroke")
    func weights() {
        let text = "Fechar terminal"
        #expect(glyphs(text, Fonts.inter(14, weight: 700)).width > glyphs(text, Fonts.inter(14, weight: 400)).width)

        // In the mono font the width is fixed: the weight shows in the painted area of the letter.
        func area(_ font: NSFont) -> Int {
            let path = CTFontCreatePathForGlyph(font, isolated("H", font)[0], nil)!
            var inside = 0
            for x in stride(from: 0.0, to: 9, by: 0.1) {
                for y in stride(from: 0.0, to: 11, by: 0.1) where path.contains(CGPoint(x: x, y: y)) {
                    inside += 1
                }
            }
            return inside
        }
        #expect(area(terminalBold) > area(Fonts.terminal))
        #expect(area(bold(Fonts.terminalReserve)) > area(Fonts.terminalReserve))
    }

    @Test("the mono cell is 8.1 wide", arguments: [400.0, 700.0])
    func cell(weight: Double) {
        for file in [Fonts.monoFile, Fonts.reserveFile] {
            let font = Fonts.mono(13.5, weight: weight, file: file)
            for text in ["a", "M", "--", "=>", "!=", "ção"] {
                #expect(abs(glyphs(text, font).width - 8.1 * Double(text.count)) < 0.001, "\(text) of \(file)")
            }
        }
    }

    @Test("mono without ligatures", arguments: ["--", "=>", "!=", "->", "==="])
    func withoutLigatures(text: String) {
        for font in [Fonts.terminal, terminalBold] {
            #expect(glyphs(text, font).glyphs == isolated(text, font))
        }
    }

    @Test("accents are present")
    func accents() {
        var units = Array("áàâãéêíóôõúçÁÀÂÃÉÊÍÓÔÕÚÇ".utf16)
        for font in [Fonts.secondaryText, Fonts.terminal] {
            var output = [CGGlyph](repeating: 0, count: units.count)
            #expect(CTFontGetGlyphsForCharacters(font, &units, &output, units.count))
        }
    }

    @Test("the zoom percentage uses weight 500 and fits its label width")
    func zoomPercentageFits() {
        #expect(Fonts.zoom == Fonts.inter(15, weight: 500))
        let zoom = ZoomControls(theme: .light) { _ in }
        zoom.frame = CGRect(x: 0, y: 0, width: Metrics.Map.mini.width, height: Metrics.Map.zoomRow)
        zoom.layout()
        zoom.percentage.layout()
        let label = zoom.percentage.label
        #expect(label.frame.width > 0)
        for text in ["100%", "156%", "32%"] {
            zoom.percentage.text = text
            #expect(label.naturalWidth <= label.frame.width, "\(text): \(label.naturalWidth) > \(label.frame.width)")
            #expect(CGFloat(glyphs(text, Fonts.zoom).width) <= label.frame.width, "\(text)")
        }
    }
}
