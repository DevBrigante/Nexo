import CoreGraphics
import NexoCanvas

enum Metrics {
    static let window = CGSize(width: 1120, height: 780)
    static let minWindow = CGSize(width: 640, height: 480)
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
        static let drop: CGFloat = 2 / 5
    }

    /// Of the corners of each piece. A button, a field and a bar are capsules: half of their height.
    enum Radius {
        static let window: CGFloat = 34
        static let well: CGFloat = 30
        static let frame: CGFloat = 26
        static let menu: CGFloat = 26
        static let dialog: CGFloat = 32
        static let card: CGFloat = 24
        static let checkBox: CGFloat = 8
    }

    enum Button {
        static let height: CGFloat = 42
        /// To each side of the text.
        static let padding: CGFloat = 19
        static let smallHeight: CGFloat = 34
        static let smallPadding: CGFloat = 14
        static let icon: CGFloat = 18
        static let iconGap: CGFloat = 9
        /// Of a round one, only with an icon: on the rail, to create, to send, and in the header of a frame.
        static let rail: CGFloat = 52
        static let create: CGFloat = 56
        static let send: CGFloat = 36
        static let roundIcon: CGFloat = 22
        static let frame: CGFloat = 28
        /// From the button to the ring of the keyboard, which is `focus` wide.
        static let ringGap: CGFloat = 2
    }

    /// Of the elements on the canvas, whatever is in them.
    enum Frame {
        static let header: CGFloat = Surface.frameHeader
        static let footer: CGFloat = 34
        static let minimum = CGSize(width: 140, height: 130)
    }

    enum Field {
        static let height: CGFloat = 46
        static let padding: CGFloat = 18
        static let labelGap: CGFloat = 8
        static let problemGap: CGFloat = 7
    }

    enum Choice {
        static let checkBox: CGFloat = 22
        static let checkBoxBorder: CGFloat = 1.5
        static let toggle = CGSize(width: 46, height: 28)
        static let knob: CGFloat = 22
        static let knobInset: CGFloat = 3
        /// Of the options side by side, where one is chosen.
        static let segments: CGFloat = 42
        static let segmentsPadding: CGFloat = 4
        static let segmentsGap: CGFloat = 2
        static let segmentPadding: CGFloat = 16
    }

    enum Chip {
        static let height: CGFloat = 32
        static let leading: CGFloat = 9
        static let trailing: CGFloat = 13
        static let icon: CGFloat = 17
        static let iconGap: CGFloat = 7
    }

    enum Menu {
        static let padding: CGFloat = 10
        static let row: CGFloat = 44
        static let rowPadding: CGFloat = 16
        static let icon: CGFloat = 20
        static let iconGap: CGFloat = 13
        static let dividerMargin = CGSize(width: 14, height: 8)
    }

    /// A row of a list inside a card, with an icon and one or two lines.
    enum CardRow {
        static let height: CGFloat = 62
        static let padding: CGFloat = 20
        static let gap: CGFloat = 14
        static let disc: CGFloat = 40
    }

    enum KeyCap {
        static let side: CGFloat = 26
        static let padding: CGFloat = 8
        static let radius: CGFloat = 9
        static let gap: CGFloat = 6
    }

    enum Tip {
        static let height: CGFloat = 30
        static let padding: CGFloat = 13
    }

    /// In seconds.
    enum Motion {
        static let hover = 0.1
        static let menu = 0.18
        static let dialog = 0.16
        static let notice = 0.18
        /// With less motion, everything only fades.
        static let reduced = 0.1
    }

    /// Close, minimize and zoom, in the middle of the header.
    enum MacButtons {
        static let firstCenterX: CGFloat = 28
        static let narrowFirstCenterX: CGFloat = 24
        static let spacing: CGFloat = 20
    }

    /// Where the elements are, in `CanvasMetrics.desk`.
    enum Desk {
        /// In a window as wide as this.
        static func radius(in width: CGFloat) -> CGFloat { CanvasMetrics.isNarrow(width) ? 22 : Radius.well }
        /// Without a project there is no rail, and it takes its place too.
        static let marginWithoutRail: CGFloat = 16
        static let topWithoutRail = CanvasMetrics.header
    }

    /// The round buttons beside the desk: to create and to search at the top, and the map at the bottom.
    enum Rail {
        static let x: CGFloat = 12
        static let width: CGFloat = 72
        static let create = CGPoint(x: 20, y: 80)
        /// Over the desk, in a window without the rail.
        static let narrowCreate = CGPoint(x: 18, y: 68)
        static let createIcon: CGFloat = 25
        static let search = CGPoint(x: 22, y: 164)
        /// From the last button to the end of the rail.
        static let bottomInset: CGFloat = 10
    }

    /// What opens from the button that creates. It goes around it.
    enum CreateMenu {
        /// From the middle of the button to the edge of the card, and from there to where the rows are.
        static let around: CGFloat = 36
        static let cardX: CGFloat = 88
        static let neckEnd: CGFloat = 124
        static let width: CGFloat = 220
        static let radius: CGFloat = 28
        static let border: CGFloat = 1.2
        static let light: CGFloat = 150
        static let firstRow: CGFloat = 12
        static let row: CGFloat = 52
        static let step: CGFloat = 56
        static let margin: CGFloat = 10
        static let padding: CGFloat = 18
        static let icon: CGFloat = 22
        static let iconGap: CGFloat = 15
        /// How small it is when it starts to open.
        static let startScale: CGFloat = 0.96
    }

    /// The last row of the card of the map.
    enum ZoomControls {
        static let icon: CGFloat = 18
        static let step: CGFloat = 1.25
    }

    /// The button that brings the terminals back into view.
    enum ShowItems {
        /// From its middle to the middle of the canvas.
        static let aboveMiddle: CGFloat = 7
    }

    enum TerminalFrame {
        static let radius = Radius.frame
        static let header = Frame.header
        static let footer = Frame.footer
        /// One lower than this, from before the header grew, has no footer.
        static let heightWithFooter = Frame.minimum.height
        /// Of an agent, and of a shell.
        static let icon: CGFloat = 26
        static let shellIcon: CGFloat = 20
        static let iconX: CGFloat = 20
        static let iconGap: CGFloat = 11
        static let close: CGFloat = 18
        static let enlarge: CGFloat = 17
        /// From the middle of each button to the right edge of the frame.
        static let closeInset: CGFloat = 27
        static let enlargeInset: CGFloat = 58.5
        /// What the name has in the smallest frame. With less than this beside it, the icon that enlarges does not show.
        static let minName: CGFloat = 42
        /// Of the X of a panel.
        static let highlight = CGSize(width: 24, height: 24)
        static let highlightRadius: CGFloat = 12
        /// From the middle of the X to the tip below it, and to the right edge of the tip.
        static let tipBelowClose: CGFloat = 19
        static let tipOverhang: CGFloat = 19
        /// At less than this scale the edge of a frame is of one color.
        static let solidEdgeScale: CGFloat = 0.5
    }

    enum Footer {
        static let icon: CGFloat = 14
        static let iconX: CGFloat = 20
        /// Of the icons and of the texts.
        static let midY: CGFloat = 15
        static let textX: CGFloat = 41
        static let rightMargin: CGFloat = 20
        static let branchIconGap: CGFloat = 6
        /// At the least, between the folder and the branch.
        static let gap: CGFloat = 7
        /// Of the folder and of the branch, when there is no room for more. A shorter one shows whole.
        static let minLetters = 5
    }

    /// What is around the text, inside the edge of the frame.
    enum Terminal {
        static let margin: CGFloat = 19
        static let topMargin: CGFloat = 2
        static let lineHeight: CGFloat = 19
        /// Of a line. A scroll this close to a whole one is only off by rounding.
        static let lineSlack: CGFloat = 0.001
    }

    enum HistoryBar {
        static let width: CGFloat = 4
        /// To the right edge of the terminal, and to the header and the footer.
        static let inset: CGFloat = 6
        static let verticalInset: CGFloat = 10
        static let minHeight: CGFloat = 24
    }

    /// A terminal that takes the whole canvas, and the button that leaves it.
    enum Enlarged {
        /// To the edges of the desk.
        static let margin: CGFloat = 16
        static let exit = CGRect(x: 112, y: 17, width: 150, height: 34)
        /// In a narrow window, in the place of the project. There the terminal takes all of the desk.
        static let narrowExit = CGRect(x: 88, y: 13, width: 150, height: 34)
        /// Of the name of its area, which starts this much before the middle of the canvas.
        static let labelY: CGFloat = 22.5
        static let narrowLabelY: CGFloat = 18.5
        static let labelBeforeMiddle: CGFloat = 67
        /// At the least, after the button.
        static let labelGap: CGFloat = 12
    }

    enum Dialog {
        static let radius: CGFloat = Radius.dialog
        static let header: CGFloat = 56
        static let margin: CGFloat = 23
        static let textLines = 3
        /// For multi-line explanations and long program or folder names.
        static let explanationLines = 5
        static let programMaxUnscrolledRows = 6
        static let programListFade: CGFloat = 30
        static let programColumnGap: CGFloat = 12
        static let programScrollSlack: CGFloat = 0.5
        /// Clearance between a displaced close dialog and the terminal header or outline.
        static let targetGap: CGFloat = 8
        /// Of a path, so that it fits in the lines above.
        static let pathLetters = 90
        /// Of the name of a project with words after it, for the same reason.
        static let nameLetters = 40
        static let shadow: CGFloat = 30
        static let buttonHeight: CGFloat = 32
        static let buttonRadius: CGFloat = buttonHeight / 2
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
        static let sendWidth: CGFloat = 150
        /// Of the name of a branch in the middle of a sentence.
        static let branchLetters = 36
        /// The same, in the question that has the most to say.
        static let shortBranchLetters = 24
        static let locateBackWidth: CGFloat = 94
        static let locateWidth: CGFloat = 171
    }

    enum Update {
        static let menuOnly: CGFloat = 122
        static let automatic: CGFloat = 193
        static let endAll: CGFloat = 218
        static let discard: CGFloat = 186
        static let notesFade: CGFloat = 24
        static let visibleLines = 5
    }

    enum Loading {
        static let textWidth: CGFloat = 540
        static let margin: CGFloat = 24
        /// From the middle of the canvas to the middle of each text. The bar is in the middle.
        static let titleOffsetY: CGFloat = -36
        static let subtitleOffsetY: CGFloat = 34
        static let barWidth: CGFloat = 322
    }

    enum Notice {
        static let height: CGFloat = 52
        /// From the end of the window. The second one is for a narrow window.
        static let bottomInset: CGFloat = 34
        static let narrowBottomInset: CGFloat = 24
        /// Between the two, when a panel gets to the usual place of the notice.
        static let abovePanel: CGFloat = 8
        static let maxWidth: CGFloat = 640
        /// It comes up from this much below its place.
        static let rise: CGFloat = 8
        /// To each side of the window.
        static let margin: CGFloat = 12
        static let padding: CGFloat = 18
        static let icon: CGFloat = 19
        static let iconGap: CGFloat = 12
        /// From what it says to the action, and from there to the edge.
        static let actionGap: CGFloat = 12
        static let actionEnd: CGFloat = 9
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
        static let handleThickness: CGFloat = 2
        static let guideThickness: CGFloat = 1.5
        /// Past the frames it aligns.
        static let guideOverhang: CGFloat = 6
        static let previousPlaceDash: [CGFloat] = [5, 4]
        static let previousPlaceThickness: CGFloat = 1.5
    }

    /// A label right under what it is about.
    struct Tag {
        let height, sideMargin: CGFloat
        /// From the right edge of the area. Without it, in the middle.
        var inset: CGFloat?
        /// Below the area.
        static let distance: CGFloat = 12
        /// What stays free up to the edge of the window.
        static let windowMargin: CGFloat = 8

        /// Of what is being resized.
        static let size = Tag(height: 28, sideMargin: 13)
        /// Of what the lasso takes.
        static let count = Tag(height: 30, sideMargin: 14, inset: 17)
    }

    /// The box around the group, and the lasso. All of it is in points of the screen, at any scale.
    enum Selection {
        /// From the frames to the box.
        static let boxDistance: CGFloat = 9
        static let boxRadius: CGFloat = 32
        static let boxThickness: CGFloat = 1.5
        static let boxDash: [CGFloat] = [6, 4]
        static let handle: CGFloat = 9
        /// The side of the square that takes a press, around the middle of the point.
        static let handleTarget: CGFloat = 16
        static let lassoRadius: CGFloat = 6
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

    /// Of a wire in the new look. `Wire` has the ones in use until the wires change. In the document, as the rest of it.
    enum WireLook {
        static let thickness: CGFloat = 2.2
        /// The light along the line.
        static let halo: CGFloat = 7
        static let haloOpacity: CGFloat = 0.16
        static let dash: [CGFloat] = [2, 7]
        /// The circle where it leaves a terminal, and the ring that sets it apart from what is behind.
        static let end: CGFloat = 13
        static let endRing: CGFloat = 3
        /// The same, of the circle in the middle, with its icon.
        static let mark: CGFloat = 32
        static let markRing: CGFloat = 4
        static let markIcon: CGFloat = 18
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

    /// A group on the canvas in the new look, a capsule. `Group` has the ones in use until the groups change.
    enum GroupNode {
        static let height: CGFloat = 42
        static let padding: CGFloat = 20
        static let ring: CGFloat = 4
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
        static let height: CGFloat = 52
        /// From the end of the desk, which is as far from the end of the window as the notice.
        static let bottomInset: CGFloat = 18
        static let narrowBottomInset: CGFloat = 12
        static let padding: CGFloat = 22
        static let endPadding: CGFloat = 9
        /// From the count to the first button.
        static let countSpacing: CGFloat = 16
        static let gap: CGFloat = 6
        /// To the card of the map.
        static let mapGap: CGFloat = 12
        /// To the notice above it.
        static let noticeGap: CGFloat = 10
    }

    enum TerminalPreview {
        static let radius = Radius.frame
        static let dash: [CGFloat] = [6, 4]
        static let thickness: CGFloat = 2
        static let margin: CGFloat = 20
        /// Of what is being drawn, at the top.
        static let icon: CGFloat = 20
        static let iconY: CGFloat = 16
        static let iconGap: CGFloat = 10
        /// Below this height it says nothing at the top.
        static let minHeightForName: CGFloat = 52
        /// Of the folder and the branch, from the middle of the letters to the bottom edge.
        static let destination: CGFloat = 28
        /// To each side of the point between the two.
        static let separatorGap: CGFloat = 7
        /// Below this height, the folder would be too close to the name.
        static let minHeightForText: CGFloat = 80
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

    /// The names of the projects, at the top of the window.
    enum WorkspaceStrip {
        static let y: CGFloat = 11
        static let narrowY: CGFloat = 7
        static let height: CGFloat = 46
        static let radius: CGFloat = 23
        static let padding: CGFloat = 5
        static let gap: CGFloat = 4
        static let item: CGFloat = 36
        static let itemRadius: CGFloat = 18
        static let itemPadding: CGFloat = 16
        static let nameWidth: CGFloat = 180
        static let arrow: CGFloat = 17
        /// After the buttons of macOS.
        static let minX: CGFloat = 88
        /// At the least, before the bar of the worktrees.
        static let gapBeforeBranch: CGFloat = 12
        static let dotSide: CGFloat = 6
        /// On the button of the list.
        static let dot = CGPoint(x: 26, y: 12)
        /// Of the only one of a narrow window, which also has the arrow: from the name to it, and from it to the end.
        static let narrowArrow: CGFloat = 15
        static let narrowArrowGap: CGFloat = 9
        static let narrowArrowEnd: CGFloat = 12
    }

    enum WorkspacePanel {
        /// A low window has a smaller one.
        struct Look: Equatable, Sendable {
            let y, width, radius, padding: CGFloat
            let row: ListRow
            /// From the field to the list, and to each side of the line below the list.
            let fieldGap, dividerGap: CGFloat

            static let regular = Look(
                y: 66, width: 420, radius: 30, padding: 14, row: .project, fieldGap: 10, dividerGap: 10
            )
            static let compact = Look(
                y: 60, width: 380, radius: 26, padding: 10, row: .compact, fieldGap: 8, dividerGap: 6
            )
            static func of(_ area: CGRect) -> Look { area.height < Modal.lowWindow ? compact : regular }

            var divider: CGFloat { dividerGap * 2 + border }
            /// Everything but the list.
            var aroundList: CGFloat { padding * 2 + Field.height + fieldGap + divider + Menu.row }
            /// Of a row about a worktree.
            var worktree: CGFloat { self == .compact ? WorktreePanel.compactRowHeight : WorktreePanel.rowHeight }
            var messageHeight: CGFloat { messageTop + messageLine + messageGap + Button.smallHeight + messageBottom }
        }

        /// Under the projects at the top of the window, in the middle or, in a narrow window, beside its buttons.
        static func x(in area: CGRect, width: CGFloat) -> CGFloat {
            area.width < narrowWindow ? besideButtons : ((area.width - width) / 2).rounded()
        }

        static let narrowWindow: CGFloat = 900
        static let besideButtons: CGFloat = 88
        /// To the bottom of the window, at the least.
        static let margin: CGFloat = 12
        static let searchIcon: CGFloat = 19
        static let searchIconGap: CGFloat = 10
        static let dot: CGFloat = 8
        /// Of the title of a part of the list.
        static let sectionTitle: CGFloat = 30
        static let truncatedLine: CGFloat = 24
        /// Of what shows when the filter finds nothing.
        static let messageTop: CGFloat = 18
        static let messageLine: CGFloat = 22
        static let messageGap: CGFloat = 14
        static let messageBottom: CGFloat = 12
    }

    enum Welcome {
        static let margin: CGFloat = 16
        static let brandSize: CGFloat = 92
        static let brandRadius: CGFloat = 21
        static let pathLetters = 48

        /// What the app says of itself and, beside it, the recent projects. A low or narrow window has the smaller one.
        struct Look: Equatable, Sendable {
            let brand, titleTop, titleSize, titleLine: CGFloat
            let textTop, textSize, textLine: CGFloat
            /// Where the text beside the recent projects wraps.
            let textWidth: CGFloat
            let buttonTop, buttonHeight: CGFloat
            /// Of what is on the left, of the list and between them.
            let left, right, gap: CGFloat
            /// Of the letters of the title of the list, and from it to the first row.
            let headerSize, header: CGFloat
            let row: ListRow
            /// With more than these the list scrolls.
            let shownRows: Int
            /// From the middle of each one to the middle of the canvas.
            let firstAboveMiddle, recentAboveMiddle: CGFloat

            static let regular = Look(
                brand: 92, titleTop: 22, titleSize: 42, titleLine: 63, textTop: 6, textSize: 17, textLine: 26, textWidth: 226,
                buttonTop: 30, buttonHeight: Button.height, left: 340, right: 400, gap: 80, headerSize: 13, header: 30,
                row: .recent, shownRows: 6, firstAboveMiddle: 40, recentAboveMiddle: 12
            )
            static let compact = Look(
                brand: 72, titleTop: 14, titleSize: 32, titleLine: 48, textTop: 4, textSize: 15, textLine: 22, textWidth: 200,
                buttonTop: 22, buttonHeight: 38, left: 220, right: 316, gap: 22, headerSize: 12.5, header: 27,
                row: .compact, shownRows: 5, firstAboveMiddle: 0, recentAboveMiddle: -7
            )
            static func of(_ area: CGRect) -> Look {
                area.height < Modal.lowWindow || area.width < regular.recentWidth + margin * 2 ? compact : regular
            }

            static let firstWidth: CGFloat = 500
            var recentWidth: CGFloat { left + gap + right }

            func height(textLines: Int) -> CGFloat {
                brand + titleTop + titleLine + textTop + textLine * CGFloat(textLines) + buttonTop + buttonHeight
            }

            func listHeight(rows: Int) -> CGFloat { header + row.height * CGFloat(min(rows, shownRows)) }
        }
    }

    enum Opening {
        static let icon: CGFloat = 22
        static let titleGap: CGFloat = 12
        static let barTop: CGFloat = 17
        /// Of the bar where nothing else says its size.
        static let barWidth: CGFloat = 428
        static let barHeight: CGFloat = 4
        static let barSegmentRatio: CGFloat = 0.35
        static let cancelWidth: CGFloat = 110
    }

    enum EmptyCanvas {
        static let margin: CGFloat = 20
        static let maxWidth: CGFloat = 580
        /// From the top of the folder to the middle.
        static let aboveMiddle: CGFloat = 120
        /// From the middle to the middle of each line.
        static let title: CGFloat = 0
        static let path: CGFloat = 36
        static let hint: CGFloat = 84
        /// From the hint to what the canvas says about Git.
        static let footnoteGap: CGFloat = 29
        /// In a low window all of it is higher, and nothing has to move when a notice comes: the least from the middle to the
        /// bottom of the window.
        static let belowMiddle: CGFloat = 266
        /// Minimum clearance above the bottom bars and below the hint in short windows.
        static let aboveBottomBar: CGFloat = 16
        static let minFootnoteGap: CGFloat = 24
        static let pathLetters = 68
    }

    enum WorktreeBar {
        static let y: CGFloat = 11
        static let narrowY: CGFloat = 7
        static let height: CGFloat = 46
        /// From what it shows to the edge of the window.
        static let margin: CGFloat = 22
        static let narrowMargin: CGFloat = 18
        /// Around what it shows, it takes clicks too.
        static let padding: CGFloat = 12
        static let icon: CGFloat = 17
        static let gap: CGFloat = 6
        static let arrow: CGFloat = 16
        static let nameWidth: CGFloat = 240
        /// Of the width of a small window.
        static let nameShare: CGFloat = 0.25
    }

    enum WorktreePanel {
        /// The panel is smaller when the folder has no Git.
        struct Shape {
            let width: CGFloat

            static let regular = Shape(width: 398)
            static let noGit = Shape(width: 380)
        }

        static let topMargin: CGFloat = 62
        /// To the right of the window.
        static let margin: CGFloat = 16
        static let bottomMargin: CGFloat = 28
        static let radius: CGFloat = Radius.dialog
        static let closeSize: CGFloat = 19
        static let closeHit: CGFloat = 32
        /// Its middle is in line with the first text, and in a low window with the menu of the first row.
        static let closeTop: CGFloat = 18
        static let closeTrailing: CGFloat = 17
        /// Around the rows.
        static let listMargin: CGFloat = Menu.padding
        static let rowSpacing: CGFloat = 0
        /// The second ones are for a window with little height.
        static let rowHeight: CGFloat = 60
        static let compactRowHeight: CGFloat = 48
        static let rowRadius: CGFloat = 24
        static let compactRowRadius: CGFloat = 18
        static let rowLeading: CGFloat = 16
        static let rowTrailing: CGFloat = 16
        static let rowIcon: CGFloat = 21
        static let rowIconGap: CGFloat = 13
        static let rowTextGap: CGFloat = 3
        static let rowArrow: CGFloat = 18
        static let rowArrowGap: CGFloat = 10
        /// The button of the menu of a worktree, and its three dots.
        static let menuButton: CGFloat = 34
        static let menuButtonRadius: CGFloat = menuButton / 2
        static let menuButtonTrailing: CGFloat = 10
        static let menuButtonGap: CGFloat = 8
        static let menuDot: CGFloat = 3
        /// From the start of one dot to the start of the next.
        static let menuDotPitch: CGFloat = 6
        /// Of a name in the menu, which macOS makes as wide as its longest line.
        static let menuLetters = 40
        static let truncatedTop: CGFloat = 8
        static let truncatedHeight: CGFloat = 20
        /// To each side of the texts that take the place of the rows.
        static let messageHorizontal: CGFloat = 26
        static let textTop: CGFloat = 24
        /// The same, below the title of a card.
        static let messageTop: CGFloat = 4
        /// From what went wrong to the button.
        static let retryGap: CGFloat = 14
        static let loadingHeight: CGFloat = 80
        static let noGitGap: CGFloat = 12
        static let noGitHeight: CGFloat = 98
        static let errorHeight: CGFloat = 116
        static let fade: CGFloat = 28
    }

    enum Area {
        static let radius: CGFloat = 30
        static let border: CGFloat = 1.2
        static let activeBorder: CGFloat = 2
        /// Of the icon, above the terminals, and inside an area without them.
        static let labelX: CGFloat = 12
        static let innerLabelX: CGFloat = 20
        /// Of the line of the label, from the top of its strip, and from the top of an area without terminals.
        static let labelMiddle: CGFloat = 11.5
        static let innerLabelMiddle: CGFloat = 23.5
        static let labelIcon: CGFloat = 17
        static let labelGap: CGFloat = 7
        /// Between the name and where it came from.
        static let originGap: CGFloat = 7
        /// Between the name and the `+X  −Y` summary.
        static let diffGap: CGFloat = 15
        static let pathPadding: CGFloat = 24
        /// From the middle of an area without terminals. The second one is while the worktree is being made, with what says so
        /// between it and the mark.
        static let pathMiddle: CGFloat = -17
        static let preparingPathMiddle: CGFloat = 49
        static let statusMiddle: CGFloat = 22
        static let markMiddle: CGFloat = -19
        static let mark: CGFloat = 26
    }

    /// What the lists and the cards about worktrees have the same. The rest is in `Modal`.
    enum WorktreeCard {
        /// Over the end of a list that goes on.
        static let fade: CGFloat = 28
        /// Of what stands for something being read, and from it to what it says.
        static let working: CGFloat = 18
        static let workingGap: CGFloat = 11
        /// How much smaller than the text the name of a field is.
        static let labelCut: CGFloat = 1.5
    }

    /// The question before a worktree leaves. A long branch or folder takes more lines, and the rest goes down.
    enum Removal {
        /// In a low window. `Metrics.Modal.scaled` has the one of the others.
        static let width: CGFloat = 491
        /// From the title to the branch, from it to the folder, and from there to the text.
        static let branchTop: CGFloat = 8
        static let compactBranchTop: CGFloat = 2
        static let folderTop: CGFloat = 6
        static let textTop: CGFloat = 16
        static let compactTextTop: CGFloat = 10
        /// From one line of the text to the next.
        static let textPitch: CGFloat = 27
        static let compactTextPitch: CGFloat = 22
        /// Of the branch and of the folder, more than any window has room for.
        static let nameLines = 100
    }

    /// The files that Git ignores, in the same question, before the buttons.
    enum RemovalList {
        /// From the last line of the text to the title of the list, and from it to the list.
        static let headingTop: CGFloat = 16
        static let compactHeadingTop: CGFloat = 8
        static let listTop: CGFloat = 10
        static let compactListTop: CGFloat = 6
        static let listHeight: CGFloat = 126
        /// Where a long branch or folder takes the room in a small window.
        static let minListHeight: CGFloat = 56
        static let listBottom: CGFloat = 20
        static let compactListBottom: CGFloat = 12
        static let listRadius: CGFloat = 20
        static let fade: CGFloat = 20
        static let textInset = CGSize(width: 18, height: 12)
        /// Of a path that takes more than one line, after the first.
        static let hanging: CGFloat = 14
        static let nameSpacing: CGFloat = 6
        /// Of one press of an arrow.
        static let step: CGFloat = 20
        /// What stays in view from one page to the next.
        static let pageOverlap: CGFloat = 20
    }

    /// Of a new worktree. The Y of each thing counts from the top of the card.
    enum WorktreeForm {
        static let size = CGSize(width: 558, height: 709)
        static let x: CGFloat = 29
        static let fieldSize = CGSize(width: 500, height: 44)
        static let fieldInset: CGFloat = 18
        /// What the text field of AppKit puts before its text.
        static let fieldPadding: CGFloat = 2
        static let icon: CGFloat = 18
        /// In its field, from its left edge to the right edge of the field.
        static let iconInset: CGFloat = 33
        static let iconY: CGFloat = 13
        /// The middle of the name of the first field, its top, and from one field to the next.
        static let labelMiddle: CGFloat = 88.5
        static let fieldTop: CGFloat = 103
        static let step: CGFloat = 83
        /// From the bottom of a field to the middle of what is wrong with it, and how much that pushes the next one.
        static let problemMiddle: CGFloat = 17
        static let problemHeight: CGFloat = 24
        /// The same, for what is below the last field.
        static let helpMiddle: CGFloat = 35
        static let existingX: CGFloat = 345
        /// From the top of "Usar existente" to its field. It sits a little higher than the name of the field.
        static let existingAboveField: CGFloat = 26
        static let existingHeight: CGFloat = 18
        static let lineX: CGFloat = 26
        static let lineTop: CGFloat = 598
        static let lineToButtons: CGFloat = 38
        static let buttonsBottom: CGFloat = 31
        /// Of the files without a commit. Nothing above pushes them.
        static let filesTitleMiddle: CGFloat = 431.5
        /// The middle of the box, and how much of what surrounds it also takes the click.
        static let filesBox = CGPoint(x: 38, y: 472)
        static let filesBoxReach: CGFloat = 26
        static let filesTextX: CGFloat = 58
        static let filesTextTop: CGFloat = 461
        static let filesTextHeight: CGFloat = 22
        static let filesDetailTop: CGFloat = 487
        static let filesDetailMiddle: CGFloat = 496
        static let filesNoteMiddle: CGFloat = 528.5
        static let filesNotePitch: CGFloat = 22
        static let actionGap: CGFloat = 10
        /// How much of each empty space may go away in a window with little room, in this order. When that is not enough, what
        /// is above the line scrolls.
        static let bottomSlack: CGFloat = 13
        static let buttonsSlack: CGFloat = 24
        static let lineSlack: CGFloat = 25
        static let filesSlack: CGFloat = 40
        /// What stays in sight around whatever has the keyboard.
        static let reveal: CGFloat = 12
    }

    enum CheckBox {
        static let side: CGFloat = 16
        static let checkedSide: CGFloat = 17
        /// In a list.
        static let rowSide: CGFloat = 16
        /// As round as the one of `Choice`, which is larger.
        static let radius: CGFloat = 6
    }

    /// Of the files without a commit. The card is as tall as what it has, and the list scrolls when that is more than the window
    /// has room for.
    enum LocalFiles {
        /// In a low window. `Metrics.Modal.scaled` has the one of the others.
        static let width: CGFloat = 523
        static let x: CGFloat = 28
        /// From where the content starts to the middle of the branches, and to the list.
        static let routeMiddle: CGFloat = 27
        static let compactRouteMiddle: CGFloat = 13
        static let listTop: CGFloat = 50
        static let compactListTop: CGFloat = 30
        static let row: CGFloat = 44
        static let maxRows: CGFloat = 8
        /// Of what marks the row the arrows got to.
        static let markInset: CGFloat = 14
        static let markRadius: CGFloat = 20
        static let boxX: CGFloat = 29
        static let boxGap: CGFloat = 13
        static let rowTrailing: CGFloat = 28
        static let reasonGap: CGFloat = 12
        /// Of what takes the place of the rows, alone and with a button.
        static let messageHeight: CGFloat = 44
        static let retryHeight: CGFloat = 88
        static let messageTop: CGFloat = 8
        static let messageGap: CGFloat = 14
        /// From the list to the line, from there to the middle of "Excluídos da cópia", to the first of the texts, and between
        /// them.
        static let listToLine: CGFloat = 14
        static let lineToTitle: CGFloat = 33
        static let titleToText: CGFloat = 32
        static let textPitch: CGFloat = 28
        /// To the middle of the count, and from there to the buttons.
        static let toFooter: CGFloat = 36
        static let footerToButtons: CGFloat = 28
        /// The same, in a window with little height.
        static let compactListToLine: CGFloat = 8
        static let compactLineToTitle: CGFloat = 20
        static let compactTitleToText: CGFloat = 22
        static let compactTextPitch: CGFloat = 20
        static let compactToFooter: CGFloat = 24
        static let compactFooterToButtons: CGFloat = 20
    }

    /// Of the branches that exist. The card is as tall as what it has, as the one of the files.
    enum BranchList {
        /// In a low window. `Metrics.Modal.scaled` has the one of the others.
        static let width: CGFloat = 443
        /// To each side of the rows.
        static let listMargin: CGFloat = 12
        /// The last one is cut, so that there seems to be more.
        static let maxRows: CGFloat = 5.5
        /// Of what takes the place of the rows, alone and with a button.
        static let messageHeight: CGFloat = 50
        static let retryHeight: CGFloat = 98
        static let footerX: CGFloat = 28
        /// From the rows to the middle of where the branch is, and from there to the buttons.
        static let toFooter: CGFloat = 24
        static let footerToButtons: CGFloat = 28
        static let compactToFooter: CGFloat = 16
        static let compactFooterToButtons: CGFloat = 20
    }

    /// The card of the search. It is as tall as what it holds.
    enum SearchPanel {
        /// What a low window has smaller.
        struct Layout: Equatable, Sendable {
            let isCompact: Bool
            let width, radius, padding: CGFloat
            let field, fieldIcon: CGFloat
            /// Above the first row and below the last one.
            let listTop, listBottom: CGFloat
            let row, rowRadius, rowPadding, rowIcon, rowAgentIcon, rowIconGap: CGFloat
            /// Of the name of a row and of what is below it.
            let rowTitleLine, rowDetailLine: CGFloat
            /// Of "Itens recentes": above it, its line, and below it.
            let sectionTop, sectionLine, sectionBottom: CGFloat
            /// Of what is said when there are no rows: to the sides, above and below, and each line.
            let emptySide, emptyTop, emptyBottom, emptyTitleLine, emptyTextLine, emptyButtonTop: CGFloat
            let progressTop, progressBottom: CGFloat
            /// Of the notice about the files: above its line, and then above, along and below its text.
            let noticeGap, noticeTop, noticeLine, noticeBottom, noticeIcon: CGFloat
            /// Of the keys at the bottom. `footerSide` is also to the sides of the notice.
            let legendTop, legendLine, legendBottom, legendGap, footerSide: CGFloat
            /// How much of the end of a list that goes on fades.
            let fade: CGFloat

            var sectionHeight: CGFloat { sectionTop + sectionLine + sectionBottom }
            var noticeHeight: CGFloat { noticeGap + Metrics.border + noticeTop + noticeLine + noticeBottom }
            var legendHeight: CGFloat { legendTop + legendLine + legendBottom }
            /// Of the card without what is between the field and the notice.
            var frameHeight: CGFloat { padding * 2 + field + listTop + listBottom + legendHeight }
            /// With a title of this many lines, a text and a button.
            func emptyHeight(titleLines: Int) -> CGFloat {
                emptyTop + CGFloat(titleLines) * emptyTitleLine + SearchPanel.emptyTextGap + emptyTextLine + emptyButtonTop
                    + Button.smallHeight + emptyBottom
            }
            /// With a title, a text and the bar.
            var loadingHeight: CGFloat {
                emptyTop + emptyTitleLine + SearchPanel.emptyTextGap + emptyTextLine + progressTop + Opening.barHeight
                    + progressBottom
            }
            /// With "Itens recentes" and what to type, when nothing was opened yet.
            var hintHeight: CGFloat { sectionHeight + emptyTextLine + emptyBottom }

            static let regular = Layout(
                isCompact: false, width: 640, radius: Radius.dialog, padding: 14, field: 56, fieldIcon: 21,
                listTop: 10, listBottom: 4,
                row: 60, rowRadius: 24, rowPadding: 18, rowIcon: 22, rowAgentIcon: 24, rowIconGap: 15,
                rowTitleLine: 20, rowDetailLine: 18,
                sectionTop: 8, sectionLine: 20, sectionBottom: 6,
                emptySide: 18, emptyTop: 18, emptyBottom: 20, emptyTitleLine: 26, emptyTextLine: 22, emptyButtonTop: 16,
                progressTop: 20, progressBottom: 22,
                noticeGap: 0, noticeTop: 13, noticeLine: 21, noticeBottom: 5, noticeIcon: 17,
                legendTop: 10, legendLine: 20, legendBottom: 4, legendGap: 22, footerSide: 18, fade: 40
            )
            static let compact = Layout(
                isCompact: true, width: 560, radius: Radius.menu, padding: 10, field: 46, fieldIcon: 20,
                listTop: 8, listBottom: 2,
                row: 48, rowRadius: 20, rowPadding: 16, rowIcon: 20, rowAgentIcon: 22, rowIconGap: 13,
                rowTitleLine: 19, rowDetailLine: 16,
                sectionTop: 4, sectionLine: 19, sectionBottom: 6,
                emptySide: 16, emptyTop: 12, emptyBottom: 12, emptyTitleLine: 24, emptyTextLine: 22, emptyButtonTop: 13,
                progressTop: 14, progressBottom: 14,
                noticeGap: 4, noticeTop: 9, noticeLine: 20, noticeBottom: 3, noticeIcon: 16,
                legendTop: 8, legendLine: 19, legendBottom: 3, legendGap: 20, footerSide: 14, fade: 26
            )
        }

        /// A window lower than this has the compact card.
        static let lowWindow: CGFloat = 600
        static func layout(windowHeight: CGFloat) -> Layout { windowHeight < lowWindow ? .compact : .regular }

        /// With seven rows of the usual height. More than that scrolls.
        static let maxHeight: CGFloat = 552
        static let top: CGFloat = 126
        /// In a low window. Above it are the buttons of the window, and it keeps `bottomMargin` from them.
        static let minTop: CGFloat = 48
        static let bottomMargin: CGFloat = 12
        /// To the sides of the window.
        static let margin: CGFloat = 40
        static let fieldPadding: CGFloat = 18
        static let fieldIconGap: CGFloat = 10
        static let emptyTextGap: CGFloat = 3
        static let emptyTitleLines = 2
        static let progressRatio: CGFloat = 0.54
        static let noticeIconGap: CGFloat = 9
        /// Around "Esc  Fechar", which closes the card: what takes its click, at the least.
        static let closeHit: CGFloat = 32
        static let closePadding: CGFloat = 10
        /// The bar that shows how far down a list is.
        static let scroller: CGFloat = 4
        static let scrollerInset: CGFloat = 2
        static let scrollerMinHeight: CGFloat = 24
        static let scrollerOpacity: CGFloat = 0.5
    }

    /// The card of the map, in the corner of the desk.
    enum Map {
        static let width: CGFloat = 300
        static let radius: CGFloat = 26
        static let padding: CGFloat = 14
        /// To the right and to the bottom of the window.
        static let margin: CGFloat = 34
        static let narrowMargin: CGFloat = 24
        /// At the least, from the top of the window.
        static let topMargin: CGFloat = 80
        static let mini = CGSize(width: 272, height: 150)
        static let miniRadius: CGFloat = 16
        /// The outline of what the canvas shows.
        static let viewBorder: CGFloat = 2
        static let viewRadius: CGFloat = 10
        /// Around what the small map shows, and of each terminal in it.
        static let miniPadding: CGFloat = 12
        static let areaInset: CGFloat = 5
        static let outerMargin: CGFloat = 4
        static let terminalRadius: CGFloat = 5
        static let emptyDash: [CGFloat] = [3, 3]
        static let minTerminal = CGSize(width: 6, height: 4)
        static let minArea = CGSize(width: 12, height: 8)
        /// In the corner of the small map.
        static let closeSize: CGFloat = 18
        static let closeHit: CGFloat = 32
        static let zoomRow: CGFloat = 44
        static let zoomTop: CGFloat = 8
        static let zoomButton: CGFloat = 36
        static let zoomValue: CGFloat = 52
        /// Of each branch in the list, a capsule.
        static let row: CGFloat = 40
        static let rowPadding: CGFloat = 12
        static let rowIcon: CGFloat = 17
        static let rowIconGap: CGFloat = 10
        static let truncatedTop: CGFloat = 8
        static let truncatedHeight: CGFloat = 20
        /// Of what takes the place of the list.
        static let messageTop: CGFloat = 8
        static let messageHeight: CGFloat = 40
        static let errorHeight: CGFloat = 76
        static let retryTop: CGFloat = 14
        static let retryWidth: CGFloat = 140
    }

    /// Of a file in conflict, in the same card as `Diff`.
    enum Conflict {
        /// From the end of the lines to the middle of the instruction, and from there to the buttons.
        static let instructionTop: CGFloat = 30
        static let instructionToChoice: CGFloat = 24
        /// From the end of the lines to the button that goes back to both versions.
        static let reviewTop: CGFloat = 20
        /// The same, in a window with little height.
        static let compactInstructionTop: CGFloat = 20
        static let compactInstructionToChoice: CGFloat = 16
        static let compactReviewTop: CGFloat = 12
        /// How many lines there are room for before the file is read: the ones of one place in conflict.
        static let expectedLines = 5
    }

    /// Comparison modal for committed worktree changes.
    enum Diff {
        /// What a window with little height has less of. The Y of each thing counts from the top of the card.
        struct Shape: Sendable, Equatable {
            let branchMiddle, columnsTop: CGFloat
            /// From the columns to the buttons.
            let columnsBottom: CGFloat
            /// Between the files and what changed in one.
            let columnGap: CGFloat
            /// Inside of what changed: the middle of the path, where the lines start, and what is left below them.
            let pathMiddle, codeTop, codeBottom: CGFloat
            /// From the top of what is below the branches to the icon of a state.
            let stateTop: CGFloat

            static let regular = Shape(
                branchMiddle: 79, columnsTop: 108, columnsBottom: 20, columnGap: 18, pathMiddle: 26, codeTop: 49, codeBottom: 16,
                stateTop: 94
            )
            static let compact = Shape(
                branchMiddle: 63, columnsTop: 83, columnsBottom: 12, columnGap: 12, pathMiddle: 20, codeTop: 38, codeBottom: 12,
                stateTop: 36
            )
        }

        static let size = CGSize(width: 1000, height: 640)
        /// When there is nothing to compare, and the card is as tall as what it says.
        static let problemWidth: CGFloat = 475
        /// There, from the top of what is below the branches to its icon, and from the last line to the buttons.
        static let problemTop: CGFloat = 8
        static let problemToButtons: CGFloat = 28
        static let problemLines = 4
        static let branchHeight: CGFloat = 22
        static let branchArrow: CGFloat = 17
        /// To each side of the arrow.
        static let branchGap: CGFloat = 12
        static let summaryGap: CGFloat = 16
        static let summaryIcon: CGFloat = 17
        static let summaryIconGap: CGFloat = 7
        static let countGap: CGFloat = 5
        static let sidebarWidth: CGFloat = 240
        static let minSidebarWidth: CGFloat = 168
        static let sidebarMaxRatio: CGFloat = 0.29
        static func sidebarWidth(in width: CGFloat) -> CGFloat {
            min(sidebarWidth, max(minSidebarWidth, width * sidebarMaxRatio)).rounded()
        }
        /// Of the name of the list, in line with the path beside it.
        static let filesTitleInset: CGFloat = 16
        /// Around the rows, for the ring of the keyboard, which the list would cut.
        static let fileRing: CGFloat = 3
        static let fileRowHeight: CGFloat = 44
        static let fileRowRadius: CGFloat = fileRowHeight / 2
        static let fileRowTextInset: CGFloat = 16
        static let fileIcon: CGFloat = 17
        static let fileIconGap: CGFloat = 10
        static let truncationTop: CGFloat = 10
        static let codeRadius: CGFloat = 20
        static let codeLineHeight: CGFloat = 30
        /// To the side, of one press of an arrow.
        static let codeStep: CGFloat = 60
        static let codeTextInset: CGFloat = 20
        /// Of the sign before the text of a line, with the space after it.
        static let codeSign: CGFloat = 16
        static let noteHeight: CGFloat = 18
        /// Of a warning.
        static let noteIcon: CGFloat = 17
        static let noteIconGap: CGFloat = 9
        /// From the note to the buttons, beside it or below it.
        static let noteGap: CGFloat = 16
        static let noteAbove: CGFloat = 8
        /// In a card with less than this, the note takes a line of its own above the buttons.
        static let noteBesideWidth: CGFloat = 760
        /// With less than this, a shortened branch says nothing, and the note goes on in a second line.
        static let noteBranchWidth: CGFloat = 60
        static let stateIcon: CGFloat = 40
        static let stateIconToTitle: CGFloat = 28
        static let stateTitleHeight: CGFloat = 28
        static let stateTitleToSubtitle: CGFloat = 14
        static let stateSubtitleHeight: CGFloat = 22
        static let stateSubtitleToNote: CGFloat = 12
        static let stateSubtitleToBar: CGFloat = 40
        static let stateSubtitleToAction: CGFloat = 22
        /// The same, when there is less room: in the small card, and beside the files.
        static let smallStateIcon: CGFloat = 26
        static let smallStateIconToTitle: CGFloat = 8
        static let smallStateTitleHeight: CGFloat = 24
        static let smallStateTitleToSubtitle: CGFloat = 4
        static let stateLinePitch: CGFloat = 22
        static let progressWidth: CGFloat = 391
        /// At the most, of the button with the name of the target.
        static let actionWidth: CGFloat = 240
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
        static let regularBottomGap: CGFloat = 74
        static let narrowBottomGap: CGFloat = 66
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
        static let focusRadius: CGFloat = 6
        static let scrollStep: CGFloat = 44
    }

    /// Block layout for CLI install and remove confirmation dialogs (`cliAsk`, `cliAskAgy`, `cliRemove`).
    enum AgentDialog {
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
