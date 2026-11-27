import Foundation
import AgentXAppSDK

/// Only the lease-owning host executes tools; child processes only submit matching calls.
@MainActor
final class AgentXToolBroker {
    let appID: String
    let runID: String
    private let root: URL
    private let store: AgentXApprovalStore
    private let permission: () throws -> AgentXExecutionPolicy
    private let expires: Date
    private var closed = false
    init(root: URL, appID: String, runID: String, store: AgentXApprovalStore,
         expires: Date = Date().addingTimeInterval(300), permission: @escaping () throws -> AgentXExecutionPolicy) {
        self.root = root; self.appID = appID; self.runID = runID; self.store = store; self.permission = permission; self.expires = expires
    }
    static var definitions: [[String: Any]] {
        ["read_file", "write_file"].map { name in
            var properties: [String: Any] = ["path": ["type": "string", "description": "Application-relative path under state/, artifacts/ or payload/."]]
            if name == "write_file" { properties["text"] = ["type": "string", "description": "UTF-8 text, at most 65536 bytes; requires owner approval."] }
            return ["type": "function", "function": ["name": name,
                "description": name == "read_file" ? "Read bounded UTF-8 text with host file grants." : "Write bounded UTF-8 text after explicit platform approval.",
                "parameters": ["type": "object", "properties": properties, "required": properties.keys.sorted(), "additionalProperties": false]]]
        }
    }
    private func access(_ arguments: AgentXToolArguments, id: String) throws -> AppFileAccess {
        guard !closed, Date() < expires else { throw AgentXError.unavailable }
        let policy: AgentXExecutionPolicy
        do { policy = try permission() }
        catch {
            try store.record(id: id, appID: appID, kind: "permission.denied", outcome: "denied")
            try store.invalidate(appID: appID, runID: runID)
            throw error
        }
        let path = "apps/\(appID)/" + arguments.path
        guard policy.appID == appID, policy.root.path == root.path,
              policy.fileGrants.contains(where: { (arguments.tool != "write_file" || $0.access == .readWrite) && path.hasPrefix($0.relativePath + "/") }) else {
            try store.record(id: id, appID: appID, kind: "permission.denied", outcome: "denied")
            try store.invalidate(appID: appID, runID: runID)
            throw AgentXError.unavailable
        }
        try store.record(id: id, appID: appID, kind: "permission.allowed")
        return try AppFileAccess(root: root, appID: appID, grants: policy.fileGrants)
    }
    func request(arguments: AgentXToolArguments) throws -> String {
        guard !closed else { throw AgentXError.unavailable }
        let record = try store.request(appID: appID, runID: runID, arguments: arguments, lifetime: min(120, expires.timeIntervalSinceNow))
        _ = try access(arguments, id: record.id)
        if arguments.tool == "read_file" { try store.decide(id: record.id, appID: appID, hash: arguments.hash, approve: true) }
        return record.id
    }
    func execute(id: String, arguments: AgentXToolArguments) throws -> [String: Any] {
        guard !closed, Date() < expires,
              let record = try store.list(appID: appID).first(where: { $0.id == id && $0.runID == runID && $0.hash == arguments.hash }) else { throw AgentXError.unavailable }
        if record.state == .pending { return ["state": "pending", "approvalID": id, "expires": ISO8601DateFormatter().string(from: record.expires)] }
        guard record.state == .approved else { throw AgentXError.unavailable }
        let files = try access(arguments, id: id)
        // The durable uncertainty marker is committed before either read or write.
        try store.consume(id: id, appID: appID, runID: runID, hash: arguments.hash)
        let path = "apps/\(appID)/" + arguments.path
        do {
            let text: String
            if arguments.tool == "write_file" {
                try files.write(Data(arguments.text!.utf8), relativePath: path)
                text = "Written \(arguments.bytes) UTF-8 bytes."
            } else {
                let data = try files.read(relativePath: path, maximumBytes: 65_536)
                guard let decoded = String(data: data, encoding: .utf8) else { throw AgentXError.corrupt }
                text = decoded
            }
            try store.record(id: id, appID: appID, kind: "tool.result", outcome: "completed")
            return ["state": "completed", "text": text]
        } catch {
            // A failed write may already have renamed; never claim no effect or retry.
            try? store.record(id: id, appID: appID, kind: "tool.uncertain", outcome: "uncertain_reconciliation_required")
            throw AgentXError.unavailable
        }
    }
    func close() throws {
        closed = true
        try store.invalidate(appID: appID, runID: runID)
    }
}
