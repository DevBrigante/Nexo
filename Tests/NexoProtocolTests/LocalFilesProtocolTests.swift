import Foundation
@testable import NexoProtocol
import Testing

@Suite struct LocalFilesProtocolTests {
    @Test func requests() throws {
        let id = UUID(), ticket = UUID()
        let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")
        let body = #"{"folder":"/b","project":"/a","start":{"new":{"branch":"b","from":{"branch":"main"}}}}"#
        for (request, json) in [
            (Request.countLocalFiles(project: "/a", branch: "main"), #"{"countLocalFiles":{"branch":"main","project":"/a"}}"#),
            (.inspectLocalFiles(plan), #"{"inspectLocalFiles":{"plan":\#(body)}}"#),
            (.cancelLocalFiles(request: 1), #"{"cancelLocalFiles":{"request":1}}"#),
            (.createWorktreeWithFiles(plan, ticket: ticket, fileIDs: [id]),
             #"{"createWorktreeWithFiles":{"fileIDs":["\#(id)"],"plan":\#(body),"ticket":"\#(ticket)"}}"#),
        ] {
            let frame = try Message.encode(request, n: 1)
            #expect(frame.body == Data(#"{"body":\#(json),"n":1}"#.utf8))
            #expect(try Message.readCall(frame.body).request == request)
        }
        for payload in [
            #"{"countLocalFiles":{"project":"/a"}}"#,
            #"{"countLocalFiles":{"project":"/a","branch":"main","folder":"/b"}}"#,
            #"{"countLocalFiles":{"project":"/a","branch":42}}"#,
            #"{"createWorktree":{"plan":\#(body),"fileIDs":[]}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)"}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)","fileIDs":[],"path":"file"}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)","fileIDs":["file"]}}"#,
        ] {
            #expect(try Message.readCall(Data(#"{"body":\#(payload),"n":1}"#.utf8)).request == nil)
        }
    }

    /// A window and the other side of it, which answers with a new list each time it is asked for one.
    private func connect() throws -> (NexoClient, Channel) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let client = NexoClient(channel: Channel(descriptor: ends[0], inputLimit: Frame.serviceToWindowLimit)) { _ in }
        return (client, Channel(descriptor: ends[1], inputLimit: Frame.windowToServiceLimit))
    }

    private let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")

    private func list(_ client: NexoClient, _ service: Channel) async throws -> (ticket: UUID, number: Int) {
        let preview = LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "b", files: [], hasProtected: false, hasIgnored: false
        )
        let plan = plan
        async let report = client.inspectLocalFiles(plan)
        let call = try Message.readCall(try #require(try await service.next()).body)
        #expect(call.request == .inspectLocalFiles(plan))
        service.send(try Message.encode(.success(LocalFilesReport.ready(preview)), n: call.n))
        #expect(try await report == .ready(preview))
        return (preview.ticket, call.n)
    }

    /// What the service hears next, after everything that was sent until now.
    private func heard(_ client: NexoClient, _ service: Channel) async throws -> [Request?] {
        client.post(.clock)
        var all: [Request?] = []
        while let frame = try await service.next() {
            let request = try Message.readCall(frame.body).request
            if request == .clock { break }
            all.append(request)
        }
        return all
    }

    @Test func cancellingACountDoesNotReleaseTheList() async throws {
        let (client, service) = try connect()
        defer { client.close(); service.close() }
        let saved = try await list(client, service)
        let counting = Task { try await client.countLocalFiles(project: "/a", branch: "main") }
        let call = try Message.readCall(try #require(try await service.next()).body)
        #expect(call.request == .countLocalFiles(project: "/a", branch: "main"))
        counting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await counting.value }
        await client.releaseLocalFiles(saved.ticket)
        #expect(try await heard(client, service) == [.cancelLocalFiles(request: call.n), .cancelLocalFiles(request: saved.number)])
    }

    @Test func aListIsReleasedByTheNumberOfItsRequestAndOnlyOnce() async throws {
        let (client, service) = try connect()
        defer { client.close(); service.close() }
        let first = try await list(client, service), second = try await list(client, service)
        // The service let go of the first when it was asked for the second.
        await client.releaseLocalFiles(first.ticket)
        await client.releaseLocalFiles(UUID())
        #expect(try await heard(client, service).isEmpty)
        await client.releaseLocalFiles(second.ticket)
        await client.releaseLocalFiles(second.ticket)
        #expect(try await heard(client, service) == [.cancelLocalFiles(request: second.number)])
    }

    @Test func aListThatACreationTookIsNotReleased() async throws {
        let (client, service) = try connect()
        defer { client.close(); service.close() }
        let ticket = try await list(client, service).ticket, plan = plan
        async let outcome = client.createWorktreeWithFiles(plan, ticket: ticket, fileIDs: [])
        let call = try Message.readCall(try #require(try await service.next()).body)
        await client.releaseLocalFiles(ticket)
        #expect(try await heard(client, service).isEmpty)
        service.send(try Message.encode(.success(LocalFilesOutcome.refused(.reviewRequired)), n: call.n))
        #expect(try await outcome == .refused(.reviewRequired))
    }

    @Test func theRequestLimitCountsEncodedBytes() throws {
        let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")
        for request in [
            Request.createWorktreeWithFiles(plan, ticket: UUID(), fileIDs: [UUID()]),
            .countLocalFiles(project: "/a", branch: "main"),
        ] {
            var bytes = try Message.encode(request, n: 4).body
            bytes.append(Data(repeating: 32, count: (64 << 10) - bytes.count))
            #expect(try Message.readCall(bytes).request == request)
            bytes.append(32)
            #expect(try Message.readCall(bytes).request == nil)
        }
    }

    @Test func responses() throws {
        let preview = LocalFilesPreview(
            ticket: UUID(), sourceFolder: "/a", sourceBranch: "main", targetBranch: "b",
            files: [
                LocalFile(id: UUID(), path: "-a/á", size: 0),
                LocalFile(id: UUID(), path: "large", size: LocalFilesPreview.fileLimit + 1),
            ], hasProtected: true, hasIgnored: false
        )
        #expect(preview.files.map(\.isAvailable) == [true, false])
        for report in [LocalFilesReport.ready(preview), .blocked(.unavailable), .git(.needsPrograms)] {
            let frame = try Message.encode(.success(report), n: 1)
            #expect(try Message.readResponse(frame.body, as: LocalFilesReport.self) == report)
        }
        for report in [LocalFileCountReport.ready(.init(folder: "/a", available: 1)), .blocked(.tooManyFiles), .git(.tooSlow)] {
            let frame = try Message.encode(.success(report), n: 1)
            #expect(try Message.readResponse(frame.body, as: LocalFileCountReport.self) == report)
        }
        let outcome = LocalFilesOutcome(.failed(.noSpace, leavesWorktree: true), phase: .copying)
        let frame = try Message.encode(.success(outcome), n: 1)
        #expect(try Message.readResponse(frame.body, as: LocalFilesOutcome.self) == outcome)
    }
}
