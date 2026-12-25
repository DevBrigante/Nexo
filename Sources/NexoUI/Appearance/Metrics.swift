import CoreGraphics

enum Metrics {
    static let window = CGSize(width: 1120, height: 780)
    static let minWindow = CGSize(width: 640, height: 480)
    /// In document points. It doubles while it would show smaller than `minGridStep` on the screen.
    static let gridStep: CGFloat = 20
    static let minGridStep: CGFloat = 14
    static let gridThickness: CGFloat = 0.8
    /// Outlines and separators.
    static let border: CGFloat = 1
    /// The ring around whoever has the keyboard.
    static let focus: CGFloat = 2
    /// How far inside the window macOS still takes a press to resize it.
    static let resizeEdge: CGFloat = 4
    /// Seconds without a step of a common wheel after which the next one is another gesture.
    static let wheelPause = 0.3

    /// How much of a shadow size in the design is blur, and how much is drop.
    enum Shadow {
        static let blur: CGFloat = 1 / 2
        static let drop: CGFloat = 1 / 3
    }

    /// Close, minimize and zoom, in line with the middle of the toolbar.
    enum MacButtons {
        static let firstCenterX: CGFloat = 26
        static let spacing: CGFloat = 19
        static let centerY: CGFloat = 31
    }

    enum Toolbar {
        static let size = CGSize(width: 48, height: 38)
        static let radius: CGFloat = 13
        static let y: CGFloat = 12
        static let icon: CGFloat = 20
        static let shadow: CGFloat = 13
        static let highlight = CGSize(width: 35, height: 30)
        static let highlightRadius: CGFloat = 8
    }

    enum ZoomControls {
        static let size = CGSize(width: 162, height: 38)
        /// To the right and to the bottom of the canvas.
        static let margin: CGFloat = 16
        static let icon: CGFloat = 18
        /// The columns of the bar that take each click.
        static let zoomOut: ClosedRange<CGFloat> = 6...40
        static let percentage: ClosedRange<CGFloat> = 40...84
        static let zoomIn: ClosedRange<CGFloat> = 84...122
        static let fitAll: ClosedRange<CGFloat> = 122...156
        static let step: CGFloat = 1.25
    }

    /// The button that brings the terminals back into view.
    enum ShowItems {
        static let height: CGFloat = 32
        static let sideMargin: CGFloat = 34
        /// From its middle to the middle of the canvas.
        static let aboveMiddle: CGFloat = 13
    }

    enum TerminalFrame {
        static let radius: CGFloat = 10
        static let header: CGFloat = 34
        static let footer: CGFloat = 26
        static let icon: CGFloat = 18
        static let iconX: CGFloat = 13
        static let nameX: CGFloat = 40
        static let close: CGFloat = 14
        /// From the left edge of the X to the right edge of the frame.
        static let closeInset: CGFloat = 28
        /// The same, for the icon that enlarges.
        static let enlargeInset: CGFloat = 54
        static let highlight = CGSize(width: 24, height: 24)
        static let highlightRadius: CGFloat = 6
        static let tip = CGSize(width: 128, height: 29)
        static let tipRadius: CGFloat = 6
        /// From the middle of the X to the bottom of the tip.
        static let tipAboveClose: CGFloat = 20
        static let shadow: CGFloat = 19
    }

    enum Footer {
        static let icon: CGFloat = 14
        static let iconX: CGFloat = 12
        static let textX: CGFloat = 34
        static let rightMargin: CGFloat = 12
    }

    enum Terminal {
        static let margin: CGFloat = 15
        static let lineHeight: CGFloat = 19
        /// Of a line. A scroll this close to a whole one is only off by rounding.
        static let lineSlack: CGFloat = 0.001
    }

    enum HistoryBar {
        static let width: CGFloat = 4
        /// To the right edge of the frame.
        static let inset: CGFloat = 6
        static let minHeight: CGFloat = 24
    }

    /// A terminal that takes the whole canvas, and the button that leaves it.
    enum Enlarged {
        static let side: CGFloat = 42
        static let top: CGFloat = 76
        static let bottom: CGFloat = 46
        static let exit = CGRect(x: 114, y: 16, width: 150, height: 32)
    }

    enum Dialog {
        /// What changes from one question to another.
        struct Shape {
            let size: CGSize
            /// The first line, and the ones below it.
            let textY, secondaryY: CGFloat
            let cancelWidth, confirmWidth, buttonSpacing, buttonsBottom: CGFloat
            let titleX, buttonsRight: CGFloat
            /// Between the lines below the first one.
            let lineSpacing: CGFloat
            /// From its middle to the middle of the canvas.
            var aboveMiddle: CGFloat = 0

