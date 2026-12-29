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

    func isInspecting(_ channel: Channel) -> Bool {
        guard let entry = entries[ObjectIdentifier(channel)] else { return false }
        return entry.survey == nil
    }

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

/// One worker. Cancelled requests stop counting immediately, even while a disk call is still returning.
final class LocalInspections: Sendable {
    private let queue: DispatchQueue
    private struct Job: Sendable {
        let stop: GitCommand.Stop
        let finish: @Sendable () -> Void
        let run: @Sendable () -> (@Sendable () -> Void)
    }
    private struct Line {
        var jobs: [Job] = []
        var running = false
    }
    private let line = Mutex(Line())

    init(queue: DispatchQueue = DispatchQueue(label: "nexo.local-files")) { self.queue = queue }

    var count: Int { line.withLock { $0.jobs.filter { !$0.stop.isAsked }.count } }

    private func schedule(_ job: Job) -> Bool {
        line.withLock { line in
            line.jobs.removeAll { previous in
                guard previous.stop.isAsked else { return false }
                previous.finish()
                return true
            }
            guard line.jobs.count < 2 else { return false }
            line.jobs.append(job)
            if !line.running {
                line.running = true
                queue.async { [self] in drain() }
            }
            return true
        }
    }

    private func drain() {
        while let job = line.withLock({ line in
            if line.jobs.isEmpty { line.running = false }
            return line.jobs.first
        }) {
            let reply = job.run()
            line.withLock { $0.jobs.removeAll { $0.stop === job.stop } }
            reply()
            job.finish()
        }
    }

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
        return await run(stop, within: limits.check + limits.contents, failure: { Answer(.git($0), number) }) { [self] in
            inspect(plan, number, stop, git, limits)
        }
    }

    func count(
        project: String, branch: String, stop: GitCommand.Stop, git: GitCommand?, limit: Duration
    ) async -> LocalFileCountReport {
        guard let git else { return .git(.other) }
        guard GitCommand.isPath(project), branch.utf8.first != UInt8(ascii: "-"), !["HEAD", "@"].contains(branch),
              LocalGit.branchName(ofReference: "refs/heads/" + branch)?.utf8.elementsEqual(branch.utf8) == true
        else { return .blocked(.unavailable) }
        return await run(stop, within: limit, failure: { .git($0) }) {
            guard let repository = WorktreeCreation.Repository(project: project) else { return .blocked(.unavailable) }
            let worker = LocalFileSurvey(git: git, stop: stop, deadline: .init(awakeFor: limit), repository: repository)
            do { return .ready(try Self.settled { try worker.count(branch) }) }
            catch let problem as LocalFilesProblem { return .blocked(problem) }
            catch let problem as WorktreeProblem { return .git(problem) }
            catch { return .git(.other) }
        }
    }

    private func run<Value: Sendable>(
        _ stop: GitCommand.Stop, within limit: Duration, failure: (WorktreeProblem) -> Value,
        work: @escaping @Sendable () -> Value
    ) async -> Value {
        guard !stop.isAsked else { return failure(.interrupted) }
        let (answers, sender) = AsyncStream.makeStream(of: Value.self)
        let job = Job(stop: stop, finish: { sender.finish() }) {
            guard !stop.isAsked else { return {} }
            let answer = work()
            return { sender.yield(answer) }
        }
        guard schedule(job) else { return failure(.gitBusy) }
        let timer = Task {
            try? await Task.sleep(for: limit, clock: .suspending)
            if !Task.isCancelled { sender.finish() }
        }
        defer { timer.cancel() }
        for await answer in answers { return answer }
        if stop.isAsked { return failure(.interrupted) }
        stop.ask()
        return failure(.tooSlow)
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
            let survey = try Self.settled { try worker.inspect(plan, destination: destination) }
            return Answer(.ready(survey.preview), number, survey: survey)
        } catch let problem as LocalFilesProblem { return Answer(.blocked(problem), number) }
        catch let problem as WorktreeProblem { return Answer(.git(problem), number) }
        catch { return Answer(.git(.other), number) }
    }

    /// Agents work in the source during a reading. A change there asks for a new one, up to three times.
    /// All of them share the deadline of the worker, and no other refusal is worth repeating.
    private static func settled<Value>(_ inspect: () throws -> Value) throws -> Value {
        for _ in 0..<3 {
            do { return try inspect() } catch LocalFilesProblem.reviewRequired {}
        }
        return try inspect()
    }
}
