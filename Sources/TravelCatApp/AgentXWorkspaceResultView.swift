import SwiftUI

/// Read-only view of one original run. Resolve its complete identity again on every render.
@MainActor
struct AgentXWorkspaceResultView: View {
    @ObservedObject var controller: AgentXController
    let location: AgentXConversationLocation

    init(controller: AgentXController, location: AgentXConversationLocation) {
        self.controller = controller
        self.location = location
    }

    var body: some View {
        let matches = controller.state.runs.filter {
            $0.appID == location.appID && $0.instanceID == location.instanceID && $0.id == location.runID
        }
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                Text("原任务成果").font(.title2.bold())
                Spacer(minLength: 12)
                Button("返回工作台", systemImage: "arrow.left") { controller.returnToWorkspace() }
                    .frame(minHeight: 44)
            }
            if matches.count == 1, let run = matches.first {
                result(run)
                if run.purpose == .configuration,
                   controller.state.instances.contains(where: { $0.appID == run.appID && $0.id == run.instanceID }) {
                    Button("在应用后台处理这条建议") { controller.openRun(run) }.frame(minHeight: 44)
                }
            } else {
                AgentXCard {
                    Label("原成果暂不可用", systemImage: "exclamationmark.circle").font(.headline)
                    Text(matches.isEmpty ? "当前记录中未找到这份原成果。请返回原列表刷新后重试。" :
                         "当前记录无法唯一定位这份原成果。请返回原列表，核对来源后重试。")
                        .foregroundStyle(AgentXTheme.muted)
                    identity(appID: location.appID, instanceID: location.instanceID, runID: location.runID)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("workspace-result")
    }

    private func result(_ run: AgentXRun) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            AgentXCard {
                identity(appID: run.appID, instanceID: run.instanceID, runID: run.id)
                Text("用途：" + purposeTitle(run.purpose)).font(.callout)
                Text(verbatim: run.displayedStatus).font(.callout.bold())
                if let failure = run.failure { Text(verbatim: failure).foregroundStyle(.orange).textSelection(.enabled) }
                if let failure = run.auditFailure {
                    Text(verbatim: "记录保存提示：" + failure).foregroundStyle(.orange).textSelection(.enabled)
                }
                if run.requiresProcessReview == true {
                    Label("运行进程待核对", systemImage: "questionmark.circle").foregroundStyle(.orange)
                }
            }
            AgentXCard {
                Text("本次输入").font(.headline)
                Text(verbatim: run.prompt.isEmpty ? "原运行没有记录输入。" : run.prompt).textSelection(.enabled)
            }
            AgentXCard {
                Text("成果回复").font(.headline)
                AgentXReplyAnchor().frame(height: 1).accessibilityHidden(true)
                    .id([run.appID, run.instanceID, run.id])
                if run.response.isEmpty {
                    Text((run.workflowSteps ?? []).isEmpty ? "原运行尚未记录回复。" : "原运行未记录汇总回复，已记录的步骤结果见下方。")
                        .foregroundStyle(AgentXTheme.muted)
                } else {
                    Text(verbatim: run.response).textSelection(.enabled)
                        .accessibilityIdentifier("workspace-result-response")
                }
            }
            if let steps = run.workflowSteps, !steps.isEmpty {
                Text("工作流步骤").font(.headline)
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    AgentXCard {
                        Text(verbatim: step.name).font(.headline)
                        Text(verbatim: "步骤：" + step.id).font(.caption).textSelection(.enabled)
                        Text(verbatim: "成员：" + step.instanceID).font(.caption).textSelection(.enabled)
                        if let runID = step.runID {
                            Text(verbatim: "运行：" + runID).font(.caption).textSelection(.enabled)
                        }
                        Text(verbatim: step.status.label).font(.callout)
                        if let failure = step.failure {
                            Text(verbatim: failure).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if !step.output.isEmpty { Text(verbatim: step.output).textSelection(.enabled) }
                        else { Text("该步骤尚未记录输出。").foregroundStyle(AgentXTheme.muted) }
                    }
                }
            }
        }
    }

    private func identity(appID: String, instanceID: String, runID: String?) -> some View {
        let apps = controller.state.apps.filter { $0.id == appID }
        let members = controller.state.instances.filter { $0.appID == appID && $0.id == instanceID }
        return VStack(alignment: .leading, spacing: 5) {
            if apps.count == 1, let app = apps.first { Text(verbatim: "应用：" + app.name).font(.headline) }
            Text(verbatim: "应用标识：" + appID).font(.caption)
            if members.count == 1, let member = members.first { Text(verbatim: "成员：" + member.name) }
            Text(verbatim: "成员标识：" + instanceID).font(.caption)
            Text(verbatim: "运行标识：" + (runID ?? "原记录未提供")).font(.caption)
        }.textSelection(.enabled)
    }

    private func purposeTitle(_ purpose: AgentXRunPurpose?) -> String {
        switch purpose {
        case .configuration: "配置建议"
        case .characterPreview: "人物试说"
        case .workflow: "工作流"
        case .usageAssistant: "使用助手"
        case nil: "对话"
        }
    }
}
