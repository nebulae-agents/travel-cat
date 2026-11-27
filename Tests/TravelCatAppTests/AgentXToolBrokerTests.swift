import XCTest
import TravelStorage
@testable import TravelCatApp

@MainActor
final class AgentXToolBrokerTests: XCTestCase {
    func testWriteRequiresDecisionThenCannotReplayAndReadUsesGrant() throws {
        let root = URL(fileURLWithPath: "/private/tmp/tool-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("apps/alpha/state"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var app = AgentXApplication(id: "alpha", name: "Alpha", kind: .chat)
        app.manifest = ["permissions": .object(["files": .array([.string("self")])])]
        let provider = AgentXProvider(id: "p", name: "P", baseURL: "http://127.0.0.1:1", models: ["m"])
        let store = AgentXApprovalStore(root: root)
        let broker = AgentXToolBroker(root: root, appID: "alpha", runID: "run-1", store: store,
            permission: { try AgentXExecutionPolicy(root: root, application: app, provider: provider) })
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"private body"}"#.utf8))
        let id = try broker.request(arguments: args)
        XCTAssertEqual(try broker.execute(id: id, arguments: args)["state"] as? String, "pending")
        let target = root.appendingPathComponent("apps/alpha/state/x")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try store.decide(id: id, appID: "alpha", hash: args.hash, approve: true)
        XCTAssertEqual(try broker.execute(id: id, arguments: args)["state"] as? String, "completed")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "private body")
        XCTAssertThrowsError(try broker.execute(id: id, arguments: args))
        let read = try AgentXToolArguments(tool: "read_file", data: Data(#"{"path":"state/x"}"#.utf8))
        let readID = try broker.request(arguments: read)
        XCTAssertEqual(try broker.execute(id: readID, arguments: read)["text"] as? String, "private body")
        let eventData = try JSONEncoder().encode(store.events(appID: "alpha"))
        XCTAssertFalse(String(decoding: eventData, as: UTF8.self).contains("private body"))
        XCTAssertEqual(try store.events(appID: "alpha").prefix(5).map(\.kind), ["tool.requested", "permission.allowed", "approval.approved", "permission.allowed", "approval.consumed"])
    }
    func testPersistenceFailureBeforeConsumePreventsWriteAndAfterEffectNeverReplays() throws {
        for phase in ["consume", "result"] {
            let root = URL(fileURLWithPath: "/private/tmp/tool-failure-\(UUID())")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("apps/alpha/state"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var app = AgentXApplication(id: "alpha", name: "Alpha", kind: .chat)
            app.manifest = ["permissions": .object(["files": .array([.string("self")])])]
            let provider = AgentXProvider(id: "p", name: "P", baseURL: "http://127.0.0.1:1", models: ["m"])
            let policy = try AgentXExecutionPolicy(root: root, application: app, provider: provider)
            let store = AgentXApprovalStore(root: root, persist: { data, url in
                let text = String(decoding: data, as: UTF8.self)
                if (phase == "consume" && text.contains("approval.consumed")) || (phase == "result" && text.contains("tool.result")) { throw AgentXError.unavailable }
                try AtomicFileWriter().write(data, to: url)
            })
            let broker = AgentXToolBroker(root: root, appID: "alpha", runID: "run-1", store: store, permission: { policy })
            let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"approved"}"#.utf8))
            let id = try broker.request(arguments: args)
            try store.decide(id: id, appID: "alpha", hash: args.hash, approve: true)
            XCTAssertThrowsError(try broker.execute(id: id, arguments: args))
            XCTAssertEqual(FileManager.default.fileExists(atPath: root.appendingPathComponent("apps/alpha/state/x").path), phase == "result")
            let recovered = AgentXApprovalStore(root: root)
            try recovered.recover()
            let record = try XCTUnwrap(recovered.list(appID: "alpha").first)
            XCTAssertEqual(record.state, phase == "result" ? .consumed : .expired)
            if phase == "result" { XCTAssertEqual(record.outcome, "uncertain_reconciliation_required") }
            XCTAssertThrowsError(try recovered.consume(id: id, appID: "alpha", runID: "run-1", hash: args.hash))
        }
    }
    func testRevocationAndLinksNeverWrite() throws {
        let root = URL(fileURLWithPath: "/private/tmp/tool-\(UUID())")
        let folder = root.appendingPathComponent("apps/alpha/state")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var app = AgentXApplication(id: "alpha", name: "Alpha", kind: .chat)
        app.manifest = ["permissions": .object(["files": .array([.string("self")])])]
        let provider = AgentXProvider(id: "p", name: "P", baseURL: "http://127.0.0.1:1", models: ["m"])
        let store = AgentXApprovalStore(root: root)
        let broker = AgentXToolBroker(root: root, appID: "alpha", runID: "run-1", store: store,
            permission: { try AgentXExecutionPolicy(root: root, application: app, provider: provider) })
        let original = folder.appendingPathComponent("original")
        try Data("safe".utf8).write(to: original)
        try FileManager.default.linkItem(at: original, to: folder.appendingPathComponent("hard"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("soft"), withDestinationURL: original)
        for name in ["hard", "soft"] {
            let args = try AgentXToolArguments(tool: "write_file", data: JSONSerialization.data(withJSONObject: ["path": "state/" + name, "text": "bad"]))
            let id = try broker.request(arguments: args)
            try store.decide(id: id, appID: "alpha", hash: args.hash, approve: true)
            XCTAssertThrowsError(try broker.execute(id: id, arguments: args))
        }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "safe")
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/new","text":"bad"}"#.utf8))
        let id = try broker.request(arguments: args)
        try store.decide(id: id, appID: "alpha", hash: args.hash, approve: true)
        app.manifest = [:]
        XCTAssertThrowsError(try broker.execute(id: id, arguments: args))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("new").path))
    }
}
