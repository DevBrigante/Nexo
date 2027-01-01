import AppKit
import NexoProtocol

extension Metrics {
    /// Of a chat, with the window to itself or in a piece of the canvas.
    enum Chat {
        /// A piece narrower or lower than this has the compact measures.
        static let compactWidth: CGFloat = 580
        static let compactHeight: CGFloat = 480

        /// What changes with the room there is.
        struct Layout: Equatable {
            let isCompact: Bool
            /// From the edge to the text, at the least.
            let side: CGFloat
            let top: CGFloat
            let gap: CGFloat
            let textSize: CGFloat
            let textPitch: CGFloat
            /// Around the field.
            let fieldSide: CGFloat, fieldTop: CGFloat, fieldBottom: CGFloat
        }

        static let wide = Layout(
            isCompact: false, side: 30, top: 36, gap: 18, textSize: 16, textPitch: 25, fieldSide: 24, fieldTop: 14, fieldBottom: 20
        )
        static let compact = Layout(
            isCompact: true, side: 16, top: 14, gap: 12, textSize: 15.5, textPitch: 24, fieldSide: 12, fieldTop: 10, fieldBottom: 12
        )

        static func layout(_ size: CGSize) -> Layout {
            size.width < compactWidth || size.height < compactHeight ? compact : wide
        }

        /// Of the field, which is a little wider than the text above it.
        static let column: CGFloat = 720
        static let columnInset: CGFloat = 6
        /// Rows that are ready beyond what shows, so that a scroll finds them there.
        static let overscan: CGFloat = 400
        /// Before a row is measured.
        static let rowGuess: CGFloat = 60
        /// Letters in a line, for the first guess of the height of a text.
        static let lettersPerLine: CGFloat = 80
        static let endMargin: CGFloat = 4
        /// Below a last message that can be edited, so that the button is whole.
        static var editRoom: CGFloat { max(endMargin, Metrics.Button.smallHeight - Bubble.editOverlap) }

        enum Bubble {
            static let share: CGFloat = 0.88
            static let paddingX: CGFloat = 17, paddingY: CGFloat = 10
            static let radius: CGFloat = 20
            static let gap: CGFloat = 10
            /// How far the button to edit goes over the end of the message, so that it pushes nothing.
            static let editOverlap: CGFloat = 8
            static let noteGap: CGFloat = 6
        }

        enum Activity {
            static let height: CGFloat = 24
            static let icon: CGFloat = 18
            static let gap: CGFloat = 10
            static let buttonGap: CGFloat = 12
            static let pitch: CGFloat = 21
            /// Of what the agent thinks: the line at its left, and the text after it.
            static let thinkingLine: CGFloat = 2
            static let thinkingX: CGFloat = 8
            static let thinkingText: CGFloat = 38
            static let thinkingPitch: CGFloat = 23
        }

        enum Change {
            static let height: CGFloat = 40
            static let paddingX: CGFloat = 15
            static let radius: CGFloat = 20
            static let icon: CGFloat = 18
            static let gap: CGFloat = 10
        }

        enum Code {
            static let radius: CGFloat = 20
            static let paddingX: CGFloat = 20, paddingY: CGFloat = 12
            static let header: CGFloat = 26
            static let pitch: CGFloat = 19
            static let button: CGFloat = 28, buttonIcon: CGFloat = 17
            /// From the last line to what says that there are more.
            static let moreGap: CGFloat = 8
        }

        enum Work {
            static let height: CGFloat = 34
            static let inset: CGFloat = 12
            static let icon: CGFloat = 18
            static let gap: CGFloat = 10, buttonGap: CGFloat = 8
            /// To the field.
            static let below: CGFloat = 10
            static let radius: CGFloat = 24
            static let cardX: CGFloat = 18, cardY: CGFloat = 14
            static let item: CGFloat = 24, itemIcon: CGFloat = 17, itemGap: CGFloat = 22, itemsTop: CGFloat = 8
            static let itemsX: CGFloat = 28
            /// Of the list of what is awaited. The rest is a number.
            static let itemRows = 3
            /// The dots of the circle take a whole turn in this.
            static let turn: CFTimeInterval = 1.6
            /// Of the clock that counts the seconds.
            static let tolerance: TimeInterval = 0.2
        }

        enum Notice {
            static let radius: CGFloat = 24
            static let leading: CGFloat = 18, trailing: CGFloat = 14, paddingY: CGFloat = 14
            static let icon: CGFloat = 22
            static let gap: CGFloat = 14, buttonGap: CGFloat = 8, rowGap: CGFloat = 12
            static let detailOpacity: CGFloat = 0.85
            static let lineGap: CGFloat = 2
            static let linePitch: CGFloat = 20
        }

