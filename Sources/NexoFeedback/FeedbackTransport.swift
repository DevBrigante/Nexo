import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends a feedback by HTTPS. It is the only file of the app that reaches the internet, and it only does so when the person
/// sends one. Nothing of it stays on the disk, and nothing of what fails says what was in it.
public struct FeedbackTransport: FeedbackSender {
    /// Makes the request and comes back with the status of the answer. The tests put another in its place.
    typealias Exchange = @Sendable (URLRequest) async throws -> Int

    private let endpoint: FeedbackEndpoint?
    private let exchange: Exchange

    /// Without an address nothing goes out.
    public init(endpoint: FeedbackEndpoint?) { self.init(endpoint: endpoint, exchange: Self.overHTTPS) }

    init(endpoint: FeedbackEndpoint?, exchange: @escaping Exchange) {
        self.endpoint = endpoint
        self.exchange = exchange
    }

    public func send(_ submission: FeedbackSubmission) async -> FeedbackResult {
        guard let endpoint else { return .failed(.notConfigured) }
        guard !Task.isCancelled else { return .failed(.cancelled) }
        do {
            return FeedbackResult(status: try await exchange(Self.request(submission, to: endpoint)))
        } catch {
            return .failed(Task.isCancelled ? .cancelled : Self.meaning(of: error))
        }
    }

    static func request(_ submission: FeedbackSubmission, to endpoint: FeedbackEndpoint) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Otherwise macOS puts there its own version and the languages of the person, which the form does not say it sends.
        request.setValue("Nexo", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.httpBody = try submission.body()
        return request
    }

    static func meaning(of error: any Error) -> FeedbackError {
        if error is CancellationError { return .cancelled }
        guard let error = error as? URLError else { return .serverError }
        return switch error.code {
        case .cancelled: .cancelled
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut,
             .internationalRoamingOff, .callIsActive, .dataNotAllowed: .offline
        default: .serverError
        }
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Without an answer, and for all of it: a picture of 5 MB takes a while in a slow connection.
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        return configuration
    }

    private static let overHTTPS: Exchange = { request in
        let session = URLSession(configuration: configuration(), delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return response.statusCode
    }
}

/// The feedback goes to the address of the app, and nowhere else that a server may point to.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
