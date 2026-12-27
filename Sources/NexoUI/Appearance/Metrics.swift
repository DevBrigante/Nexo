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
        /// What the name has in the smallest frame. With less than this beside it, the icon that enlarges does not show.
        static let minName: CGFloat = 47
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
        /// Preferred distance from the right edge to the start of the branch, as in the design.
        static let branchInset: CGFloat = 138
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
        static let size = CGSize(width: 460, height: 222)
        static let alertSize = CGSize(width: 490, height: 258)
        static let radius: CGFloat = 17
        static let header: CGFloat = 56
        static let margin: CGFloat = 23
        static let titleY: CGFloat = 18
        static let close: CGFloat = 18
        /// From the left edge of the X to the right edge of the dialog.
        static let closeInset: CGFloat = 38
        static let closeY: CGFloat = 20
        static let textY: CGFloat = 78
        static let alertTextY: CGFloat = 86
        static let textLines = 3
        /// For a list of programs, all with long names.
        static let listLines = 12
        static let secondaryY: CGFloat = 109
        static let alertSecondaryY: CGFloat = 116
        static let textSpacing: CGFloat = 8
        /// At the least.
        static let textToButtons: CGFloat = 24
        /// From the end of a title that takes the whole line to the right edge.
        static let titleToEdge: CGFloat = 54
        static let buttonSpacing: CGFloat = 12
        static let shadow: CGFloat = 30
        static let buttonHeight: CGFloat = 32
        static let buttonRadius: CGFloat = 8
        static let cancelWidth: CGFloat = 111
        static let closeWidth: CGFloat = 157
        static let alertBackWidth: CGFloat = 110
        static let alertPrimaryWidth: CGFloat = 204
        static let quitCancelWidth: CGFloat = 100
        static let quitLeaveWidth: CGFloat = 140
        static let quitEndWidth: CGFloat = 130
        static let saveWithoutWidth: CGFloat = 140
        static let saveRetryWidth: CGFloat = 140
        static let minButtonWidth: CGFloat = 100
        static let buttonPadding: CGFloat = 18
        static let buttonsBottom: CGFloat = 23
        static let alertButtonsRight: CGFloat = 25
        static let alertButtonsBottom: CGFloat = 33
    }

    enum Loading {
        static let textWidth: CGFloat = 540
        static let margin: CGFloat = 24
        static let titleOffsetY: CGFloat = -69
        static let barWidth: CGFloat = 322
        static let barHeight: CGFloat = 4
        static let barRadius: CGFloat = 2
        static let barOffsetY: CGFloat = 1
        static let subtitleOffsetY: CGFloat = 34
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
        /// At the least, between the text and the action.
        static let actionGap: CGFloat = 12
        static let shadow: CGFloat = 14
    }

    /// Moving and resizing. All of it is in points of the screen, at any scale.
    enum Arrange {
        /// How far the edge of a frame takes a press to resize, to each side of it.
        static let edgeOutside: CGFloat = 5
        static let edgeInside: CGFloat = 4
        /// Of the header, at most. Far away, the rest of it still has to move the frame.
        static let edgeShareOfHeader: CGFloat = 1 / 3
        /// Of a corner, along each of its sides.
        static let corner: CGFloat = 12
        static let handle: CGFloat = 10
        static let handleRadius: CGFloat = 2
        static let handleThickness: CGFloat = 2
        static let guideThickness: CGFloat = 1
        /// Past the frames it aligns.
        static let guideOverhang: CGFloat = 24
        static let previousPlaceDash: [CGFloat] = [5, 4]
        static let previousPlaceThickness: CGFloat = 1
    }

    /// A label right under what it is about.
    struct Tag {
        let height, radius, sideMargin: CGFloat
        /// Below the area.
        let distance: CGFloat
        /// What stays free up to the edge of the window.
        static let windowMargin: CGFloat = 8

        /// Of what is being resized.
        static let size = Tag(height: 25, radius: 6, sideMargin: 20, distance: 14)
        /// Of what the lasso takes.
        static let count = Tag(height: 28, radius: 7, sideMargin: 30, distance: 9)
    }

    /// The box around the group, and the lasso. All of it is in points of the screen, at any scale.
    enum Selection {
        /// From the frames to the box.
        static let boxDistance: CGFloat = 9
        static let boxRadius: CGFloat = 7
        static let boxDash: [CGFloat] = [6, 4]
        static let handle: CGFloat = 9
        /// The side of the square that takes a press, around the middle of the point.
        static let handleTarget: CGFloat = 16
        static let lassoRadius: CGFloat = 3
    }

    /// What can be done to the selected terminals.
    enum SelectionBar {
        static let y: CGFloat = 59
        static let height: CGFloat = 41
        static let radius: CGFloat = 11
        static let margin: CGFloat = 14
        static let shadow: CGFloat = 12
        /// From the count to the first button.
        static let countSpacing: CGFloat = 8
        /// To each side of the text of a button.
        static let buttonMargin: CGFloat = 14
    }

    enum TerminalPreview {
        static let radius: CGFloat = 10
        static let dash: [CGFloat] = [6, 4]
        static let thickness: CGFloat = 1.5
        static let icon: CGFloat = 15
        static let iconX: CGFloat = 15
        static let textX: CGFloat = 37
        static let rightMargin: CGFloat = 15
        /// Preferred distance from the right edge to the start of the branch, as in the design.
        static let branchInset: CGFloat = 113
        /// From the top of the text to the bottom edge.
        static let textBase: CGFloat = 29
        /// Below this height, no folder or branch fits without clipping.
        static let minHeightForText: CGFloat = 36
    }
}
