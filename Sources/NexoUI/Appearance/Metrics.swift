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

    enum Text {
        /// Of the box of a line in the design, for each point of the letter.
        static let lineHeight: CGFloat = 1.25
        /// How much wider than its place a text may be without being cut. AppKit and Core Text may measure the same text with
        /// a rounding error between them.
        static let slack: CGFloat = 0.01
    }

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
        /// From the middle of one tool to the middle of the next.
        static let step: CGFloat = 43
    }

    enum SearchButton {
        static let size = CGSize(width: 42, height: 38)
        static let y: CGFloat = 12
        static let margin: CGFloat = 17
        static let icon: CGFloat = 18
    }

    enum ZoomControls {
        static let size = CGSize(width: 200, height: 38)
        /// To the right and to the bottom of the canvas.
        static let margin: CGFloat = 16
        static let icon: CGFloat = 18
        /// Where the percentage starts, whatever it is.
        static let textX: CGFloat = 80
        /// The columns of the bar that take each click.
        static let map: ClosedRange<CGFloat> = 6...40
        static let zoomOut: ClosedRange<CGFloat> = 44...78
        static let percentage: ClosedRange<CGFloat> = 78...122
        static let zoomIn: ClosedRange<CGFloat> = 122...160
        static let fitAll: ClosedRange<CGFloat> = 160...194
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
        static let tipShadow: CGFloat = 8
        /// From the middle of the X to the bottom of the tip.
        static let tipAboveClose: CGFloat = 20
        static let shadow: CGFloat = 19
    }

    enum Footer {
        static let icon: CGFloat = 14
        static let iconX: CGFloat = 12
        /// Of the icon and of the texts. The outline of the frame takes the last point of the footer.
        static let midY: CGFloat = (TerminalFrame.footer - border) / 2
        static let textX: CGFloat = 34
        static let rightMargin: CGFloat = 12
        /// Preferred distance from the right edge to the start of the branch, as in the design.
        static let branchInset: CGFloat = 138
    }

    enum Terminal {
        static let margin: CGFloat = 15
        /// Above the first line. What it has less than `margin` stays below the last one.
        static let topMargin: CGFloat = 13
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
        /// Of the name of its area, which starts this much before the middle of the canvas.
        static let labelY: CGFloat = 24
        static let labelBeforeMiddle: CGFloat = 67
        /// At the least, after the button.
        static let labelGap: CGFloat = 12
    }

    enum Dialog {
        /// What changes from one question to another.
        struct Shape {
            /// At the least.
            let size: CGSize
            /// The first line, and the ones below it. Unused when a program list sits between them.
            var textY: CGFloat = Dialog.programHeadingY
            var secondaryY: CGFloat = 0
            let titleX, buttonsRight, buttonsBottom: CGFloat
            var buttonSpacing: CGFloat = 12
            /// Before the last button, when it is another one.
            var lastButtonSpacing: CGFloat?
            /// Between one line and the next.
            var lineSpacing: CGFloat = 8
            /// At the least, between the last text and the buttons.
            var textToButtons: CGFloat = Dialog.textToButtons
            /// From its middle to the middle of the canvas.
            var aboveMiddle: CGFloat = 0
            /// From one line of the secondary text to the next. `nil` as the font has it.
            var secondaryPitch: CGFloat?
            /// `nil` for all the room there is.
            var secondaryWidth: CGFloat?
            /// `nil` for all the room there is.
            var noteWidth: CGFloat?

            static let closing = Shape(
                size: CGSize(width: 460, height: 222), textY: 78, secondaryY: 109, titleX: 22, buttonsRight: 24, buttonsBottom: 23
            )
            static let alert = Shape(
                size: CGSize(width: 490, height: 258), textY: 86, secondaryY: 116, titleX: 22, buttonsRight: 25, buttonsBottom: 33
            )
            /// With three buttons and a program list.
            /// Secondary: line 1 takes 351, with "30" 373 (midpoint 362).
            /// Note: line 1 takes 361, line 2 takes 383, line 1 with "terminais" 426 (midpoint 404).
            static let quit = Shape(
                size: CGSize(width: 490, height: 258), titleX: 22, buttonsRight: 26, buttonsBottom: 25,
                lastButtonSpacing: 13, lineSpacing: 12, textToButtons: 32.5, secondaryPitch: 17.5,
                secondaryWidth: 362, noteWidth: 404
            )
            static let save = Shape(
                size: CGSize(width: 490, height: 258), textY: 86, secondaryY: 116, titleX: 22, buttonsRight: 25,
                buttonsBottom: 33, lastButtonSpacing: 13
            )
            static let folder = Shape(
                size: CGSize(width: 490, height: 258), textY: 86, secondaryY: 116, titleX: 22, buttonsRight: 25,
                buttonsBottom: 33, lineSpacing: 7, aboveMiddle: 10
            )
            static let locate = Shape(
                size: CGSize(width: 438, height: 260), textY: 77, secondaryY: 101, titleX: 22, buttonsRight: 23,
                buttonsBottom: 26, buttonSpacing: 8, lineSpacing: 7, aboveMiddle: 7
            )
            static let occupied = {
                var shape = locate
                shape.secondaryPitch = 24
                // The first line ends at "Escolha outro": it takes 278, the second one 304, and with one more word 339.
                shape.secondaryWidth = 321
                return shape
            }()
            /// The first line is the branch. See `Removal`.
            static let removal = Shape(
                size: CGSize(width: 490, height: 286), textY: 76, secondaryY: 135, titleX: 22, buttonsRight: 25,
                buttonsBottom: 24, buttonSpacing: 11, secondaryPitch: 24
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
        /// For multi-line explanations and long program or folder names.
        static let explanationLines = 5
        static let programHeadingY: CGFloat = 76
        static let programListY: CGFloat = 102
        static let programRowHeight: CGFloat = 25
        static let programMaxUnscrolledRows = 6
        static let programListHeight: CGFloat = 170
        static let programListFade: CGFloat = 30
        static let programFolderX: CGFloat = 150
        static let programColumnGap: CGFloat = 12
        static let programListToText: CGFloat = 18
        static let programScrollSlack: CGFloat = 0.5
        /// Clearance between a displaced close dialog and the terminal header or outline.
        static let targetGap: CGFloat = 8
        /// Of a path, so that it fits in the lines above.
        static let pathLetters = 90
        /// Of the name of a project with words after it, for the same reason.
        static let nameLetters = 40
        /// At the least.
        static let textToButtons: CGFloat = 24
        /// From the end of a title that takes the whole line to the right edge.
        static let titleToEdge: CGFloat = 54
        static let shadow: CGFloat = 30
        static let buttonHeight: CGFloat = 32
        static let buttonRadius: CGFloat = 8
        static let cancelWidth: CGFloat = 111
        static let closeWidth: CGFloat = 157
        static let recoveryLines = 2
        static let continueWithoutWidth: CGFloat = 208
        static let retryOpeningWidth: CGFloat = 139
        static let alertBackWidth: CGFloat = 110
        static let alertPrimaryWidth: CGFloat = 204
        static let quitCancelWidth: CGFloat = 100
        static let quitLeaveWidth: CGFloat = 140
        static let quitEndWidth: CGFloat = 128
        static let saveWithoutWidth: CGFloat = 140
        static let saveRetryWidth: CGFloat = 139
        static let minButtonWidth: CGFloat = 100
        static let buttonPadding: CGFloat = 18
        /// From one line to the next, in a question with several paragraphs.
        static let paragraphPitch: CGFloat = 17.5
        /// Of the line of a command among them.
        static let commandHeight: CGFloat = 22
        static let sendWidth: CGFloat = 150
        /// Of the name of a branch in the middle of a sentence.
        static let branchLetters = 36
        /// The same, in the question that has the most to say.
        static let shortBranchLetters = 24
        /// How far up the texts may go when the window is too short for all of them.
        static let crowdedLift: CGFloat = 16
        static let locateBackWidth: CGFloat = 94
        static let locateWidth: CGFloat = 171
    }

    enum Update {
        static let menuOnly: CGFloat = 122
        static let automatic: CGFloat = 193
        static let endAll: CGFloat = 218
        static let discard: CGFloat = 186
        static let line: CGFloat = 17.5
        static let paragraphGap: CGFloat = 6
        static let notesFade: CGFloat = 24
        static let visibleLines = 5
        static let notesGap: CGFloat = 15
        static let programGap: CGFloat = 14
        static let warningGap: CGFloat = 12.5
        static let supportGap: CGFloat = 12
        static let busyGap: CGFloat = 8
        static let notesToButtons: CGFloat = 23.5
        static let lossToButtons: CGFloat = 28
        static let plainHeight: CGFloat = 270
        static let unsavedHeight: CGFloat = 274
    }

    enum Loading {
        static let textWidth: CGFloat = 540
        static let margin: CGFloat = 24
        /// From the middle of the canvas to the middle of each text.
        static let titleOffsetY: CGFloat = -54.5
        static let barWidth: CGFloat = 322
        static let barHeight: CGFloat = 4
        static let barRadius: CGFloat = 2
        static let barOffsetY: CGFloat = 1
        static let subtitleOffsetY: CGFloat = 44.5
    }

    enum Notice {
        static let height: CGFloat = 46
        static let radius: CGFloat = 11
        /// See `CanvasNotice.isRounder`.
        static let largeRadius: CGFloat = 12
        static let bottomInset: CGFloat = 80
        /// Between the two, when the panel takes the usual place of the notice.
        static let aboveZoomControls: CGFloat = 8
        /// With an action. See `CanvasNotice.hasStrongOutline`.
        static let minWidth: CGFloat = 310
        static let maxWidth: CGFloat = 800
        /// Of the ones about the notes, and from the start of their action to the right edge.
        static let notesWidth: CGFloat = 465
        static let notesActionStart: CGFloat = 110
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
        static let handle: CGFloat = 9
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
        /// From the top to the middle of the text.
        let textY: CGFloat
        /// Past the right edge of the area.
        var overhang: CGFloat = 0
        /// What stays free up to the edge of the window.
        static let windowMargin: CGFloat = 8

        /// Of what is being resized.
        static let size = Tag(height: 25, radius: 6, sideMargin: 20, distance: 14, textY: 13, overhang: 4)
        /// The same, when it cannot be smaller.
        static let minimumSize = Tag(height: 26, radius: 5, sideMargin: 24, distance: 14, textY: 13, overhang: 4)
        /// Of what the lasso takes.
        static let count = Tag(height: 28, radius: 7, sideMargin: 30, distance: 9, textY: 15)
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

    /// What joins two terminals, and what pulling one shows.
    enum Wire {
        /// In the document, as the rest of the wire.
        static let thickness: CGFloat = 3
        static let inactiveDash: [CGFloat] = [6, 6]
        /// The circle with the direction, and the arrow in it.
        static let sign: CGFloat = 28
        static let arrow: CGFloat = 16
        /// To each side of the line, on the screen.
        static let clickDistance: CGFloat = 8

        static let port: CGFloat = 13
        /// How far from its middle it takes a press.
        static let portTarget: CGFloat = 10
        /// From the top of the frame, in the document. The same for where the preview touches the other terminal.
        static let portOffset: CGFloat = 142
        static let targetOffset: CGFloat = 116
        static let targetDot: CGFloat = 15
        /// From the other frame to its outline, and what the corners have more than the ones of the frame.
        static let targetDistance: CGFloat = 2
        static let targetRadius: CGFloat = 1
        static let previewThickness: CGFloat = 2
        static let previewDash: [CGFloat] = [5, 4]
        /// From each end to the point that pulls the curve there.
        static let previewStart = CGSize(width: 10, height: 64)
        static let previewEnd = CGSize(width: 16, height: 40)
        /// With less than this between the ends, it hangs less.
        static let previewReach: CGFloat = 105
    }

    /// What is about one wire. The card, its header and its sides are the ones of `AgentPanel`. An advance goes from the top of
    /// a line to the top of what comes next.
    enum WirePanel {
        static let routeTop: CGFloat = 21
        static let arrow: CGFloat = 18
        static let arrowGap: CGFloat = 16
        static let nameAdvance: CGFloat = 28
        static let placeAdvance: CGFloat = 34
        /// At most, for the name of the project beside two branches that do not fit.
        static let projectWidth: CGFloat = 126
        /// Below a divider.
        static let contentTop: CGFloat = 19

        /// Of the lines that stand out, up to what explains them.
        static let titleAdvance: CGFloat = 22
        static let emptyAdvance: CGFloat = 24
        static let reasonAdvance: CGFloat = 30
        static let introAdvance: CGFloat = 28
        static let companyPitch: CGFloat = 18
        static let companyAdvance: CGFloat = 36
        static let boxGap: CGFloat = 10
        static let optionAdvance: CGFloat = 22
        static let optionNoteAdvance: CGFloat = 32

        static let senderAdvance: CGFloat = 28
        static let textPitch: CGFloat = 20
        static let textToNote: CGFloat = 24
        static let textToDivider: CGFloat = 30
        static let noteToDivider: CGFloat = 28
        static let noteGap: CGFloat = 12

        static let footerTop: CGFloat = 10
        static let footerBottom: CGFloat = 32
        static let buttonGap: CGFloat = 12
        static let fade: CGFloat = 28
        static let cancelWidth: CGFloat = 108
        static let primaryWidth: CGFloat = 161
        /// Of the other one, and of the one that is alone.
        static let besideWidth: CGFloat = 120
        static let disconnectWidth: CGFloat = 148

        /// A panel with less than this is short: less above the names, less to each side of the divider below them, less below
        /// the buttons, and a shorter fade.
        static let shortHeight: CGFloat = 500
        static let shortTopCut: CGFloat = 8
        static let shortCut: CGFloat = 6
        static let shortFooterBottom: CGFloat = 20
        static let shortFade: CGFloat = 12

        /// Of each branch, in what the person allows.
        static let branchLetters = 28
    }

    /// The node of a group, in the document. Its lines are as thick as a wire, and the sign is the same.
    enum Group {
        static let height: CGFloat = 32
        static let radius: CGFloat = 16
        /// To each side of the text.
        static let margin: CGFloat = 14
        /// Of the name. A longer one ends in "…".
        static let nameWidth: CGFloat = 220
        /// Of each press of an arrow, in the document, and with Shift.
        static let step: CGFloat = 10
        static let longStep: CGFloat = 50
    }

    /// What is only of a group. The rest is as in `WirePanel`, and the advances too.
    enum GroupPanel {
        static let contentTop: CGFloat = 21
        /// The name of the field starts higher than anything else does.
        static let labelRise: CGFloat = 10
        static let labelAdvance: CGFloat = 21.5
        static let fieldHeight: CGFloat = 35
        /// To each side, half a point beyond the texts.
        static let fieldOutset: CGFloat = 0.5
        static let fieldBottom: CGFloat = 17.5
        static let introductionGap: CGFloat = 4
        /// Below what is said of the companies: in a new group, and in the others.
        static let newCompanyGap: CGFloat = 16
        static let companyGap: CGFloat = 14

        static let icon: CGFloat = 18
        /// From the start of the row.
        static let nameX: CGFloat = 28
        static let placeX: CGFloat = 158
        static let rowAdvance: CGFloat = 34
        static let joinRowAdvance: CGFloat = 32
        static let outsideAdvance: CGFloat = 24
        static let noteAdvance: CGFloat = 32
        static let noteGap: CGFloat = 10
        static let outsideNoteGap: CGFloat = 14
        /// After the last row, and with a divider next.
        static let listBottom: CGFloat = 4
        static let listCut: CGFloat = 6
        static let linePitch: CGFloat = 20
        static let countAdvance: CGFloat = 26
        static let statusAdvance: CGFloat = 26
        /// From one of the two ways to what explains it, and from there to the other one.
        static let wayAdvance: CGFloat = 22
        static let wayNoteAdvance: CGFloat = 36
        static let shortWayNoteAdvance: CGFloat = 28
        static let routeAdvance: CGFloat = 34
        /// From one line about what came of a message to the next.
        static let receiptAdvance: CGFloat = 22

        /// Of what a press takes, around "Tirar" and around "Confirmar".
        static let removeHeight: CGFloat = 34
        static let confirmHeight: CGFloat = 30
        static let actionMargin: CGFloat = 8
        static let actionGap: CGFloat = 12

        static let joinWidth: CGFloat = 140
        static let narrowWidth: CGFloat = 96
        static let pausedWidth: CGFloat = 120
        static let besideWidth: CGFloat = 110
        /// Of the name of a group, in the title of a question.
        static let titleLetters = 24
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
        /// Of the point where the drawing began, outline included.
        static let origin: CGFloat = 7.5
        /// Below this height, no folder or branch fits without clipping.
        static let minHeightForText: CGFloat = 36
    }

    /// The cursor while an area is drawn: four lines around a point.
    enum DrawingCursor {
        static let side: CGFloat = 20
        /// From the middle.
        static let lineStart: CGFloat = 2
        static let lineEnd: CGFloat = 8
        static let thickness: CGFloat = 1.6
        /// Of the line behind each of the four.
        static let outlineThickness: CGFloat = 3.2
        static let middle: CGFloat = 2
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
        static let dotGap: CGFloat = 4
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
        /// Between the texts and what comes after them, the dot or the arrow.
        static let dotGap: CGFloat = 7
        static let dotToArrow: CGFloat = 10
        /// Around the title of the projects in the background, besides the space between rows.
        static let sectionTop: CGFloat = 15
        static let sectionTitleTop: CGFloat = 20
        static let sectionTitleBottom: CGFloat = 9
        /// Around the title of the worktrees, besides the space between rows, and between them. They have no divider.
        static let worktreesTitleTop: CGFloat = 41
        static let worktreesTitleBottom: CGFloat = 10
        static let worktreeSpacing: CGFloat = 3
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
        static let brandRadius: CGFloat = 15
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
        /// The title is this much above the middle of the icon.
        static let titleLift: CGFloat = 0.5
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
        /// From the middle of each line to the middle of the canvas.
        static let titleAboveMiddle: CGFloat = 27.5
        static let pathBelowMiddle: CGFloat = 13.5
        static let hintBelowMiddle: CGFloat = 79.5
        static let hintIcon: CGFloat = 19
        static let hintIconGap: CGFloat = 10
        /// From the left edge of the icon of the hint to the middle of the canvas. The two together are not centered.
        static let hintLeading: CGFloat = 192
        /// From the middle of the hint to the middle of what the canvas says about Git.
        static let noGitGap: CGFloat = 105.5
        static let noCommitsGap: CGFloat = 90
        /// Minimum clearance above the bottom bars and below the hint in short windows.
        static let aboveBottomBar: CGFloat = 16
        static let minFootnoteGap: CGFloat = 24
        static let pathLetters = 68
    }

    enum WorktreeBar {
        static let size = CGSize(width: 176, height: 38)
        /// To the left and to the bottom of the canvas.
        static let margin: CGFloat = 16
        static let gapBeforeZoom: CGFloat = 12
        static let icon: CGFloat = 18
        static let iconX: CGFloat = 12
        static let nameX: CGFloat = 38
        static let arrow: CGFloat = 15
        /// From the left edge of the arrow to the right edge of the bar.
        static let arrowInset: CGFloat = 28
        static let nameTrailingGap: CGFloat = 8
    }

    enum WorktreePanel {
        /// The panel is smaller, and closer to the edge, when the folder has no Git.
        struct Shape {
            let x, width: CGFloat
            /// Above the worktree bar.
            let barGap: CGFloat

            static let regular = Shape(x: 20, width: 396, barGap: 17)
            static let noGit = Shape(x: 16, width: 344, barGap: 22)
        }

        static let topMargin: CGFloat = 62
        static let radius: CGFloat = 17
        static let header: CGFloat = 56
        static let headerLeading: CGFloat = 22
        static let headerDrop: CGFloat = 1
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let closeTrailing: CGFloat = 13
        static let listLeading: CGFloat = 16
        static let listTrailing: CGFloat = 17
        static let listTop: CGFloat = 17
        /// From the last row to the end of the panel, which ends sooner with a single worktree.
        static func listBottom(single: Bool) -> CGFloat { single ? 16 : 26 }
        static let rowHeight: CGFloat = 57
        static let rowSpacing: CGFloat = 7
        static let rowRadius: CGFloat = 8
        static let rowLeading: CGFloat = 12
        static let rowTrailing: CGFloat = 15
        static let rowIcon: CGFloat = 21
        static let rowIconGap: CGFloat = 13
        static let rowTextGap: CGFloat = 5
        static let rowLift: CGFloat = 1
        static let rowArrow: CGFloat = 16
        /// The button of the menu of a worktree, and its three dots.
        static let menuButton: CGFloat = 30
        static let menuButtonRadius: CGFloat = 7
        static let menuButtonTrailing: CGFloat = 12
        static let menuButtonGap: CGFloat = 8
        static let menuDot: CGFloat = 3
        /// From the start of one dot to the start of the next.
        static let menuDotPitch: CGFloat = 6
        /// Of a name in the menu, which macOS makes as wide as its longest line.
        static let menuLetters = 40
        static let truncatedTop: CGFloat = 10
        static let truncatedHeight: CGFloat = 20
        /// From the last worktree to the line above "Nova worktree", and from it to the row.
        static let createDividerTop: CGFloat = 24
        static let createTop: CGFloat = 9
        /// Of the line, more than the rows.
        static let createDividerLeading: CGFloat = 6
        static let createDividerTrailing: CGFloat = 10
        static let messageHorizontal: CGFloat = 22
        static let messageVertical: CGFloat = 24
        static let messageGap: CGFloat = 8
        static let retryTop: CGFloat = 18
        static let retryWidth: CGFloat = 140
        static let loadingHeight: CGFloat = 76
        static let noGitHeight: CGFloat = 102
        static let noGitHorizontal: CGFloat = 23
        static let noGitVertical: CGFloat = 19
        static let noGitGap: CGFloat = 13
        static let errorHeight: CGFloat = 132
        static let shadow: CGFloat = 30
    }

    enum Area {
        static let radius: CGFloat = 12
        static let dash: [CGFloat] = [6, 5]
        static let labelTop: CGFloat = 0
        static let labelIcon: CGFloat = 18
        static let labelGap: CGFloat = 7
        static let emptyIcon: CGFloat = 36
        /// From the top of the dashed box to the top of the folder icon.
        static let emptyIconTop: CGFloat = 110
        /// From the bottom of the folder icon to the top of the path.
        static let pathGap: CGFloat = 22
        static let pathHeight: CGFloat = 21
        static let pathPadding: CGFloat = 24
        /// Between the name and where it came from.
        static let originGap: CGFloat = 54
        static let originMiddle: CGFloat = 9.5
        /// Between the name and the `+X  −Y` summary.
        static let diffGap: CGFloat = 29
        static let diffMiddle: CGFloat = 9.5
        /// From the top of the dashed box, while the worktree is being made.
        static let statusMiddle: CGFloat = 232.5
        static let statusPadding: CGFloat = 12
        static let barTop: CGFloat = 271
        static let barWidth: CGFloat = 340
    }

    /// The question before a worktree leaves, in `Dialog.Shape.removal`. A long branch or folder takes more lines, and the rest
    /// goes down.
    enum Removal {
        static let folderY: CGFloat = 99
        /// At the least, from the branch to the folder, and from it to the text.
        static let folderTop: CGFloat = 5
        static let textTop: CGFloat = 16
        /// Of the branch and of the folder, more than any window has room for.
        static let nameLines = 100
        static let backWidth: CGFloat = 104
        static let confirmWidth: CGFloat = 171
    }

    /// The files that Git ignores, in the same question, before the buttons.
    enum RemovalList {
        /// From the last line of the text to the title of the list, and from it to the list.
        static let headingTop: CGFloat = 12
        static let listTop: CGFloat = 8
        static let listHeight: CGFloat = 126
        /// Where a long branch or folder takes the room in a small window.
        static let minListHeight: CGFloat = 56
        static let listBottom: CGFloat = 22
        static let listRadius: CGFloat = 8
        static let textInset = CGSize(width: 12, height: 8)
        /// Of a path that takes more than one line, after the first.
        static let hanging: CGFloat = 14
        static let nameSpacing: CGFloat = 3
        /// Of one press of an arrow.
        static let step: CGFloat = 20
        /// What stays in view from one page to the next.
        static let pageOverlap: CGFloat = 20
    }

    /// Of a new worktree. The Y of each thing counts from the top of the card.
    enum WorktreeForm {
        static let size = CGSize(width: 506, height: 645)
        /// From its middle to the middle of the canvas.
        static let aboveMiddle: CGFloat = 4
        static let titleX: CGFloat = 22
        static let x: CGFloat = 26
        static let fieldSize = CGSize(width: 451, height: 34)
        static let fieldRadius: CGFloat = 7
        static let fieldInset: CGFloat = 11
        /// What the text field of AppKit puts before its text.
        static let fieldPadding: CGFloat = 2
        static let icon: CGFloat = 18
        /// In its field, from its left edge to the right edge of the field.
        static let iconInset: CGFloat = 27
        static let iconY: CGFloat = 9
        /// The middle of the name of the first field, its top, and from one field to the next.
        static let labelMiddle: CGFloat = 85.5
        static let fieldTop: CGFloat = 100
        static let step: CGFloat = 73
        /// From the bottom of a field to the middle of what is wrong with it, and how much that pushes the next one.
        static let problemMiddle: CGFloat = 36.5
        static let problemHeight: CGFloat = 41
        /// The same, for what is below the last field.
        static let helpMiddle: CGFloat = 33.5
        static let existingX: CGFloat = 313
        /// From the top of "Usar existente" to its field. It sits a little higher than the name of the field.
        static let existingAboveField: CGFloat = 25
        static let existingHeight: CGFloat = 17
        static let lineX: CGFloat = 25
        static let lineWidth: CGFloat = 452
        static let lineTop: CGFloat = 532
        static let lineToButtons: CGFloat = 46
        /// Of the files without a commit. Nothing above pushes them.
        static let filesTitleMiddle: CGFloat = 385.75
        /// The middle of the box, and how much of what surrounds it also takes the click.
        static let filesBox = CGPoint(x: 34.5, y: 422.5)
        static let filesBoxReach: CGFloat = 25
        static let filesTextX: CGFloat = 52
        static let filesTextTop: CGFloat = 410
        static let filesTextHeight: CGFloat = 22
        static let filesDetailTop: CGFloat = 434
        static let filesDetailMiddle: CGFloat = 442.125
        static let filesNoteMiddle: CGFloat = 471.125
        static let filesNotePitch: CGFloat = 20
        static let cancelWidth: CGFloat = 103
        static let createWidth: CGFloat = 185
        static let buttonSpacing: CGFloat = 10
        static let buttonsRight: CGFloat = 29
        static let buttonsBottom: CGFloat = 35
        /// Around the card, in a window with little room.
        static let margin: CGFloat = 12
        /// How much of each empty space may go away there, in this order. When that is not enough, what is above the line scrolls.
        static let bottomSlack: CGFloat = 19
        static let buttonsSlack: CGFloat = 30
        static let lineSlack: CGFloat = 29
        static let filesSlack: CGFloat = 36
        /// What stays in sight around whatever has the keyboard.
        static let reveal: CGFloat = 12
    }

    enum CheckBox {
        static let side: CGFloat = 16
        static let checkedSide: CGFloat = 17
        /// In a list.
        static let rowSide: CGFloat = 16
        static let radius: CGFloat = 4
    }

    /// Of the files without a commit. The Y of each thing counts from the top of the card.
    enum LocalFiles {
        static let size = CGSize(width: 522, height: 591)
        static let aboveMiddle: CGFloat = 4.5
        static let titleX: CGFloat = 22
        static let x: CGFloat = 25
        static let width: CGFloat = 472
        static let routeMiddle: CGFloat = 90.75
        static let listTop: CGFloat = 127
        static let row: CGFloat = 44
        /// Of what marks the row the arrows got to.
        static let markInset: CGFloat = 13
        static let markRadius: CGFloat = 8
        static let boxX: CGFloat = 27
        static let boxGap: CGFloat = 10
        static let rowTrailing: CGFloat = 25
        static let reasonGap: CGFloat = 12
        /// Below the last row, before the line.
        static let listBottom: CGFloat = 24
        /// Of what takes the place of the rows, so that it starts where the first name does.
        static let messageTop: CGFloat = 13
        static let messageGap: CGFloat = 18
        static let retryWidth: CGFloat = 140
        /// From the line to the middle of "Excluídos da cópia", from there to the first of the texts, and between them.
        static let lineToTitle: CGFloat = 40.75
        static let titleToText: CGFloat = 36
        static let textPitch: CGFloat = 33
        /// From the middle of the second text to the middle of the count, and from there to the buttons.
        static let textToFooter: CGFloat = 73.375
        static let footerToButtons: CGFloat = 50.875
        /// Between the rows and the count, when nothing was left out.
        static let listToFooter: CGFloat = 24
        static let backWidth: CGFloat = 120
        static let confirmWidth: CGFloat = 191
        static let buttonSpacing: CGFloat = 12
        static let buttonsRight: CGFloat = 26
        static let buttonsBottom: CGFloat = 42
        /// Around the card, in a window with little room.
        static let margin: CGFloat = 12
        /// How much of each empty space may go away there, in this order. The list gives the rest.
        static let footerSlack: CGFloat = 40
        static let bottomSlack: CGFloat = 26
        static let buttonsSlack: CGFloat = 20
        static let titleSlack: CGFloat = 12
    }

    /// Of the branches that exist.
    enum BranchList {
        static let size = CGSize(width: 442, height: 424)
        static let aboveMiddle: CGFloat = 13
        static let titleX: CGFloat = 22
        static let listHeight: CGFloat = 228
        static let listTop: CGFloat = 24
        static let listBottom: CGFloat = 15
        static let listSide: CGFloat = 19
        static let rowSpacing: CGFloat = 9
        static let footerX: CGFloat = 25
        static let footerMiddle: CGFloat = 305.5
        static let backWidth: CGFloat = 112
        static let confirmWidth: CGFloat = 154
        static let buttonSpacing: CGFloat = 10
        static let buttonsRight: CGFloat = 24
        static let buttonsBottom: CGFloat = 36
    }

    enum SearchPanel {
        static let width: CGFloat = 568
        static let minHeight: CGFloat = 359
        static let maxHeight: CGFloat = 520
        static let top: CGFloat = 126
        /// In a low window. Above it are the buttons of the window.
        static let minTop: CGFloat = 52
        static let bottomMargin: CGFloat = 12
        /// To the sides of the window.
        static let margin: CGFloat = 16
        static let radius: CGFloat = 17
        static let shadow: CGFloat = 30
        static let header: CGFloat = 56
        static let headerLeading: CGFloat = 22
        static let headerDrop: CGFloat = 1
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let closeTrailing: CGFloat = 13
        static let contentHorizontal: CGFloat = 20
        static let fieldTop: CGFloat = 17
        static let fieldHeight: CGFloat = 38
        static let fieldRadius: CGFloat = 8
        static let fieldIcon: CGFloat = 18
        static let fieldIconLeading: CGFloat = 12
        static let fieldIconGap: CGFloat = 12
        static let fieldTrailing: CGFloat = 12
        static let listTop: CGFloat = 16
        static let listBottom: CGFloat = 8
        static let rowHeight: CGFloat = 57
        static let rowSpacing: CGFloat = 3
        static let rowRadius: CGFloat = 8
        static let rowLeading: CGFloat = 12
        static let rowTrailing: CGFloat = 15
        static let rowIcon: CGFloat = 21
        static let rowIconGap: CGFloat = 13
        static let rowTextGap: CGFloat = 5
        static let rowLift: CGFloat = 1
        static let rowArrow: CGFloat = 16
        static let rowArrowGap: CGFloat = 12
        static let recentRowLeading: CGFloat = 22
        static let recentRowWidth: CGFloat = 480
        static let sectionLeading: CGFloat = 12
        static let sectionTop: CGFloat = 31
        static let sectionHintGap: CGFloat = 9
        static let recentHeaderHeight: CGFloat = 75
        static let progressWidth: CGFloat = 482
        static let progressTop: CGFloat = 32
        static let progressRatio: CGFloat = 0.54
        static let noticeTop: CGFloat = 11
        static let noticeTextHeight: CGFloat = 16
        static let noticeBottom: CGFloat = 4
        static let noticeHeight = Metrics.border + noticeTop + noticeTextHeight + noticeBottom
        static let recentListTop: CGFloat = 21
        static let clearButtonTop: CGFloat = 41
        static let clearButtonWidth: CGFloat = 136
        static let footerTop: CGFloat = 9
        static let footerBottom: CGFloat = 21
        static let footerHeight: CGFloat = 46
        static let footerLeading: CGFloat = 32
        static let emptyTitleLines = 2
    }

    enum MapPanel {
        static let width: CGFloat = 367
        static let margin: CGFloat = 18
        static let barGap: CGFloat = 18
        static let topMargin: CGFloat = 62
        static let radius: CGFloat = 17
        static let shadow: CGFloat = 30
        static let header: CGFloat = 56
        static let headerLeading: CGFloat = 22
        static let headerDrop: CGFloat = 1
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let closeTrailing: CGFloat = 13
        static let mapHorizontal: CGFloat = 18
        static let mapTop: CGFloat = 15
        static let mapHeight: CGFloat = 133
        static let mapRadius: CGFloat = 8
        static let mapPadding: CGFloat = 12
        static let mapAreaInset: CGFloat = 5
        static let mapOuterMargin: CGFloat = 4
        static let mapTerminalRadius: CGFloat = 4
        static let mapActiveRadius: CGFloat = 5
        static let mapEmptyDash: [CGFloat] = [3, 3]
        static let mapMinTerminal = CGSize(width: 6, height: 4)
        static let mapMinArea = CGSize(width: 12, height: 8)
        static let listHorizontal: CGFloat = 14
        static let listTop: CGFloat = 9
        static let listBottom: CGFloat = 25
        static let rowHeight: CGFloat = 36
        static let rowSpacing: CGFloat = 1
        static let rowRadius: CGFloat = 7
        static let rowLeading: CGFloat = 10
        static let rowTrailing: CGFloat = 10
        static let rowIcon: CGFloat = 18
        static let rowIconGap: CGFloat = 7
        static let truncatedTop: CGFloat = 8
        static let truncatedHeight: CGFloat = 20
        static let messageHorizontal: CGFloat = 22
        static let messageTop: CGFloat = 18
        static let messageBottom: CGFloat = 20
        static let messageHeight: CGFloat = 56
        static let errorHeight: CGFloat = 104
        static let retryTop: CGFloat = 14
        static let retryWidth: CGFloat = 140
    }

    /// Of a file in conflict, in the same card as `Diff`.
    enum Conflict {
        /// From the middle of the instruction to the footer divider, and from the top of the buttons to it.
        static let instructionToDivider: CGFloat = 130.25
        static let choiceToDivider: CGFloat = 98
        static let reviewToDivider: CGFloat = 90
        /// At the least. A longer name makes them wider.
        static let targetWidth: CGFloat = 132
        static let sourceWidth: CGFloat = 171
        static let choiceSpacing: CGFloat = 11
        static let reviewWidth: CGFloat = 173
        /// "Rever as versões" starts this much before the buttons it takes the place of.
        static let reviewOutset: CGFloat = 1
        /// From the end of the lines to what is below them, at the least.
        static let codeGap: CGFloat = 12
        /// What a choice gives starts below the two versions, and is this much narrower on each side.
        static let previewDrop: CGFloat = 5
        static let previewInset: CGFloat = 1
        static let previewLineHeight: CGFloat = 31
        static let previewTextInset: CGFloat = 17
        /// As in `Diff.codeTextOffset`.
        static let previewTextOffset: CGFloat = -0.75
    }

    /// Comparison modal for committed worktree changes.
    enum Diff {
        static let size = CGSize(width: 884, height: 565)
        static let aboveMiddle: CGFloat = 10.5
        static let margin: CGFloat = 16
        static let titleX: CGFloat = 22
        static let branchX: CGFloat = 27
        static let branchMidY: CGFloat = 89
        static let branchArrow: CGFloat = 18
        /// From the end of the source name to the arrow, then from the arrow to the target.
        static let branchArrowGap: CGFloat = 37
        static let targetGap: CGFloat = 18
        static let summaryRight: CGFloat = 27
        /// From the start of the counts to the right inset.
        static let summaryWidth: CGFloat = 216
        static let summaryGap: CGFloat = 16
        static let sectionLineX: CGFloat = 26
        static let sectionLineRight: CGFloat = 25
        static let topDividerY: CGFloat = 112
        static let branchBarHeight: CGFloat = topDividerY - Dialog.header - border
        static let bottomDividerFromBottom: CGFloat = 76
        static let sidebarWidth: CGFloat = 237
        static let minSidebarWidth: CGFloat = 168
        static let sidebarMaxRatio: CGFloat = 0.34
        static func sidebarWidth(in width: CGFloat) -> CGFloat {
            min(sidebarWidth, max(minSidebarWidth, width * sidebarMaxRatio))
        }
        /// From the end of the line beside the files to the footer divider.
        static let sidebarLineBottom: CGFloat = 2
        static let filesTitleLeading: CGFloat = 25
        static let filesTitleTop: CGFloat = 19
        static let filesTitleBottom: CGFloat = 15
        static let fileRowLeading: CGFloat = 14
        static let fileRowTrailing: CGFloat = 12
        static let fileRowHeight: CGFloat = 35
        static let fileRowRadius: CGFloat = 8
        static let fileRowTextInset: CGFloat = 11
        static let fileRowSpacing: CGFloat = 10
        static let filesBottomPadding: CGFloat = 14
        static let truncationTop: CGFloat = 10
        /// From the right edge of the sidebar divider to the code background.
        static let contentLeading: CGFloat = 11
        static let contentTrailing: CGFloat = 14
        static let contentHeaderLeading: CGFloat = 13
        static let contentHeaderTop: CGFloat = 22
        static let contentHeaderHeight: CGFloat = 17
        static let contentHeaderBottom: CGFloat = 18
        static let codeLineHeight: CGFloat = 30
        /// To the side, of one press of an arrow.
        static let codeStep: CGFloat = 60
        static let codeTextInset: CGFloat = 14
        /// The box of the text starts 6 points below the top of its line, and not in the middle of it.
        static let codeTextOffset: CGFloat = -0.875
        /// From the middle of the destination note to the footer divider.
        static let noteToDivider: CGFloat = 54
        static let noteHeight: CGFloat = 18
        /// From the end of the code to the box of the note, however much code there is.
        static let codeToNote: CGFloat = 46
        /// With less than this, a shortened branch says nothing, and the note goes on in a second line.
        static let noteBranchWidth: CGFloat = 60
        /// From the lower edge of the branch divider to the top of the state icon.
        static let stateTop: CGFloat = 84
        static let stateIcon: CGFloat = 39
        /// From the center of the state text boxes to the icon and progress bar centers.
        static let stateIconOffset: CGFloat = -4
        static let progressOffset: CGFloat = -1
        static let stateIconToTitle: CGFloat = 27
        static let stateTitleHeight: CGFloat = 27
        static let stateTitleToSubtitle: CGFloat = 20
        static let stateSubtitleHeight: CGFloat = 21
        static let stateSubtitleToNote: CGFloat = 14
        static let stateSubtitleToBar: CGFloat = 50
        static let stateSubtitleToAction: CGFloat = 24
        static let progressWidth: CGFloat = 355
        static let progressHeight: CGFloat = 4
        static let closeWidth: CGFloat = 140
        static let actionWidth: CGFloat = 183
        static let buttonSpacing: CGFloat = 13
        static let buttonsRight: CGFloat = 27
        static let buttonsBottom: CGFloat = 23
    }

    /// Lateral panel "Conexão entre agentes" (`cliPanel`, `cliNone`, `cliAllReady`, etc.).
    enum AgentPanel {
        static let width: CGFloat = 430
        static let maxHeight: CGFloat = 636
        static let rightMargin: CGFloat = 20
        static let regularTop: CGFloat = 70
        static let narrowTop: CGFloat = 62
        /// Windows shorter than this use the compact top and bottom margins from `cliPanel-estreita`.
        static let narrowWindowHeight: CGFloat = 700
        static let regularBottomGap: CGFloat = 20
        static let narrowBottomGap: CGFloat = 12
        static let radius: CGFloat = 17
        static let shadow: CGFloat = 30
        static let header: CGFloat = 56
        static let headerLeading: CGFloat = 22
        static let headerDrop: CGFloat = 1
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let closeTrailing: CGFloat = 13
        static let contentLeading: CGFloat = 26
        static let contentTrailing: CGFloat = 26
        /// Below the 1 pt header divider, matching `y = 76` in `cliPanel`.
        static let contentTop: CGFloat = 19
        static let introLineHeight: CGFloat = 18
        static let introToDivider: CGFloat = 14
        /// Below the 1 pt divider, so divider top to CLI name top is `1 + 17 = 18`.
        static let dividerToRow: CGFloat = 17
        static let rowBottom: CGFloat = 10
        static let iconSize: CGFloat = 18
        static let iconToText: CGFloat = 10
        /// Indentation of notes, secondary actions, and capability rows below the CLI name.
        static let textIndent: CGFloat = iconSize + iconToText
        /// Full advance from the CLI name line to the note or first capability (`258 - 232 = 26`).
        static let rowHeaderHeight: CGFloat = 26
        static let statusToAction: CGFloat = 14
        static let noteLineHeight: CGFloat = 18
        static let noteBottom: CGFloat = 4
        static let secondaryActionHeight: CGFloat = 28
        static let capabilityHeight: CGFloat = 22
        static let emptyTitleToBody: CGFloat = 10
        static let emptyBodyLineHeight: CGFloat = 20
        /// Bottom scroll gradient (`Fim da lista`) and rounded cap.
        static let fadeHeight: CGFloat = 40
        static let fadeCapHeight: CGFloat = 17
        static let focusRadius: CGFloat = 6
        static let cliErrorMaxLines = 2
        static let scrollStep: CGFloat = 44
    }

    /// Block layout for CLI install and remove confirmation dialogs (`cliAsk`, `cliAskAgy`, `cliRemove`).
    enum AgentDialog {
        /// Allows `cliAsk-estreita` (461 pt tall) to fit centered in a 640 × 480 window without scrolling.
        static let minMargin: CGFloat = 8
        static let textPitch: CGFloat = 17.5
        static let monoPitch: CGFloat = 19
        static let strongMinAdvance: CGFloat = 30
        static let paragraphGap: CGFloat = 8
        static let monoGap: CGFloat = 11
        static let fadeHeight: CGFloat = 24
        static let buttonWidth: CGFloat = 110
    }

    enum Note {
        static let minimum = CGSize(width: 140, height: 96)
        /// Of the ones that come back without a place, and how many go in each row.
        static let foundSize = CGSize(width: 408, height: 187)
        static let foundGap: CGFloat = 24
        static let foundInRow = 4
        static let radius: CGFloat = 8
        static let shadow: CGFloat = 14
        static let header: CGFloat = 35
        static let icon: CGFloat = 17
        static let iconX: CGFloat = 14
        static let nameX: CGFloat = 39
        /// From the left edge of the dots to the right edge of the note.
        static let dotsInset: CGFloat = 33
        static let textX: CGFloat = 20
        /// From the header to the letters.
        static let textTop: CGFloat = 18.5
        /// Of what shows before anything is written, beside the insertion point and around the same line.
        static let placeholderX: CGFloat = 29
        static let placeholderMiddle: CGFloat = 29.5
        /// From the title to what comes after it, and from one line to the next.
        static let titleSpacing: CGFloat = 19
        static let linePitch: CGFloat = 23
        /// After a title in the middle of a file, which has its own empty lines.
        static let fileTitleSpacing: CGFloat = 6
        /// From one task to the next.
        static let taskPitch: CGFloat = 32
        /// After the start of the text.
        static let taskIndent: CGFloat = 26
        static let box: CGFloat = 16
        static let boxRadius: CGFloat = 4
        /// From its middle to the left edge, and how much of what surrounds it also takes the click.
        static let boxMiddle: CGFloat = 28
        static let boxTarget = CGSize(width: 36, height: 28)
        /// The part with the button of the list, at the bottom.
        static let listBar: CGFloat = 50
        /// From its top to the middle of the button.
        static let listMiddle: CGFloat = 23.5
        /// From where the count starts to the right edge, while it fits there.
        static let countInset: CGFloat = 61
        static let lineInset: CGFloat = 18
        static let plus: CGFloat = 15
        static let plusX: CGFloat = 19
        static let addX: CGFloat = 43
        static let addMargin: CGFloat = 10
        /// The one with the reminder.
        static let reminderBar: CGFloat = 46
        static let clock: CGFloat = 16
        static let clockX: CGFloat = 20
        static let reminderX: CGFloat = 43
        /// From the top of its bar to the middle.
        static let reminderMiddle: CGFloat = 16
        /// What the text keeps before any of the two shows.
        static let minText: CGFloat = 40
    }

    /// A Markdown file in a card of its own. The Y of each thing counts from the top of the card, or from its bottom.
    enum MarkdownEditor {
        static let size = CGSize(width: 564, height: 590)
        static let aboveMiddle: CGFloat = 7
        /// While the window is wide enough.
        static let right: CGFloat = 67
        /// To the edges of a window that is too small for it.
        static let margin: CGFloat = 12
        static let titleX: CGFloat = 22
        static let pathMiddle: CGFloat = 86.5
        static let paperX: CGFloat = 23
        static let paperTop: CGFloat = 118
        static let paperBottom: CGFloat = 119
        static let radius: CGFloat = 9
        static let textX: CGFloat = 25
        static let textTop: CGFloat = 25
        static let titleSpacing: CGFloat = 8
        static let linePitch: CGFloat = 28.5
        static let statusX: CGFloat = 25
        static let statusMiddle: CGFloat = 79.5
        static let bar = CGSize(width: 224, height: 4)
        static let barRight: CGFloat = 26
        /// Nobody knows how far the disk is.
        static let barProgress = 0.62
        static let buttonsBottom: CGFloat = 26
        static let buttonsRight: CGFloat = 24
        static let buttonSpacing: CGFloat = 12
        static let renameWidth: CGFloat = 155
        static let openWidth: CGFloat = 144
        static let backWidth: CGFloat = 157
        static let actionWidth: CGFloat = 196
    }

    /// The Markdown files of a folder.
    enum MarkdownList {
        static let size = CGSize(width: 513, height: 447)
        static let aboveMiddle: CGFloat = 9
        static let titleX: CGFloat = 22
        static let folderX: CGFloat = 23
        static let folderMiddle: CGFloat = 91.5
        static let rowsX: CGFloat = 18
        static let rowsTop: CGFloat = 126
        /// From the end of the rows to the bottom.
        static let rowsBottom: CGFloat = 76
        static let rowHeight: CGFloat = 57
        static let rowStep: CGFloat = 63
        static let rowRadius: CGFloat = 8
        static let icon: CGFloat = 21
        static let iconX: CGFloat = 12
        static let nameX: CGFloat = 46
        static let nameMiddle: CGFloat = 19
        static let detailMiddle: CGFloat = 39.5
        static let arrow: CGFloat = 16
        /// From its left edge to the right edge of the row.
        static let arrowInset: CGFloat = 31
        static let emptyIcon: CGFloat = 38
        static let emptyIconTop: CGFloat = 154
        static let emptyMiddle: CGFloat = 233
        static let emptyDetailMiddle: CGFloat = 260
        /// From what is wrong to the bottom, above the buttons.
        static let problemBottom: CGFloat = 74
        static let buttonsBottom: CGFloat = 28
        static let buttonsX: CGFloat = 23
        static let otherWidth: CGFloat = 157
        static let cancelWidth: CGFloat = 120
    }

    /// The name of a file, and for a copy also where it goes.
    enum MarkdownName {
        static let renameSize = CGSize(width: 421, height: 293)
        static let copySize = CGSize(width: 503, height: 405)
        static let renameAboveMiddle: CGFloat = 22
        static let copyAboveMiddle: CGFloat = 4
        static let titleX: CGFloat = 22
        static let x: CGFloat = 24
        static let labelAbove: CGFloat = 13
        static let fieldHeight: CGFloat = 34
        static let renameTop: CGFloat = 104
        static let nameTop: CGFloat = 102
        static let folderTop: CGFloat = 183
        /// From the bottom of a field to the middle of what is wrong with it.
        static let problemBelow: CGFloat = 14
        static let renameHelpMiddle: CGFloat = 174
        static let copyHelpMiddle: CGFloat = 266
        static let renameButtonsBottom: CGFloat = 28
        static let copyButtonsBottom: CGFloat = 32
        static let buttonsRight: CGFloat = 24
        static let buttonSpacing: CGFloat = 9
        static let renameCancelWidth: CGFloat = 113
        static let renameWidth: CGFloat = 161
        static let copyCancelWidth: CGFloat = 126
        static let copyWidth: CGFloat = 150
    }

    /// What the person wrote beside what the disk has.
    enum MarkdownCompare {
        static let size = CGSize(width: 789, height: 445)
        static let aboveMiddle: CGFloat = 4
        static let margin: CGFloat = 12
        static let titleX: CGFloat = 25
        static let nameMiddle: CGFloat = 101
        static let columnsTop: CGFloat = 128
        static let columnsBottom: CGFloat = 137
        static let columnSpacing: CGFloat = 21
        static let radius: CGFloat = 8
        static let textInset = CGSize(width: 18, height: 21)
        static let linePitch: CGFloat = 23
        static let titleSpacing: CGFloat = 8
        static let hintMiddle: CGFloat = 99
        static let buttonsBottom: CGFloat = 26
        static let buttonsRight: CGFloat = 25
        static let buttonSpacing: CGFloat = 9
        static let diskWidth: CGFloat = 183
        static let keepWidth: CGFloat = 162
        static let copyWidth: CGFloat = 219
    }

    /// Under a note, to choose what it is.
    enum NoteTools {
        static let size = CGSize(width: 316, height: 39)
        static let radius: CGFloat = 10
        static let shadow: CGFloat = 10
        /// From the bottom of the note, and at the least to the edges of the canvas.
        static let gap: CGFloat = 19
        static let margin: CGFloat = 16
        static let inset: CGFloat = 2
        static let step: CGFloat = 94
        static let icon: CGFloat = 16
        /// In each one.
        static let iconX: CGFloat = 11
        static let textX: CGFloat = 34
    }

    /// The card that the dots open.
    enum NoteOptions {
        static let width: CGFloat = 315
        static let titleX: CGFloat = 22
        /// The middle of the first row, the step to the next, and from the middle of the last one to the bottom.
        static let firstMiddle: CGFloat = 88
        static let step: CGFloat = 52
        static let bottom: CGFloat = 55
        static let rowInset: CGFloat = 11
        static let rowHeight: CGFloat = 42
        static let rowRadius: CGFloat = 8
        static let icon: CGFloat = 18
        /// From the left edge of the card.
        static let iconX: CGFloat = 23
        static let textX: CGFloat = 52
        static let margin: CGFloat = 12
    }

    /// The Y of each thing counts from the top of the card.
    enum ReminderForm {
        static let size = CGSize(width: 486, height: 472)
        static let aboveMiddle: CGFloat = 6
        static let titleX: CGFloat = 22
        static let day = CGRect(x: 25, y: 103, width: 434, height: 34)
        static let time = CGRect(x: 25, y: 185, width: 204, height: 34)
        static let repetition = CGRect(x: 243, y: 185, width: 216, height: 34)
        /// From the top of a field to the middle of its name.
        static let labelAbove: CGFloat = 15
        static let problemMiddle: CGFloat = 238
        static let box = CGPoint(x: 33, y: 268)
        static let boxReach: CGFloat = 25
        static let boxTextX: CGFloat = 51
        static let refusalMiddle: CGFloat = 295
        static let helpMiddle: CGFloat = 326
        static let cancelWidth: CGFloat = 121
        static let saveWidth: CGFloat = 161
        static let buttonSpacing: CGFloat = 12
        static let buttonsRight: CGFloat = 28
        static let buttonsBottom: CGFloat = 35
        /// The hours its menu offers.
        static let hours = 6...23
        /// The days its menu offers.
        static let days = 7
    }

    /// The card of a reminder whose time has come.
    enum DueReminder {
        static let size = CGSize(width: 445, height: 141)
        static let y: CGFloat = 62
        static let right: CGFloat = 26
        static let margin: CGFloat = 12
        static let radius: CGFloat = 15
        static let shadow: CGFloat = 21
        static let icon: CGFloat = 18
        static let iconX: CGFloat = 21
        static let titleX: CGFloat = 50
        static let titleMiddle: CGFloat = 29.5
        static let timeX: CGFloat = 338
        static let gap: CGFloat = 12
        static let placeMiddle: CGFloat = 60
        static let buttonsTop: CGFloat = 89
        /// Between the two buttons. The first one has this part of what is left.
        static let buttonSpacing: CGFloat = 11
        static let laterShare: CGFloat = 0.483
        /// From the end of what is in it to the right edge.
        static let endInset: CGFloat = 24
    }
}
