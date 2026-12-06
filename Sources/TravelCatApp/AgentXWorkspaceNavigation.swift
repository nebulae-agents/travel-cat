import Foundation

@MainActor
extension AgentXController {
    var workspacePendingConfigurationApps: [String] {
        state.apps.filter { hasPendingConfiguration(appID: $0.id) }.map(\.id)
    }

    func workspaceSnapshot(externalEntries: [MailboxEntry] = [], travelAttention: Bool = false,
                           workbenchTasks: [WorkbenchTask] = [], now: Date = Date()) -> AgentXWorkspaceSnapshot {
        .project(state: state, approvals: workspaceApprovals, externalEntries: externalEntries,
                 travelAttention: travelAttention, pendingConfiguration: workspacePendingConfigurationApps,
                 workbenchTasks: workbenchTasks, now: now)
    }

    /// Reads existing ledgers without expiring, initializing, approving or reconciling them.
    func refreshWorkspaceApprovals(now: Date = Date()) {
        guard isLoaded else { return }
        var records: [AgentXApprovalStore.Record] = []
        var issues: [String] = []
        for app in enabledApps {
            do { records += try AgentXApprovalStore(root: repository.root).snapshot(appID: app.id) }
            catch {
                records += workspaceApprovals.filter { $0.appID == app.id }
                issues.append(app.name + "：审批记录暂不可用，保留上次状态，请刷新核对。")
            }
        }
        let signature = records.map {
            [$0.appID, $0.runID, $0.id, $0.hash, $0.state.rawValue,
             $0.outcome ?? "", String($0.expires.timeIntervalSinceReferenceDate), String($0.expires <= now)].joined(separator: "\u{1f}")
        }.sorted().joined(separator: "\u{1e}") + issues.joined()
        guard signature != workspaceApprovalSignature else { return }
        workspaceApprovalSignature = signature
        workspaceApprovals = records
        workspaceApprovalIssues = issues
        didChange?()
    }

    func openWorkspace(_ destination: AgentXPage = .home) {
        guard destination.isWorkspace else { return }
        workspaceSelectedApprovalID = nil
        navigate(to: destination)
    }

    @discardableResult
    func openWorkspaceWorkbench() -> Bool {
        guard selectApplication("workbench") else { return false }
        navigate(to: .chat)
        return true
    }

    func returnToWorkspace() {
        openWorkspace(workspaceReturnPage ?? .workspaceInbox)
    }

    /// Re-resolve complete identity against current facts; never pick a similar member or run.
    @discardableResult
    func openWorkspaceTarget(_ target: AgentXWorkspaceTarget) -> Bool {
        let origin = page.isWorkspace ? page : workspaceReturnPage
        switch target {
        case let .run(appID, instanceID, runID):
            let matches = state.runs.filter { $0.appID == appID && $0.instanceID == instanceID && $0.id == runID }
            guard matches.count == 1, let run = matches.first,
                  AgentXApplicationPolicy.isEnabled(appID, in: state),
                  run.purpose != nil || state.instances.contains(where: { $0.appID == appID && $0.id == instanceID }) else {
                errorMessage = "原成果或所属成员已不可用，请保留当前列表并检查来源。"; return false
            }
            if run.purpose != nil {
                guard selectApplication(appID) else { return false }
                navigate(to: .result)
                workspaceResultLocation = .init(appID: appID, instanceID: instanceID, runID: runID)
                workspaceResultLocations[appID] = workspaceResultLocation
            } else { openRun(run) }
            guard selectedAppID == appID else { return false }
        case let .toolApproval(appID, runID, approvalID):
            do {
                let records = try AgentXApprovalStore(root: repository.root).snapshot(appID: appID)
                guard let record = records.first(where: { $0.id == approvalID && $0.runID == runID }),
                      record.outcome == "uncertain_reconciliation_required" ||
                        ([.pending, .approved].contains(record.state) && record.expires > Date()) else {
                    throw AgentXError.unavailable
                }
                guard selectApplication(appID) else { return false }
                navigate(to: .inbox)
                workspaceSelectedApprovalID = approvalID
            } catch {
                errorMessage = "原审批已失效或暂不可读，未批准任何操作。"; return false
            }
        case let .configuration(appID):
            guard hasPendingConfiguration(appID: appID), selectApplication(appID) else {
                errorMessage = "原配置操作已处理或不可用，请刷新核对。"; return false
            }
            navigate(to: .appSettings)
        case .manager:
            // Manager-owned operations are supplied by the separate configuration integration.
            errorMessage = "原管理操作暂不可用，请返回来源核对。"; return false
        case .external, .travelPrompt:
            return false // The host owns workbench and travel actions.
        }
        workspaceReturnPage = origin
        return true
    }
}
