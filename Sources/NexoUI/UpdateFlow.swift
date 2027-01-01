import Foundation
import NexoProtocol
import NexoUpdate

/// What would be lost, across all projects. An edit in the same place also invalidates consent.
struct UpdateLoss: Equatable {
    struct Conflict: Equatable {
        let project: UUID
        let branch: String
        let choices: [Data: ConflictChoice.Side]
    }

    var programs: [RunningProgram] = []
    var chats: [RunningChat] = []
    var conflicts: [Conflict] = []
    var isEmpty: Bool { programs.isEmpty && chats.isEmpty && conflicts.isEmpty }

    /// A chat that only changed its title, or that asks something by now, is still the one of the question.
    static func == (one: Self, other: Self) -> Bool {
        one.programs == other.programs && Set(one.chats.map(\.identity)) == Set(other.chats.map(\.identity))
            && one.conflicts == other.conflicts
    }
}

@MainActor
protocol UpdateWindow: AnyObject {
    var canReviewUpdate: Bool { get }
    var dataVolumeIsLow: Bool { get }
    func updateChanged()
    func updateResult(_ result: UpdateNotice)
    func inspectUpdateLoss() async -> UpdateLoss?
    func saveForUpdate(_ approved: UpdateLoss) async -> UpdateFlow.SaveResult
    func finishUpdate()
}

/// One flow per window, independent of the selected project. A task may outlive cancellation, but cannot advance the flow.
@MainActor
final class UpdateFlow {
    struct Package: Equatable {
        let release: UpdateRelease
        let id: UUID
        var retained = false
    }

    struct Offer: Equatable {
        let release: UpdateRelease
        var retained: UUID?
    }

    struct Review: Equatable {
        enum Origin: Equatable {
            case automatic, requested, approved(UpdateLoss), rechecking(Int)
        }

        let origin: Origin
        var waited = false

        static let automatic = Review(origin: .automatic)
        static let requested = Review(origin: .requested)
        static func approved(_ loss: UpdateLoss) -> Review { Review(origin: .approved(loss)) }
        static func rechecking(_ count: Int, waited: Bool = false) -> Review {
            Review(origin: .rechecking(count), waited: waited)
        }

        var checksRecentEdit: Bool { origin == .automatic || waited }
        func deferred() -> Review { Review(origin: origin, waited: true) }
    }

    enum SaveResult: Equatable {
        case ended, waiting, changed(UpdateLoss), failed
        /// The disk refused a conversation, and not the terminals.
        case chatNotSaved
    }

    enum State: Equatable {
        case opening, updated, idle, ask, searching(automatic: Bool)
        case available(Offer, announce: Bool), found(Offer)
        case downloading(Package, received: Int64, total: Int64)
        case checking(Package), waiting(Package, Review), reviewing(Package)
        case ready(Package), confirm(Package, UpdateLoss), saving(Package)
        case notSaved(Package, noSpace: Bool), chatNotSaved(Package, noSpace: Bool)
        case problem(Offer, UpdateFailure), installationFailed(Offer, UpdateFailure), details(Offer, UpdateFailure)
        case installing, leaving, finished
    }

    let current: String
    let folder: String
    let history: UpdateHistory
    private let engine: any UpdateEngine
    weak var window: (any UpdateWindow)?
    var menuChanged: () -> Void = {}
    var isChoosingRestore: () -> Bool = { false }
    var now: () -> ContinuousClock.Instant = { .now }
    var installClock: any Clock<Duration> = ContinuousClock()
    let installLimit: Duration = .seconds(30)
    private var lastEdit: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private enum Search { case manual, automatic }
    private var startupSearch: Search?
    private(set) var state = State.opening {
        didSet {
            menuChanged()
            window?.updateChanged()
        }
    }

    init(engine: any UpdateEngine, current: String, folder: String, history: UpdateHistory) {
        self.engine = engine
        self.current = current
        self.folder = folder
        self.history = history
    }

    func opened() {
        guard state == .opening else { return }
        if history.automatic == true, startupSearch == nil { startupSearch = .automatic }
        switch history.takeOutcome(current: current) {
        case .updated:
            state = .updated
            window?.updateResult(.done(current))
        case .failed(let release, let failure): state = .installationFailed(Offer(release: release), failure)
        case nil: finishOpening()
        }
    }

    func updateNoticeDismissed() {
        if state == .updated { finishOpening() }
    }

    private func finishOpening() {
        state = .idle
        guard let search = startupSearch else { return }
        startupSearch = nil
        self.search(automatic: search == .automatic)
    }

    func projectOpened() {
        if state == .idle, history.automatic == nil { state = .ask }
    }

