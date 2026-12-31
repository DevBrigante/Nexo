import CryptoKit
import Foundation
import NexoProtocol
import NexoTestSupport
@testable import NexoUpdate
import Synchronization
import Testing

private func validProductionInfo(
    publicKey: String? = Data(repeating: 0x22, count: 32).base64EncodedString(),
    feedURL: String? = "https://updates.example.invalid/nexo/appcast.xml"
) -> [String: Any] {
    var info: [String: Any] = [
        "NexoChannel": "production",
        "CFBundleIdentifier": "local.nexo.desktop",
        "SURequireSignedFeed": true,
        "SUVerifyUpdateBeforeExtraction": true,
        "SURequireFeedBundleIdentifier": true,
        "SUSignedFeedFailureExpirationInterval": 0,
        "SUAllowsKeyRotationBeforeExtraction": false,
        "SUAllowsPackageUpdates": false,
        "SUAllowsAutomaticUpdates": false,
        "SUEnableAutomaticChecks": false,
        "SUEnableSystemProfiling": false,
    ]
    if let publicKey { info["SUPublicEDKey"] = publicKey }
    if let feedURL { info["SUFeedURL"] = feedURL }
    return info
}

@Suite struct UpdateConfigurationTests {
    @Test func `without a public key or feed URL the updater stays disabled`() {
        #expect(UpdateConfiguration.from(info: validProductionInfo(publicKey: nil, feedURL: nil)) == nil)
        #expect(UpdateConfiguration.from(info: validProductionInfo(publicKey: nil)) == nil)
        #expect(UpdateConfiguration.from(info: validProductionInfo(feedURL: nil)) == nil)
        #expect(UpdateConfiguration.from(info: nil) == nil)
    }

    @Test func `valid production configuration is accepted`() throws {
        let key = Data(repeating: 0x42, count: 32).base64EncodedString()
        let config = try #require(UpdateConfiguration.from(info: validProductionInfo(publicKey: key)))
        #expect(config.bundleIdentifier == "local.nexo.desktop")
        #expect(config.publicEDKey == key)
        #expect(config.feedURL.absoluteString == "https://updates.example.invalid/nexo/appcast.xml")
    }

    @Test(arguments: [
        "",
        "short",
        Data(repeating: 0x11, count: 31).base64EncodedString(),
        Data(repeating: 0x11, count: 33).base64EncodedString(),
        " " + Data(repeating: 0x11, count: 32).base64EncodedString(),
    ])
    func `invalid Ed25519 public keys disable updates`(badKey: String) {
        #expect(UpdateConfiguration.from(info: validProductionInfo(publicKey: badKey)) == nil)
    }

    @Test(arguments: [
        "",
        "http://updates.example.invalid/appcast.xml",
        "file:///Applications/appcast.xml",
        "https:///missing-host",
        "https://updates.example.invalid/has space/appcast.xml",
    ])
    func `non-HTTPS or malformed feed URLs disable updates`(badFeed: String) {
        #expect(UpdateConfiguration.from(info: validProductionInfo(feedURL: badFeed)) == nil)
    }

    @Test func `any weakened Sparkle security flag or non-production channel disables updates`() {
        let tampering: [(String, Any)] = [
            ("NexoChannel", "staging"),
            ("NexoChannel", "debug"),
            ("CFBundleIdentifier", "local.nexo.staging"),
            ("SURequireSignedFeed", false),
            ("SUVerifyUpdateBeforeExtraction", false),
            ("SURequireFeedBundleIdentifier", false),
            ("SUSignedFeedFailureExpirationInterval", 60),
            ("SUSignedFeedFailureExpirationInterval", false),
            ("SUAllowsKeyRotationBeforeExtraction", true),
            ("SUAllowsPackageUpdates", true),
            ("SUAllowsAutomaticUpdates", true),
            ("SUEnableAutomaticChecks", true),
            ("SUEnableSystemProfiling", true),
        ]
        for (key, value) in tampering {
            var info = validProductionInfo()
            info[key] = value
            #expect(UpdateConfiguration.from(info: info) == nil, "expected rejection when \(key) = \(value)")
        }
    }
}

