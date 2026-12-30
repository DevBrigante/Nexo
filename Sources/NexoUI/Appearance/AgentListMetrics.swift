import AppKit

extension Metrics {
    /// Of the panel with the agents of this Mac, which has the title and the margins of a question.
    struct AgentList: Equatable, Sendable {
        let modal: Modal
        let width: CGFloat
        /// Of the letters.
        let textSize, nameSize: CGFloat
        /// From one line of a text to the next, and from one thing the agent can do to the next.
        let line, row: CGFloat
        /// From the title to the text below it, and from that to the first divider.
        let introTop, introGap: CGFloat
        /// From a divider to the name, and from the last row to the next divider.
        let rowTop, rowEnd: CGFloat
        /// From the name of the agent to what is below it.
        let name: CGFloat
        let iconGap: CGFloat
        /// After a note, and the height of an action of its own line.
        let noteGap, action: CGFloat
        /// Of the text about there being no agent.
        let emptyLine, emptyGap: CGFloat
        /// Below the last row, besides `rowEnd`.
        let bottom: CGFloat
        /// Of the end of a list that goes on.
        let fade: CGFloat

        static let regular = AgentList(
            modal: .regular, width: 474, textSize: 13.5, nameSize: 15, line: 20.5, row: 25, introTop: 13, introGap: 16.5,
            rowTop: 19, rowEnd: 12, name: 30, iconGap: 8, noteGap: 4.5, action: 32, emptyLine: 22, emptyGap: 12, bottom: 15, fade: 46
        )
        static let compact = AgentList(
            modal: .compact, width: 430, textSize: 13, nameSize: 14.5, line: 18, row: 22, introTop: 15, introGap: 15,
            rowTop: 16, rowEnd: 11, name: 26, iconGap: 6, noteGap: 4, action: 28, emptyLine: 20, emptyGap: 10, bottom: 15, fade: 40
        )
        static func of(windowHeight: CGFloat) -> AgentList { windowHeight < Modal.lowWindow ? compact : regular }

        static let maxHeight: CGFloat = 711
        static let icon: CGFloat = 24
        static let statusGap: CGFloat = 14
        static let closeHit: CGFloat = 32
        static let errorLines = 2

        /// Where the names and what is below them start.
        var textX: CGFloat { modal.margin + Self.icon + iconGap }
        /// Below everything, and with nothing to show.
        var end: CGFloat { rowEnd + bottom }
    }
}

@MainActor
extension Metrics.AgentList {
    var textFont: NSFont { Fonts.inter(textSize, weight: 400) }
    var actionFont: NSFont { Fonts.inter(textSize, weight: 600) }
    var nameFont: NSFont { Fonts.inter(nameSize, weight: 600) }

    /// Of what the panel shows, all of it.
    func height(of rows: [AgentRowPresentation], isDiscovering: Bool) -> CGFloat {
        let room = width - modal.margin * 2
        guard !rows.isEmpty || isDiscovering else {
            let title = lines(AgentConnectionPanelModel.noAgents, modal.strongFont, room)
            let text = lines(AgentConnectionPanelModel.howToInstall, modal.textFont, room)
            return modal.header + introTop + title * emptyLine + emptyGap + text * emptyLine + end
        }
        let intro = lines(AgentConnectionPanelModel.intro, textFont, room) * line + introGap
        let list = rows.isEmpty ? Metrics.border + rowTop + line + rowEnd : rows.reduce(0) { $0 + height(of: $1) }
        return (modal.header + introTop + intro + list + bottom).rounded(.up)
    }

    /// From its divider to the next one.
    private func height(of row: AgentRowPresentation) -> CGFloat {
        let room = width - textX - modal.margin
        var height = Metrics.border + rowTop + name + CGFloat(row.capabilities.count) * self.row + rowEnd
        if let note = row.noteText {
            height += lines(note, textFont, room) * line + noteGap
            if let error = row.cliErrorSuffix { height += min(lines(error, textFont, room), CGFloat(Self.errorLines)) * line }
        }
        if row.secondaryAction != nil { height += action }
        return height
    }

    private func lines(_ text: String, _ font: NSFont, _ width: CGFloat) -> CGFloat {
        CGFloat(TextLabel(text, font: font, color: .clear, lines: .max).lineCount(forWidth: width))
    }
}