    func choose(automatic: Bool) {
        guard state != .opening else { return }
        history.automatic = automatic
        if state == .ask { state = .idle }
        if automatic { search(automatic: true) }
        if !automatic, startupSearch == .automatic { startupSearch = nil }
        if !automatic, state == .searching(automatic: true) { cancel() }
        menuChanged()
    }

    func edited() { lastEdit = now() }

    var menuTitle: String {
        switch state {
        case .searching, .downloading, .checking, .waiting, .reviewing: "Cancelar atualização"
        case .available(let offer, _), .found(let offer): "Atualizar para o Nexo \(offer.release.version)…"
        case .ready(let package), .confirm(let package, _), .notSaved(let package, _), .chatNotSaved(let package, _), .saving(let package):
            "Atualizar para o Nexo \(package.release.version)…"
        case .problem, .installationFailed, .details: "Ver problema da atualização…"
        default: "Buscar atualizações…"
        }
    }

    var canRunMenu: Bool {
        guard !isChoosingRestore() else { return false }
        return switch state {
        case .ask, .found, .confirm, .saving, .notSaved, .chatNotSaved, .details, .installing, .leaving, .finished: false
        default: true
        }
    }

    func runMenu() {
        guard !isChoosingRestore() else { return }
        switch state {
        case .opening, .updated, .idle: search(automatic: false)
        case .searching, .downloading, .checking, .waiting, .reviewing: cancel()
        case .available(let offer, _):
            history.announced = offer.release.version
            state = .found(offer)
        case .ready(var package):
            package.retained = true
            check(package, .requested)
        case .problem(let offer, let failure), .installationFailed(let offer, let failure): state = .details(offer, failure)
        default: break
        }
    }

    func availabilityShown(_ version: String) {
        guard case .available(let offer, announce: true) = state, offer.release.version == version else { return }
        if history.announced != version { history.announced = version }
    }

    func search(automatic: Bool) {
        guard !isChoosingRestore(), !automatic || history.automatic == true else { return }
        switch state {
        case .opening, .updated, .installationFailed:
            if !automatic || startupSearch == nil { startupSearch = automatic ? .automatic : .manual }
            return
        case .idle: break
        default: return
        }
        state = .searching(automatic: automatic)
        task = Task {
            guard !Task.isCancelled else { return }
            do throws(UpdateFailure) {
                let release = try await engine.search()
                guard !Task.isCancelled else { return }
                guard let release, release.isNewer(than: current) else {
                    state = .idle
                    if !automatic { window?.updateResult(.none(current)) }
                    return
                }
                let offer = Offer(release: release)
                if automatic {
                    state = .available(offer, announce: history.announced != release.version)
                } else {
                    state = .found(offer)
                }
            } catch {
                guard !Task.isCancelled else { return }
                state = .idle
                if !automatic { window?.updateResult(.offline) }
            }
        }
    }

    func cancel() {
        let discard: UUID?
        switch state {
        case .searching: discard = nil
        case .downloading(let package, _, _), .checking(let package), .waiting(let package, _), .reviewing(let package):
            if package.retained {
                task?.cancel()
                return retain(package)
            }
            discard = package.id
        default: return
        }
        task?.cancel()
        state = .idle
        if let discard { engine.discard(discard) }
    }

    var isEnding: Bool {
        switch state {
        case .saving, .installing, .leaving: true
        default: false
        }
    }

    /// Called synchronously when macOS requests shutdown, or once ordinary quit has been accepted.
    /// Only an outstanding save can still affect how the window leaves.
    func leave() {
        let discard: UUID?
        switch state {
        case .leaving, .finished: return
        case .installing:
            task?.cancel()
            state = .finished
            return
        case .saving(let package):
            state = .leaving
            engine.discard(package.id)
            return
        case .downloading(let package, _, _), .checking(let package), .waiting(let package, _), .reviewing(let package),
             .ready(let package), .confirm(let package, _), .notSaved(let package, _), .chatNotSaved(let package, _):
            discard = package.id
        case .available(let offer, _), .found(let offer), .problem(let offer, _),
             .installationFailed(let offer, _), .details(let offer, _):
            discard = offer.retained
        case .opening, .updated, .idle, .ask, .searching: discard = nil
        }
        task?.cancel()
        task = nil
        state = .leaving
        if let discard { engine.discard(discard) }
    }

    var pendingSave: Task<Void, Never>? { state == .leaving ? task : nil }

