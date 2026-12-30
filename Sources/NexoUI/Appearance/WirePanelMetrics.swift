import AppKit

extension Metrics {
    /// Of the panel of a wire, which has the title and the margins of a question. The one of a group has these too, and
    /// `GroupPanel` has what is only of a group. The advances go from the top of a text to the top of what comes next.
    struct WirePanel: Equatable, Sendable {
        let modal: Modal
        let width: CGFloat
        /// Of the letters: of the names and the texts, of what explains them, and of the time of a message.
        let textSize, noteSize, timeSize: CGFloat
        /// From the title to the names of the two ends.
        let routeTop: CGFloat
        let nameAdvance, placeAdvance: CGFloat
        /// Below a divider, and below the one under the names.
        let contentTop, pageTop: CGFloat
        /// From the title to why nothing goes by, when the names are not above it.
        let pausedTop: CGFloat
        /// Of the lines that stand out, up to what explains them.
        let titleAdvance, emptyAdvance, reasonAdvance, introAdvance: CGFloat
        let companyPitch, companyAdvance: CGFloat
        let optionAdvance, optionNoteAdvance: CGFloat
        let senderAdvance, textPitch, textToNote, textToDivider, noteToDivider: CGFloat
        let footerTop, footerBottom: CGFloat
        /// Of the end of a list that goes on.
        let fade: CGFloat
        /// Of the buttons: the one that gives up, the one that stands out, the other one beside it, and the one that is alone.
        let cancelWidth, primaryWidth, besideWidth, disconnectWidth: CGFloat

        static let regular = WirePanel(
            modal: .regular, width: 474, textSize: 15, noteSize: 13.5, timeSize: 12.5, routeTop: 16, nameAdvance: 32,
            placeAdvance: 39, contentTop: 21, pageTop: 21, pausedTop: 21, titleAdvance: 26, emptyAdvance: 28, reasonAdvance: 35,
            introAdvance: 33, companyPitch: 20, companyAdvance: 41, optionAdvance: 25, optionNoteAdvance: 37, senderAdvance: 32,
            textPitch: 23, textToNote: 27, textToDivider: 35, noteToDivider: 34, footerTop: 16, footerBottom: 28, fade: 28,
            cancelWidth: 120, primaryWidth: 177, besideWidth: 133, disconnectWidth: 164
        )
        /// The whole form has to fit in the panel of the smallest window.
        static let compact = WirePanel(
            modal: .compact, width: 430, textSize: 14.5, noteSize: 13, timeSize: 12, routeTop: 10, nameAdvance: 28,
            placeAdvance: 29, contentTop: 18, pageTop: 12, pausedTop: 18, titleAdvance: 22, emptyAdvance: 24, reasonAdvance: 30,
            introAdvance: 28, companyPitch: 18, companyAdvance: 36, optionAdvance: 22, optionNoteAdvance: 33, senderAdvance: 28,
            textPitch: 20, textToNote: 24, textToDivider: 30, noteToDivider: 28, footerTop: 10, footerBottom: 20, fade: 12,
            cancelWidth: 109, primaryWidth: 161, besideWidth: 121, disconnectWidth: 149
        )

        /// A panel with less than this is short, and has the measures of a low window.
        static let shortHeight: CGFloat = 500
        static func of(isShort: Bool) -> WirePanel { isShort ? compact : regular }
        static func of(windowHeight: CGFloat) -> WirePanel { windowHeight < Modal.lowWindow ? compact : regular }

        static let arrow: CGFloat = 19
        static let arrowGap: CGFloat = 16
        /// At most, for the name of the project beside two branches that do not fit.
        static let projectWidth: CGFloat = 126
        static let boxGap: CGFloat = 10
        static let noteGap: CGFloat = 12
        static let buttonGap: CGFloat = 12
        /// Of what takes the click around the X.
        static let closeHit: CGFloat = 32
        /// Of the ring of the keyboard around a text that takes a click.
        static let linkRadius: CGFloat = 6
        /// Of the button that confirms, in the question about disconnecting.
        static let questionWidth: CGFloat = 148
        /// Of each branch, in what the person allows.
        static let branchLetters = 28

