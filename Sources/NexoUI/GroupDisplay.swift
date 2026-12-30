import CoreGraphics
import Foundation

/// What the canvas draws for one group: its node, and a line to each terminal. Where the lines go is up to the frames.
struct GroupDisplay: Equatable, Identifiable {
    struct Line: Equatable {
        let terminal: UUID
        /// What is in the terminal.
        let name: String
        let isOutside: Bool
        /// Something may go through it.
        let takesPart: Bool
    }

    enum Look {
        case active, paused
        /// The service does not know it, and nothing goes by until the person allows it again.
        case inactive
    }

    let id: UUID
    let name: String
    let look: Look
    /// Of the node, in the document.
    var frame: CGRect
    let lines: [Line]

    /// The terminals that the group counts.
    var count: Int { lines.count { !$0.isOutside } }

    /// After the name, in the node. Both take their room in it from the start, so that a pause does not move the node.
    static func suffixes(count: Int) -> [String] { [" · \(count)", " · Em pausa"] }
    var suffix: String { Self.suffixes(count: count)[look == .paused ? 1 : 0] }

    /// For VoiceOver.
    var spokenName: String {
        let base = "Grupo \(name), \(GroupText.count(count))"
        return switch look {
        case .active: base
        case .paused: base + ", em pausa"
        case .inactive: base + ", sem permissão"
        }
    }

    func isBlue(_ line: Line) -> Bool { look == .active && line.takesPart }
    func isDashed(_ line: Line) -> Bool { look == .inactive || !line.takesPart }

    /// Of a line from outside, which is the only one that is pressed.
    func spokenName(of line: Line) -> String {
        let ends = "\(line.name) para o grupo \(name)"
        return look == .paused ? ends + ", em pausa" : isDashed(line) ? ends + ", sem permissão" : ends
    }
}
