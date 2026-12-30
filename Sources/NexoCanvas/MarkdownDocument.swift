import Foundation
import NexoStorage

/// What reaches the files of the person, always away from the main actor: a disk that stopped answering, as one of the network
/// may, holds only who asked it for something.
public struct MarkdownDisk: Sendable {
    public typealias Problem = UserFile.Problem

    /// The tests may hold it.
    public var run: @Sendable (DispatchQueue, @escaping @Sendable () -> Void) -> Void = { $0.async(execute: $1) }
    /// Another answer from the disk to who writes, in the tests.
    var writer: @Sendable (UserFile) -> UserFile = { $0 }

    public init() {}

    func ask<Answer: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Answer) async -> Answer {
        await withCheckedContinuation { continuation in
            run(queue) { continuation.resume(returning: work()) }
        }
    }

    private static let queue = DispatchQueue(label: "nexo.markdown", attributes: .concurrent)

    func ask<Answer: Sendable>(_ work: @escaping @Sendable () throws(Problem) -> Answer) async -> Result<Answer, Problem> {
        await ask(on: Self.queue) { () -> Result<Answer, Problem> in
            do throws(Problem) { return .success(try work()) } catch { return .failure(error) }
        }
    }

    /// The file that the person chose in the panel of the Mac, wherever it is.
    public func open(_ path: String, project: String) async -> Result<(file: UserFile, reference: FileReference, read: UserFile.Version), Problem> {
        await ask { () throws(Problem) in try Self.open(path, project: project) }
    }

    static func open(
        _ path: String, project: String
    ) throws(Problem) -> (file: UserFile, reference: FileReference, read: UserFile.Version) {
        let file = try UserFile(following: path), root = try? UserFile.real(project)
        guard let reference = root.map({ FileReference(file, project: $0) }) ?? FileReference(file.path) else { throw .badName }
        return (file, reference, try file.read(limit: MarkdownText.byteLimit))
    }

    public func isFolder(_ path: String) async -> Bool {
        await ask(on: Self.queue) {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
        }
    }

    /// What this window finds in the folder of the drafts. `nil` when the system does not let Nexo read it.
    public func drafts(in folder: DraftsFolder) async -> DraftsFolder.Reading? { await ask(on: Self.queue) { folder.read() } }

    /// Never over another file.
    public func create(_ text: MarkdownText, _ name: String, in folder: String) async -> Result<UserFile, Problem> {
        await ask { () throws(Problem) in
            let file = try UserFile(in: folder, name)
            _ = try file.create(text.data)
            return file
        }
    }
}

/// A Markdown file on the canvas. Reads it, tells when it changes, and puts in it what the person writes, a little after they
/// stop. What is on its way to the file is always in a private draft first.
@MainActor
public final class MarkdownDocument {
    public enum Located: Equatable, Sendable {
        case found
        /// It has something else than the last that was read here. See `takeCandidate`.
        case other(MarkdownText)
        case failed(MarkdownNote.Trouble)
        /// The same file is already on the canvas.
        case open(UUID)
    }

    public let id: UUID
    public private(set) var reference: FileReference
    public private(set) var note: MarkdownNote
    /// `nil` until the disk answers for the first time.
    public private(set) var file: UserFile?
    public private(set) var isSaving = false
    /// The disk of Nexo did not take the draft either. What the person wrote is only on the screen.
    public private(set) var isDraftMissing = false
    public var onChange: (() -> Void)?
    /// The file is somewhere else, or has another name.
    public var onMove: ((FileReference) -> Void)?

    private let project: () -> String
    private let drafts: DraftsFolder
    private let disk: MarkdownDisk
    private let clock: any Clock<Duration>
    private let queue = DispatchQueue(label: "nexo.markdown.file", target: .global(qos: .userInitiated))

    public init(
        id: UUID, _ reference: FileReference, project: @escaping () -> String, draft: Draft? = nil, drafts: DraftsFolder,
        disk: MarkdownDisk = MarkdownDisk(), clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.id = id
        self.reference = reference
        self.project = project
        self.drafts = drafts
        self.disk = disk
        self.clock = clock
        saved = draft
        leftover = draft
        note = draft.flatMap { draft in
            MarkdownText(draft.data).map { MarkdownNote($0, byAccident: draft.base == nil ? nil : !draft.isExpected) }
        } ?? MarkdownNote()
    }

