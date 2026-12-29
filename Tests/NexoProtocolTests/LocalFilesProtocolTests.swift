import Foundation
@testable import NexoProtocol
import Testing

@Suite struct LocalFilesProtocolTests {
    @Test func requests() throws {
        let id = UUID(), ticket = UUID()
        let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")
        let body = #"{"folder":"/b","project":"/a","start":{"new":{"branch":"b","from":{"branch":"main"}}}}"#
        for (request, json) in [
            (Request.inspectLocalFiles(plan), #"{"inspectLocalFiles":{"plan":\#(body)}}"#),
            (.cancelLocalFiles(request: 1), #"{"cancelLocalFiles":{"request":1}}"#),
            (.createWorktreeWithFiles(plan, ticket: ticket, fileIDs: [id]),
             #"{"createWorktreeWithFiles":{"fileIDs":["\#(id)"],"plan":\#(body),"ticket":"\#(ticket)"}}"#),
        ] {
            let frame = try Message.encode(request, n: 1)
            #expect(frame.body == Data(#"{"body":\#(json),"n":1}"#.utf8))
            #expect(try Message.readCall(frame.body).request == request)
        }
        for payload in [
            #"{"createWorktree":{"plan":\#(body),"fileIDs":[]}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)"}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)","fileIDs":[],"path":"file"}}"#,
            #"{"createWorktreeWithFiles":{"plan":\#(body),"ticket":"\#(ticket)","fileIDs":["file"]}}"#,
        ] {
            #expect(try Message.readCall(Data(#"{"body":\#(payload),"n":1}"#.utf8)).request == nil)
        }
    }

    @Test func theRequestLimitCountsEncodedBytes() throws {
        let plan = WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b")
        let request = Request.createWorktreeWithFiles(plan, ticket: UUID(), fileIDs: [UUID()])
        var bytes = try Message.encode(request, n: 4).body
        bytes.append(Data(repeating: 32, count: (64 << 10) - bytes.count))
        #expect(try Message.readCall(bytes).request == request)
        bytes.append(32)
        #expect(try Message.readCall(bytes).request == nil)
    }

    @Test func responses() throws {
        let preview = LocalFilesPreview(
            ticket: UUID(), sourceBranch: "main", targetBranch: "b",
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
        let outcome = LocalFilesOutcome(.failed(.noSpace, leavesWorktree: true), phase: .copying)
        let frame = try Message.encode(.success(outcome), n: 1)
        #expect(try Message.readResponse(frame.body, as: LocalFilesOutcome.self) == outcome)
    }
}
