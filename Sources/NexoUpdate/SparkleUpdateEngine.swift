import Foundation

/// Production `UpdateEngine` backed by the isolated `NexoUpdater` Sparkle 2.11.2 helper.
///
/// Guarantees:
/// - All network, appcast, DMG, and Sparkle operations stay in the dedicated helper process.
/// - Downloads pause in the helper's pre-extraction hook (`willExtractUpdate:`), keeping packages
///   completely inert across ordinary quit, cancel, crash, or system exit.
/// - Atomic swap (`NSURLVolumeSupportsSwapRenamingKey`) is checked both during `preflight` and
///   immediately before `install` handoff.
/// - Only one installer may be handed off at a time.
@MainActor
public final class SparkleUpdateEngine: UpdateEngine {
    private struct ActivePackage {
        let id: UUID
        let release: UpdateRelease
        let session: any UpdateHelperSession
        var verified: Bool
        var expectedBytes: Int64
    }

    public let bundleURL: URL
    public let configuration: UpdateConfiguration
    public let currentVersion: String

    private let launcher: any UpdateHelperLauncher
    private let preflightChecker: any UpdatePreflightChecker
    private let searchTimeout: Duration
    private let downloadStepTimeout: Duration
    private let verifyTimeout: Duration
    private let installHandoffTimeout: Duration

    private var activeSearch: (any UpdateHelperSession)?
    private var activePackage: ActivePackage?
    private var installInFlight = false

    public convenience init?(
        bundleURL: URL,
        configuration: UpdateConfiguration,
        currentVersion: String
    ) {
        guard let launcher = LiveUpdateHelperLauncher(bundleURL: bundleURL) else { return nil }
        self.init(
            bundleURL: bundleURL,
            configuration: configuration,
            currentVersion: currentVersion,
            launcher: launcher,
            preflightChecker: LiveUpdatePreflightChecker()
        )
    }

    package init(
        bundleURL: URL,
        configuration: UpdateConfiguration,
        currentVersion: String,
        launcher: any UpdateHelperLauncher,
        preflightChecker: any UpdatePreflightChecker,
        searchTimeout: Duration = .seconds(30),
        downloadStepTimeout: Duration = .seconds(60),
        verifyTimeout: Duration = .seconds(15),
        installHandoffTimeout: Duration = .seconds(25)
    ) {
        self.bundleURL = bundleURL
        self.configuration = configuration
        self.currentVersion = currentVersion
        self.launcher = launcher
        self.preflightChecker = preflightChecker
        self.searchTimeout = searchTimeout
        self.downloadStepTimeout = downloadStepTimeout
        self.verifyTimeout = verifyTimeout
        self.installHandoffTimeout = installHandoffTimeout
    }

    private func receive(
        from session: any UpdateHelperSession,
        timeout: Duration
    ) async throws(UpdateFailure) -> UpdateHelperEvent {
        let result: Result<UpdateHelperEvent, UpdateFailure> = await withTaskCancellationHandler {
            do throws(UpdateFailure) {
                return .success(try await session.nextEvent(timeout: timeout))
            } catch {
                return .failure(error)
            }
        } onCancel: {
            session.terminate()
        }
        return try result.get()
    }

    public func search() async throws(UpdateFailure) -> UpdateRelease? {
        activeSearch?.terminate()
        activeSearch = nil

        guard !Task.isCancelled else { throw .interrupted }
        let session = try await launcher.launch()
        if Task.isCancelled {
            session.terminate()
            throw .interrupted
        }
        activeSearch = session
        defer {
            session.terminate()
            if activeSearch === session { activeSearch = nil }
        }

        try session.send(.search)
        let event = try await receive(from: session, timeout: searchTimeout)

        switch event {
        case .found(let release):
            return release.isNewer(than: currentVersion) ? release : nil
        case .noUpdate:
            return nil
        case .error(let failure):
            throw failure
        case .progress, .downloaded, .verified, .handoff:
            throw .badPackage
        }
    }

    public func download(
        _ release: UpdateRelease,
        as package: UUID,
        progress: @escaping @MainActor (_ receivedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws(UpdateFailure) {
        if let previous = activePackage {
            activePackage = nil
            previous.session.terminate()
        }
        guard release.isNewer(than: currentVersion) else { throw .badPackage }
        guard !Task.isCancelled else { throw .interrupted }

        let session = try await launcher.launch()
        if Task.isCancelled {
            session.terminate()
            throw .interrupted
        }

        var expectedBytes: Int64 = 0
        do throws(UpdateFailure) {
            try session.send(.download(version: release.version))
            var progressCount = 0
            while true {
                guard !Task.isCancelled else { throw .interrupted }
                let event = try await receive(from: session, timeout: downloadStepTimeout)
                switch event {
                case .progress(let received, let total):
                    progressCount += 1
                    guard progressCount <= 10_000 else { throw .badPackage }
                    if total > 0 {
                        expectedBytes = max(expectedBytes, total)
                        progress(received, total)
                    }
                case .downloaded(let version):
                    guard version == release.version else { throw .badPackage }
                    guard !Task.isCancelled else { throw .interrupted }
                    activePackage = ActivePackage(
                        id: package,
                        release: release,
                        session: session,
                        verified: false,
                        expectedBytes: expectedBytes
                    )
                    return
                case .error(let failure):
                    throw failure
                case .found, .noUpdate, .verified, .handoff:
                    throw .badPackage
                }
            }
        } catch {
            session.terminate()
            throw error
        }
    }

    public func verify(_ package: UUID) async throws(UpdateFailure) {
        guard let active = activePackage, active.id == package, active.session.isAlive else {
            throw .badPackage
        }
        let session = active.session
        do throws(UpdateFailure) {
            guard !Task.isCancelled else { throw .interrupted }
            try session.send(.verify)
            let event = try await receive(from: session, timeout: verifyTimeout)
            guard case .verified = event else {
                if case .error(let failure) = event { throw failure }
                throw .badPackage
            }
            guard !Task.isCancelled, activePackage?.id == package else { throw .interrupted }
            activePackage?.verified = true
        } catch {
            if activePackage?.id == package { activePackage = nil }
            session.terminate()
            throw error
        }
    }

    public func preflight(_ package: UUID) async throws(UpdateFailure) {
        guard let active = activePackage, active.id == package, active.verified, active.session.isAlive else {
            throw .badPackage
        }
        guard !Task.isCancelled else { throw .interrupted }
        try preflightChecker.check(bundleURL: bundleURL, expectedBytes: active.expectedBytes)
    }

    public func discard(_ package: UUID) {
        guard let active = activePackage, active.id == package else { return }
        activePackage = nil
        active.session.terminate()
    }

    public func install(_ package: UUID) async throws(UpdateFailure) {
        guard !installInFlight else { throw .installation }
        guard let active = activePackage, active.id == package, active.verified, active.session.isAlive else {
            throw .installation
        }
        guard !Task.isCancelled else {
            discard(package)
            throw .installation
        }

        try preflightChecker.checkAtomicSwap(bundleURL: bundleURL)

        installInFlight = true
        defer { installInFlight = false }

        let session = active.session
        do throws(UpdateFailure) {
            guard !Task.isCancelled else { throw .installation }
            try session.send(.install)
            let event = try await receive(from: session, timeout: installHandoffTimeout)
            guard case .handoff = event else {
                if case .error(let failure) = event { throw failure }
                throw .installation
            }
            activePackage = nil
            session.detachAfterHandoff()
        } catch {
            if activePackage?.id == package { activePackage = nil }
            session.terminate()
            throw error
        }
    }
}
