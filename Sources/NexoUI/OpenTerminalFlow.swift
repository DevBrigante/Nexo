import Foundation
import NexoCanvas
import NexoProtocol

/// What the person wants in a terminal they have just drawn.
struct TerminalOpening: Equatable {
    /// `nil` follows what is open in it.
    var title: String?
    /// `nil` is the look of Nexo.
    var style: TerminalAppearance?
    /// Goes into the shell once, as if typed. It is never saved.
    var input: Data?
}

/// Asks what opens in a new terminal, or does what the person said to always do. The same for all the projects.
@MainActor
final class OpenTerminalFlow {
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private lazy var file = TerminalPresetFile(base: environment().base)
    /// What opens without a question. `nil` is to ask.
    private(set) lazy var preset = file.read()
    /// How the home folder is written: as macOS gives it, and as it is on the disk.
    private lazy var homeComponentPaths = [environment().home, FolderIdentity.withoutLinks(environment().home)]
        .map { Self.components(of: $0) }
    /// The home folder and each of its direct ancestors, as the disk knows them.
    private lazy var homeAndAncestors: [String] = {
        var seen: Set<String> = []
        var result: [String] = []
        for root in [environment().home, FolderIdentity.withoutLinks(environment().home)] {
            var current = Self.normalize(root)
            while seen.insert(current).inserted {
                result.append(current)
                if current == "/" { break }
                current = Self.normalize(URL(filePath: current).deletingLastPathComponent().path)
            }
        }
        return result
    }()
    /// Folders written in another way that lead to the home folder or one of its ancestors. See `lookForHome`.
    private var linksToHome: Set<String> = []

    init(canvasView: CanvasView, questions: QuestionBoard, notices: NoticeBoard, environment: @escaping () -> WindowEnvironment) {
        self.canvasView = canvasView
        self.questions = questions
        self.notices = notices
        self.environment = environment
    }

    /// Whether an agent there would reach everything the person has: the home folder itself or any direct ancestor (e.g. `/`).
    func isHome(_ folder: String) -> Bool {
        guard folder.hasPrefix("/") else { return false }
        let target = Self.components(of: folder)
        guard !target.isEmpty else { return false }
        return homeComponentPaths.contains { $0.starts(with: target) } || linksToHome.contains(folder)
    }

    /// Leading and trailing slashes do not make a different folder on macOS.
    private static func normalize(_ folder: String) -> String {
        var path = "/" + folder.drop { $0 == "/" }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Resolved path components so `/tmp/user` matches `/tmp/user/` and `/tmp`, while never matching a sibling like `/tmp/user2`.
    private static func components(of folder: String) -> [String] {
        URL(filePath: normalize(folder)).standardizedFileURL.pathComponents
    }

    /// For the next question about this folder: it may lead to the home one through a link, and only the disk can tell.
    func lookForHome(_ folder: String) {
        guard !folder.isEmpty, !isHome(folder) else { return }
        Task { await leadsHome(folder) }
    }

    /// Also when the disk does not answer: what is not known gets the question with home protection enabled.
    @discardableResult
    private func leadsHome(_ folder: String) async -> Bool {
        let environment = environment(), targets = homeAndAncestors
        let places = await ServiceConnection.race(environment.silenceLimit, environment.silenceClock) {
            await FolderIdentity.places(of: folder, in: targets)
        }
        guard let places else { return true }
        if places.isEmpty { linksToHome.remove(folder) } else { linksToHome.insert(folder) }
        return !places.isEmpty
    }

    /// `onAnswer` gets `nil` when the person gave up. `asking` is for a question even when there is a preset. In the home folder
    /// (or any ancestor / symlink leading there) no agent opens by itself, wherever the canvas is from: only the shell goes without
    /// the question. `isWanted` tells whether whoever asks is still on the screen.
    func open(
        in path: String, asking: Bool, isWanted: @escaping () -> Bool = { true }, onAnswer: @escaping (TerminalOpening?) -> Void
    ) {
        guard environment().asksWhatToOpen else { return onAnswer(TerminalOpening()) }
        if !asking, preset == .shell { return open(.shell, onAnswer) }
        if isHome(path) { return ask(in: path, isHome: true, onAnswer: onAnswer) }
        Task {
            let reachesHome = await leadsHome(path)
            guard isWanted() else { return onAnswer(nil) }
            if !asking, let preset, !reachesHome {
                open(preset, onAnswer)
            } else {
                ask(in: path, isHome: reachesHome, onAnswer: onAnswer)
            }
        }
    }

    private func open(_ preset: TerminalPreset, _ onAnswer: (TerminalOpening?) -> Void) {
        // The command comes from the code, and never from the file.
        onAnswer(TerminalOpening(input: try? TerminalCommand.input(preset.command)))
        tell(.opensAlways(preset))
    }

    private func ask(in path: String, isHome: Bool, onAnswer: @escaping (TerminalOpening?) -> Void) {
        let environment = environment()
        var answer: OpenTerminalDialog.Answer?
        weak var shown: OpenTerminalDialog?
        let dialog = OpenTerminalDialog(
            saved: preset, folder: CleanName.withoutControls(TerminalFrameView.abbreviate(path, home: environment.home)),
            isHome: isHome, shellName: environment.shellName(), clipboard: environment.clipboard,
            theme: canvasView.theme
        ) { [weak questions] in
            answer = $0
            questions?.answer(0, from: shown)
        }
        dialog.announce = { environment.announceError($0) }
        dialog.announceWarning = { environment.announce($0) }
        shown = dialog
        // Whatever takes the question away without an answer gives up the area too.
        questions.ask(dialog) { [weak self] _ in
            onAnswer(answer?.opening)
            if let answer { self?.remember(answer.later) }
        }
    }

    private func remember(_ later: OpenTerminalDialog.Later) {
        switch later {
        case .asBefore: break
        case .ask:
            if let preset, !forget() { tell(.stillOpens(preset)) }
        case .always(let chosen):
            guard chosen != preset else { return }
            dismiss()
            if file.write(chosen) {
                preset = chosen
                tell(.opensAlways(chosen))
            } else {
                tell(.presetNotSaved)
            }
        }
    }

    /// Whether every drawing asks, as the menu shows it.
    var asksAlways: Bool { preset == nil }

    /// The person took it back, in the notice or in the menu: the next drawing asks. While the choice is still on the disk it is still
    /// what opens, and they hear that.
    func askAgain() {
        guard let preset else { return }
        tell(forget() ? .asksWhatToOpen : .stillOpens(preset))
    }

    /// False when the disk did not let go of it, and then nothing changes.
    private func forget() -> Bool {
        dismiss()
        guard file.write(nil) else { return false }
        preset = nil
        return true
    }

    private func dismiss() {
        notices.dismiss {
            switch $0 {
            case .opensAlways, .stillOpens, .asksWhatToOpen: true
            default: false
            }
        }
    }

    /// A note that the person can still take back keeps its place, and this waits for it.
    private func tell(_ notice: CanvasNotice) { notices.notifyInTurn(notice, asked: nil) }
}
