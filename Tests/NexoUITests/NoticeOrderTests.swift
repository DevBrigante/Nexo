import Foundation
@testable import NexoUI
import NexoTestSupport
import NexoUpdate
import Testing

/// What else the canvas has to say while the person can still take a note back.
@MainActor @Suite struct NoticeOrderTests {
    @MainActor
    private final class Desk {
        let scene = Scene(), clock = ManualClock(), board: NoticeBoard
        var acted: [CanvasNotice] = []
        static let removed = CanvasNotice.notes(.removed), gone = CanvasNotice.groupGone("Revisão", withTalk: false)

        init() {
            var environment = scene.controller.environment
            environment.noticeClock = clock
            board = NoticeBoard(canvasView: scene.canvas, environment: { environment })
            board.onAction = { [weak self] notice in
                self?.acted.append(notice)
                self?.board.dismiss(notice)
            }
        }

        var shown: CanvasNotice? { scene.canvas.notice?.notice }
        func count(_ notice: CanvasNotice) -> Int { scene.announcements.count { $0 == notice.wholeText } }

        /// Until this one shows, after the time of the one before.
        func pass(_ time: Duration, to notice: CanvasNotice?) async -> Bool {
            let waiting = await waitUntil { self.clock.waits == [time] }
            guard waiting else { return false }
            clock.advance(by: time)
            return await waitUntil { self.shown == notice }
        }
    }

    @Test func `what comes by itself waits until a note cannot be taken back anymore, and none of it is lost`() async throws {
        let desk = Desk(), board = desk.board, before = board.offers
        board.notifyForAMoment(Desk.removed)
        board.notifyInTurn(Desk.gone, asked: nil)
        // They had asked for this one before they removed the note.
        board.notifyInTurn(.wireNotResumed, asked: before)
        board.notifyInTurn(.wireNotResumed, asked: before)
        board.notify(.layoutNotSaved)
        #expect(desk.shown == Desk.removed)
        for notice in [Desk.gone, .wireNotResumed, .layoutNotSaved] { #expect(desk.count(notice) == 0) }
        #expect(await desk.pass(.seconds(10), to: Desk.gone))
        #expect(await desk.pass(.seconds(5), to: .wireNotResumed))
        #expect(await desk.pass(.seconds(5), to: .layoutNotSaved))
        for notice in [Desk.removed, Desk.gone, .wireNotResumed, .layoutNotSaved] { #expect(desk.count(notice) == 1) }
        #expect(board.waiting.isEmpty && board.temporary == nil)
    }

    @Test func `the answer to what the person does after that comes at once`() async throws {
        let desk = Desk(), board = desk.board
        board.notifyForAMoment(Desk.removed)
        board.notifyInTurn(Desk.gone, asked: nil)
        board.notifyInTurn(.groupNotMade, asked: board.offers)
        #expect(desk.shown == .groupNotMade)
        #expect(await desk.pass(.seconds(5), to: Desk.gone))
        board.notifyForAMoment(Desk.removed)
        board.notify(.listFull, asked: board.offers)
        #expect(desk.shown == .listFull)
        board.dismiss(.listFull)
        board.notify(.listFull, asked: board.offers - 1)
        #expect(desk.shown == Desk.removed && board.has(.listFull))
    }

    @Test func `with the note back, what went wrong shows, and in another project it does not`() async throws {
        let desk = Desk(), board = desk.board
        board.notifyForAMoment(Desk.removed)
        board.notifyInTurn(.wireNotRemoved, asked: nil)
        try #require(desk.scene.canvas.notice?.button).onClick?()
        #expect(desk.acted == [Desk.removed])
        #expect(await waitUntil { desk.shown == .wireNotRemoved })
        board.notifyForAMoment(Desk.removed)
        board.notifyInTurn(.groupNotEnded, asked: nil)
        // This one is not about the project.
        board.notifyInTurn(.update(.offline), asked: nil)
        board.leaveProject()
        #expect(board.waiting == [.update(.offline)] && desk.shown == nil)
        #expect(await waitUntil { desk.shown == .update(.offline) } && board.waiting.isEmpty)
        #expect(desk.count(.groupNotEnded) == 0)
    }

    @Test func `opening the panel of a wire leaves only what went wrong and was not seen`() async throws {
        let desk = Desk(), board = desk.board
        board.notifyForAMoment(Desk.removed)
        board.notifyInTurn(Desk.gone, asked: nil)
        board.notifyInTurn(.wireNotCancelled, asked: nil)
        board.dismissPassing()
        #expect(desk.shown == Desk.removed && board.waiting == [.wireNotCancelled])
        #expect(await desk.pass(.seconds(10), to: .wireNotCancelled))
        board.dismissPassing()
        #expect(desk.shown == nil)
    }

    @Test func `a pause waits too, and comes back after what is told of its group`() async throws {
        let desk = Desk(), board = desk.board, group = UUID(), before = board.offers
        let pauses = PauseNotices(canvasView: desk.scene.canvas, notices: board)
        let paused = CanvasNotice.groupPaused(group, "Revisão")
        board.notifyForAMoment(Desk.removed)
        pauses.update(.group, [(group, paused)], leaving: [])
        #expect(desk.shown == Desk.removed && desk.count(paused) == 0)
        pauses.tell(.groupNotResumed, about: group, asked: before)
        #expect(desk.shown == Desk.removed && board.has(paused))
        #expect(await desk.pass(.seconds(10), to: .groupNotResumed))
        #expect(await desk.pass(.seconds(5), to: paused))
        #expect(desk.count(.groupNotResumed) == 1 && desk.count(paused) == 1)
    }

    // MARK: What the person asks for

    @Test(arguments: [false, true])
    func `a terminal that does not open says so at once only to who drew it after removing the note`(isLate: Bool) async throws {
        let scene = Scene(), clock = ManualClock()
        await scene.controller.start()
        defer { scene.controller.shutDown() }
        scene.controller.environment.noticeClock = clock
        scene.service.refusesToOpen = true
        let board = scene.controller.notices
        if !isLate { board.notifyForAMoment(Desk.removed) }
        scene.drawArea(CGRect(x: 650, y: 400, width: 400, height: 260))
        if isLate { board.notifyForAMoment(Desk.removed) }
        #expect(await waitUntil { board.has(.shellFailedToOpen) })
        #expect(scene.canvas.notice?.notice == (isLate ? Desk.removed : .shellFailedToOpen))
    }

    @Test(arguments: [false, true])
    func `the same with who looks for updates`(isLate: Bool) async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        let scene = Scene(updates: engine.flow)
        await scene.controller.start()
        defer { scene.controller.shutDown(); engine.clean() }
        scene.controller.environment.noticeClock = ManualClock()
        let board = scene.controller.notices
        if !isLate { board.notifyForAMoment(Desk.removed) }
        engine.pause = .search
        engine.failure = (.search, .interrupted)
        engine.flow.runMenu()
        try #require(await waitUntil { engine.paused })
        if isLate { board.notifyForAMoment(Desk.removed) }
        engine.resume()
        #expect(await waitUntil { engine.flow.state == .idle && board.passing.contains(.update(.offline)) })
        #expect(scene.canvas.notice?.notice == (isLate ? Desk.removed : .update(.offline)))
    }
}
