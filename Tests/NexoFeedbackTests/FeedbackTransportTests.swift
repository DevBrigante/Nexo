import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import NexoFeedback
import Testing

/// Nothing here reaches the internet: what makes the request is another in its place.
struct FeedbackTransportTests {
    private let submission = FeedbackSubmission(
        id: UUID(), draft: .init(description: "O cursor sumiu"),
        origin: .init(appVersion: "0.2.0", appBuild: "51", macOSVersion: "26.2")
    )
    private let endpoint = FeedbackEndpoint("https://feedback.example.invalid/send")

    private func result(_ exchange: @escaping FeedbackTransport.Exchange) async throws -> FeedbackResult {
        await FeedbackTransport(endpoint: try #require(endpoint), exchange: exchange).send(submission)
    }

    @Test(arguments: [
        nil, "", "feedback.example.invalid", "http://feedback.example.invalid/send", "https://", "https:///send", "file:///tmp/a",
        "https://feedback.example.invalid/a b", "https://feedback.example.invalid/#a",
    ] as [String?])
    func `only a plain HTTPS address with a server is one`(address: String?) {
        #expect(FeedbackEndpoint(address) == nil)
    }

    @Test func `an address with a person in it is refused`() throws {
        var parts = try #require(URLComponents(string: "https://feedback.example.invalid/send"))
        parts.user = "someone"
        #expect(FeedbackEndpoint(parts.string) == nil)
        parts.user = nil
        #expect(FeedbackEndpoint(parts.string) == endpoint)
    }

    @Test func `the address comes from the Info of the app`() {
        #expect(FeedbackEndpoint(info: [FeedbackEndpoint.infoKey: "https://feedback.example.invalid/send"]) == endpoint)
        #expect(FeedbackEndpoint(info: [:]) == nil && FeedbackEndpoint(info: nil) == nil)
        #expect(FeedbackEndpoint(info: [FeedbackEndpoint.infoKey: 3]) == nil)
    }

    @Test func `without an address nothing goes out`() async {
        let transport = FeedbackTransport(endpoint: nil) { _ in
            Issue.record("it went out")
            return 200
        }
        #expect(await transport.send(submission) == .failed(.notConfigured))
        #expect(await UnconfiguredFeedbackSender().send(submission) == .failed(.notConfigured))
    }

    @Test(arguments: [
        (200, .sent), (201, .sent), (429, .failed(.rateLimited)), (202, .failed(.serverError)), (204, .failed(.serverError)),
        (302, .failed(.serverError)), (400, .failed(.serverError)), (413, .failed(.serverError)), (500, .failed(.serverError)),
    ] as [(Int, FeedbackResult)])
    func `each answer of the server means one thing`(status: Int, expected: FeedbackResult) async throws {
        #expect(try await result { _ in status } == expected)
    }

    @Test(arguments: [
        (.notConnectedToInternet, .offline), (.networkConnectionLost, .offline), (.cannotFindHost, .offline), (.timedOut, .offline),
        (.cannotConnectToHost, .offline), (.dnsLookupFailed, .offline), (.badServerResponse, .serverError),
        (.serverCertificateUntrusted, .serverError), (.cancelled, .cancelled),
    ] as [(URLError.Code, FeedbackError)])
    func `each error of the connection means one thing`(code: URLError.Code, expected: FeedbackError) async throws {
        #expect(try await result { _ in throw URLError(code) } == .failed(expected))
    }

    @Test func `an error of any other kind is of the server`() async throws {
        struct Other: Error {}
        #expect(try await result { _ in throw Other() } == .failed(.serverError))
    }

    @Test func `giving up ends the wait`() async throws {
        let transport = FeedbackTransport(endpoint: try #require(endpoint)) { _ in
            try await Task.sleep(for: .seconds(600))
            return 200
        }
        let sending = Task { [submission] in await transport.send(submission) }
        sending.cancel()
        #expect(await sending.value == .failed(.cancelled))
    }

    @Test func `the request is a POST with JSON that tells nothing else of the Mac`() throws {
        let request = try FeedbackTransport.request(submission, to: #require(endpoint))
        #expect(request.httpMethod == "POST" && request.url?.absoluteString == "https://feedback.example.invalid/send")
        #expect(request.allHTTPHeaderFields == ["Content-Type": "application/json", "User-Agent": "Nexo", "Accept-Language": "*"])
        #expect(try request.httpBody == submission.body() && !request.httpShouldHandleCookies)
    }

    @Test func `nothing of it stays on the disk`() {
        let configuration = FeedbackTransport.configuration()
        #expect(configuration.urlCache == nil && configuration.httpCookieStorage == nil && configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies && configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.timeoutIntervalForRequest == 30 && configuration.timeoutIntervalForResource == 180)
    }
}
