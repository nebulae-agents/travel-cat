import Foundation
import XCTest
@testable import TravelCatApp

@MainActor
final class AgentXWorkspaceTests: XCTestCase {
    func testRelativeGrantSurvivesRootMoveAndRejectsOtherApps() throws {
        let base = URL(fileURLWithPath: "/private/tmp/agentx-workspace-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("first"), second = base.appendingPathComponent("second")
        let relative = "apps/workbench/workspace/project"
        try FileManager.default.createDirectory(at: first.appendingPathComponent(relative), withIntermediateDirectories: true)
        let selected = try AgentXWorkspacePolicy.relativeSelection(first.appendingPathComponent(relative), root: first)
        XCTAssertEqual(selected, relative)
        XCTAssertEqual(try AgentXWorkspacePolicy.resolve(selected, root: first).path, first.appendingPathComponent(relative).path)
        try FileManager.default.moveItem(at: first, to: second)
        XCTAssertEqual(try AgentXWorkspacePolicy.resolve(selected, root: second).path, second.appendingPathComponent(relative).path)
        for invalid in ["/tmp", "apps/blackcat/state", "apps/workbench/workspace/../state", "apps/workbench/workspace", "shared/project"] {
            XCTAssertThrowsError(try AgentXWorkspacePolicy.resolve(invalid, root: second))
        }
        try FileManager.default.createSymbolicLink(at: second.appendingPathComponent("apps/workbench/workspace/link"), withDestinationURL: base)
        XCTAssertThrowsError(try AgentXWorkspacePolicy.resolve("apps/workbench/workspace/link", root: second))
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func state() -> AgentXState {
        var value = AgentXState()
        value.apps = [.init(id: "writer", name: "写作", kind: .chat),
                      .init(id: "editor", name: "编辑", kind: .chat),
                      .init(id: "off", name: "停用", kind: .chat, enabled: false)]
        return value
    }

    private func run(_ id: String, appID: String = "writer", instanceID: String = "member", status: AgentXRunStatus = .completed,
                     read: Bool = false, offset: TimeInterval = 0) -> AgentXRun {
        var value = AgentXRun(id: id, appID: appID, instanceID: instanceID, prompt: "任务 \(id)", status: status,
                              isRead: read, response: "成果 \(id)", startedAt: now.addingTimeInterval(offset))
        if status.terminal { value.endedAt = now.addingTimeInterval(offset + 1) }
        return value
    }

    private func approval(_ id: String, appID: String = "writer", state: AgentXApprovalStore.State = .pending,
                          expired: Bool = false, uncertain: Bool = false) -> AgentXApprovalStore.Record {
        .init(id: id, appID: appID, runID: "run-\(id)", tool: "write_file", hash: "hash-\(id)",
              path: "artifacts/\(id).txt", bytes: 4, digest: nil, created: now.addingTimeInterval(-10),
              expires: now.addingTimeInterval(expired ? -1 : 60), state: state, preview: "text",
              outcome: uncertain ? "uncertain_reconciliation_required" : nil)
    }

    func testInboxUsesEnabledUnreadTerminalRunsAndLeavesOriginalFactsUntouched() throws {
        var value = state()
        value.runs = [run("success"), run("failure", status: .failed), run("read", read: true),
                      run("active", status: .running), run("off-result", appID: "off"),
                      run("missing-app", appID: "missing")]
        let original = value
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, now: now)
        XCTAssertEqual(Set(snapshot.inbox.map(\.target)), Set([
            .run(appID: "writer", instanceID: "member", runID: "success"),
            .run(appID: "writer", instanceID: "member", runID: "failure")
        ]))
        XCTAssertEqual(snapshot.inbox.first?.kind, .failure)
        XCTAssertEqual(snapshot.ongoing.map(\.target), [.run(appID: "writer", instanceID: "member", runID: "active")])
        XCTAssertEqual(value, original)
    }

    func testApprovalProjectionKeepsUncertainOutcomeAndDoesNotChangeApprovalLedger() throws {
        let records = [approval("pending"), approval("approved", state: .approved),
                       approval("uncertain", state: .consumed, expired: true, uncertain: true),
                       approval("expired", expired: true), approval("denied", state: .denied),
                       approval("disabled", appID: "off")]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let before = try encoder.encode(records)
        let snapshot = AgentXWorkspaceSnapshot.project(state: state(), approvals: records, now: now)
        XCTAssertEqual(snapshot.inbox.count, 3)
        XCTAssertEqual(snapshot.inbox.first?.target, .toolApproval(appID: "writer", runID: "run-uncertain", approvalID: "uncertain"))
        XCTAssertEqual(snapshot.inbox.first?.kind, .review)
        XCTAssertTrue(snapshot.inbox.contains { $0.target == .toolApproval(appID: "writer", runID: "run-approved", approvalID: "approved") })
        XCTAssertEqual(try encoder.encode(records), before)
    }

    func testExternalEntriesDeduplicateByOriginalIdentityAndKeepTravelSeparate() {
        let taskID = UUID(), postcardID = UUID()
        let task = MailboxEntry(id: "old-task-label", title: "工作台成果", subtitle: "已完成", date: now,
                                kind: .result, destination: .task(taskID))
        let sameTask = MailboxEntry(id: "another-label", title: "工作台成果", subtitle: "已完成", date: now,
                                    kind: .result, destination: .task(taskID))
        let postcard = MailboxEntry.postcard(id: postcardID, date: now)
        let snapshot = AgentXWorkspaceSnapshot.project(state: state(), externalEntries: [task, sameTask, postcard, postcard], now: now)
        XCTAssertEqual(snapshot.inbox.count, 2)
        XCTAssertEqual(Set(snapshot.inbox.map(\.target)), Set([.external(.task(taskID)), .external(.postcard(postcardID))]))
        XCTAssertEqual(snapshot.inbox.filter { $0.kind == .postcard }.count, 1)
    }

    func testConfigurationAndManagerPendingEntriesAreReadOnlyDistinctSources() {
        let snapshot = AgentXWorkspaceSnapshot.project(state: state(), pendingConfiguration: ["writer", "writer", "off", "missing"],
                                                       pendingManager: ["writer", "writer"], now: now)
        XCTAssertEqual(snapshot.inbox.count, 2)
        XCTAssertTrue(snapshot.inbox.contains { $0.target == .configuration(appID: "writer") })
        XCTAssertTrue(snapshot.inbox.contains { $0.target == .manager(target: "writer") })
        XCTAssertEqual(Set(snapshot.inbox.map(\.id)).count, 2)
    }

    func testRecentResultsIncludeReadRunsAreCappedAndLastWorkUsesMostRecentOriginal() {
        var value = state()
        value.runs = (0..<11).map { run("result-\($0)", read: true, offset: TimeInterval($0)) }
        value.runs += [run("active", status: .running, offset: 20), run("disabled", appID: "off", offset: 30)]
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, now: now)
        XCTAssertTrue(snapshot.inbox.isEmpty)
        XCTAssertEqual(snapshot.recentResults.count, 8)
        XCTAssertEqual(snapshot.recentResults.first?.target, .run(appID: "writer", instanceID: "member", runID: "result-10"))
        XCTAssertEqual(snapshot.lastWork?.target, .run(appID: "writer", instanceID: "member", runID: "active"))
    }

