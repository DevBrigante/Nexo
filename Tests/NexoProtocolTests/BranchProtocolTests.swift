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
        #expect(protocolVersion == 32)
    }

    @Test func `the reply can say a folder was removed while the branch stayed behind`() throws {
        let reply = WorktreeBranchRemoval(removal: .removed(branch: "topic"), deletion: .problem(.branchChanged))
        let frame = try Message.encode(Result<WorktreeBranchRemoval, NexoError>.success(reply), n: 3)
        #expect(try Message.readResponse(frame.body, as: WorktreeBranchRemoval.self) == reply)
    }
}
