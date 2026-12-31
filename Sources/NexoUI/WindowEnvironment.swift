import AppKit
import Darwin
import NexoCanvas
import NexoFeedback
import NexoProcess
import NexoProtocol
import NexoStorage

/// What the window needs from outside, and how long it waits for each thing.
@MainActor
struct WindowEnvironment {
    /// Returns a channel to the service, starting it if needed. Cancelled when the timeout expires.
    var connect: @Sendable () async throws -> Channel
    /// Where the window keeps its files.
    var base: URL
    var availableBytes: (URL) -> Int? = { folder in
        try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
    }
    var home: String
    var clipboard: any Clipboard
    /// Without a default, so that no test holds the keyboard of the real Mac.
    var secureInput: any SecureInputSystem
    var folderPicker: any FolderPicker
    var appVersion = DataStore.initialAppVersion
    var openData: @Sendable (URL, String, @Sendable () -> Void) throws -> FileHandle = {
        try DataStore(base: $0, appVersion: $1).openWindow(willCapture: $2)
    }
    var connectIfRunning: (@Sendable () async throws -> Channel)?
    /// Carries what the terminals ask each other. `nil` while nothing does, and then no wire can be made or seen.
    var wires: (@MainActor (ServiceConnection) -> any WireService)?
    /// The same for the groups.
    var groups: (@MainActor (ServiceConnection) -> any GroupService)?
    /// What the canvas shows besides the terminals.
    var elementTypes: [ElementType] = []
    /// Whether an area drawn for a terminal asks what to open in it. Without that the shell opens at once, for the tests that need a
    /// terminal and are about something else.
    var asksWhatToOpen = true
    /// How long a new shell has to write something before what opens in it is typed anyway.
    var shellSilence: Duration = .seconds(1)
    var shellClock: any Clock<Duration> = ContinuousClock()
    /// The shell of the account, by the name a terminal has while nothing else is open in it.
    var shellName: () -> String = {
        guard let shell = getpwuid(getuid())?.pointee.pw_shell, shell.pointee != 0 else { return "zsh" }
        return URL(filePath: String(cString: shell)).lastPathComponent
    }
    /// Opens an address the person clicked in a note. False when nothing took it.
    var openLink: @MainActor (URL) -> Bool = { _ in false }
    /// Reads the notes of a project away from the main actor, where the window and the terminals are. The tests may hold it.
    var readNotes: @Sendable (@escaping @Sendable () -> NotesReading) async -> NotesReading = { read in
        await Task.detached(priority: .userInitiated) { read() }.value
    }
    /// Reaches the Markdown files of the person, also away from the main actor.
    var markdownDisk = MarkdownDisk()
    /// Where a reminder also shows when the person asks for that.
    var macNotifications: any MacNotifications = NoMacNotifications()
    var revealFolder: @MainActor (String) -> Void = { folder in
        Task { await Self.reveal(folder) { Self.selectInFinder($0) } }
    }
    /// The search panel already checked this path before closing.
    var revealFile: @MainActor (String) -> Void = { path in
        Self.selectInFinder(URL(filePath: path, directoryHint: .notDirectory))
    }

