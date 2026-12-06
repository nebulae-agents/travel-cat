import Foundation
import Combine

/// Original identities only. A workspace entry is a query result, never another task or approval.
enum AgentXWorkspaceTarget: Hashable {
    case run(appID: String, instanceID: String, runID: String)
    case toolApproval(appID: String, runID: String, approvalID: String)
    case external(MailboxEntry.Destination)
    case configuration(appID: String)
    case manager(target: String)
    case travelPrompt

    var id: String {
        switch self {
        case .run(let appID, let instanceID, let runID): Self.key("run", [appID, instanceID, runID])
        case .toolApproval(let appID, let runID, let approvalID): Self.key("tool-approval", [appID, runID, approvalID])
        case .external(.task(let id)): Self.key("workbench-task", [id.uuidString])
        case .external(.postcard(let id)): Self.key("travel-postcard", [id.uuidString])
        case .configuration(let appID): Self.key("configuration", [appID])
        case .manager(let target): Self.key("manager", [target])
        case .travelPrompt: "travel-attention"
        }
    }
    private static func key(_ source: String, _ parts: [String]) -> String {
        source + ":" + parts.map { "\($0.utf8.count):\($0)" }.joined()
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct AgentXWorkspaceItem: Identifiable, Equatable {
    enum Kind: Int, Equatable {
        case review, approval, configuration, manager, failure, result, postcard, ongoing
        var title: String {
            switch self {
            case .review: "待核对"
            case .approval: "需要确认"
            case .configuration: "应用修改"
            case .manager: "平台修改"
            case .failure: "异常结果"
            case .result: "任务结果"
            case .postcard: "旅行来信"
            case .ongoing: "进行中"
            }
        }
        var symbol: String {
            switch self {
            case .review: "exclamationmark.circle"
            case .approval: "hand.raised"
            case .configuration: "slider.horizontal.3"
            case .manager: "gearshape.2"
            case .failure: "exclamationmark.triangle"
            case .result: "checkmark.bubble"
            case .postcard: "envelope"
            case .ongoing: "waveform.path"
            }
        }
        var requiresDecision: Bool { [.review, .approval, .configuration, .manager].contains(self) }
    }
    let target: AgentXWorkspaceTarget
    let title: String
    let detail: String
    let date: Date
    let kind: Kind
    var id: String { target.id }
}

/// A pure projection of supplied facts. Reading it cannot mark read, expire or approve a record.
struct AgentXWorkspaceSnapshot: Equatable {
    let inbox: [AgentXWorkspaceItem]
    let recentResults: [AgentXWorkspaceItem]
    let ongoing: [AgentXWorkspaceItem]
    let lastWork: AgentXWorkspaceItem?

    static func project(state: AgentXState, approvals: [AgentXApprovalStore.Record] = [],
                        externalEntries: [MailboxEntry] = [], travelAttention: Bool = false,
                        pendingConfiguration: [String] = [], pendingManager: [String] = [],
                        workbenchTasks: [WorkbenchTask] = [], now: Date = Date()) -> Self {
        let enabled = Set(state.apps.filter {
            $0.enabled && (state.singleAppID == nil || state.singleAppID == $0.id)
        }.map(\.id))
        let scopedExternalEntries = externalEntries.filter { entry in
            guard state.singleAppID != nil else { return true }
            switch entry.destination {
            case .task: return enabled.contains("workbench")
            case .postcard: return enabled.contains("blackcat")
            }
        }
        let runs = state.runs.filter { enabled.contains($0.appID) }
        let runItems = runs.map { runItem($0, state: state) }
        var inbox = runs.filter { $0.status.terminal && !$0.isRead }.map { runItem($0, state: state) }
        inbox += approvals.compactMap { record -> AgentXWorkspaceItem? in
            guard enabled.contains(record.appID) else { return nil }
            let uncertain = record.outcome == "uncertain_reconciliation_required"
            guard uncertain || ([.pending, .approved].contains(record.state) && record.expires > now) else { return nil }
            let app = state.apps.first { $0.id == record.appID }?.name ?? record.appID
            let status = uncertain ? "执行结果待核对" : record.state == .approved ? "已批准，等待宿主执行" : "等待你查看并决定"
            return .init(target: .toolApproval(appID: record.appID, runID: record.runID, approvalID: record.id),
                         title: record.tool + " · " + record.path, detail: app + " · " + status,
                         date: record.created, kind: uncertain ? .review : .approval)
        }
        inbox += scopedExternalEntries.map { entry in
            let kind: AgentXWorkspaceItem.Kind
            switch entry.kind {
            case .approval: kind = .approval
            case .failure: kind = .failure
            case .result: kind = .result
            case .postcard: kind = .postcard
            }
            return .init(target: .external(entry.destination), title: entry.title, detail: entry.subtitle, date: entry.date, kind: kind)
        }
        if enabled.contains("blackcat"), travelAttention,
           !scopedExternalEntries.contains(where: { if case .postcard = $0.destination { return true }; return false }) {
            inbox.append(.init(target: .travelPrompt, title: "旅行提醒待核对", detail: "打开旅行原件检查；提醒会在确认成功后更新。", date: now, kind: .review))
        }
        for appID in Set(pendingConfiguration).sorted() where enabled.contains(appID) {
            let name = state.apps.first { $0.id == appID }?.name ?? appID
            inbox.append(.init(target: .configuration(appID: appID), title: name + "的修改待确认",
                               detail: "打开原应用查看修改内容与保存结果。", date: now, kind: .configuration))
        }
        for target in Set(pendingManager).sorted() {
            inbox.append(.init(target: .manager(target: target), title: "平台修改待确认", detail: target, date: now, kind: .manager))
        }
        let tasks = enabled.contains("workbench") ? workbenchTasks : []
        let taskItems = tasks.map(workbenchItem)
        let latest = unique(runItems + taskItems).sorted(by: newestFirst)
        let recent = runs.filter { $0.status.terminal }.map { runItem($0, state: state) }
            + tasks.filter { !$0.status.active }.map(workbenchItem)
        let active = runs.filter { !$0.status.terminal }.map { runItem($0, state: state) }
            + tasks.filter { $0.status.active }.map(workbenchItem)
        return .init(inbox: unique(inbox.sorted(by: attentionFirst)),
                     recentResults: Array(unique(recent).sorted(by: newestFirst).prefix(8)),
                     ongoing: unique(active).sorted(by: newestFirst), lastWork: latest.first)
    }

    private static func runItem(_ run: AgentXRun, state: AgentXState) -> AgentXWorkspaceItem {
        let app = state.apps.first { $0.id == run.appID }?.name ?? run.appID
        let member = state.instances.first { $0.appID == run.appID && $0.id == run.instanceID }?.name ?? run.instanceID
        let title = run.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = (run.failure ?? run.response).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = [app, member, run.displayedStatus].filter { !$0.isEmpty }.joined(separator: " · ")
        let kind: AgentXWorkspaceItem.Kind = !run.status.terminal ? .ongoing : run.status == .unknown ? .review : run.status == .failed ? .failure : .result
        return .init(target: .run(appID: run.appID, instanceID: run.instanceID, runID: run.id),
                     title: title.isEmpty ? "未记录任务内容" : title,
                     detail: source + (preview.isEmpty ? "" : "\n" + String(preview.prefix(300))),
                     date: run.endedAt ?? run.startedAt, kind: kind)
    }

    private static func workbenchItem(_ task: WorkbenchTask) -> AgentXWorkspaceItem {
        let kind: AgentXWorkspaceItem.Kind = task.status.active ? .ongoing : task.status == .unknown ? .review : task.status == .failed ? .failure : .result
        let preview = WorkbenchConversationPresentation.latestAssistantBody(task)?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let date = max(task.createdAt, task.messages.map(\.date).max() ?? task.createdAt)
        return .init(target: .external(.task(task.id)), title: task.displayTitle,
                     detail: "Agent 工作台 · " + task.status.title + (preview.isEmpty ? "" : "\n" + String(preview.prefix(300))), date: date, kind: kind)
    }
    private static func attentionFirst(_ lhs: AgentXWorkspaceItem, _ rhs: AgentXWorkspaceItem) -> Bool {
        lhs.kind != rhs.kind ? lhs.kind.rawValue < rhs.kind.rawValue : newestFirst(lhs, rhs)
    }
    private static func newestFirst(_ lhs: AgentXWorkspaceItem, _ rhs: AgentXWorkspaceItem) -> Bool {
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        if lhs.id != rhs.id { return lhs.id < rhs.id }
        if lhs.title != rhs.title { return lhs.title < rhs.title }
        return lhs.detail < rhs.detail
    }
    private static func unique(_ items: [AgentXWorkspaceItem]) -> [AgentXWorkspaceItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }
}

enum AgentXWorkspaceFilter: String, CaseIterable, Identifiable {
    case all, decisions, failures, results, travel
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "全部"
        case .decisions: "等我决定"
        case .failures: "异常"
        case .results: "成果"
        case .travel: "旅行"
        }
    }
}

