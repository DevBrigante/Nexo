import Foundation
import NexoProtocol
import Synchronization

/// Owned by ServiceCore. Neither the request number nor a ticket from another channel grants access here.
final class LocalFileRequests {
    private struct Entry {
        let number: Int
        let stop: GitCommand.Stop
        var survey: LocalSurvey?
        var end: ContinuousClock.Instant?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func cancel(_ channel: Channel, number: Int? = nil) {
        let key = ObjectIdentifier(channel)
        if let number, entries[key]?.number != number { return }
        entries.removeValue(forKey: key)?.stop.ask()
    }

    func start(_ channel: Channel, number: Int) -> GitCommand.Stop? {
        cancel(channel)
        entries = entries.filter { $0.value.end.map { $0 > .now } ?? true }
        guard entries.count < 3 else { return nil }
        let stop = GitCommand.Stop()
        entries[ObjectIdentifier(channel)] = Entry(number: number, stop: stop)
        return stop
    }

    func finish(_ channel: Channel, _ stop: GitCommand.Stop, _ survey: LocalSurvey?, lifetime: Duration) -> Bool {
        let key = ObjectIdentifier(channel)
        guard entries[key]?.stop === stop else { return false }
        guard let survey else { entries[key] = nil; return true }
        entries[key]?.survey = survey
        entries[key]?.end = .now + lifetime
        return true
    }

    func expire(_ channel: Channel, _ stop: GitCommand.Stop) {
        if entries[ObjectIdentifier(channel)]?.stop === stop { cancel(channel) }
    }

    func take(_ channel: Channel, ticket: UUID) -> LocalSurvey? {
        guard let entry = entries.removeValue(forKey: ObjectIdentifier(channel)) else { return nil }
        entry.stop.ask()
        guard let end = entry.end, ContinuousClock.now < end, entry.survey?.preview.ticket == ticket else { return nil }
        return entry.survey
    }
}

/// One reader and at most one waiting. A kernel call that outlives its deadline still occupies its slot.
final class LocalInspections: Sendable {
    private let queue = DispatchQueue(label: "nexo.local-files")
    private let count = Mutex(0)

    struct Answer: Sendable {
        let frame: Frame?
        let survey: LocalSurvey?

        init(_ report: LocalFilesReport, _ number: Int, survey: LocalSurvey? = nil) {
            let encoded = try? Message.encode(.success(report), n: number)
            if let encoded, encoded.body.count <= 1 << 20 {
                frame = encoded
                self.survey = survey
            } else {
                frame = try? Message.encode(.success(LocalFilesReport.blocked(.tooManyFiles)), n: number)
                self.survey = nil
            }
        }
    }

    func read(
        _ plan: WorktreePlan, _ number: Int, _ stop: GitCommand.Stop, git: GitCommand?, limits: WorktreeCreation.Limits
    ) async -> Answer {
        guard let git else { return Answer(.git(.other), number) }
        guard count.withLock({ value in
            guard value < 2 else { return false }
            value += 1
            return true
        }) else { return Answer(.git(.gitBusy), number) }
        let (answers, sender) = AsyncStream.makeStream(of: Answer.self)
        let timer = Task {
            try? await Task.sleep(for: limits.check + limits.contents, clock: .suspending)
            if !Task.isCancelled { sender.finish() }
        }
        defer { timer.cancel() }
        queue.async { [self] in
            let answer = inspect(plan, number, stop, git, limits)
            count.withLock { $0 -= 1 }
            sender.yield(answer)
            sender.finish()
        }
        for await answer in answers { return answer }
        stop.ask()
        return Answer(.git(.tooSlow), number)
    }

    private func inspect(
        _ plan: WorktreePlan, _ number: Int, _ stop: GitCommand.Stop, _ git: GitCommand, _ limits: WorktreeCreation.Limits
    ) -> Answer {
        guard !stop.isAsked else { return Answer(.git(.interrupted), number) }
        guard case .new(_, .branch) = plan.start, let repository = WorktreeCreation.Repository(project: plan.project)
        else { return Answer(.blocked(.unavailable), number) }
        let creation = WorktreeCreation(git: git, plan: plan, limits: limits, stop: stop)
        if let problem = creation.check(in: repository) { return Answer(.git(problem), number) }
        let worker = LocalFileSurvey(git: git, stop: stop, deadline: .init(awakeFor: limits.contents), repository: repository)
        do {
            let destination = try WorktreeCreation.destination(plan.folder, outside: repository.records.common)
            let survey = try worker.inspect(plan, destination: destination)
            return Answer(.ready(survey.preview), number, survey: survey)
        } catch let problem as LocalFilesProblem { return Answer(.blocked(problem), number) }
        catch let problem as WorktreeProblem { return Answer(.git(problem), number) }
        catch { return Answer(.git(.other), number) }
    }
}
