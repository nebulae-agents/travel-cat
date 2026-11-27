import XCTest
import TravelStorage
@testable import TravelCatApp

@MainActor
final class AgentXApprovalStoreTests: XCTestCase {
    func testApprovalIsBoundSingleUseAndDurable() throws {
        let root = URL(fileURLWithPath: "/private/tmp/approval-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentXApprovalStore(root: root)
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/note.txt","text":"private body"}"#.utf8))
        let record = try store.request(appID: "alpha", runID: "run-1", arguments: args)
        XCTAssertEqual(record.state, .pending)
        XCTAssertThrowsError(try store.consume(id: record.id, appID: "alpha", runID: "run-1", hash: args.hash))
        XCTAssertThrowsError(try store.decide(id: record.id, appID: "beta", hash: args.hash, approve: true))
        try store.decide(id: record.id, appID: "alpha", hash: args.hash, approve: true)
        XCTAssertThrowsError(try store.consume(id: record.id, appID: "alpha", runID: "other", hash: args.hash))
        XCTAssertThrowsError(try store.consume(id: record.id, appID: "alpha", runID: "run-1", hash: "changed"))
        try store.consume(id: record.id, appID: "alpha", runID: "run-1", hash: args.hash)
        let reloaded = AgentXApprovalStore(root: root)
        XCTAssertThrowsError(try reloaded.consume(id: record.id, appID: "alpha", runID: "run-1", hash: args.hash))
        XCTAssertEqual(try reloaded.list(appID: "alpha").first?.state, .consumed)
        XCTAssertEqual(try reloaded.list(appID: "alpha").first?.outcome, "uncertain_reconciliation_required")
    }
    func testApplicationJournalMustMatchCanonicalAcrossInstances() throws {
        let root = URL(fileURLWithPath: "/private/tmp/app-events-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"private text"}"#.utf8))
        let store = AgentXApprovalStore(root: root)
        let record = try store.request(appID: "alpha", runID: "run-1", arguments: args)
        let file = root.appendingPathComponent("apps/alpha/events/tool-events-v1.json")
        let bytes = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private text"))
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("write_file"))
        try Data("{}".utf8).write(to: file)
        XCTAssertThrowsError(try AgentXApprovalStore(root: root).decide(id: record.id, appID: "alpha", hash: args.hash, approve: true))
    }
    func testAppFirstCommitFailureCannotBeBypassedByAnotherStore() throws {
        let root = URL(fileURLWithPath: "/private/tmp/app-events-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"private text"}"#.utf8))
        let store = AgentXApprovalStore(root: root, persist: { data, url in
            if url.lastPathComponent == "tool-approvals-v1.json", String(decoding: data, as: UTF8.self).contains("approval.approved") { throw AgentXError.unavailable }
            try AtomicFileWriter().write(data, to: url)
        })
        let record = try store.request(appID: "alpha", runID: "run-1", arguments: args)
        XCTAssertThrowsError(try store.decide(id: record.id, appID: "alpha", hash: args.hash, approve: true))
        let reloaded = AgentXApprovalStore(root: root)
        XCTAssertThrowsError(try reloaded.consume(id: record.id, appID: "alpha", runID: "run-1", hash: args.hash))
        XCTAssertThrowsError(try reloaded.recover())
    }
    func testInterruptedFirstTransactionCannotEraseApplicationEvent() throws {
        let root = URL(fileURLWithPath: "/private/tmp/app-first-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"private text"}"#.utf8))
        let store = AgentXApprovalStore(root: root, persist: { data, url in
            if url.lastPathComponent == "tool-approvals-v1.json", String(decoding: data, as: UTF8.self).contains("tool.requested") { throw AgentXError.unavailable }
            try AtomicFileWriter().write(data, to: url)
        })
        XCTAssertThrowsError(try store.request(appID: "alpha", runID: "run-1", arguments: args))
        XCTAssertThrowsError(try AgentXApprovalStore(root: root).request(appID: "alpha", runID: "run-2", arguments: args))
    }
    func testInterruptedFirstTransactionForNewAppPreservesOrphanProjection() throws {
        let root = URL(fileURLWithPath: "/private/tmp/app-new-orphan-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"fixture"}"#.utf8))
        _ = try AgentXApprovalStore(root: root).request(appID: "alpha", runID: "run-1", arguments: args)
        let interrupted = AgentXApprovalStore(root: root, persist: { data, url in
            if url.lastPathComponent == "tool-approvals-v1.json",
               String(decoding: data, as: UTF8.self).contains("beta") { throw AgentXError.unavailable }
            try AtomicFileWriter().write(data, to: url)
        })
        XCTAssertThrowsError(try interrupted.request(appID: "beta", runID: "run-2", arguments: args))
        let journal = root.appendingPathComponent("apps/beta/events/tool-events-v1.json")
        let original = try Data(contentsOf: journal)
        XCTAssertThrowsError(try AgentXApprovalStore(root: root).request(appID: "beta", runID: "run-3", arguments: args))
        XCTAssertEqual(try Data(contentsOf: journal), original)
    }
    func testPathsRejectUnicodeControlsAndFormatsWhileTextPreservesBytes() throws {
        let forbidden: [UInt32] = [0x00, 0x09, 0x0A, 0x1F, 0x7F, 0x80, 0x85, 0x9F, 0x200B, 0x202E, 0x2066]
        for codePoint in forbidden {
            let path = "state/before" + String(UnicodeScalar(codePoint)!) + "after.txt"
            for tool in ["read_file", "write_file"] {
                var fields = ["path": path]
                if tool == "write_file" { fields["text"] = "body" }
                let data = try JSONSerialization.data(withJSONObject: fields)
                XCTAssertThrowsError(try AgentXToolArguments(tool: tool, data: data), "\(tool): U+\(String(codePoint, radix: 16))")
            }
        }
        let body = "before\u{80}\u{85}\u{9F}after"
        let data = try JSONSerialization.data(withJSONObject: ["path": "state/note.txt", "text": body])
        let arguments = try AgentXToolArguments(tool: "write_file", data: data)
        XCTAssertEqual(Array(try XCTUnwrap(arguments.text).utf8), Array(body.utf8))
        XCTAssertEqual(arguments.bytes, body.utf8.count)
        XCTAssertEqual(arguments.contentDigest, AgentXToolArguments.digest(Data(body.utf8)))
    }
    func testApprovalPreviewEscapesControlsAndFormatsButPreservesReadableText() {
        let input = "正文😀\tline\n\u{00}\u{0D}\u{1F}\u{7F}\u{80}\u{85}\u{9F}\u{200B}\u{202E}\u{2066}"
        let expected = "正文😀\tline\n\\u0000\\u000d\\u001f\\u007f\\u0080\\u0085\\u009f\\u200b\\u202e\\u2066"
        XCTAssertEqual(AgentXApprovalInboxView.escaped(input), expected)
    }
    func testStrictArgumentsAndExpiry() throws {
        for json in [#"{"path":"state/e\u0301"}"#, #"{"path":"../x"}"#, #"{"path":"state//x"}"#, #"{"path":"state/x","path":"state/y"}"#, #"{"path":"state/x","extra":1}"#] {
            XCTAssertThrowsError(try AgentXToolArguments(tool: "read_file", data: Data(json.utf8)), json)
        }
        let root = URL(fileURLWithPath: "/private/tmp/approval-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var now = Date()
        let store = AgentXApprovalStore(root: root, now: { now })
        let args = try AgentXToolArguments(tool: "write_file", data: Data(#"{"text":"ok","path":"state/x"}"#.utf8))
        let same = try AgentXToolArguments(tool: "write_file", data: Data(#"{"path":"state/x","text":"ok"}"#.utf8))
        XCTAssertEqual(args.hash, same.hash)
        let record = try store.request(appID: "alpha", runID: "run-1", arguments: args, lifetime: 1)
        now += 2
        XCTAssertThrowsError(try store.decide(id: record.id, appID: "alpha", hash: args.hash, approve: true))
        XCTAssertEqual(try store.list(appID: "alpha").first?.state, .expired)
    }
}