/// Window-local navigation state; no drafts or authoritative task state are copied here.
@MainActor
final class AgentXWorkspaceSession: ObservableObject {
    @Published var filter: AgentXWorkspaceFilter = .all
    @Published var selection: String?
    @Published var scrollAnchorID: String?
    @Published var focusedItemID: String?
    @Published var homeSelection: String?
    @Published var homeScrollAnchorID: String?
    @Published var homeFocusedItemID: String?
    private var returnItemIDs: [String] = []
    private var returnItemIndex: Int?

    func rememberInboxLocation(_ id: String, visibleItems: [AgentXWorkspaceItem]) {
        let ids = visibleItems.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return }
        returnItemIDs = ids
        returnItemIndex = index
        selection = id
        scrollAnchorID = id
        focusedItemID = id
    }

    /// Keep the original selection for the updated-item notice; repair only vanished positions.
    @discardableResult
    func reconcileInboxLocation(in snapshot: AgentXWorkspaceSnapshot) -> Bool {
        let visible = filteredItems(in: snapshot).map(\.id)
        let available = Set(visible)
        let missingAnchor = scrollAnchorID.map { !available.contains($0) } ?? false
        let missingFocus = focusedItemID.map { !available.contains($0) } ?? false
        guard missingAnchor || missingFocus else { return false }
        let replacement = nearestReturnItem(in: visible, available: available)
        if missingAnchor { scrollAnchorID = replacement }
        if missingFocus { focusedItemID = replacement }
        return true
    }

    private func nearestReturnItem(in visible: [String], available: Set<String>) -> String? {
        guard !visible.isEmpty else { return nil }
        if let index = returnItemIndex {
            for distance in 0..<returnItemIDs.count {
                // Prefer the following row when both original neighbors are equally close.
                for candidate in [index + distance, index - distance]
                    where returnItemIDs.indices.contains(candidate) {
                    let id = returnItemIDs[candidate]
                    if available.contains(id) { return id }
                }
            }
            return visible[min(index, visible.count - 1)]
        }
        return visible.first
    }

    func filteredItems(in snapshot: AgentXWorkspaceSnapshot) -> [AgentXWorkspaceItem] {
        snapshot.inbox.filter { item in
            switch filter {
            case .all: true
            case .decisions: item.kind.requiresDecision
            case .failures: item.kind == .failure
            case .results: item.kind == .result
            case .travel: item.kind == .postcard || item.target == .travelPrompt
            }
        }
    }
}
