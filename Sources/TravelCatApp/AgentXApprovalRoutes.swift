import Foundation
import TravelStorage

/// Owner interface only. This credential is never included in a Pi payload.
@MainActor
struct AgentXApprovalRoutes {
    let store: AgentXApprovalStore
    let token: String
    func handle(method: String, appID: String, id: String?, token: String, body: Data) throws -> (Int, Data) {
        let empty = Data("{}".utf8)
        guard token == self.token else { return (401, empty) }
        do {
            try AgentXPackageFiles.validateID(appID)
            if method == "GET", id == nil, body.isEmpty {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .iso8601
                return (200, try encoder.encode(store.list(appID: appID)))
            }
            guard method == "POST", let id, body.count <= 1024 else { return (400, empty) }
            try StrictJSONPreflight.validate(body)
            guard let fields = try StrictJSONPreflight.objectMembers(body), Set(fields.keys) == Set(["hash", "decision"]),
                  let values = try JSONSerialization.jsonObject(with: body) as? [String: String], let hash = values["hash"],
                  let decision = values["decision"], ["approve", "deny"].contains(decision) else { return (400, empty) }
            try store.decide(id: id, appID: appID, hash: hash, approve: decision == "approve")
            return (200, empty)
        } catch { return (409, empty) }
    }
}
