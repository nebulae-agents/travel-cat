import SwiftUI

@MainActor
struct AgentXWorkspaceView: View {
    @ObservedObject var controller: AgentXController
    let snapshot: AgentXWorkspaceSnapshot
    let inbox: Bool
    let open: (AgentXWorkspaceTarget) -> Void
    @ObservedObject private var session: AgentXWorkspaceSession
    @FocusState private var focusedItemID: String?

    init(controller: AgentXController, snapshot: AgentXWorkspaceSnapshot, inbox: Bool,
         open: @escaping (AgentXWorkspaceTarget) -> Void) {
        self.controller = controller
        self.snapshot = snapshot
        self.inbox = inbox
        self.open = open
        self.session = controller.workspaceSession
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if inbox { inboxContent } else { homeContent }
            }
            .padding(28)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollPosition(id: scrollPosition, anchor: .top)
        .task(id: inbox) {
            await Task.yield()
            if inbox { session.reconcileInboxLocation(in: snapshot) }
            await Task.yield()
            focusedItemID = inbox ? session.focusedItemID : session.homeFocusedItemID
        }
        .onChange(of: inbox ? session.filteredItems(in: snapshot).map(\.id) : []) { _, _ in
            if inbox, session.reconcileInboxLocation(in: snapshot) {
                focusedItemID = session.focusedItemID
            }
        }
        .onChange(of: focusedItemID) { _, id in
            guard let id else { return }
            if inbox { session.focusedItemID = id } else { session.homeFocusedItemID = id }
        }
        .accessibilityIdentifier(inbox ? "workspace-inbox" : "workspace-home")
    }

    private var scrollPosition: Binding<String?> {
        Binding(get: { inbox ? session.scrollAnchorID : session.homeScrollAnchorID }, set: { id in
            guard let id else { return }
            if inbox { session.scrollAnchorID = id } else { session.homeScrollAnchorID = id }
        })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text(inbox ? "收件箱" : "继续我的工作").font(.system(size: 26, weight: .semibold))
                Spacer(minLength: 8)
                if !inbox {
                    Button("收件箱 · \(snapshot.inbox.count)") { controller.navigate(to: .workspaceInbox) }
                        .frame(minHeight: 44)
                }
            }
            Text(inbox ? "从原任务查看结果、确认事项，或阅读旅行来信。" : "接着上次的任务，查看需要你决定的事和最新成果。")
                .foregroundStyle(AgentXTheme.muted)
        }
    }

    @ViewBuilder private var homeContent: some View {
        section("上次的任务") {
            if let item = snapshot.lastWork { row(item, scope: "continue") }
            else {
                AgentXCard {
                    Label("从一个目标开始", systemImage: "bubble.left.and.bubble.right").font(.headline)
                    Text("选择应用，开始对话或发起任务。成果会留在这里，方便下次继续。")
                        .foregroundStyle(AgentXTheme.muted)
                    Button("打开应用库") { controller.navigate(to: .apps) }.frame(minHeight: 44)
                }
            }
        }
        if !snapshot.ongoing.isEmpty {
            section("进行中 · \(snapshot.ongoing.count)") {
                ForEach(snapshot.ongoing) { row($0, scope: "ongoing") }
            }
        }
        section("等我决定") {
            let decisions = snapshot.inbox.filter { $0.kind.requiresDecision }
            if decisions.isEmpty {
                empty("暂时没有需要你决定的事项", symbol: "checkmark.circle")
            } else {
                ForEach(decisions) { row($0, scope: "decision") }
            }
        }
        section("最新成果") {
            if snapshot.recentResults.isEmpty {
                empty("完成任务后，在这里查看成果并继续处理。", symbol: "tray")
            } else {
                ForEach(snapshot.recentResults) { row($0, scope: "result") }
            }
        }
    }

    private var inboxContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Picker("筛选事项", selection: $session.filter) {
                    ForEach(AgentXWorkspaceFilter.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.menu).frame(maxWidth: 220, alignment: .leading)
                Spacer(minLength: 0)
                Text("\(session.filteredItems(in: snapshot).count) 项")
                    .font(.caption).foregroundStyle(AgentXTheme.muted)
            }
            if let selected = session.selection, !snapshot.inbox.contains(where: { $0.id == selected }) {
                Label("刚才的事项已更新；其余事项和筛选仍保留。", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(AgentXTheme.muted)
            }
            LazyVStack(alignment: .leading, spacing: 12) {
                if session.filteredItems(in: snapshot).isEmpty {
                    empty(snapshot.inbox.isEmpty ? "暂时没有待处理事项" : "这个筛选下暂无事项", symbol: "tray")
                } else {
                    ForEach(session.filteredItems(in: snapshot)) { row($0) }
                }
            }.scrollTargetLayout()
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            LazyVStack(alignment: .leading, spacing: 12, content: content).scrollTargetLayout()
        }
    }

    private func empty(_ text: String, symbol: String) -> some View {
        AgentXCard {
            Label(text, systemImage: symbol).foregroundStyle(AgentXTheme.muted)
        }
    }

    private func row(_ item: AgentXWorkspaceItem, scope: String = "") -> some View {
        let rowID = scope.isEmpty ? item.id : scope + ":" + item.id
        let selected = inbox ? session.selection == item.id : session.homeSelection == rowID
        return Button {
            if inbox {
                session.rememberInboxLocation(item.id, visibleItems: session.filteredItems(in: snapshot))
            } else {
                session.homeSelection = rowID
                session.homeScrollAnchorID = rowID
                session.homeFocusedItemID = rowID
            }
            open(item.target)
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: item.kind.symbol).font(.title3)
                    .foregroundStyle(item.kind == .failure || item.kind == .review ? .orange : AgentXTheme.accent)
                    .frame(width: 26).padding(.top, 2)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.kind.title).font(.caption).foregroundStyle(AgentXTheme.muted)
                        Spacer(minLength: 8)
                        if item.date != .distantPast {
                            Text(item.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption).foregroundStyle(AgentXTheme.muted)
                        }
                    }
                    Text(verbatim: item.title).font(.headline).lineLimit(2)
                    Text(verbatim: item.detail).font(.callout).lineLimit(3).foregroundStyle(AgentXTheme.muted)
                    Label("查看原件", systemImage: "arrow.up.forward").font(.caption.weight(.medium)).foregroundStyle(AgentXTheme.accent)
                }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? AgentXTheme.accent.opacity(0.1) : AgentXTheme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(selected ? AgentXTheme.accent : AgentXTheme.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(rowID)
        .focused($focusedItemID, equals: rowID)
        .accessibilityIdentifier("workspace-item-" + rowID)
        .help("查看原任务或来信")
    }
}
