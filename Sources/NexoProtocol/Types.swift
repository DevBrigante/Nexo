import Foundation

/// Goes up with every change in service behavior. Without it, a new window would talk to an old service still alive.
/// The cost: a new window cannot reach the terminals of that old service, and can only offer to end it.
///
/// 3: `resize` wraps the line of the cursor instead of cutting it, so enlarging a terminal and going back keeps its text.
/// 4: the service saves the terminals and brings them back, and `list` tells how that went. Those before it keep no text.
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

/// Without a shell, a terminal that came back from the disk only shows the text it had.
public enum Situation: String, Codable, Sendable {
    case live, folderMissing, shellFailed
}

public struct TerminalState: Codable, Equatable, Sendable {
    public var id: TerminalID
    /// Zero without a shell.
    public var pid: Int32
    public var folder: String
    /// "zsh". The only name shown in the frame header.
    public var shell: String
    /// `nil` when only the shell is in use; empty when there is a program without a readable name.
    public var program: String?
    public var grid: Grid
    public var situation: Situation

    public init(
        id: TerminalID, pid: Int32, folder: String, shell: String, program: String?, grid: Grid,
        situation: Situation = .live
    ) {
        self.id = id
        self.pid = pid
        self.folder = folder
        self.shell = shell
        self.program = program
        self.grid = grid
        self.situation = situation
    }
}

/// Response to `list`: the open terminals, and how those of the last session came back from the disk.
public struct Session: Codable, Equatable, Sendable {
    public enum Previous: String, Codable, Sendable {
        case ok
        case unreadable
        /// Written by a newer Nexo. The service saves nothing over it, and the window must not save the layout either.
        case newerVersion
    }

    public var terminals: [TerminalState]
    public var previous: Previous
    /// How many did not come back because their record was damaged.
    public var lost: Int

    public init(terminals: [TerminalState], previous: Previous = .ok, lost: Int = 0) {
        self.terminals = terminals
        self.previous = previous
        self.lost = lost
    }
}

public struct RunningProgram: Codable, Equatable, Sendable {
    public var id: TerminalID
    /// `nil` when the system does not report the name.
    public var program: String?
    public var folder: String

    public init(id: TerminalID, program: String?, folder: String) {
        self.id = id
        self.program = program
        self.folder = folder
    }
}

public enum QuitResult: Codable, Equatable, Sendable {
    case ended
    /// Every program in the foreground. Nothing was ended.
    case busy([RunningProgram])
}

/// The service closes a busy terminal only when the window confirms.
public enum CloseResult: Codable, Equatable, Sendable {
    case closed
    case busy(program: String?, folder: String)
}

public enum Event: Codable, Equatable, Sendable {
    case changed(TerminalState)
    case ended(TerminalID)
    /// The list or some text could not be saved, or everything is saved again. Goes to every window.
    case storage(saved: Bool)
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
    case storageFailed
    /// The request was only good until a moment that has passed, and nothing was done.
    case tooLate
}
