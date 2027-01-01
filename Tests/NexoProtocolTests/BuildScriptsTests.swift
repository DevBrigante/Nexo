import Foundation
@testable import NexoProtocol
import NexoTestSupport
import Testing

private let scripts = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "scripts")

/// What the scripts write in the bundle of each channel.
@Suite struct InfoPlistTests {
    private func info(_ arguments: String..., environment: [String: String] = [:]) async throws -> [String: Any] {
        let result = try await run(
            "/bin/bash", [scripts.appending(path: "info-plist.sh").path] + arguments, environment: environment
        )
        try #require(result.code == 0, "\(result.output)")
        return try read(Data(result.output.utf8))
    }

    private func read(_ data: Data) throws -> [String: Any] {
        try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test(arguments: zip(AppChannel.allCases, ["local.nexo.desktop", "local.nexo.staging", "local.nexo.debug"]))
    func `the app of a channel says which one it is`(channel: AppChannel, identifier: String) async throws {
        let info = try await info(channel.rawValue, "123")
        #expect(AppChannel(info: info) == channel)
        #expect(info["CFBundleName"] as? String == channel.name)
        #expect(info["CFBundleIdentifier"] as? String == identifier)
        #expect(info["CFBundleVersion"] as? String == "123")
        // The programs are the same in all of them.
        #expect(info["CFBundleExecutable"] as? String == "Nexo")
    }

    @Test func `the version is the same in every channel`() async throws {
        var versions: Set<String> = []
        for channel in AppChannel.allCases {
            versions.insert(try #require(try await info(channel.rawValue, "1")["CFBundleShortVersionString"] as? String))
        }
        let version = try #require(versions.first)
        #expect(versions.count == 1)
        #expect(version.wholeMatch(of: /\d+\.\d+\.\d+/) != nil)
    }

    /// Whoever copies it by hand does not get the app of production.
    @Test func `the file they all come from is of no channel`() throws {
        let info = try read(Data(contentsOf: scripts.appending(path: "Info.plist")))
        #expect(AppChannel(info: info) == .debug)
    }

    @Test(arguments: [["beta", "1"], ["", "1"], ["production"], ["production", ""], ["production", "0"], ["production", "1.2"], []])
    func `an unknown channel or a bad number has no file`(arguments: [String]) async throws {
        let result = try await run("/bin/bash", [scripts.appending(path: "info-plist.sh").path] + arguments)
        #expect(result.code != 0)
        #expect(!result.output.contains("<plist"))
    }

    @Test func `only production writes Sparkle security keys and keeps key and feed optional`() async throws {
        let prod = try await info("production", "42")
        #expect(prod["SURequireSignedFeed"] as? Bool == true)
        #expect(prod["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(prod["SURequireFeedBundleIdentifier"] as? Bool == true)
        #expect(prod["SUSignedFeedFailureExpirationInterval"] as? Int == 0)
        #expect(prod["SUAllowsKeyRotationBeforeExtraction"] as? Bool == false)
        #expect(prod["SUAllowsPackageUpdates"] as? Bool == false)
        #expect(prod["SUAllowsAutomaticUpdates"] as? Bool == false)
        #expect(prod["SUEnableAutomaticChecks"] as? Bool == false)
        #expect(prod["SUEnableSystemProfiling"] as? Bool == false)
        #expect(prod["SUPublicEDKey"] == nil)
        #expect(prod["SUFeedURL"] == nil)

        let validKey = Data(repeating: 0x11, count: 32).base64EncodedString()
        let feed = "https://updates.example.invalid/nexo/appcast.xml"
        let configured = try await info("production", "42", environment: [
            "NEXO_UPDATE_PUBLIC_KEY": validKey,
            "NEXO_UPDATE_FEED_URL": feed,
        ])
        #expect(configured["SUPublicEDKey"] as? String == validKey)
        #expect(configured["SUFeedURL"] as? String == feed)

        for other in [AppChannel.staging, .debug] {
            let otherInfo = try await info(other.rawValue, "42", environment: [
                "NEXO_UPDATE_PUBLIC_KEY": validKey,
                "NEXO_UPDATE_FEED_URL": feed,
            ])
            #expect(!otherInfo.keys.contains { $0.hasPrefix("SU") })
        }
    }

    @Test(arguments: [
        ["NEXO_UPDATE_PUBLIC_KEY": Data(repeating: 0x11, count: 32).base64EncodedString()],
        ["NEXO_UPDATE_FEED_URL": "https://updates.example.invalid/appcast.xml"],
        ["NEXO_UPDATE_PUBLIC_KEY": "not-a-valid-key", "NEXO_UPDATE_FEED_URL": "https://updates.example.invalid/appcast.xml"],
        ["NEXO_UPDATE_PUBLIC_KEY": Data(repeating: 0x11, count: 32).base64EncodedString(), "NEXO_UPDATE_FEED_URL": "http://updates.example.invalid/appcast.xml"],
    ] as [[String: String]])
    func `production rejects partial or invalid update configuration`(environment: [String: String]) async throws {
        let result = try await run(
            "/bin/bash", [scripts.appending(path: "info-plist.sh").path, "production", "42"], environment: environment
        )
        #expect(result.code != 0)
        #expect(!result.output.contains("<plist"))
    }

    @Test(arguments: AppChannel.allCases) func `the address of the feedback is optional in every channel`(channel: AppChannel) async throws {
        let without = try await info(channel.rawValue, "42")
        #expect(without["NexoFeedbackURL"] == nil)
        let address = "https://feedback.example.invalid/send"
        var with = try await info(channel.rawValue, "42", environment: ["NEXO_FEEDBACK_URL": address])
        #expect(with.removeValue(forKey: "NexoFeedbackURL") as? String == address)
        #expect(Set(with.keys) == Set(without.keys))
    }

    @Test(arguments: [
        "http://feedback.example.invalid/send", "https:///send", "https://a.invalid/<b>",
        "feedback.example.invalid",
    ])
    func `an address of the feedback without HTTPS or that would change the file has no file`(address: String) async throws {
        let result = try await run(
            "/bin/bash", [scripts.appending(path: "info-plist.sh").path, "production", "42"], environment: ["NEXO_FEEDBACK_URL": address]
        )
        #expect(result.code != 0)
        #expect(!result.output.contains("<plist") && !result.output.contains(address))
    }
}

@Suite(.serialized) struct BuildNumberTests {
    private let folder = TestFolder.new("build-number")

    @discardableResult private func git(_ arguments: String..., in place: URL? = nil) async throws -> String {
        let settings = ["user.name=Test", "user.email=test", "commit.gpgsign=false", "core.hooksPath=/dev/null"]
            .flatMap { ["-c", $0] }
        let result = try await run("/usr/bin/git", ["-C", (place ?? folder).path] + settings + arguments)
        try #require(result.code == 0, "\(result.output)")
        return result.output
    }

    /// Each with a message of its own: two empty ones of the same second would be the same commit.
    private func commit(_ count: Int = 1, in place: URL? = nil) async throws {
        for _ in 0..<count { try await git("commit", "--quiet", "--allow-empty", "-m", UUID().uuidString, in: place) }
    }

    /// Only the script is there, and nothing of it is in Git.
    private func install(in place: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: place.appending(path: "scripts"), withIntermediateDirectories: true)
        try files.copyItem(at: scripts.appending(path: "build-number.sh"), to: place.appending(path: "scripts/build-number.sh"))
    }

    private func number(in place: URL? = nil) async throws -> (code: Int32, output: String) {
        try await run("/bin/bash", [(place ?? folder).appending(path: "scripts/build-number.sh").path])
    }

    private func start(commits: Int) async throws {
        try install(in: folder)
        try await git("init", "--quiet", "--initial-branch=main")
        try await commit(commits)
    }

    @Test func `it grows with each commit of main, and an old one keeps its own`() async throws {
        try await start(commits: 3)
        #expect(try await number().output == "3\n")
        try await commit()
        #expect(try await number().output == "4\n")
        try await git("checkout", "--quiet", "HEAD~2")
        #expect(try await number().output == "2\n")
    }

    @Test func `the commits of a branch and the merge of a pull request do not count`() async throws {
        try await start(commits: 3)
        try await git("checkout", "--quiet", "-b", "change")
        try await commit(5)
        #expect(try await number().output == "3\n")
        try await git("checkout", "--quiet", "main")
        try await commit()
        try await git("checkout", "--quiet", "--detach")
        try await git("merge", "--quiet", "--no-ff", "-m", "merge", "change")
        #expect(try await number().output == "4\n")
        // Main got all of it.
        try await git("checkout", "--quiet", "-B", "main")
        #expect(try await number().output == "10\n")
    }

    /// The `main` of a clone may be old, and the one of the server is what counts.
    @Test func `a clone gives the same number, unless it is shallow`() async throws {
        try await start(commits: 3)
        let clones = TestFolder.new("clones"), source = folder.absoluteString
        try FileManager.default.createDirectory(at: clones, withIntermediateDirectories: true)
        try await git("clone", "--quiet", source, "whole", in: clones)
        try await git("clone", "--quiet", "--depth", "1", source, "shallow", in: clones)
        let whole = clones.appending(path: "whole"), shallow = clones.appending(path: "shallow")
        try install(in: whole)
        try install(in: shallow)
        #expect(try await number(in: whole).output == "3\n")
        try await commit(in: whole)
        #expect(try await number(in: whole).output == "3\n")

        let result = try await number(in: shallow)
        #expect(result.code != 0 && result.output.contains("this clone is shallow"), "\(result.output)")
    }

    @Test func `outside a clone, or without main, there is no number`() async throws {
        try install(in: folder)
        var result = try await number()
        #expect(result.code != 0 && result.output.contains("not the root of a Git clone"), "\(result.output)")

        try await git("init", "--quiet", "--initial-branch=other")
        try await commit()
        result = try await number()
        #expect(result.code != 0 && result.output.contains("there is no main branch"), "\(result.output)")

        // A copy of the files, inside the folder of another project.
        let inside = folder.appending(path: "copy")
        try install(in: inside)
        result = try await number(in: inside)
        #expect(result.code != 0 && result.output.contains("not the root of a Git clone"), "\(result.output)")

        // Main has nothing to do with this one.
        try await git("branch", "main")
        try await git("checkout", "--quiet", "--orphan", "apart")
        try await commit()
        result = try await number()
        #expect(result.code != 0 && result.output.contains("nothing of main"), "\(result.output)")
    }
}
