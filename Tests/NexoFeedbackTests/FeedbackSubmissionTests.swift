import Foundation
@testable import NexoFeedback
import Testing

private let origin = FeedbackOrigin(appVersion: "0.2.0", appBuild: "51", macOSVersion: "26.2")

private func fields(_ submission: FeedbackSubmission) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: submission.body()) as? [String: Any])
}

struct FeedbackDraftTests {
    @Test func `only the description has to be there`() {
        #expect(!FeedbackDraft().canBeSent && !FeedbackDraft(title: "Um título").canBeSent)
        #expect(!FeedbackDraft(description: " \n\t ").canBeSent)
        #expect(FeedbackDraft(description: "O cursor sumiu").canBeSent)
    }

    @Test func `the limits count what goes out, and as the server counts`() {
        #expect(FeedbackDraft(description: String(repeating: "a", count: 4000) + "  \n").canBeSent)
        #expect(!FeedbackDraft(description: String(repeating: "a", count: 4001)).canBeSent)
        #expect(FeedbackDraft(title: String(repeating: "a", count: 120), description: "b").canBeSent)
        #expect(FeedbackDraft(title: String(repeating: "a", count: 121)).titleRoom == -1)
        #expect(FeedbackDraft(title: "🙂").titleRoom == 119)
        #expect(FeedbackDraft(description: String(repeating: "🙂", count: 4000)).canBeSent)
        // An accent on its own, and a family: what looks like one is more.
        #expect(FeedbackDraft(title: "e\u{301}").titleRoom == 118 && FeedbackDraft(title: "👩‍👧").titleRoom == 117)
    }

    @Test(arguments: ["\u{0}\u{1B}", "\u{202E}\u{2066} \u{2069}", "\u{FEFF}", "\u{85}\u{2028}\r\n", "\u{A0}\u{3000}"])
    func `what the server would throw away is not a description`(text: String) {
        #expect(!FeedbackDraft(description: text).canBeSent && FeedbackDraft(title: text, description: text).isEmpty)
    }

    @Test func `the text goes as the server would keep it`() {
        let draft = FeedbackDraft(title: " Um\t \u{202E}título\r\nlongo ", description: "\u{202A} a\u{7}\r\nb\rc\u{2028}\td\u{2069} \n")
        #expect(draft.sentTitle == "Um título longo" && draft.sentDescription == "a\nb\nc\n\td")
        // What joins an emoji stays.
        #expect(FeedbackDraft(description: "👩‍👧").sentDescription == "👩‍👧")
    }

    @Test func `empty space is not something to lose, and a picture is`() throws {
        #expect(FeedbackDraft(title: " ", description: "\n").isEmpty)
        #expect(!FeedbackDraft(title: "a").isEmpty && FeedbackDraft(title: "a").hasText)
        let withPicture = FeedbackDraft(attachment: try FeedbackAttachment(Pictures.png))
        #expect(!withPicture.isEmpty && !withPicture.hasText)
    }
}