    private static func selectInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Without the folder the Finder might open another in its place, so nothing opens. A disk that does not answer must not
    /// hold the window meanwhile.
    static func reveal(_ folder: String, open: (URL) -> Void) async {
        let isThere = await Task.detached { FileManager.default.fileExists(atPath: folder) }.value
        if isThere { open(URL(filePath: folder)) }
    }
    /// Asks the app to quit, as ⌘Q does.
    var quit: @MainActor () -> Void = {}
    /// Makes this the app in use.
    var activate: @MainActor () -> Void = {}
    var openingClock: any Clock<Duration> = SuspendingClock()
    var bootSession: () -> UUID = {
        var bytes = [UInt8](repeating: 0, count: 64)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0,
              let boot = UUID(uuidString: String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)) else {
            // Without a reliable identifier, never count the last opening as a crash.
            return UUID()
        }
        return boot
    }
    var timeout: Duration = .seconds(5)
    /// Before saying that a folder is being read.
    var openingDelay: Duration = .milliseconds(300)
    /// Of what goes away on its own.
    var noticeDuration: Duration = .seconds(5)
    /// The same, when it has the only way to get a note back.
    var removedNoteDuration: Duration = .seconds(10)
    var noticeClock: any Clock<Duration> = ContinuousClock()
    /// After the last key in the form of a new worktree, before the service looks at it.
    var typingPause: Duration = .milliseconds(300)
    /// Between one look at the worktrees and the next, while one of them is being made.
    var creationCheck: Duration = .seconds(2)
    /// For the answer of an integration. The service gives up at 10 minutes and says so.
    var integrationLimit: Duration = .seconds(660)
    /// To VoiceOver.
    var announce: @MainActor (String) -> Void = { text in
        Self.postAnnouncement(text, priority: .medium)
    }
    /// To VoiceOver, for errors.
    var announceError: @MainActor (String) -> Void = { text in
        Self.postAnnouncement(text, priority: .high)
    }

    private static func postAnnouncement(_ text: String, priority: NSAccessibilityPriorityLevel) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: priority.rawValue,
        ])
    }
    /// For all that is asked of a service of another version after the person agrees to end it.
    var versionSwitchTimeout: Duration = .seconds(10)
    /// What is open in a service that tells this window nothing.
    var runningShells: @Sendable (pid_t) throws(NexoError) -> [HelloResponse.Summary] = RunningShells.of
    /// macOS waits 3 s at the most when it is shutting down.
    var systemExitLimit: Duration = .milliseconds(2500)
    /// For system exit timeouts. Continuous time matches the shutdown deadline of macOS.
    var systemExitClock: any Clock<Duration> = ContinuousClock()
    /// For delayed camera layout saves.
    var cameraSaveClock: any Clock<Duration> = ContinuousClock()
    /// For the notes, which are saved a little after the person stops writing, and for the wait until a reminder.
    var noteSaveClock: any Clock<Duration> = ContinuousClock()
    var reminderClock: any Clock<Duration> = ContinuousClock()
    /// What the clock of the Mac shows, and where.
    var now: () -> Date = { Date() }
    var timeZone: () -> TimeZone = { .autoupdatingCurrent }
    /// A service that stops again this soon is not started again by itself.
    var relapse: Duration = .seconds(10)
    /// How long to wait before covering the canvas with the loading screen.
    var loadingDelay: Duration = .milliseconds(250)
    /// Maximum time to wait for snapshots after the list arrives.
    var loadingLimit: Duration = .seconds(2)
    /// While a folder is being read, how often the service has to show that it still answers, and how long it has for that.
    var silenceCheck: Duration = .seconds(1)
    var silenceLimit: Duration = .seconds(5)
    /// For both. It stops while the Mac sleeps, when the service cannot answer either.
    var silenceClock: any Clock<Duration> = SuspendingClock()
    var channel: AppChannel = .current
    /// Path to `nexo-mcp` beside this app binary.
    var mcpHelperExecutable: URL = NexoApp.mcpHelperExecutable
    /// Injected CLI runner for tests so real CLIs are never invoked.
    var agentCLIRunner: (any AgentCLIRunning)? = nil
    /// Fixed PATH directories for CLI lookup in tests.
    var agentSearchPaths: [String]? = nil
    /// Without an address it only says that it could not.
    var feedbackSender: any FeedbackSender = UnconfiguredFeedbackSender()
    /// The versions that go with a feedback.
    var feedbackOrigin = FeedbackOrigin.of(
        info: Bundle.main.infoDictionary, system: ProcessInfo.processInfo.operatingSystemVersion
    )
    /// The picture that was copied, for the feedback. `true` while the person types, when a text comes first.
    var pictureOnClipboard: @MainActor (Bool) -> IncomingPrint? = { _ in nil }
    /// For a picture to be read and drawn again. A disk that does not answer takes longer than this.
    var printLimit: Duration = .seconds(20)
}
