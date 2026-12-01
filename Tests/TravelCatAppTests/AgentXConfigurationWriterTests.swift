import XCTest
import Yams
@testable import TravelCatApp

@MainActor
final class AgentXConfigurationWriterTests: XCTestCase {
    private func root() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/AgentXConfiguration-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testGenericStaleSavePreservesOwnedApplicationBytes() throws {
        let root = try root(), repository = AgentXRepository(root: root)
        var stale = AgentXState()
        stale.apps.append(.init(id: "chat", name: "Before", kind: .chat))
        try repository.save(stale)
        var current = stale
        current.apps[current.apps.count - 1].name = "Current"
        try repository.save(current)
        let marker = root.appendingPathComponent("apps/chat/.agentx-config-state.json")
        try Data(#"{"version":1,"appID":"chat","revision":0,"receipts":{}}"#.utf8).write(to: marker)
        try Data("chat\n".utf8).write(to: root.appendingPathComponent("apps/chat/.agentx-config-owned"))
        let file = root.appendingPathComponent("apps/chat/app.yaml"), before = try Data(contentsOf: file)
        try repository.save(stale)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}

extension AgentXConfigurationWriterTests {
    private func fixture() throws -> (URL, AgentXWriterRootLease, AgentXConfigurationWriter) {
        let root = try root()
        var state = AgentXState()
        state.apps += [.init(id: "chat", name: "Chat", kind: .chat), .init(id: "other", name: "Other", kind: .chat), .init(id: "board", name: "Board", kind: .workbench)]
        state.providers = [.init(id: "provider", name: "Provider", baseURL: "https://example.com/v1", models: ["model", "second"])]
        state.definitions = [.init(id: "definition", name: "Definition", prompt: "Test")]
        state.instances = [.init(id: "member", name: "Member", appID: "chat", definitionID: "definition", providerID: "provider", model: "model"), .init(id: "other-member", name: "Other", appID: "other", definitionID: "definition", providerID: "provider", model: "model")]
        try AgentXRepository(root: root).save(state)
        let lease = try AgentXWriterRootLease(root: root)
        return (root, lease, try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat", "blackcat", "board"], isInstanceBusy: { _ in false }))
    }
    func testCASAndPersistentReplayAndRequestMismatch() throws {
        let (root, lease, writer) = try fixture()
        let command = AgentXConfigurationCommand(requestID: "rename", expectedRevision: 0, operation: .renameApplication, name: "New")
        let result = try writer.execute(appID: "chat", command: command)
        XCTAssertEqual(result.revision, 1)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "competing", expectedRevision: 0, operation: .renameApplication, name: "Lost"))) { error in
            guard case AgentXConfigurationError.conflict(let snapshot) = error else { return XCTFail("Expected conflict: \(error)") }
            XCTAssertEqual(snapshot, result)
        }
        writer.close()
        let restarted = try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat"], isInstanceBusy: { _ in false })
        var callbacks = 0; restarted.didChange = { _ in callbacks += 1 }
        XCTAssertEqual(try restarted.execute(appID: "chat", command: command), result)
        XCTAssertEqual(callbacks, 0)
        XCTAssertThrowsError(try restarted.execute(appID: "chat", command: .init(requestID: "rename", expectedRevision: 0, operation: .renameApplication, name: "Different"))) { error in
            guard case AgentXConfigurationError.duplicateRequest = error else { return XCTFail("Expected duplicateRequest") }
        }
        XCTAssertThrowsError(try writer.snapshot(appID: "chat"))
        XCTAssertEqual(try restarted.snapshot(appID: "chat").revision, 1)
    }
    func testOnlyRegisteredChatApplicationsAndRootLease() throws {
        let (_, lease, writer) = try fixture()
        XCTAssertTrue(writer.owns(appID: "chat"))
        for id in ["other", "blackcat", "board", "missing"] {
            XCTAssertFalse(writer.owns(appID: id))
            XCTAssertThrowsError(try writer.snapshot(appID: id))
        }
        XCTAssertThrowsError(try AgentXConfigurationWriter(root: root(), lease: lease, appIDs: ["chat"], isInstanceBusy: { _ in false }))
    }
    func testOwnedInstancePreservedAcrossStaleSaveAndManagerBytesUnchangedByCommand() throws {
        let (root, lease, writer) = try fixture(), repository = AgentXRepository(root: root)
        var stale = try repository.load()
        let manager = root.appendingPathComponent("manager/providers/provider.yaml")
        let beforeManager = try Data(contentsOf: manager)
        var member = try XCTUnwrap(stale.instances.first { $0.id == "member" }); member.name = "Updated"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "member", expectedRevision: 0, operation: .updateInstance, instance: member))
        let file = root.appendingPathComponent("apps/chat/instances/member/config/agent.yaml"), before = try Data(contentsOf: file)
        XCTAssertEqual(try Data(contentsOf: manager), beforeManager)
        stale.instances[stale.instances.firstIndex(where: { $0.id == "member" })!].model = "invalid-stale-model"
        try repository.save(stale, configurationLease: lease)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try writer.snapshot(appID: "chat").instances.first?.name, "Updated")
    }
    func testBusyCrossAppAndInvalidModelRejectedWithoutRevisionChange() throws {
        let (root, lease, _) = try fixture()
        let writer = try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat"], isInstanceBusy: { $0 == "member" })
        let member = try XCTUnwrap(writer.snapshot(appID: "chat").instances.first)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "busy", expectedRevision: 0, operation: .updateInstance, instance: member))) { error in
            guard case AgentXConfigurationError.busy = error else { return XCTFail("Expected busy") }
        }
        var cross = member; cross.id = "new"; cross.appID = "other"
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "cross", expectedRevision: 0, operation: .addInstance, instance: cross)))
        var invalid = member; invalid.id = "new"; invalid.model = "absent"
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "model", expectedRevision: 0, operation: .addInstance, instance: invalid)))
        invalid.model = "model"; invalid.conversationModel = .init(providerID: "provider", model: "absent")
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "conversation", expectedRevision: 0, operation: .addInstance, instance: invalid)))
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 0)
    }
    func testWorkflowPublishReplayAndImmutableHistory() throws {
        let (root, _, writer) = try fixture()
        let draft = AgentXWorkflowDefinition(name: "Flow", steps: [.init(id: "step", name: "Step", instanceID: "member", instruction: "Go")])
        _ = try writer.execute(appID: "chat", command: .init(requestID: "draft", expectedRevision: 0, operation: .saveWorkflowDraft, workflowDraft: draft))
        let publish = AgentXConfigurationCommand(requestID: "publish", expectedRevision: 1, operation: .publishWorkflow)
        let first = try writer.execute(appID: "chat", command: publish)
        XCTAssertEqual(try writer.execute(appID: "chat", command: publish), first)
        var nextDraft = draft; nextDraft.name = "Second"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "draft2", expectedRevision: 2, operation: .saveWorkflowDraft, workflowDraft: nextDraft))
        let second = try writer.execute(appID: "chat", command: .init(requestID: "publish2", expectedRevision: 3, operation: .publishWorkflow))
        XCTAssertEqual(second.application.workflow?.revisions.count, 2)
        XCTAssertEqual(second.application.workflow?.revisions.first, first.application.workflow?.revisions.first)
        XCTAssertEqual(try AgentXRepository(root: root).load().apps.first { $0.id == "chat" }?.workflow, second.application.workflow)
    }
    func testExperiencePublishProtectsHandwrittenMemoryAndReceipts() throws {
        let (root, _, writer) = try fixture()
        var draft = AgentXAppExperience(); draft.title = "Scene"; draft.sharedMemory = "Published"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "draft", expectedRevision: 0, operation: .saveExperienceDraft, experienceDraft: draft))
        let first = try writer.execute(appID: "chat", command: .init(requestID: "publish", expectedRevision: 1, operation: .publishExperience))
        let file = root.appendingPathComponent("apps/chat/memory/agentx-shared.md")
        try Data("Handwritten".utf8).write(to: file)
        draft.sharedMemory = "Next"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "draft2", expectedRevision: 2, operation: .saveExperienceDraft, experienceDraft: draft))
        let publish = AgentXConfigurationCommand(requestID: "publish2", expectedRevision: 3, operation: .publishExperience)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: publish))
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 3)
        XCTAssertEqual(try String(contentsOf: file), "Handwritten")
        XCTAssertEqual(try writer.snapshot(appID: "chat").application.experience?.revisions, first.application.experience?.revisions)
        try Data("Published".utf8).write(to: file)
        XCTAssertEqual(try writer.execute(appID: "chat", command: publish).revision, 4)
        XCTAssertEqual(try String(contentsOf: file), "Next")
    }
    func testCorruptOrMissingMetadataFailsClosed() throws {
        let (root, _, writer) = try fixture(), repository = AgentXRepository(root: root)
        let state = try repository.load()
        let metadata = root.appendingPathComponent("apps/chat/.agentx-config-state.json")
        try Data("broken".utf8).write(to: metadata)
        XCTAssertThrowsError(try writer.snapshot(appID: "chat"))
        XCTAssertThrowsError(try repository.save(state))
        try FileManager.default.removeItem(at: metadata)
        XCTAssertThrowsError(try repository.save(state))
    }
    func testOldGeneralRecoveryCannotRollbackOwnedConfiguration() throws {
        let (root, _, writer) = try fixture()
        let file = root.appendingPathComponent("apps/chat/app.yaml"), before = try Data(contentsOf: file)
        let journal: [String: Any] = ["files": [["path": "apps/chat/app.yaml", "bytes": Data("stale".utf8).base64EncodedString()]], "directories": []]
        try JSONSerialization.data(withJSONObject: journal).write(to: root.appendingPathComponent(".agentx-transaction.json"))
        XCTAssertThrowsError(try writer.snapshot(appID: "chat"))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    func testScopedRecoveryRollsBackConfigurationAndReceiptTogether() throws {
        let (root, _, writer) = try fixture()
        let paths = ["apps/chat/app.yaml", "apps/chat/.agentx-config-state.json"]
        let previous = try paths.map { path -> [String: Any] in ["path": path, "bytes": try Data(contentsOf: root.appendingPathComponent(path)).base64EncodedString()] }
        _ = try writer.execute(appID: "chat", command: .init(requestID: "retry", expectedRevision: 0, operation: .renameApplication, name: "New"))
        let journal: [String: Any] = ["files": previous, "directories": [], "configurationAppID": "chat"]
        try JSONSerialization.data(withJSONObject: journal).write(to: root.appendingPathComponent(".agentx-transaction.json"))
        let restored = try writer.snapshot(appID: "chat")
        XCTAssertEqual(restored.revision, 0); XCTAssertEqual(restored.application.name, "Chat")
        XCTAssertEqual(try writer.execute(appID: "chat", command: .init(requestID: "retry", expectedRevision: 0, operation: .renameApplication, name: "New")).revision, 1)
    }
}

