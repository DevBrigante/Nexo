import Foundation

/// Goes up with every change in service behavior. Without it, a new window would talk to an old service still alive.
/// The cost: a new window cannot reach the terminals of that old service, and only says so.
///
/// 3: `resize` wraps the line of the cursor instead of cutting it, so enlarging a terminal and going back keeps its text.
/// 4: each terminal belongs to a project, `detach`, `inspectFolder`, and every window is told what changes in every
/// terminal.
public let protocolVersion = 4

/// Lines kept above the screen of each terminal, in the service and in the window.
public let historyLines = 5000

public struct TerminalID: Hashable, Codable, Sendable {
    public let value: UUID

    public init(_ value: UUID = UUID()) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public struct Grid: Codable, Equatable, Sendable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    public static let columnLimits = 20...500
    public static let rowLimits = 5...300

    public var isValid: Bool {
        Self.columnLimits.contains(columns) && Self.rowLimits.contains(rows)
    }
}

public struct ColorValue: Codable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// `ColorValue(0x202124)`
    public init(_ hex: UInt32) {
        self.init(
            r: UInt8(truncatingIfNeeded: hex >> 16),
            g: UInt8(truncatingIfNeeded: hex >> 8),
            b: UInt8(truncatingIfNeeded: hex)
        )
    }
}

public struct Palette: Codable, Equatable, Sendable {
    public static let ansiColorCount = 16

    public var text: ColorValue
    public var background: ColorValue
    public var cursor: ColorValue
    public var ansi: [ColorValue]

    public init(text: ColorValue, background: ColorValue, cursor: ColorValue, ansi: [ColorValue]) {
        self.text = text
        self.background = background
        self.cursor = cursor
        self.ansi = ansi
    }

    public var isValid: Bool {
        ansi.count == Self.ansiColorCount
    }
}

public struct TerminalState: Codable, Equatable, Sendable {
    public var id: TerminalID
    /// The one it was opened in. Nothing changes it.
    public var project: UUID
    public var pid: Int32
    public var folder: String
    /// "zsh". The only name shown in the frame header.
    public var shell: String
    /// `nil` when only the shell is in use; empty when there is a program without a readable name.
    public var program: String?
    public var grid: Grid

    public init(id: TerminalID, project: UUID, pid: Int32, folder: String, shell: String, program: String?, grid: Grid) {
        self.id = id
        self.project = project
        self.pid = pid
        self.folder = folder
        self.shell = shell
        self.program = program
        self.grid = grid
    }
}

/// The service closes a busy terminal only when the window confirms.
public enum CloseResult: Codable, Equatable, Sendable {
    case closed
    case busy(program: String?, folder: String)
}

/// Sent to every window, whether it shows the terminal or not.
public enum Event: Codable, Equatable, Sendable {
    case changed(TerminalState)
    case ended(TerminalID)
}

/// Errors travel only as codes: they never carry a path, terminal text or an argument.
public enum NexoError: String, Error, Codable, Sendable {
    case unknownRequest
    case versionMismatch
    case invalidGrid
    case invalidPalette
    case invalidFolder
    case shellFailedToOpen
    case unknownTerminal
    case invalidFrame
    case invalidResponse
    case channelClosed
    case serviceUnavailable
}
