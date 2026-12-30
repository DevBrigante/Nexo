import AppKit
import NexoProtocol

public enum Theme: Sendable, CaseIterable {
    case light, dark
}

extension ColorValue {
    var ns: NSColor { ns(1) }

    func ns(_ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: alpha)
    }
}

struct AlphaColor: Sendable, Equatable {
    let color: ColorValue
    let alpha: CGFloat

    var ns: NSColor { color.ns(alpha) }
}

struct Tokens: Sendable {
    /// `error` is for what failed, `warning` for what the person has to put right or do again.
    let canvas, gridLines, text, secondary, blue, error, warning, success: ColorValue
    /// `toolbarBorder` also outlines the notice.
    let toolbarBackground, toolbarBorder: ColorValue
    let dialogBackground, dialogBorder: ColorValue
    let frameHeader, frameFooter, frameBorder, frameTitle, frameIcons, frameFooterText: ColorValue
    let terminalSelection: ColorValue
    let buttonBackground, buttonBorder, buttonText: ColorValue
    let primaryButtonBackground, primaryButtonText: ColorValue
    let destructiveButtonBackground, destructiveButtonText: ColorValue
    let progressTrack: ColorValue
    /// Background of the toolbar icon while its tool is active, with the blue icon on top.
    let activeIconBackground, selectedRowBackground: ColorValue
    /// Of the button of a menu, while it is open or under the pointer.
    let menuButtonBackground: ColorValue
    /// Backgrounds for the comparison modal: active file row and diff lines.
    let diffActiveRow, diffContextBackground, diffRemovedBackground, diffAddedBackground: ColorValue
    /// The same for what a choice gives in a file in conflict.
    let previewKeptBackground, previewChosenBackground: ColorValue
    let fieldBackground, fieldBorder: ColorValue
    /// Of a box to check that stands alone in a form. In a list it has the one of the fields.
    let checkBoxBorder: ColorValue
    let tipBackground, tipText: ColorValue
    let cursorOutline, cursorLines, cursorMiddle: ColorValue
    let emptyAreaBorder: ColorValue
    /// Minimap background and terminal miniatures.
    let mapSurface, mapTerminal, mapInactiveTerminal: ColorValue
    let dialogOverlay, closeHighlight, previewFill, emptyAreaFill, mapActiveFill, shadow: AlphaColor
    /// Where a frame that is being moved came from.
    let previousPlace, previousPlaceFill: AlphaColor
    /// Inside the box around the group, and inside the lasso.
    let groupFill, lassoFill: AlphaColor
    /// Over the terminal a wire may go to.
    let wireTargetFill: AlphaColor
    /// Around the sign in the middle of a wire.
    let wireSignBorder: ColorValue
    /// The sign of a wire that carries nothing now.
    let wireSignIdle: ColorValue
    let notePaper, noteBorder, noteHeader, noteText, noteSelection: ColorValue
    /// Of the tasks that are done, and of what shows before anything is written.
    let noteFaint: ColorValue
    /// Of its icons and of what can be done in it.
    let noteAccent: ColorValue
    /// Of the box of a task, of the same one when it is done, and of the check in it.
    let noteBox, noteDoneBox, noteCheck: ColorValue
    let noteLine: ColorValue
    /// Of a Markdown file in a card of its own, and beside what the disk has.
    let editorPaper, editorBorder, draftPaper, diskPaper: ColorValue

