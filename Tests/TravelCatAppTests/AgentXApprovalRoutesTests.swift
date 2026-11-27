import XCTest
@testable import TravelCatApp

@MainActor
final class AgentXApprovalRoutesTests: XCTestCase {
    func testOwnerRoutesRejectChildCrossAppTamperReplayAndExpiry() throws {
        let root = URL(fileURLWithPath: "/private/tmp/approval-routes-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var now = Date()
        let store = AgentXApprovalStore(root: root, now: { now })
        let routes = AgentXApprovalRoutes(store: store, token: "owner-only")
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"hello\u001b[31m"}"#.utf8))
        let pending = try store.request(appID: "alpha", runID: "run-1", arguments: args)
        func decide(app: String = "alpha", hash: String? = nil, token: String = "owner-only") throws -> Int {
            try routes.handle(method: "POST", appID: app, id: pending.id, token: token,
                body: JSONSerialization.data(withJSONObject: ["decision": "approve", "hash": hash ?? args.hash])).0
        }
        XCTAssertEqual(try decide(token: "pi-tool-token"), 401)
        XCTAssertEqual(try decide(app: "beta"), 409)
        XCTAssertEqual(try decide(hash: "tampered"), 409)
        let listing = try routes.handle(method: "GET", appID: "alpha", id: nil, token: "owner-only", body: Data())
        XCTAssertEqual(listing.0, 200)
        XCTAssertTrue(String(decoding: listing.1, as: UTF8.self).contains("\\u001b"))
        XCTAssertEqual(try decide(), 200)
        XCTAssertEqual(try decide(), 409)
        let expiring = try store.request(appID: "alpha", runID: "run-2", arguments: args, lifetime: 1)
        now += 2
        XCTAssertEqual(try routes.handle(method: "POST", appID: "alpha", id: expiring.id, token: "owner-only",
            body: JSONSerialization.data(withJSONObject: ["decision": "approve", "hash": args.hash])).0, 409)
    }
}