            static let closeTerminal = Shape(
                size: CGSize(width: 460, height: 222), textY: 78, secondaryY: 109, cancelWidth: 111, confirmWidth: 157,
                buttonSpacing: 12, buttonsBottom: 23, titleX: 23, buttonsRight: 23, lineSpacing: 6
            )
            static let folder = Shape(
                size: CGSize(width: 490, height: 258), textY: 86, secondaryY: 116, cancelWidth: 110, confirmWidth: 204,
                buttonSpacing: 12, buttonsBottom: 33, titleX: 22, buttonsRight: 25, lineSpacing: 7, aboveMiddle: 10
            )
            static let locate = Shape(
                size: CGSize(width: 438, height: 260), textY: 77, secondaryY: 101, cancelWidth: 94, confirmWidth: 171,
                buttonSpacing: 8, buttonsBottom: 26, titleX: 22, buttonsRight: 23, lineSpacing: 7, aboveMiddle: 7
            )
        }

        static let radius: CGFloat = 17
        static let header: CGFloat = 56
        static let margin: CGFloat = 23
        static let titleY: CGFloat = 18
        static let close: CGFloat = 18
        /// From the left edge of the X to the right edge of the dialog.
        static let closeInset: CGFloat = 38
        static let closeY: CGFloat = 20
        static let textLines = 3
        static let secondaryLines = 2
        /// Of a path, so that it fits in the lines above.
        static let pathLetters = 90
        /// Of the name of a project with words after it, for the same reason.
        static let nameLetters = 40
        static let shadow: CGFloat = 30
        static let buttonHeight: CGFloat = 32
        static let buttonRadius: CGFloat = 8
    }

    enum Notice {
        static let height: CGFloat = 46
        static let radius: CGFloat = 12
        static let bottomInset: CGFloat = 80
        static let minWidth: CGFloat = 310
        static let maxWidth: CGFloat = 800
        static let margin: CGFloat = 17
        /// The design sizes the notice by the number of letters, not by the drawn text.
        static let textLetter: CGFloat = 7.6
        static let actionLetter: CGFloat = 8
        static let slack: CGFloat = 90
        /// From the estimated end of the action to the right edge.
        static let actionInset: CGFloat = 22
        static let shadow: CGFloat = 14
    }

    enum TerminalPreview {
        static let radius: CGFloat = 10
        static let dash: [CGFloat] = [6, 4]
        static let thickness: CGFloat = 1.5
        static let icon: CGFloat = 15
        static let iconX: CGFloat = 15
        static let textX: CGFloat = 37
        /// From the top of the text to the bottom edge.
        static let textBase: CGFloat = 29
        static let rightMargin: CGFloat = 15
        static let branchGap: CGFloat = 16
        static let minFolderWidth: CGFloat = 80
    }

    enum WorkspaceBar {
        static let x: CGFloat = 88
        static let y: CGFloat = 12
        static let size = CGSize(width: 172, height: 38)
        /// Gap to keep before the centered toolbar in narrow windows.
        static let gapBeforeToolbar: CGFloat = 12
        static let icon: CGFloat = 18
        static let iconX: CGFloat = 13
        static let nameX: CGFloat = 41
        static let arrow: CGFloat = 15
        /// From the left edge of the arrow to the right edge of the bar.
        static let arrowInset: CGFloat = 30
        static let dot: CGFloat = 6
        static let dotGap: CGFloat = 8
        static let nameTrailingGap: CGFloat = 8
    }

    enum WorkspacePanel {
        /// What changes when two projects have the same name, and the panel is wider to show their paths.
        struct Shape {
            let frame: CGRect
            let fieldTop, fieldBottom, fieldLeading, fieldTrailing: CGFloat
            let listLeading, listTrailing: CGFloat
            /// Of the projects in the background, inside the list: their title and divider, and their rows.
            let sectionLeading, sectionTrailing, sectionRowTrailing: CGFloat
            let footerPadding, footerBottom: CGFloat
            /// Without one the button goes from side to side.
            let buttonWidth: CGFloat?

            static let regular = Shape(
                frame: CGRect(x: 15, y: 62, width: 310, height: 652),
                fieldTop: 18, fieldBottom: 11, fieldLeading: 19, fieldTrailing: 20, listLeading: 11, listTrailing: 11,
                sectionLeading: 11, sectionTrailing: 11, sectionRowTrailing: 0,
                footerPadding: 19, footerBottom: 26, buttonWidth: nil
            )
            static let wide = Shape(
                frame: CGRect(x: 16, y: 61, width: 429, height: 626),
                fieldTop: 22, fieldBottom: 18, fieldLeading: 22, fieldTrailing: 26, listLeading: 13, listTrailing: 15,
                sectionLeading: 9, sectionTrailing: 12, sectionRowTrailing: 7,
                footerPadding: 23, footerBottom: 35, buttonWidth: 196
            )
        }

