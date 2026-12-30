import Foundation

/// The notices of what is in pause, a wire or a group. Each one stays until the pause is over, or another notice takes its place.
/// With the panel of one of them open none shows, because in a short window it takes the room of the panel: what is still in pause
/// comes back when the panel leaves.
@MainActor
final class PauseNotices {
    enum Kind { case wire, group }

    private struct Source {
        var paused: [(id: UUID, notice: CanvasNotice)] = []
        /// Those that are on their way out.
        var leaving: Set<UUID> = []
    }

    /// The person was asked about a wire or a group.
    var isAsking = false
    private let canvasView: CanvasView
    private let notices: NoticeBoard
    private var sources: [Kind: Source] = [:]
    /// The notice of each one that is in pause, also after it left the canvas.
    private var told: [UUID: CanvasNotice] = [:]
    /// Of those, the ones that something keeps off the canvas.
    private var hushed: Set<UUID> = []

    init(canvasView: CanvasView, notices: NoticeBoard) {
        self.canvasView = canvasView
        self.notices = notices
    }

    private var hasPanel: Bool { canvasView.wirePanel != nil || canvasView.groupPanel != nil }

    /// All that is in pause now, of this kind.
    func update(_ kind: Kind, _ paused: [(id: UUID, notice: CanvasNotice)], leaving: Set<UUID>) {
        sources[kind] = Source(paused: paused, leaving: leaving)
        let all = sources.values.flatMap(\.paused), leaving = sources.values.reduce(into: Set()) { $0.formUnion($1.leaving) }
        for (id, notice) in told where !all.contains(where: { $0.id == id }) {
            told[id] = nil
            hushed.remove(id)
            if notices.has(notice) { notices.dismiss(notice) }
        }
        for (id, replacement) in all {
            let known = told[id], notice = known ?? replacement
            told[id] = notice
            if hasPanel || isAsking || leaving.contains(id) {
                hushed.insert(id)
                if notices.has(notice) { notices.dismiss(notice) }
            } else if hushed.remove(id) != nil || known == nil {
                notices.notify(notice)
            }
        }
    }

    /// What came of what the person did. If this wire or group is in pause, it still is, and its notice comes after this one. If
    /// not, the pause that was on the canvas does. See `NoticeBoard.notifyInTurn` for `asked`.
    func tell(_ notice: CanvasNotice, about id: UUID, asked: Int) {
        let pause = told[id] ?? told.values.first { notices.has($0) }
        notices.notifyInTurn(notice, asked: asked)
        guard let pause, !hasPanel else { return }
        hushed.remove(id)
        notices.put(pause, under: notice)
    }

    /// They are told again when the project comes back.
    func clear(_ kind: Kind) { update(kind, [], leaving: []) }
}
