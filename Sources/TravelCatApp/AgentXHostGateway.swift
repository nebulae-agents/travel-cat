import Foundation
import Darwin

enum AgentXGatewayExecutionContext {
    @TaskLocal static var requestID: String?
}

/// Gateway ownership for Controller conversations and individual workflow steps.
@MainActor
final class AgentXHostGateway {
    struct Plan: Equatable {
        let appID: String
        let permission: AgentXExecutionPolicy
        let instanceID: String
        let provider: AgentXProvider
        let binding: AgentXGatewayConfiguration.Binding
        let credentialProfile: String?
    }
    private let root: URL
    let budget: AgentXGatewayBudget
    private var lease: AgentXWriterRootLease?
    private let pi: AgentXPiRuntime
    private var approvalsRecovered = false
    private var active: [String: AgentXModelGateway] = [:]
    func cancel(runID: String) { active[runID]?.close() }

    init(root: URL, pi: AgentXPiRuntime, budget: AgentXGatewayBudget, lease: AgentXWriterRootLease?) {
        self.root = root; self.pi = pi; self.budget = budget; self.lease = lease
        approvalsRecovered = lease != nil
    }

    func ensureLease() throws {
        if lease == nil { lease = try AgentXWriterRootLease(root: root) }
        if !approvalsRecovered { try AgentXApprovalStore(root: root).recover(); approvalsRecovered = true }
    }

    func plan(appID: String, instanceID: String, provider: AgentXProvider, model: String, state: AgentXState) throws -> Plan? {
        let required = try budget.requiresGateway()
        var info = stat()
        if lstat(root.appendingPathComponent("manager/gateway.yaml").path, &info) == -1 {
            guard errno == ENOENT, !required else { throw AgentXBudgetFailure.unavailable }
            return nil
        }
        let binding = try AgentXGatewayConfiguration.load(root: root).binding(appID: appID, state: state)
        guard provider.id == binding.providerID, model == binding.model,
              state.providers.first(where: { $0.id == provider.id }) == provider,
              let member = state.instances.first(where: { $0.id == instanceID && $0.appID == appID }) else {
            throw AgentXError.invalid("会话或工作流模型与应用网关绑定不一致。")
        }
        // Retained for the Controller lifetime, or shared with the desktop writer.
        try ensureLease()
        guard let application = state.apps.first(where: { $0.id == appID }) else { throw AgentXError.unavailable }
        let permission = try AgentXExecutionPolicy(root: root, application: application, provider: provider)
        return Plan(appID: appID, permission: permission, instanceID: instanceID, provider: provider, binding: binding,
                    credentialProfile: member.credentialProfile ?? provider.credentialProfile)
    }

    func respond(plan: Plan, runtime: AgentXTextRuntime, messages: [AgentXMessage],
                 credential: @escaping () throws -> String?, currentPermission: (() throws -> AgentXExecutionPolicy)? = nil) async throws -> String {
        guard let ownerRunID = AgentXPiExecutionContext.runID else { throw AgentXError.unavailable }
        let requestID = AgentXGatewayExecutionContext.requestID ?? ownerRunID
        let appID = plan.appID, budget = budget
        var billingID = requestID
        let broker: AgentXToolBroker?
        if runtime == .pi {
            guard let currentPermission else { throw AgentXError.unavailable }
            broker = AgentXToolBroker(root: root, appID: appID, runID: ownerRunID, store: AgentXApprovalStore(root: root), permission: currentPermission)
        } else { broker = nil }
        let proxy = try AgentXModelGateway(appID: appID, runID: requestID, provider: plan.provider, binding: plan.binding, permission: plan.permission,
            credential: credential,
            beforeSubmit: { try budget.reserve(appID: appID, runID: billingID, provider: plan.provider,
                                               model: plan.binding.model, maxOutputTokens: plan.binding.maxOutputTokens, parentRunID: requestID) },
            onUsage: { try budget.observe(appID: appID, runID: billingID, input: $0, output: $1) },
            onComplete: { trusted in
                if trusted { try budget.complete(appID: appID, runID: billingID) }
                else { try budget.abandon(appID: appID, runID: billingID) }
            }, onClose: { try budget.abandon(appID: appID, runID: billingID) }, tools: broker, onTurn: { billingID = $0 })
        active[ownerRunID] = proxy
        defer { proxy.close(); active.removeValue(forKey: ownerRunID) }
        do {
            let baseURL = try await proxy.start()
            return try await withTaskCancellationHandler {
                if runtime == .pi {
                    var local = plan.provider
                    local.baseURL = baseURL
                    let prepared = try pi.prepare(provider: local, model: plan.binding.model, secret: nil, messages: messages)
                    guard var payload = try JSONSerialization.jsonObject(with: prepared) as? [String: Any] else { throw AgentXError.corrupt }
                    payload["gatewayToken"] = proxy.token
                    payload["toolToken"] = proxy.toolToken
                    payload["toolsVersion"] = 1
                    payload["runTimeoutSeconds"] = 300
                    payload["maxOutputTokens"] = plan.binding.maxOutputTokens
                    payload["timeoutSeconds"] = plan.binding.timeoutSeconds
                    // Keep the outer workflow run ID for process-stop evidence; billing uses the step ID.
                    let sandbox = try plan.permission.sandbox(gatewayURL: baseURL, runID: ownerRunID, brokerOnly: true)
                    return try await AgentXPermissionContext.$sandbox.withValue(sandbox) {
                        try await pi.execute(runID: ownerRunID, payload: JSONSerialization.data(withJSONObject: payload), progress: { _ in })
                    }
                }
                return try await Self.nativeResponse(baseURL: baseURL, token: proxy.token, model: plan.binding.model,
                                                     messages: messages, timeout: plan.binding.timeoutSeconds)
            } onCancel: { Task { @MainActor in proxy.close() } }
        } catch {
            proxy.close()
            if Task.isCancelled { throw CancellationError() }
            if let reason = proxy.budgetFailure { throw AgentXError.invalid(reason) }
            throw AgentXError.invalid("模型网关请求未完成，请检查配置、连接或请求限额。")
        }
    }

    private static func nativeResponse(baseURL: String, token: String, model: String, messages: [AgentXMessage], timeout: Int) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Double(timeout)
        configuration.timeoutIntervalForResource = Double(timeout)
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil; configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: baseURL + "/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "stream": true,
            "messages": messages.map { ["role": $0.role, "content": $0.content] }])
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AgentXError.unavailable }
        var stream = AgentXGatewaySSE(secret: "")
        var answer = ""
        for try await byte in bytes {
            try Task.checkCancellation()
            let output = try stream.append(byte)
            // Only the bounded, normalized gateway frames are consumed here.
            for frame in String(decoding: output, as: UTF8.self).components(separatedBy: "\n\n") where frame.hasPrefix("data: {") {
                let fields = try JSONSerialization.jsonObject(with: Data(frame.dropFirst(6).utf8)) as? [String: Any]
                if let choices = fields?["choices"] as? [[String: Any]], let delta = choices.first?["delta"] as? [String: Any],
                   let text = delta["content"] as? String { answer += text }
            }
            if stream.finished { break }
        }
        guard stream.finished, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentXError.corrupt }
        return answer
    }
}