@Suite struct UpdateHelperProtocolTests {
    @Test func `valid events decode and commands encode cleanly`() throws {
        let foundLine = Data(#"{"event":"found","version":"0.3.0","notes":"Correções gerais"}"#.utf8)
        let release = try #require(UpdateRelease(version: "0.3.0", notes: "Correções gerais"))
        #expect(UpdateHelperProtocol.decodeEvent(foundLine) == .some(.found(release)))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"noUpdate"}"#.utf8)) == .some(.noUpdate))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"progress","received":100,"total":200}"#.utf8))
            == .some(.progress(received: 100, total: 200)))
        // Progress without Content-Length (total == 0) is accepted to keep long downloads alive.
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"progress","received":262144,"total":0}"#.utf8))
            == .some(.progress(received: 262_144, total: 0)))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"downloaded","version":"0.3.0"}"#.utf8))
            == .some(.downloaded(version: "0.3.0")))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"verified"}"#.utf8)) == .some(.verified))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"handoff"}"#.utf8)) == .some(.handoff))
        #expect(UpdateHelperProtocol.decodeEvent(Data(#"{"event":"error","code":"badPackage"}"#.utf8))
            == .some(.error(.badPackage)))

        let encoded = try #require(UpdateHelperCommand.download(version: "0.3.0").encodeLine())
        #expect(encoded.last == 0x0A)
        #expect(UpdateHelperCommand.download(version: "../evil").encodeLine() == nil)
    }

    @Test func `hostile or malformed helper lines are rejected`() {
        let oversized = Data(repeating: UInt8(ascii: "a"), count: UpdateHelperProtocol.maxLineBytes + 1)
        let hostile: [Data] = [
            Data(),
            oversized,
            Data("not json".utf8),
            Data(#"{"event":"unknown"}"#.utf8),
            Data(#"{"event":"none"}"#.utf8),
            Data(#"{"event":"noUpdate","extra":1}"#.utf8),
            Data(#"{"event":"found","version":"../bad"}"#.utf8),
            Data(#"{"event":"found","version":"0.3.0","notes":123}"#.utf8),
            Data(#"{"event":"progress","received":-1,"total":10}"#.utf8),
            Data(#"{"event":"progress","received":11,"total":10}"#.utf8),
            Data(#"{"event":"progress","received":1,"total":-5}"#.utf8),
            Data(#"{"event":"progress","received":true,"total":10}"#.utf8),
            Data(#"{"event":"downloaded","version":"bad version"}"#.utf8),
            Data(#"{"event":"verified","extra":true}"#.utf8),
            Data(#"{"event":"handoff","extra":true}"#.utf8),
        ]
        for line in hostile {
            #expect(UpdateHelperProtocol.decodeEvent(line) == nil)
        }
    }
}

@Suite struct UpdateSignatureVerifierTests {
    @Test func `validates real Ed25519 signature and rejects 1-byte tamper, wrong key, wrong length, and symlink`() throws {
        let folder = TestFolder.new("ed25519-verify")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let signingKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let dmgData = Data("synthetic-nexo-dmg-payload-0.3.0".utf8)
        let signature = try signingKey.signature(for: dmgData)

        let dmgURL = folder.appending(path: "Nexo.dmg")
        try dmgData.write(to: dmgURL)

        // Valid DMG passes.
        #expect(UpdateSignatureVerifier.verify(
            file: dmgURL,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))

        // Wrong key is rejected.
        #expect(!UpdateSignatureVerifier.verify(
            file: dmgURL,
            publicKey: otherKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))

        // Mismatched expected length is rejected.
        #expect(!UpdateSignatureVerifier.verify(
            file: dmgURL,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count + 1)
        ))

        // Symlink is rejected via O_NOFOLLOW.
        let linkURL = folder.appending(path: "link.dmg")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: dmgURL)
        #expect(!UpdateSignatureVerifier.verify(
            file: linkURL,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))

        // Flipping 1 byte in the DMG is rejected.
        var tampered = dmgData
        tampered[0] ^= 0x01
        let tamperedURL = folder.appending(path: "Nexo-tampered.dmg")
        try tampered.write(to: tamperedURL)
        #expect(!UpdateSignatureVerifier.verify(
            file: tamperedURL,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(tampered.count)
        ))
    }

    @Test func `locates and verifies Sparkle 3-level PersistentDownloads layout and rejects tamper or symlinks at every level`() throws {
        let fm = FileManager.default
        let root = TestFolder.new("persistent-downloads-3level")
        let downloads = root.appending(path: "PersistentDownloads")
        let outside = root.appending(path: "outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let signingKey = Curve25519.Signing.PrivateKey()
        let dmgData = Data("sparkle-2.11.2-three-level-archive-bytes".utf8)
        let signature = try signingKey.signature(for: dmgData)

        // 1. Valid 3-level layout: PersistentDownloads/<token>/<Nexo 0.3.0>/<suggestedFilename>
        // Note: filename intentionally differs from any URL path component (uses response suggestedFilename).
        let tokenDir = downloads.appending(path: "abc123token")
        let versionDir = tokenDir.appending(path: "Nexo 0.3.0")
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        let dmgURL = versionDir.appending(path: "Suggested-Release-Package.dmg")
        try dmgData.write(to: dmgURL)

        let located = try #require(UpdateSignatureVerifier.locateDownloadedArchive(in: downloads))
        #expect(located.file.standardizedFileURL == dmgURL.standardizedFileURL)
        #expect(located.tokenDirectory.standardizedFileURL == tokenDir.standardizedFileURL)
        #expect(UpdateSignatureVerifier.verifyDownloadedArchive(
            in: downloads,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))

        // 2. Flipping 1 byte inside the 3-level layout fails verification.
        var flipped = dmgData
        flipped[flipped.count - 1] ^= 0x01
        try flipped.write(to: dmgURL)
        #expect(!UpdateSignatureVerifier.verifyDownloadedArchive(
            in: downloads,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))
        try dmgData.write(to: dmgURL)

        // 3. Ambiguous second regular file is rejected.
        let extraFile = versionDir.appending(path: "extra.dmg")
        try dmgData.write(to: extraFile)
        #expect(UpdateSignatureVerifier.locateDownloadedArchive(in: downloads) == nil)
        try fm.removeItem(at: extraFile)

        // 4. Symlink at level 3 (<arquivo>) is rejected.
        let externalFile = outside.appending(path: "real.dmg")
        try dmgData.write(to: externalFile)
        try fm.removeItem(at: dmgURL)
        try fm.createSymbolicLink(at: dmgURL, withDestinationURL: externalFile)
        #expect(UpdateSignatureVerifier.locateDownloadedArchive(in: downloads) == nil)
        #expect(!UpdateSignatureVerifier.verifyDownloadedArchive(
            in: downloads,
            publicKey: signingKey.publicKey.rawRepresentation,
            signature: signature,
            expectedLength: UInt64(dmgData.count)
        ))

        // 5. Symlink at level 2 (<Nexo versão>) is rejected.
        let externalVersionDir = outside.appending(path: "Nexo 0.3.0")
        try fm.createDirectory(at: externalVersionDir, withIntermediateDirectories: true)
        try dmgData.write(to: externalVersionDir.appending(path: "Suggested.dmg"))
        try fm.removeItem(at: versionDir)
        try fm.createSymbolicLink(at: versionDir, withDestinationURL: externalVersionDir)
        #expect(UpdateSignatureVerifier.locateDownloadedArchive(in: downloads) == nil)

        // 6. Symlink at level 1 (<token>) is rejected.
        let externalTokenDir = outside.appending(path: "token-ext")
        try fm.createDirectory(at: externalTokenDir.appending(path: "Nexo 0.3.0"), withIntermediateDirectories: true)
        try dmgData.write(to: externalTokenDir.appending(path: "Nexo 0.3.0/Suggested.dmg"))
        try fm.removeItem(at: tokenDir)
        try fm.createSymbolicLink(at: tokenDir, withDestinationURL: externalTokenDir)
        #expect(UpdateSignatureVerifier.locateDownloadedArchive(in: downloads) == nil)
    }
}

