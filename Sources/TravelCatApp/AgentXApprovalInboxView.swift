import SwiftUI

/// Model text is plain escaped text, never Markdown/HTML or a clickable instruction.
@MainActor
struct AgentXApprovalInboxView: View {
    @ObservedObject var controller: AgentXController
    let appID: String
    var approvalID: String? = nil
    @State private var records: [AgentXApprovalStore.Record] = []
    @State private var failure: String?
    @State private var decisionFailure: String?
    private func refresh() {
        do { records = try AgentXApprovalStore(root: controller.repository.root).snapshot(appID: appID); failure = nil }
        catch { failure = "审批记录暂不可用，请检查后重试。" }
    }
    private func decide(_ record: AgentXApprovalStore.Record, approve: Bool) {
        do { try controller.decideToolApproval(appID: appID, id: record.id, hash: record.hash, approve: approve); decisionFailure = nil; refresh() }
        catch { refresh(); decisionFailure = "审批已失效或保存失败，操作未获批准。" }
    }
    static func escaped(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            if scalar.value == 10 || scalar.value == 9 { return String(scalar) }
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                return String(format: "\\u%04x", scalar.value)
            }
            return String(scalar)
        }.joined()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("工具审批").font(.headline); Spacer(); Button("刷新") { decisionFailure = nil; refresh() } }
            if let failure { Text(failure).foregroundStyle(.red) }
            if let decisionFailure { Text(decisionFailure).foregroundStyle(.red) }
            ForEach(records.filter { (approvalID != nil && $0.id == approvalID) || (approvalID == nil && (([.pending, .approved].contains($0.state) && $0.expires > Date()) || $0.outcome == "uncertain_reconciliation_required")) }, id: \.id) { record in
                AgentXCard {
                    Text(verbatim: record.tool + " · " + Self.escaped(record.path)).font(.headline)
                    Text(verbatim: "任务：" + record.runID).font(.caption)
                    Text("\(record.bytes) 字节 · 到期 \(record.expires.formatted())")
                    if let digest = record.digest { Text(verbatim: "内容 SHA-256：" + digest).font(.caption).textSelection(.enabled) }
                    Text(verbatim: "参数摘要：" + record.hash).font(.caption).textSelection(.enabled)
                    if let preview = record.preview {
                        Text("写入内容预览（来自模型）").font(.caption)
                        ScrollView { Text(verbatim: Self.escaped(preview)).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180)
                    }
                    if [.pending, .approved].contains(record.state), record.expires <= Date() {
                        Text("原审批已过期，未执行新的批准。请返回收件箱核对任务状态。").foregroundStyle(.orange)
                    } else if record.state == .pending {
                        HStack { Button("拒绝", role: .destructive) { decide(record, approve: false) }; Button("批准一次") { decide(record, approve: true) } }
                    } else if record.state == .approved { Text("已批准，等待宿主执行。") }
                    else if record.outcome == "uncertain_reconciliation_required" { Text("执行结果待核对；系统不会自动重放。真的要重试前，请先检查目标文件。").foregroundStyle(.orange) }
                    else { Text("原审批已处理：" + record.state.rawValue + "。打开此页不会再次执行。") }
                }
            }
            if let approvalID, !records.contains(where: { $0.id == approvalID }) {
                Text("原审批已不可用，请返回收件箱刷新核对；未批准任何新操作。").foregroundStyle(.orange)
            } else if records.isEmpty { Text("暂无工具审批。").foregroundStyle(.secondary) }
        }.task(id: appID) {
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}