    func answer(_ proceed: Bool) {
        switch state {
        case .ask: choose(automatic: proceed)
        case .found(let offer), .details(let offer, _):
            if proceed {
                startupSearch = nil
                prepare(offer)
            } else if startupSearch != nil {
                finishOpening()
            } else {
                state = .available(offer, announce: false)
            }
        case .confirm(let package, let loss):
            if proceed { check(package, .approved(loss)) } else { retain(package) }
        case .notSaved(let package, _), .chatNotSaved(let package, _):
            if proceed { check(package, .requested) } else { retain(package) }
        default: break
        }
    }

    private func retain(_ package: Package) {
        state = .available(Offer(release: package.release, retained: package.id), announce: false)
    }

    private func prepare(_ offer: Offer) {
        let package = Package(release: offer.release, id: offer.retained ?? UUID(), retained: offer.retained != nil)
        if offer.retained != nil { return check(package, .requested) }
        state = .downloading(package, received: 0, total: 0)
        task = Task {
            guard !Task.isCancelled else { return }
            do throws(UpdateFailure) {
                try await engine.download(offer.release, as: package.id) { [weak self] received, total in
                    guard let self, case .downloading(let current, _, _) = self.state, current.id == package.id,
                          received >= 0, total > 0, received <= total else { return }
                    self.state = .downloading(package, received: received, total: total)
                }
                guard !Task.isCancelled else { return }
                state = .checking(package)
                try await engine.verify(package.id)
                guard !Task.isCancelled else { return }
                check(package, .automatic)
            } catch {
                guard !Task.isCancelled else { return }
                engine.discard(package.id)
                state = .problem(offer, error)
            }
        }
    }

    private func check(_ package: Package, _ review: Review) {
        let canStart = window?.canReviewUpdate == true
        state = .waiting(package, canStart ? review : review.deferred())
        if canStart { resume() }
    }

    /// A question or project switch may have started during the download or even while reading the service.
    func resume() {
        guard case .waiting(let package, let review) = state, let window, window.canReviewUpdate else { return }
        state = .reviewing(package)
        task = Task {
            guard !Task.isCancelled else { return }
            do throws(UpdateFailure) {
                try await engine.preflight(package.id)
            } catch {
                guard !Task.isCancelled else { return }
                let keep = error == .noSpace || error == .noAccess
                if !keep { engine.discard(package.id) }
                state = .problem(Offer(release: package.release, retained: keep ? package.id : nil), error)
                return
            }
            guard !Task.isCancelled else { return }
            guard window.canReviewUpdate else { return check(package, review.deferred()) }
            let loss = await window.inspectUpdateLoss()
            guard !Task.isCancelled else { return }
            guard window.canReviewUpdate else {
                state = .waiting(package, review.deferred())
                return
            }
            if review.checksRecentEdit, let lastEdit, now() - lastEdit < QuestionBoard.writingPause {
                var ready = package
                ready.retained = true
                state = .ready(ready)
                return
            }
            guard let loss else {
                state = .notSaved(package, noSpace: window.dataVolumeIsLow)
                return
            }
            if !loss.isEmpty, review.origin != .approved(loss) {
                state = .confirm(package, loss)
                return
            }
            state = .saving(package)
            let result = await window.saveForUpdate(loss)
            if state == .leaving {
                if result == .ended { state = .finished }
                return
            }
            switch result {
            case .waiting: check(package, review.deferred())
            case .failed: state = .notSaved(package, noSpace: window.dataVolumeIsLow)
            case .chatNotSaved: state = .chatNotSaved(package, noSpace: window.dataVolumeIsLow)
            case .changed(let latest):
                guard latest.isEmpty else {
                    state = .confirm(package, latest)
                    return
                }
                // The last probe found nothing to end. Read again without carrying any previous consent.
                let retries = if case .rechecking(let count) = review.origin { count } else { 0 }
                if retries < 2 {
                    check(package, .rechecking(retries + 1, waited: review.waited))
                } else {
                    state = .found(Offer(release: package.release, retained: package.id))
                }
            case .ended: await install(package)
            }
        }
    }

    /// Never wait for a non-cooperative installer once the service has ended.
    private func install(_ package: Package) async {
        state = .installing
        history.record(from: current, to: package.release.version)
        let timer = Task {
            try? await installClock.sleep(for: installLimit)
            guard !Task.isCancelled, state == .installing else { return }
            task?.cancel()
            state = .finished
            window?.finishUpdate()
        }
        defer { timer.cancel() }
        do throws(UpdateFailure) {
            try await engine.install(package.id)
        } catch {
            guard state == .installing else { return }
            history.record(from: current, to: package.release.version, failure: error)
        }
        guard state == .installing else { return }
        state = .finished
        window?.finishUpdate()
    }
}