    static func of(_ theme: Theme) -> Tokens {
        // Inlined, each color becomes a branch, and with so many in a row the compiler never finishes the release build.
        @inline(never) func color(_ light: UInt32, _ dark: UInt32) -> ColorValue {
            ColorValue(theme == .light ? light : dark)
        }
        let text = color(0x202124, 0xF1F2F4), blue = color(0x076DD7, 0x7DB5FB), areaFill = color(0x007AFF, 0x7DB5FB)
        return Tokens(
            canvas: color(0xFCFCFB, 0x141518),
            gridLines: color(0xEDEEEF, 0x1F2024),
            text: text,
            secondary: color(0x65696F, 0xACAFB6),
            blue: blue,
            error: color(0xB43225, 0xFFA3A0),
            warning: color(0x9D4A00, 0xFFBD81),
            success: color(0x16724D, 0x92DFA1),
            toolbarBackground: color(0xFFFFFF, 0x27282B),
            toolbarBorder: color(0xE6E7E9, 0x3A3B40),
            dialogBackground: color(0xFCFCFD, 0x242528),
            dialogBorder: color(0xE1E2E5, 0x3E3F44),
            frameHeader: color(0xF0F1F3, 0x28292C),
            frameFooter: color(0xF0F1F3, 0x27282B),
            frameBorder: color(0xDADCE0, 0x3A3B40),
            frameTitle: color(0x202124, 0xFFFFFF),
            frameIcons: color(0x65696F, 0xADADB2),
            frameFooterText: color(0x65696F, 0xC1C2C7),
            terminalSelection: color(0xCFE3FB, 0x2C4A73),
            buttonBackground: color(0xFFFFFF, 0x27282B),
            buttonBorder: color(0xDADCE0, 0x3A3B40),
            buttonText: text,
            primaryButtonBackground: color(0x076DD7, 0x076DD7),
            primaryButtonText: color(0xFFFFFF, 0xFFFFFF),
            destructiveButtonBackground: color(0xB43225, 0xB43225),
            destructiveButtonText: color(0xFFFFFF, 0xFFFFFF),
            progressTrack: color(0xDADCE0, 0x3A3B40),
            activeIconBackground: color(0xE6F1FF, 0x2A3B52),
            selectedRowBackground: color(0xE6F1FF, 0x2A3B52),
            menuButtonBackground: color(0xE9EAED, 0x3A3B40),
            diffActiveRow: color(0xE4EEFD, 0x2A3B52),
            diffContextBackground: color(0xF4F5F6, 0x1C1D20),
            diffRemovedBackground: color(0xFFE7E5, 0x3D2225),
            diffAddedBackground: color(0xDEF3E7, 0x1B3529),
            previewKeptBackground: color(0xF0F1F3, 0x1C1D20),
            previewChosenBackground: color(0xDDF2E5, 0x1B3529),
            fieldBackground: color(0xFFFFFF, 0x1C1D20),
            fieldBorder: color(0xDADCE0, 0x3E3F44),
            checkBoxBorder: color(0xA2A6A9, 0x76797F),
            tipBackground: color(0x303135, 0x3A3B40),
            tipText: color(0xFFFFFF, 0xFFFFFF),
            cursorOutline: color(0xFFFFFF, 0xFFFFFF),
            cursorLines: color(0x202124, 0x202124),
            cursorMiddle: color(0x076DD7, 0x076DD7),
            emptyAreaBorder: color(0xADB6C2, 0x4E525A),
            mapSurface: color(0xF0F1F3, 0x1A1B1E),
            mapTerminal: color(0x1C1D20, 0xE5E7EB),
            mapInactiveTerminal: color(0x65696F, 0x8B8F97),
            dialogOverlay: AlphaColor(color: ColorValue(0x182333), alpha: 0.25),
            closeHighlight: AlphaColor(color: color(0x202124, 0xFFFFFF), alpha: theme == .light ? 0.10 : 0.13),
            previewFill: AlphaColor(color: ColorValue(0x007AFF), alpha: 0.04),
            emptyAreaFill: AlphaColor(color: color(0xFFFFFF, 0x1C1D20), alpha: 0.5),
            mapActiveFill: AlphaColor(color: areaFill, alpha: theme == .light ? 0.063 : 0.12),
            shadow: AlphaColor(color: ColorValue(0x18212B), alpha: 0.16),
            previousPlace: AlphaColor(color: blue, alpha: 0.4),
            previousPlaceFill: AlphaColor(color: areaFill, alpha: 0.02),
            groupFill: AlphaColor(color: areaFill, alpha: 0.024),
            lassoFill: AlphaColor(color: areaFill, alpha: 0.086),
            wireTargetFill: AlphaColor(color: areaFill, alpha: 0.031),
            wireSignBorder: color(0xFFFFFF, 0x141518),
            wireSignIdle: color(0x65696F, 0x65696F),
            notePaper: color(0xFFF4BC, 0x40371F),
            noteBorder: color(0xEDDE94, 0x6A5A2C),
            noteHeader: color(0xFFEB99, 0x55451F),
            noteText: color(0x493A0C, 0xFFEDB6),
            noteSelection: color(0xFFDF70, 0x6A5A2C),
            noteFaint: color(0x7B6C3E, 0xC2AE78),
            noteAccent: color(0x806318, 0xFFDF8B),
            noteBox: color(0xFFFAE5, 0x39311B),
            noteDoneBox: color(0x806318, 0x9A7430),
            noteCheck: color(0xFFFFFF, 0xFFFFFF),
            noteLine: color(0xE6E7EB, 0x464A51),
            editorPaper: color(0xFFFAE3, 0x39311B),
            editorBorder: color(0xE9DFB3, 0x6A5A2C),
            draftPaper: color(0xFFF7CE, 0x40371F),
            diskPaper: color(0xF1F3F6, 0x1C1D20)
        )
    }
}