private final class FakeHelperSession: UpdateHelperSession, @unchecked Sendable {
    struct State {
        var alive = true
        var sent: [UpdateHelperCommand] = []
        var replies: [Result<UpdateHelperEvent, UpdateFailure>]
        var terminated = false
        var detached = false
    }

    private let state: Mutex<State>
    private let onNext: (@Sendable () async -> Void)?

    init(
        replies: [Result<UpdateHelperEvent, UpdateFailure>],
        onNext: (@Sendable () async -> Void)? = nil
    ) {
        state = Mutex(State(replies: replies))
        self.onNext = onNext
    }

    var isAlive: Bool { state.withLock { $0.alive && !$0.terminated && !$0.detached } }
    var sent: [UpdateHelperCommand] { state.withLock { $0.sent } }
    var terminated: Bool { state.withLock { $0.terminated } }
    var detached: Bool { state.withLock { $0.detached } }

    func send(_ command: UpdateHelperCommand) throws(UpdateFailure) {
        let canSend = state.withLock { current -> Bool in
            guard current.alive, !current.terminated, !current.detached else { return false }
            current.sent.append(command)
            return true
        }
        guard canSend else { throw .interrupted }
    }

    func nextEvent(timeout: Duration) async throws(UpdateFailure) -> UpdateHelperEvent {
        if let onNext { await onNext() }
        let next = state.withLock { current -> Result<UpdateHelperEvent, UpdateFailure> in
            guard !current.terminated else { return .failure(.interrupted) }
            guard !current.replies.isEmpty else { return .failure(.interrupted) }
            return current.replies.removeFirst()
        }
        return try next.get()
    }