extension AgentXConfigurationWriterTests {
    func testActivationRecoveryHandlesEitherMarkerWrittenFirst() throws {
        for remaining in [".agentx-config-owned", ".agentx-config-state.json"] {
            let (root, lease, _) = try fixture()
            let sidecars = [".agentx-config-owned", ".agentx-config-state.json"]
            for sidecar in sidecars where sidecar != remaining {
                try FileManager.default.removeItem(at: root.appendingPathComponent("apps/chat/" + sidecar))
            }
            let entries: [[String: Any]] = sidecars.map { ["path": "apps/chat/" + $0] }
            let journal: [String: Any] = ["files": entries, "directories": [], "configurationAppID": "chat"]
            try JSONSerialization.data(withJSONObject: journal).write(to: root.appendingPathComponent(".agentx-transaction.json"))
            _ = try AgentXRepository(root: root).load(configurationLease: lease)
            for sidecar in sidecars { XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("apps/chat/" + sidecar).path)) }
            let restored = try AgentXConfigurationWriter(root: root, lease: lease, appIDs: ["chat"], isInstanceBusy: { _ in false })
            XCTAssertEqual(try restored.snapshot(appID: "chat").revision, 0)
        }
    }
    func testUnknownFieldsAndUnrelatedBytesSurviveCommands() throws {
        let (root, _, writer) = try fixture()
        let app = root.appendingPathComponent("apps/chat/app.yaml")
        let instance = root.appendingPathComponent("apps/chat/instances/member/config/agent.yaml")
        for file in [app, instance] {
            var text = try String(contentsOf: file)
            text += "future_extension:\n  preserve: exactly\n"
            try Data(text.utf8).write(to: file)
        }
        let paths = ["agentx.yaml", "apps/other/app.yaml", "manager/providers/provider.yaml", "manager/templates/assistant/definition/definition.yaml"]
        let before = try paths.map { try Data(contentsOf: root.appendingPathComponent($0)) }
        let current = try writer.snapshot(appID: "chat")
        var member = try XCTUnwrap(current.instances.first); member.name = "Renamed"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "rename", expectedRevision: current.revision, operation: .updateInstance, instance: member))
        for file in [app, instance] { XCTAssertTrue(try String(contentsOf: file).contains("future_extension")) }
        for (path, bytes) in zip(paths, before) { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes) }
    }
    func testPayloadAndReceiptCapacityFailClosedWithoutEviction() throws {
        let (root, _, writer) = try fixture()
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "extra", expectedRevision: 0, operation: .renameApplication, name: "Name", experienceDraft: .init())))
        var draft = AgentXAppExperience(); draft.rules = String(repeating: "x", count: AgentXConfigurationCommand.maximumBytes)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "huge", expectedRevision: 0, operation: .saveExperienceDraft, experienceDraft: draft)))
        let firstCommand = AgentXConfigurationCommand(requestID: "first", expectedRevision: 0, operation: .renameApplication, name: "First")
        let first = try writer.execute(appID: "chat", command: firstCommand)
        let repository = AgentXRepository(root: root)
        var metadata = try XCTUnwrap(repository.configurationMetadata(appID: "chat"))
        for i in 1..<1024 {
            let snapshot = AgentXConfigurationSnapshot(appID: first.appID, revision: i + 1, application: first.application, instances: first.instances)
            metadata.receipts["filled-\(i)"] = .init(digest: String(repeating: "a", count: 64), snapshot: snapshot)
        }
        metadata.revision = 1024
        let marker = root.appendingPathComponent("apps/chat/.agentx-config-state.json")
        try JSONEncoder().encode(metadata).write(to: marker)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "full", expectedRevision: 1024, operation: .renameApplication, name: "No")))
        XCTAssertEqual(try writer.execute(appID: "chat", command: firstCommand), first)
        XCTAssertEqual(try repository.configurationMetadata(appID: "chat")?.receipts.count, 1024)
    }
    func testDisabledModelAndUnpublishedDefinitionAreRejected() throws {
        let (root, lease, writer) = try fixture()
        let repository = AgentXRepository(root: root)
        var state = try repository.load()
        state.providers[0].enabled = false
        try repository.save(state, configurationLease: lease)
        var member = try XCTUnwrap(writer.snapshot(appID: "chat").instances.first); member.id = "new"
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "disabled", expectedRevision: 0, operation: .addInstance, instance: member)))
        state.providers[0].enabled = true
        state.definitions[0].revisions = []; state.definitions[0].draft = .init(source: "Draft")
        try repository.save(state, configurationLease: lease)
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: .init(requestID: "unpublished", expectedRevision: 0, operation: .addInstance, instance: member)))
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 0)
    }
}

