import Foundation

/// Untrusted display data. The engine remains responsible for identifying the exact release and verifying its origin.
public struct UpdateRelease: Equatable, Sendable {
    public let version: String
    public let notes: String

    /// Numeric bundle versions, compared component by component. Missing minor or patch means zero.
    /// Unknown formats and numbers outside the supported range cannot authorize an update.
    public func isNewer(than current: String) -> Bool {
        func components(_ text: String) -> [UInt64]? {
            guard text.utf8.count <= 32 else { return nil }
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return nil }
            var numbers = [UInt64](repeating: 0, count: 3)
            for (index, part) in parts.enumerated() {
                guard part.utf8.allSatisfy({ (48...57).contains($0) }), let value = UInt64(part) else { return nil }
                numbers[index] = value
            }
            return numbers
        }
        guard let installed = components(current), let offered = components(version) else { return false }
        return installed.lexicographicallyPrecedes(offered)
    }

    public init?(version: String, notes: String = "") {
        guard version.utf8.count <= 32, let first = version.utf8.first, (48...57).contains(first),
              version.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  || $0 == 46 || $0 == 45 || $0 == 43 }) else { return nil }
        self.version = version
        // Bound the work even for a single grapheme with thousands of combining marks.
        let scalars = notes.unicodeScalars.prefix(8192).filter {
            $0 == "\n" || (!CharacterSet.controlCharacters.contains($0) && !$0.properties.isDefaultIgnorableCodePoint
                && !CharacterSet.newlines.contains($0))
        }
        self.notes = String(String.UnicodeScalarView(scalars)).split(separator: "\n").prefix(128)
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum UpdateFailure: String, Error, Sendable {
    case interrupted, badPackage, noSpace, noAccess, installation
}

/// An opaque package ID belongs to one download attempt. No file paths cross this boundary.
/// Cancellation of the calling task cancels the operation, including a search in another process.
/// Download, verification and preflight MUST leave the package inert, even on normal or unexpected app exit.
/// Only an explicit install after successful shutdown authorizes replacement. Ordinary quit never installs.
/// The engine owns all files. It cleans up unused packages on exit and sweeps leftovers on the next launch
/// once no earlier installer is still running.
@MainActor
public protocol UpdateEngine: AnyObject {
    /// Return only releases for which isNewer(than:) is true for the installed version.
    func search() async throws(UpdateFailure) -> UpdateRelease?
    func download(
        _ release: UpdateRelease, as package: UUID,
        progress: @escaping @MainActor (_ receivedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws(UpdateFailure)
    func verify(_ package: UUID) async throws(UpdateFailure)
    /// Check free space and permission to replace the running app, including for a retained package.
    func preflight(_ package: UUID) async throws(UpdateFailure)
    /// The window will not use this ID again. Stop work and discard even partial or late results. Idempotent.
    func discard(_ package: UUID)
    /// Hand off to the installer. The window exits on return, failure, timeout or system shutdown.
    /// Cancellation before return prevents replacement; if it can no longer be stopped, the installer replaces
    /// only while Nexo is closed and gives up if Nexo opens again.
    /// Replacement MUST be atomic, leaving either the old or the new app intact even across system shutdown.
    /// Only one installer may exist at a time; a new attempt waits for or stops the previous one.
    func install(_ package: UUID) async throws(UpdateFailure)
}