struct FeedbackSubmissionTests {
    @Test func `the body has what the server expects and nothing else`() throws {
        let id = try #require(UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301"))
        let draft = FeedbackDraft(title: "  ", description: " O cursor sumiu \"ali\" / aqui\n")
        let body = try fields(FeedbackSubmission(id: id, draft: draft, origin: origin))
        #expect(Set(body.keys) == [
            "clientRequestId", "title", "description", "appVersion", "appBuild", "macOSVersion", "screenshot",
        ])
        #expect(body["clientRequestId"] as? String == "3f2504e0-4f89-41d3-9a0c-0305e82c3301")
        #expect(body["title"] as? String == "" && body["description"] as? String == "O cursor sumiu \"ali\" / aqui")
        #expect(body["appVersion"] as? String == "0.2.0" && body["appBuild"] as? String == "51")
        #expect(body["macOSVersion"] as? String == "26.2" && body["screenshot"] is NSNull)
    }

    @Test(arguments: FeedbackAttachment.Format.allCases)
    func `the picture goes with its type, and its name does not`(format: FeedbackAttachment.Format) throws {
        let attachment = try FeedbackAttachment(Pictures.of(format), localName: "segredo-do-cliente.png")
        let submission = FeedbackSubmission(id: UUID(), draft: .init(description: "a", attachment: attachment), origin: origin)
        let screenshot = try #require(try fields(submission)["screenshot"] as? [String: String])
        #expect(Set(screenshot.keys) == ["contentType", "base64"] && screenshot["contentType"] == format.contentType)
        #expect(screenshot["base64"].flatMap { Data(base64Encoded: $0) } == Pictures.of(format))
        #expect(try !String(decoding: submission.body(), as: UTF8.self).contains("segredo"))
    }

    @Test func `the version and the build are the ones of the app, and the system is said as macOS says it`() {
        let info = ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "51"]
        #expect(FeedbackOrigin.of(info: info, system: .init(majorVersion: 26, minorVersion: 2, patchVersion: 0)) == origin)
        let other = FeedbackOrigin.of(info: nil, system: .init(majorVersion: 26, minorVersion: 2, patchVersion: 1))
        #expect(other.appVersion == "dev" && other.appBuild == "0" && other.macOSVersion == "26.2.1")
    }

    @Test(arguments: [
        "", "  ", "é\n", "1.2.0-beta (3)+a_b", "1.2\u{0}<script>/é", String(repeating: "1", count: 40), String(repeating: " ", count: 40) + "1",
    ])
    func `the versions are always what the server takes`(text: String) throws {
        let origin = FeedbackOrigin(appVersion: text, appBuild: text, macOSVersion: text)
        for version in [origin.appVersion, origin.appBuild, origin.macOSVersion] {
            #expect(version.range(of: "^[A-Za-z0-9 ._()+-]{1,32}$", options: .regularExpression) != nil)
        }
        if text.hasPrefix("1.2.0") { #expect(origin.appVersion == text) }
    }
}

struct FeedbackIdempotencyTests {
    private let draft = FeedbackDraft(title: "Um", description: "Dois")

    @Test func `trying again keeps the number`() throws {
        var ids = FeedbackIdempotency()
        var draft = draft
        draft.attachment = try FeedbackAttachment(Pictures.png, localName: "a.png")
        let first = ids.submission(of: draft, from: origin)
        #expect(ids.submission(of: draft, from: origin) == first)
        // None of this goes out.
        draft.description += "  \n"
        draft.attachment = try FeedbackAttachment(Pictures.png, localName: "outro.png")
        #expect(ids.submission(of: draft, from: origin) == first)
        #expect(UUID(uuidString: first.clientRequestId) != nil && first.clientRequestId == first.clientRequestId.lowercased())
        // Version 4.
        #expect(Array(first.clientRequestId)[14] == "4")
    }

    @Test func `another title, description or picture is another feedback`() throws {
        var ids = FeedbackIdempotency()
        var draft = draft, seen = [ids.submission(of: draft, from: origin).clientRequestId]
        func add(_ change: (inout FeedbackDraft) throws -> Void) rethrows {
            try change(&draft)
            seen.append(ids.submission(of: draft, from: origin).clientRequestId)
        }
        add { $0.title = "Três" }
        add { $0.description = "Quatro" }
        try add { $0.attachment = try FeedbackAttachment(Pictures.png) }
        try add { $0.attachment = try FeedbackAttachment(Pictures.png + Data([0])) }
        add { $0.attachment = nil }
        // Going back to what it was before the last attempt is a change too.
        add { $0.title = "Um" }
        #expect(Set(seen).count == 7)
    }

    /// They look the same, and are not the same bytes.
    @Test func `an accent written in another way is another text`() {
        var ids = FeedbackIdempotency()
        let one = ids.submission(of: .init(description: "caf\u{E9}"), from: origin)
        #expect(ids.submission(of: .init(description: "cafe\u{301}"), from: origin).clientRequestId != one.clientRequestId)
    }

    @Test func `once it arrived, the same words are a new feedback`() {
        var ids = FeedbackIdempotency()
        let first = ids.submission(of: draft, from: origin)
        ids.finish()
        #expect(ids.submission(of: draft, from: origin).clientRequestId != first.clientRequestId)
    }
}
