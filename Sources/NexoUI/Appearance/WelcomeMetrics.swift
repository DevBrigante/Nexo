import AppKit
import NexoCanvas

extension Metrics {
    /// The card over the desk while the person has not chosen where to begin. A low or narrow window has the smaller one.
    struct WelcomeCard: Equatable, Sendable {
        let width, radius: CGFloat
        /// From the edges of the card to what is in it.
        let margin: CGSize
        /// The one that says what the app does, and the one with the recent projects.
        let firstBrand, recentBrand, brandGap: CGFloat
        let firstTitle, recentTitle, text: CGFloat
        /// From the text to the tips, and of each of them.
        let tipsTop, tipsRadius, tip, tipPadding, tipGap, tipDisc, tipIcon: CGFloat
        /// Above, below and before the title of the list.
        let headerTop, headerBottom, headerLeading, header: CGFloat
        let list: ListRow
        let buttonHeight, buttonPadding, firstButtonTop, recentButtonTop: CGFloat
        /// How much higher than the middle.
        let firstRise: CGFloat

        static let regular = WelcomeCard(
            width: 532, radius: 32, margin: CGSize(width: 28, height: 26), firstBrand: 48, recentBrand: 44, brandGap: 14,
            firstTitle: 22, recentTitle: 21, text: 14.5, tipsTop: 18, tipsRadius: 24, tip: 56, tipPadding: 14, tipGap: 13,
            tipDisc: 34, tipIcon: 17, headerTop: 16, headerBottom: 6, headerLeading: 14, header: 17, list: .recent,
            buttonHeight: Button.height, buttonPadding: Button.padding, firstButtonTop: 20, recentButtonTop: 18, firstRise: 0
        )
        static let compact = WelcomeCard(
            width: 464, radius: 26, margin: CGSize(width: 20, height: 18), firstBrand: 40, recentBrand: 36, brandGap: 12,
            firstTitle: 19, recentTitle: 18.5, text: 13.5, tipsTop: 14, tipsRadius: 22, tip: 48, tipPadding: 12, tipGap: 11,
            tipDisc: 30, tipIcon: 16, headerTop: 12, headerBottom: 6, headerLeading: 12, header: 17, list: .compactRecent,
            buttonHeight: Button.smallHeight, buttonPadding: 17, firstButtonTop: 14, recentButtonTop: 14, firstRise: 1
        )

        static func isCompact(in window: CGSize) -> Bool {
            window.height < Modal.lowWindow || CanvasMetrics.isNarrow(window.width)
        }
        static func of(_ window: CGSize) -> WelcomeCard { isCompact(in: window) ? compact : regular }

        static let shownRows = 3
        static let listPadding: CGFloat = 6
        static let titleLine: CGFloat = 1.2
        static let textLine: CGFloat = 1.4
        static let textTop: CGFloat = 3
        static let buttonGap: CGFloat = 10
        /// The X goes a little out of the margins, up and to the right.
        static let close: CGFloat = 28
        static let closeIcon: CGFloat = 18
        static let closeRise: CGFloat = 2
        static let closeOut: CGFloat = 4

        /// Of the title and `lines` of text below it, or of the icon beside them.
        func top(title: CGFloat, brand: CGFloat, lines: CGFloat) -> CGFloat {
            max(brand, title * Self.titleLine + Self.textTop + text * Self.textLine * lines).rounded(.up)
        }

        /// The tips, with a line between them and the edge around them.
        static let tipCount = 3
        var tips: CGFloat { tip * CGFloat(Self.tipCount) + border * CGFloat(Self.tipCount + 1) }

        var firstHeight: CGFloat {
            margin.height * 2 + top(title: firstTitle, brand: firstBrand, lines: 1) + tipsTop + tips + firstButtonTop + buttonHeight
        }

        func listHeight(rows: Int) -> CGFloat { Self.listPadding * 2 + list.height * CGFloat(min(max(rows, 1), Self.shownRows)) }

        func recentHeight(rows: Int) -> CGFloat {
            margin.height * 2 + top(title: recentTitle, brand: recentBrand, lines: 2) + headerTop + header + headerBottom
                + listHeight(rows: rows) + recentButtonTop + buttonHeight
        }
    }

    /// The desk of the canvas without a project, while there is nothing on it.
    struct EmptyWithoutProject: Equatable, Sendable {
        let icon, titleTop, hintTop, footnoteTop, buttonTop, buttonHeight, buttonPadding: CGFloat
        /// From the top of the icon to the middle of the desk.
        let aboveMiddle: CGFloat
        let title, hint: CGFloat
        /// Without room for it, the smaller one says less.
        let hasFootnote: Bool

        static let regular = EmptyWithoutProject(
            icon: 56, titleTop: 16, hintTop: 14, footnoteTop: 5, buttonTop: 22, buttonHeight: Button.height,
            buttonPadding: Button.padding, aboveMiddle: 144, title: 30, hint: 16, hasFootnote: true
        )
        static let compact = EmptyWithoutProject(
            icon: 44, titleTop: 12, hintTop: 6, footnoteTop: 0, buttonTop: 18, buttonHeight: Button.smallHeight,
            buttonPadding: 17, aboveMiddle: 108, title: 24, hint: 14, hasFootnote: false
        )
    }
}

extension Metrics.ListRow {
    static let recent = Metrics.ListRow(height: 54, radius: 22, padding: 16, icon: 21, iconGap: 14, title: 15, detail: 13)
    static let compactRecent = Metrics.ListRow(height: 48, radius: 18, padding: 12, icon: 20, iconGap: 11, title: 14.5, detail: 12.5)
}