    func terminate() {
        state.withLock {
            $0.terminated = true
            $0.alive = false
        }
    }

    func detachAfterHandoff() {
        state.withLock {
            $0.detached = true
        }
    }
}

private final class FakeLauncher: UpdateHelperLauncher, @unchecked Sendable {
    private let sessions: Mutex<[FakeHelperSession]>

    init(_ sessions: [FakeHelperSession]) {
        self.sessions = Mutex(sessions)
    }

    func launch() async throws(UpdateFailure) -> any UpdateHelperSession {
        let next = sessions.withLock { list -> FakeHelperSession? in
            list.isEmpty ? nil : list.removeFirst()
        }
        guard let next else { throw .installation }
        return next
    }
}

private struct FakePreflight: UpdatePreflightChecker {
    var checkFailure: UpdateFailure?
    var swapFailure: UpdateFailure?

    func check(bundleURL: URL, expectedBytes: Int64) throws(UpdateFailure) {
        if let checkFailure { throw checkFailure }
    }

    func checkAtomicSwap(bundleURL: URL) throws(UpdateFailure) {
        if let swapFailure { throw swapFailure }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SparkleUpdateEngineTests {
    private let config = UpdateConfiguration(
        bundleIdentifier: "local.nexo.desktop",
        feedURL: URL(string: "https://updates.example.invalid/appcast.xml")!,
        publicEDKey: Data(repeating: 0x33, count: 32).base64EncodedString()
    )
    private let appURL = URL(filePath: "/Applications/Nexo.app")

    @Test func `search returns only strictly newer releases, handles noUpdate cleanly, and terminates helper`() async throws {
        let newer = try #require(UpdateRelease(version: "0.3.0", notes: "Novidades"))
        let same = try #require(UpdateRelease(version: "0.2.0"))
        let older = try #require(UpdateRelease(version: "0.1.9"))

        let s1 = FakeHelperSession(replies: [.success(.found(newer))])
        let s2 = FakeHelperSession(replies: [.success(.found(same))])
        let s3 = FakeHelperSession(replies: [.success(.found(older))])
        let s4 = FakeHelperSession(replies: [.success(.noUpdate)])
        let engine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([s1, s2, s3, s4]), preflightChecker: FakePreflight()
        )

        #expect(try await engine.search() == newer)
        #expect(s1.sent == [.search] && s1.terminated && !s1.detached)
        #expect(try await engine.search() == nil)
        #expect(s2.terminated)
        #expect(try await engine.search() == nil)
        #expect(s3.terminated)
        #expect(try await engine.search() == nil)
        #expect(s4.sent == [.search] && s4.terminated && !s4.detached)
    }

    @Test func `download handles unknown Content-Length progress and discard keeps package inert`() async throws {
        let release = try #require(UpdateRelease(version: "0.3.0"))
        let session = FakeHelperSession(replies: [
            .success(.progress(received: 131_072, total: 0)),
            .success(.progress(received: 5_000_000, total: 10_000_000)),
            .success(.progress(received: 10_000_000, total: 10_000_000)),
            .success(.downloaded(version: "0.3.0")),
            .success(.verified),
        ])
        let engine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([session]), preflightChecker: FakePreflight()
        )
        let id = UUID()
        var reported: [(Int64, Int64)] = []
        try await engine.download(release, as: id) { received, total in
            reported.append((received, total))
        }
        #expect(reported.count == 2)
        #expect(reported.last?.0 == 10_000_000 && reported.last?.1 == 10_000_000)
        #expect(session.isAlive && !session.terminated && !session.detached)
        #expect(session.sent == [.download(version: "0.3.0")])

        try await engine.verify(id)
        try await engine.preflight(id)
        #expect(session.sent == [.download(version: "0.3.0"), .verify])
        #expect(!session.sent.contains(.install))

        engine.discard(id)
        engine.discard(id)
        #expect(session.terminated && !session.detached)
        #expect(!session.sent.contains(.install))
    }

