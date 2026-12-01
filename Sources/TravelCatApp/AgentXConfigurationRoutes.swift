import Foundation
import TravelStorage

/// Called only after the desktop listener has authenticated its loopback owner token.
@MainActor
struct AgentXConfigurationRoutes {
    let writer: AgentXConfigurationWriter

    func handle(method: String, appID: String, body: Data) -> (Int, Data) {
        func errorResponse(_ status: Int, _ value: String) -> (Int, Data) {
            (status, (try? JSONSerialization.data(withJSONObject: ["error": value])) ?? Data("{}".utf8))
        }
        guard writer.owns(appID: appID) else { return errorResponse(404, "configuration_not_owned") }
        do {
            let snapshot: AgentXConfigurationSnapshot
            switch method {
            case "GET":
                guard body.isEmpty else { return errorResponse(400, "invalid_configuration_request") }
                snapshot = try writer.snapshot(appID: appID)
            case "POST":
                guard body.count <= 640_000 else { return errorResponse(400, "invalid_configuration_request") }
                let command: AgentXConfigurationCommand
                do {
                    try StrictJSONPreflight.validate(body)
                    let allowed: Set<String> = ["requestID", "expectedRevision", "operation", "name", "instance", "workflowDraft", "experienceDraft"]
                    guard let members = try StrictJSONPreflight.objectMembers(body), Set(members.keys).isSubset(of: allowed),
                          let rawRevision = members["expectedRevision"],
                          let revisionText = String(data: rawRevision, encoding: .utf8),
                          revisionText.wholeMatch(of: /[0-9]{1,19}/) != nil else { return errorResponse(400, "invalid_configuration_request") }
                    command = try JSONDecoder().decode(AgentXConfigurationCommand.self, from: body)
                } catch { return errorResponse(400, "invalid_configuration_request") }
                snapshot = try writer.execute(appID: appID, command: command)
            default: return errorResponse(405, "method_not_allowed")
            }
            return (200, try JSONEncoder().encode(snapshot))
        } catch let failure as AgentXConfigurationError {
            switch failure {
            case .conflict(let snapshot):
                struct Conflict: Encodable { let error = "revision_conflict"; let snapshot: AgentXConfigurationSnapshot }
                return (409, (try? JSONEncoder().encode(Conflict(snapshot: snapshot))) ?? Data("{}".utf8))
            case .duplicateRequest: return errorResponse(409, "request_id_conflict")
            case .busy: return errorResponse(409, "instance_busy")
            case .notFound: return errorResponse(404, "configuration_not_owned")
            case .invalid: return errorResponse(422, "invalid_configuration")
            case .unavailable: return errorResponse(503, "configuration_unavailable")
            }
        } catch { return errorResponse(503, "configuration_unavailable") }
    }
}