        static let margin: CGFloat = 16
        static let radius: CGFloat = 17
        static let header: CGFloat = 56
        static let headerLeading: CGFloat = 22
        /// The title and the X are this much below the middle of the header.
        static let headerDrop: CGFloat = 1
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let closeTrailing: CGFloat = 13
        static let fieldSpacing: CGFloat = 7
        static let fieldHeight: CGFloat = 34
        static let fieldRadius: CGFloat = 7
        static let fieldHorizontalPadding: CGFloat = 11
        static let rowHeight: CGFloat = 57
        static let rowRadius: CGFloat = 8
        static let rowLeading: CGFloat = 12
        static let rowTrailing: CGFloat = 15
        static let rowIcon: CGFloat = 21
        static let rowIconGap: CGFloat = 13
        static let rowTextGap: CGFloat = 5
        /// The folder and the two lines are this much above the middle of the row.
        static let rowLift: CGFloat = 1
        static let rowArrow: CGFloat = 16
        static let rowSpacing: CGFloat = 6
        static let dot: CGFloat = 6
        static let dotGap: CGFloat = 7
        /// Around the title of the projects in the background, besides the space between rows.
        static let sectionTop: CGFloat = 15
        static let sectionTitleTop: CGFloat = 20
        static let sectionTitleBottom: CGFloat = 9
        static let emptyLeading: CGFloat = 13
        static let emptyTop: CGFloat = 40
        static let emptyButtonGap: CGFloat = 30
        static let clearButtonWidth: CGFloat = 140
        static let footerTop: CGFloat = 12
        static let shadow: CGFloat = 30
    }

    enum Welcome {
        static let margin: CGFloat = 16
        static let firstLaunchSize = CGSize(width: 390, height: 376)
        static let recentSize = CGSize(width: 626, height: 401)
        static let firstLaunchRadius: CGFloat = 21
        static let firstLaunchShadow: CGFloat = 26
        static let recentRadius: CGFloat = 22
        static let recentShadow: CGFloat = 28
        static let brandSize: CGFloat = 65
        static let brandRadius: CGFloat = 16
        static let brandStroke: CGFloat = 4
        static let brandDot: CGFloat = 9
        /// From the middle of each card to the middle of the canvas.
        static let firstLaunchAboveMiddle: CGFloat = 9
        static let recentAboveMiddle: CGFloat = 4
        static let firstLaunchTop: CGFloat = 51
        static let firstLaunchTitleTop: CGFloat = 17
        static let firstLaunchTitleHeight: CGFloat = 47
        static let firstLaunchSubtitleTop: CGFloat = 20
        static let firstLaunchSubtitleHeight: CGFloat = 23
        static let firstLaunchButtonTop: CGFloat = 53
        static let firstLaunchButtonWidth: CGFloat = 218
        static let recentPadding: CGFloat = 38
        static let recentTop: CGFloat = 39
        static let recentTitleTop: CGFloat = 17
        static let recentTitleHeight: CGFloat = 40
        static let recentSubtitleTop: CGFloat = 14
        static let recentSubtitleLineSpacing: CGFloat = 3
        static let recentButtonWidth: CGFloat = 206
        static let recentButtonBottom: CGFloat = 53
        /// From the button to the divider.
        static let recentLeftTrailing: CGFloat = 44
        static let recentDividerBottom: CGFloat = 43
        static let recentRightLeading: CGFloat = 19
        static let recentRightTrailing: CGFloat = 24
        static let recentHeaderTop: CGFloat = 48
        static let recentListTop: CGFloat = 25
        static let recentRowSpacing: CGFloat = 6
        static let pathLetters = 38
    }

    enum Opening {
        static let size = CGSize(width: 484, height: 240)
        static let margin: CGFloat = 16
        static let radius: CGFloat = 16
        static let shadow: CGFloat = 20
        /// From its middle to the middle of the canvas.
        static let aboveMiddle: CGFloat = 4
        static let padding: CGFloat = 27
        static let trailing: CGFloat = 28
        static let verticalPadding: CGFloat = 33
        static let icon: CGFloat = 25
        static let titleGap: CGFloat = 13
        static let statusTop: CGFloat = 33
        static let barTop: CGFloat = 19
        static let barWidth: CGFloat = 428
        static let barHeight: CGFloat = 4
        static let barSegmentRatio: CGFloat = 0.35
        static let cancelWidth: CGFloat = 118
    }

    enum EmptyCanvas {
        static let margin: CGFloat = 20
        static let maxWidth: CGFloat = 580
        static let icon: CGFloat = 46
        /// From its top to the middle of the canvas.
        static let aboveMiddle: CGFloat = 118
        static let titleGap: CGFloat = 28
        static let pathGap: CGFloat = 15
        static let hintGap: CGFloat = 47
        static let hintIcon: CGFloat = 19
        static let hintIconGap: CGFloat = 10
        /// From the middle of the hint to the middle of what the canvas says about Git.
        static let noGitGap: CGFloat = 106
        static let noCommitsGap: CGFloat = 90
        static let pathLetters = 68
    }
}
