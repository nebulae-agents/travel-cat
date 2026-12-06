import Foundation
import XCTest
@testable import TravelCatApp

@MainActor
final class AgentXWorkspaceNavigationTests: XCTestCase {
    private func fixture(purpose: AgentXRunPurpose? = nil) throws -> AgentXController {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("WorkspaceNavigation-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = AgentXRepository(root: root)
        var state = AgentXState()
        state.apps = [.init(id: "a", name: "Writing", kind: .chat), .init(id: "b", name: "Research", kind: .chat)]
        state.currentAppID = "b"
        state.providers = [.init(id: "local", name: "Local", baseURL: "http://localhost:1234", models: ["m"])]
        state.definitions = [.init(id: "role", name: "Role", prompt: "Fixture")]
        state.instances = ["a", "b"].map { .init(id: $0 + "-writer", name: "Writer", appID: $0, definitionID: "role", providerID: "local", model: "m") }
        state.runs = [
            .init(id: "a-reply", appID: "a", instanceID: "a-writer", prompt: "A question", status: .completed, response: "A reply"),
            .init(id: "reply", appID: "b", instanceID: "b-writer", prompt: "B question", status: .completed, isRead: true, response: "B reply")
        ]
        state.runs[1].purpose = purpose
        try repository.save(state)
        return AgentXController(repository: repository, credentials: AgentXTestCredentials(), autoRefreshCatalogs: false)
    }

    func testDefaultHomePreservesApplicationAndDraftWithoutChoosingAnotherApp() throws {
        let c = try fixture()
        XCTAssertEqual(c.page.rawValue, "home")
        XCTAssertEqual(c.selectedAppID, "b")
        XCTAssertEqual(c.currentInstance?.id, "b-writer")
    }

    func testDockFindsUnreadAcrossApplications() throws {
        let c = try fixture()
        c.openFromDock()
        XCTAssertEqual(c.page.rawValue, "workspaceInbox")
        XCTAssertEqual(c.selectedAppID, "b")
    }

    func testSearchOpensExactReplyInsteadOfOnlySelectingMember() throws {
        let c = try fixture()
        let result = try XCTUnwrap(c.applicationSearch("B question").first)
        XCTAssertTrue(c.openSearchResult(result))
        XCTAssertEqual(c.page, .chat)
        XCTAssertEqual(c.openedConversation?.scopedRunID, "b/reply")
        XCTAssertEqual(c.openedConversation?.instanceID, "b-writer")
    }

    func testExactWorkspaceTargetKeepsSourceFilterDraftsAndReadFactOnReturn() throws {
        let c = try fixture()
        c.openWorkspace(.workspaceInbox)
        c.workspaceSession.filter = .results
        c.workspaceSession.selection = "saved-selection"
        c.workspaceSession.scrollAnchorID = "saved-anchor"
        c.drafts["b-writer"] = "Unsent B draft"
        XCTAssertTrue(c.openWorkspaceTarget(.run(appID: "a", instanceID: "a-writer", runID: "a-reply")))
        XCTAssertEqual(c.openedConversation?.scopedRunID, "a/a-reply")
        XCTAssertFalse(try XCTUnwrap(c.state.runs.first { $0.id == "a-reply" }).isRead)
        c.returnToWorkspace()
        XCTAssertEqual(c.page, .workspaceInbox)
        XCTAssertEqual(c.workspaceSession.filter, .results)
        XCTAssertEqual(c.workspaceSession.selection, "saved-selection")
        XCTAssertEqual(c.workspaceSession.scrollAnchorID, "saved-anchor")
        XCTAssertEqual(c.drafts["b-writer"], "Unsent B draft")
    }

    func testForgedOrMissingSourceNeverFallsBackToAnotherReply() throws {
        let c = try fixture()
        c.openWorkspace(.workspaceInbox)
        for target in [
            AgentXWorkspaceTarget.run(appID: "a", instanceID: "b-writer", runID: "a-reply"),
            .run(appID: "b", instanceID: "b-writer", runID: "a-reply"),
            .run(appID: "b", instanceID: "b-writer", runID: "missing")
        ] {
            XCTAssertFalse(c.openWorkspaceTarget(target))
            XCTAssertEqual(c.page, .workspaceInbox)
            XCTAssertEqual(c.selectedAppID, "b")
            XCTAssertNil(c.openedConversation)
        }
    }

    func testApprovalSnapshotRefreshDoesNotExpireOrWriteLedger() throws {
        let c = try fixture()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AgentXApprovalStore(root: c.repository.root, now: { clock })
        let arguments = try AgentXToolArguments(tool: "write_file",
            data: JSONSerialization.data(withJSONObject: ["path": "artifacts/proof.txt", "text": "test"]))
        let record = try store.request(appID: "a", runID: "a-reply", arguments: arguments, lifetime: 1)
        let file = c.repository.root.appendingPathComponent("manager/tool-approvals-v1.json")
        let before = try Data(contentsOf: file)
        clock = clock.addingTimeInterval(2)
        XCTAssertEqual(try store.snapshot(appID: "a").first?.state, .pending)
        c.refreshWorkspaceApprovals()
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(AgentXWorkspaceSnapshot.project(state: c.state, approvals: try store.snapshot(appID: "a"), now: clock).inbox.allSatisfy {
            $0.target != .toolApproval(appID: "a", runID: "a-reply", approvalID: record.id)
        })
    }

    func testSpecialPurposeResultsOpenTheExactOriginalInsteadOfLatestStudioOutput() throws {
        for purpose in [AgentXRunPurpose.workflow, .characterPreview, .usageAssistant, .configuration] {
            let c = try fixture(purpose: purpose)
            c.openWorkspace(.home)
            XCTAssertTrue(c.openWorkspaceTarget(.run(appID: "b", instanceID: "b-writer", runID: "reply")))
            XCTAssertEqual(c.page.rawValue, "result", "\(purpose) requires an exact original result page")
        }
    }

    func testDockUsesUnreadPostcardEvenAfterPromptAcknowledgement() async throws {
        let c = try fixture()
        try await c.markRead("a-reply", appID: "a")
        let card = MailboxEntry.postcard(id: UUID(), date: Date())
        c.openFromDock(travelPending: false, externalEntries: [card])
        XCTAssertEqual(c.page, .workspaceInbox)
        c.openFromDock(workbenchPending: 2, externalEntries: [])
        XCTAssertEqual(c.page, .home, "A summary count must not replace an explicitly empty original projection")
    }

    func testExpiryTransitionRefreshesReadOnlyProjectionWithoutLedgerWrite() throws {
        let c = try fixture()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = AgentXApprovalStore(root: c.repository.root, now: { clock })
        let arguments = try AgentXToolArguments(tool: "write_file",
            data: JSONSerialization.data(withJSONObject: ["path": "artifacts/expiry.txt", "text": "test"]))
        _ = try store.request(appID: "a", runID: "a-reply", arguments: arguments, lifetime: 1)
        let file = c.repository.root.appendingPathComponent("manager/tool-approvals-v1.json")
        let before = try Data(contentsOf: file)
        c.refreshWorkspaceApprovals(now: clock)
        let originalSignature = c.workspaceApprovalSignature
        c.refreshWorkspaceApprovals(now: clock.addingTimeInterval(2))
        XCTAssertNotEqual(c.workspaceApprovalSignature, originalSignature)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try store.snapshot(appID: "a").first?.state, .pending)
    }

