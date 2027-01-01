import Foundation
@testable import NexoProtocol
import Testing

struct BranchProtocolTests {
    @Test func `branch requests round trip through protocol 32`() throws {
        let project = "/fixture/project", folder = "/fixture/topic", ticket = UUID()
        let head = BranchHead(branch: nil, commit: String(repeating: "a", count: 40))
        let plan = BranchChangePlan(
            worktree: WorktreeClaim(project: project, identity: "topic@1.0"), folder: folder,
            expectedHead: head, change: .create(name: "my-topic", base: nil)
        )
        let requests: [Request] = [
            .branchOverview(project: project), .inspectBranchChange(plan: plan), .changeBranch(plan: plan, allowRunningProgram: true),
            .inspectBranchDeletion(request: .init(project: project, branch: "topic", removingWorktree: folder)),
            .deleteBranch(ticket: ticket, allowUnintegrated: false), .undoBranchDeletion(ticket: ticket),
            .removeWorktreeAndBranch(removal: ticket, deletion: UUID()),
            .compareWorktree(.init(project: project, sourcePath: nil, sourceBranch: "topic", targetBranch: "main")),
            .startIntegration(.init(
                project: project, sourcePath: nil, sourceBranch: "topic", targetBranch: "main",
                expectedSourceCommit: head.commit, expectedTargetCommit: String(repeating: "b", count: 40)
            )),
        ]
        for request in requests {
            let frame = try Message.encode(request, n: 17)
            let call = try Message.readCall(frame.body)
            #expect(call.n == 17 && call.request == request)
        }
        #expect(protocolVersion == 33)
    }

    @Test func `the reply can say a folder was removed while the branch stayed behind`() throws {
        let reply = WorktreeBranchRemoval(removal: .removed(branch: "topic"), deletion: .problem(.branchChanged))
        let frame = try Message.encode(Result<WorktreeBranchRemoval, NexoError>.success(reply), n: 3)
        #expect(try Message.readResponse(frame.body, as: WorktreeBranchRemoval.self) == reply)
    }

    @Test func `the reply can say a branch came back without its settings`() throws {
        let reply = BranchChangeOutcome.changedWithoutSettings(.init(branch: "topic", commit: String(repeating: "a", count: 40)))
        let frame = try Message.encode(Result<BranchChangeOutcome, NexoError>.success(reply), n: 5)
        #expect(try Message.readResponse(frame.body, as: BranchChangeOutcome.self) == reply)
    }

    @Test func `branch overview keeps unknown integration distinct on the wire`() throws {
        let statuses: [BranchIntegration] = [.integrated(inBranch: "main"), .notIntegrated, .unknown]
        let branches = statuses.enumerated().map { index, status in
            LocalBranch(
                name: "branch-\(index)", commit: String(repeating: "a", count: 40),
                worktree: nil, isInUse: false, isProtected: false, integration: status
            )
        }
        let overview = BranchOverview(primary: "main", branches: branches, folders: [], isTruncated: true, canDelete: true)
        let reply = BranchOverviewReport.available(overview)
        let frame = try Message.encode(Result<BranchOverviewReport, NexoError>.success(reply), n: 4)
        #expect(try Message.readResponse(frame.body, as: BranchOverviewReport.self) == reply)
    }
}