    @Test func `verify failure from tampered DMG terminates helper and blocks install`() async throws {
        let release = try #require(UpdateRelease(version: "0.3.0"))
        let session = FakeHelperSession(replies: [
            .success(.downloaded(version: "0.3.0")),
            .success(.error(.badPackage)),
        ])
        let engine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([session]), preflightChecker: FakePreflight()
        )
        let id = UUID()
        try await engine.download(release, as: id) { _, _ in }
        await #expect(throws: UpdateFailure.badPackage) {
            try await engine.verify(id)
        }
        #expect(session.terminated && !session.detached)
        #expect(!session.sent.contains(.install))
    }

    @Test func `install requires atomic swap support and detaches the helper only after handoff`() async throws {
        let release = try #require(UpdateRelease(version: "0.3.0"))
        let blockedSession = FakeHelperSession(replies: [
            .success(.downloaded(version: "0.3.0")),
            .success(.verified),
        ])
        let blockedEngine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([blockedSession]),
            preflightChecker: FakePreflight(checkFailure: nil, swapFailure: .installation)
        )
        let blockedID = UUID()
        try await blockedEngine.download(release, as: blockedID) { _, _ in }
        try await blockedEngine.verify(blockedID)
        await #expect(throws: UpdateFailure.installation) {
            try await blockedEngine.install(blockedID)
        }
        #expect(!blockedSession.sent.contains(.install))

        let goodSession = FakeHelperSession(replies: [
            .success(.downloaded(version: "0.3.0")),
            .success(.verified),
            .success(.handoff),
        ])
        let goodEngine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([goodSession]), preflightChecker: FakePreflight()
        )
        let goodID = UUID()
        try await goodEngine.download(release, as: goodID) { _, _ in }
        try await goodEngine.verify(goodID)
        try await goodEngine.preflight(goodID)
        try await goodEngine.install(goodID)
        #expect(goodSession.sent == [.download(version: "0.3.0"), .verify, .install])
        #expect(goodSession.detached && !goodSession.terminated)
    }

    @Test func `preflight failure for low space or access preserves the verified inert package for retry`() async throws {
        let release = try #require(UpdateRelease(version: "0.3.0"))
        let session = FakeHelperSession(replies: [
            .success(.downloaded(version: "0.3.0")),
            .success(.verified),
        ])
        let engine = SparkleUpdateEngine(
            bundleURL: appURL, configuration: config, currentVersion: "0.2.0",
            launcher: FakeLauncher([session]),
            preflightChecker: FakePreflight(checkFailure: .noSpace, swapFailure: nil)
        )
        let id = UUID()
        try await engine.download(release, as: id) { _, _ in }
        try await engine.verify(id)
        await #expect(throws: UpdateFailure.noSpace) {
            try await engine.preflight(id)
        }
        #expect(session.isAlive && !session.terminated)
        engine.discard(id)
        #expect(session.terminated)
    }
}
