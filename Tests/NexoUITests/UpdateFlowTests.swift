import Foundation
import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import NexoUpdate
import Testing

/// Stops at a chosen operation, even after cancellation, to deliver a late response on demand.
@MainActor
final class TestUpdater: UpdateEngine {
    enum Step: Equatable { case search, download, verify, preflight, install }
    let suite = "UpdateTests." + UUID().uuidString
    lazy var history = UpdateHistory(defaults: UserDefaults(suiteName: suite)!)
    private var activeFlow: UpdateFlow?
    var flow: UpdateFlow {
        if let activeFlow { return activeFlow }
        let created = UpdateFlow(engine: self, current: "1.1", folder: "Aplicativos", history: history)
        activeFlow = created
        return created
    }
    var release = UpdateRelease(version: "1.2")
    var steps: [Step] = []
    var packages: [UUID] = []
    var installed: [UUID] = []
    var discarded: [UUID] = []
    var progress: (@MainActor (Int64, Int64) -> Void)?
    var pause: Step?
    var failure: (Step, UpdateFailure)?
    private var gate: CheckedContinuation<Void, Never>?
    var paused: Bool { gate != nil }
    var resumed = 0

    func resume() {
        pause = nil
        gate?.resume()
        gate = nil
    }

    func clean() {
        activeFlow?.cancel()
        activeFlow = nil
        resume()
        history.defaults.removePersistentDomain(forName: suite)
    }

    private func visit(_ step: Step) async throws(UpdateFailure) {
        steps.append(step)
        if pause == step {
            await withCheckedContinuation { gate = $0 }
            resumed += 1
        }
        if let failure, failure.0 == step { throw failure.1 }
    }

    func search() async throws(UpdateFailure) -> UpdateRelease? {
        try await visit(.search)
        return release
    }