        enum Empty {
            static let gap: CGFloat = 6
        }

        enum Request {
            static let radius: CGFloat = 24
            static let leading: CGFloat = 18, top: CGFloat = 14, bottom: CGFloat = 16
            static let header: CGFloat = 34
            static let icon: CGFloat = 18, iconGap: CGFloat = 10
            static let boxRadius: CGFloat = 20
            static let boxGap: CGFloat = 12, boxX: CGFloat = 16, boxY: CGFloat = 11
            static let pitch: CGFloat = 19
            static let footerGap: CGFloat = 12, rowGap: CGFloat = 10, buttonGap: CGFloat = 8
            static let placeIcon: CGFloat = 15, placeGap: CGFloat = 7
            static let note: CGFloat = 10
            static let moreRow: CGFloat = 46
            static let line: CGFloat = 1
            static let titlePitch: CGFloat = 21, notePitch: CGFloat = 18
            /// Around the request when a scroll goes to it.
            static let scrollMargin: CGFloat = 12
        }

        enum Field {
            static let radius: CGFloat = 22
            static let leading: CGFloat = 17, trailing: CGFloat = 10, top: CGFloat = 13, bottom: CGFloat = 10
            static let pitch: CGFloat = 23
            /// With a mention in the text.
            static let chipPitch: CGFloat = 30
            static let toolsGap: CGFloat = 14
            static let tools: CGFloat = 36
            static let toolGap: CGFloat = 10
            /// The text grows up to this part of the height of the chat, and then scrolls.
            static let share: CGFloat = 0.4
            static let leastLines: CGFloat = 1
            static let clip: CGFloat = 32, clipIcon: CGFloat = 19
            static let problemGap: CGFloat = 8, problemIcon: CGFloat = 16, problemPitch: CGFloat = 20
            static let attachmentsGap: CGFloat = 12
            /// The cards of the attachments start before the text does.
            static let attachmentsOutset: CGFloat = 5
            /// How many rows of them show before they scroll.
            static let attachmentRows: CGFloat = 2
            static let sendIcon: CGFloat = 18
        }

        enum Pill {
            static let height: CGFloat = 32
            static let leading: CGFloat = 8, trailing: CGFloat = 10
            static let gap: CGFloat = 7
            static let art: CGFloat = 18, chevron: CGFloat = 14, icon: CGFloat = 15
            static let badge: CGFloat = 18, badgeX: CGFloat = 5, badgeRadius: CGFloat = 6
            /// Below this only the icon stays.
            static let least: CGFloat = 90
        }

        enum Ring {
            static let side: CGFloat = 20
            static let line: CGFloat = 2.5
            /// What takes the click.
            static let area: CGFloat = 28
            /// Where the CLI compacts by itself, across the line.
            static let mark: CGFloat = 1.5
        }

        /// What the ring opens, above the field.
        enum ContextCard {
            static let width: CGFloat = 376
            static let radius: CGFloat = 26
            static let above: CGFloat = 8
            static let paddingX: CGFloat = 20, paddingY: CGFloat = 18
            static let amountGap: CGFloat = 2, barGap: CGFloat = 14, textGap: CGFloat = 13, buttonGap: CGFloat = 14, noteGap: CGFloat = 8
            static let bar: CGFloat = 8, barRadius: CGFloat = 4
            static let mark: CGFloat = 2, markHeight: CGFloat = 16, markRadius: CGFloat = 1
            static let pitch: CGFloat = 20
        }

        /// The top of the window, while a chat has all of it.
        enum Page {
            /// After the desk that is free starts.
            static let leading: CGFloat = 24
            static let art: CGFloat = 24, narrowArt: CGFloat = 22
            static let artGap: CGFloat = 11, narrowGap: CGFloat = 12
            static let button: CGFloat = 34, buttonGap: CGFloat = 4
            static let canvasIcon: CGFloat = 19, moreIcon: CGFloat = 20, backIcon: CGFloat = 18
            /// From the end of the last icon to the edge of the window, where the branch is.
            static let trailing: CGFloat = 190
            static let margin: CGFloat = 22, narrowMargin: CGFloat = 18
            /// After the buttons of macOS.
            static let backX: CGFloat = 86
            static let branchIcon: CGFloat = 17, branchGap: CGFloat = 6
            /// Between the title and what comes at the end.
            static let titleGap: CGFloat = 16
            /// A notice stays this far above the field.
            static let noticeGap: CGFloat = 12
        }

