import AppKit
import NexoProtocol

extension Metrics {
    /// Of the questions and of the cards with a title, an X and buttons. A low window has the compact ones.
    struct Modal: Equatable, Sendable {
        /// Of the corners of the card.
        let radius: CGFloat
        /// From the edges of the card to what is in it.
        let margin: CGFloat
        /// From the card to the edges of the window, at the least.
        let windowMargin: CGFloat
        /// Of the letters.
        let titleSize, textSize, commandSize, buttonSize: CGFloat
        /// From one line to the next, of a text and of a command.
        let textLine, commandLine: CGFloat
        /// Between a text and the next one, and after a command or before the first one, where a subject ends.
        let textGap, subjectGap: CGFloat
        /// A row of a list of programs, and what comes after the last one.
        let row, rowsGap: CGFloat
        /// Between two paragraphs of the news of a version, and from the end of a list like that to the text below.
        let noteGap, listGap: CGFloat
        /// Above the buttons.
        let bodyGap: CGFloat
        let buttonHeight, buttonPadding: CGFloat
        /// The widths of the cards and of the buttons are written for the compact ones.
        let scale: CGFloat

        static let regular = Modal(
            radius: Radius.dialog, margin: 28, windowMargin: 24, titleSize: 23, textSize: 15, commandSize: 13.5, buttonSize: 15,
            textLine: 20, commandLine: 21.5, textGap: 9, subjectGap: 13, row: 28, rowsGap: 12, noteGap: 7, listGap: 17,
            bodyGap: 20, buttonHeight: Button.height, buttonPadding: Button.padding, scale: 1.1
        )
        static let compact = Modal(
            radius: 26, margin: 24, windowMargin: 12, titleSize: 19, textSize: 14.5, commandSize: 13, buttonSize: 14,
            textLine: 18, commandLine: 19, textGap: 7, subjectGap: 11, row: 25, rowsGap: 8, noteGap: 6, listGap: 13, bodyGap: 20,
            buttonHeight: Button.smallHeight, buttonPadding: Button.smallPadding, scale: 1
        )

        /// A window with less than this is low.
        static let lowWindow: CGFloat = 600
        static func of(windowHeight: CGFloat) -> Modal { windowHeight < lowWindow ? compact : regular }

        static let titleGap: CGFloat = 7
        static let buttonGap: CGFloat = 10
        static let close: CGFloat = 19
        /// From the X to the edge of the card.
        static let closeInset: CGFloat = 24
        /// Of what takes the click around the X.
        static let closeHit: CGFloat = Button.frame
        /// From the end of the longest title to the X.
        static let titleToClose: CGFloat = 12
        /// Of the card as it comes.
        static let startScale: CGFloat = 0.98
        /// Where the buttons of the window end, with room beside them.
        static let windowButtons = CGSize(width: 88, height: 50)
        /// The buttons of the window show over whatever covers it. A card that would start before the first of these, from the
        /// left of the window, stays the second one from its top.
        static let besideWindowButtons: CGFloat = 78
        static let belowWindowButtons: CGFloat = 48

        /// How far from the top of a window this wide a card of this width has to stay. It is in the middle, from side to side.
        static func cardTop(width: CGFloat, inWindow window: CGFloat) -> CGFloat {
            (window - width) / 2 < besideWindowButtons ? belowWindowButtons : 0
        }

        /// Of the cards of the questions, and of the lines that end sooner than the card does, for letters of 14.
        static let closingWidth: CGFloat = 460
        static let questionWidth: CGFloat = 490
        static let locateWidth: CGFloat = 438
        static let discardWidth: CGFloat = 436.5
        static let leaveLine: CGFloat = 362
        static let endLine: CGFloat = 404
        static let occupiedLine: CGFloat = 321
        private static let lineLetters: CGFloat = 14
        /// Where the folders start in a list of programs.
        static let folderX: CGFloat = 150
        /// In rows. With more programs than this the list scrolls, and shows part of the next one.
        static let shownRows: CGFloat = 6.8

        var titleHeight: CGFloat { (titleSize * Text.lineHeight).rounded(.up) }
        /// Where what is below the title starts.
        var header: CGFloat { margin + titleHeight + Self.titleGap }

        /// For the title of a card of this width, up to the X.
        func titleRoom(inCard width: CGFloat) -> CGFloat {
            scaled(width) - margin - Self.titleToClose - Self.close - Self.closeInset
        }

        func scaled(_ width: CGFloat) -> CGFloat { (width * scale).rounded() }
        func line(_ width: CGFloat) -> CGFloat { width / Self.lineLetters * textSize }
    }
}

@MainActor
extension Metrics.Modal {
    var titleFont: NSFont { Fonts.inter(titleSize, weight: 600) }
    /// Of what stands out in a text, too.
    var strongFont: NSFont { textFont(weight: 600) }
    var textFont: NSFont { textFont(weight: 400) }
    var commandFont: NSFont { Fonts.mono(commandSize) }

    func textFont(weight: CGFloat) -> NSFont { Fonts.inter(textSize, weight: weight) }

    /// The ones with a color of their own are stronger.
    func buttonFont(_ style: ActionButton.Style) -> NSFont { Fonts.inter(buttonSize, weight: style == .normal ? 500 : 600) }
}

extension Tokens {
    /// Where a list goes on past its end, over the gradient of a card.
    var listEnd: ColorValue {
        DisplayOptions.reducesTransparency ? dialogBackground : listEndFade
    }
}
