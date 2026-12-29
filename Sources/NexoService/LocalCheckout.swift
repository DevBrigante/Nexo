import CryptoKit
import Foundation
import NexoProtocol

extension LocalQueries {
    /// Git 2.43 reports the blob size before conversion. Compare the complete framed streams instead of
    /// splitting binary data at that size. A fresh marker prevents file contents from imitating a boundary.
    func verifyCheckout(
        _ selected: [LocalChoice], in root: LocalDirectory, budget: inout LocalBudget
    ) throws -> [UUID: LocalReading] {
        let marker = UUID().uuidString
        var input = Data(), disk = SHA256(), limit = 0
        var originals: [UUID: LocalReading] = [:]
        for choice in selected {
            guard let base = choice.base else { continue }
            let path = choice.file.path
            // The policy excludes control characters. The prefix preserves leading spaces after the OID.
            input.append(contentsOf: "\(base.oid) ./\(path)\n".utf8)
            let header = Data("\(marker) \(base.oid) blob\n".utf8)
            disk.update(data: header)
            guard let name = GitCommand.parts(path).last, let parent = try root.parent(of: path),
                  let original = try parent.read(name, for: .checkout, budget: &budget, consume: { disk.update(data: $0) }),
                  original.reading.stamp.executable == base.executable
            else { throw LocalFilesProblem.reviewRequired }
            disk.update(data: Data([10]))
            originals[choice.file.id] = original.reading
            let size = original.reading.stamp.size
            guard Int.max - limit - size > header.count else { throw WorktreeProblem.other }
            limit += header.count + size + 1
        }
        // A large checkout can take a while to read. Recheck programs and attributes immediately before conversion.
        try checkSettings()
        try checkFilters(selected.map { $0.file.path })
        guard !input.isEmpty else { return originals }
        var converted = SHA256()
        let options = GitCommand.Options(
            settings: settings, stop: worker.stop, input: input, rejectWarnings: true,
            consumeOutput: { converted.update(data: $0) }
        )
        let arguments = ["cat-file", "--batch=\(marker) %(objectname) %(objecttype)", "--filters"]
        do throws(GitCommand.Failure) {
            let result = try worker.git.run(place + arguments, in: folder, until: worker.deadline, limit: limit, options)
            guard result.code == 0 else { throw .killed }
        } catch {
            if error == .tooMuch { throw LocalFilesProblem.reviewRequired }
            throw WorktreeProblem(error)
        }
        guard disk.finalize() == converted.finalize() else { throw LocalFilesProblem.reviewRequired }
        return originals
    }
}