        /// Between what was said before the context was made smaller, and after.
        enum Divider {
            static let height: CGFloat = 20
            static let gap: CGFloat = 12, iconGap: CGFloat = 7
            static let icon: CGFloat = 15
        }

        /// Of the message that waits, above the text of the field.
        enum Waiting {
            static let gap: CGFloat = 9
            static let icon: CGFloat = 16
        }

        enum Attachment {
            static let height: CGFloat = 60
            static let padding: CGFloat = 9, trailing: CGFloat = 16
            static let radius: CGFloat = 20
            static let tile: CGFloat = 42, tileRadius: CGFloat = 14, icon: CGFloat = 21
            static let gap: CGFloat = 12, spacing: CGFloat = 10
            static let close: CGFloat = 28, closeIcon: CGFloat = 16
            static let maxText: CGFloat = 200
            static let nameY: CGFloat = 20, detailY: CGFloat = 40
        }

        enum Chip {
            static let height: CGFloat = 26
            static let maxWidth: CGFloat = 230
            static let leading: CGFloat = 6, trailing: CGFloat = 11
            static let radius: CGFloat = 13
            static let icon: CGFloat = 18, gap: CGFloat = 6
        }

        /// Above the field, with the chats and files of an `@`.
        enum Mentions {
            static let width: CGFloat = 460
            static let radius: CGFloat = 32
            static let padding: CGFloat = 10
            static let header: CGFloat = 28, headerX: CGFloat = 14
            static let chat: CGFloat = 52, chatRadius: CGFloat = 24, chatArt: CGFloat = 22
            static let file: CGFloat = 42, fileRadius: CGFloat = 21, fileIcon: CGFloat = 18
            static let rowLeading: CGFloat = 14, rowTrailing: CGFloat = 16, gap: CGFloat = 12
            static let nameY: CGFloat = 17, placeY: CGFloat = 36
            static let footer: CGFloat = 34, footerGap: CGFloat = 4
            static let empty: CGFloat = 66
            static let looking: CGFloat = 42
            static let child: CGFloat = 13
            /// To the field.
            static let above: CGFloat = 8
        }

        enum Models {
            static let radius: CGFloat = 26
            static let above: CGFloat = 8

            struct Layout: Equatable {
                let height, rail, cell, art, star: CGFloat
                let list, padding, search, header, row: CGFloat
                let notice: CGFloat
                /// At the right, or below the list.
                let reasoning: CGFloat
                let isBelow: Bool
            }

            static let wide = Layout(
                height: 372, rail: 64, cell: 44, art: 22, star: 19, list: 348, padding: 10, search: 38, header: 34, row: 40, notice: 54,
                reasoning: 180, isBelow: false
            )
            static let compact = Layout(
                height: 304, rail: 54, cell: 35, art: 19, star: 17, list: 414, padding: 7, search: 32, header: 28, row: 32, notice: 44,
                reasoning: 44, isBelow: true
            )

            static let cellGap: CGFloat = 6, cellRadius: CGFloat = 14
            static let divider: CGFloat = 28
            static let add: CGFloat = 38, addIcon: CGFloat = 18
            static let badge: CGFloat = 14, badgeX: CGFloat = 3, badgeRadius: CGFloat = 5, badgeInset: CGFloat = 2
            static let searchIcon: CGFloat = 16, searchX: CGFloat = 12
            static let rowRadius: CGFloat = 14, rowX: CGFloat = 12, rowGap: CGFloat = 9
            static let fast: CGFloat = 15, check: CGFloat = 15, favorite: CGFloat = 14, favoriteArea: CGFloat = 28
            static let keyCap: CGFloat = 22, keyCapX: CGFloat = 6, keyCapRadius: CGFloat = 7
            static let noticeRadius: CGFloat = 14, noticeX: CGFloat = 12, noticePitch: CGFloat = 17
            static let levelTitle: CGFloat = 22
            static let level: CGFloat = 40, levelRadius: CGFloat = 16
            static let strip: CGFloat = 30, stripGap: CGFloat = 3
            static let emptyGap: CGFloat = 4
            static let least: CGFloat = 200
        }