    func testReturningToSameApplicationRestoresItsOriginalResultIdentity() throws {
        let c = try fixture(purpose: .workflow)
        XCTAssertTrue(c.openWorkspaceTarget(.run(appID: "b", instanceID: "b-writer", runID: "reply")))
        c.openWorkspace(.home)
        c.openApp("b")
        XCTAssertEqual(c.page, .result)
        XCTAssertEqual(c.workspaceResultLocation?.scopedRunID, "b/reply")
    }

    func testApplicationChangeClearsAnotherApplicationsApprovalSelection() throws {
        let c = try fixture()
        c.openApp("a")
        c.navigate(to: .inbox)
        c.workspaceSelectedApprovalID = "a-only"
        XCTAssertTrue(c.selectApplication("b"))
        XCTAssertNil(c.workspaceSelectedApprovalID)
    }

    func testExternalWorkbenchOpenAlwaysShowsTheConversationModule() throws {
        let c = try fixture()
        try c.ensureWorkbenchApp()
        c.openApp("workbench")
        c.navigate(to: .inbox)
        c.openWorkspace(.home)
        XCTAssertTrue(c.openWorkspaceWorkbench())
        XCTAssertEqual(c.currentApp?.id, "workbench")
        XCTAssertEqual(c.page, .chat)
        XCTAssertEqual(c.appArea, .frontend)
    }
}