    // MARK: One thing at a time

    private var last: Task<Void, Never>?
    /// Took it off the canvas, or closed its project.
    private var isClosed = false

    /// After all that was asked before.
    private func perform<Answer: Sendable>(_ step: @escaping @MainActor () async -> Answer) -> Task<Answer, Never> {
        let before = last
        let task = Task { @MainActor in
            await before?.value
            return await step()
        }
        last = Task { _ = await task.value }
        return task
    }

    private func ask<Answer: Sendable>(_ work: @escaping @Sendable () -> Answer) async -> Answer { await disk.ask(on: queue, work) }

    // MARK: Reading

    private var watch: FileWatch?
    private var isLookAsked = false
    private var settling: Task<Void, Never>?
    /// A program may write the same file many times in a row, or take it away for a moment to put another in its place.
    private static let settlePause = Duration.milliseconds(200)

    /// Reads the file, and from here on tells of its changes.
    public func look() {
        guard !isClosed else { return }
        isResting = false
        guard !isLookAsked else { return }
        isLookAsked = true
        _ = perform { [weak self] in await self?.readAgain() }
    }

    /// Nobody sees the file, and it is not watched. What still has to be saved goes on.
    public func rest() {
        settling?.cancel()
        settling = nil
        watch = nil
        isResting = true
    }

    private var isResting = false
    /// From a window that did not end well. Something of it may still be in the folder of the file.
    private var leftover: Draft?
    private var temporary: String { ".nexo-\(id.uuidString.lowercased()).tmp" }
    /// What another program wrote waits here for the person. It goes away when they refuse it, or when the file has the same,
    /// whatever they write until then.
    private var kept: String { ".nexo-\(id.uuidString.lowercased()).other" }
    /// There is something with that name which the person did not see, and something else to be done first.
    private var isBesideWaiting = false
    /// What was there, and the person does not want.
    private var refused: Data?

    /// Whether what a window left halfway has nothing that would be missed. `read` is what the file has.
    private nonisolated static func isKnown(_ data: Data, _ read: Data, _ draft: Draft?) -> Bool {
        guard data != read else { return true }
        guard let draft else { return false }
        // What the person had seen is one of the two. In the file, the new version never got there, and it is the other, or an
        // earlier one: they may have gone on writing.
        if [Draft.Digest(data), Draft.Digest(read)].contains(draft.base) { return true }
        // With the new version already in the file, this came out of it. Until then it is the start of the new one.
        return read != draft.data && draft.data.starts(with: data)
    }