        enum Permissions {
            static let width: CGFloat = 372
            static let radius: CGFloat = 26
            static let padding: CGFloat = 16
            static let above: CGFloat = 8
            static let title: CGFloat = 20
            static let segments: CGFloat = 42, segmentsInset: CGFloat = 3, segmentRadius: CGFloat = 17, segmentIcon: CGFloat = 15
            static let segmentGap: CGFloat = 6
            static let gap: CGFloat = 12, textGap: CGFloat = 4
            static let textPitch: CGFloat = 20
            static let warningX: CGFloat = 12, warningY: CGFloat = 10, warningRadius: CGFloat = 16
            static let warningIcon: CGFloat = 16, warningGap: CGFloat = 9, warningPitch: CGFloat = 19
            static let footer: CGFloat = 34
            static let link: CGFloat = 14
        }
    }
}

extension Fonts {
    static func chatText(_ layout: Metrics.Chat.Layout) -> NSFont { inter(layout.textSize, weight: 400) }
    static func chatChip(_ layout: Metrics.Chat.Layout) -> NSFont { inter(layout.textSize, weight: 500) }
    static var chatThinking: NSFont { inter(15, weight: 400) }
    static var chatActivity: NSFont { inter(14.5, weight: 400) }
    static var chatActivityStrong: NSFont { inter(14.5, weight: 500) }
    static var chatChange: NSFont { inter(15, weight: 500) }
    static var chatCount: NSFont { mono(13) }
    static var chatCode: NSFont { mono(13.5) }
    static var chatCodeTitle: NSFont { mono(13) }
    static var chatField: NSFont { inter(15, weight: 400) }
    static var chatFieldChip: NSFont { inter(15, weight: 500) }
    static var chatEmpty: NSFont { inter(20, weight: 600) }
    static func chatTitle(isNarrow: Bool) -> NSFont { inter(isNarrow ? 15 : 17, weight: 600) }
    static var chatPill: NSFont { inter(13.5, weight: 500) }
    static var chatPillStrong: NSFont { inter(13.5, weight: 600) }
    static var chatPillBadge: NSFont { inter(10.5, weight: 600) }
    static var chatRailBadge: NSFont { inter(9, weight: 700) }
    static var chatMenuText: NSFont { inter(13.5, weight: 400) }
    static var chatStrip: NSFont { inter(12.5, weight: 500) }
    static func chatMenuNotice(isCompact: Bool) -> NSFont { inter(isCompact ? 12 : 13, weight: 400) }
}

/// What only a chat is painted with.
struct ChatLook {
    let tokens: Tokens

    init(_ theme: Theme) { tokens = .of(theme) }

    /// Of what the person says, the same in both themes.
    static let bubble = Surface(
        fill: .linear(SurfaceGradient(100, ColorValue(0x1C3FBE), ColorValue(0x2A5CF0))),
        edge: Surface.Edge(
            gradient: SurfaceGradient(100, [(AlphaColor(0xFFFFFF, 0.14), 0), (AlphaColor(0xAAD2FF, 0.8), 1)]), width: 1
        )
    )
    static let bubbleText = ColorValue(0xFFFFFF)
    static let bubbleChip = AlphaColor(0x060C30, 0.38)
    static let bubbleSelection = AlphaColor(0xFFFFFF, 0.3)

    /// Behind the total access, and behind what warns inside a menu.
    var warningFill: AlphaColor { AlphaColor(color: tokens.warning, alpha: tokens.theme == .light ? 0.09 : 0.13) }
    var warningEdge: AlphaColor { AlphaColor(color: tokens.warning, alpha: tokens.theme == .light ? 0.28 : 0.34) }

    var warning: Surface {
        Surface(
            fill: .solid(warningFill),
            edge: Surface.Edge(gradient: SurfaceGradient(180, [(warningEdge, 0), (warningEdge, 1)]), width: 1)
        )
    }

    var chip: AlphaColor { tokens.theme == .light ? AlphaColor(0x2346A0, 0.065) : AlphaColor(0xFFFFFF, 0.06) }

    func fileColor(_ kind: ChatAttachedFile.Kind) -> ColorValue {
        switch kind {
        case .pdf: tokens.error
        case .model, .audio: tokens.warning
        case .image, .code, .video, .other: tokens.blue
        }
    }

    func statusColor(_ status: ChatMentionCandidate.Status) -> ColorValue {
        switch status {
        case .waitsForPerson: tokens.warning
        case .working: tokens.progress
        case .done: tokens.success
        case .failed: tokens.error
        case .quiet: tokens.secondary
        }
    }

    func contextColor(_ level: ChatContextState.Level) -> ColorValue {
        switch level {
        case .normal: tokens.secondary
        case .warning: tokens.warning
        case .full: tokens.error
        }
    }
}
