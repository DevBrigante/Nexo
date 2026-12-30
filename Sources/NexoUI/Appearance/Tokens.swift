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

    init(color: ColorValue, alpha: CGFloat) {
        self.color = color
        self.alpha = alpha
    }

    /// `AlphaColor(0x3781FC, 0.1)`
    init(_ hex: UInt32, _ alpha: CGFloat = 1) { self.init(color: ColorValue(hex), alpha: alpha) }

    var ns: NSColor { color.ns(alpha) }

    /// What the eye gets when this one is painted over an opaque color.
    func over(_ background: ColorValue) -> ColorValue {
        func mix(_ top: UInt8, _ bottom: UInt8) -> UInt8 {
            UInt8((CGFloat(top) * alpha + CGFloat(bottom) * (1 - alpha)).rounded())
        }
        return ColorValue(
            r: mix(color.r, background.r), g: mix(color.g, background.g), b: mix(color.b, background.b)
        )
    }
}

/// The colors of the design, one by one. What is painted with more than one, as a card or a button, is a `Surface`, and the
/// tokens of backgrounds have the color in the middle of its gradient.
struct Tokens: Sendable {
    let theme: Theme
    /// `error` is for what failed, `warning` for what the person has to put right or do again.
    /// `blue` is for texts, icons and thin lines. `accent` is stronger, for the ring of the keyboard and for what is on.
    let canvas, text, secondary, blue, accent, error, warning, success, progress: ColorValue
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
    /// Of the wires in the new look: one that works, one that is paused or has no permission, and one that may type. The
    /// letters and icons on the first two have the same color, and the ones on the last have their own.
    let wire, wirePaused, wireTyping, wireText, wireTypingText: ColorValue
    /// Around the track of a switch that is off.
    let trackBorder: ColorValue
    /// Where a list that goes on fades, at the end of a menu or of a dialog.
    let listEndFade: ColorValue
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

    /// `strong` is for who asked macOS for more contrast, and `opaque` for less transparency.
    static func of(
        _ theme: Theme, strong: Bool = DisplayOptions.increasesContrast, opaque: Bool = DisplayOptions.reducesTransparency
    ) -> Tokens {
        // Inlined, each color becomes a branch, and with so many in a row the compiler never finishes the release build.
        @inline(never) func color(_ light: UInt32, _ dark: UInt32) -> ColorValue {
            ColorValue(theme == .light ? light : dark)
        }
        let text = color(0x14161D, 0xF3F4F8), blue = color(0x1C53C9, 0x7FB4FF), accent = color(0x2261F0, 0x3781FC)
        let secondary = strong ? color(0x3A3F4D, 0xD5D8E0) : color(0x575C6B, 0xA6A9B5)
        // The separator of the design, over a card.
        let line = strong ? color(0x575C6B, 0xA6A9B5) : color(0xE4E6EE, 0x36373C)
        let raised = color(0xFAFBFE, 0x25262B), subtle = color(0xECEFF8, 0x323338)
        let action = ColorValue(0x2456FA), field = color(0xEDF0F6, 0x0F1013), white = ColorValue(0xFFFFFF)
        let terminal = color(0xFBFCFE, 0x1B1C21), track = strong ? line : color(0xC9CFDD, 0x3A3C45)
        let trackLine = color(0x7F8698, 0x747987)
        // Of a comparison, over the background of its lines.
        let added = AlphaColor(color: color(0x0F6E47, 0x50D28C), alpha: theme == .light ? 0.12 : 0.13).over(field)
        let removed = AlphaColor(color: color(0xB3292E, 0xFF6E6E), alpha: theme == .light ? 0.10 : 0.13).over(field)
        return Tokens(
            theme: theme,
            canvas: color(0xE3E6EE, 0x101013),
            text: text,
            secondary: secondary,
            blue: blue,
            accent: accent,
            error: color(0xB3292E, 0xFF8E8E),
            warning: color(0x835200, 0xFFC56B),
            success: color(0x0F6E47, 0x66E0A0),
            progress: color(0x0A687A, 0x5AD6E8),
            toolbarBackground: raised,
            toolbarBorder: line,
            dialogBackground: raised,
            dialogBorder: line,
            frameHeader: color(0xFFFFFF, 0x1F2026),
            frameFooter: terminal,
            frameBorder: strong ? secondary : color(0xD3D8E4, 0x33353C),
            frameTitle: text,
            frameIcons: secondary,
            frameFooterText: secondary,
            terminalSelection: color(0xCFE3FB, 0x2C4A73),
            buttonBackground: subtle,
            buttonBorder: line,
            buttonText: text,
            primaryButtonBackground: action,
            primaryButtonText: white,
            destructiveButtonBackground: color(0xFCD5D2, 0x5A2424),
            destructiveButtonText: color(0xA8272B, 0xFFB3AE),
            progressTrack: track,
            activeIconBackground: subtle,
            selectedRowBackground: subtle,
            menuButtonBackground: color(0xDFE4F2, 0x3E3F44),
            diffActiveRow: subtle,
            diffContextBackground: field,
            diffRemovedBackground: removed,
            diffAddedBackground: added,
            previewKeptBackground: field,
            previewChosenBackground: added,
            fieldBackground: field,
            fieldBorder: strong ? secondary : color(0xD7DBE6, 0x33353C),
            checkBoxBorder: secondary,
            tipBackground: raised,
            tipText: text,
            cursorOutline: white,
            cursorLines: ColorValue(0x14161D),
            cursorMiddle: ColorValue(0x2261F0),
            emptyAreaBorder: track,
            mapSurface: field,
            mapTerminal: secondary,
            mapInactiveTerminal: trackLine,
            dialogOverlay: AlphaColor(color: color(0xCDD4E4, 0x050508), alpha: opaque ? 0.92 : theme == .light ? 0.66 : 0.62),
            closeHighlight: AlphaColor(color: color(0x19285A, 0xFFFFFF), alpha: theme == .light ? 0.05 : 0.07),
            previewFill: AlphaColor(0x3781FC, 0.10),
            emptyAreaFill: AlphaColor(color: color(0x2346A0, 0xFFFFFF), alpha: theme == .light ? 0.02 : 0.06),
            mapActiveFill: AlphaColor(0x3781FC, 0.10),
            shadow: AlphaColor(color: color(0x283C78, 0x000000), alpha: theme == .light ? 0.17 : 0.5),
            previousPlace: AlphaColor(color: accent, alpha: 0.45),
            previousPlaceFill: AlphaColor(0x3781FC, 0.02),
            groupFill: AlphaColor(0x3781FC, 0.10),
            lassoFill: AlphaColor(0x3781FC, 0.10),
            wireTargetFill: AlphaColor(0x3781FC, 0.08),
            wireSignBorder: color(0xFFFFFF, 0x101013),
            wireSignIdle: ColorValue(0x616573),
            wire: color(0x2F7BEE, 0x5AA6FF),
            wirePaused: color(0x7A8090, 0x7D818C),
            wireTyping: color(0xB05600, 0xFFC56B),
            wireText: ColorValue(0x101116),
            wireTypingText: color(0xFFFFFF, 0x101116),
            trackBorder: strong ? secondary : trackLine,
            listEndFade: color(0xF9FAFD, 0x24252B),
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