    private func readAgain() async {
        isLookAsked = false
        guard !isClosed else { return }
        let reference = reference, project = project(), leftover = leftover, refused = refused
        let temporary = temporary, kept = kept, known = self.file
        let tell: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.mayHaveChanged() } }
        typealias Answer = (
            file: UserFile?, watch: FileWatch?, result: Result<UserFile.Version, UserFile.Problem>, isAsLeft: Bool,
            beside: MarkdownNote.Version?
        )
        let (file, watch, result, isAsLeft, beside) = await ask { () -> Answer in
            var found: UserFile?, watch: FileWatch?
            do throws(UserFile.Problem) {
                let file = try reference.file(inProject: project)
                found = file
                // First, so that no change is left between the two.
                watch = FileWatch(file, onChange: tell)
                let read = try file.read(limit: MarkdownText.byteLimit)
                var beside = file.leftover(kept, limit: MarkdownText.byteLimit) { $0 == refused || $0 == read.data }
                // With one that waits already, only the bytes tell.
                let draft = beside == nil ? leftover : nil
                let left = file.leftover(temporary, limit: MarkdownText.byteLimit) {
                    $0 == refused || $0 == beside?.data || Self.isKnown($0, read.data, draft)
                }
                if left != nil {
                    file.keepLeftover(temporary, as: kept)
                    beside = beside ?? left
                }
                let isAsLeft = leftover.map { $0.base == Draft.Digest(read.data) } ?? false
                return (file, watch, .success(read), isAsLeft, beside.flatMap(MarkdownNote.Version.init))
            } catch {
                // Not even its project may be there, and then it comes back to where it was.
                return (found, watch ?? known.flatMap { FileWatch($0, onChange: tell) }, .failure(error), false, nil)
            }
        }
        guard !isClosed, reference == self.reference else { return }
        if case .success = result { self.leftover = nil }
        self.file = file ?? self.file
        self.watch = isResting ? nil : watch
        note.take(result, isAsDraftLeftIt: isAsLeft, beside: beside)
        isBesideWaiting = beside != nil && note.conflict != .beside
        saveDraft()
        // One that waits to try again keeps waiting: what it does to the folder brings this here too.
        if note.toSave != nil, pause == nil { saveSoon() }
        onChange?()
    }

    private func mayHaveChanged() {
        guard !isClosed, !isResting, settling == nil else { return }
        settling = Task { [weak self, clock] in
            try? await clock.sleep(for: Self.settlePause)
            guard !Task.isCancelled else { return }
            self?.settling = nil
            self?.look()
        }
    }

    // MARK: Writing

    /// After the last change, and after the first one that is not on the disk.
    private static let writingPause = Duration.seconds(1), writingLimit = Duration.seconds(5)
    /// Before trying again what the disk did not take.
    private static let retryPause = Duration.seconds(10)
    private var pause: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    /// The app is leaving, and the person writes nothing else. A draft that stays is no surprise to them.
    public var isHeld = false { didSet { if isHeld != oldValue { saveDraft() } } }
    public var mayWrite: Bool { note.mayWrite && !isHeld && !isClosed }

    /// `true` if something changed.
    @discardableResult
    public func write(_ text: String, edits: [Note.Edit] = []) -> Bool {
        guard mayWrite, note.write(text, edits: edits) else { return false }
        saveSoon()
        onChange?()
        return true
    }

    private func saveSoon() {
        pause?.cancel()
        pause = save(after: Self.writingPause)
        if limit == nil { limit = save(after: Self.writingLimit) }
    }

    private func save(after delay: Duration) -> Task<Void, Never> {
        Task { [weak self, clock] in
            try? await clock.sleep(for: delay)
            if !Task.isCancelled { self?.save() }
        }
    }

    /// The draft is on the disk when this returns, and the file only when the task ends, if the disk took it.
    @discardableResult
    public func save() -> Task<Void, Never> {
        pause?.cancel()
        limit?.cancel()
        pause = nil
        limit = nil
        saveDraft()
        guard note.toSave != nil else { return last ?? Task {} }
        return perform { [weak self] in await self?.saveNow() ?? () }
    }

    private func saveNow() async {
        // The person may have decided, or written, something else since it was asked.
        guard let file, let (expected, new) = note.toSave else { return }
        guard new.data != expected.data else {
            note.hadNothingToSave()
            saveDraft()
            onChange?()
            return
        }
        saveDraft()
        isSaving = true
        onChange?()
        let temporary = temporary, writer = disk.writer(file)
        let result = await ask { () -> Result<UserFile.Version, UserFile.Problem> in
            func replace(through temporary: String) -> Result<UserFile.Version, UserFile.Problem> {
                do throws(UserFile.Problem) {
                    return .success(try writer.replace(expected.data, with: new.data, temporary: temporary))
                } catch {
                    return .failure(error)
                }
            }
            let result = replace(through: temporary)
            // Something that is not ours to take away has that name.
            return result == .failure(.taken) ? replace(through: ".nexo-\(UUID().uuidString.lowercased()).tmp") : result
        }
        isSaving = false
        let mustRead = note.saved(result)
        saveDraft()
        if case .success = result {
            if note.toSave != nil, pause == nil { saveSoon() }
            if isBesideWaiting { await readAgain() }
        } else {
            if mustRead { await readAgain() }
            if !isClosed, note.toSave != nil {
                pause?.cancel()
                pause = save(after: Self.retryPause)
            }
        }
        onChange?()
    }

    // MARK: Draft

    /// The one on the disk of Nexo.
    private var saved: Draft?

    /// Leaves on that disk what is on the screen and not in the file, or nothing.
    private func saveDraft() {
        guard note.needsDraft, let text = note.text else {
            guard saved != nil else { return isDraftMissing = false }
            // One that stays would come back, and is taken away with the next change.
            if drafts.remove(id) { saved = nil }
            return isDraftMissing = false
        }
        let base = !note.isEdited ? nil : note.base.map { Draft.Digest($0.text.data) } ?? saved?.base ?? Draft.Digest(Data())
        let draft = Draft(id: id, file: reference, data: text.data, base: base, isExpected: isHeld || isKept)
        guard draft != saved else { return isDraftMissing = false }
        isDraftMissing = (try? drafts.write(draft)) == nil
        if !isDraftMissing { saved = draft }
    }

    /// Nobody chose yet what to do with the one of a window that the person left on purpose.
    private var isKept: Bool { note.conflict == .restored(byAccident: false) }

    // MARK: What the person decides

    /// See `MarkdownNote.takeOther` and `keepText`.
    public func takeOther(seen: MarkdownText) -> Bool { decide { $0.takeOther(seen: seen) } }
    public func keepText(seen: MarkdownText) -> Bool {
        let isBeside = note.conflict == .beside
        return decide {
            guard $0.keepText(seen: seen) else { return false }
            if isBeside { refused = seen.data }
            return true
        }
    }

    private func decide(_ choice: (inout MarkdownNote) -> Bool) -> Bool {
        let mustRead = isBesideWaiting || note.conflict == .beside
        guard !isHeld, !isClosed, choice(&note) else { return false }
        if mustRead { isBesideWaiting = true }
        save()
        // The next thing to decide, or nothing with that name anymore.
        if mustRead { _ = perform { [weak self] in await self?.readAgain() } }
        onChange?()
        return true
    }

    public func sawUpdate() {
        guard note.wasUpdated else { return }
        note.sawUpdate()
        onChange?()
    }

    /// Never over another file. `nil` when it has the new name.
    public func rename(to name: String) async -> UserFile.Problem? {
        await perform { [weak self] () -> UserFile.Problem? in
            guard let self, !isClosed, let file, let reference = reference.renamed(to: name) else { return .badName }
            guard name != file.name else { return nil }
            let result = await ask { () -> Result<UserFile, UserFile.Problem> in
                do throws(UserFile.Problem) { return .success(try file.renamed(to: name)) } catch { return .failure(error) }
            }
            switch result {
            case .success(let file): move(to: file, reference)
            case .failure(let problem): return problem
            }
            await readAgain()
            return nil
        }.value
    }

    private func move(to file: UserFile, _ reference: FileReference) {
        self.file = file
        self.reference = reference
        saveDraft()
        onMove?(reference)
    }

    /// What the person found that does not have the last that was read here.
    private var candidate: (file: UserFile, reference: FileReference, version: MarkdownNote.Version)?

    /// The person says that the file is now this one. `isOpen` tells of another note that shows it.
    public func locate(_ path: String, isOpen: @escaping (UserFile, UserFile.Identity) -> UUID?) async -> Located {
        await perform { [weak self] () -> Located in
            guard let self, !isClosed else { return .failed(.missing) }
            candidate = nil
            let project = project()
            let result = await ask { () -> Result<(file: UserFile, reference: FileReference, read: UserFile.Version), UserFile.Problem> in
                do throws(UserFile.Problem) { return .success(try MarkdownDisk.open(path, project: project)) } catch {
                    return .failure(error)
                }
            }
            var found = MarkdownNote()
            found.take(result.map(\.read))
            guard case .success(let (file, reference, read)) = result, let version = found.base else {
                return .failed(found.trouble ?? .unreadable)
            }
            if let other = isOpen(file, read.identity) { return .open(other) }
            let known = [note.base?.text, note.text].contains(version.text) || saved?.base == Draft.Digest(read.data)
            guard known || note.text == nil else {
                candidate = (file, reference, version)
                return .other(version.text)
            }
            move(to: file, reference)
            await readAgain()
            return .found
        }.value
    }

    /// The other file it is. What was here goes away: the person saw both.
    public func takeCandidate(seen: MarkdownText) -> Bool {
        guard !isHeld, !isClosed, let candidate, candidate.version.text == seen else { return false }
        self.candidate = nil
        note.start(from: candidate.version)
        move(to: candidate.file, candidate.reference)
        look()
        onChange?()
        return true
    }

    // MARK: The end

    /// Nothing else is watched or told. With `forgetting`, the person took it off the canvas, and its draft goes too.
    public func close(forgetting: Bool = false) {
        rest()
        [pause, limit].forEach { $0?.cancel() }
        isClosed = true
        if forgetting, saved != nil, drafts.remove(id) { saved = nil }
    }
}