        /// Between the margins.
        var room: CGFloat { width - modal.margin * 2 }
    }

    /// What is only of the panel of a group. The rest is as in `WirePanel`.
    struct GroupPanel: Equatable, Sendable {
        /// From the title to what is below it.
        let top: CGFloat
        /// The name of the field starts higher than anything else does.
        let labelRise, labelAdvance: CGFloat
        let fieldHeight, fieldBottom: CGFloat
        let introductionGap: CGFloat
        /// Below what is said of the companies: in a new group, and in the others.
        let newCompanyGap, companyGap: CGFloat
        /// From the start of the row.
        let nameX, placeX: CGFloat
        let rowAdvance, joinRowAdvance, outsideAdvance, noteAdvance: CGFloat
        let noteGap, outsideNoteGap: CGFloat
        let linePitch: CGFloat
        let countAdvance, statusAdvance: CGFloat
        /// From one of the two ways to what explains it, and from there to the other one.
        let wayAdvance, wayNoteAdvance: CGFloat
        let routeAdvance: CGFloat
        /// From one line about what came of a message to the next.
        let receiptAdvance: CGFloat
        /// From a divider to how another terminal comes in.
        let hintTop: CGFloat
        /// Of the buttons that are only of a group.
        let joinWidth, narrowWidth, pausedWidth, besideWidth: CGFloat

        static let regular = GroupPanel(
            top: 16, labelRise: 11, labelAdvance: 23, fieldHeight: 44, fieldBottom: 17, introductionGap: 4, newCompanyGap: 18,
            companyGap: 17, nameX: 32, placeX: 175, rowAdvance: 38, joinRowAdvance: 37, outsideAdvance: 27, noteAdvance: 37,
            noteGap: 12, outsideNoteGap: 17, linePitch: 23, countAdvance: 30, statusAdvance: 30, wayAdvance: 25,
            wayNoteAdvance: 41, routeAdvance: 39, receiptAdvance: 25, hintTop: 15, joinWidth: 154, narrowWidth: 107,
            pausedWidth: 138, besideWidth: 122
        )
        static let compact = GroupPanel(
            top: 18, labelRise: 10, labelAdvance: 23, fieldHeight: 36, fieldBottom: 15, introductionGap: 4, newCompanyGap: 16,
            companyGap: 14, nameX: 30, placeX: 160, rowAdvance: 34, joinRowAdvance: 32, outsideAdvance: 24, noteAdvance: 32,
            noteGap: 10, outsideNoteGap: 15, linePitch: 20, countAdvance: 26, statusAdvance: 26, wayAdvance: 22,
            wayNoteAdvance: 28, routeAdvance: 34, receiptAdvance: 22, hintTop: 13, joinWidth: 140, narrowWidth: 97,
            pausedWidth: 120, besideWidth: 110
        )
        static func of(isShort: Bool) -> GroupPanel { isShort ? compact : regular }

        static let icon: CGFloat = 24
        /// After the last row, and with a divider next.
        static let listBottom: CGFloat = 4
        static let listCut: CGFloat = 5
        /// Of what a press takes, around "Tirar" and around "Confirmar".
        static let removeHeight: CGFloat = 34
        static let confirmHeight: CGFloat = 30
        static let actionMargin: CGFloat = 8
        static let actionGap: CGFloat = 12
        /// Of the name of a group, in the title of a question.
        static let titleLetters = 24
    }
}

@MainActor
extension Metrics.WirePanel {
    /// Of both ends of a wire, and of who said what in its conversation.
    var agentFont: NSFont { Fonts.inter(textSize, weight: 600) }
    var textFont: NSFont { Fonts.inter(textSize, weight: 400) }
    var placeFont: NSFont { Fonts.inter(noteSize, weight: 400) }
    var noteFont: NSFont { Fonts.inter(noteSize, weight: 400) }
    /// Of a text that takes a click.
    var linkFont: NSFont { Fonts.inter(noteSize, weight: 600) }
    var timeFont: NSFont { Fonts.inter(timeSize, weight: 400) }
}