    func testRunIdentityContainsApplicationMemberAndRunAndOrderIsStable() {
        var value = state()
        value.runs = [run("same", appID: "writer", instanceID: "one"),
                      run("same", appID: "writer", instanceID: "two"),
                      run("same", appID: "editor", instanceID: "one")]
        let forward = AgentXWorkspaceSnapshot.project(state: value, now: now)
        value.runs.reverse()
        let reversed = AgentXWorkspaceSnapshot.project(state: value, now: now)
        XCTAssertEqual(Set(forward.inbox.map(\.id)).count, 3)
        XCTAssertEqual(forward.inbox.map(\.id), reversed.inbox.map(\.id))
    }

    func testTravelAttentionHasOneRecoverableTargetWithoutDuplicatingPostcards() {
        var value = state()
        value.apps.append(.init(id: "blackcat", name: "BlackCat", kind: .blackcat))
        let attention = AgentXWorkspaceSnapshot.project(state: value, travelAttention: true, now: now)
        XCTAssertEqual(attention.inbox.map(\.target), [.travelPrompt])
        XCTAssertEqual(attention.inbox.first?.kind, .review)
        let postcard = MailboxEntry.postcard(id: UUID(), date: now)
        let original = AgentXWorkspaceSnapshot.project(state: value, externalEntries: [postcard], travelAttention: true, now: now)
        XCTAssertEqual(original.inbox.map(\.target), [.external(postcard.destination)])
        value.apps[value.apps.count - 1].enabled = false
        XCTAssertTrue(AgentXWorkspaceSnapshot.project(state: value, travelAttention: true, now: now).inbox.isEmpty)
    }

