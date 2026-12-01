import SwiftUI

@MainActor
final class AgentXApplicationNameEditor: ObservableObject, Identifiable {
    let id = UUID()
    @Published var name: String
    @Published private(set) var notice: String?
    @Published private(set) var retryingUnconfirmed = false
    private let controller: AgentXController
    private let appID: String
    private var revision: Int
    private var baseline: String

    init(controller: AgentXController, appID: String) throws {
        guard let revision = controller.configurationRevision(for: appID),
              let app = controller.state.apps.first(where: { $0.id == appID }) else {
            throw AgentXConfigurationError.unavailable
        }
        self.controller = controller; self.appID = appID
        self.revision = revision; self.name = app.name; self.baseline = app.name
        if let pending = controller.pendingApplicationRename(for: appID) {
            self.revision = pending.revision; self.name = pending.name
            retryingUnconfirmed = true
            notice = "上次保存尚未确认，请重试确认原名称；确认后可继续编辑。"
        }
    }

    var canSave: Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return retryingUnconfirmed || (!value.isEmpty && value != baseline)
    }

    func save() -> Bool {
        guard canSave else { return false }
        do {
            let pending = controller.pendingApplicationRename(for: appID)
            try controller.renameApplication(appID,
                name: pending?.name ?? name.trimmingCharacters(in: .whitespacesAndNewlines),
                expectedConfigurationRevision: pending?.revision ?? revision)
            retryingUnconfirmed = false
            notice = nil
            return true
        } catch {
            retryingUnconfirmed = controller.pendingApplicationRename(for: appID) != nil
            notice = error.localizedDescription
            return false
        }
    }

    func reload() {
        do {
            try controller.reloadConfiguration(appID)
            guard let revision = controller.configurationRevision(for: appID),
                  let app = controller.state.apps.first(where: { $0.id == appID }) else {
                throw AgentXConfigurationError.unavailable
            }
            self.revision = revision; name = app.name; baseline = app.name; notice = nil
        } catch { notice = error.localizedDescription }
    }
}

struct AgentXApplicationNameSheet: View {
    @ObservedObject var editor: AgentXApplicationNameEditor
    var close: () -> Void
    var saved: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("修改应用名称").font(.title2.bold())
            Text("用于应用列表和切换菜单，保存后立即生效。前台显示标题仍按应用呈现配置。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("应用名称", text: $editor.name).textFieldStyle(.roundedBorder)
                .accessibilityLabel("应用名称").disabled(editor.retryingUnconfirmed)
            if let notice = editor.notice {
                Text(notice).foregroundStyle(.orange).textSelection(.enabled)
                Text(editor.retryingUnconfirmed ? "上次保存结果尚未确认，请先重试确认；取消后重开仍可继续。" : "当前输入已保留。载入最新名称会放弃本次输入。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("放弃修改并载入最新名称") { editor.reload() }.disabled(editor.retryingUnconfirmed)
            }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button(editor.retryingUnconfirmed ? "重试确认名称" : "保存名称") { if editor.save() { saved() } }
                    .disabled(!editor.canSave).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 460)
        .interactiveDismissDisabled()
    }
}