extension AgentXConfigurationWriterTests {
    func testInterruptedWriteRecoversFilesAndReceiptsBeforeRetry() throws {
        let (root, _, writer) = try fixture()
        let directory = root.appendingPathComponent("apps/chat/instances/member/config")
        let file = directory.appendingPathComponent("agent.yaml"), original = try Data(contentsOf: file)
        var member = try XCTUnwrap(writer.snapshot(appID: "chat").instances.first); member.name = "Changed"
        let command = AgentXConfigurationCommand(requestID: "interrupted", expectedRevision: 0, operation: .updateInstance, instance: member)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try writer.execute(appID: "chat", command: command)) { error in
            guard case AgentXConfigurationError.unavailable = error else { return XCTFail("Storage failure must remain retryable: \(error)") }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 0)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".agentx-transaction.json").path))
        XCTAssertEqual(try writer.execute(appID: "chat", command: command).revision, 1)
    }
}

extension AgentXConfigurationWriterTests {
    func testReaderWithoutLeaseCannotRecoverScopedTransaction() throws {
        let (root, _, writer) = try fixture()
        let paths = ["apps/chat/app.yaml", "apps/chat/.agentx-config-state.json"]
        let previous = try paths.map { path -> [String: Any] in ["path": path, "bytes": try Data(contentsOf: root.appendingPathComponent(path)).base64EncodedString()] }
        _ = try writer.execute(appID: "chat", command: .init(requestID: "write", expectedRevision: 0, operation: .renameApplication, name: "Current"))
        let current = try paths.map { try Data(contentsOf: root.appendingPathComponent($0)) }
        let journal: [String: Any] = ["files": previous, "directories": [], "configurationAppID": "chat"]
        let journalURL = root.appendingPathComponent(".agentx-transaction.json")
        try JSONSerialization.data(withJSONObject: journal).write(to: journalURL)
        XCTAssertThrowsError(try AgentXRepository(root: root).load())
        for (path, bytes) in zip(paths, current) { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try writer.snapshot(appID: "chat").revision, 0)
    }
    func testGenericSaveCannotOverlapTheConfigurationWriterLease() throws {
        let (root, lease, writer) = try fixture()
        let repository = AgentXRepository(root: root), state = try repository.load()
        try withExtendedLifetime((lease, writer)) {
            XCTAssertThrowsError(try repository.save(state))
        }
    }
    func testGenericSaveCannotReparentPersistedOwnedInstanceID() throws {
        var environment: (URL, AgentXWriterRootLease, AgentXConfigurationWriter)? = try fixture()
        let root = environment!.0, repository = AgentXRepository(root: root)
        var stale = try repository.load()
        stale.instances[stale.instances.firstIndex(where: { $0.id == "member" })!].appID = "other"
        environment = nil // a local generic save may acquire the now-free root lease
        try repository.save(stale)
        let roundtrip = try repository.load()
        XCTAssertEqual(roundtrip.instances.filter { $0.id == "member" }.count, 1)
        XCTAssertEqual(roundtrip.instances.first { $0.id == "member" }?.appID, "chat")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("apps/other/instances/member/config/agent.yaml").path))
    }
    func testNestedWorkflowExtensionsSurviveRenameAndReorderedDraft() throws {
        let (root, _, writer) = try fixture()
        let path = root.appendingPathComponent("apps/chat/app.yaml")
        let draft = AgentXWorkflowDefinition(name: "Flow", steps: [
            .init(id: "a", name: "A", instanceID: "member", instruction: "A"),
            .init(id: "b", name: "B", instanceID: "member", instruction: "B")])
        _ = try writer.execute(appID: "chat", command: .init(requestID: "draft", expectedRevision: 0, operation: .saveWorkflowDraft, workflowDraft: draft))
        _ = try writer.execute(appID: "chat", command: .init(requestID: "publish", expectedRevision: 1, operation: .publishWorkflow))
        var raw = try rawYAML(path), workflow = try XCTUnwrap(raw["workflow"] as? [String: Any])
        var rawDraft = try XCTUnwrap(workflow["draft"] as? [String: Any]), steps = try XCTUnwrap(rawDraft["steps"] as? [[String: Any]])
        steps[0]["futureStep"] = "for-a"; steps[1]["futureStep"] = "for-b"; rawDraft["steps"] = steps
        rawDraft["futureDraft"] = "kept"; workflow["draft"] = rawDraft; workflow["futureWorkflow"] = "kept"
        var revisions = try XCTUnwrap(workflow["revisions"] as? [[String: Any]])
        revisions[0]["futureRevision"] = "kept"; workflow["revisions"] = revisions; raw["workflow"] = workflow
        try writeYAML(raw, to: path)
        _ = try writer.execute(appID: "chat", command: .init(requestID: "rename", expectedRevision: 2, operation: .renameApplication, name: "Rename"))
        var reordered = draft; reordered.steps.reverse()
        _ = try writer.execute(appID: "chat", command: .init(requestID: "reorder", expectedRevision: 3, operation: .saveWorkflowDraft, workflowDraft: reordered))
        let savedWorkflow = try XCTUnwrap(rawYAML(path)["workflow"] as? [String: Any])
        XCTAssertEqual(savedWorkflow["futureWorkflow"] as? String, "kept")
        let savedDraft = try XCTUnwrap(savedWorkflow["draft"] as? [String: Any])
        XCTAssertEqual(savedDraft["futureDraft"] as? String, "kept")
        let savedSteps = try XCTUnwrap(savedDraft["steps"] as? [[String: Any]])
        XCTAssertEqual(savedSteps[0]["id"] as? String, "b")
        XCTAssertEqual(savedSteps[0]["futureStep"] as? String, "for-b")
        XCTAssertEqual(savedSteps[1]["futureStep"] as? String, "for-a")
        XCTAssertEqual((savedWorkflow["revisions"] as? [[String: Any]])?.first?["futureRevision"] as? String, "kept")
    }
    func testNestedExperienceAndModelExtensionsSurviveButKnownOptionalCanClear() throws {
        let (root, _, writer) = try fixture()
        let appPath = root.appendingPathComponent("apps/chat/app.yaml")
        let memberPath = root.appendingPathComponent("apps/chat/instances/member/config/agent.yaml")
        var experience = AgentXAppExperience(); experience.memberOverrides = [.init(instanceID: "member", providerID: "provider", model: "model")]
        _ = try writer.execute(appID: "chat", command: .init(requestID: "experience", expectedRevision: 0, operation: .saveExperienceDraft, experienceDraft: experience))
        var member = try XCTUnwrap(writer.snapshot(appID: "chat").instances.first); member.conversationModel = .init(providerID: "provider", model: "model")
        _ = try writer.execute(appID: "chat", command: .init(requestID: "model", expectedRevision: 1, operation: .updateInstance, instance: member))
        var rawApp = try rawYAML(appPath), rawExperience = try XCTUnwrap(rawApp["experience"] as? [String: Any])
        var rawDraft = try XCTUnwrap(rawExperience["draft"] as? [String: Any]), overrides = try XCTUnwrap(rawDraft["memberOverrides"] as? [[String: Any]])
        overrides[0]["futureOverride"] = "kept"; rawDraft["memberOverrides"] = overrides; rawExperience["draft"] = rawDraft; rawApp["experience"] = rawExperience
        try writeYAML(rawApp, to: appPath)
        var rawMember = try rawYAML(memberPath), model = try XCTUnwrap(rawMember["conversationModel"] as? [String: Any])
        model["futureModel"] = "kept"; rawMember["conversationModel"] = model; try writeYAML(rawMember, to: memberPath)
        member.name = "Renamed"
        _ = try writer.execute(appID: "chat", command: .init(requestID: "update", expectedRevision: 2, operation: .updateInstance, instance: member))
        XCTAssertEqual((try rawYAML(memberPath)["conversationModel"] as? [String: Any])?["futureModel"] as? String, "kept")
        let savedExperience = try XCTUnwrap(rawYAML(appPath)["experience"] as? [String: Any])
        let savedDraft = try XCTUnwrap(savedExperience["draft"] as? [String: Any])
        XCTAssertEqual((savedDraft["memberOverrides"] as? [[String: Any]])?.first?["futureOverride"] as? String, "kept")
        member.conversationModel = nil
        _ = try writer.execute(appID: "chat", command: .init(requestID: "clear", expectedRevision: 3, operation: .updateInstance, instance: member))
        XCTAssertNil(try rawYAML(memberPath)["conversationModel"])
        experience.memberOverrides = []
        _ = try writer.execute(appID: "chat", command: .init(requestID: "clear-overrides", expectedRevision: 4, operation: .saveExperienceDraft, experienceDraft: experience))
        let cleared = try XCTUnwrap(rawYAML(appPath)["experience"] as? [String: Any])
        XCTAssertEqual(((cleared["draft"] as? [String: Any])?["memberOverrides"] as? [[String: Any]])?.count, 0)
    }
    private func rawYAML(_ path: URL) throws -> [String: Any] {
        try XCTUnwrap(Yams.load(yaml: String(contentsOf: path)) as? [String: Any])
    }
    private func writeYAML(_ object: [String: Any], to path: URL) throws {
        try Data(Yams.dump(object: object, sortKeys: true).utf8).write(to: path)
    }
}
