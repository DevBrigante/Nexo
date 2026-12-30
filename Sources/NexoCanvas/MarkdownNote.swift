import Foundation
import NexoStorage

/// A Markdown file as the person sees it: what they have in front of them, what the disk had the last time, and what there is
/// to decide when the two went apart. Nothing here touches the disk, joins two versions or chooses one of them.
public struct MarkdownNote: Equatable, Sendable {
    /// Why the file cannot be read now. What was already read stays.
    public enum Trouble: Equatable, Sendable {
        case missing, denied, tooLarge, notText, unreadable
    }

    /// Why what the person wrote is not in the file yet.
    public enum Failure: Equatable, Sendable {
        case readOnly, noSpace, failed
    }

    /// The person has something that is not in the file, and the file has something they did not see.
    public enum Conflict: Equatable, Sendable {
        case outside
        /// Once more, after the first time that they were told.
        case again
        /// What they had written when the window ended, which nobody looked at since. The file may be just as it was.
        case restored(byAccident: Bool)
        /// A window ended just as Nexo put a version in the file, and what another program had written there was left beside it.
        case beside
    }

    public struct Version: Equatable, Sendable {
        public let text: MarkdownText
        public let identity: UserFile.Identity
        public let isWritable: Bool

        /// `nil` when it is not text.
        public init?(_ version: UserFile.Version) {
            guard let text = MarkdownText(version.data) else { return nil }
            self.text = text
            identity = version.identity
            isWritable = version.isWritable
        }
    }

    /// What the file had the last time that it was read or written, and that the person has seen.
    public private(set) var base: Version?
    /// `nil` until there is something to show.
    public private(set) var text: MarkdownText?
    public private(set) var trouble: Trouble?
    public private(set) var failure: Failure?
    /// What the file has now, when it is for the person to choose.
    public private(set) var other: Version?
    public private(set) var conflict: Conflict?
    /// The file has what it had when the text of the window that ended was written.
    private var isAsDraftLeftIt = false
    /// Somebody else changed the file, and this shows it already.
    public private(set) var wasUpdated = false

    public init() {}

    /// What was on the screen when the window ended, until the file is read. `byAccident` is of what the person had written,
    /// and is `nil` when it was all in the file.
    public init(_ text: MarkdownText, byAccident: Bool?) {
        self.text = text
        conflict = byAccident.map { .restored(byAccident: $0) }
    }

    /// Something else changed the file, and the person did not see it yet.
    public var isChangedOutside: Bool {
        switch conflict {
        case nil: false
        case .restored: !isAsDraftLeftIt
        case .outside, .again, .beside: true
        }
    }

    /// The person has something that is not in the file.
    public var isEdited: Bool {
        guard let base else { return conflict != nil }
        return text != base.text
    }
    /// What is on the screen would be lost with the window.
    public var needsDraft: Bool { text != nil && (isEdited || trouble != nil) }
    public var isReadOnly: Bool { base?.isWritable == false }
    public var mayWrite: Bool { text != nil && base?.isWritable == true && trouble != .notText && trouble != .tooLarge }

    /// What to put in the file, and what it has to have until then. `nil` with nothing to save, or while that is not Nexo's to
    /// decide.
    public var toSave: (expected: MarkdownText, new: MarkdownText)? {
        guard let base, let text, isEdited, base.isWritable, trouble == nil, conflict == nil else { return nil }
        return (base.text, text)
    }

    // MARK: The person

    /// `true` if something changed.
    public mutating func write(_ new: String, edits: [Note.Edit] = []) -> Bool {
        guard mayWrite, let base, var after = text, !after.text.utf8.elementsEqual(new.utf8) else { return false }
        after.write(new, edits: edits)
        // Back to what the file has, whatever went on meanwhile.
        text = after.text.utf8.elementsEqual(base.text.text.utf8) ? base.text : after
        wasUpdated = false
        return true
    }

    /// `seen` is what the person was looking at when they chose. False when the file has something else by now.
    public mutating func takeOther(seen: MarkdownText) -> Bool {
        guard let other, trouble == nil, other.text == seen else { return false }
        if conflict != .beside { base = other }
        text = other.text
        settle()
        return true
    }

    /// What they wrote goes over what they saw, with the next save.
    public mutating func keepText(seen: MarkdownText) -> Bool {
        guard let other, trouble == nil, other.text == seen else { return false }
        if conflict != .beside { base = other }
        settle()
        return true
    }

    private mutating func settle() {
        other = nil
        conflict = nil
        failure = nil
        wasUpdated = false
        isAsDraftLeftIt = false
    }

    /// What there is to save would leave the file just as it is.
    mutating func hadNothingToSave() {
        if let base { text = base.text }
        settle()
    }

    /// The person found where it is now, and what is there takes the place of all that was here.
    public mutating func start(from version: Version) {
        base = version
        text = version.text
        trouble = nil
        settle()
    }

    /// The person had time to read that the file was changed.
    public mutating func sawUpdate() { wasUpdated = false }

    // MARK: The disk

    /// `isAsDraftLeftIt` is of the file, when this started with the text of another window. See `Conflict.beside` for the other.
    public mutating func take(
        _ result: Result<UserFile.Version, UserFile.Problem>, isAsDraftLeftIt: Bool = false, beside: Version? = nil
    ) {
        switch result {
        case .success(let read):
            guard let version = Version(read) else { return trouble = .notText }
            let wasBeside = conflict == .beside
            if wasBeside {
                other = nil
                conflict = nil
            }
            take(version, isAsDraftLeftIt)
            // One thing to decide at a time, and first what is in the file.
            if let beside, conflict == nil, wasBeside || !isEdited, beside.text != text {
                other = beside
                conflict = .beside
            }
        case .failure(let problem):
            trouble = switch problem {
            case .missing, .badName: .missing
            case .denied: .denied
            case .tooLarge: .tooLarge
            default: .unreadable
            }
        }
    }

    private mutating func take(_ version: Version, _ isAsDraftLeftIt: Bool) {
        trouble = nil
        // The person, or somebody else, let the file be changed again.
        if failure == .readOnly, isReadOnly, version.isWritable { failure = nil }
        // Also when the same bytes were written in another way.
        if text.map({ $0 == version.text || $0.data == version.text.data }) ?? true {
            text = version.text
            base = version
            settle(keepingUpdate: true)
        } else if version.text == base?.text {
            base = version
            other = nil
            conflict = nil
        } else if !isEdited {
            start(from: version)
            wasUpdated = true
        } else {
            if let other {
                if other.text != version.text { conflict = .again }
            } else if conflict == nil {
                conflict = .outside
            } else {
                self.isAsDraftLeftIt = isAsDraftLeftIt
            }
            other = version
        }
    }

    private mutating func settle(keepingUpdate: Bool) {
        let updated = wasUpdated
        settle()
        wasUpdated = keepingUpdate && updated
    }

    /// The person may have gone on writing since it went to the disk. True when the file has to be read again before anything
    /// else.
    public mutating func saved(_ result: Result<UserFile.Version, UserFile.Problem>) -> Bool {
        switch result {
        case .success(let written):
            guard let version = Version(written) else { return true }
            base = version
            if text?.data == version.text.data { text = version.text }
            settle()
            return false
        case .failure(.changed): return true
        case .failure(.missing), .failure(.badName): trouble = .missing
        case .failure(.denied): trouble = .denied
        case .failure(.readOnly):
            failure = .readOnly
            // Also when only the folder is closed.
            return true
        case .failure(.noSpace): failure = .noSpace
        case .failure: failure = .failed
        }
        return false
    }
}