    func testWorkbenchTasksAppearOnHomeWithoutCreatingInboxCopies() {
        var value = state()
        value.apps.append(.init(id: "workbench", name: "Agent 工作台", kind: .workbench))
        var active = WorkbenchTask(instanceID: UUID(), title: "原生进行中")
        active.status = .running; active.createdAt = now
        var readResult = WorkbenchTask(instanceID: UUID(), title: "已读原生成果")
        readResult.status = .completed; readResult.unread = false
        readResult.createdAt = now.addingTimeInterval(10)
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, workbenchTasks: [active, readResult], now: now)
        XCTAssertTrue(snapshot.inbox.isEmpty)
        XCTAssertEqual(snapshot.ongoing.map(\.target), [.external(.task(active.id))])
        XCTAssertEqual(snapshot.recentResults.map(\.target), [.external(.task(readResult.id))])
        XCTAssertEqual(snapshot.lastWork?.target, .external(.task(readResult.id)))
        value.apps[value.apps.count - 1].enabled = false
        let disabled = AgentXWorkspaceSnapshot.project(state: value, workbenchTasks: [active, readResult], now: now)
        XCTAssertTrue(disabled.ongoing.isEmpty)
        XCTAssertTrue(disabled.recentResults.isEmpty)
        XCTAssertNil(disabled.lastWork)
    }

    func testSingleApplicationScopesHostTargetsButKeepsPlatformGovernance() {
        var value = state()
        value.singleAppID = "writer"
        value.runs = [run("writer-result"), run("editor-result", appID: "editor", offset: 10),
                      run("editor-active", appID: "editor", status: .running, offset: 20)]
        let snapshot = AgentXWorkspaceSnapshot.project(state: value,
            approvals: [approval("writer-approval"), approval("editor-approval", appID: "editor")],
            pendingConfiguration: ["writer", "editor"], pendingManager: ["provider/local"], now: now)
        XCTAssertEqual(Set(snapshot.inbox.map(\.target)), Set([
            .run(appID: "writer", instanceID: "member", runID: "writer-result"),
            .toolApproval(appID: "writer", runID: "run-writer-approval", approvalID: "writer-approval"),
            .configuration(appID: "writer"), .manager(target: "provider/local")
        ]))
        XCTAssertEqual(snapshot.recentResults.map(\.target), [.run(appID: "writer", instanceID: "member", runID: "writer-result")])
        XCTAssertTrue(snapshot.ongoing.isEmpty)
        XCTAssertEqual(snapshot.lastWork?.target, .run(appID: "writer", instanceID: "member", runID: "writer-result"))
    }

    func testSingleApplicationScopesExternalSourcesAndTravelAttention() {
        var value = state()
        value.apps += [.init(id: "workbench", name: "Agent 工作台", kind: .workbench),
                       .init(id: "blackcat", name: "BlackCat", kind: .blackcat)]
        var task = WorkbenchTask(instanceID: UUID(), title: "原生任务")
        task.status = .running; task.createdAt = now
        let externalTask = MailboxEntry(id: "task", title: "工作台任务", subtitle: "需要确认", date: now,
                                       kind: .approval, destination: .task(task.id))
        let postcard = MailboxEntry.postcard(id: UUID(), date: now)
        for single in ["writer", "workbench", "blackcat", "missing"] {
            value.singleAppID = single
            let snapshot = AgentXWorkspaceSnapshot.project(state: value, externalEntries: [externalTask, postcard],
                                                           travelAttention: true, workbenchTasks: [task], now: now)
            let expected: [AgentXWorkspaceTarget] = single == "workbench" ? [.external(.task(task.id))] : single == "blackcat" ? [.external(postcard.destination)] : []
            XCTAssertEqual(snapshot.inbox.map(\.target), expected, single)
            XCTAssertEqual(snapshot.ongoing.count, single == "workbench" ? 1 : 0, single)
            let fallback = AgentXWorkspaceSnapshot.project(state: value, externalEntries: [externalTask], travelAttention: true, now: now)
            XCTAssertEqual(fallback.inbox.contains { $0.target == .travelPrompt }, single == "blackcat", single)
        }
    }

    func testInboxReturnRestoresNearestOriginalNeighborAfterMiddleResultIsRead() {
        var value = state()
        value.runs = (0..<20).map { run("result-\($0)", offset: TimeInterval(20 - $0)) }
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, now: now)
        let session = AgentXWorkspaceSession()
        session.filter = .results
        let visible = session.filteredItems(in: snapshot)
        let selected = visible[10]
        session.rememberInboxLocation(selected.id, visibleItems: visible)
        session.reconcileInboxLocation(in: snapshot)
        XCTAssertEqual(session.scrollAnchorID, selected.id, "An existing anchor must not move")
        XCTAssertEqual(session.focusedItemID, selected.id)
        value.runs[10].isRead = true
        let updated = AgentXWorkspaceSnapshot.project(state: value, now: now)
        session.reconcileInboxLocation(in: updated)
        XCTAssertEqual(session.scrollAnchorID, visible[11].id)
        XCTAssertEqual(session.focusedItemID, visible[11].id)
        XCTAssertEqual(session.selection, selected.id, "Keep source identity for the updated-item notice")
        XCTAssertEqual(session.filter, .results)
    }

    func testInboxReturnHandlesSeveralMissingNeighborsAndFallsBackToOriginalIndex() {
        var value = state()
        value.runs = (0..<20).map { run("result-\($0)", offset: TimeInterval(20 - $0)) }
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, now: now)
        let session = AgentXWorkspaceSession()
        session.filter = .results
        let visible = session.filteredItems(in: snapshot)
        session.rememberInboxLocation(visible[10].id, visibleItems: visible)
        let removed = Set(visible[8...12].map(\.target))
        value.runs.removeAll { removed.contains(.run(appID: $0.appID, instanceID: $0.instanceID, runID: $0.id)) }
        session.reconcileInboxLocation(in: AgentXWorkspaceSnapshot.project(state: value, now: now))
        XCTAssertEqual(session.scrollAnchorID, visible[13].id, "Equal-distance neighbors prefer the following row")
        XCTAssertEqual(session.focusedItemID, visible[13].id)
        session.rememberInboxLocation(visible[10].id, visibleItems: visible)
        value.runs = (0..<3).map { run("replacement-\($0)", offset: TimeInterval(3 - $0)) }
        let replacement = AgentXWorkspaceSnapshot.project(state: value, now: now)
        session.reconcileInboxLocation(in: replacement)
        XCTAssertEqual(session.scrollAnchorID, replacement.inbox.last?.id, "If all original neighbors vanished, clamp the original index")
        XCTAssertEqual(session.focusedItemID, replacement.inbox.last?.id)
        XCTAssertEqual(session.selection, visible[10].id)
        XCTAssertEqual(session.filter, .results)
    }

    func testSessionRetainsFilterSelectionAndReturnAnchorAcrossSnapshotChanges() {
        var value = state()
        value.runs = [run("result"), run("failed", status: .failed)]
        let snapshot = AgentXWorkspaceSnapshot.project(state: value, now: now)
        let session = AgentXWorkspaceSession()
        session.filter = .failures
        session.selection = snapshot.inbox.first?.id
        session.scrollAnchorID = snapshot.inbox.last?.id
        XCTAssertEqual(session.filteredItems(in: snapshot).map(\.kind), [.failure])
        let selection = session.selection, anchor = session.scrollAnchorID
        XCTAssertTrue(session.filteredItems(in: AgentXWorkspaceSnapshot.project(state: state(), now: now)).isEmpty)
        XCTAssertEqual(session.filter, .failures)
        XCTAssertEqual(session.selection, selection)
        XCTAssertEqual(session.scrollAnchorID, anchor)
    }
}
