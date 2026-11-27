import SwiftUI

/// Model text is plain escaped text, never Markdown/HTML or a clickable instruction.
@MainActor
struct AgentXApprovalInboxView: View {
    @ObservedObject var controller: AgentXController
    let appID: String
    @State private var records: [AgentXApprovalStore.Record] = []
    @State private var failure: String?
    @State private var decisionFailure: String?
    private func refresh() {
        do { records = try controller.toolApprovals(appID: appID); failure = nil }
        catch { failure = "审批记录暂不可用，请检查后重试。" }
    }
    private func decide(_ record: AgentXApprovalStore.Record, approve: Bool) {
        do { try controller.decideToolApproval(appID: appID, id: record.id, hash: record.hash, approve: approve); decisionFailure = nil; refresh() }
        catch { refresh(); decisionFailure = "审批已失效或保存失败，操作未获批准。" }
    }
    private func escaped(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            if scalar.value == 10 || scalar.value == 9 { return String(scalar) }
            if scalar.value < 32 || scalar.value == 127 || scalar.properties.generalCategory == .format || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) {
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
            ForEach(records.filter { [.pending, .approved].contains($0.state) || $0.outcome == "uncertain_reconciliation_required" }, id: \.id) { record in
                AgentXCard {
                    Text(verbatim: record.tool + " · " + escaped(record.path)).font(.headline)
                    Text(verbatim: "任务：" + record.runID).font(.caption)
                    Text("\(record.bytes) 字节 · 到期 \(record.expires.formatted())")
                    if let digest = record.digest { Text(verbatim: "内容 SHA-256：" + digest).font(.caption).textSelection(.enabled) }
                    Text(verbatim: "参数摘要：" + record.hash).font(.caption).textSelection(.enabled)
                    if let preview = record.preview {
                        Text("写入内容预览（来自模型）").font(.caption)
                        ScrollView { Text(verbatim: escaped(preview)).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 180)
                    }
                    if record.state == .pending {
                        HStack { Button("拒绝", role: .destructive) { decide(record, approve: false) }; Button("批准一次") { decide(record, approve: true) } }
                    } else if record.state == .approved { Text("已批准，等待宿主执行。") }
                    else { Text("执行结果待核对；系统不会自动重放。真的要重试前，请先检查目标文件。").foregroundStyle(.orange) }
                }
            }
            if records.isEmpty { Text("暂无工具审批。").foregroundStyle(.secondary) }
        }.task(id: appID) {
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}