    func download(
        _ release: UpdateRelease, as package: UUID, progress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws(UpdateFailure) {
        packages.append(package)
        self.progress = progress
        try await visit(.download)
    }

    func verify(_ package: UUID) async throws(UpdateFailure) { try await visit(.verify) }
    func preflight(_ package: UUID) async throws(UpdateFailure) { try await visit(.preflight) }
    func discard(_ package: UUID) { discarded.append(package) }
    func install(_ package: UUID) async throws(UpdateFailure) {
        installed.append(package)
        try await visit(.install)
    }
}

@MainActor
private final class ReviewWindow: UpdateWindow {
    var canReviewUpdate = true
    var dataVolumeIsLow = false
    var results: [UpdateNotice] = []
    var loss: UpdateLoss? = UpdateLoss()
    var onInspect: (() -> Void)?
    var saves: [UpdateLoss] = []
    var result = UpdateFlow.SaveResult.ended
    var onSave: (() -> Void)?
    var finished = false
    var saveGate: CheckedContinuation<UpdateFlow.SaveResult, Never>?
    var holdSave = false
    func updateChanged() {}
    func updateResult(_ result: UpdateNotice) { results.append(result) }
    func inspectUpdateLoss() async -> UpdateLoss? {
        onInspect?()
        return loss
    }
    func saveForUpdate(_ approved: UpdateLoss) async -> UpdateFlow.SaveResult {
        saves.append(approved)
        onSave?()
        if holdSave { return await withCheckedContinuation { saveGate = $0 } }
        return result
    }
    func finishUpdate() { finished = true }
}

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct UpdateFlowTests {
    private func offer(_ engine: TestUpdater, _ window: ReviewWindow) async throws {
        engine.flow.window = window
        engine.flow.opened()
        engine.flow.runMenu()
        try #require(await waitUntil { if case .found = engine.flow.state { true } else { false } })
    }

    @Test(arguments: [TestUpdater.Step.search, .download, .verify, .preflight])
    func `cancellation discards partial work and ignores late completions`(step: TestUpdater.Step) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        let flow = engine.flow
        engine.pause = step
        if step == .search {
            flow.window = window
            flow.opened()
            flow.runMenu()
            flow.search(automatic: false)
        } else {
            try await offer(engine, window)
            flow.answer(true)
        }
        try #require(await waitUntil { engine.paused })
        #expect(flow.menuTitle == "Cancelar atualização")
        #expect(flow.state.notice?.action == "Cancelar")
        flow.runMenu()
        #expect(flow.state == .idle)
        #expect(engine.discarded == engine.packages)
        engine.resume()
        engine.progress?(10, 20)
        try #require(await waitUntil { engine.resumed == 1 })
        #expect(flow.state == .idle && window.results.isEmpty)
        #expect(engine.steps.last == step && engine.steps.count(where: { $0 == .search }) == 1)
        #expect(window.saves.isEmpty && engine.installed.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func `early searches wait for the previous installation outcome`(updated: Bool, automatic: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        let flow = engine.flow
        flow.window = window
        flow.history.record(from: updated ? "1.0" : "1.1", to: updated ? "1.1" : "1.2")
        flow.history.automatic = automatic
        flow.search(automatic: automatic)
        #expect(flow.state == .opening)
        flow.opened()
        flow.search(automatic: automatic)
        #expect(engine.steps.isEmpty)
        if updated {
            #expect(window.results == [.done("1.1")] && flow.state == .updated)
            flow.updateNoticeDismissed()
        } else {
            #expect(flow.state.notice == .problem("1.2", installing: true))
            flow.runMenu()
            #expect(engine.steps.isEmpty)
            flow.answer(false)
        }
        try #require(await waitUntil {
            if case .found = flow.state { return !automatic }
            return automatic && flow.state.notice == .available("1.2")
        })
        #expect(engine.steps == [.search])
    }

    @Test func `automatic checks require permission and notify only once per version`() async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        let flow = engine.flow
        flow.window = window
        flow.opened()
        flow.search(automatic: true)
        #expect(flow.state == .idle && engine.steps.isEmpty)
        flow.projectOpened()
        #expect(flow.state == .ask)
        flow.answer(false)
        flow.projectOpened()
        #expect(flow.state == .idle && flow.history.automatic == false)
        flow.choose(automatic: true)
        try #require(await waitUntil { flow.state.notice == .available("1.2") })
        flow.runMenu()
        flow.answer(false)
        #expect(flow.menuTitle == "Atualizar para o Nexo 1.2…")
        #expect(engine.steps == [.search])
        let next = UpdateFlow(engine: engine, current: "1.1", folder: "Apps", history: engine.history)
        next.window = window
        next.opened()
        try #require(await waitUntil { next.menuTitle == flow.menuTitle })
        #expect(next.state.notice == nil && engine.steps == [.search, .search])
    }

    @Test func `an automatic update is recorded as announced only after it is shown`() async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        engine.history.automatic = true
        let flow = engine.flow
        flow.window = window
        flow.opened()
        try #require(await waitUntil { flow.state.notice == .available("1.2") })
        #expect(flow.history.announced == nil)

        let reopened = UpdateFlow(engine: engine, current: "1.1", folder: "Apps", history: engine.history)
        reopened.window = window
        reopened.opened()
        try #require(await waitUntil { reopened.state.notice == .available("1.2") })
        reopened.availabilityShown("1.2")
        #expect(reopened.history.announced == "1.2")

        let afterShown = UpdateFlow(engine: engine, current: "1.1", folder: "Apps", history: engine.history)
        afterShown.window = window
        afterShown.opened()
        try #require(await waitUntil { afterShown.menuTitle == "Atualizar para o Nexo 1.2…" })
        #expect(afterShown.state.notice == nil)
    }

    @Test(arguments: [true, false])
    func `search results and failures are silent only for automatic checks`(automatic: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        let flow = engine.flow
        flow.window = window
        flow.opened()
        flow.history.automatic = automatic
        engine.release = nil
        flow.search(automatic: automatic)
        try #require(await waitUntil { flow.state == .idle })
        engine.failure = (.search, .interrupted)
        flow.search(automatic: automatic)
        try #require(await waitUntil { flow.state == .idle })
        #expect(window.results == (automatic ? [] : [.none("1.1"), .offline]))
    }

    @Test(arguments: [2999, 3000])
    func `recent editing defers installation until an explicit request`(milliseconds: Int) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let flow = engine.flow, start = ContinuousClock.now
        flow.now = { start }
        flow.edited()
        flow.now = { start + .milliseconds(milliseconds) }
        flow.answer(true)
        if milliseconds < 3000 {
            try #require(await waitUntil { flow.state.notice == .ready("1.2") })
            #expect(window.saves.isEmpty)
            flow.edited()
            flow.runMenu()
        }
        try #require(await waitUntil { window.finished })
        #expect(window.saves == [UpdateLoss()] && engine.installed == engine.packages)
        #expect(engine.steps == (milliseconds < 3000
            ? [.search, .download, .verify, .preflight, .preflight, .install]
            : [.search, .download, .verify, .preflight, .install]))
        #expect(flow.history.takeOutcome(current: "1.2") == .updated)
        #expect(flow.history.takeOutcome(current: "1.2") == nil)
    }

    @Test func `later retains only a verified package and changing loss revokes consent`() async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let flow = engine.flow
        flow.answer(false)
        #expect(engine.packages.isEmpty)
        flow.runMenu()
        window.canReviewUpdate = false
        flow.answer(true)
        try #require(await waitUntil { if case .waiting = flow.state { true } else { false } })
        let program = RunningProgram(id: TerminalID(), program: "vim", folder: "/docs")
        window.loss = UpdateLoss(programs: [program])
        window.canReviewUpdate = true
        flow.resume()
        func confirm(_ loss: UpdateLoss) async throws {
            window.loss = loss
            try #require(await waitUntil {
                if case .confirm(_, let review) = flow.state { return review == loss }
                return false
            })
        }
        try await confirm(UpdateLoss(programs: [program]))
        flow.answer(false)
        #expect(engine.discarded.isEmpty && engine.installed.isEmpty)
        flow.runMenu()
        flow.answer(true)
        try await confirm(UpdateLoss(programs: [program]))
        var changed = UpdateLoss(programs: [program], conflicts: [
            .init(project: UUID(), branch: "filtros", choices: [Data([1]): .source])
        ])
        flow.answer(true)
        try await confirm(changed)
        #expect(window.saves.isEmpty)
        let before = changed
        changed.conflicts = [.init(project: before.conflicts[0].project, branch: "filtros", choices: [Data([1]): .target])]
        window.result = .changed(changed)
        flow.answer(true)
        try #require(await waitUntil { window.saves == [before] })
        try await confirm(changed)
        window.dataVolumeIsLow = true
        window.result = .failed
        flow.answer(true)
        try #require(await waitUntil { if case .notSaved(_, true) = flow.state { true } else { false } })
        window.dataVolumeIsLow = false
        window.result = .chatNotSaved
        flow.answer(true)
        try await confirm(UpdateLoss(conflicts: changed.conflicts))
        flow.answer(true)
        try #require(await waitUntil { if case .chatNotSaved(_, false) = flow.state { true } else { false } })
        #expect(engine.installed.isEmpty && !window.finished)
        window.result = .ended
        flow.answer(true)
        try await confirm(UpdateLoss(conflicts: changed.conflicts))
        flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(engine.packages.count == 1 && engine.installed == engine.packages)
    }

    @Test(arguments: [UpdateFailure.interrupted, .badPackage, .noSpace, .noAccess, .installation])
    func `failures never bypass preflight or authorize a later quit`(failure: UpdateFailure) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let flow = engine.flow
        let step: TestUpdater.Step = switch failure {
        case .interrupted: .download
        case .badPackage: .verify
        case .noAccess, .noSpace: .preflight
        case .installation: .install
        }
        engine.failure = (step, failure)
        flow.answer(true)
        if step == .install {
            try #require(await waitUntil { window.finished })
            let next = UpdateFlow(engine: engine, current: "1.1", folder: "Apps", history: engine.history)
            next.opened()
            #expect(next.state.notice == .problem("1.2", installing: true))
            #expect(next.menuTitle == "Ver problema da atualização…")
            return
        }
        try #require(await waitUntil { flow.state.notice == .problem("1.2", installing: false) })
        #expect(window.saves.isEmpty && engine.installed.isEmpty)
        #expect(engine.discarded.count == (step == .preflight ? 0 : 1))
        engine.failure = nil
        flow.runMenu()
        flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(engine.packages.count == (step == .preflight ? 1 : 2))
    }

    @Test(arguments: [true, false])
    func `disappearing risks allow installation after a clean inspection`(atSave: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let busy = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "vim", folder: "/")])
        window.loss = busy
        engine.flow.answer(true)
        try #require(await waitUntil { if case .confirm = engine.flow.state { true } else { false } })
        if atSave {
            window.onSave = { [weak window] in
                window?.loss = UpdateLoss()
                window?.result = window?.saves.count == 1 ? .changed(UpdateLoss()) : .ended
            }
        } else { window.loss = UpdateLoss() }
        engine.flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(window.saves == (atSave ? [busy, UpdateLoss()] : [UpdateLoss()]))
        #expect(engine.steps.count(where: { $0 == .preflight }) == (atSave ? 3 : 2))
        #expect(engine.installed == engine.packages)
    }

    @Test func `inconsistent final inspections stop after two retries`() async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        window.result = .changed(UpdateLoss())
        engine.flow.answer(true)
        try #require(await waitUntil { if case .found = engine.flow.state { true } else { false } })
        #expect(window.saves.count == 3 && engine.installed.isEmpty)
        window.result = .ended
        engine.flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(engine.packages.count == 1)
    }

    @Test(arguments: [false, true])
    func `a new risk appearing during recheck returns to confirmation without shutting down`(atSave: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let initial = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "vim", folder: "/")])
        let newcomer = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "npm", folder: "/api")])
        window.loss = initial
        engine.flow.answer(true)
        try #require(await waitUntil { if case .confirm = engine.flow.state { true } else { false } })
        window.onSave = { [weak window] in
            guard let window, window.saves.count == 1 else { return }
            window.result = .changed(UpdateLoss())
            if atSave {
                window.loss = UpdateLoss()
                window.onSave = { [weak window] in
                    guard let window, window.saves.count == 2 else { return }
                    window.loss = newcomer
                    window.result = .changed(newcomer)
                }
            } else {
                window.loss = newcomer
            }
        }
        engine.flow.answer(true)
        try #require(await waitUntil {
            if case .confirm(_, let review) = engine.flow.state { return review == newcomer }
            return false
        })
        #expect(window.saves == (atSave ? [initial, UpdateLoss()] : [initial]))
        #expect(engine.installed.isEmpty && !window.finished)
        window.onSave = nil
        window.result = .ended
        engine.flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(window.saves.last == newcomer && engine.packages.count == 1 && engine.installed == engine.packages)
    }

    enum WaitBehavior: CaseIterable { case waitedBeforeReviewWithEdit, waitedAtSaveWithEdit, waitedWithoutEdit, immediate }

    @Test(arguments: WaitBehavior.allCases)
    func `waiting for other work reapplies the recent editing guard before shutting down`(behavior: WaitBehavior) async throws {
        let engine = TestUpdater(), window = ReviewWindow(), start = ContinuousClock.now
        defer { engine.clean() }
        try await offer(engine, window)
        let flow = engine.flow
        flow.now = { start }
        flow.edited()
        flow.answer(true)
        try #require(await waitUntil { flow.state.notice == .ready("1.2") })
        switch behavior {
        case .waitedBeforeReviewWithEdit:
            window.canReviewUpdate = false
            flow.runMenu()
            try #require(await waitUntil { if case .waiting = flow.state { true } else { false } })
            flow.now = { start + .milliseconds(2999) }
            window.canReviewUpdate = true
            flow.resume()
            try #require(await waitUntil { flow.state.notice == .ready("1.2") })
            #expect(window.saves.isEmpty && engine.installed.isEmpty && engine.discarded.isEmpty && !window.finished)
            flow.runMenu()
            try #require(await waitUntil { window.finished })
            #expect(engine.packages.count == 1 && engine.installed == engine.packages)
        case .waitedAtSaveWithEdit:
            window.result = .waiting
            window.onSave = { [weak window] in
                window?.onSave = nil
                window?.canReviewUpdate = false
            }
            flow.runMenu()
            try #require(await waitUntil { if case .waiting = flow.state { true } else { false } })
            window.result = .ended
            flow.now = { start + .milliseconds(2999) }
            window.canReviewUpdate = true
            flow.resume()
            try #require(await waitUntil { flow.state.notice == .ready("1.2") })
            #expect(window.saves == [UpdateLoss()] && engine.installed.isEmpty && engine.discarded.isEmpty && !window.finished)
            flow.runMenu()
            try #require(await waitUntil { window.finished })
            #expect(engine.packages.count == 1 && engine.installed == engine.packages)
        case .waitedWithoutEdit:
            window.canReviewUpdate = false
            flow.runMenu()
            try #require(await waitUntil { if case .waiting = flow.state { true } else { false } })
            flow.now = { start + .milliseconds(3000) }
            window.canReviewUpdate = true
            flow.resume()
            try #require(await waitUntil { window.finished })
            #expect(window.saves == [UpdateLoss()] && engine.packages.count == 1 && engine.installed == engine.packages)
        case .immediate:
            flow.now = { start + .milliseconds(1000) }
            flow.runMenu()
            try #require(await waitUntil { window.finished })
            #expect(window.saves == [UpdateLoss()] && engine.packages.count == 1 && engine.installed == engine.packages)
        }
    }

    enum Deferral: CaseIterable { case preflight, inspect, save }

    @Test(arguments: Deferral.allCases)
    func `work started after confirmation defers shutdown until the window is idle`(point: Deferral) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        let busy = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "vim", folder: "/")])
        window.loss = busy
        engine.flow.answer(true)
        try #require(await waitUntil { if case .confirm = engine.flow.state { true } else { false } })
        switch point {
        case .preflight:
            engine.pause = .preflight
            engine.flow.answer(true)
            try #require(await waitUntil { engine.paused })
            window.canReviewUpdate = false
            engine.resume()
        case .inspect:
            window.onInspect = { [weak window] in
                window?.onInspect = nil
                window?.canReviewUpdate = false
            }
            engine.flow.answer(true)
        case .save:
            window.result = .waiting
            window.onSave = { [weak window] in
                window?.onSave = nil
                window?.canReviewUpdate = false
            }
            engine.flow.answer(true)
        }
        try #require(await waitUntil { if case .waiting = engine.flow.state { true } else { false } })
        #expect(engine.installed.isEmpty && !window.finished)
        #expect(window.saves == (point == .save ? [busy] : []))
        window.result = .ended
        window.canReviewUpdate = true
        engine.flow.resume()
        try #require(await waitUntil { window.finished })
        #expect(window.saves == (point == .save ? [busy, busy] : [busy]))
        #expect(engine.packages.count == 1 && engine.installed == engine.packages)
    }

    @Test(arguments: [false, true])
    func `cancelling a retained package check preserves the verified download`(fromReady: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        if fromReady {
            let start = ContinuousClock.now
            engine.flow.now = { start }
            engine.flow.edited()
            engine.flow.answer(true)
            try #require(await waitUntil { engine.flow.state.notice == .ready("1.2") })
            engine.pause = .preflight
            engine.flow.runMenu()
        } else {
            window.loss = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "vim", folder: "/")])
            engine.flow.answer(true)
            try #require(await waitUntil { if case .confirm = engine.flow.state { true } else { false } })
            engine.flow.answer(false)
            engine.pause = .preflight
            engine.flow.runMenu()
            engine.flow.answer(true)
        }
        try #require(await waitUntil { engine.paused })
        engine.flow.runMenu()
        engine.resume()
        try #require(await waitUntil { engine.resumed == 1 })
        #expect(engine.discarded.isEmpty && engine.installed.isEmpty)
        engine.flow.now = { .now + .seconds(4) }
        window.loss = UpdateLoss()
        engine.flow.runMenu()
        engine.flow.answer(true)
        try #require(await waitUntil { window.finished })
        #expect(engine.packages.count == 1 && engine.installed == engine.packages)
    }

    @Test(arguments: [UpdateFlow.SaveResult.ended, .failed])
    func `system exit during a save never hands off a package`(answer: UpdateFlow.SaveResult) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        window.holdSave = true
        engine.flow.answer(true)
        try #require(await waitUntil { window.saveGate != nil })
        engine.flow.leave()
        let save = try #require(engine.flow.pendingSave)
        window.saveGate?.resume(returning: answer)
        await save.value
        #expect(engine.flow.state == (answer == .ended ? .finished : .leaving))
        #expect(!window.finished && engine.installed.isEmpty && engine.discarded == engine.packages)
        #expect(engine.history.takeOutcome(current: "1.1") == nil)
    }

    @Test(arguments: [true, false])
    func `installer cannot block system exit or outlive the handoff deadline`(system: Bool) async throws {
        let engine = TestUpdater(), window = ReviewWindow(), clock = ManualClock()
        defer { engine.clean() }
        try await offer(engine, window)
        engine.flow.installClock = clock
        engine.pause = .install
        engine.flow.answer(true)
        try #require(await waitUntil { engine.paused && !clock.waits.isEmpty })
        #expect(engine.flow.isEnding)
        if system { engine.flow.leave() } else { clock.advance(by: engine.flow.installLimit) }
        try #require(await waitUntil { engine.flow.state == .finished })
        #expect(!engine.flow.isEnding && window.finished == !system)
        engine.failure = (.install, .noAccess)
        engine.resume()
        try #require(await waitUntil { engine.resumed == 1 })
        #expect(window.finished == !system && engine.discarded.isEmpty)
        #expect(engine.history.takeOutcome(current: "1.1") == .failed(engine.release!, .installation))
    }

    @Test func `leaving releases a retained package exactly once without installing`() async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        try await offer(engine, window)
        window.loss = UpdateLoss(programs: [RunningProgram(id: TerminalID(), program: "vim", folder: "/")])
        engine.flow.answer(true)
        try #require(await waitUntil { if case .confirm = engine.flow.state { true } else { false } })
        engine.flow.answer(false)
        engine.flow.leave()
        engine.flow.leave()
        #expect(engine.discarded == engine.packages && engine.installed.isEmpty)
    }

    @Test func `stale damaged and unrelated receipts cannot block startup`() {
        let engine = TestUpdater()
        defer { engine.clean() }
        var history = engine.history
        history.defaults.set(Data([1, 2]), forKey: "updates.receipt")
        #expect(history.takeOutcome(current: "1.2") == nil)
        history.record(from: "1.1", to: "1.2")
        #expect(history.takeOutcome(current: "1.3") == nil)
        history.now = { .distantPast }
        history.record(from: "1.1", to: "1.2")
        #expect(engine.history.takeOutcome(current: "1.2") == nil)
        for reason in [UpdateFailure.noAccess, .noSpace] {
            engine.history.record(from: "1.1", to: "1.2", failure: reason)
            #expect(engine.history.takeOutcome(current: "1.1") == .failed(engine.release!, reason))
        }
    }

    @Test(arguments: ["1.1", "1.1.0", "1.01", "1.0.9", "0.99", "2.1-beta", "2..1", "2.0.0.1",
                      "2.", "999999999999999999999999"])
    func `neither searches nor receipts can offer older equal or incomparable versions`(version: String) async throws {
        let engine = TestUpdater(), window = ReviewWindow()
        defer { engine.clean() }
        engine.flow.window = window
        engine.flow.opened()
        let release = try #require(UpdateRelease(version: version))
        engine.release = release
        engine.flow.runMenu()
        try #require(await waitUntil { engine.flow.state == .idle })
        #expect(window.results == [.none("1.1")] && engine.packages.isEmpty)
        engine.history.record(from: "1.1", to: version)
        #expect(engine.history.takeOutcome(current: "1.1") == nil)
    }

    @Test func `numeric release order uses the installed bundle components`() throws {
        let release = try #require(UpdateRelease(version: "1.10"))
        #expect(release.isNewer(than: "1.9.99"))
        #expect(!release.isNewer(than: "1.10.0"))
        #expect(!release.isNewer(than: "1.9-beta"))
        #expect(!release.isNewer(than: "+1"))
        #expect(UpdateRelease(version: "1.1.1")?.isNewer(than: "1.1") == true)
    }

    @Test func `release text is bounded and plain`() {
        for version in ["", "1\n", "1\u{202e}2", "1\u{0}2", "1<em>", String(repeating: "1", count: 33)] {
            #expect(UpdateRelease(version: version) == nil)
        }
        let text = "a\u{202e}b\u{2066}\u{1B}c\r\n**texto** <b>fim</b>"
        #expect(UpdateRelease(version: "1.2", notes: text)?.notes == "abc\n**texto** <b>fim</b>")
        #expect(UpdateRelease(version: "1.2", notes: String(repeating: "a", count: 20_000))?.notes.count == 8192)
        let many = UpdateRelease(version: "1.2", notes: String(repeating: "a\n", count: 500))
        #expect(many?.notes.split(separator: "\n").count == 128)
    }
}
